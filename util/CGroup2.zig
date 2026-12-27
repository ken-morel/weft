const std = @import("std");
const builtin = @import("builtin");

const log = std.log.scoped(.CGroup2);

const cgroup_root = "/sys/fs/cgroup";
const cgroup_procs = "cgroup.procs";
const cgroup_kill = "cgroup.kill";
const cgroup_freeze = "cgroup.freeze";
const cgroup_events = "cgroup.events";
const cgroup_subtree_control = "cgroup.subtree_control";
const cgroup_controllers = "cgroup.controllers";
const pids_max = "pids.max";
const pids_current = "pids.current";
const memory_max = "memory.max";
const memory_high = "memory.high";
const memory_current = "memory.current";
const memory_peak = "memory.peak";
const memory_swap_max = "memory.swap.max";
const memory_swap_current = "memory.swap.current";
const memory_events = "memory.events";
const memory_oom_group = "memory.oom.group";
const cpu_max = "cpu.max";
const cpu_stat = "cpu.stat";
const cpu_weight = "cpu.weight";
const io_weight = "io.weight";
const io_stat = "io.stat";

path: []const u8,

pub const Events = struct {
    populated: bool = false,
    frozen: bool = false,
};

pub const CpuStat = struct {
    usage_usec: u64 = 0,
    user_usec: u64 = 0,
    system_usec: u64 = 0,
    nr_periods: u64 = 0,
    nr_throttled: u64 = 0,
    throttled_usec: u64 = 0,
};

pub const CpuMax = struct {
    quota: ?u64 = null,
    period: u64 = 100000,
};

pub const IoStat = struct {
    read_bytes: u64 = 0,
    write_bytes: u64 = 0,
    read_ios: u64 = 0,
    write_ios: u64 = 0,
};

pub const MemoryEvents = struct {
    low: u64 = 0,
    high: u64 = 0,
    max: u64 = 0,
    oom: u64 = 0,
    oom_kill: u64 = 0,
};

pub const Limits = struct {
    cpu_max: CpuMax = .{},
    cpu_weight: ?u32 = null,
    memory_max: ?u64 = null,
    memory_high: ?u64 = null,
    swap_max: ?u64 = null,
    pids_max: ?u64 = null,
    io_weight: ?u32 = null,
};

pub const Metrics = struct {
    pids: u32 = 0,
    memory_bytes: u64 = 0,
    memory_peak_bytes: u64 = 0,
    swap_bytes: u64 = 0,
    cpu: CpuStat = .{},
    io: IoStat = .{},
    memory_events: MemoryEvents = .{},
    events: Events = .{},
};

pub fn initAbsoluteTake(path: []const u8) @This() {
    return .{
        .path = path,
    };
}

pub fn initAbsolute(gpa: std.mem.Allocator, path: []const u8) !@This() {
    return .initAbsoluteTake(try gpa.dupe(u8, path));
}

fn isSafeCgroupName(name: []const u8, allow_slash: bool) bool {
    if (name.len == 0 or name[0] == '/')
        return false;
    if (!allow_slash and std.mem.indexOfScalar(u8, name, '/') != null)
        return false;
    var iter = std.mem.splitScalar(u8, name, '/');
    return while (iter.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, "..") or std.mem.indexOfScalar(u8, part, 0) != null)
            break false;
    } else true;
}

pub fn init(gpa: std.mem.Allocator, name: []const u8) !@This() {
    if (!isSafeCgroupName(name, true))
        return error.InvalidCgroupName;
    return .initAbsoluteTake(try std.fs.path.join(gpa, &.{ cgroup_root, name }));
}

pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
    gpa.free(self.path);
    self.* = undefined;
}

pub fn create(self: @This(), io: std.Io) !void {
    log.debug("creating cgroup {s}", .{self.path});
    return try std.Io.Dir.cwd().createDirPath(io, self.path);
}

pub fn destroy(self: @This(), io: std.Io) !void {
    log.debug("destroying cgroup {s}", .{self.path});
    return try std.Io.Dir.cwd().deleteDir(io, self.path);
}

