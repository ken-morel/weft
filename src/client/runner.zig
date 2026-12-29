const std = @import("std");

const proto = @import("../domain/proto.zig");
const spawn = @import("../domain/spawn.zig").spawn;
const Task = @import("../domain/Task.zig");
const Term = @import("../domain/Term.zig");
const Weft = @import("../domain/Weft.zig");
const Connection = @import("../wire/Connection.zig");
const Identity = @import("../wire/Identity.zig");
const Client = @import("Client.zig");
const ClientInstall = @import("ClientInstall.zig");
const Deployment = @import("Deployment.zig");
const Fetcher = @import("Fetcher.zig");
const Project = @import("Project.zig");
const Remote = @import("Remote.zig");
const src = @import("src.zig");
const View = @import("View.zig");

pub fn runDeploymentLeaky(
    gpa: std.mem.Allocator,
    ara: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: Project,
    inst: ClientInstall,
    deployment: *Deployment,
    follow: bool,
    env: ?*std.process.Environ.Map,
) !void {
    const log = std.log.scoped(.runner);
    log.info("Running deployment {s}", .{&deployment.id.toString()});

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const remotes = try Remote.resolveRemotesLeaky(gpa, alloc, io, deployment.config, inst, project);
    const identity = inst.identity;

    var depl_buf = deployment.id.toString();
    var view: View = .init(gpa, term, &depl_buf);
    defer view.deinit();

    var depl: std.Io.Mutex = .init;

    const clients: *Client.Manager = try .create(gpa, identity, env);
    defer clients.destroy(io);
    clients.inst = inst;
    clients.project = project;

    var fetcher: Fetcher = .{
        .gpa = gpa,
        .dep = deployment,
        .depl = &depl,
        .project = &project,
        .remotes = remotes,
        .term = term,
        .view = &view,
        .clients = clients,
        .compress = inst.config.compress,
        .decompress = inst.config.decompress,
    };
    defer fetcher.deinit(io);

    var group: std.Io.Group = .init;
    errdefer {
        view.update(io) catch {};
        log.err("Deployment {f} failed", .{deployment.id});
        group.await(io) catch {};
    }

    const log_buffer = try gpa.alloc(u8, Connection.max_packet_size);
    defer gpa.free(log_buffer);

    var poll_arena: std.heap.ArenaAllocator = .init(gpa);
    defer poll_arena.deinit();

    try reconcileOnResume(
        gpa,
        ara,
        io,
        project,
        deployment,
        &view,
        remotes,
        &poll_arena,
        log_buffer,
        clients,
        &fetcher,
        follow,
    );
    _ = poll_arena.reset(.retain_capacity);

    while (true) : (try std.Io.sleep(io, .fromSeconds(1), .awake)) {
        try depl.lock(io);
        defer depl.unlock(io);
        if (deployment.completed() and fetcher.isIdle(io))
            break;

        while (try deployment.nextStep(term)) |step| {
            const remote = for (remotes) |*remote| {
                if (std.mem.eql(u8, remote.name, step.remote))
                    break remote;
            } else return error.InvalidRemote;

            const pipeline = deployment.config.getPipeline(step.pipeline) orelse
                return error.InvalidPipeline;

            if (!pipeline.matchesRemote(remote.*)) {
                log.err("pipeline '{s}' cannot run on remote '{s}' (does not match .on)", .{ pipeline.name, remote.name });
                return error.InvalidRemote;
            }

            try view.setTask(io, remote.name, step.pipeline, step.mode, .{ .status = .preparing });
            try deployment.addRunning(ara, step);
            _ = try spawn(
                io,
                spawnStep,
                .{ gpa, ara, io, &view, project, &depl, deployment, remote, pipeline, &fetcher, step },
                .{ .group = &group },
            );
        }

        if (view.hasError(io) and deployment.running.len == 0) {
            try deployment.save(io, project);
            log.err("Error during deployment", .{});
            try std.Io.sleep(io, .fromSeconds(5), .awake);
            try view.update(io);
            return error.DeploymentFailed;
        }

        for (remotes) |*remote| {
            const remote_name = remote.name;
            var batch_tasks: std.ArrayList(proto.task.poll.Req) = .empty;
            defer batch_tasks.deinit(poll_arena.allocator());

            for (deployment.running) |step| {
                if (!std.mem.eql(u8, step.remote, remote_name))
                    continue;
                const step_task = view.getTask(
                    io,
                    step.remote,
                    step.pipeline,
                ) orelse continue;
                if (!step_task.isActive() or !step_task.spawned)
                    continue;

                try batch_tasks.append(poll_arena.allocator(), .{
                    .task = .{
                        .deployment = deployment.id,
                        .pipeline = step.pipeline,
                        .workspace = deployment.config.workspace,
                    },
                    .logs_offset = step_task.log_offset,
                });
            }

            if (batch_tasks.items.len == 0)
                continue;

            try pollRemote(
                gpa,
                ara,
                io,
                project,
                deployment,
                &view,
                remote,
                remote_name,
                &poll_arena,
                log_buffer,
                batch_tasks.items,
                clients,
                &fetcher,
                follow,
            );
        }

        _ = poll_arena.reset(.retain_capacity);

        try view.update(io);
    }
    try group.await(io);
    try view.update(io);
    term.success("Deployment completed", .{});
}

