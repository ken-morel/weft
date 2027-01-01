const std = @import("std");

const errs = @import("errs");
const zoto = @import("zoto");

const Deployment = @import("../../client/Deployment.zig");
const domain = @import("../../domain/domain.zig");
const paths = @import("../../domain/paths.zig");
const proto = @import("../../domain/proto.zig");
const Scope = @import("../../domain/Scope.zig");
const Task = @import("../../domain/Task.zig");
const Workspace = @import("../../domain/Workspace.zig");
const supervisor = @import("../../supervisor/supervisor.zig");
const Connection = @import("../../wire/Connection.zig");
const Crypt = @import("../../wire/Crypt.zig");
const Packer = @import("../../wire/Packer.zig");
const Pressor = @import("../../wire/Pressor.zig");
const clinternal = @import("../clinternal.zig");
const Daemon = @import("../Daemon.zig");
const DaemonInstall = @import("../DaemonInstall.zig");
const Server = @import("../Server.zig");

pub fn poll(daemon: *Daemon, client_key: Crypt.Key, conn: *Connection, response_buf: []u8) !proto.Rm(proto.task.poll.Res) {
    const cwd: std.Io.Dir = .cwd();
    const gpa = daemon.gpa;

    var barena: std.heap.ArenaAllocator = .init(gpa);
    defer barena.deinit();
    const balloc = barena.allocator();

    const io = daemon.io;

    while (try conn.recvObject(balloc, proto.task.poll.Req)) |req| {
        defer _ = barena.reset(.free_all);

        const id = req.task;
        if (!domain.isValidName(id.workspace, true) or !domain.isValidName(id.pipeline, false))
            return error.InvalidName;

        const perms = perms: {
            const client = (try daemon.clients.lock(io, .{ .key = client_key }, true)) orelse return error.Unauthorized;
            defer daemon.clients.release(io);
            break :perms client.workspace(id.workspace);
        };
        const can_logs = perms.has(.task_logs);
        const can_monitor = perms.has(.task_monitor);
        const can_spawn = perms.has(.task_spawn);
        if (!can_logs and !can_monitor and !can_spawn)
            return error.Unauthorized;
        if (req.logs_offset != null and !can_logs)
            return error.Unauthorized;
        if ((req.include_limits or req.include_info) and !can_monitor)
            return error.Unauthorized;

        const task: Task = .{ .id = id };

        const raw_status = task.readStatus(gpa, io) catch |err|
            if (err == error.FileNotFound) {
                try conn.sendObject(
                    response_buf,
                    proto.Rm(proto.task.poll.Res),
                    .{ .ok = .{
                        .task = req.task,
                        .logs = null,
                        .status = .not_found,
                        .status_time = null,
                        .usage = null,
                        .limits = null,
                        .info = null,
                    } },
                );
                continue;
            } else return err;

        const status: Task.Status = if (raw_status.isActive() and !(try task.isActive(gpa, io)))
            .{ .failed = error.TaskSpawnFailed }
        else
            raw_status;

        const logs: ?proto.task.poll.Logs = if (req.logs_offset) |offset| read_logs: {
            const logs_file = cwd.openFile(
                io,
                try balloc.print(paths.task_log, id.wpd()),
                .{},
            ) catch |err| {
                if (err == error.FileNotFound)
                    break :read_logs null
                else
                    return err;
            };
            defer logs_file.close(io);

            const size = try logs_file.length(io);
            if (size <= offset)
                break :read_logs .{
                    .data = &.{},
                    .end_offset = size,
                    .more = 0,
                };

            const to_read = @min(size - offset, 3 << 10);
            const buff = try balloc.alloc(u8, to_read);

            const n = try logs_file.readPositionalAll(io, buff, offset);
            const end_offset = offset + n;
            break :read_logs .{
                .data = buff[0..n],
                .end_offset = end_offset,
                .more = size -| end_offset,
            };
        } else null;

        const status_time: ?std.Io.Timestamp = if (can_monitor) status_time: {
            const log = std.log.scoped(.handle_task_poll);
            const status_path = try balloc.print(paths.task_status, id.wpd());
            break :status_time if (try errs.warnIgnore(log, cwd.statFile(io, status_path, .{}), error{FileNotFound}, "failed to stat status for {f}", .{id})) |st|
                st.mtime
            else
                null;
        } else null;
        const usage: ?Task.Usage = if (can_monitor)
            (try errs.warn(std.log.scoped(.handle_task_poll), task.usage(gpa, io), "failed to read usage for {f}", .{id})) orelse null
        else
            null;
        const limits: ?Task.Limits = if (req.include_limits)
            (try errs.warn(std.log.scoped(.handle_task_poll), task.limits(gpa, io), "failed to read limits for {f}", .{id})) orelse null
        else
            null;
        const info: ?proto.task.poll.Info = if (req.include_info) info: {
            const log = std.log.scoped(.handle_task_poll);
            const world = try errs.warnIgnore(log, task.readWorld(gpa, io), error{FileNotFound}, "failed to read world for {f}", .{id});
            const spec_path = try balloc.print(paths.task_spec, id.wpd());
            const started: ?std.Io.Timestamp = if (try errs.warnIgnore(log, cwd.statFile(io, spec_path, .{}), error{FileNotFound}, "failed to stat spec for {f}", .{id})) |st|
                st.mtime
            else
                null;
            const maybe_spec = try errs.warnIgnore(log, task.readSpec(gpa, balloc, io), error{FileNotFound}, "failed to read spec for {f}", .{id});
            break :info .{
                .world = world,
                .daemon_version = domain.version_short,

                .started = started,

                .timeout = if (maybe_spec) |s|
                    s.timeout
                else
                    null,

                .mode = if (maybe_spec) |s|
                    s.mode
                else
                    "",

                .is_service = if (maybe_spec) |s|
                    s.service != null
                else
                    false,

                .restartable = if (maybe_spec) |s|
                    s.restartable
                else
                    false,
            };
        } else null;

        try conn.sendObject(response_buf, proto.Rm(proto.task.poll.Res), .{ .ok = .{
            .task = req.task,
            .logs = logs,
            .status = status,
            .status_time = status_time,
            .usage = usage,
            .limits = limits,
            .info = info,
        } });
    }

    return .{ .ok = null };
}