pub fn child(self: @This(), gpa: std.mem.Allocator, sub_name: []const u8) !@This() {
    if (!isSafeCgroupName(sub_name, false))
        return error.InvalidCgroupName;
    return .initAbsoluteTake(try std.fs.path.join(gpa, &.{ self.path, sub_name }));
}

pub inline fn _write(gpa: std.mem.Allocator, io: std.Io, g: []const u8, n: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(gpa, &.{ g, n });
    defer gpa.free(path);
    var f = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .write_only });
    defer f.close(io);
    try f.writeStreamingAll(io, data);
}

pub inline fn _readalloc(gpa: std.mem.Allocator, io: std.Io, g: []const u8, n: []const u8) ![:0]const u8 {
    const path = try std.fs.path.join(gpa, &.{ g, n });
    defer gpa.free(path);
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    var buf: [4096]u8 = undefined;
    while (true) {
        const read = file.readStreaming(io, &.{&buf}) catch |err|
            if (err == error.EndOfStream)
                break
            else
                return err;
        if (read == 0)
            break;
        if (list.items.len + read > 16 << 20)
            return error.StreamTooLong;
        try list.appendSlice(gpa, buf[0..read]);
    }
    return try list.toOwnedSliceSentinel(gpa, 0);
}

pub inline fn _readbuf(gpa: std.mem.Allocator, io: std.Io, g: []const u8, n: []const u8, buf: []u8) ![]const u8 {
    const path = try std.fs.path.join(gpa, &.{ g, n });
    defer gpa.free(path);
    return try std.Io.Dir.cwd().readFile(io, path, buf);
}

pub fn procsList(self: @This(), gpa: std.mem.Allocator, io: std.Io) ![]i64 {
    const content = try _readalloc(gpa, io, self.path, cgroup_procs);
    defer gpa.free(content);
    var pids: std.ArrayList(i64) = .empty;
    defer pids.deinit(gpa);

    var it = std.mem.tokenizeAny(u8, content, " \t\r\n");
    while (it.next()) |tok| {
        const num = try std.fmt.parseInt(i64, tok, 10);
        try pids.append(gpa, num);
    }
    return try pids.toOwnedSlice(gpa);
}

pub fn procsAdd(self: @This(), gpa: std.mem.Allocator, io: std.Io, pid: i64) !void {
    log.debug("adding pid {d} to cgroup {s}", .{ pid, self.path });
    const write = try gpa.print("{d}\n", .{pid});
    defer gpa.free(write);
    try _write(gpa, io, self.path, cgroup_procs, write);
}

pub fn selfPid() i64 {
    return switch (builtin.os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => std.os.linux.getpid(),
        else => std.posix.system.getpid(),
    };
}

pub fn kill(self: @This(), gpa: std.mem.Allocator, io: std.Io) !void {
    log.debug("killing cgroup {s}", .{self.path});
    return try _write(gpa, io, self.path, cgroup_kill, "1");
}

pub fn frozenSet(self: @This(), gpa: std.mem.Allocator, io: std.Io, val: bool) !void {
    return try _write(
        gpa,
        io,
        self.path,
        cgroup_freeze,
        if (val)
            "1"
        else
            "0",
    );
}

pub fn frozenGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !bool {
    var buf: [2]u8 = undefined;
    const content = try _readbuf(gpa, io, self.path, cgroup_freeze, &buf);
    return if (content.len > 0 and content[0] == '1')
        true
    else if (content.len > 0 and content[0] == '0')
        false
    else
        error.Unexpected;
}

pub fn pidsMaxSet(self: @This(), gpa: std.mem.Allocator, io: std.Io, val: ?u64) !void {
    const write = if (val) |v|
        try gpa.print("{d}", .{v})
    else
        null;
    defer if (write) |w|
        gpa.free(w);
    try _write(gpa, io, self.path, pids_max, write orelse "max");
}

