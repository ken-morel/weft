const std = @import("std");

const proto = @import("../domain/proto.zig");
const spawn = @import("../domain/spawn.zig").spawn;
const formatDuration = @import("sizes").formatDuration;
const Warp = @import("Warp");
const Connection = @import("../wire/Connection.zig");
const Crypt = @import("../wire/Crypt.zig");
const Daemon = @import("Daemon.zig");
const log = std.log.scoped(.client_server);

const handlers = struct {
    const artifact = @import("handler/artifact.zig");
    const cache = @import("handler/cache.zig");
    const task = @import("handler/task.zig");
};

inline fn reply(
    conn: *Connection,
    response_buf: []u8,
    comptime name: []const u8,
    result: anytype,
) !void {
    const T = @typeInfo(@TypeOf(result)).error_union.payload;
    const res: T = if (result) |v| ok: {
        if (v == .err)
            v.err.log(log, name ++ " failed");
        break :ok v;
    } else |err| err: {
        if (err == error.Canceled)
            return error.Canceled;
        log.err(name ++ " failed: {any}", .{err});
        if (@errorReturnTrace()) |trace|
            std.debug.dumpErrorReturnTrace(trace)
        else
            log.warn("Stack trace not available", .{});
        break :err .{ .err = .take(@errorName(err), null) };
    };
    try conn.sendObject(response_buf, T, res);
}

pub fn handle(daemon: *Daemon, worker_permits: *std.Io.Semaphore, stream: std.Io.net.Stream) !void {
    _ = daemon.stats_server.active_warps.fetchAdd(1, .monotonic);
    defer _ = daemon.stats_server.active_warps.fetchSub(1, .monotonic);
    defer stream.close(daemon.io);

    runInner(daemon, worker_permits, stream) catch |err| {
        if (err == error.EndOfStream or err == error.Canceled)
            return;
        log.err("worker error: {any}", .{err});
        if (@errorReturnTrace()) |trace|
            std.debug.dumpErrorReturnTrace(trace)
        else
            log.warn("Stack trace not available", .{});
    };
}

