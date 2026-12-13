const std = @import("std");

const log = @import("../domain/log.zig").log;
const paths = @import("../domain/paths.zig");
const proto = @import("../domain/proto.zig");
const Task = @import("../domain/Task.zig");
const format_duration = @import("../util/sizes.zig").format_duration;
const zoto = @import("../util/zoto.zig");
const Connection = @import("../wire/Connection.zig");
const Packer = @import("../wire/Packer.zig");
const Pressor = @import("../wire/Pressor.zig");
const clinternal = @import("clinternal.zig");
const Daemon = @import("Daemon.zig");
const DaemonInstall = @import("DaemonInstall.zig");
const Server = @import("Server.zig");

const handlers = struct {
    const artifact = @import("./handler/artifact.zig");
    const cache = @import("./handler/cache.zig");
    const task = @import("./handler/task.zig");
};

fn reply(
    conn: *Connection,
    response_buf: []u8,
    comptime name: []const u8,
    result: anytype,
) !void {
    const res = result catch |err| err: {
        if (@errorReturnTrace()) |trace|
            std.debug.dumpErrorReturnTrace(trace);
        log(.client_server, .err, name ++ " failed: {any}", .{err});
        break :err err;
    };
    try conn.send_object(response_buf, @TypeOf(res), res);
}

pub fn handle(daemon: *Daemon, permits: *std.Io.Semaphore, stream: std.Io.net.Stream) !void {
    defer permits.post(daemon.io);
    errdefer stream.close(daemon.io);

    _run(daemon, stream) catch |err| {
        if (err == error.ReAssigned or err == error.EndOfStream)
            return;
        log(.client_server, .err, "worker error: {any}", .{err});
        if (@errorReturnTrace()) |trace|
            std.debug.dumpErrorReturnTrace(trace);
    };

    stream.close(daemon.io);
}

fn _run(daemon: *Daemon, stream: std.Io.net.Stream) !void {
    var arena: std.heap.ArenaAllocator = .init(daemon.gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const reader_buf = try alloc.alloc(u8, 4 << 10);
    const writer_buf = try alloc.alloc(u8, 4 << 10);

    var reader = stream.reader(daemon.io, reader_buf);
    var writer = stream.writer(daemon.io, writer_buf);

    var auth = try daemon.connect(
        &reader.interface,
        &writer.interface,
    );
    var conn = &auth.conn;
    const client_key = auth.key;

    const response_buf = try alloc.alloc(u8, 4 << 10);

    while (true) {
        var req_buffer: [1 << 5]u8 = undefined;
        const request = conn.recv_object_buf(&req_buffer, proto.Request) catch |err| {
            if (err == error.EndOfStream)
                return;
            return if (err == error.BufferTooSmall)
                error.InvalidRequest
            else
                err;
        };

        const t_start = std.Io.Clock.now(.real, daemon.io);
        if (request != .task_poll)
            log(.client_server, .debug, "request: {any}", .{request});

        switch (request) {
            .artifact_push => try reply(conn, response_buf, "artifact_push", handlers.artifact.push(daemon, client_key, conn)),
            .task_spawn => try reply(conn, response_buf, "task_spawn", handlers.task.spawn(daemon, client_key, conn)),
            .artifact_pull => try reply(conn, response_buf, "artifact_pull", handlers.artifact.pull(daemon, client_key, conn)),
            .task_poll => try reply(conn, response_buf, "task_poll", handlers.task.poll(daemon, client_key, conn, response_buf)),
            .artifact_has => try reply(conn, response_buf, "artifact_has", handlers.artifact.has(daemon, client_key, conn)),
            .cache_push => try reply(conn, response_buf, "cache_push", handlers.cache.push(daemon, client_key, conn)),
            .cache_pull => try reply(conn, response_buf, "cache_pull", handlers.cache.pull(daemon, client_key, conn)),
            .cache_has => try reply(conn, response_buf, "cache_has", handlers.cache.has(daemon, client_key, conn)),
            .system_stats => {
                const req = try conn.recv_object_buf(response_buf, proto.system.stats.Req);
                const can_monitor = can: {
                    const client = (try daemon.clients.lock(daemon.io, .{ .key = client_key }, true)) orelse break :can false;
                    defer daemon.clients.release(daemon.io);
                    break :can client.daemon.has(.monitor);
                };
                if (!can_monitor) {
                    log(.client_server, .warn, "rejecting system_stats: client lacks monitor permission", .{});
                    return error.Unauthorized;
                }
                try daemon.stats_server.add_listener(stream, client_key, req.from);
                return error.ReAssigned;
            },
            .task_kill => try reply(conn, response_buf, "task_kill", handlers.task.kill(daemon, client_key, conn)),
            _ => {
                const hash = request.hash();
                const req = request.req();
                log(.client_server, .err, "Received invalid {any} request with hash {d}", .{ req, hash });
                return error.ProtocolMismatch;
            },
        }

        if (request != .system_stats) {
            const t_end = std.Io.Clock.now(.real, daemon.io);
            const dur = t_start.durationTo(t_end);
            var dur_buf: [32]u8 = undefined;
            if (request != .task_poll)
                log(.client_server, .info, "{s} handled in {s}", .{ @tagName(request), format_duration(&dur_buf, dur.nanoseconds) });
        }
    }
}