pub fn pidsMaxGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !?u64 {
    var buf: [32]u8 = undefined;
    const content = try _readbuf(gpa, io, self.path, pids_max, &buf);
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    return if (std.mem.eql(u8, trimmed, "max"))
        null
    else
        try std.fmt.parseInt(u64, trimmed, 10);
}

pub fn pidsCurrentGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !u32 {
    var buf: [32]u8 = undefined;
    const content = try _readbuf(gpa, io, self.path, pids_current, &buf);
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    return try std.fmt.parseInt(u32, trimmed, 10);
}

pub fn subtreeControlSet(self: @This(), gpa: std.mem.Allocator, io: std.Io, controllers: []const u8) !void {
    return try _write(gpa, io, self.path, cgroup_subtree_control, controllers);
}

pub fn subtreeControlGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) ![:0]const u8 {
    return try _readalloc(gpa, io, self.path, cgroup_subtree_control);
}

pub fn controllersGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) ![:0]const u8 {
    return try _readalloc(gpa, io, self.path, cgroup_controllers);
}

pub fn eventsGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !Events {
    var buf: [128]u8 = undefined;
    const content = try _readbuf(gpa, io, self.path, cgroup_events, &buf);
    var ev: Events = .{};
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "populated ")) {
            const val = std.mem.trim(u8, line["populated ".len..], " \t\r\n");
            ev.populated = std.mem.eql(u8, val, "1");
        } else if (std.mem.startsWith(u8, line, "frozen ")) {
            const val = std.mem.trim(u8, line["frozen ".len..], " \t\r\n");
            ev.frozen = std.mem.eql(u8, val, "1");
        }
    }
    return ev;
}

pub fn isActive(self: @This(), gpa: std.mem.Allocator, io: std.Io) !bool {
    const path = try std.fs.path.join(gpa, &.{ self.path, cgroup_procs });
    defer gpa.free(path);
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err|
        if (err == error.FileNotFound)
            return false
        else
            return err;
    defer file.close(io);
    var buf: [16]u8 = undefined;
    const read = file.readStreaming(io, &.{&buf}) catch |err|
        if (err == error.EndOfStream)
            return false
        else
            return err;
    return read > 0;
}

pub fn memoryMaxSet(self: @This(), gpa: std.mem.Allocator, io: std.Io, val: ?u64) !void {
    const write = if (val) |v|
        try gpa.print("{d}", .{v})
    else
        null;
    defer if (write) |w|
        gpa.free(w);
    try _write(gpa, io, self.path, memory_max, write orelse "max");
}

pub fn memoryMaxGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !?u64 {
    var buf: [32]u8 = undefined;
    const content = try _readbuf(gpa, io, self.path, memory_max, &buf);
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    return if (std.mem.eql(u8, trimmed, "max"))
        null
    else
        try std.fmt.parseInt(u64, trimmed, 10);
}

pub fn memoryHighSet(self: @This(), gpa: std.mem.Allocator, io: std.Io, val: ?u64) !void {
    const write = if (val) |v|
        try gpa.print("{d}", .{v})
    else
        null;
    defer if (write) |w|
        gpa.free(w);
    try _write(gpa, io, self.path, memory_high, write orelse "max");
}

pub fn memoryHighGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !?u64 {
    var buf: [32]u8 = undefined;
    const content = try _readbuf(gpa, io, self.path, memory_high, &buf);
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    return if (std.mem.eql(u8, trimmed, "max"))
        null
    else
        try std.fmt.parseInt(u64, trimmed, 10);
}

pub fn memoryCurrentGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !u64 {
    var buf: [32]u8 = undefined;
    const content = try _readbuf(gpa, io, self.path, memory_current, &buf);
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    return try std.fmt.parseInt(u64, trimmed, 10);
}

pub fn memoryPeakGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !u64 {
    var buf: [32]u8 = undefined;
    const content = try _readbuf(gpa, io, self.path, memory_peak, &buf);
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    return try std.fmt.parseInt(u64, trimmed, 10);
}

