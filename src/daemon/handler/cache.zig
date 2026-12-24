const std = @import("std");
const race = @import("race");

const domain = @import("../../domain/domain.zig");
const paths = @import("../../domain/paths.zig");
const proto = @import("../../domain/proto.zig");
const Workspace = @import("../../domain/Workspace.zig");
const Connection = @import("../../wire/Connection.zig");
const Crypt = @import("../../wire/Crypt.zig");
const transfer = @import("../../wire/transfer.zig");
const Daemon = @import("../Daemon.zig");

pub fn has(daemon: *Daemon, resp_ara: std.mem.Allocator, client_key: Crypt.Key, conn: *Connection) !proto.Rm(proto.cache.has.Res) {
    const log = std.log.scoped(.handle_cache_has);
    const gpa = daemon.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = daemon.io;

    const req = try conn.recvObject(alloc, proto.cache.has.Req);
    if (!domain.isValidName(req.id.workspace, true) or !domain.isValidName(req.id.name, false))
        return .{ .err = .take("InvalidName", "invalid workspace or cache name") };
    const perms = perms: {
        const client = (try daemon.clients.lock(io, .{ .key = client_key }, true)) orelse
            return .{ .err = .take("Unauthorized", "client key not recognized") };
        defer daemon.clients.release(io);
        break :perms client.workspace(req.id.workspace);
    };
    if (!perms.has(.cache_pull) and !perms.has(.cache_push))
        return .{ .err = .take("Unauthorized", try resp_ara.print("not authorized to access cache in workspace '{s}'", .{req.id.workspace})) };
    log.debug("has cache {s}/{s}?", .{ req.id.workspace, req.id.name });

    const cache_path = try alloc.print(paths.keep, .{ req.id.workspace, req.id.name });
    return if (std.Io.Dir.cwd().access(io, cache_path, .{})) |_|
        .{ .ok = .{ .has = true } }
    else |err| if (err == error.FileNotFound)
        .{ .ok = .{ .has = false } }
    else
        err;
}

pub fn pull(daemon: *Daemon, resp_ara: std.mem.Allocator, client_key: Crypt.Key, conn: *Connection) !proto.Rm(proto.cache.pull.Res) {
    const log = std.log.scoped(.handle_cache_pull);
    const gpa = daemon.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const req = try conn.recvObject(alloc, proto.cache.pull.Req);
    if (!domain.isValidName(req.id.workspace, true) or !domain.isValidName(req.id.name, false))
        return .{ .err = .take("InvalidName", "invalid workspace or cache name") };
    const can_pull = can: {
        const client = (try daemon.clients.lock(daemon.io, .{ .key = client_key }, true)) orelse break :can false;
        defer daemon.clients.release(daemon.io);
        break :can client.workspace(req.id.workspace).has(.cache_pull);
    };
    if (!can_pull)
        return .{ .err = .take("Unauthorized", try resp_ara.print("not authorized to pull cache from workspace '{s}'", .{req.id.workspace})) };

    log.info("pulling cache {s}/{s}", .{ req.id.workspace, req.id.name });

    const cache_path = try alloc.print(paths.keep, .{ req.id.workspace, req.id.name });
    std.Io.Dir.cwd().access(
        daemon.io,
        cache_path,
        .{},
    ) catch |err|
        if (err == error.FileNotFound)
            return .{ .err = .take("FileNotFound", try resp_ara.print("cache '{s}/{s}' not found", .{ req.id.workspace, req.id.name })) }
        else
            return err;
    try transfer.push(gpa, daemon.io, conn, cache_path, daemon.config.clone(daemon.io).scale.compress, null);
    return .{ .ok = .{} };
}

pub fn push(daemon: *Daemon, resp_ara: std.mem.Allocator, client_key: Crypt.Key, conn: *Connection) !proto.Rm(proto.cache.push.Res) {
    const log = std.log.scoped(.handle_cache_push);
    const gpa = daemon.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const req = try conn.recvObject(alloc, proto.cache.push.Req);
    Workspace.validateWorkspaceName(req.id.workspace) catch
        return .{ .err = .take("InvalidName", try resp_ara.print("invalid workspace name '{s}'", .{req.id.workspace})) };
    if (!domain.isValidName(req.id.name, false))
        return .{ .err = .take("InvalidName", try resp_ara.print("invalid cache name '{s}'", .{req.id.name})) };
    const perms = perms: {
        const client = (try daemon.clients.lock(daemon.io, .{ .key = client_key }, true)) orelse
            return .{ .err = .take("Unauthorized", "client key not recognized") };
        defer daemon.clients.release(daemon.io);
        break :perms client.workspace(req.id.workspace);
    };
    if (!perms.has(.cache_push))
        return .{ .err = .take("Unauthorized", try resp_ara.print("not authorized to push cache to workspace '{s}'", .{req.id.workspace})) };
    if (!try (Workspace{ .name = req.id.workspace }).exists(gpa, daemon.io) and !perms.has(.create))
        return .{ .err = .take("Unauthorized", try resp_ara.print("not authorized to create workspace '{s}'", .{req.id.workspace})) };

    log.info("pushing cache {s}/{s}", .{ req.id.workspace, req.id.name });

    const cache_path = try alloc.print(paths.keep, .{ req.id.workspace, req.id.name });
    var atomic = try race.createDirAtomic(gpa, daemon.io, .cwd(), cache_path);
    defer atomic.deinit(gpa, daemon.io);

    try transfer.pull(gpa, daemon.io, conn, atomic.staging_path, daemon.config.clone(daemon.io).scale.decompress, null);
    try atomic.replace(daemon.io);
    return .{ .ok = .{} };
}
