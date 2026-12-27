const std = @import("std");
const errs = @import("errs");

const World = @import("World.zig");
const paths = @import("../domain/paths.zig");
const Task = @import("../domain/Task.zig");
const log = std.log.scoped(.monitor);

prev_ticks: ?CpuTicks = null,
cpu_model: ?[]const u8 = null,

pub const Stats = struct {
    pub const Cpu = struct {
        model: []const u8,
        usage: u8,
        iowait: u8,
        steal: u8,
        freq: u32,
        cores: u16,
    };

    pub const Ram = struct {
        total: u64,
        used: u64,
        avail: u64,
        cached: u64,
    };

    pub const Swap = struct {
        total: u64,
        used: u64,
    };

    pub const Disk = struct {
        total: u64,
        used: u64,
        read_bytes: u64,
        write_bytes: u64,
    };

    pub const Net = struct {
        rx_bytes: u64,
        tx_bytes: u64,
        tcp_conns: u32,
    };

    pub const ActiveTask = struct {
        id: Task.Id,
        status: Task.Status,
        world: ?World.Id = null,
        started: ?std.Io.Timestamp = null,
        status_time: ?std.Io.Timestamp = null,
        timeout: ?u32 = null,
        mode: []const u8 = "",
        usage: ?Task.Usage = null,
    };

    pub const Daemon = struct {
        warps: [2]u16 = .{ 0, 0 },
        zockets: [2]u16 = .{ 0, 0 },
        rss_bytes: u64 = 0,
        version: []const u8 = "",
        world: ?World.Id = null,
    };

    time: std.Io.Timestamp,
    cpu: Cpu,
    ram: Ram,
    swap: Swap,
    disk: Disk,
    net: Net,
    load: [3]f32,
    threads: [2]u32,
    active_tasks: []const ActiveTask,
    daemon: Daemon = .{},

    pub fn free(self: @This(), gpa: std.mem.Allocator) void {
        gpa.free(self.cpu.model);
        gpa.free(self.daemon.version);
        for (self.active_tasks) |active| {
            active.id.freeDuped(gpa);
            gpa.free(active.mode);
        }
        gpa.free(self.active_tasks);
    }
};

const CpuTicks = struct {
    user: u64 = 0,
    nice: u64 = 0,
    system: u64 = 0,
    idle: u64 = 0,
    iowait: u64 = 0,
    irq: u64 = 0,
    softirq: u64 = 0,
    steal: u64 = 0,

    fn total(self: @This()) u64 {
        return self.user + self.nice + self.system + self.idle + self.iowait + self.irq + self.softirq + self.steal;
    }

    fn busy(self: @This()) u64 {
        return self.user + self.nice + self.system + self.irq + self.softirq + self.steal;
    }
};

pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
    if (self.cpu_model) |m|
        gpa.free(m);
    self.* = undefined;
}

pub fn fetch(self: *@This(), gpa: std.mem.Allocator, io: std.Io, daemon_in: Stats.Daemon) !Stats {
    const time = std.Io.Clock.now(.real, io);
    const cpu = try self.fetchCpu(gpa, io);
    errdefer gpa.free(cpu.model);
    const mem = try fetchRamSwap(io);
    const disk = try fetchDisk(io);
    const net = try fetchNet(io);
    const sched = try fetchLoad(io);
    const active_tasks = try fetchActiveTasks(gpa, io);
    var daemon = daemon_in;
    daemon.rss_bytes = try fetchSelfRss(io);
    daemon.version = try gpa.dupe(u8, daemon_in.version);

    return .{
        .time = time,
        .cpu = cpu,
        .ram = mem.ram,
        .swap = mem.swap,
        .disk = disk,
        .net = net,
        .load = sched.load,
        .threads = sched.threads,
        .active_tasks = active_tasks,
        .daemon = daemon,
    };
}

