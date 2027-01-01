const std = @import("std");

const sizes = @import("sizes");

const log_mod = @import("../domain/log.zig");
const log = log_mod.log;
const Task = @import("../domain/Task.zig");
const Term = @import("../domain/Term.zig");

pub const TaskItem = struct {
    remote: []const u8,
    pipeline: []const u8,
    mode: []const u8,
    status: Task.Status = .preparing,
    reported: ?Task.Status = null,
    err: ?[]const u8 = null,
    cpu_ms: ?u64 = null,
    cpu_pct: ?f32 = null,
    memory_bytes: ?u64 = null,
    prev_cpu_usec: ?u64 = null,
    last_poll_time: ?std.Io.Timestamp = null,
    started: std.Io.Timestamp,
    log_offset: u64 = 0,
    spawned: bool = false,

    pub fn isActive(self: @This()) bool {
        return switch (self.status) {
            .preparing, .running, .serving, .harvesting, .frozen => true,
            .done, .skipped, .failed, .killed, .not_found => false,
        };
    }
};

pub const TransferItem = struct {
    pub const Status = enum { pulling, pushing, ready };
    name: []const u8,
    remote: []const u8,
    percent: f32 = 0,
    status: Status,
    compress: ?bool,
    reported: ?Status = null,
    total: u64,
    wire_total: u64 = 0,
    speed: u64,
    started: std.Io.Timestamp,
    last_progress: std.Io.Timestamp,
};

pub const TaskPatch = struct {
    status: ?Task.Status = null,
    err: ?[]const u8 = null,
    log_offset: ?u64 = null,
    spawned: ?bool = null,
    usage: ?struct {
        cpu_usec: u64,
        memory_bytes: u64,
        now: std.Io.Timestamp,
    } = null,
};

gpa: std.mem.Allocator,
term: *Term,
header: ?[]const u8 = null,
auto_update: bool = true,
tasks: std.ArrayList(TaskItem) = .empty,
transfers: std.ArrayList(TransferItem) = .empty,
mutex: std.Io.Mutex = .init,
render_mutex: std.Io.Mutex = .init,
dirty: std.atomic.Value(bool) = .init(false),
prev_log_level: ?std.log.Level = null,

pub fn init(gpa: std.mem.Allocator, term: *Term, header: ?[]const u8) @This() {
    var prev_log_level: ?std.log.Level = null;
    if (term.is_tty) {
        if (log_mod.log_level.load(.monotonic) > @backingInt(std.log.Level.info))
            prev_log_level = @fromBackingInt(@truncate(log_mod.log_level.swap(@backingInt(std.log.Level.info), .monotonic)));
    }
    return .{
        .gpa = gpa,
        .term = term,
        .header = header,
        .prev_log_level = prev_log_level,
    };
}

pub fn deinit(self: *@This()) void {
    if (self.prev_log_level) |prev|
        log_mod.log_level.store(@backingInt(prev), .monotonic);
    self.term.flush() catch {};
    for (self.tasks.items) |t| {
        self.gpa.free(t.remote);
        self.gpa.free(t.pipeline);
        self.gpa.free(t.mode);
        if (t.err) |e|
            self.gpa.free(e);
    }
    self.tasks.deinit(self.gpa);
    for (self.transfers.items) |a| {
        self.gpa.free(a.name);
        self.gpa.free(a.remote);
    }
    self.transfers.deinit(self.gpa);
    self.* = undefined;
}

fn findTask(self: *@This(), remote: []const u8, pipeline: []const u8) ?*TaskItem {
    return for (self.tasks.items) |*t| {
        if (std.mem.eql(u8, t.remote, remote) and std.mem.eql(u8, t.pipeline, pipeline))
            break t;
    } else null;
}

pub fn getTask(self: *@This(), io: std.Io, remote: []const u8, pipeline: []const u8) ?TaskItem {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    return if (self.findTask(remote, pipeline)) |t|
        t.*
    else
        null;
}

