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

pub fn has(daemon: *Daemon, resp_ara: std.mem.Allocator, client_key: Crypt.Key, conn: *Connection) !proto.Rm(proto.artifact.has.Res) {
    const log = std.log.scoped(.handle_artifact_has);
    const gpa = daemon.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = daemon.io;

    const req = try conn.recvObject(alloc, proto.artifact.has.Req);
    if (!domain.isValidName(req.id.workspace, true) or !domain.isValidName(req.id.pipeline, true))
        return .{ .err = .take("InvalidName", "invalid workspace or artifact name") };
    const perms = perms: {
        const client = (try daemon.clients.lock(io, .{ .key = client_key }, true)) orelse
            return .{ .err = .take("Unauthorized", "client key not recognized") };
        defer daemon.clients.release(io);
        break :perms client.workspace(req.id.workspace);
    };
    if (!perms.has(.artifact_pull) and !perms.has(.artifact_push))
        return .{ .err = .take("Unauthorized", try resp_ara.print("not authorized to access artifacts in workspace '{s}'", .{req.id.workspace})) };
    log.debug("has {s}/{s}/{d}?", .{ req.id.workspace, req.id.pipeline, req.id.deployment });

    return if (std.Io.Dir.cwd().access(
        io,
        try alloc.print(paths.artifact, req.id.wpd()),
        .{},
    )) |_|
        .{ .ok = .{ .has = true } }
    else |err| if (err == error.FileNotFound)
        .{ .ok = .{ .has = false } }
    else
        err;
}

pub fn pull(daemon: *Daemon, resp_ara: std.mem.Allocator, client_key: Crypt.Key, conn: *Connection) !proto.Rm(proto.artifact.pull.Res) {
    const log = std.log.scoped(.handle_artifact_pull);
    const gpa = daemon.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const req = try conn.recvObject(alloc, proto.artifact.pull.Req);
    if (!domain.isValidName(req.id.workspace, true) or !domain.isValidName(req.id.pipeline, true))
        return .{ .err = .take("InvalidName", "invalid workspace or artifact name") };
    const can_pull = can: {
        const client = (try daemon.clients.lock(daemon.io, .{ .key = client_key }, true)) orelse break :can false;
        defer daemon.clients.release(daemon.io);
        break :can client.workspace(req.id.workspace).has(.artifact_pull);
    };
    if (!can_pull)
        return .{ .err = .take("Unauthorized", try resp_ara.print("not authorized to pull artifacts from workspace '{s}'", .{req.id.workspace})) };

    log.debug("pulling artifact {s}/{s}/{d}", .{ req.id.workspace, req.id.pipeline, req.id.deployment });

    const artifact_path = try alloc.print(paths.artifact, req.id.wpd());
    std.Io.Dir.cwd().access(
        daemon.io,
        artifact_path,
        .{},
    ) catch |err|
        if (err == error.FileNotFound)
            return .{ .err = .take("FileNotFound", try resp_ara.print("artifact '{f}' not found", .{req.id})) }
        else
            return err;

    try transfer.push(gpa, daemon.io, conn, artifact_path, daemon.config.copy(daemon.io).scale.compress, null);
    return .{ .ok = .{} };
}

pub fn push(daemon: *Daemon, resp_ara: std.mem.Allocator, client_key: Crypt.Key, conn: *Connection) !proto.Rm(proto.artifact.push.Res) {
    const log = std.log.scoped(.handle_artifact_push);
    const gpa = daemon.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const req = try conn.recvObject(alloc, proto.artifact.push.Req);
    Workspace.validateWorkspaceName(req.id.workspace) catch
        return .{ .err = .take("InvalidName", try resp_ara.print("invalid workspace name '{s}'", .{req.id.workspace})) };
    if (!domain.isValidName(req.id.pipeline, true))
        return .{ .err = .take("InvalidName", try resp_ara.print("invalid artifact name '{s}'", .{req.id.pipeline})) };
    const perms = perms: {
        const client = (try daemon.clients.lock(daemon.io, .{ .key = client_key }, true)) orelse
            return .{ .err = .take("Unauthorized", "client key not recognized") };
        defer daemon.clients.release(daemon.io);
        break :perms client.workspace(req.id.workspace);
    };
    if (!perms.has(.artifact_push))
        return .{ .err = .take("Unauthorized", try resp_ara.print("not authorized to push artifacts to workspace '{s}'", .{req.id.workspace})) };
    if (!try (Workspace{ .name = req.id.workspace }).exists(gpa, daemon.io) and !perms.has(.create))
        return .{ .err = .take("Unauthorized", try resp_ara.print("not authorized to create workspace '{s}'", .{req.id.workspace})) };

    log.info("pushing artifact {s}/{s}/{d}", .{ req.id.workspace, req.id.pipeline, req.id.deployment });

    const artifact_path = try alloc.print(paths.artifact, req.id.wpd());
    var atomic = try domain.createDirAtomic(gpa, daemon.io, .cwd(), artifact_path);
    defer atomic.deinit(gpa, daemon.io);

    try transfer.pull(gpa, daemon.io, conn, atomic.staging_path, daemon.config.copy(daemon.io).scale.decompress, null);

    try atomic.replace(daemon.io);
    return .{ .ok = .{} };
}