fn fetchSelfRss(io: std.Io) std.Io.Cancelable!u64 {
    var buf: [128]u8 = undefined;
    const file = std.Io.Dir.openFileAbsolute(io, "/proc/self/statm", .{}) catch |err|
        if (err == error.Canceled)
            return error.Canceled
        else
            return 0;
    defer file.close(io);
    const n = file.readPositionalAll(io, &buf, 0) catch |err|
        if (err == error.Canceled)
            return error.Canceled
        else
            return 0;
    var it = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
    _ = it.next() orelse return 0;
    const rss_pages_str = it.next() orelse return 0;
    const rss_pages = std.fmt.parseInt(u64, rss_pages_str, 10) catch return 0;
    return rss_pages * std.heap.page_size_min;
}

fn fetchCpu(self: *@This(), gpa: std.mem.Allocator, io: std.Io) !Stats.Cpu {
    var stat_buf: [4096]u8 = undefined;
    const stat_content = (try readFile(io, "/proc/stat", &stat_buf)) orelse "";

    var cur: CpuTicks = .{};
    var core_count: u16 = 0;
    var lines = std.mem.splitScalar(u8, stat_content, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "cpu ")) {
            var it = std.mem.tokenizeScalar(u8, trimmed[4..], ' ');
            cur.user = parseNextU64(&it);
            cur.nice = parseNextU64(&it);
            cur.system = parseNextU64(&it);
            cur.idle = parseNextU64(&it);
            cur.iowait = parseNextU64(&it);
            cur.irq = parseNextU64(&it);
            cur.softirq = parseNextU64(&it);
            cur.steal = parseNextU64(&it);
        } else if (std.mem.startsWith(u8, trimmed, "cpu") and trimmed.len > 3 and std.ascii.isDigit(trimmed[3]))
            core_count += 1;
    }

    const rates: struct { usage: u8, iowait: u8, steal: u8 } = rates: {
        const tot_diff = if (self.prev_ticks) |p| cur.total() -| p.total() else cur.total();
        if (tot_diff == 0)
            break :rates .{ .usage = 0, .iowait = 0, .steal = 0 };
        const busy_diff = if (self.prev_ticks) |p| cur.busy() -| p.busy() else cur.busy();
        const iow_diff = if (self.prev_ticks) |p| cur.iowait -| p.iowait else cur.iowait;
        const stl_diff = if (self.prev_ticks) |p| cur.steal -| p.steal else cur.steal;
        break :rates .{
            .usage = @intCast(@min(100, (busy_diff * 100) / tot_diff)),
            .iowait = @intCast(@min(100, (iow_diff * 100) / tot_diff)),
            .steal = @intCast(@min(100, (stl_diff * 100) / tot_diff)),
        };
    };
    self.prev_ticks = cur;

    var freq: u32 = 0;
    var freq_buf: [64]u8 = undefined;
    if (try readFile(io, "/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq", &freq_buf)) |content| {
        const khz = std.fmt.parseInt(u32, std.mem.trim(u8, content, " \t\r\n"), 10) catch 0;
        freq = khz / 1000;
    }

    if (self.cpu_model == null or freq == 0) {
        var cpuinfo_buf: [8192]u8 = undefined;
        if (try readFile(io, "/proc/cpuinfo", &cpuinfo_buf)) |cpuinfo| {
            var clines = std.mem.splitScalar(u8, cpuinfo, '\n');
            while (clines.next()) |cline| {
                const trimmed = std.mem.trim(u8, cline, " \t\r");
                if (self.cpu_model == null and std.mem.startsWith(u8, trimmed, "model name")) {
                    if (std.mem.indexOfScalar(u8, trimmed, ':')) |sep| {
                        const val = std.mem.trim(u8, trimmed[sep + 1 ..], " \t");
                        self.cpu_model = try gpa.dupe(u8, val);
                    }
                } else if (freq == 0 and std.mem.startsWith(u8, trimmed, "cpu MHz"))
                    if (std.mem.indexOfScalar(u8, trimmed, ':')) |sep| {
                        const val = std.mem.trim(u8, trimmed[sep + 1 ..], " \t");
                        freq = @intFromFloat(std.fmt.parseFloat(f64, val) catch 0);
                    };
            }
        }
    }

    return .{
        .model = try gpa.dupe(u8, self.cpu_model orelse "Unknown"),
        .usage = rates.usage,
        .iowait = rates.iowait,
        .steal = rates.steal,
        .freq = freq,
        .cores = if (core_count > 0) core_count else 1,
    };
}