fn reconcileOnResume(
    gpa: std.mem.Allocator,
    ara: std.mem.Allocator,
    io: std.Io,
    project: Project,
    deployment: *Deployment,
    view: *View,
    remotes: []const Remote,
    poll_arena: *std.heap.ArenaAllocator,
    log_buffer: []u8,
    clients: *Client.Manager,
    fetcher: *Fetcher,
    follow: bool,
) !void {
    const log = std.log.scoped(.resume_reconcile);
    if (deployment.failed.len > 0) {
        deployment.clearFailed();
        try deployment.save(io, project);
    }
    if (deployment.running.len == 0)
        return;

    const alloc = poll_arena.allocator();
    const snapshot = try alloc.dupe(Deployment.Step, deployment.running);

    for (remotes) |*remote| {
        var reqs: std.ArrayList(proto.task.poll.Req) = .empty;
        var steps: std.ArrayList(Deployment.Step) = .empty;
        for (snapshot) |step| {
            if (!std.mem.eql(u8, step.remote, remote.name))
                continue;
            try steps.append(alloc, step);
            try reqs.append(alloc, .{
                .task = .{
                    .deployment = deployment.id,
                    .pipeline = step.pipeline,
                    .workspace = deployment.config.workspace,
                },
                .logs_offset = null,
            });
        }
        if (reqs.items.len == 0)
            continue;

        var conn = clients.connect(io, remote.address) catch |err| {
            log.err("failed to connect to remote '{s}' while reconciling resumed deployment: {s}", .{ remote.name, @errorName(err) });
            return err;
        };
        defer conn.deinit();

        try conn.sendObject(log_buffer, proto.Request, .task_poll);
        for (reqs.items) |req|
            try conn.sendObject(log_buffer, proto.task.poll.Req, req);

        var idx: usize = 0;
        while (idx < reqs.items.len) : (idx += 1) {
            const res = try conn.recvObject(alloc, proto.Rm(proto.task.poll.Res));
            const poll_res = switch (res) {
                .ok => |v| v orelse break,
                .err => |err| {
                    err.log(log, "Task poll failed while reconciling");
                    return error.PollFailed;
                },
            };

            const step = for (steps.items) |s| {
                if (std.mem.eql(u8, s.pipeline, poll_res.task.pipeline))
                    break s;
            } else continue;

            if (poll_res.status) |s| switch (s) {
                .preparing, .running, .harvesting, .frozen => {
                    log.info("attaching to active task '{s}' on '{s}' (status: {s})", .{ step.pipeline, step.remote, @tagName(s) });
                    try view.setTask(io, step.remote, step.pipeline, step.mode, .{ .status = s, .spawned = true });
                },
                .serving => {
                    if (follow) {
                        log.info("attaching to serving task '{s}' on '{s}'", .{ step.pipeline, step.remote });
                        try view.setTask(io, step.remote, step.pipeline, step.mode, .{ .status = .serving, .spawned = true });
                    } else {
                        log.info("task '{s}' on '{s}' is already serving", .{ step.pipeline, step.remote });
                        try pollItem(gpa, ara, io, project, deployment, view, fetcher, step.remote, step.pipeline, s, follow);
                    }
                },
                .done, .skipped => {
                    log.info("task '{s}' on '{s}' already finished ({s})", .{ step.pipeline, step.remote, @tagName(s) });
                    try pollItem(gpa, ara, io, project, deployment, view, fetcher, step.remote, step.pipeline, s, follow);
                },
                .not_found, .failed, .killed => {
                    log.info("task '{s}' on '{s}' is {s}; scheduling respawn", .{ step.pipeline, step.remote, @tagName(s) });
                    deployment.removeRunning(ara, step.remote, step.pipeline);
                    try deployment.save(io, project);
                },
            } else {
                deployment.removeRunning(ara, step.remote, step.pipeline);
                try deployment.save(io, project);
            }
        }

        try conn.sendObject(log_buffer, proto.task.poll.Req, null);
        _ = conn.recvObjectBuf(log_buffer, proto.Rm(proto.task.poll.Res)) catch |err|
            if (err == error.Canceled)
                return error.Canceled;
    }
}

