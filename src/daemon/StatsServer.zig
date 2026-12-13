const std = @import("std");

const log = @import("../domain/log.zig").log;
const proto = @import("../domain/proto.zig");
const Monitor = @import("../util/Monitor.zig");
const zoto = @import("../util/zoto.zig");
const Connection = @import("../wire/Connection.zig");
const Crypt = @import("../wire/Crypt.zig");
const ClientManager = @import("ClientManager.zig");

const StatsServer = @This();
pub const history_capacity: usize = 1000;

const Listener = struct {
    key: Crypt.Key,
    last: std.Io.Timestamp,
    stream: std.Io.net.Stream,
};

listeners: std.ArrayList(Listener),
monitor: Monitor,
gpa: std.mem.Allocator,
io: std.Io,
stats_history: []?Monitor.Stats,
stats_idx: u64,
lock: std.Io.Mutex,

pub const StatsIterator = struct {
    stats: []?Monitor.Stats,
    cursor: *const u64,
    idx: u64,
    before: bool,

    pub fn init(srv: *const StatsServer) @This() {
        const is_wrapped = srv.stats_history.len > 0 and srv.stats_history[@intCast(srv.stats_idx)] != null;
        return .{
            .stats = srv.stats_history,
            .cursor = &srv.stats_idx,
            .idx = if (is_wrapped) srv.stats_idx else 0,
            .before = !is_wrapped,
        };
    }

    pub fn next(self: *@This()) ?*const Monitor.Stats {
        if (self.before and self.idx == self.cursor.*)
            return null;
        const stat = &(self.stats[@intCast(self.idx)] orelse return null);
        self.idx += 1;
        if (self.idx >= self.stats.len) {
            self.idx = 0;
            self.before = true;
        }
        return stat;
    }
};

pub fn init(gpa: std.mem.Allocator, io: std.Io) !@This() {
    const history = try gpa.alloc(?Monitor.Stats, history_capacity);
    @memset(history, null);
    return .{
        .monitor = .{},
        .listeners = .empty,
        .gpa = gpa,
        .io = io,
        .stats_history = history,
        .stats_idx = 0,
        .lock = .init,
    };
}

pub fn deinit(self: *@This()) void {
    self.monitor.deinit(self.gpa);
    for (self.stats_history) |maybe_stat| {
        if (maybe_stat) |stat|
            stat.free(self.gpa);
    }
    self.gpa.free(self.stats_history);
    for (self.listeners.items) |listener|
        listener.stream.close(self.io);
    self.listeners.deinit(self.gpa);
}

pub fn iterator(self: *const @This()) StatsIterator {
    return StatsIterator.init(self);
}

pub fn add_listener(self: *@This(), stream: std.Io.net.Stream, key: Crypt.Key, timestamp: std.Io.Timestamp) !void {
    try self.lock.lock(self.io);
    defer self.lock.unlock(self.io);

    log(.stats_server, .info, "new listener connected, catchup from timestamp {d}", .{timestamp.nanoseconds});

    var last_time = timestamp;
    const hist_buffer = try self.gpa.alloc(u8, Connection.max_packet_size);
    defer self.gpa.free(hist_buffer);

    var it = StatsIterator.init(self);
    var catchup_count: usize = 0;
    while (it.next()) |hist_stat| {
        if (timestamp.nanoseconds != 0 and hist_stat.time.nanoseconds < timestamp.nanoseconds)
            continue;

        var hw: std.Io.Writer = .fixed(hist_buffer);
        zoto.serialize(&hw, Monitor.Stats, hist_stat.*, .{ .header = true }) catch continue;
        var w_buf: [256]u8 = undefined;
        var w = stream.writer(self.io, &w_buf);
        w.interface.writeAll(hw.buffered()) catch |err| {
            log(.stats_server, .err, "send catchup error: {any}", .{err});
            stream.close(self.io);
            return;
        };
        w.interface.flush() catch |err| {
            log(.stats_server, .err, "flush catchup error: {any}", .{err});
            stream.close(self.io);
            return;
        };
        last_time = hist_stat.time;
        catchup_count += 1;
    }

    log(.stats_server, .info, "sent {d} catchup samples to listener", .{catchup_count});

    if (catchup_count == 0) {
        if (self.monitor.fetch(self.gpa, self.io)) |stats| {
            if (self.stats_history[@intCast(self.stats_idx)]) |stat|
                stat.free(self.gpa);
            self.stats_history[@intCast(self.stats_idx)] = stats;
            self.stats_idx = (self.stats_idx + 1) % self.stats_history.len;

            var hw: std.Io.Writer = .fixed(hist_buffer);
            if (zoto.serialize(&hw, Monitor.Stats, stats, .{ .header = true })) |_| {
                var w_buf: [256]u8 = undefined;
                var w = stream.writer(self.io, &w_buf);
                w.interface.writeAll(hw.buffered()) catch {};
                w.interface.flush() catch {};
                last_time = stats.time;
            } else |_| {}
        } else |err| {
            log(.stats_server, .err, "initial fetch error: {any}", .{err});
        }
    }

    try self.listeners.append(self.gpa, .{
        .key = key,
        .last = last_time,
        .stream = stream,
    });
}