pub fn kill(daemon: *Daemon, ara: std.mem.Allocator, client_key: Crypt.Key, conn: *Connection) !proto.Rm(proto.task.kill.Res) {
    const log = std.log.scoped(.handle_task_kill);
    var arena: std.heap.ArenaAllocator = .init(daemon.gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const req = try conn.recvObject(alloc, proto.task.kill.Req);
    if (!domain.isValidName(req.workspace, true) or !domain.isValidName(req.pipeline, false))
        return .{ .err = .take("InvalidName", "invalid workspace or pipeline name") };
    const can_kill, const name = can: {
        const client = (try daemon.clients.lock(daemon.io, .{ .key = client_key }, true)) orelse break :can .{ false, null };
        defer daemon.clients.release(daemon.io);
        break :can .{ client.workspace(req.workspace).has(.task_kill), try alloc.dupe(u8, client.name) };
    };
    if (!can_kill)
        return .{ .err = .take("Unauthorized", try ara.print("client '{s}' is not authorized to perform .task_kill in '{s}'", .{ name orelse "nobody", req.workspace })) };
    const task: Task = .{ .id = .{
        .deployment = req.deployment,
        .pipeline = req.pipeline,
        .workspace = req.workspace,
    } };
    log.info("killing task {f}", .{task.id});
    try task.kill(alloc, daemon.io);
    log.debug("kill request complete", .{});
    return .{ .ok = .{} };
}

fn cmpDeploymentGt(_: void, a: Deployment.Id, b: Deployment.Id) bool {
    return a.gt(b);
}

fn collectActiveDeployments(
    gpa: std.mem.Allocator,
    alloc: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    workspace: []const u8,
) ![]const Deployment.Id {
    _ = cwd;
    var tasks = (try errs.ignore(Task.iterate(io), error{FileNotFound})) orelse return &.{};
    defer tasks.deinit(io);

    var active_deps: std.ArrayList(Deployment.Id) = .empty;
    while (try tasks.next(io)) |t| {
        if (!std.mem.eql(u8, t.id.workspace, workspace))
            continue;
        if (!(try t.isActive(gpa, io)))
            continue;
        try active_deps.append(alloc, t.id.deployment);
    }
    return active_deps.items;
}

fn pruneArtifact(
    gpa: std.mem.Allocator,
    alloc: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    workspace: []const u8,
    artifact_name: []const u8,
    current_dep: Deployment.Id,
    keep_artifacts: usize,
    active_deps: []const Deployment.Id,
) !void {
    const log = std.log.scoped(.task_retention);
    const artifact_path = try gpa.print(paths.artifact, .{ workspace, artifact_name, current_dep });
    defer gpa.free(artifact_path);
    const parent_path = std.fs.path.dirname(artifact_path) orelse unreachable;

    var parent_dir = cwd.openDir(io, parent_path, .{ .iterate = true }) catch |err|
        if (err != error.FileNotFound)
            return err
        else
            return;
    defer parent_dir.close(io);

    var ids: std.ArrayList(Deployment.Id) = .empty;
    var iter = parent_dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .directory)
            continue;
        const dep_id = Deployment.Id.parse(entry.name) catch continue;
        if (dep_id.eql(current_dep))
            continue;
        try ids.append(alloc, dep_id);
    }

    std.mem.sort(Deployment.Id, ids.items, {}, cmpDeploymentGt);

    if (ids.items.len > keep_artifacts)
        for (ids.items[keep_artifacts..]) |old_id| {
            const is_active = for (active_deps) |ad| {
                if (ad.eql(old_id))
                    break true;
            } else false;
            if (is_active)
                continue;

            const name = old_id.toString();
            log.debug("pruning old artifact dir {s}{s}", .{ parent_path, &name });
            parent_dir.deleteTree(io, &name) catch |err| {
                if (err == error.Canceled)
                    return error.Canceled;
                log.warn("failed to prune artifact dir {s}{s}: {any}", .{ parent_path, &name, err });
            };
        };
}