fn pollRemote(
    gpa: std.mem.Allocator,
    ara: std.mem.Allocator,
    io: std.Io,
    project: Project,
    deployment: *Deployment,
    view: *View,
    remote: *const Remote,
    remote_name: []const u8,
    poll_arena: *std.heap.ArenaAllocator,
    log_buffer: []u8,
    batch: []const proto.task.poll.Req,
    clients: *Client.Manager,
    fetcher: ?*Fetcher,
    follow: bool,
) !void {
    const log = std.log.scoped(.runner);
    const alloc = poll_arena.allocator();
    var failed = false;
    poll: {
        var conn = clients.connect(io, remote.address) catch |err| {
            if (err == error.Canceled or err == error.OutOfMemory)
                return err;
            log.warn("lost connection to '{s}', retrying...", .{remote_name});
            return;
        };
        defer conn.deinit();

        conn.sendObject(log_buffer, proto.Request, .task_poll) catch |err| {
            if (err == error.Canceled or err == error.OutOfMemory)
                return err;
            failed = true;
            break :poll;
        };

        pollBatch(
            gpa,
            ara,
            io,
            project,
            deployment,
            view,
            remote_name,
            alloc,
            log_buffer,
            batch,
            &conn,
            fetcher,
            follow,
        ) catch |err| {
            if (err == error.Canceled or err == error.OutOfMemory)
                return err;
            failed = true;
        };
    }
    if (failed) {
        log.warn("lost connection to '{s}', retrying...", .{remote_name});
        clients.disconnect(io, remote.address);
    }
}

fn pollBatch(
    gpa: std.mem.Allocator,
    ara: std.mem.Allocator,
    io: std.Io,
    project: Project,
    deployment: *Deployment,
    view: *View,
    remote_name: []const u8,
    alloc: std.mem.Allocator,
    log_buffer: []u8,
    batch: []const proto.task.poll.Req,
    conn: *Client.Connection,
    fetcher: ?*Fetcher,
    follow: bool,
) !void {
    var pending: std.ArrayList(proto.task.poll.Req) = .empty;
    defer pending.deinit(alloc);
    try pending.appendSlice(alloc, batch);

    var next_pending: std.ArrayList(proto.task.poll.Req) = .empty;
    defer next_pending.deinit(alloc);

    while (pending.items.len > 0) {
        next_pending.clearRetainingCapacity();

        for (pending.items) |task|
            try conn.sendObject(log_buffer, proto.task.poll.Req, task);

        var count: usize = 0;
        while (count < pending.items.len) : (count += 1) {
            const res = try conn.recvObject(alloc, proto.Rm(proto.task.poll.Res));
            const poll_res = switch (res) {
                .ok => |v| v orelse break,
                .err => |err| {
                    err.log(std.log.scoped(.runner_poll), "Task poll failed");
                    return error.PollFailed;
                },
            };

            const pipeline_name = poll_res.task.pipeline;
            var next_offset: ?u64 = null;
            if (poll_res.logs) |logs| {
                if (logs.data.len > 0)
                    try view.printLogs(pipeline_name, logs.data);
                next_offset = logs.end_offset;
                try view.setTask(io, remote_name, pipeline_name, "?", .{ .log_offset = logs.end_offset });
            }

            if (poll_res.usage) |u|
                try view.setTask(io, remote_name, pipeline_name, "?", .{
                    .usage = .{
                        .cpu_usec = u.cpu_usec,
                        .memory_bytes = u.memory_bytes,
                        .now = u.time,
                    },
                });

            const is_serving = if (poll_res.status) |s|
                s == .serving
            else
                false;
            const more = if (poll_res.logs) |logs|
                logs.more
            else
                0;
            if (more > 0 and (follow or !is_serving))
                try next_pending.append(alloc, .{
                    .task = poll_res.task,
                    .logs_offset = next_offset,
                })
            else
                try pollItem(
                    gpa,
                    ara,
                    io,
                    project,
                    deployment,
                    view,
                    fetcher,
                    remote_name,
                    pipeline_name,
                    poll_res.status,
                    follow,
                );
        }

        std.mem.swap(std.ArrayList(proto.task.poll.Req), &pending, &next_pending);
    }

    try conn.sendObject(log_buffer, proto.task.poll.Req, null);
    _ = conn.recvObjectBuf(log_buffer, proto.Rm(proto.task.poll.Res)) catch |err|
        if (err == error.Canceled)
            return error.Canceled;
}