fn fetchRamSwap(io: std.Io) !struct { ram: Stats.Ram, swap: Stats.Swap } {
    var buf: [4096]u8 = undefined;
    const content = (try readFile(io, "/proc/meminfo", &buf)) orelse "";

    var mem_total: u64 = 0;
    var mem_avail: u64 = 0;
    var mem_free: u64 = 0;
    var mem_cached: u64 = 0;
    var swap_total: u64 = 0;
    var swap_free: u64 = 0;

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "MemTotal:"))
            mem_total = parseMeminfoKb(line) * 1024
        else if (std.mem.startsWith(u8, line, "MemAvailable:"))
            mem_avail = parseMeminfoKb(line) * 1024
        else if (std.mem.startsWith(u8, line, "MemFree:"))
            mem_free = parseMeminfoKb(line) * 1024
        else if (std.mem.startsWith(u8, line, "Cached:"))
            mem_cached = parseMeminfoKb(line) * 1024
        else if (std.mem.startsWith(u8, line, "SwapTotal:"))
            swap_total = parseMeminfoKb(line) * 1024
        else if (std.mem.startsWith(u8, line, "SwapFree:"))
            swap_free = parseMeminfoKb(line) * 1024;
    }

    const avail = if (mem_avail > 0) mem_avail else mem_free;
    return .{
        .ram = .{
            .total = mem_total,
            .used = mem_total -| avail,
            .avail = avail,
            .cached = mem_cached,
        },
        .swap = .{
            .total = swap_total,
            .used = swap_total -| swap_free,
        },
    };
}

fn fetchDisk(io: std.Io) !Stats.Disk {
    const Statfs = extern struct {
        f_type: isize,
        f_bsize: isize,
        f_blocks: usize,
        f_bfree: usize,
        f_bavail: usize,
        f_files: usize,
        f_ffree: usize,
        f_fsid: [2]i32,
        f_namelen: isize,
        f_frsize: isize,
        f_flags: isize,
        f_spare: [4]isize,
    };

    var st: Statfs = undefined;
    var disk_total: u64 = 0;
    var disk_used: u64 = 0;
    var rc = std.os.linux.syscall2(.statfs, @intFromPtr(paths.weft_lib.ptr), @intFromPtr(&st));
    if (rc != 0)
        rc = std.os.linux.syscall2(.statfs, @intFromPtr("/"), @intFromPtr(&st));
    if (rc == 0 and st.f_blocks > 0) {
        const bsize: u64 = @intCast(if (st.f_frsize > 0) st.f_frsize else st.f_bsize);
        disk_total = st.f_blocks * bsize;
        disk_used = disk_total -| (st.f_bfree * bsize);
    }

    var read_bytes: u64 = 0;
    var write_bytes: u64 = 0;
    var ds_buf: [16384]u8 = undefined;
    if (try readFile(io, "/proc/diskstats", &ds_buf)) |content| {
        var dlines = std.mem.splitScalar(u8, content, '\n');
        while (dlines.next()) |line| {
            var it = std.mem.tokenizeAny(u8, line, " \t\r");
            _ = it.next();
            _ = it.next();
            const dev = it.next() orelse continue;
            if (std.mem.startsWith(u8, dev, "loop") or std.mem.startsWith(u8, dev, "ram"))
                continue;
            _ = it.next();
            _ = it.next();
            const sec_r = parseNextU64(&it);
            _ = it.next();
            _ = it.next();
            const sec_w = parseNextU64(&it);
            read_bytes += sec_r * 512;
            write_bytes += sec_w * 512;
        }
    }

    return .{
        .total = disk_total,
        .used = disk_used,
        .read_bytes = read_bytes,
        .write_bytes = write_bytes,
    };
}