fn runInner(daemon: *Daemon, worker_permits: *std.Io.Semaphore, stream: std.Io.net.Stream) !void {
    var arena: std.heap.ArenaAllocator = .init(daemon.gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const reader_buf = try alloc.alloc(u8, 4 << 10);
    const writer_buf = try alloc.alloc(u8, 4 << 10);
    const crypt_chunk_buf = try alloc.alloc(u8, Crypt.stream_chunk_size);
    const crypt_w_buf = try alloc.alloc(u8, Crypt.stream_chunk_size);
    var crypt_r_buf: [64]u8 = undefined;

    var reader = stream.reader(daemon.io, reader_buf);
    var writer = stream.writer(daemon.io, writer_buf);

    var sel_buf: [2]union(enum) {
        auth: (@typeInfo(@TypeOf(Daemon.connect)).@"fn".return_type orelse unreachable),
        timeout: std.Io.Cancelable!void,
    } = undefined;
    var sel: std.Io.Select(@TypeOf(sel_buf[0])) = .init(daemon.io, &sel_buf);
    defer sel.cancelDiscard();
    try sel.concurrent(.auth, Daemon.connect, .{ daemon, &reader.interface, &writer.interface });
    try sel.concurrent(.timeout, std.Io.sleep, .{ daemon.io, .fromSeconds(10), .awake });
    const auth = switch (try sel.await()) {
        .auth => |res| try res,
        .timeout => |res| {
            try res;
            return error.HandshakeTimeout;
        },
    };

    const client_key = auth.key;

    var crypt_reader: Crypt.Reader = .init(&reader.interface, auth.read_crypt, crypt_chunk_buf, &crypt_r_buf);
    var crypt_writer: Crypt.Writer = .init(&writer.interface, auth.write_crypt, crypt_w_buf);
    defer crypt_writer.finish() catch {};

    const config = daemon.config.clone(daemon.io);

    var warp = try Warp.init(
        daemon.gpa,
        daemon.io,
        &crypt_reader.interface,
        &crypt_writer.interface,
        @max(4, @as(u16, config.scale.max_workers) * 2),
        @max(1, config.scale.queue_size),
    );
    defer warp.deinit(daemon.io);

    try serveWarp(daemon, worker_permits, client_key, &warp);
}

pub fn serveWarp(daemon: *Daemon, worker_permits: ?*std.Io.Semaphore, client_key: Crypt.Key, warp: *Warp) !void {
    var zocket_group: std.Io.Group = .init;
    defer zocket_group.cancel(daemon.io);
    defer warp.shutdown(daemon.io);

    while (true) {
        var zocket = zocket: {
            if (worker_permits) |permits| {
                try permits.wait(daemon.io);
                permits.post(daemon.io);
            }
            break :zocket warp.accept(daemon.io) catch |err| {
                if (err == error.EndOfStream or err == error.Canceled)
                    return;
                return err;
            };
        };
        _ = daemon.stats_server.active_zockets.fetchAdd(1, .monotonic);
        _ = spawn(daemon.io, handleZocket, .{ daemon, client_key, zocket }, .{
            .group = &zocket_group,
            .permits = worker_permits,
        }) catch |err| {
            _ = daemon.stats_server.active_zockets.fetchSub(1, .monotonic);
            zocket.close(daemon.io) catch {};
            return err;
        };
    }
}

fn handleZocket(daemon: *Daemon, client_key: Crypt.Key, zocket: Warp.Zocket) !void {
    defer _ = daemon.stats_server.active_zockets.fetchSub(1, .monotonic);

    var conn: Connection = .init(daemon.io, zocket);
    defer conn.deinit();

    var response_buf: [4 << 10]u8 = undefined;
    var resp_arena: std.heap.ArenaAllocator = .init(daemon.gpa);
    defer resp_arena.deinit();

    while (true) {
        defer _ = resp_arena.reset(.retain_capacity);
        const resp_ara = resp_arena.allocator();

        var req_buffer: [1 << 5]u8 = undefined;
        const request = conn.recvObjectBuf(&req_buffer, proto.Request) catch |err| {
            if (err == error.EndOfStream or err == error.Closed)
                return;
            return if (err == error.BufferTooSmall)
                error.InvalidRequest
            else
                err;
        };

        const t_start = std.Io.Clock.now(.real, daemon.io);
        if (request != .task_poll)
            log.debug("request: {any}", .{request});

        switch (request) {
            .artifact_push => try reply(&conn, &response_buf, "artifact_push", handlers.artifact.push(daemon, resp_ara, client_key, &conn)),
            .task_spawn => try reply(&conn, &response_buf, "task_spawn", handlers.task.spawn(daemon, resp_ara, client_key, &conn)),
            .artifact_pull => try reply(&conn, &response_buf, "artifact_pull", handlers.artifact.pull(daemon, resp_ara, client_key, &conn)),
            .task_poll => try reply(&conn, &response_buf, "task_poll", handlers.task.poll(daemon, client_key, &conn, &response_buf)),
            .artifact_has => try reply(&conn, &response_buf, "artifact_has", handlers.artifact.has(daemon, resp_ara, client_key, &conn)),
            .cache_push => try reply(&conn, &response_buf, "cache_push", handlers.cache.push(daemon, resp_ara, client_key, &conn)),
            .cache_pull => try reply(&conn, &response_buf, "cache_pull", handlers.cache.pull(daemon, resp_ara, client_key, &conn)),
            .cache_has => try reply(&conn, &response_buf, "cache_has", handlers.cache.has(daemon, resp_ara, client_key, &conn)),
            .system_stats => {
                const req = try conn.recvObjectBuf(&response_buf, proto.system.stats.Req);
                const can_monitor = can: {
                    const client = (try daemon.clients.lock(daemon.io, .{ .key = client_key }, true)) orelse break :can false;
                    defer daemon.clients.release(daemon.io);
                    break :can client.daemon.has(.monitor);
                };
                if (!can_monitor) {
                    log.warn("rejecting system_stats: client lacks monitor permission", .{});
                    return error.Unauthorized;
                }
                try daemon.stats_server.serveListener(&daemon.clients, &conn, client_key, req.from);
                return;
            },
            .task_kill => try reply(&conn, &response_buf, "task_kill", handlers.task.kill(daemon, resp_ara, client_key, &conn)),
            _ => {
                const hash = request.hash();
                const req = request.req();
                log.err("Received invalid {any} request with hash {d}", .{ req, hash });
                return error.ProtocolMismatch;
            },
        }

        if (request != .system_stats) {
            const elapsed_ns: u64 = @intCast(@max(0, t_start.untilNow(daemon.io, .real).nanoseconds));
            var dur_buf: [32]u8 = undefined;
            if (request != .task_poll)
                log.debug("request {any} done in {s}", .{ request, formatDuration(&dur_buf, elapsed_ns) });
        }
    }
}