fn failStep(
    ara: std.mem.Allocator,
    io: std.Io,
    depl: *std.Io.Mutex,
    dep: *Deployment,
    view: *View,
    project: Project,
    step: Deployment.Step,
    msg: []const u8,
    code: Task.Status.TaskError!u16,
    retries_left: u16,
) void {
    depl.lockUncancelable(io);
    defer depl.unlock(io);
    dep.removeRunning(ara, step.remote, step.pipeline);
    dep.addFailed(ara, .{
        .retries_left = retries_left,
        .remote = step.remote,
        .pipeline = step.pipeline,
        .status = code,
    }) catch {};
    view.setTask(io, step.remote, step.pipeline, step.mode, .{ .status = .{ .failed = code }, .err = msg }) catch {};
    dep.save(io, project) catch {};
}

fn pollItem(
    gpa: std.mem.Allocator,
    ara: std.mem.Allocator,
    io: std.Io,
    project: Project,
    deployment: *Deployment,
    view: *View,
    fetcher: ?*Fetcher,
    remote_name: []const u8,
    pipeline_name: []const u8,
    status: proto.task.poll.Status,
    follow: bool,
) !void {
    if (status) |s| switch (s) {
        .preparing, .running, .harvesting, .frozen => {
            try view.setTask(io, remote_name, pipeline_name, "?", .{ .status = s });
            return;
        },
        .serving => {
            try view.setTask(io, remote_name, pipeline_name, "?", .{ .status = .serving });
            if (follow)
                return;
            deployment.removeRunning(ara, remote_name, pipeline_name);
            deployment.removeFailed(ara, pipeline_name);
            try deployment.addDone(ara, pipeline_name);
            if (deployment.config.getPipeline(pipeline_name)) |p| {
                const is_target = for (deployment.targets) |target| {
                    if (std.mem.eql(u8, target.pipeline, pipeline_name))
                        break true;
                } else false;

                for (p.out orelse &.{p.name}) |output| {
                    try deployment.addArtifact(ara, .{
                        .remote = remote_name,
                        .pipeline = p.name,
                        .name = output,
                    });

                    if (fetcher) |f|
                        if (is_target)
                            try f.spawnFetch(io, output);
                }
            }
        },
        .done => {
            deployment.removeRunning(ara, remote_name, pipeline_name);
            deployment.removeFailed(ara, pipeline_name);
            try deployment.addDone(ara, pipeline_name);
            const pipeline = deployment.config.getPipeline(pipeline_name);
            if (pipeline) |p| {
                const is_target = for (deployment.targets) |target| {
                    if (std.mem.eql(u8, target.pipeline, pipeline_name))
                        break true;
                } else false;

                for (p.out orelse &.{p.name}) |output| {
                    try deployment.addArtifact(ara, .{
                        .remote = remote_name,
                        .pipeline = p.name,
                        .name = output,
                    });

                    if (fetcher) |f|
                        if (is_target)
                            try f.spawnFetch(io, output);
                }
            }

            try view.setTask(io, remote_name, pipeline_name, "?", .{ .status = .done });
        },
        .failed => |code| {
            const log = std.log.scoped(.runner);
            deployment.removeRunning(ara, remote_name, pipeline_name);
            const err_msg = if (code) |c|
                try gpa.print("task failed with exit code {d}", .{c})
            else |e|
                try gpa.print("task failed with error {s}", .{@errorName(e)});

            defer gpa.free(err_msg);
            log.err("task '{s}' on '{s}': {s}", .{ pipeline_name, remote_name, err_msg });
            try view.setTask(io, remote_name, pipeline_name, "?", .{ .status = .{ .failed = code }, .err = err_msg });

            if (deployment.config.getPipeline(pipeline_name)) |pipeline|
                try deployment.addFailed(ara, .{
                    .retries_left = pipeline.retries,
                    .remote = remote_name,
                    .pipeline = pipeline.name,
                    .status = code,
                });
        },
        .skipped => {
            deployment.removeRunning(ara, remote_name, pipeline_name);
            deployment.removeFailed(ara, pipeline_name);
            try deployment.addDone(ara, pipeline_name);
            try view.setTask(io, remote_name, pipeline_name, "?", .{ .status = .skipped });
        },
        .killed => {
            deployment.removeRunning(ara, remote_name, pipeline_name);
            try view.setTask(io, remote_name, pipeline_name, "?", .{ .status = .killed });

            if (deployment.config.getPipeline(pipeline_name)) |pipeline|
                try deployment.addFailed(ara, .{
                    .retries_left = pipeline.retries,
                    .remote = remote_name,
                    .pipeline = pipeline.name,
                    .status = error.TaskKilled,
                });
        },
        .not_found => {
            if (view.getTask(io, remote_name, pipeline_name)) |t|
                if (t.status == .preparing)
                    return;

            deployment.removeRunning(ara, remote_name, pipeline_name);
            try view.setTask(io, remote_name, pipeline_name, "?", .{ .status = .not_found, .err = "task not found on remote" });
            if (deployment.config.getPipeline(pipeline_name)) |pipeline|
                try deployment.addFailed(ara, .{
                    .retries_left = 0,
                    .remote = remote_name,
                    .pipeline = pipeline.name,
                    .status = error.TaskNotFound,
                });
        },
    };
    try deployment.save(io, project);
}