fn applyRetention(gpa: std.mem.Allocator, io: std.Io, spec: Task.Spec, retention: DaemonInstall.Retention) !void {
    const log = std.log.scoped(.task_retention);
    const cwd: std.Io.Dir = .cwd();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const task: Task = .{ .id = spec.id };

    prune_tasks: {
        const keep_count: usize = if (retention.archive > 0)
            retention.archive - 1
        else
            0;
        const task_path = try gpa.print(paths.task, task.id.wpd());
        defer gpa.free(task_path);
        const task_dir_path = std.fs.path.dirname(task_path) orelse unreachable;

        var parent_dir = cwd.openDir(
            io,
            task_dir_path,
            .{ .iterate = true },
        ) catch |err|
            if (err == error.FileNotFound)
                break :prune_tasks
            else
                return err;
        defer parent_dir.close(io);

        var ids: std.ArrayList(Deployment.Id) = .empty;
        var iter = parent_dir.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind != .directory)
                continue;
            const dep_id = Deployment.Id.parse(entry.name) catch continue;
            if (dep_id.eql(spec.id.deployment))
                continue;
            try ids.append(alloc, dep_id);
        }

        std.mem.sort(Deployment.Id, ids.items, {}, cmpDeploymentGt);

        if (ids.items.len > keep_count)
            for (ids.items[keep_count..]) |old_id| {
                const old_task: Task = .{ .id = .{
                    .workspace = spec.id.workspace,
                    .pipeline = spec.id.pipeline,
                    .deployment = old_id,
                } };
                if (try old_task.isActive(gpa, io))
                    continue;

                const name = old_id.toString();
                log.debug("pruning old task dir {s}{s}", .{ task_dir_path, &name });
                parent_dir.deleteTree(io, &name) catch |err| {
                    if (err == error.Canceled)
                        return error.Canceled;
                    log.warn("failed to prune task dir {s}{s}: {any}", .{ task_dir_path, &name, err });
                };
                old_task.deleteActiveLink(gpa, io);
            };
    }

    const keep_artifacts: usize = retention.artifacts -| 1;
    const active_deps = try collectActiveDeployments(gpa, alloc, io, cwd, spec.id.workspace);

    for (spec.outputs) |output|
        try pruneArtifact(gpa, alloc, io, cwd, spec.id.workspace, output, spec.id.deployment, keep_artifacts, active_deps);

    for (spec.inputs) |input|
        try pruneArtifact(gpa, alloc, io, cwd, spec.id.workspace, input, spec.id.deployment, keep_artifacts, active_deps);
}