fn fetchNet(io: std.Io) !Stats.Net {
    var buf: [8192]u8 = undefined;
    const content = (try readFile(io, "/proc/net/dev", &buf)) orelse return .{ .rx_bytes = 0, .tx_bytes = 0, .tcp_conns = 0 };

    var total_rx: u64 = 0;
    var total_tx: u64 = 0;
    var lo_rx: u64 = 0;
    var lo_tx: u64 = 0;
    var has_phys = false;

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or std.mem.indexOfScalar(u8, trimmed, '|') != null)
            continue;
        const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse continue;
        const iface = std.mem.trim(u8, trimmed[0..colon], " \t");
        var it = std.mem.tokenizeAny(u8, trimmed[colon + 1 ..], " \t");
        const rx = parseNextU64(&it);
        inline for (0..7) |_|
            _ = it.next();
        const tx = parseNextU64(&it);
        if (std.mem.eql(u8, iface, "lo")) {
            lo_rx += rx;
            lo_tx += tx;
        } else {
            total_rx += rx;
            total_tx += tx;
            has_phys = true;
        }
    }

    var tcp: u32 = 0;
    var sock_buf: [512]u8 = undefined;
    if (try readFile(io, "/proc/net/sockstat", &sock_buf)) |sock_content| {
        var slines = std.mem.splitScalar(u8, sock_content, '\n');
        sline: while (slines.next()) |sline| {
            const trimmed = std.mem.trim(u8, sline, " \t\r");
            if (std.mem.startsWith(u8, trimmed, "TCP:")) {
                var it = std.mem.tokenizeScalar(u8, trimmed[4..], ' ');
                while (it.next()) |tok|
                    if (std.mem.eql(u8, tok, "inuse")) {
                        tcp = std.fmt.parseInt(u32, it.next() orelse "0", 10) catch 0;
                        break :sline;
                    };
            }
        }
    }

    return .{
        .rx_bytes = if (has_phys) total_rx else lo_rx,
        .tx_bytes = if (has_phys) total_tx else lo_tx,
        .tcp_conns = tcp,
    };
}

fn fetchLoad(io: std.Io) !struct { load: [3]f32, threads: [2]u32 } {
    var buf: [128]u8 = undefined;
    const content = (try readFile(io, "/proc/loadavg", &buf)) orelse return .{ .load = .{ 0, 0, 0 }, .threads = .{ 0, 0 } };
    var it = std.mem.tokenizeScalar(u8, content, ' ');
    const l1 = it.next() orelse return .{ .load = .{ 0, 0, 0 }, .threads = .{ 0, 0 } };
    const l2 = it.next() orelse return .{ .load = .{ 0, 0, 0 }, .threads = .{ 0, 0 } };
    const l3 = it.next() orelse return .{ .load = .{ 0, 0, 0 }, .threads = .{ 0, 0 } };
    const thr = it.next() orelse "";
    var run: u32 = 0;
    var tot: u32 = 0;
    if (std.mem.indexOfScalar(u8, thr, '/')) |slash| {
        run = std.fmt.parseInt(u32, thr[0..slash], 10) catch 0;
        tot = std.fmt.parseInt(u32, thr[slash + 1 ..], 10) catch 0;
    }
    return .{
        .load = .{
            std.fmt.parseFloat(f32, l1) catch 0,
            std.fmt.parseFloat(f32, l2) catch 0,
            std.fmt.parseFloat(f32, l3) catch 0,
        },
        .threads = .{ run, tot },
    };
}