pub fn runTaskLeaky(
    gpa: std.mem.Allocator,
    ara: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: Project,
    inst: ClientInstall,
    deployment: *Deployment,
    step: Deployment.Step,
    follow: bool,
    env: ?*std.process.Environ.Map,
) !void {
    const log = std.log.scoped(.runner);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const remotes = try Remote.resolveRemotesLeaky(gpa, alloc, io, deployment.config, inst, project);
    const identity = inst.identity;

    const remote = for (remotes) |*remote| {
        if (std.mem.eql(u8, remote.name, step.remote))
            break remote;
    } else return error.InvalidRemote;

    const pipeline = deployment.config.getPipeline(step.pipeline) orelse
        return error.InvalidPipeline;

    if (!pipeline.matchesRemote(remote.*)) {
        log.err("pipeline '{s}' cannot run on remote '{s}' (does not match .on)", .{ pipeline.name, remote.name });
        return error.InvalidRemote;
    }

    log.info("spawning task '{s}' on remote '{s}' (mode: {s})", .{ step.pipeline, step.remote, step.mode });

    const res_status = try deployment.resolveStep(term, step.pipeline, 0);
    const reports_need = switch (res_status) {
        .needs, .needs_failed, .waits => true,
        else => false,
    };

    if (reports_need) {
        var missing_artifact: ?[]const u8 = null;
        for (pipeline.in) |in| {
            if (Weft.isSourceArtifact(in))
                continue
            else if (deployment.getArtifact(in) != null)
                continue
            else {
                const art_dir = try project.artifactDirPath(alloc, io, deployment.id, in);
                const on_disk = disk_check: {
                    defer alloc.free(art_dir);
                    if (std.Io.Dir.cwd().access(io, art_dir, .{})) |_|
                        break :disk_check true
                    else |err|
                        if (err == error.FileNotFound)
                            break :disk_check false
                        else
                            return err;
                };

                if (on_disk) {
                    const prod = deployment.config.getProducer(in);
                    try deployment.addArtifact(ara, .{
                        .remote = "local",
                        .pipeline = if (prod) |p|
                            p.name
                        else
                            in,
                        .name = in,
                    });
                } else {
                    missing_artifact = in;
                    break;
                }
            }
        }

        if (missing_artifact) |missing| {
            switch (res_status) {
                .needs => |needed| {
                    log.err("artifact '{s}' is missing; pipeline '{s}' requires pipeline '{s}' to be run first", .{ missing, step.pipeline, needed });
                    return error.MissingDependency;
                },
                .needs_failed => |needed| {
                    log.err("artifact '{s}' is missing; dependency pipeline '{s}' failed", .{ missing, needed });
                    return error.DependencyFailed;
                },
                .waits => |w| {
                    log.err("artifact '{s}' is missing; dependency pipeline '{s}' is still running", .{ missing, w });
                    return error.DependencyRunning;
                },
                else => {
                    log.err("required artifact '{s}' is missing for pipeline '{s}'", .{ missing, step.pipeline });
                    return error.MissingDependency;
                },
            }
        }
    }

    var depl_buf = deployment.id.toString();
    var view: View = .init(gpa, term, &depl_buf);
    defer view.deinit();

    var depl: std.Io.Mutex = .init;

    const clients: *Client.Manager = try .create(gpa, identity, env);
    defer clients.destroy(io);
    clients.inst = inst;
    clients.project = project;

    var fetcher: Fetcher = .{
        .gpa = gpa,
        .dep = deployment,
        .depl = &depl,
        .project = &project,
        .remotes = remotes,
        .term = term,
        .view = &view,
        .clients = clients,
        .compress = inst.config.compress,
        .decompress = inst.config.decompress,
    };
    defer fetcher.deinit(io);

    var group: std.Io.Group = .init;
    errdefer deployment.save(io, project) catch {};
    errdefer group.await(io) catch {};

    try src.createSourcesLeaky(gpa, ara, io, term, inst, project, deployment);

    try view.setTask(io, remote.name, pipeline.name, step.mode, .{ .status = .preparing });
    try deployment.addRunning(ara, step);
    _ = try spawn(
        io,
        spawnStep,
        .{ gpa, ara, io, &view, project, &depl, deployment, remote, pipeline, &fetcher, step },
        .{ .group = &group },
    );

    const log_buffer = try gpa.alloc(u8, Connection.max_packet_size);
    defer gpa.free(log_buffer);

    var poll_arena: std.heap.ArenaAllocator = .init(gpa);
    defer poll_arena.deinit();

    while (true) : (try std.Io.sleep(io, .fromSeconds(2), .awake)) {
        try depl.lock(io);
        defer depl.unlock(io);

        const still_running = for (deployment.running) |running| {
            if (std.mem.eql(u8, running.remote, step.remote) and std.mem.eql(u8, running.pipeline, step.pipeline))
                break true;
        } else false;

        if (!still_running)
            break;

        const step_task = view.getTask(io, step.remote, step.pipeline) orelse break;
        if (!step_task.isActive())
            break;
        if (!step_task.spawned)
            continue;

        const batch = [_]proto.task.poll.Req{.{
            .task = .{
                .deployment = deployment.id,
                .pipeline = step.pipeline,
                .workspace = deployment.config.workspace,
            },
            .logs_offset = step_task.log_offset,
        }};

        try pollRemote(
            gpa,
            ara,
            io,
            project,
            deployment,
            &view,
            remote,
            step.remote,
            &poll_arena,
            log_buffer,
            &batch,
            clients,
            &fetcher,
            follow,
        );

        _ = poll_arena.reset(.retain_capacity);
        try view.update(io);
    }
    try group.await(io);
    fetcher.awaitAll(io) catch |err| {
        if (err == error.Canceled)
            return error.Canceled;
        log.warn("error waiting for artifact transfers: {any}", .{err});
    };
    try view.update(io);

    const final_task = view.getTask(io, step.remote, step.pipeline) orelse {
        log.err("task {s} was never registered", .{step.pipeline});
        return error.DeploymentFailed;
    };

    switch (final_task.status) {
        .done => {
            try deployment.save(io, project);
            term.success("Task {s} completed", .{step.pipeline});
        },
        .serving => {
            try deployment.save(io, project);
            term.success("Task {s} serving", .{step.pipeline});
        },
        .skipped => term.success("Task {s} skipped", .{step.pipeline}),
        .killed => {
            log.err("Task {s} stopped", .{step.pipeline});
            return error.DeploymentFailed;
        },
        .failed => |code| {
            if (final_task.err) |msg|
                log.err("Task {s} failed: {s}", .{ step.pipeline, msg })
            else if (code) |c|
                log.err("Task {s} failed with exit code {d}", .{ step.pipeline, c })
            else |e|
                log.err("Task {s} failed with error {s}", .{ step.pipeline, @errorName(e) });
            return error.DeploymentFailed;
        },
        else => {
            log.err("Task {s} failed (status: {s})", .{ step.pipeline, @tagName(final_task.status) });
            return error.DeploymentFailed;
        },
    }
}

