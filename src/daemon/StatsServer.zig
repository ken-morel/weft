const std = @import("std");

const log = @import("../domain/log.zig").log;
const Monitor = @import("../util/Monitor.zig");
const zoto = @import("../util/zoto.zig");
const Connection = @import("../wire/Connection.zig");
const Crypt = @import("../wire/Crypt.zig");
const ClientManager = @import("ClientManager.zig");

const StatsServer = @This();
pub const history_capacity: usize = 1000;

monitor: Monitor,
gpa: std.mem.Allocator,
io: std.Io,
stats_history: []?Monitor.Stats,
stats_idx: u64,
lock: std.Io.Mutex,
active_warps: std.atomic.Value(u16) = .init(0),
active_zockets: std.atomic.Value(u16) = .init(0),
max_warps: std.atomic.Value(u16) = .init(0),
max_zockets: std.atomic.Value(u16) = .init(0),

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
}

pub fn setLimits(self: *@This(), max_warps: u16, max_zockets: u16) void {
    self.max_warps.store(max_warps, .monotonic);
    self.max_zockets.store(max_zockets, .monotonic);
}

fn daemonStats(self: *const @This()) Monitor.Stats.Daemon {
    return .{
        .warps = .{ self.active_warps.load(.monotonic), self.max_warps.load(.monotonic) },
        .zockets = .{ self.active_zockets.load(.monotonic), self.max_zockets.load(.monotonic) },
    };
}

pub fn iterator(self: *const @This()) StatsIterator {
    return StatsIterator.init(self);
}

fn appendSerialized(self: *@This(), send_buffer: []u8, pending: *std.ArrayList([]u8), stat: Monitor.Stats) !void {
    var hw: std.Io.Writer = .fixed(send_buffer);
    zoto.serialize(&hw, Monitor.Stats, stat, .{ .header = true }) catch return;
    const pkt = try self.gpa.dupe(u8, hw.buffered());
    errdefer self.gpa.free(pkt);
    return try pending.append(self.gpa, pkt);
}

pub fn serveListener(
    self: *@This(),
    clients: *ClientManager,
    conn: *Connection,
    key: Crypt.Key,
    timestamp: std.Io.Timestamp,
) !void {
    log(.stats_server, .info, "new listener connected, catchup from timestamp {d}", .{timestamp.nanoseconds});

    const send_buffer = try self.gpa.alloc(u8, Connection.max_packet_size);
    defer self.gpa.free(send_buffer);

    var last_ns: i96 = timestamp.nanoseconds;
    var first_pass = true;

    while (true) {
        const authorized = authorized: {
            const client = (clients.lock(self.io, .{ .key = key }, true) catch break :authorized false) orelse
                break :authorized false;
            defer clients.release(self.io);
            break :authorized client.daemon.has(.monitor);
        };
        if (!authorized) {
            log(.stats_server, .info, "listener lost monitor permission, disconnecting", .{});
            return;
        }

        var pending: std.ArrayList([]u8) = .empty;
        defer {
            for (pending.items) |pkt|
                self.gpa.free(pkt);
            pending.deinit(self.gpa);
        }

        {
            try self.lock.lock(self.io);
            defer self.lock.unlock(self.io);

            var it = StatsIterator.init(self);
            while (it.next()) |hist_stat| {
                const include = if (first_pass)
                    (last_ns == 0 or hist_stat.time.nanoseconds >= last_ns)
                else
                    (hist_stat.time.nanoseconds > last_ns);
                if (!include)
                    continue;
                try self.appendSerialized(send_buffer, &pending, hist_stat.*);
                last_ns = hist_stat.time.nanoseconds;
            }

            if (first_pass and pending.items.len == 0) {
                if (self.monitor.fetch(self.gpa, self.io, self.daemonStats())) |stats| {
                    if (self.stats_history[@intCast(self.stats_idx)]) |stat|
                        stat.free(self.gpa);
                    self.stats_history[@intCast(self.stats_idx)] = stats;
                    self.stats_idx = (self.stats_idx + 1) % self.stats_history.len;
                    try self.appendSerialized(send_buffer, &pending, stats);
                    last_ns = stats.time.nanoseconds;
                } else |err|
                    log(.stats_server, .err, "initial fetch error: {any}", .{err});
            }
        }

        if (first_pass) {
            log(.stats_server, .info, "sent {d} catchup samples to listener", .{pending.items.len});
            first_pass = false;
        }

        for (pending.items) |pkt|
            conn.send(
                pkt,
            ) catch |err| {
                log(.stats_server, .info, "listener disconnected ({any}), stopping", .{err});
                return;
            };

        try std.Io.sleep(self.io, .fromSeconds(2), .awake);
    }
}

pub fn run(self: *@This(), clients: *ClientManager) error{Canceled}!void {
    _ = clients;
    while (true) {
        self._run() catch |err| {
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

fn _run(self: *@This()) !void {
    log(.stats_server, .info, "started background sampling loop", .{});

    while (true) {
        const stats = self.monitor.fetch(self.gpa, self.io, self.daemonStats()) catch |err| {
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
        }

        try std.Io.sleep(self.io, .fromSeconds(2), .awake);
    }
}