fn fetchActiveTasks(gpa: std.mem.Allocator, io: std.Io) ![]const Stats.ActiveTask {
    var list: std.ArrayList(Stats.ActiveTask) = .empty;
    errdefer {
        for (list.items) |active| {
            active.id.freeDuped(gpa);
            gpa.free(active.mode);
        }
        list.deinit(gpa);
    }

    var tasks = (try errs.ignore(Task.iterate(io), error{FileNotFound})) orelse return &.{};
    defer tasks.deinit(io);

    while (try tasks.next(io)) |task| {
        const tid = task.id;

        const duplicate = existing: for (list.items) |existing| {
            if (std.mem.eql(u8, existing.id.workspace, tid.workspace) and
                std.mem.eql(u8, existing.id.pipeline, tid.pipeline) and
                existing.id.deployment == tid.deployment)
                break :existing true;
        } else false;
        if (duplicate)
            continue;

        if (!(try task.isActive(gpa, io)))
            continue;
        const status = (try errs.warnIgnore(log, task.readStatus(gpa, io), error{FileNotFound}, "failed to read status for {f}", .{tid})) orelse continue;
        switch (status) {
            .preparing, .running, .serving, .harvesting, .frozen => {},
            .done, .skipped, .failed, .killed, .not_found => continue,
        }

        const world: ?World.Id = try errs.warnIgnore(log, task.readWorld(gpa, io), error{FileNotFound}, "failed to read world for {f}", .{tid});
        const usage: ?Task.Usage = (try errs.warn(log, task.usage(gpa, io), "failed to read usage for {f}", .{tid})) orelse null;

        var spec_arena: std.heap.ArenaAllocator = .init(gpa);
        defer spec_arena.deinit();
        const spec_alloc = spec_arena.allocator();

        const spec_path = try spec_alloc.print(paths.task_spec, tid.wpd());
        const started: ?std.Io.Timestamp = if (try errs.warnIgnore(log, std.Io.Dir.cwd().statFile(io, spec_path, .{}), error{FileNotFound}, "failed to stat spec for {f}", .{tid})) |st|
            st.mtime
        else
            null;

        const status_path = try spec_alloc.print(paths.task_status, tid.wpd());
        const status_time: ?std.Io.Timestamp = if (try errs.warnIgnore(log, std.Io.Dir.cwd().statFile(io, status_path, .{}), error{FileNotFound}, "failed to stat status for {f}", .{tid})) |st|
            st.mtime
        else
            null;

        const maybe_spec = try errs.warnIgnore(log, task.readSpec(gpa, spec_alloc, io), error{FileNotFound}, "failed to read spec for {f}", .{tid});
        const timeout: ?u32 = if (maybe_spec) |s| s.timeout else null;
        const mode = try gpa.dupe(u8, if (maybe_spec) |s| s.mode else "");
        errdefer gpa.free(mode);

        const duped_id = try tid.dupe(gpa);
        errdefer duped_id.freeDuped(gpa);

        try list.append(gpa, .{
            .id = duped_id,
            .status = status,
            .world = world,
            .started = started,
            .status_time = status_time,
            .timeout = timeout,
            .mode = mode,
            .usage = usage,
        });
    }

    return try list.toOwnedSlice(gpa);
}

fn parseMeminfoKb(line: []const u8) u64 {
    const sep = std.mem.indexOfScalar(u8, line, ':') orelse return 0;
    var it = std.mem.tokenizeScalar(u8, line[sep + 1 ..], ' ');
    const num = it.next() orelse return 0;
    return std.fmt.parseInt(u64, num, 10) catch 0;
}

fn parseNextU64(it: anytype) u64 {
    const s = it.next() orelse return 0;
    return std.fmt.parseInt(u64, s, 10) catch 0;
}

fn readFile(io: std.Io, path: []const u8, buf: []u8) !?[]const u8 {
    const file = (try errs.swallow(std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }))) orelse return null;
    defer file.close(io);
    const n = (try errs.swallow(file.readPositionalAll(io, buf, 0))) orelse return null;
    return buf[0..n];
}