pub fn setTask(self: *@This(), io: std.Io, remote: []const u8, pipeline: []const u8, mode: []const u8, patch: TaskPatch) !void {
    {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const task = if (self.findTask(remote, pipeline)) |task|
            task
        else task: {
            try self.tasks.append(self.gpa, .{
                .remote = try self.gpa.dupe(u8, remote),
                .pipeline = try self.gpa.dupe(u8, pipeline),
                .mode = try self.gpa.dupe(u8, mode),
                .status = patch.status orelse .preparing,
                .started = .now(io, .real),
            });
            break :task &self.tasks.items[self.tasks.items.len - 1];
        };

        if (patch.status) |s| {
            const can_update = switch (task.status) {
                .done, .skipped => false,
                .failed, .killed => s == .preparing,
                else => true,
            };
            if (can_update) {
                if (s == .preparing and (task.status == .failed or task.status == .killed)) {
                    task.reported = null;
                    task.log_offset = 0;
                    task.spawned = false;
                    task.started = .now(io, .real);
                    if (task.err) |old| {
                        self.gpa.free(old);
                        task.err = null;
                    }
                } else if (task.status == .preparing and (s == .running or s == .serving))
                    task.started = .now(io, .real);
                task.status = s;
            }
        }

        if (patch.err) |e| {
            const new_err = try self.gpa.dupe(u8, e);
            if (task.err) |old|
                self.gpa.free(old);
            task.err = new_err;
        }

        if (patch.log_offset) |offset|
            task.log_offset = offset;

        if (patch.spawned) |sp|
            task.spawned = sp;

        if (patch.usage) |u| {
            task.memory_bytes = u.memory_bytes;
            task.cpu_ms = u.cpu_usec / 1000;
            if (task.last_poll_time) |last_t| {
                const dt_ns = u.now.nanoseconds - last_t.nanoseconds;
                if (dt_ns > 50_000_000 and task.prev_cpu_usec != null) {
                    const dt_usec = @divTrunc(dt_ns, 1000);
                    const delta_usec = u.cpu_usec -| (task.prev_cpu_usec orelse 0);
                    task.cpu_pct = @as(f32, @floatFromInt(delta_usec)) * 100.0 / @as(f32, @floatFromInt(dt_usec));
                }
            }
            task.prev_cpu_usec = u.cpu_usec;
            task.last_poll_time = u.now;
        }
    }

    self.dirty.store(true, .release);
    if (self.auto_update)
        try self.tryUpdate(io);
}

pub fn hasError(self: *@This(), io: std.Io) bool {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    return for (self.tasks.items) |t| {
        if (t.status == .failed or t.status == .killed)
            break true;
    } else false;
}

pub fn setTransfer(self: *@This(), io: std.Io, name: []const u8, remote: []const u8, compress: ?bool, status: TransferItem.Status, percent: f32, total: ?u64, wire_total: ?u64, speed: ?u64) !void {
    {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const art: ?*TransferItem = for (self.transfers.items) |*a| {
            if (std.mem.eql(u8, a.name, name) and std.mem.eql(u8, a.remote, remote))
                break a;
        } else null;

        const now: std.Io.Timestamp = .now(io, .real);
        if (art) |a| {
            if (a.status == .ready and status != .ready) {
                a.started = now;
                a.last_progress = now;
            }
            const next_total = total orelse a.total;
            const next_wire = wire_total orelse a.wire_total;
            if (next_total > a.total or next_wire > a.wire_total)
                a.last_progress = now;
            a.status = status;
            a.percent = percent;
            a.compress = compress orelse a.compress;
            a.total = next_total;
            a.wire_total = next_wire;
            a.speed = speed orelse a.speed;
        } else {
            try self.transfers.append(self.gpa, .{
                .compress = compress,
                .name = try self.gpa.dupe(u8, name),
                .remote = try self.gpa.dupe(u8, remote),
                .status = status,
                .percent = percent,
                .total = total orelse 0,
                .wire_total = wire_total orelse 0,
                .speed = speed orelse 0,
                .started = now,
                .last_progress = now,
            });
        }
    }

    self.dirty.store(true, .release);
    if (self.auto_update)
        try self.tryUpdate(io);
}

pub fn isTransfersIdle(self: *@This(), io: std.Io) bool {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    return for (self.transfers.items) |a| {
        if (a.status == .pulling or a.status == .pushing)
            break false;
    } else true;
}

pub fn printLogs(self: *@This(), prefix: []const u8, content: []const u8) !void {
    const io = self.term.io;
    self.render_mutex.lockUncancelable(io);
    defer self.render_mutex.unlock(io);

    self.term.clearToEnd();
    try self.term.printLogs(prefix, content);
    if (self.auto_update) {
        self.dirty.store(true, .release);
        try self.renderDirty(io);
    }
}

/// Non-blocking render trigger used by auto-updating setters.
pub fn tryUpdate(self: *@This(), io: std.Io) !void {
    while (self.dirty.load(.acquire)) {
        if (!self.render_mutex.tryLock())
            return;
        errdefer self.render_mutex.unlock(io);
        try self.renderDirty(io);
        self.render_mutex.unlock(io);
    }
}

pub fn update(self: *@This(), io: std.Io) !void {
    self.dirty.store(true, .release);
    self.render_mutex.lockUncancelable(io);
    defer self.render_mutex.unlock(io);
    try self.renderDirty(io);
}

fn renderDirty(self: *@This(), io: std.Io) !void {
    while (self.dirty.swap(false, .acq_rel)) {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.renderUnlocked(io);
    }
}

