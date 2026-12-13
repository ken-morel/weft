const std = @import("std");

const Deployment = @import("../../client/Deployment.zig");
const domain = @import("../../domain/domain.zig");
const log = @import("../../domain/log.zig").log;
const paths = @import("../../domain/paths.zig");
const proto = @import("../../domain/proto.zig");
const Task = @import("../../domain/Task.zig");
const Workspace = @import("../../domain/Workspace.zig");
const supervisor = @import("../../supervisor/supervisor.zig");
const zoto = @import("../../util/zoto.zig");
const Connection = @import("../../wire/Connection.zig");
const Crypt = @import("../../wire/Crypt.zig");
const Packer = @import("../../wire/Packer.zig");
const Pressor = @import("../../wire/Pressor.zig");
const clinternal = @import("../clinternal.zig");
const Daemon = @import("../Daemon.zig");
const DaemonInstall = @import("../DaemonInstall.zig");
const Server = @import("../Server.zig");

pub fn poll(daemon: *Daemon, client_key: Crypt.Key, conn: *Connection, response_buf: []u8) proto.R(proto.task.poll.Res) {
    const cwd: std.Io.Dir = .cwd();
    const gpa = daemon.gpa;

    var barena: std.heap.ArenaAllocator = .init(gpa);
    defer barena.deinit();
    const balloc = barena.allocator();

    const io = daemon.io;

    while (try conn.recv_object(balloc, proto.task.poll.Req)) |req| {
        defer _ = barena.reset(.free_all);

        const id = req.task;
        if (!domain.is_valid_name(id.workspace, true) or !domain.is_valid_name(id.pipeline, false))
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
        if (req.include_limits and !can_monitor)
            return error.Unauthorized;

        const task: Task = .{ .id = id };

        const status = task.read_status(gpa, io) catch |err|
            if (err == error.FileNotFound) {
                try conn.send_object(
                    response_buf,
                    proto.R(proto.task.poll.Res),
                    .{
                        .task = req.task,
                        .logs = null,
                        .status = .not_found,
                        .usage = null,
                        .limits = null,
                    },
                );
                continue;
            } else return err;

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

            _ = try logs_file.readPositionalAll(io, buff, offset);
            const end_offset = offset + to_read;
            break :read_logs .{
                .data = buff,
                .end_offset = end_offset,
                .more = size -| end_offset,
            };
        } else null;

        const usage: ?Task.Usage = if (can_monitor) try task.usage(gpa, io) else null;
        const limits: ?Task.Limits = if (req.include_limits) task.limits(gpa, io) else null;

        try conn.send_object(response_buf, proto.R(proto.task.poll.Res), .{
            .task = req.task,
            .logs = logs,
            .status = status,
            .usage = usage,
            .limits = limits,
        });
    }

    return null;
}

pub fn kill(daemon: *Daemon, client_key: Crypt.Key, conn: *Connection) proto.R(proto.task.kill.Res) {
    var arena: std.heap.ArenaAllocator = .init(daemon.gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const req = try conn.recv_object(alloc, proto.task.kill.Req);
    if (!domain.is_valid_name(req.workspace, true) or !domain.is_valid_name(req.pipeline, false))
        return error.InvalidName;
    const can_kill = can: {
        const client = (try daemon.clients.lock(daemon.io, .{ .key = client_key }, true)) orelse break :can false;
        defer daemon.clients.release(daemon.io);
        break :can client.workspace(req.workspace).has(.task_kill);
    };
    if (!can_kill)
        return error.Unauthorized;
    log(.handle_task_kill, .info, "killing task {s}/{s}/{d}", .{ req.workspace, req.pipeline, req.deployment });
    const task: Task = .{ .id = .{
        .deployment = req.deployment,
        .pipeline = req.pipeline,
        .workspace = req.workspace,
    } };
    try task.kill(alloc, daemon.io);
    log(.handle_task_kill, .debug, "kill request complete", .{});
    return .{};
}

fn _cmp_deployment_gt(_: void, a: Deployment.Id, b: Deployment.Id) bool {
    return a.gt(b);
}

fn collect_active_deployments(
    gpa: std.mem.Allocator,
    alloc: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    workspace: []const u8,
) []const Deployment.Id {
    _ = cwd;
    var tasks = Task.iterate(io) catch return &.{};
    defer tasks.deinit(io);

    var active_deps: std.ArrayList(Deployment.Id) = .empty;
    while (tasks.next(io) catch null) |t| {
        if (!std.mem.eql(u8, t.id.workspace, workspace))
            continue;
        if (!(t.is_active(gpa, io) catch false))
            continue;
        active_deps.append(alloc, t.id.deployment) catch continue;
    }
    return active_deps.items;
}

fn prune_artifact(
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

    std.mem.sort(Deployment.Id, ids.items, {}, _cmp_deployment_gt);

    if (ids.items.len > keep_artifacts)
        for (ids.items[keep_artifacts..]) |old_id| {
            const is_active = for (active_deps) |ad| {
                if (ad.eql(old_id))
                    break true;
            } else false;
            if (is_active)
                continue;

            const name = old_id.to_string();
            log(.task_retention, .debug, "pruning old artifact dir {s}{s}", .{ parent_path, &name });
            parent_dir.deleteTree(io, &name) catch |err|
                log(.task_retention, .warn, "failed to prune artifact dir {s}{s}: {any}", .{ parent_path, &name, err });
        };
}

fn apply_retention(gpa: std.mem.Allocator, io: std.Io, spec: Task.Spec, retention: DaemonInstall.Retention) !void {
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
            const dep_id = try Deployment.Id.parse(entry.name);
            if (dep_id.eql(spec.id.deployment))
                continue;
            try ids.append(alloc, dep_id);
        }

        std.mem.sort(Deployment.Id, ids.items, {}, _cmp_deployment_gt);

        if (ids.items.len > keep_count)
            for (ids.items[keep_count..]) |old_id| {
                const old_task: Task = .{ .id = .{
                    .workspace = spec.id.workspace,
                    .pipeline = spec.id.pipeline,
                    .deployment = old_id,
                } };
                if (try old_task.is_active(gpa, io))
                    continue;

                const name = old_id.to_string();
                log(.task_retention, .debug, "pruning old task dir {s}{s}", .{ task_dir_path, &name });
                parent_dir.deleteTree(io, &name) catch |err|
                    log(.task_retention, .warn, "failed to prune task dir {s}{s}: {any}", .{ task_dir_path, &name, err });
                old_task.delete_active_link(gpa, io);
            };
    }

    const keep_artifacts: usize = retention.artifacts -| 1;
    const active_deps = collect_active_deployments(gpa, alloc, io, cwd, spec.id.workspace);

    for (spec.outputs) |output|
        try prune_artifact(gpa, alloc, io, cwd, spec.id.workspace, output, spec.id.deployment, keep_artifacts, active_deps);

    for (spec.inputs) |input|
        try prune_artifact(gpa, alloc, io, cwd, spec.id.workspace, input, spec.id.deployment, keep_artifacts, active_deps);
}

