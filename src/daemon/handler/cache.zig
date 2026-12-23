const std = @import("std");

const domain = @import("../../domain/domain.zig");
const paths = @import("../../domain/paths.zig");
const proto = @import("../../domain/proto.zig");
const Workspace = @import("../../domain/Workspace.zig");
const Connection = @import("../../wire/Connection.zig");
const Crypt = @import("../../wire/Crypt.zig");
const transfer = @import("../../wire/transfer.zig");
const Daemon = @import("../Daemon.zig");

pub fn has(daemon: *Daemon, client_key: Crypt.Key, conn: *Connection) !proto.Rm(proto.cache.has.Res) {
    const log = std.log.scoped(.handle_cache_has);
    const gpa = daemon.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = daemon.io;

    const req = try conn.recvObject(alloc, proto.cache.has.Req);
    if (!domain.isValidName(req.id.workspace, true) or !domain.isValidName(req.id.name, false))
        return error.InvalidName;
    const perms = perms: {
        const client = (try daemon.clients.lock(io, .{ .key = client_key }, true)) orelse return error.Unauthorized;
        defer daemon.clients.release(io);
        break :perms client.workspace(req.id.workspace);
    };
    if (!perms.has(.cache_pull) and !perms.has(.cache_push))
        return error.Unauthorized;
    log.debug("has cache {s}/{s}?", .{ req.id.workspace, req.id.name });

    const cache_path = try alloc.print(paths.keep, .{ req.id.workspace, req.id.name });
    return if (std.Io.Dir.cwd().access(io, cache_path, .{})) |_|
        .{ .ok = .{ .has = true } }
    else |err| if (err == error.FileNotFound)
        .{ .ok = .{ .has = false } }
    else
        err;
}

pub fn pull(daemon: *Daemon, client_key: Crypt.Key, conn: *Connection) !proto.Rm(proto.cache.pull.Res) {
    const log = std.log.scoped(.handle_cache_pull);
    const gpa = daemon.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const req = try conn.recvObject(alloc, proto.cache.pull.Req);
    if (!domain.isValidName(req.id.workspace, true) or !domain.isValidName(req.id.name, false))
        return error.InvalidName;
    const can_pull = can: {
        const client = (try daemon.clients.lock(daemon.io, .{ .key = client_key }, true)) orelse break :can false;
        defer daemon.clients.release(daemon.io);
        break :can client.workspace(req.id.workspace).has(.cache_pull);
    };
    if (!can_pull)
        return error.Unauthorized;

    log.info("pulling cache {s}/{s}", .{ req.id.workspace, req.id.name });

    const cache_path = try alloc.print(paths.keep, .{ req.id.workspace, req.id.name });
    try std.Io.Dir.cwd().access(
        daemon.io,
        cache_path,
        .{},
    );
    try transfer.push(gpa, daemon.io, conn, cache_path, daemon.config.scale.compress, null);
    return .{ .ok = .{} };
}

pub fn push(daemon: *Daemon, client_key: Crypt.Key, conn: *Connection) !proto.Rm(proto.cache.push.Res) {
    const log = std.log.scoped(.handle_cache_push);
    const gpa = daemon.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const req = try conn.recvObject(alloc, proto.cache.push.Req);
    Workspace.validateWorkspaceName(req.id.workspace) catch return error.InvalidName;
    if (!domain.isValidName(req.id.name, false))
        return error.InvalidName;
    const perms = perms: {
        const client = (try daemon.clients.lock(daemon.io, .{ .key = client_key }, true)) orelse return error.Unauthorized;
        defer daemon.clients.release(daemon.io);
        break :perms client.workspace(req.id.workspace);
    };
    if (!perms.has(.cache_push))
        return error.Unauthorized;
    if (!try (Workspace{ .name = req.id.workspace }).exists(gpa, daemon.io) and !perms.has(.create))
        return error.Unauthorized;

    log.info("pushing cache {s}/{s}", .{ req.id.workspace, req.id.name });

    const cache_path = try alloc.print(paths.keep, .{ req.id.workspace, req.id.name });
    var atomic = try domain.createDirAtomic(gpa, daemon.io, .cwd(), cache_path);
    defer atomic.deinit(gpa, daemon.io);

    try transfer.pull(gpa, daemon.io, conn, atomic.staging_path, daemon.config.scale.decompress, null);
    try atomic.replace(daemon.io);
    return .{ .ok = .{} };
}