pub fn spawnStep(
    gpa: std.mem.Allocator,
    ara: std.mem.Allocator,
    io: std.Io,
    view: *View,
    project: Project,
    depl: *std.Io.Mutex,
    dep: *Deployment,
    remote: *const Remote,
    pipeline: *const Weft.Pipeline,
    fetcher: *Fetcher,
    step: Deployment.Step,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    var retryable = false;
    var canceled = false;
    var fail_msg: ?[]const u8 = null;

    spawnStepInner(
        gpa,
        ara,
        alloc,
        io,
        view,
        project,
        depl,
        dep,
        remote,
        pipeline,
        fetcher,
        step,
        &retryable,
        &canceled,
        &fail_msg,
    ) catch |err| {
        if (!canceled) {
            var err_buf: [256]u8 = undefined;
            const msg = fail_msg orelse
                (std.fmt.bufPrint(&err_buf, "failed to spawn task: {s}", .{@errorName(err)}) catch "failed to spawn task");
            failStep(ara, io, depl, dep, view, project, step, msg, error.TaskSpawnError, if (retryable) pipeline.retries else 0);
        }
        return err;
    };
}

fn spawnStepInner(
    gpa: std.mem.Allocator,
    ara: std.mem.Allocator,
    alloc: std.mem.Allocator,
    io: std.Io,
    view: *View,
    project: Project,
    depl: *std.Io.Mutex,
    dep: *Deployment,
    remote: *const Remote,
    pipeline: *const Weft.Pipeline,
    fetcher: *Fetcher,
    step: Deployment.Step,
    retryable: *bool,
    canceled: *bool,
    fail_msg: *?[]const u8,
) !void {
    const log = std.log.scoped(.spawn);

    if (!dep.config.hasMode(step.mode)) {
        const valid_modes = std.mem.join(alloc, ", ", dep.config.modes) catch "";
        fail_msg.* = std.fmt.allocPrint(alloc, "invalid mode '{s}' (valid modes: {s})", .{ step.mode, valid_modes }) catch null;
        log.err("invalid mode '{s}' for pipeline '{s}' (valid modes: {s})", .{ step.mode, pipeline.name, valid_modes });
        return error.InvalidMode;
    }

    if (!pipeline.matchesRemote(remote.*)) {
        fail_msg.* = std.fmt.allocPrint(alloc, "pipeline '{s}' cannot run on remote '{s}' (does not match .on)", .{ pipeline.name, remote.name }) catch null;
        log.err("pipeline '{s}' cannot run on remote '{s}' (does not match .on)", .{ pipeline.name, remote.name });
        return error.InvalidRemote;
    }

    log.info("spawning task '{s}' on remote '{s}' (mode: {s})", .{ step.pipeline, step.remote, step.mode });

    const script_content = switch (pipeline.run orelse @as(Weft.Pipeline.Run, .{ .file = pipeline.name })) {
        .script => |script_str| inline_script: {
            if (script_str.len == 0) {
                log.err("pipeline '{s}': .run.script cannot be empty", .{pipeline.name});
                return error.EmptyScript;
            }
            if (!std.mem.startsWith(u8, script_str, "#!")) {
                log.err("pipeline '{s}': .run.script must start with a '#!' shebang", .{pipeline.name});
                return error.MissingShebang;
            }
            break :inline_script script_str;
        },
        .file => |script_name| file_script: {
            const script_path = try project.locateScript(gpa, io, script_name) orelse {
                log.err("weft folder not found, cannot run pipeline {s}", .{pipeline.name});
                return error.FileNotFound;
            };
            defer gpa.free(script_path);

            break :file_script project.dir.readFileAlloc(io, script_path, alloc, .limited(60 * 1024)) catch |err| {
                if (err == error.FileNotFound)
                    log.err("Script {s} does not exist, cannot run pipeline {s}", .{ script_path, pipeline.name })
                else if (err == error.FileTooBig)
                    log.err("Script {s} exceeds 60KB limit for pipeline {s}", .{ script_path, pipeline.name });
                return err;
            };
        },
        .nothing => null,
    };

    const plan: Task.Plan = try .resolveLeaky(
        gpa,
        alloc,
        io,
        &dep.config,
        pipeline,
        dep.id,
        step.mode,
        project.env,
        script_content,
    );
    retryable.* = true;

    if (plan.base.inputs.len > 0)
        log.debug("uploading {d} input(s) for '{s}' to '{s}'", .{ plan.base.inputs.len, step.pipeline, step.remote });
    for (plan.base.inputs) |input|
        try fetcher.upload(io, remote, input);

    const buffer = try gpa.alloc(u8, Connection.max_packet_size);
    defer gpa.free(buffer);

    try view.setTask(io, step.remote, step.pipeline, step.mode, .{ .status = .preparing });

    spawn_task: {
        var last_err: []const u8 = "TaskSpawnRemoteError";
        for (0..3) |attempt| {
            if (attempt > 0)
                std.Io.sleep(io, .fromSeconds(2), .awake) catch |err| {
                    canceled.* = true;
                    return err;
                };

            var conn = fetcher.clients.connect(io, remote.address) catch |err| {
                if (err == error.Canceled or err == error.OutOfMemory) {
                    canceled.* = err == error.Canceled;
                    return err;
                }
                last_err = @errorName(err);
                log.warn("connect to '{s}' failed ({s}), retrying ({d}/3)...", .{ step.remote, last_err, attempt + 1 });
                fetcher.clients.disconnect(io, remote.address);
                continue;
            };
            defer conn.deinit();

            conn.sendObject(buffer, proto.Request, .task_spawn) catch |err| {
                if (err == error.Canceled or err == error.OutOfMemory) {
                    canceled.* = err == error.Canceled;
                    return err;
                }
                last_err = @errorName(err);
                log.warn("send to '{s}' failed ({s}), retrying ({d}/3)...", .{ step.remote, last_err, attempt + 1 });
                fetcher.clients.disconnect(io, remote.address);
                continue;
            };
            conn.sendObject(buffer, proto.task.spawn.Req, .{
                .plan = plan,
            }) catch |err| {
                if (err == error.Canceled or err == error.OutOfMemory) {
                    canceled.* = err == error.Canceled;
                    return err;
                }
                last_err = @errorName(err);
                log.warn("send spawn request to '{s}' failed ({s}), retrying ({d}/3)...", .{ step.remote, last_err, attempt + 1 });
                fetcher.clients.disconnect(io, remote.address);
                continue;
            };

            const res = conn.recvObjectBuf(
                buffer,
                proto.Rm(proto.task.spawn.Res),
            ) catch |err| {
                if (err == error.Canceled or err == error.OutOfMemory) {
                    canceled.* = err == error.Canceled;
                    return err;
                }
                last_err = @errorName(err);
                log.warn("connection to '{s}' dropped waiting for spawn ({s}), retrying ({d}/3)...", .{ step.remote, last_err, attempt + 1 });
                fetcher.clients.disconnect(io, remote.address);
                continue;
            };

            switch (res) {
                .ok => {
                    log.debug("task '{s}' spawned on '{s}'", .{ step.pipeline, step.remote });
                    try view.setTask(io, step.remote, step.pipeline, step.mode, .{ .status = .running, .spawned = true });
                },
                .err => |err| if (std.mem.eql(u8, err.name, "TaskAlreadyRunning")) {
                    log.info("task '{s}' is already running on '{s}', attaching", .{ step.pipeline, step.remote });
                    try view.setTask(io, step.remote, step.pipeline, step.mode, .{ .status = .running, .spawned = true });
                } else {
                    var err_buf: [512]u8 = undefined;
                    const msg = std.fmt.bufPrint(&err_buf, "{f}", .{err}) catch err.name;
                    err.log(log, "Failed to spawn task");
                    failStep(ara, io, depl, dep, view, project, step, msg, error.TaskSpawnRemoteError, pipeline.retries);
                    return;
                },
            }
            break :spawn_task;
        }
        failStep(ara, io, depl, dep, view, project, step, last_err, error.TaskSpawnRemoteError, pipeline.retries);
        return;
    }
}