pub fn run(self: *@This(), clients: *ClientManager) error{Canceled}!void {
    while (true) {
        self._run(clients) catch |err| {
            if (err == error.Canceled)
                return error.Canceled
            else {
                log(.stats_server, .err, "run error: {any}", .{err});
                if (@errorReturnTrace()) |trace|
                    std.debug.dumpErrorReturnTrace(trace);
            }
        };
    }
}

fn _run(self: *@This(), clients: *ClientManager) !void {
    log(.stats_server, .info, "started background sampling loop", .{});
    const buffer = try self.gpa.alloc(u8, Connection.max_packet_size);
    defer self.gpa.free(buffer);

    while (true) {
        const stats = self.monitor.fetch(self.gpa, self.io) catch |err| {
            log(.stats_server, .err, "fetch error: {any}", .{err});
            try std.Io.sleep(self.io, .fromSeconds(2), .awake);
            continue;
        };

        {
            try self.lock.lock(self.io);
            defer self.lock.unlock(self.io);

            if (self.stats_history[@intCast(self.stats_idx)]) |stat|
                stat.free(self.gpa);
            self.stats_history[@intCast(self.stats_idx)] = stats;
            self.stats_idx = (self.stats_idx + 1) % self.stats_history.len;

            var serialized_len: usize = 0;
            var idx: usize = 0;
            while (idx < self.listeners.items.len) {
                const listener = &self.listeners.items[idx];

                const authorized = authorized: {
                    const client = (clients.lock_client_by_key(self.io, listener.key, true) catch break :authorized false) orelse
                        break :authorized false;
                    defer clients.release_client(self.io);
                    break :authorized client.daemon.has(.monitor);
                };
                if (!authorized) {
                    log(.stats_server, .info, "listener lost monitor permission, disconnecting", .{});
                    listener.stream.close(self.io);
                    _ = self.listeners.swapRemove(idx);
                    continue;
                }

                if (serialized_len == 0) {
                    var writer: std.Io.Writer = .fixed(buffer);
                    zoto.serialize(&writer, Monitor.Stats, stats, .{ .header = true }) catch |err| {
                        log(.stats_server, .err, "serialize error: {any}", .{err});
                        break;
                    };
                    serialized_len = writer.buffered().len;
                }

                var send_failed = false;
                var w_buf: [256]u8 = undefined;
                var w = listener.stream.writer(self.io, &w_buf);
                w.interface.writeAll(buffer[0..serialized_len]) catch |err| {
                    log(.stats_server, .err, "send live stat error: {any}", .{err});
                    send_failed = true;
                };
                if (!send_failed) {
                    w.interface.flush() catch |err| {
                        log(.stats_server, .err, "flush live stat error: {any}", .{err});
                        send_failed = true;
                    };
                }

                if (send_failed) {
                    log(.stats_server, .info, "listener disconnected, removing", .{});
                    listener.stream.close(self.io);
                    _ = self.listeners.swapRemove(idx);
                } else {
                    listener.last = stats.time;
                    idx += 1;
                }
            }
        }

        try std.Io.sleep(self.io, .fromSeconds(2), .awake);
    }
}