pub fn memorySwapMaxSet(self: @This(), gpa: std.mem.Allocator, io: std.Io, val: ?u64) !void {
    const write = if (val) |v|
        try gpa.print("{d}", .{v})
    else
        null;
    defer if (write) |w|
        gpa.free(w);
    try _write(gpa, io, self.path, memory_swap_max, write orelse "max");
}

pub fn memorySwapMaxGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !?u64 {
    var buf: [32]u8 = undefined;
    const content = try _readbuf(gpa, io, self.path, memory_swap_max, &buf);
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    return if (std.mem.eql(u8, trimmed, "max"))
        null
    else
        try std.fmt.parseInt(u64, trimmed, 10);
}

pub fn memoryOomGroupSet(self: @This(), gpa: std.mem.Allocator, io: std.Io, val: bool) !void {
    return try _write(
        gpa,
        io,
        self.path,
        memory_oom_group,
        if (val)
            "1"
        else
            "0",
    );
}

pub fn memoryOomGroupGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !bool {
    var buf: [2]u8 = undefined;
    const content = try _readbuf(gpa, io, self.path, memory_oom_group, &buf);
    return if (content.len > 0 and content[0] == '1')
        true
    else if (content.len > 0 and content[0] == '0')
        false
    else
        error.Unexpected;
}

pub fn cpuMaxSet(self: @This(), gpa: std.mem.Allocator, io: std.Io, quota: ?u64, period: ?u64) !void {
    const p = period orelse 100000;
    const write = if (quota) |q|
        try gpa.print("{d} {d}", .{ q, p })
    else
        try gpa.print("max {d}", .{p});
    defer gpa.free(write);
    try _write(gpa, io, self.path, cpu_max, write);
}

pub fn cpuMaxGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !CpuMax {
    var buf: [64]u8 = undefined;
    const content = try _readbuf(gpa, io, self.path, cpu_max, &buf);
    var it = std.mem.tokenizeScalar(u8, content, ' ');
    const quota_str = it.next() orelse return error.Unexpected;
    const period_str = it.next() orelse "100000";
    const quota: ?u64 = if (std.mem.eql(u8, quota_str, "max"))
        null
    else
        try std.fmt.parseInt(u64, quota_str, 10);
    const period = try std.fmt.parseInt(u64, std.mem.trim(u8, period_str, " \t\r\n"), 10);
    return .{
        .quota = quota,
        .period = period,
    };
}

pub fn cpuStatGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !CpuStat {
    const content = try _readalloc(gpa, io, self.path, cpu_stat);
    defer gpa.free(content);
    var stat: CpuStat = .{};
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const key = it.next() orelse continue;
        const val_str = it.next() orelse continue;
        const val = try std.fmt.parseInt(u64, val_str, 10);
        if (std.mem.eql(u8, key, "usage_usec"))
            stat.usage_usec = val
        else if (std.mem.eql(u8, key, "user_usec"))
            stat.user_usec = val
        else if (std.mem.eql(u8, key, "system_usec"))
            stat.system_usec = val
        else if (std.mem.eql(u8, key, "nr_periods"))
            stat.nr_periods = val
        else if (std.mem.eql(u8, key, "nr_throttled"))
            stat.nr_throttled = val
        else if (std.mem.eql(u8, key, "throttled_usec"))
            stat.throttled_usec = val;
    }
    return stat;
}

pub fn cpuWeightSet(self: @This(), gpa: std.mem.Allocator, io: std.Io, val: ?u32) !void {
    const write = if (val) |v|
        try gpa.print("{d}", .{v})
    else
        null;
    defer if (write) |w|
        gpa.free(w);
    try _write(gpa, io, self.path, cpu_weight, write orelse "default");
}

pub fn cpuWeightGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !?u32 {
    var buf: [32]u8 = undefined;
    const content = try _readbuf(gpa, io, self.path, cpu_weight, &buf);
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    return if (std.mem.eql(u8, trimmed, "default"))
        null
    else
        try std.fmt.parseInt(u32, trimmed, 10);
}