fn renderUnlocked(self: *@This(), io: std.Io) !void {
    for (self.tasks.items) |*t| {
        if (t.reported) |r|
            if (r.eq(t.status))
                continue;

        var key_buf: [128]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s}:{s}.{s}", .{ t.mode, t.remote, t.pipeline }) catch t.pipeline;
        const color = Term.taskColor(key);
        const duration_ns: i96 = @max(t.started.durationTo(.now(io, .real)).nanoseconds, 0);
        const cpu_ns: i96 = @as(i96, t.cpu_ms orelse 0) * std.time.ns_per_ms;
        var dur_buf: [32]u8 = undefined;
        var cpu_buf: [32]u8 = undefined;
        const dur_str = sizes.formatDuration(&dur_buf, duration_ns);
        const cpu_str = sizes.formatDuration(&cpu_buf, cpu_ns);

        switch (t.status) {
            .running => if (t.reported == null or (t.reported orelse unreachable) == .preparing)
                self.term.writeEvent(color, "{", " {s}", .{key}),
            .serving => if (t.reported == null)
                self.term.writeEvent(.green, "{*", " {s} (serving)", .{key})
            else
                self.term.writeEvent(.green, "*", " {s} (serving, {s})", .{ key, dur_str }),
            .done => if (t.reported == null)
                self.term.writeEvent(color, "{}", " {s}", .{key})
            else
                self.term.writeEvent(.green, "}", " {s} ({s}, CPU: {s})", .{ key, dur_str, cpu_str }),
            .failed => if (t.reported == null)
                self.term.writeEvent(.red, "{#.err", " {s} {s}", .{ key, t.err orelse "<unknown error>" })
            else
                self.term.writeEvent(.red, "#.err", " {s} ({s}, CPU: {s}): {s}", .{ key, dur_str, cpu_str, t.err orelse "<unknown error>" }),
            .skipped => self.term.writeEvent(.green, if (t.reported == null)
                "{}.skipped"
            else
                "}.skipped", " {s} ({s}, CPU: {s})", .{ key, dur_str, cpu_str }),
            .killed => self.term.writeEvent(.red, if (t.reported == null)
                "{}#killed"
            else
                "}#killed", " {s} ({s}, CPU: {s})", .{ key, dur_str, cpu_str }),
            .not_found => self.term.writeEvent(color, "#not_found", " {s}", .{key}),
            .preparing, .harvesting, .frozen => {},
        }
        t.reported = t.status;
    }

    for (self.transfers.items) |*a| {
        if (a.reported) |r|
            if (r == a.status)
                continue;
        if (a.compress == null and (a.status == .pulling or a.status == .pushing))
            continue;

        const comp = compressedUi(a.compress);
        switch (a.status) {
            .pulling => self.term.writeEvent(.cyan, "< {", " {s}@{s}{s}", .{ a.name, a.remote, comp }),
            .pushing => self.term.writeEvent(.yellow, "> {", " {s}@{s}{s}", .{ a.name, a.remote, comp }),
            .ready => if (a.reported) |prev| {
                const duration_ns: i96 = @max(a.started.durationTo(.now(io, .real)).nanoseconds, 0);
                const duration_ms: u64 = @intCast(@divTrunc(duration_ns, std.time.ns_per_ms));
                const avg_speed: u64 = if (duration_ms > 0) (a.total * 1000) / duration_ms else a.total;
                var dur_buf: [32]u8 = undefined;
                var total_buf: [1 << 5]u8 = undefined;
                var wire_buf: [1 << 5]u8 = undefined;
                var speed_buf: [1 << 5]u8 = undefined;
                const dur_str = sizes.formatDuration(&dur_buf, duration_ns);
                const total = try sizes.formatBytes(&total_buf, a.total);
                const wire = try sizes.formatBytes(&wire_buf, a.wire_total);
                const speed = try sizes.formatSpeedBytes(&speed_buf, avg_speed);
                if (prev == .pulling)
                    self.term.writeEvent(.cyan, "< }", " {s}@{s}{s} ({s}, {s} / {s} wire @{s})", .{ a.name, a.remote, comp, dur_str, total, wire, speed })
                else if (prev == .pushing)
                    self.term.writeEvent(.yellow, "> }", " {s}@{s}{s} ({s}, {s} / {s} wire @{s})", .{ a.name, a.remote, comp, dur_str, total, wire, speed });
            },
        }

        a.reported = a.status;
    }

    if (!self.term.is_tty) {
        try self.term.flush();
        return;
    }

    const has_active = for (self.tasks.items) |t| {
        if (t.isActive())
            break true;
    } else for (self.transfers.items) |a| {
        if (a.status == .pulling or a.status == .pushing)
            break true;
    } else false;

    var lines: u16 = 0;
    if (has_active) {
        self.term.clearLine();
        self.term.println("", .{});
        lines += 1;
        if (self.header) |h| {
            self.term.clearLine();
            self.term.styledLn(.dim, " [{s}] ", .{h});
            lines += 1;
        }

        for (self.tasks.items) |t| {
            if (!t.isActive())
                continue;
            self.term.clearLine();
            lines += 1;

            var key_buf: [128]u8 = undefined;
            const key = std.fmt.bufPrint(&key_buf, "{s}:{s}.{s}", .{ t.mode, t.remote, t.pipeline }) catch t.pipeline;

            switch (t.status) {
                .preparing => self.term.styledLn(.dim, "  {s}", .{key}),
                .running, .serving => {
                    var mem_buf: [32]u8 = undefined;
                    var dur_buf: [32]u8 = undefined;
                    var cpu_buf: [32]u8 = undefined;
                    const m_str = if (t.memory_bytes) |mb|
                        sizes.formatBytes(&mem_buf, mb) catch "..."
                    else
                        "--";
                    const dur_str = sizes.formatDuration(&dur_buf, @max(t.started.durationTo(.now(io, .real)).nanoseconds, 0));
                    const cpu_str = sizes.formatDuration(&cpu_buf, @as(i96, t.cpu_ms orelse 0) * std.time.ns_per_ms);
                    const tag = if (t.status == .serving) "*" else "!";
                    self.term.styledLn(
                        Term.taskColor(key),
                        "{s} {s} ({s}, CPU: {d:.1}% / {s}, RAM: {s})",
                        .{ tag, key, dur_str, t.cpu_pct orelse 0, cpu_str, m_str },
                    );
                },
                .harvesting => {
                    var mem_buf: [32]u8 = undefined;
                    var dur_buf: [32]u8 = undefined;
                    var cpu_buf: [32]u8 = undefined;
                    const m_str = if (t.memory_bytes) |mb|
                        sizes.formatBytes(&mem_buf, mb) catch "..."
                    else
                        "--";
                    const dur_str = sizes.formatDuration(&dur_buf, @max(t.started.durationTo(.now(io, .real)).nanoseconds, 0));
                    const cpu_str = sizes.formatDuration(&cpu_buf, @as(i96, t.cpu_ms orelse 0) * std.time.ns_per_ms);
                    self.term.styledLn(
                        Term.taskColor(key),
                        "~ {s} (harvesting, {s}, CPU: {s}, RAM: {s})",
                        .{ key, dur_str, cpu_str, m_str },
                    );
                },
                .frozen => self.term.styledLn(.dim, "* {s} (frozen)", .{key}),
                else => {},
            }
        }

        for (self.transfers.items) |a| {
            if (a.status == .ready)
                continue;
            self.term.clearLine();
            lines += 1;
            const pct: u32 = @intFromFloat(@max(0.0, @min(100.0, a.percent * 100.0)));
            const comp = compressedUi(a.compress);
            const idle_ns: i96 = @max(0, a.last_progress.durationTo(.now(io, .real)).nanoseconds);
            const idle_ms: u64 = @intCast(@divTrunc(idle_ns, std.time.ns_per_ms));
            const effective_speed: u64 = if (idle_ms > 500)
                a.speed >> @intCast(@min(63, idle_ms / 500))
            else
                a.speed;
            var total_buf: [1 << 5]u8 = undefined;
            var wire_buf: [1 << 5]u8 = undefined;
            var speed_buf: [1 << 5]u8 = undefined;
            var stall_buf: [48]u8 = undefined;
            var stall_dur_buf: [32]u8 = undefined;
            const total = try sizes.formatBytes(&total_buf, a.total);
            const wire = try sizes.formatBytes(&wire_buf, a.wire_total);
            const speed = try sizes.formatSpeedBytes(&speed_buf, effective_speed);
            const stall = if (idle_ms >= 2000)
                try std.fmt.bufPrint(&stall_buf, " (stalled {s})", .{sizes.formatDuration(&stall_dur_buf, idle_ns)})
            else
                "";

            if (a.status == .pulling)
                self.term.styledLn(.cyan, "< {s}@{s}{s} {s}(using {s})~{d}% @{s}{s}", .{ a.name, a.remote, comp, total, wire, pct, speed, stall })
            else if (a.status == .pushing)
                self.term.styledLn(.yellow, "> {s}@{s}{s} {s}(using {s})~{d}% @{s}{s}", .{ a.name, a.remote, comp, total, wire, pct, speed, stall });
        }
    }

    self.term.clearToEnd();
    if (lines > 0)
        self.term.moveUp(lines);
    try self.term.flush();
}

pub inline fn compressedUi(compress: ?bool) []const u8 {
    return if (compress) |c|
        if (c)
            "(compressed)"
        else
            "(not compressed)"
    else
        "(unknown)";
}
