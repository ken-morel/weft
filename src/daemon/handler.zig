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
            .artifact_push => {
                const res = handlers.artifact.push(daemon, client_key, conn) catch |err| err: {
                    if (@errorReturnTrace()) |trace|
                        std.debug.dumpErrorReturnTrace(trace);
                    log(.client_server, .err, "artifact_push failed: {any}", .{err});
                    break :err err;
                };
                try conn.send_object(response_buf, @TypeOf(res), res);
            },
            .task_spawn => {
                const res = handlers.task.spawn(daemon, client_key, conn) catch |err| err: {
                    if (@errorReturnTrace()) |trace|
                        std.debug.dumpErrorReturnTrace(trace);
                    log(.client_server, .err, "task_spawn failed: {any}", .{err});
                    break :err err;
                };
                try conn.send_object(response_buf, @TypeOf(res), res);
            },
            .artifact_pull => {
                const res = handlers.artifact.pull(daemon, client_key, conn) catch |err| err: {
                    if (@errorReturnTrace()) |trace|
                        std.debug.dumpErrorReturnTrace(trace);
                    log(.client_server, .err, "artifact_pull failed: {any}", .{err});
                    break :err err;
                };
                try conn.send_object(response_buf, @TypeOf(res), res);
            },
            .task_poll => {
                const res = handlers.task.poll(daemon, client_key, conn, response_buf) catch |err| err: {
                    if (@errorReturnTrace()) |trace|
                        std.debug.dumpErrorReturnTrace(trace);
                    log(.client_server, .err, "task_poll failed: {any}", .{err});
                    break :err err;
                };
                try conn.send_object(response_buf, @TypeOf(res), res);
            },
            .artifact_has => {
                const res = handlers.artifact.has(daemon, client_key, conn) catch |err| err: {
                    if (@errorReturnTrace()) |trace|
                        std.debug.dumpErrorReturnTrace(trace);
                    log(.client_server, .err, "artifact_has failed: {any}", .{err});
                    break :err err;
                };
                try conn.send_object(response_buf, @TypeOf(res), res);
            },
            .cache_push => {
                const res = handlers.cache.push(daemon, client_key, conn) catch |err| err: {
                    if (@errorReturnTrace()) |trace|
                        std.debug.dumpErrorReturnTrace(trace);
                    log(.client_server, .err, "cache_push failed: {any}", .{err});
                    break :err err;
                };
                try conn.send_object(response_buf, @TypeOf(res), res);
            },
            .cache_pull => {
                const res = handlers.cache.pull(daemon, client_key, conn) catch |err| err: {
                    if (@errorReturnTrace()) |trace|
                        std.debug.dumpErrorReturnTrace(trace);
                    log(.client_server, .err, "cache_pull failed: {any}", .{err});
                    break :err err;
                };
                try conn.send_object(response_buf, @TypeOf(res), res);
            },
            .cache_has => {
                const res = handlers.cache.has(daemon, client_key, conn) catch |err| err: {
                    if (@errorReturnTrace()) |trace|
                        std.debug.dumpErrorReturnTrace(trace);
                    log(.client_server, .err, "cache_has failed: {any}", .{err});
                    break :err err;
                };
                try conn.send_object(response_buf, @TypeOf(res), res);
            },
            .system_stats => {
                const req = try conn.recv_object_buf(response_buf, proto.system.stats.Req);
                if (!daemon.can_daemon(client_key, .system_monitor)) {
                    log(.client_server, .warn, "rejecting system_stats: client lacks system_monitor permission", .{});
                    return error.Unauthorized;
                }
                try daemon.stats_server.add_listener(stream, req.from);
                return error.ReAssigned;
            },
            .task_kill => {
                const res = handlers.task.kill(daemon, client_key, conn) catch |err| err: {
                    if (@errorReturnTrace()) |trace|
                        std.debug.dumpErrorReturnTrace(trace);
                    log(.client_server, .err, "task_kill failed: {any}", .{err});
                    break :err err;
                };
                try conn.send_object(response_buf, @TypeOf(res), res);
            },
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