pub fn ioWeightSet(self: @This(), gpa: std.mem.Allocator, io: std.Io, val: ?u32) !void {
    const write = if (val) |v|
        try gpa.print("{d}", .{v})
    else
        null;
    defer if (write) |w|
        gpa.free(w);
    try _write(gpa, io, self.path, io_weight, write orelse "default");
}

pub fn ioWeightGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !?u32 {
    const content = try _readalloc(gpa, io, self.path, io_weight);
    defer gpa.free(content);
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    return if (std.mem.startsWith(u8, trimmed, "default")) blk: {
        var it = std.mem.tokenizeScalar(u8, trimmed, ' ');
        _ = it.next();
        const num = it.next() orelse break :blk null;
        break :blk try std.fmt.parseInt(u32, num, 10);
    } else try std.fmt.parseInt(u32, trimmed, 10);
}

pub fn memorySwapCurrentGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !u64 {
    var buf: [32]u8 = undefined;
    const content = try _readbuf(gpa, io, self.path, memory_swap_current, &buf);
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    return try std.fmt.parseInt(u64, trimmed, 10);
}

pub fn memoryEventsGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !MemoryEvents {
    var buf: [256]u8 = undefined;
    const content = try _readbuf(gpa, io, self.path, memory_events, &buf);
    var ev: MemoryEvents = .{};
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const key = it.next() orelse continue;
        const val_str = it.next() orelse continue;
        const val = try std.fmt.parseInt(u64, val_str, 10);
        if (std.mem.eql(u8, key, "low"))
            ev.low = val
        else if (std.mem.eql(u8, key, "high"))
            ev.high = val
        else if (std.mem.eql(u8, key, "max"))
            ev.max = val
        else if (std.mem.eql(u8, key, "oom"))
            ev.oom = val
        else if (std.mem.eql(u8, key, "oom_kill"))
            ev.oom_kill = val;
    }
    return ev;
}

pub fn ioStatGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !IoStat {
    const content = try _readalloc(gpa, io, self.path, io_stat);
    defer gpa.free(content);
    var stat: IoStat = .{};
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeAny(u8, line, " \t\r");
        _ = it.next() orelse continue;
        while (it.next()) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            const k = kv[0..eq];
            const v = try std.fmt.parseInt(u64, kv[eq + 1 ..], 10);
            if (std.mem.eql(u8, k, "rbytes"))
                stat.read_bytes += v
            else if (std.mem.eql(u8, k, "wbytes"))
                stat.write_bytes += v
            else if (std.mem.eql(u8, k, "rios"))
                stat.read_ios += v
            else if (std.mem.eql(u8, k, "wios"))
                stat.write_ios += v;
        }
    }
    return stat;
}

pub fn limitsGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !Limits {
    var dir = try std.Io.Dir.cwd().openDir(io, self.path, .{});
    dir.close(io);
    return .{
        .cpu_max = self.cpuMaxGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                .{}
            else
                return err,
        .cpu_weight = self.cpuWeightGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                null
            else
                return err,
        .memory_max = self.memoryMaxGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                null
            else
                return err,
        .memory_high = self.memoryHighGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                null
            else
                return err,
        .swap_max = self.memorySwapMaxGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                null
            else
                return err,
        .pids_max = self.pidsMaxGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                null
            else
                return err,
        .io_weight = self.ioWeightGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                null
            else
                return err,
    };
}

pub fn metricsGet(self: @This(), gpa: std.mem.Allocator, io: std.Io) !Metrics {
    var dir = try std.Io.Dir.cwd().openDir(io, self.path, .{});
    dir.close(io);
    return .{
        .pids = self.pidsCurrentGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                0
            else
                return err,
        .memory_bytes = self.memoryCurrentGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                0
            else
                return err,
        .memory_peak_bytes = self.memoryPeakGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                0
            else
                return err,
        .swap_bytes = self.memorySwapCurrentGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                0
            else
                return err,
        .cpu = self.cpuStatGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                .{}
            else
                return err,
        .io = self.ioStatGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                .{}
            else
                return err,
        .memory_events = self.memoryEventsGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                .{}
            else
                return err,
        .events = self.eventsGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                .{}
            else
                return err,
    };
}
