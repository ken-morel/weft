const std = @import("std");

const domain = @import("../../domain/domain.zig");
const paths = @import("../../domain/paths.zig");
const proto = @import("../../domain/proto.zig");
const Task = @import("../../domain/Task.zig");
const Workspace = @import("../../domain/Workspace.zig");
const zoto = @import("zoto");
const Connection = @import("../../wire/Connection.zig");
const Crypt = @import("../../wire/Crypt.zig");
const Packer = @import("../../wire/Packer.zig");
const Pressor = @import("../../wire/Pressor.zig");
const transfer = @import("../../wire/transfer.zig");
const clinternal = @import("../clinternal.zig");
const Daemon = @import("../Daemon.zig");
const DaemonInstall = @import("../DaemonInstall.zig");
const Server = @import("../Server.zig");

pub fn has(daemon: *Daemon, client_key: Crypt.Key, conn: *Connection) proto.R(proto.artifact.has.Res) {
    const log = std.log.scoped(.handle_artifact_has);
    const gpa = daemon.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = daemon.io;

    const req = try conn.recvObject(alloc, proto.artifact.has.Req);
    if (!domain.isValidName(req.id.workspace, true) or !domain.isValidName(req.id.pipeline, true))
        return error.InvalidName;
    const perms = perms: {
        const client = (try daemon.clients.lock(io, .{ .key = client_key }, true)) orelse return error.Unauthorized;
        defer daemon.clients.release(io);
        break :perms client.workspace(req.id.workspace);
    };
    if (!perms.has(.artifact_pull) and !perms.has(.artifact_push))
        return error.Unauthorized;
    log.debug("has {s}/{s}/{d}?", .{ req.id.workspace, req.id.pipeline, req.id.deployment });

    return if (std.Io.Dir.cwd().access(
        io,
        try alloc.print(paths.artifact, req.id.wpd()),
        .{},
    )) |_|
        .{ .has = true }
    else |err| if (err == error.FileNotFound)
        .{ .has = false }
    else
        err;
}

pub fn pull(daemon: *Daemon, client_key: Crypt.Key, conn: *Connection) proto.R(proto.artifact.pull.Res) {
    const log = std.log.scoped(.handle_artifact_pull);
    const gpa = daemon.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const req = try conn.recvObject(alloc, proto.artifact.pull.Req);
    if (!domain.isValidName(req.id.workspace, true) or !domain.isValidName(req.id.pipeline, true))
        return error.InvalidName;
    const can_pull = can: {
        const client = (try daemon.clients.lock(daemon.io, .{ .key = client_key }, true)) orelse break :can false;
        defer daemon.clients.release(daemon.io);
        break :can client.workspace(req.id.workspace).has(.artifact_pull);
    };
    if (!can_pull)
        return error.Unauthorized;

    log.debug("pulling artifact {s}/{s}/{d}", .{ req.id.workspace, req.id.pipeline, req.id.deployment });

    const artifact_path = try alloc.print(paths.artifact, req.id.wpd());
    try std.Io.Dir.cwd().access(
        daemon.io,
        artifact_path,
        .{},
    );
    try transfer.push(gpa, daemon.io, conn, artifact_path, daemon.config.scale.compress, null);
    return .{};
}

pub fn push(daemon: *Daemon, client_key: Crypt.Key, conn: *Connection) proto.R(proto.artifact.push.Res) {
    const log = std.log.scoped(.handle_artifact_push);
    const gpa = daemon.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const req = try conn.recvObject(alloc, proto.artifact.push.Req);
    Workspace.validateWorkspaceName(req.id.workspace) catch return error.InvalidName;
    if (!domain.isValidName(req.id.pipeline, true))
        return error.InvalidName;
    const perms = perms: {
        const client = (try daemon.clients.lock(daemon.io, .{ .key = client_key }, true)) orelse return error.Unauthorized;
        defer daemon.clients.release(daemon.io);
        break :perms client.workspace(req.id.workspace);
    };
    if (!perms.has(.artifact_push))
        return error.Unauthorized;
    if (!try (Workspace{ .name = req.id.workspace }).exists(gpa, daemon.io) and !perms.has(.create))
        return error.Unauthorized;

    log.info("pushing artifact {s}/{s}/{d}", .{ req.id.workspace, req.id.pipeline, req.id.deployment });

    const artifact_path = try alloc.print(paths.artifact, req.id.wpd());
    var atomic = try domain.createDirAtomic(gpa, daemon.io, .cwd(), artifact_path);
    defer atomic.deinit(gpa, daemon.io);

    try transfer.pull(gpa, daemon.io, conn, atomic.staging_path, daemon.config.scale.decompress, null);

    //BUG: The artifact won't be available for a fracton of a second if it was already existing
    try atomic.replace(daemon.io);
    return .{};
}