pub fn spawn(daemon: *Daemon, client_key: Crypt.Key, conn: *Connection) proto.R(proto.task.spawn.Res) {
    const gpa = daemon.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const spec = (try conn.recv_object(alloc, proto.task.spawn.Req)).spec;

    Workspace.validate_workspace_name(spec.id.workspace) catch return error.InvalidName;
    const auth = auth: {
        const client = (try daemon.clients.lock(daemon.io, .{ .key = client_key }, true)) orelse return error.Unauthorized;
        defer daemon.clients.release(daemon.io);
        break :auth .{
            .perms = client.workspace(spec.id.workspace),
            .host_mount = client.daemon.has(.host_mount),
        };
    };
    if (!auth.perms.has(.task_spawn))
        return error.Unauthorized;
    if (!try (Workspace{ .name = spec.id.workspace }).exists(gpa, daemon.io) and !auth.perms.has(.create))
        return error.Unauthorized;
    if (spec.sibling.then == .kill and !auth.perms.has(.task_kill))
        return error.Unauthorized;
    if (spec.restartable and !auth.perms.has(.task_restart))
        return error.Unauthorized;
    if (!domain.is_valid_name(spec.id.pipeline, false))
        return error.InvalidName;
    for (spec.inputs) |inp|
        if (!domain.is_valid_name(inp, true))
            return error.InvalidName;
    for (spec.outputs) |out|
        if (!domain.is_valid_name(out, false))
            return error.InvalidName;
    for (spec.keep) |k| {
        if (!domain.is_valid_name(k.@"0", false))
            return error.InvalidName;
        if (!domain.is_safe_rel_path(k.@"1"))
            return error.InvalidPath;
    }
    for (spec.tune.io.mount) |m| {
        if (!domain.is_safe_rel_path(m.@"0"))
            return error.InvalidPath;
        if (m.@"1" != .tmpfs) {
            if (std.fs.path.isAbsolute(m.@"2")) {
                if (!domain.is_safe_abs_path(m.@"2"))
                    return error.InvalidPath;
                if (!auth.host_mount)
                    return error.Unauthorized;
            } else if (!domain.is_safe_rel_path(m.@"2"))
                return error.InvalidPath;
        }
    }

    const task: Task = .{ .id = spec.id };

    log(.handle_task_spawn, .info, "spawning task {s}/{s}/{d}", .{ task.id.workspace, task.id.pipeline, task.id.deployment });

    try apply_retention(gpa, daemon.io, spec, daemon.config.retention);

    const task_dir = try gpa.print(paths.task, task.id.wpd());
    defer gpa.free(task_dir);
    try std.Io.Dir.cwd().createDirPath(daemon.io, task_dir);
    log(.handle_task_spawn, .debug, "created task dir {s}", .{task_dir});

    const status_path = try gpa.print(paths.task_status, task.id.wpd());
    defer gpa.free(status_path);
    std.Io.Dir.cwd().deleteFile(daemon.io, status_path) catch {};

    const log_path = try gpa.print(paths.task_log, task.id.wpd());
    defer gpa.free(log_path);
    std.Io.Dir.cwd().deleteFile(daemon.io, log_path) catch {};

    try task.write_spec(gpa, daemon.io, spec);

    try supervisor.spawn_supervisor(gpa, daemon.io, task.id, daemon.config.isolate, daemon.world);

    var timeout: i16 = 60;
    return while (timeout >= 0) : (timeout -= 1)
        if (task.read_status(gpa, daemon.io)) |_|
            break .{}
        else |e| if (e == error.Canceled)
            break e
        else
            try daemon.io.sleep(.fromSeconds(1), .awake)
    else
        error.SpawnTimedout;
}
