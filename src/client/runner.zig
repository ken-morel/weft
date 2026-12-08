const std = @import("std");

const log = @import("../domain/log.zig").log;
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

pub fn run_deployment(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: Project,
    inst: ClientInstall,
    deployment: *Deployment,
    follow: bool,
    env: ?*std.process.Environ.Map,
) !void {
    log(.runner, .info, "Running deployment {s}", .{&deployment.id.to_string()});

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const remotes = try Remote.resolve_remotes_leaky(gpa, alloc, io, deployment.config, inst, project);
    const identity = inst.identity;

    var depl_buf = deployment.id.to_string();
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
        log(.runner, .err, "Deployment {d} failed", .{deployment.id});
        group.await(io) catch {};
    }

    const log_buffer = try gpa.alloc(u8, Connection.max_packet_size);
    defer gpa.free(log_buffer);

    var poll_arena: std.heap.ArenaAllocator = .init(gpa);
    defer poll_arena.deinit();

    while (true) : (try std.Io.sleep(io, .fromSeconds(1), .awake)) {
        try depl.lock(io);
        defer depl.unlock(io);
        if (deployment.completed() and fetcher.is_idle(io))
            break;

        if (view.has_error(io) and deployment.running.len == 0) {
            try deployment.save(io, project);
            log(.runner, .err, "Error during deployment", .{});
            try std.Io.sleep(io, .fromSeconds(5), .awake);
            try view.update(io);
            return error.DeploymentFailed;
        }

        while (try deployment.next_step(term)) |step| {
            const remote = for (remotes) |*remote| {
                if (std.mem.eql(u8, remote.name, step.remote))
                    break remote;
            } else return error.InvalidRemote;

            const pipeline = deployment.config.get_pipeline(step.pipeline) orelse
                return error.InvalidPipeline;

            if (!pipeline.matches_remote(remote.*)) {
                log(.runner, .err, "pipeline '{s}' cannot run on remote '{s}' (does not match .on)", .{ pipeline.name, remote.name });
                return error.InvalidRemote;
            }

            try view.set_task(io, remote.name, step.pipeline, step.mode, .{ .status = .preparing });
            try deployment.add_running(gpa, step);
            _ = try spawn(
                io,
                spawn_step,
                .{ gpa, io, &view, project, &depl, deployment, remote, pipeline, &fetcher, step },
                .{ .group = &group },
            );
        }

        for (remotes) |*remote| {
            const remote_name = remote.name;
            var batch_tasks: std.ArrayList(proto.task.poll.Req) = .empty;
            defer batch_tasks.deinit(poll_arena.allocator());

            for (deployment.running) |step| {
                if (!std.mem.eql(u8, step.remote, remote_name))
                    continue;
                const step_task = view.get_task(
                    io,
                    step.remote,
                    step.pipeline,
                ) orelse continue;
                if (!step_task.is_active())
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

            poll_remote(
                gpa,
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

fn poll_remote(
    gpa: std.mem.Allocator,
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
) void {
    const alloc = poll_arena.allocator();
    const managed = (clients.connect_nonblocking(io, remote.address) catch return) orelse return;
    defer managed.release(io);
    const client = managed.inner;

    client.conn.send_object(log_buffer, proto.Request, .task_poll) catch return;

    poll_batch(
        gpa,
        io,
        project,
        deployment,
        view,
        remote_name,
        alloc,
        log_buffer,
        batch,
        client,
        fetcher,
        follow,
    ) catch return;
}

fn poll_batch(
    gpa: std.mem.Allocator,
    io: std.Io,
    project: Project,
    deployment: *Deployment,
    view: *View,
    remote_name: []const u8,
    alloc: std.mem.Allocator,
    log_buffer: []u8,
    batch: []const proto.task.poll.Req,
    client: *Client,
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
            try client.conn.send_object(log_buffer, proto.task.poll.Req, task);

        var count: usize = 0;
        while (count < pending.items.len) : (count += 1) {
            const res = try client.conn.recv_object(alloc, proto.R(proto.task.poll.Res));
            const item = try res;
            const poll_res = item orelse break;

            const pipeline_name = poll_res.task.pipeline;
            var next_offset: ?u64 = null;
            if (poll_res.logs) |logs| {
                if (logs.data.len > 0)
                    try view.print_logs(pipeline_name, logs.data);
                next_offset = logs.end_offset;
                try view.set_task(io, remote_name, pipeline_name, "?", .{ .log_offset = logs.end_offset });
            }

            if (poll_res.usage) |u|
                try view.set_task(io, remote_name, pipeline_name, "?", .{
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
                try poll_item(
                    gpa,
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

    try client.conn.send_object(log_buffer, proto.task.poll.Req, null);
    if (client.conn.recv_object_buf(log_buffer, proto.R(proto.task.poll.Res))) |res| {
        _ = res catch {};
    } else |_| {}
}

fn fail_step(
    gpa: std.mem.Allocator,
    io: std.Io,
    depl: *std.Io.Mutex,
    dep: *Deployment,
    view: *View,
    project: Project,
    step: Deployment.Step,
    msg: []const u8,
    code: Task.Status.TaskError!u16,
) void {
    depl.lock(io) catch return;
    defer depl.unlock(io);
    dep.remove_running(gpa, step.remote, step.pipeline);
    view.set_task(io, step.remote, step.pipeline, step.mode, .{ .status = .{ .failed = code }, .err = msg }) catch {};
    dep.save(io, project) catch {};
}

fn poll_item(
    gpa: std.mem.Allocator,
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
            try view.set_task(io, remote_name, pipeline_name, "?", .{ .status = s });
            return;
        },
        .serving => {
            try view.set_task(io, remote_name, pipeline_name, "?", .{ .status = .serving });
            if (follow)
                return;
            deployment.remove_running(gpa, remote_name, pipeline_name);
            try deployment.add_done(gpa, pipeline_name);
            if (deployment.config.get_pipeline(pipeline_name)) |p| {
                const is_target = for (deployment.targets) |target| {
                    if (std.mem.eql(u8, target.pipeline, pipeline_name))
                        break true;
                } else false;

                for (p.out orelse &.{p.name}) |output| {
                    try deployment.add_artifact(gpa, .{
                        .remote = remote_name,
                        .pipeline = p.name,
                        .name = output,
                    });

                    if (fetcher) |f|
                        if (is_target)
                            try f.spawn_fetch(io, output);
                }
            }
        },
        .done => {
            deployment.remove_running(gpa, remote_name, pipeline_name);
            try deployment.add_done(gpa, pipeline_name);
            const pipeline = deployment.config.get_pipeline(pipeline_name);
            if (pipeline) |p| {
                const is_target = for (deployment.targets) |target| {
                    if (std.mem.eql(u8, target.pipeline, pipeline_name))
                        break true;
                } else false;

                for (p.out orelse &.{p.name}) |output| {
                    try deployment.add_artifact(gpa, .{
                        .remote = remote_name,
                        .pipeline = p.name,
                        .name = output,
                    });

                    if (fetcher) |f|
                        if (is_target)
                            try f.spawn_fetch(io, output);
                }
            }

            try view.set_task(io, remote_name, pipeline_name, "?", .{ .status = .done });
        },
        .failed => |code| {
            deployment.remove_running(gpa, remote_name, pipeline_name);
            const err_msg = if (code) |c|
                try gpa.print("task failed with exit code {d}", .{c})
            else |e|
                try gpa.print("task failed with error {any}", .{e});

            defer gpa.free(err_msg);
            try view.set_task(io, remote_name, pipeline_name, "?", .{ .status = .{ .failed = code }, .err = err_msg });

            if (deployment.config.get_pipeline(pipeline_name)) |pipeline|
                try deployment.add_failed(gpa, .{
                    .retries_left = pipeline.retries,
                    .remote = remote_name,
                    .pipeline = pipeline.name,
                    .status = code,
                });
        },
        .skipped => {
            deployment.remove_running(gpa, remote_name, pipeline_name);
            try deployment.add_done(gpa, pipeline_name);
            try view.set_task(io, remote_name, pipeline_name, "?", .{ .status = .skipped });
        },
        .killed => {
            deployment.remove_running(gpa, remote_name, pipeline_name);
            try view.set_task(io, remote_name, pipeline_name, "?", .{ .status = .killed });

            if (deployment.config.get_pipeline(pipeline_name)) |pipeline|
                try deployment.add_failed(gpa, .{
                    .retries_left = pipeline.retries,
                    .remote = remote_name,
                    .pipeline = pipeline.name,
                    .status = error.TaskKilled,
                });
        },
        .not_found => {
            if (view.get_task(io, remote_name, pipeline_name)) |t|
                if (t.status == .preparing)
                    return;

            deployment.remove_running(gpa, remote_name, pipeline_name);
            try view.set_task(io, remote_name, pipeline_name, "?", .{ .status = .not_found, .err = "task not found on remote" });
            if (deployment.config.get_pipeline(pipeline_name)) |pipeline|
                try deployment.add_failed(gpa, .{
                    .retries_left = 0,
                    .remote = remote_name,
                    .pipeline = pipeline.name,
                    .status = error.TaskNotFound,
                });
        },
    };
    try deployment.save(io, project);
}

pub fn run_task(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: Project,
    inst: ClientInstall,
    deployment: *Deployment,
    step: Deployment.Step,
    follow: bool,
    env: ?*std.process.Environ.Map,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const remotes = try Remote.resolve_remotes_leaky(gpa, alloc, io, deployment.config, inst, project);
    const identity = inst.identity;

    const remote = for (remotes) |*remote| {
        if (std.mem.eql(u8, remote.name, step.remote))
            break remote;
    } else return error.InvalidRemote;

    const pipeline = deployment.config.get_pipeline(step.pipeline) orelse
        return error.InvalidPipeline;

    if (!pipeline.matches_remote(remote.*)) {
        log(.runner, .err, "pipeline '{s}' cannot run on remote '{s}' (does not match .on)", .{ pipeline.name, remote.name });
        return error.InvalidRemote;
    }

    log(.runner, .info, "spawning task '{s}' on remote '{s}' (mode: {s})", .{ step.pipeline, step.remote, step.mode });

    const res_status = try deployment.resolve_step(term, step.pipeline, 0);
    const reports_need = switch (res_status) {
        .needs, .needs_failed, .waits => true,
        else => false,
    };

    if (reports_need) {
        var missing_artifact: ?[]const u8 = null;
        for (pipeline.in) |in| {
            if (Weft.is_source_artifact(in))
                continue
            else if (deployment.get_artifact(in) != null)
                continue
            else {
                const art_dir = project.artifact_dir_path(alloc, io, deployment.id, in) catch null;
                const on_disk = if (art_dir) |dir_path| disk_check: {
                    defer alloc.free(dir_path);
                    if (std.Io.Dir.cwd().access(io, dir_path, .{})) |_|
                        break :disk_check true
                    else |_|
                        break :disk_check false;
                } else false;

                if (on_disk) {
                    const prod = deployment.config.get_producer(in);
                    try deployment.add_artifact(alloc, .{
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
                    log(.runner, .err, "artifact '{s}' is missing; pipeline '{s}' requires pipeline '{s}' to be run first", .{ missing, step.pipeline, needed });
                    return error.MissingDependency;
                },
                .needs_failed => |needed| {
                    log(.runner, .err, "artifact '{s}' is missing; dependency pipeline '{s}' failed", .{ missing, needed });
                    return error.DependencyFailed;
                },
                .waits => |w| {
                    log(.runner, .err, "artifact '{s}' is missing; dependency pipeline '{s}' is still running", .{ missing, w });
                    return error.DependencyRunning;
                },
                else => {
                    log(.runner, .err, "required artifact '{s}' is missing for pipeline '{s}'", .{ missing, step.pipeline });
                    return error.MissingDependency;
                },
            }
        }
    }

    const is_in_targets = for (deployment.targets) |target| {
        if (std.mem.eql(u8, target.pipeline, step.pipeline))
            break true;
    } else false;
    if (!is_in_targets) {
        deployment.targets = try alloc.realloc(deployment.targets, deployment.targets.len + 1);
        deployment.targets[deployment.targets.len - 1] = step;
    }

    var depl_buf = deployment.id.to_string();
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
    errdefer group.await(io) catch {};
    errdefer deployment.save(io, project) catch {};

    try src.create_sources(alloc, io, term, inst, project, deployment);

    try view.set_task(io, remote.name, pipeline.name, step.mode, .{ .status = .preparing });
    try deployment.add_running(gpa, step);
    _ = try spawn(
        io,
        spawn_step,
        .{ gpa, io, &view, project, &depl, deployment, remote, pipeline, &fetcher, step },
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

        const step_task = view.get_task(io, step.remote, step.pipeline) orelse break;
        if (!step_task.is_active())
            break;

        const batch = [_]proto.task.poll.Req{.{
            .task = .{
                .deployment = deployment.id,
                .pipeline = step.pipeline,
                .workspace = deployment.config.workspace,
            },
            .logs_offset = step_task.log_offset,
        }};

        poll_remote(
            gpa,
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
    fetcher.await_all(io) catch |err|
        log(.runner, .warn, "error waiting for artifact transfers: {any}", .{err});
    try view.update(io);

    const final_task = view.get_task(io, step.remote, step.pipeline) orelse {
        log(.runner, .err, "task {s} was never registered", .{step.pipeline});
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
            log(.runner, .err, "Task {s} stopped", .{step.pipeline});
            return error.DeploymentFailed;
        },
        else => {
            log(.runner, .err, "Task {s} failed (status: {s})", .{ step.pipeline, @tagName(final_task.status) });
            return error.DeploymentFailed;
        },
    }
}

pub fn spawn_step(
    gpa: std.mem.Allocator,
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
    errdefer fail_step(gpa, io, depl, dep, view, project, step, "failed to spawn task", error.TaskSpawnError);

    if (!dep.config.has_mode(step.mode))
        return error.InvalidMode;

    if (!pipeline.matches_remote(remote.*)) {
        log(.spawn, .err, "pipeline '{s}' cannot run on remote '{s}' (does not match .on)", .{ pipeline.name, remote.name });
        return error.InvalidRemote;
    }

    log(.spawn, .info, "spawning task '{s}' on remote '{s}' (mode: {s})", .{ step.pipeline, step.remote, step.mode });

    const script_content = switch (pipeline.run orelse @as(Weft.Pipeline.Run, .{ .file = pipeline.name })) {
        .script => |script_str| inline_script: {
            if (script_str.len == 0) {
                log(.spawn, .err, "pipeline '{s}': .run.script cannot be empty", .{pipeline.name});
                return error.EmptyScript;
            }
            if (!std.mem.startsWith(u8, script_str, "#!")) {
                log(.spawn, .err, "pipeline '{s}': .run.script must start with a '#!' shebang", .{pipeline.name});
                return error.MissingShebang;
            }
            break :inline_script script_str;
        },
        .file => |script_name| file_script: {
            const script_path = try project.locate_script(gpa, io, script_name) orelse {
                log(.spawn, .err, "weft folder not found, cannot run pipeline {s}", .{pipeline.name});
                return error.FileNotFound;
            };
            defer gpa.free(script_path);

            break :file_script project.dir.readFileAlloc(io, script_path, gpa, .limited(60 * 1024)) catch |err| {
                if (err == error.FileNotFound)
                    log(.spawn, .err, "Script {s} does not exist, cannot run pipeline {s}", .{ script_path, pipeline.name })
                else if (err == error.FileTooBig)
                    log(.spawn, .err, "Script {s} exceeds 60KB limit for pipeline {s}", .{ script_path, pipeline.name });
                return err;
            };
        },
        .nothing => null,
    };
    defer if (script_content) |s|
        gpa.free(s);

    const spec: Task.Spec = try .resolve_leaky(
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

    if (spec.inputs.len > 0)
        log(.spawn, .debug, "uploading {d} input(s) for '{s}' to '{s}'", .{ spec.inputs.len, step.pipeline, step.remote });
    for (spec.inputs) |input|
        try fetcher.upload(io, remote, input);

    const buffer = try gpa.alloc(u8, Connection.max_packet_size);
    defer gpa.free(buffer);

    try view.set_task(io, step.remote, step.pipeline, step.mode, .{ .status = .preparing });

    spawn_task: {
        const managed = try fetcher.clients.connect_blocking(io, remote.address);
        defer managed.release(io);
        const client = managed.inner;

        try client.conn.send_object(buffer, proto.Request, .task_spawn);
        try client.conn.send_object(buffer, proto.task.spawn.Req, .{
            .spec = spec,
        });

        const res = client.conn.recv_object_buf(
            buffer,
            proto.R(proto.task.spawn.Res),
        ) catch |err| {
            fail_step(gpa, io, depl, dep, view, project, step, @errorName(err), error.TaskSpawnRemoteError);
            return;
        };

        if (res) |_| {
            log(.spawn, .debug, "task '{s}' spawned on '{s}'", .{ step.pipeline, step.remote });
            try view.set_task(io, step.remote, step.pipeline, step.mode, .{ .status = .running });
        } else |err| {
            fail_step(gpa, io, depl, dep, view, project, step, @errorName(err), error.TaskSpawnRemoteError);
            return;
        }
        break :spawn_task;
    }
}