pub fn spawn(daemon: *Daemon, ara: std.mem.Allocator, client_key: Crypt.Key, conn: *Connection) !proto.Rm(proto.task.spawn.Res) {
    const log = std.log.scoped(.handle_task_spawn);
    const gpa = daemon.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const plan = (try conn.recvObject(alloc, proto.task.spawn.Req)).plan;

    Workspace.validateWorkspaceName(plan.base.id.workspace) catch
        return .{ .err = .take("InvalidName", try ara.print("invalid workspace name '{s}'", .{plan.base.id.workspace})) };
    const auth = auth: {
        const client = (try daemon.clients.lock(daemon.io, .{ .key = client_key }, true)) orelse
            return .{ .err = .take("Unauthorized", "client key not recognized") };
        defer daemon.clients.release(daemon.io);
        break :auth .{
            .name = try alloc.dupe(u8, client.name),
            .perms = client.workspace(plan.base.id.workspace),
            .host_mount = client.daemon.has(.host_mount),
            .plugin_call = client.daemon.has(.plugin_call),
        };
    };
    if (plan.calls.len > 0 and !auth.plugin_call)
        return .{ .err = .take("Unauthorized", try ara.print("client '{s}' lacks .plugin_call permission", .{auth.name})) };
    if (!auth.perms.has(.task_spawn))
        return .{ .err = .take("Unauthorized", try ara.print("client '{s}' lacks .task_spawn permission in workspace '{s}'", .{ auth.name, plan.base.id.workspace })) };
    if (!try (Workspace{ .name = plan.base.id.workspace }).exists(gpa, daemon.io) and !auth.perms.has(.create))
        return .{ .err = .take("Unauthorized", try ara.print("client '{s}' lacks .create permission for workspace '{s}'", .{ auth.name, plan.base.id.workspace })) };
    if (plan.base.sibling.then == .kill and !auth.perms.has(.task_kill))
        return .{ .err = .take("Unauthorized", try ara.print("client '{s}' lacks .task_kill permission in workspace '{s}'", .{ auth.name, plan.base.id.workspace })) };
    if (plan.base.restartable and !auth.perms.has(.task_restart))
        return .{ .err = .take("Unauthorized", try ara.print("client '{s}' lacks .task_restart permission in workspace '{s}'", .{ auth.name, plan.base.id.workspace })) };
    if (!domain.isValidName(plan.base.id.pipeline, false))
        return .{ .err = .take("InvalidName", try ara.print("invalid pipeline name '{s}'", .{plan.base.id.pipeline})) };
    for (plan.base.inputs) |inp|
        if (!domain.isValidName(inp, true))
            return .{ .err = .take("InvalidName", try ara.print("invalid input name '{s}'", .{inp})) };
    for (plan.base.outputs) |out|
        if (!domain.isValidName(out, false))
            return .{ .err = .take("InvalidName", try ara.print("invalid output name '{s}'", .{out})) };
    for (plan.base.keep) |k| {
        if (!domain.isValidName(k.@"0", false))
            return .{ .err = .take("InvalidName", try ara.print("invalid keep name '{s}'", .{k.@"0"})) };
        if (!domain.isSafeRelPath(k.@"1"))
            return .{ .err = .take("InvalidPath", try ara.print("unsafe keep path '{s}'", .{k.@"1"})) };
    }
    for (plan.base.mounts) |m| {
        if (!domain.isSafeRelPath(m.@"0"))
            return .{ .err = .take("InvalidPath", try ara.print("unsafe mount target '{s}'", .{m.@"0"})) };
        if (m.@"1" != .tmpfs) {
            if (std.fs.path.isAbsolute(m.@"2")) {
                if (!domain.isSafeAbsPath(m.@"2"))
                    return .{ .err = .take("InvalidPath", try ara.print("unsafe host mount source '{s}'", .{m.@"2"})) };
                if (!auth.host_mount)
                    return .{ .err = .take("Unauthorized", try ara.print("client '{s}' lacks .host_mount permission", .{auth.name})) };
            } else if (!domain.isSafeRelPath(m.@"2"))
                return .{ .err = .take("InvalidPath", try ara.print("unsafe mount source '{s}'", .{m.@"2"})) };
        }
    }

    const spec = spec: {
        if (plan.calls.len == 0 and plan.links.vars.items.len == 0 and plan.links.vars_from.len == 0 and plan.links.pkgs.len == 0 and plan.links.paths.len == 0 and plan.links.mounts.len == 0)
            break :spec plan.base;

        var scope: Scope = .empty;
        for (plan.calls) |call| {
            const in_ns = try scope.applyLinksLeaky(alloc, call.literal, .{ .vars = call.vars });
            const started: std.Io.Timestamp = .now(daemon.io, .awake);
            const resp = daemon.plugins.pluginCallLeaky(alloc, daemon.io, plan.base.id, call.call, in_ns) catch |err| {
                if (err == error.Canceled)
                    return error.Canceled;
                return .{ .err = .take(@errorName(err), try ara.print("plugin call '{s}' failed", .{call.call})) };
            };
            log.debug("Plugin call '{s}' done in {d}ms", .{ call.call, started.untilNow(daemon.io, .real).toMilliseconds() });
            switch (resp) {
                .ok => |res| try scope.put(alloc, call.bind, res.namespace),
                .err => |err| return .{ .err = try err.dupe(ara) },
            }
        }

        const base_ns = try plan.base.toNamespaceLeaky(alloc);
        const final_ns = try scope.applyLinksLeaky(alloc, base_ns, plan.links);
        break :spec try plan.base.fromNamespaceLeaky(alloc, final_ns);
    };

    for (spec.mounts) |m| {
        if (!domain.isSafeRelPath(m.@"0"))
            return .{ .err = .take("InvalidPath", try ara.print("unsafe mount target '{s}'", .{m.@"0"})) };
        if (m.@"1" != .tmpfs) {
            if (std.fs.path.isAbsolute(m.@"2")) {
                if (!domain.isSafeAbsPath(m.@"2"))
                    return .{ .err = .take("InvalidPath", try ara.print("unsafe host mount source '{s}'", .{m.@"2"})) };
            } else if (!domain.isSafeRelPath(m.@"2"))
                return .{ .err = .take("InvalidPath", try ara.print("unsafe mount source '{s}'", .{m.@"2"})) };
        }
    }

    const task: Task = .{ .id = spec.id };

    {
        try daemon.spawn_lock.lock(daemon.io);
        defer daemon.spawn_lock.unlock(daemon.io);

        if (try task.isActive(gpa, daemon.io))
            return .{ .err = .take("TaskAlreadyRunning", try ara.print("task '{f}' is already running", .{task.id})) };

        log.debug("notifying plugins for spawn task {f}", .{task.id});
        try daemon.plugins.notifyTaskSpawn(daemon.io, spec);

        const config = daemon.config.clone(daemon.io);

        try applyRetention(gpa, daemon.io, spec, config.retention);

        const task_dir = try gpa.print(paths.task, task.id.wpd());
        defer gpa.free(task_dir);
        _ = try errs.ignore(std.Io.Dir.cwd().deleteTree(daemon.io, task_dir), error{FileNotFound});
        try std.Io.Dir.cwd().createDirPath(daemon.io, task_dir);
        log.debug("created task dir {s}", .{task_dir});

        try task.writeSpec(gpa, daemon.io, spec);

        try supervisor.spawnSupervisor(gpa, daemon.io, task.id, config.isolate, config.scale.max_nix_downloads, config.retention.keep_nar, daemon.world);
    }

    return if (try task.pollStatus(gpa, daemon.io, null, .fromMilliseconds(50), .fromSeconds(60))) |_|
        .{ .ok = .{} }
    else
        .{ .err = .take("SpawnTimedout", "spawned task supervisor but timed out waiting for task status") };
}
