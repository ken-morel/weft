const std = @import("std");
const builtin = @import("builtin");

const CGroup2 = @import("CGroup2");
const race = @import("race");
const zoto = @import("zoto");
const zoton = @import("zoton");

const Deployment = @import("../client/Deployment.zig");
const World = @import("../daemon/World.zig");
const domain = @import("../domain/domain.zig");
const DotEnv = @import("../domain/DotEnv.zig");
const paths = @import("../domain/paths.zig");
const Weft = @import("../domain/Weft.zig");
const Workspace = @import("../domain/Workspace.zig");
const Scope = @import("Scope.zig");

const Task = @This();

pub const Status = union(enum) {
    preparing,
    running,
    serving,
    harvesting,
    done,
    skipped,
    failed: TaskError!u16,
    killed,
    frozen,
    not_found,
    pub const TaskError = error{ TaskSpawnFailed, TaskTimedOut, TaskSpawnError, TaskSpawnRemoteError };
    pub inline fn isActive(self: @This()) bool {
        return switch (self) {
            .preparing, .running, .serving, .harvesting, .frozen => true,
            .done, .skipped, .failed, .killed, .not_found => false,
        };
    }
    pub inline fn eq(a: @This(), b: @This()) bool {
        return if (@backingInt(a) != @backingInt(b))
            false
        else if (a != .failed)
            true
        else if (a.failed) |as|
            if (b.failed) |bs|
                bs == as
            else |_|
                false
        else |ae| if (b.failed) |_|
            false
        else |be|
            ae == be;
    }
};

id: Id,

pub const Id = struct {
    workspace: []const u8,
    deployment: Deployment.Id,
    pipeline: []const u8,
    pub fn dupe(self: @This(), alloc: std.mem.Allocator) !@This() {
        const workspace = try alloc.dupe(u8, self.workspace);
        errdefer alloc.free(workspace);
        const pipeline = try alloc.dupe(u8, self.pipeline);
        errdefer alloc.free(pipeline);
        return .{
            .workspace = workspace,
            .deployment = self.deployment,
            .pipeline = pipeline,
        };
    }
    pub fn freeDuped(self: @This(), alloc: std.mem.Allocator) void {
        alloc.free(self.workspace);
        alloc.free(self.pipeline);
    }
    pub fn eql(a: @This(), b: @This()) bool {
        return a.deployment.eql(b.deployment) and
            std.mem.eql(u8, a.workspace, b.workspace) and
            std.mem.eql(u8, a.pipeline, b.pipeline);
    }
    pub inline fn w(self: @This()) struct { []const u8 } {
        return .{self.workspace};
    }
    pub inline fn w_(self: @This(), a: anytype) struct { []const u8, @TypeOf(a) } {
        return .{ self.workspace, a };
    }
    pub inline fn wp(self: @This()) struct { []const u8, []const u8 } {
        return .{ self.workspace, self.pipeline };
    }
    pub inline fn wpd(self: @This()) struct { []const u8, []const u8, Deployment.Id } {
        return .{ self.workspace, self.pipeline, self.deployment };
    }
    pub inline fn wpd_(self: @This(), a: anytype) struct { []const u8, []const u8, Deployment.Id, @TypeOf(a) } {
        return .{ self.workspace, self.pipeline, self.deployment, a };
    }
    pub inline fn w_d(self: @This(), a: anytype) struct { []const u8, @TypeOf(a), Deployment.Id } {
        return .{ self.workspace, a, self.deployment };
    }
    pub fn fromTaskDir(path: []const u8) ?@This() {
        var p = path;
        while (p.len > 0 and p[p.len - 1] == '/')
            p = p[0 .. p.len - 1];

        var it = std.mem.splitBackwardsScalar(u8, p, '/');
        const deployment_str = it.next() orelse return null;
        const deployment = Deployment.Id.parse(deployment_str) catch return null;
        const pipeline = it.next() orelse return null;
        const task_tag = it.next() orelse return null;
        if (!std.mem.eql(u8, task_tag, "task"))
            return null;
        const workspace = it.next() orelse return null;

        return .{
            .workspace = workspace,
            .pipeline = pipeline,
            .deployment = deployment,
        };
    }
    pub fn fromCgroupName(name: []const u8) ?@This() {
        var s = name;
        if (std.mem.startsWith(u8, s, "weft/"))
            s = s["weft/".len..];
        if (std.mem.endsWith(u8, s, ".service"))
            s = s[0 .. s.len - ".service".len];
        if (std.mem.startsWith(u8, s, "weft-runner-"))
            s = s["weft-runner-".len..];

        return .parse(s);
    }
    pub fn format(self: @This(), writer: *std.Io.Writer) !void {
        try writer.print(paths.task_id_string, self.wpd());
    }

    pub fn parse(str: []const u8) ?@This() {
        var iter = std.mem.splitScalar(u8, str, '-');
        const workspace = iter.next() orelse return null;
        const pipeline = iter.next() orelse return null;
        const deployment_str = iter.next() orelse return null;
        if (iter.next() != null or workspace.len == 0 or pipeline.len == 0 or deployment_str.len == 0)
            return null;
        return .{
            .workspace = workspace,
            .pipeline = pipeline,
            .deployment = .parse(deployment_str) catch return null,
        };
    }
};

pub fn getWorkspace(self: @This()) Workspace {
    return .{
        .name = self.id.workspace,
    };
}

pub fn writeSpec(self: @This(), gpa: std.mem.Allocator, io: std.Io, spec: Spec) !void {
    const log = std.log.scoped(.task_io);
    const cwd: std.Io.Dir = .cwd();

    const spec_path = try gpa.print(paths.task_spec, self.id.wpd());
    defer gpa.free(spec_path);
    log.debug("writing spec to {s}", .{spec_path});

    var atomic = try cwd.createFileAtomic(io, spec_path, .{
        .make_path = true,
        .permissions = domain.read_only_user_permissions,
        .replace = true,
    });
    defer atomic.deinit(io);

    var buf: [4 << 10]u8 = undefined;
    var writer = atomic.file.writer(io, &buf);
    try zoto.serialize(
        null,
        &writer.interface,
        Task.Spec,
        spec,
        .{ .header = true },
    );
    try writer.flush();
    try atomic.replace(io);
}
pub fn readSpec(self: @This(), gpa: std.mem.Allocator, ara: std.mem.Allocator, io: std.Io) !Spec {
    const spec_path = try gpa.print(paths.task_spec, self.id.wpd());
    defer gpa.free(spec_path);
    var txt: []const u8 = try std.Io.Dir.cwd().readFileAlloc(io, spec_path, ara, .limited64(Task.Spec.max_size));
    return try zoto.deserialize(ara, &txt, Task.Spec, .{ .header = true });
}

pub fn writeStatus(self: @This(), gpa: std.mem.Allocator, io: std.Io, status: Status) !void {
    const log = std.log.scoped(.task_io);
    log.debug("status -> {s}", .{@tagName(status)});
    const str = try zoto.serializeAlloc(gpa, gpa, Status, status, .{ .header = true });
    defer gpa.free(str);
    const status_path = try gpa.print(paths.task_status, self.id.wpd());
    defer gpa.free(status_path);
    try race.writeFileAtomic(io, .cwd(), status_path, str, .{ .replace = true });
}
pub fn readStatus(self: @This(), gpa: std.mem.Allocator, io: std.Io) !Status {
    const status_path = try gpa.print(paths.task_status, self.id.wpd());
    defer gpa.free(status_path);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, status_path, gpa, .unlimited);
    defer gpa.free(content);
    var slice: []const u8 = content;
    return zoto.deserialize(null, &slice, Status, .{ .header = true });
}
pub fn pollStatus(
    self: @This(),
    gpa: std.mem.Allocator,
    io: std.Io,
    last: ?Status,
    interval: std.Io.Duration,
    timeout: ?std.Io.Duration,
) !?Status {
    const start = std.Io.Clock.now(.awake, io);
    while (true) {
        if (self.readStatus(gpa, io)) |status| {
            const changed = if (last) |prev|
                !prev.eq(status)
            else
                true;
            if (changed)
                return status;
        } else |err| if (err != error.FileNotFound)
            return err;

        if (timeout) |limit| {
            const elapsed = std.Io.Clock.now(.awake, io).nanoseconds - start.nanoseconds;
            if (elapsed >= limit.nanoseconds)
                return null;
        }
        try io.sleep(interval, .awake);
    }
}

pub fn writeWorld(self: @This(), gpa: std.mem.Allocator, io: std.Io, world: World.Id) !void {
    const path = try gpa.print(paths.task_world_age, self.id.wpd());
    defer gpa.free(path);

    try race.writeFileAtomic(io, .cwd(), path, &world.toString(), .{ .replace = true });
}
pub fn readWorld(self: @This(), gpa: std.mem.Allocator, io: std.Io) !World.Id {
    const path = try gpa.print(paths.task_world_age, self.id.wpd());
    defer gpa.free(path);

    var buf: [16]u8 = undefined;
    const content = try std.Io.Dir.cwd().readFile(io, path, &buf);
    return try World.Id.parse(content);
}

fn readSupervisorPid(self: @This(), gpa: std.mem.Allocator, io: std.Io) !?i32 {
    const pid_path = try gpa.print(paths.task_run_pid, self.id.wpd());
    defer gpa.free(pid_path);

    var pid_buf: [32]u8 = undefined;
    const pid_str = std.Io.Dir.cwd().readFile(io, pid_path, &pid_buf) catch |err|
        return if (err == error.FileNotFound)
            null
        else
            err;
    const trimmed = std.mem.trim(u8, pid_str, " \t\r\n");
    const pid = std.fmt.parseInt(i32, trimmed, 10) catch return null;
    return if (pid <= 1)
        null
    else
        pid;
}

pub fn kill(self: @This(), gpa: std.mem.Allocator, io: std.Io) !void {
    const log = std.log.scoped(.task_io);
    log.debug("killing task {f}", .{self.id});
    if (try self.probeLock(gpa, io)) |locked|
        if (!locked)
            return error.ProcessNotFound;
    const pid = try self.readSupervisorPid(gpa, io) orelse return error.ProcessNotFound;
    const rc = std.os.linux.kill(pid, .TERM);
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        .SRCH => return error.ProcessNotFound,
        .PERM => return error.PermissionDenied,
        else => return error.Unexpected,
    }
}

pub fn freeze(self: @This(), gpa: std.mem.Allocator, io: std.Io) !void {
    const log = std.log.scoped(.task_io);
    log.debug("freezing task {f}", .{self.id});
    if (try self.probeLock(gpa, io)) |locked|
        if (!locked)
            return error.ProcessNotFound;
    const pid = try self.readSupervisorPid(gpa, io) orelse return error.ProcessNotFound;
    const rc = std.os.linux.kill(pid, .TSTP);
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        .SRCH => return error.ProcessNotFound,
        .PERM => return error.PermissionDenied,
        else => return error.Unexpected,
    }
}

pub fn unfreeze(self: @This(), gpa: std.mem.Allocator, io: std.Io) !void {
    const log = std.log.scoped(.task_io);
    log.debug("unfreezing task {f}", .{self.id});
    if (try self.probeLock(gpa, io)) |locked|
        if (!locked)
            return error.ProcessNotFound;
    const pid = try self.readSupervisorPid(gpa, io) orelse return error.ProcessNotFound;
    const rc = std.os.linux.kill(pid, .CONT);
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        .SRCH => return error.ProcessNotFound,
        .PERM => return error.PermissionDenied,
        else => return error.Unexpected,
    }
}

pub fn acquireLock(self: @This(), gpa: std.mem.Allocator, io: std.Io) !std.Io.File {
    const lock_path = try gpa.print(paths.task_lock, self.id.wpd());
    defer gpa.free(lock_path);
    return try std.Io.Dir.cwd().createFile(io, lock_path, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
}

/// Probes the supervisor's exclusive flock without blocking.
/// Returns `null` if the lock file does not exist (e.g. task not spawned or older world).
pub fn probeLock(self: @This(), gpa: std.mem.Allocator, io: std.Io) !?bool {
    const lock_path = try gpa.print(paths.task_lock, self.id.wpd());
    defer gpa.free(lock_path);
    const file = std.Io.Dir.cwd().openFile(io, lock_path, .{
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.WouldBlock => return true,
        else => return err,
    };
    file.close(io);
    return false;
}

pub fn isActive(self: @This(), gpa: std.mem.Allocator, io: std.Io) !bool {
    if (try self.probeLock(gpa, io)) |locked|
        return locked;
    const pid = try self.readSupervisorPid(gpa, io) orelse return false;
    const rc = std.os.linux.syscall2(.kill, @as(u32, @bitCast(pid)), 0);
    return std.os.linux.errno(rc) != .SRCH;
}
pub fn sendInput(self: @This(), gpa: std.mem.Allocator, io: std.Io, data: []const u8) !bool {
    const in_path = try gpa.print(paths.task_run_in, self.id.wpd());
    defer gpa.free(in_path);
    const f = std.Io.Dir.cwd().openFile(io, in_path, .{
        .allow_directory = false,
        .lock = .exclusive,
        .mode = .write_only,
        .follow_symlinks = false,
    }) catch |err|
        return if (err == error.FileNotFound)
            false
        else
            err;
    defer f.close(io);
    try f.writeStreamingAll(io, data);
    return true;
}

pub fn cgroupName(self: @This(), gpa: std.mem.Allocator) ![]const u8 {
    return try gpa.print("weft/{f}", .{self.id});
}
pub fn cgroup(self: @This(), gpa: std.mem.Allocator) !CGroup2 {
    const name = try self.cgroupName(gpa);
    defer gpa.free(name);
    return try .init(gpa, name);
}

pub inline fn isSibling(a: @This(), b: @This()) bool {
    return std.mem.eql(u8, a.id.workspace, b.id.workspace) and
        std.mem.eql(u8, a.id.pipeline, b.id.pipeline) and
        a.id.deployment != b.id.deployment;
}
pub inline fn eql(a: @This(), b: @This()) bool {
    return std.mem.eql(u8, a.id.workspace, b.id.workspace) and
        std.mem.eql(u8, a.id.pipeline, b.id.pipeline) and
        a.id.deployment == b.id.deployment;
}

pub fn dupe(self: @This(), alloc: std.mem.Allocator) !@This() {
    return .{
        .id = try self.id.dupe(alloc),
    };
}
pub fn freeDuped(self: @This(), alloc: std.mem.Allocator) void {
    self.id.freeDuped(alloc);
}

pub const Usage = struct {
    time: std.Io.Timestamp,
    pids: u32 = 0,
    cpu_usec: u64 = 0,
    user_usec: u64 = 0,
    system_usec: u64 = 0,
    throttled_usec: u64 = 0,
    memory_bytes: u64 = 0,
    memory_peak_bytes: u64 = 0,
    swap_bytes: u64 = 0,
    io_read_bytes: u64 = 0,
    io_write_bytes: u64 = 0,
    oom_kills: u64 = 0,
};

pub const Limits = struct {
    cpu_quota: ?u64 = null,
    cpu_period: u64 = 100000,
    memory_max: ?u64 = null,
    memory_high: ?u64 = null,
    swap_max: ?u64 = null,
    pids_max: ?u64 = null,
};

pub fn limits(self: @This(), gpa: std.mem.Allocator, io: std.Io) !?Limits {
    from_cgroup: {
        var cg = try self.cgroup(gpa);
        defer cg.deinit(gpa);
        const lim = cg.limitsGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                break :from_cgroup
            else
                return err;
        return .{
            .cpu_quota = lim.cpu_max.quota,
            .cpu_period = lim.cpu_max.period,
            .memory_max = lim.memory_max,
            .memory_high = lim.memory_high,
            .swap_max = lim.swap_max,
            .pids_max = lim.pids_max,
        };
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const spec = self.readSpec(gpa, arena.allocator(), io) catch |err|
        if (err == error.FileNotFound)
            return null
        else
            return err;
    return .{
        .cpu_quota = spec.tune.cpu.quota,
        .cpu_period = spec.tune.cpu.max orelse 100000,
        .memory_max = spec.tune.mem.max,
        .memory_high = spec.tune.mem.high,
        .swap_max = spec.tune.mem.swap.max,
        .pids_max = spec.tune.io.pids_max,
    };
}

pub fn usage(self: @This(), gpa: std.mem.Allocator, io: std.Io) !?Usage {
    const now = std.Io.Clock.now(.real, io);

    from_cgroup: {
        var cg = try self.cgroup(gpa);
        defer cg.deinit(gpa);
        const m = cg.metricsGet(gpa, io) catch |err|
            if (err == error.FileNotFound)
                break :from_cgroup
            else
                return err;
        if (m.pids == 0)
            break :from_cgroup;
        return .{
            .time = now,
            .pids = m.pids,
            .cpu_usec = m.cpu.usage_usec,
            .user_usec = m.cpu.user_usec,
            .system_usec = m.cpu.system_usec,
            .throttled_usec = m.cpu.throttled_usec,
            .memory_bytes = m.memory_bytes,
            .memory_peak_bytes = m.memory_peak_bytes,
            .swap_bytes = m.swap_bytes,
            .io_read_bytes = m.io.read_bytes,
            .io_write_bytes = m.io.write_bytes,
            .oom_kills = m.memory_events.oom_kill,
        };
    }

    const root_pid = (try self.readSupervisorPid(gpa, io)) orelse return null;
    const kill_rc = std.os.linux.syscall2(.kill, @as(u32, @bitCast(root_pid)), 0);
    if (std.os.linux.errno(kill_rc) == .SRCH)
        return null;

    var res: Usage = .{ .time = now };
    proc_tree: {
        var proc_dir = std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch |err|
            if (err == error.Canceled)
                return err
            else {
                res.pids = 1;
                break :proc_tree;
            };
        defer proc_dir.close(io);

        const ProcEntry = struct { pid: i32, ppid: i32 };
        var procs: std.ArrayList(ProcEntry) = .empty;
        defer procs.deinit(gpa);

        var iter = proc_dir.iterate();
        while (iter.next(io) catch |err|
            if (err == error.Canceled)
                return err
            else
                null) |entry|
        {
            const pid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
            var path_buf: [64]u8 = undefined;
            const stat_path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{pid}) catch continue;
            var stat_buf: [512]u8 = undefined;
            const stat_str = std.Io.Dir.cwd().readFile(io, stat_path, &stat_buf) catch |err|
                if (err == error.Canceled)
                    return err
                else
                    continue;
            const rparen = std.mem.lastIndexOfScalar(u8, stat_str, ')') orelse continue;
            var it = std.mem.tokenizeScalar(u8, stat_str[rparen + 1 ..], ' ');
            _ = it.next();
            const ppid = std.fmt.parseInt(i32, it.next() orelse continue, 10) catch continue;
            try procs.append(gpa, .{ .pid = pid, .ppid = ppid });
        }

        const in_tree = try gpa.alloc(bool, procs.items.len);
        defer gpa.free(in_tree);
        @memset(in_tree, false);

        p_entry: for (procs.items, 0..) |p_entry, i|
            if (p_entry.pid == root_pid) {
                in_tree[i] = true;
                break :p_entry;
            };

        var changed = true;
        while (changed) {
            changed = false;
            for (procs.items, 0..) |child, i|
                if (!in_tree[i])
                    parent: for (procs.items, 0..) |parent, j|
                        if (in_tree[j] and child.ppid == parent.pid) {
                            in_tree[i] = true;
                            changed = true;
                            break :parent;
                        };
        }

        for (procs.items, 0..) |proc, i| {
            if (!in_tree[i])
                continue;
            res.pids += 1;

            var path_buf: [64]u8 = undefined;
            if (std.fmt.bufPrint(&path_buf, "/proc/{d}/statm", .{proc.pid})) |statm_path| {
                var statm_buf: [128]u8 = undefined;
                if (std.Io.Dir.cwd().readFile(io, statm_path, &statm_buf)) |statm_str| {
                    var it = std.mem.tokenizeScalar(u8, statm_str, ' ');
                    _ = it.next();
                    if (it.next()) |rss_str|
                        res.memory_bytes += (std.fmt.parseInt(u64, rss_str, 10) catch 0) * 4096;
                } else |err| if (err == error.Canceled)
                    return err;
            } else |_| {}

            if (std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{proc.pid})) |stat_path| {
                var stat_buf: [512]u8 = undefined;
                if (std.Io.Dir.cwd().readFile(io, stat_path, &stat_buf) catch |err|
                    if (err == error.Canceled)
                        return err
                    else
                        null) |stat_str|
                    if (std.mem.lastIndexOfScalar(u8, stat_str, ')')) |rparen| {
                        var it = std.mem.tokenizeScalar(u8, stat_str[rparen + 1 ..], ' ');
                        var idx: usize = 0;
                        var utime: u64 = 0;
                        var stime: u64 = 0;
                        tok: while (it.next()) |tok| : (idx += 1)
                            if (idx == 11) {
                                utime = std.fmt.parseInt(u64, tok, 10) catch 0;
                            } else if (idx == 12) {
                                stime = std.fmt.parseInt(u64, tok, 10) catch 0;
                                break :tok;
                            };
                        res.user_usec += utime * 10_000;
                        res.system_usec += stime * 10_000;
                        res.cpu_usec += (utime + stime) * 10_000;
                    };
            } else |_| {}
        }

        if (res.pids == 0)
            res.pids = 1;
        res.memory_peak_bytes = res.memory_bytes;
    }

    return res;
}

pub const Spec = struct {
    pub const Tune = Weft.Pipeline.Tune;
    pub const max_size = 64 << 10;
    pub const max_script_size = 60 << 10;

    id: Id,
    script: ?[]const u8,
    timeout: ?u32 = null,
    vars: []const struct { []const u8, []const u8 } = &.{},
    pkgs: []const []const u8 = &.{},
    paths: []const []const u8 = &.{},
    mounts: []const Scope.Mount = &.{},
    inputs: []const []const u8 = &.{},
    outputs: []const []const u8 = &.{},
    keep: []const Weft.Keep = &.{},
    sibling: Weft.Pipeline.HandleSibling = .{ .then = .ignore },
    service: ?Weft.Pipeline.Service = null,
    tune: Tune,
    mode: []const u8,
    restartable: bool = false,

    pub const Env = struct {
        vars: []const struct { []const u8, []const u8 } = &.{},
        pkgs: []const []const u8 = &.{},
        paths: []const []const u8 = &.{},

        pub fn apply(
            self: @This(),
            gpa: std.mem.Allocator,
            env_map: *std.process.Environ.Map,
            base_path: []const u8,
            nix_store_path: []const u8,
            mode: []const u8,
            workspace: []const u8,
        ) !void {
            var path_writer: std.Io.Writer.Allocating = .init(gpa);
            defer path_writer.deinit();

            for (self.pkgs) |pkg|
                try path_writer.writer.print("{s}/{s}/bin:", .{ nix_store_path, pkg });

            for (self.paths) |p|
                try path_writer.writer.print("{s}:", .{p});

            try path_writer.writer.writeAll(base_path);
            try path_writer.writer.flush();

            const path_val = try path_writer.toOwnedSlice();
            defer gpa.free(path_val);

            try env_map.put("PATH", path_val);
            try env_map.put("WEFT_VERSION", @import("build").version_str);
            try env_map.put("WEFT_MODE", mode);
            try env_map.put("WEFT_WORKSPACE", workspace);

            for (self.vars) |kv|
                try env_map.put(kv.@"0", kv.@"1");
        }
    };

    pub fn toNamespaceLeaky(self: @This(), ara: std.mem.Allocator) !Scope.Namespace {
        var vars: zoton.Map([]const u8) = .empty;
        for (self.vars) |kv|
            try vars.set(ara, kv.@"0", kv.@"1");

        return .{
            .vars = vars,
            .pkgs = self.pkgs,
            .paths = self.paths,
            .mounts = self.mounts,
        };
    }

    pub fn fromNamespaceLeaky(self: @This(), ara: std.mem.Allocator, ns: Scope.Namespace) !@This() {
        var spec = self;
        const vars = try ara.alloc(struct { []const u8, []const u8 }, ns.vars.items.len);
        for (ns.vars.items, 0..) |kv, i|
            vars[i] = .{ try ara.dupe(u8, kv.@"0"), try ara.dupe(u8, kv.@"1") };
        spec.vars = vars;

        const pkgs = try ara.alloc([]const u8, ns.pkgs.len);
        for (ns.pkgs, 0..) |pkg, i|
            pkgs[i] = try ara.dupe(u8, pkg);
        spec.pkgs = pkgs;

        const paths_out = try ara.alloc([]const u8, ns.paths.len);
        for (ns.paths, 0..) |p, i|
            paths_out[i] = try ara.dupe(u8, p);
        spec.paths = paths_out;

        const mounts = try ara.alloc(Scope.Mount, ns.mounts.len);
        for (ns.mounts, 0..) |m, i|
            mounts[i] = .{ try ara.dupe(u8, m.@"0"), m.@"1", try ara.dupe(u8, m.@"2") };
        spec.mounts = mounts;

        return spec;
    }
};

pub const Plan = struct {
    pub const Call = struct {
        bind: []const u8,
        call: []const u8,
        literal: Scope.Namespace = .empty,
        vars: zoton.Map([]const u8) = .empty,

        pub fn dupeLeaky(self: @This(), ara: std.mem.Allocator) !@This() {
            var lit_vars: zoton.Map([]const u8) = .empty;
            for (self.literal.vars.items) |kv|
                try lit_vars.set(ara, try ara.dupe(u8, kv.@"0"), try ara.dupe(u8, kv.@"1"));

            var lit_arts: zoton.Map([]const u8) = .empty;
            for (self.literal.artifacts.items) |kv|
                try lit_arts.set(ara, try ara.dupe(u8, kv.@"0"), try ara.dupe(u8, kv.@"1"));

            var link_vars: zoton.Map([]const u8) = .empty;
            for (self.vars.items) |kv|
                try link_vars.set(ara, try ara.dupe(u8, kv.@"0"), try ara.dupe(u8, kv.@"1"));

            return .{
                .bind = try ara.dupe(u8, self.bind),
                .call = try ara.dupe(u8, self.call),
                .literal = .{
                    .vars = lit_vars,
                    .artifacts = lit_arts,
                },
                .vars = link_vars,
            };
        }
    };

    pub const Env = struct {
        vars: []const struct { []const u8, []const u8 } = &.{},
        pkgs: []const []const u8 = &.{},
        paths: []const []const u8 = &.{},
        mounts: []const Scope.Mount = &.{},
        calls: []const Call = &.{},
        links: Scope.Links = .empty,
    };

    const VarVal = union(enum) {
        literal: []const u8,
        expr: []const u8,
    };

    const ResolvedEnv = struct {
        name: []const u8,
        vars: []const struct { []const u8, VarVal } = &.{},
        pkgs: []const []const u8 = &.{},
        paths: []const []const u8 = &.{},
        mounts: []const Scope.Mount = &.{},
        calls: []const Call = &.{},
        pkg_links: []const []const u8 = &.{},
        path_links: []const []const u8 = &.{},
        mount_links: []const []const u8 = &.{},
        vars_from_links: []const []const u8 = &.{},
    };

    base: Spec,
    calls: []const Call = &.{},
    links: Scope.Links = .empty,

    fn hasBind(binds: []const []const u8, name: []const u8) bool {
        return for (binds) |b| {
            if (std.mem.eql(u8, b, name))
                break true;
        } else false;
    }

    fn findParent(parents: []const ResolvedEnv, name: []const u8) ?ResolvedEnv {
        return for (parents) |p| {
            if (std.mem.eql(u8, p.name, name))
                break p;
        } else null;
    }

    fn appendUnique(ara: std.mem.Allocator, list: *std.ArrayList([]const u8), item: []const u8) !void {
        for (list.items) |existing|
            if (std.mem.eql(u8, existing, item))
                return;
        try list.append(ara, try ara.dupe(u8, item));
    }

    fn resolveRefLeaky(
        ara: std.mem.Allocator,
        self_name: []const u8,
        var_map: std.StringHashMapUnmanaged(VarVal),
        ns_vars: std.StringHashMapUnmanaged([]const u8),
        available_binds: []const []const u8,
        parents: []const ResolvedEnv,
        ref: Scope.Ref,
        depth: u8,
    ) anyerror!VarVal {
        if (depth >= 64)
            return error.EnvCycle;
        if (ref.ns()) |ns_name|
            if (!std.mem.eql(u8, ns_name, self_name)) {
                if (findParent(parents, ns_name)) |parent|
                    return for (parent.vars) |pv| {
                        if (std.mem.eql(u8, pv.@"0", ref.key()))
                            break pv.@"1";
                    } else error.MissingEnviron;
                return if (hasBind(available_binds, ns_name))
                    .{ .expr = ref.raw }
                else
                    error.NamespaceNotFound;
            };
        return if (var_map.get(ref.key())) |val|
            val
        else if (ns_vars.get(ref.key())) |next_expr|
            try resolveExprLeaky(ara, self_name, var_map, ns_vars, available_binds, parents, next_expr, depth + 1)
        else
            error.MissingEnviron;
    }

    fn resolveExprLeaky(
        ara: std.mem.Allocator,
        self_name: []const u8,
        var_map: std.StringHashMapUnmanaged(VarVal),
        ns_vars: std.StringHashMapUnmanaged([]const u8),
        available_binds: []const []const u8,
        parents: []const ResolvedEnv,
        expr: []const u8,
        depth: u8,
    ) anyerror!VarVal {
        if (std.mem.indexOfScalar(u8, expr, '{') == null)
            return try resolveRefLeaky(ara, self_name, var_map, ns_vars, available_binds, parents, try .parse(expr), depth);

        var out: std.ArrayList(u8) = .empty;
        var has_runtime = false;
        var pos: usize = 0;
        while (std.mem.indexOfScalarPos(u8, expr, pos, '{')) |open| {
            try out.appendSlice(ara, expr[pos..open]);
            const close = std.mem.indexOfScalarPos(u8, expr, open + 1, '}') orelse return error.InvalidFormat;
            switch (try resolveRefLeaky(ara, self_name, var_map, ns_vars, available_binds, parents, try .parse(expr[open + 1 .. close]), depth)) {
                .literal => |val| try out.appendSlice(ara, val),
                .expr => |sub| {
                    has_runtime = true;
                    if (std.mem.indexOfScalar(u8, sub, '{') != null)
                        try out.appendSlice(ara, sub)
                    else {
                        try out.append(ara, '{');
                        try out.appendSlice(ara, sub);
                        try out.append(ara, '}');
                    }
                },
            }
            pos = close + 1;
        }
        try out.appendSlice(ara, expr[pos..]);
        const result = try out.toOwnedSlice(ara);
        return if (has_runtime)
            .{ .expr = result }
        else
            .{ .literal = result };
    }

    pub fn resolveEnvLeaky(
        gpa: std.mem.Allocator,
        ara: std.mem.Allocator,
        io: std.Io,
        mode: []const u8,
        envs: []const Weft.Env,
        all_calls: zoton.NamedMap(.bind, Weft.PluginCall),
        dotenv: DotEnv,
        env: Weft.Env,
        inputs: ?[]const []const u8,
    ) !Env {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const alloc = arena.allocator();

        const resolved = try _resolveEnvLeaky(gpa, alloc, io, mode, envs, all_calls, dotenv, env, inputs, 0);

        var static_vars: std.ArrayList(struct { []const u8, []const u8 }) = .empty;
        var var_links: zoton.Map([]const u8) = .empty;
        for (resolved.vars) |entry| switch (entry.@"1") {
            .literal => |val| try static_vars.append(ara, .{ try ara.dupe(u8, entry.@"0"), try ara.dupe(u8, val) }),
            .expr => |expr| try var_links.set(ara, try ara.dupe(u8, entry.@"0"), try ara.dupe(u8, expr)),
        };

        const pkgs = try ara.alloc([]const u8, resolved.pkgs.len);
        for (resolved.pkgs, 0..) |pkg, i|
            pkgs[i] = try ara.dupe(u8, pkg);

        const paths_out = try ara.alloc([]const u8, resolved.paths.len);
        for (resolved.paths, 0..) |p, i|
            paths_out[i] = try ara.dupe(u8, p);

        const mounts = try ara.alloc(Scope.Mount, resolved.mounts.len);
        for (resolved.mounts, 0..) |m, i|
            mounts[i] = .{ try ara.dupe(u8, m.@"0"), m.@"1", try ara.dupe(u8, m.@"2") };

        const pkg_links = try ara.alloc([]const u8, resolved.pkg_links.len);
        for (resolved.pkg_links, 0..) |ns_name, i|
            pkg_links[i] = try ara.dupe(u8, ns_name);

        const path_links = try ara.alloc([]const u8, resolved.path_links.len);
        for (resolved.path_links, 0..) |ns_name, i|
            path_links[i] = try ara.dupe(u8, ns_name);

        const mount_links = try ara.alloc([]const u8, resolved.mount_links.len);
        for (resolved.mount_links, 0..) |ns_name, i|
            mount_links[i] = try ara.dupe(u8, ns_name);

        const vars_from_links = try ara.alloc([]const u8, resolved.vars_from_links.len);
        for (resolved.vars_from_links, 0..) |ns_name, i|
            vars_from_links[i] = try ara.dupe(u8, ns_name);

        const calls = try ara.alloc(Call, resolved.calls.len);
        for (resolved.calls, 0..) |c, i|
            calls[i] = try c.dupeLeaky(ara);

        return .{
            .vars = try static_vars.toOwnedSlice(ara),
            .pkgs = pkgs,
            .paths = paths_out,
            .mounts = mounts,
            .calls = calls,
            .links = .{
                .vars = var_links,
                .vars_from = vars_from_links,
                .pkgs = pkg_links,
                .paths = path_links,
                .mounts = mount_links,
            },
        };
    }

    fn _resolveEnvLeaky(
        gpa: std.mem.Allocator,
        ara: std.mem.Allocator,
        io: std.Io,
        mode: []const u8,
        envs: []const Weft.Env,
        all_calls: zoton.NamedMap(.bind, Weft.PluginCall),
        dotenv: DotEnv,
        env: Weft.Env,
        inputs: ?[]const []const u8,
        level: u8,
    ) !ResolvedEnv {
        const log = std.log.scoped(.env_resolve);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const alloc = arena.allocator();
        if (level > 100) {
            log.err("Went more than 100 levels deep at '{s}' while resolving environment", .{env.name});
            return error.EnvCycle;
        }

        var parents: std.ArrayList(ResolvedEnv) = try .initCapacity(alloc, env.uses.len);
        for (env.uses) |use_spec|
            if (Weft.stripMode(mode, use_spec)) |use_name| {
                const use: ResolvedEnv = for (envs) |envs_entry| {
                    if (std.mem.eql(u8, envs_entry.name, use_name))
                        break try _resolveEnvLeaky(
                            gpa,
                            alloc,
                            io,
                            mode,
                            envs,
                            all_calls,
                            dotenv,
                            envs_entry,
                            inputs,
                            level + 1,
                        );
                } else {
                    log.err("Environment {s} uses environment {s} which doesn't exist", .{ env.name, use_name });
                    return error.EnvironNotFound;
                };
                parents.appendAssumeCapacity(use);
            };

        var pkgs: std.ArrayList([]const u8) = try .initCapacity(ara, env.pkgs.len);
        for (env.pkgs) |pkg|
            if (Weft.stripMode(mode, pkg)) |p|
                pkgs.appendAssumeCapacity(try ara.dupe(u8, p));
        for (parents.items) |parent|
            for (parent.pkgs) |pkg|
                for (pkgs.items) |item| {
                    if (std.mem.eql(u8, item, pkg))
                        break;
                } else try pkgs.append(ara, try ara.dupe(u8, pkg));

        var path_list: std.ArrayList([]const u8) = try .initCapacity(ara, env.paths.len);
        for (env.paths) |raw_p|
            if (Weft.stripMode(mode, raw_p)) |p|
                path_list.appendAssumeCapacity(try ara.dupe(u8, p));
        for (parents.items) |parent|
            for (parent.paths) |p|
                for (path_list.items) |item| {
                    if (std.mem.eql(u8, item, p))
                        break;
                } else try path_list.append(ara, try ara.dupe(u8, p));

        var mounts: std.ArrayList(Scope.Mount) = try .initCapacity(ara, env.mounts.len);
        for (env.mounts) |m|
            if (Weft.stripMode(mode, m.@"0")) |target|
                mounts.appendAssumeCapacity(.{ try ara.dupe(u8, target), m.@"1", try ara.dupe(u8, m.@"2") });
        for (parents.items) |parent|
            for (parent.mounts) |m|
                for (mounts.items) |existing| {
                    if (std.mem.eql(u8, existing.@"0", m.@"0"))
                        break;
                } else try mounts.append(ara, .{ try ara.dupe(u8, m.@"0"), m.@"1", try ara.dupe(u8, m.@"2") });

        var calls: std.ArrayList(Call) = .empty;
        var available_binds: std.ArrayList([]const u8) = .empty;
        for (parents.items) |parent|
            for (parent.calls) |p_call|
                if (!hasBind(available_binds.items, p_call.bind)) {
                    if (findParent(parents.items, p_call.bind) != null) {
                        log.err("Environment '{s}' has a namespace collision between parent environment and plugin call '{s}'", .{ env.name, p_call.bind });
                        return error.DuplicateNamespace;
                    }
                    const duped = try p_call.dupeLeaky(ara);
                    try calls.append(ara, duped);
                    try available_binds.append(alloc, duped.bind);
                };

        var pkg_links: std.ArrayList([]const u8) = .empty;
        var path_links: std.ArrayList([]const u8) = .empty;
        var mount_links: std.ArrayList([]const u8) = .empty;
        var vars_from_links: std.ArrayList([]const u8) = .empty;
        for (parents.items) |parent| {
            for (parent.pkg_links) |ns_name|
                try appendUnique(ara, &pkg_links, ns_name);
            for (parent.path_links) |ns_name|
                try appendUnique(ara, &path_links, ns_name);
            for (parent.mount_links) |ns_name|
                try appendUnique(ara, &mount_links, ns_name);
            for (parent.vars_from_links) |ns_name|
                try appendUnique(ara, &vars_from_links, ns_name);
        }

        var var_map: std.StringHashMapUnmanaged(VarVal) = .empty;
        for (env.vars.items) |env_var|
            if (Weft.stripMode(mode, env_var.@"0")) |name| {
                if (env_var.@"1" orelse dotenv.get(env.name, name)) |val|
                    try var_map.put(alloc, name, .{ .literal = val })
                else parent: for (parents.items) |parent| {
                    for (parent.vars) |parent_var|
                        if (std.mem.eql(u8, parent_var.@"0", name)) {
                            try var_map.put(alloc, name, parent_var.@"1");
                            break :parent;
                        };
                } else {
                    log.err("Environment {s} requires variable {s} which couldn't be found in mode {s}", .{ env.name, name, mode });
                    return error.MissingEnviron;
                }
            };

        var ns_vars: std.StringHashMapUnmanaged([]const u8) = .empty;
        for (env.namespace.vars.items) |entry|
            if (Weft.stripMode(mode, entry.@"0")) |name| {
                if (var_map.contains(name)) {
                    log.err("Environment {s} defines variable {s} in both .vars and .namespace.vars", .{ env.name, name });
                    return error.DuplicateEnviron;
                } else try ns_vars.put(alloc, name, entry.@"1");
            };

        for ([2][]const []const u8{ env.namespace.vars_from, env.namespace.uses }) |list|
            for (list) |vf_spec|
                if (Weft.stripMode(mode, vf_spec)) |ns_name|
                    if (findParent(parents.items, ns_name)) |parent|
                        for (parent.vars) |pv|
                            if (!var_map.contains(pv.@"0") and !ns_vars.contains(pv.@"0"))
                                try var_map.put(alloc, pv.@"0", pv.@"1");

        for (env.namespace.calls) |call_spec|
            if (Weft.stripMode(mode, call_spec)) |bind_name| {
                if (std.mem.eql(u8, bind_name, env.name) or findParent(parents.items, bind_name) != null) {
                    log.err("Environment '{s}' has a namespace collision with plugin call '{s}'", .{ env.name, bind_name });
                    return error.DuplicateNamespace;
                }
                if (hasBind(available_binds.items, bind_name))
                    continue;
                const call = all_calls.get(bind_name) orelse {
                    log.err("Environment {s} references unknown plugin call '{s}'", .{ env.name, bind_name });
                    return error.PluginCallNotFound;
                };
                const sep = std.mem.indexOfScalar(u8, call.call, ':') orelse call.call.len;
                if (sep == 0) {
                    log.err("Plugin call '{s}' in environment '{s}' has empty plugin name", .{ call.call, env.name });
                    return error.InvalidPluginCall;
                }

                var lit_vars: zoton.Map([]const u8) = .empty;
                for (call.vars.items) |kv|
                    if (Weft.stripMode(mode, kv.@"0")) |k|
                        try lit_vars.set(ara, try ara.dupe(u8, k), try ara.dupe(u8, kv.@"1"));

                var lit_arts: zoton.Map([]const u8) = .empty;
                for (call.artifacts.items) |kv|
                    if (Weft.stripMode(mode, kv.@"0")) |k| {
                        if (inputs) |in_list| {
                            const found = for (in_list) |inp| {
                                if (std.mem.eql(u8, inp, kv.@"1"))
                                    break true;
                            } else false;
                            if (!found) {
                                log.err("Plugin call '{s}' in environment '{s}' references artifact '{s}' not listed in pipeline .in", .{ bind_name, env.name, kv.@"1" });
                                return error.ArtifactNotFound;
                            }
                        } else {
                            log.err("Plugin call '{s}' in environment '{s}' references artifact '{s}' outside a pipeline", .{ bind_name, env.name, kv.@"1" });
                            return error.ArtifactNotFound;
                        }
                        try lit_arts.set(ara, try ara.dupe(u8, k), try ara.dupe(u8, kv.@"1"));
                    };

                var link_vars: zoton.Map([]const u8) = .empty;
                for (call.namespace.vars.items) |kv|
                    if (Weft.stripMode(mode, kv.@"0")) |k| {
                        const resolved_val = resolveExprLeaky(
                            alloc,
                            env.name,
                            var_map,
                            ns_vars,
                            available_binds.items,
                            parents.items,
                            kv.@"1",
                            0,
                        ) catch |err| {
                            log.err("Plugin call '{s}' in environment '{s}' failed to resolve var '{s}' -> '{s}': {any}", .{ bind_name, env.name, k, kv.@"1", err });
                            return err;
                        };
                        switch (resolved_val) {
                            .literal => |val| try lit_vars.set(ara, try ara.dupe(u8, k), try ara.dupe(u8, val)),
                            .expr => |expr| try link_vars.set(ara, try ara.dupe(u8, k), try ara.dupe(u8, expr)),
                        }
                    };

                const owned_bind = try ara.dupe(u8, bind_name);
                try calls.append(ara, .{
                    .bind = owned_bind,
                    .call = try ara.dupe(u8, call.call),
                    .literal = .{
                        .vars = lit_vars,
                        .artifacts = lit_arts,
                    },
                    .vars = link_vars,
                });
                try available_binds.append(alloc, owned_bind);
            };

        var ns_vars_iter = ns_vars.iterator();
        while (ns_vars_iter.next()) |entry| {
            const resolved_val = resolveExprLeaky(
                alloc,
                env.name,
                var_map,
                ns_vars,
                available_binds.items,
                parents.items,
                entry.value_ptr.*,
                0,
            ) catch |err| {
                log.err("Environment '{s}' failed to resolve .namespace.vars '{s}' -> '{s}': {any}", .{ env.name, entry.key_ptr.*, entry.value_ptr.*, err });
                return err;
            };
            try var_map.put(alloc, entry.key_ptr.*, resolved_val);
        }

        for (env.namespace.pkgs) |pkg_spec|
            if (Weft.stripMode(mode, pkg_spec)) |ns_name| {
                if (findParent(parents.items, ns_name) != null)
                    continue;
                if (!hasBind(available_binds.items, ns_name)) {
                    log.err("Environment '{s}' references unknown package namespace '{s}'", .{ env.name, ns_name });
                    return error.NamespaceNotFound;
                }
                try appendUnique(ara, &pkg_links, ns_name);
            };

        for (env.namespace.paths) |path_spec|
            if (Weft.stripMode(mode, path_spec)) |ns_name| {
                if (findParent(parents.items, ns_name) != null)
                    continue;
                if (!hasBind(available_binds.items, ns_name)) {
                    log.err("Environment '{s}' references unknown path namespace '{s}'", .{ env.name, ns_name });
                    return error.NamespaceNotFound;
                }
                try appendUnique(ara, &path_links, ns_name);
            };

        for (env.namespace.mounts) |mount_spec|
            if (Weft.stripMode(mode, mount_spec)) |ns_name| {
                if (findParent(parents.items, ns_name) != null)
                    continue;
                if (!hasBind(available_binds.items, ns_name)) {
                    log.err("Environment '{s}' references unknown mount namespace '{s}'", .{ env.name, ns_name });
                    return error.NamespaceNotFound;
                }
                try appendUnique(ara, &mount_links, ns_name);
            };

        for (env.namespace.vars_from) |vf_spec|
            if (Weft.stripMode(mode, vf_spec)) |ns_name| {
                if (findParent(parents.items, ns_name) != null)
                    continue;
                if (!hasBind(available_binds.items, ns_name)) {
                    log.err("Environment '{s}' references unknown vars_from namespace '{s}'", .{ env.name, ns_name });
                    return error.NamespaceNotFound;
                }
                try appendUnique(ara, &vars_from_links, ns_name);
            };

        for (env.namespace.uses) |use_spec|
            if (Weft.stripMode(mode, use_spec)) |ns_name| {
                if (findParent(parents.items, ns_name) != null)
                    continue;
                if (!hasBind(available_binds.items, ns_name)) {
                    log.err("Environment '{s}' references unknown namespace '{s}'", .{ env.name, ns_name });
                    return error.NamespaceNotFound;
                }
                try appendUnique(ara, &vars_from_links, ns_name);
                try appendUnique(ara, &pkg_links, ns_name);
                try appendUnique(ara, &path_links, ns_name);
                try appendUnique(ara, &mount_links, ns_name);
            };

        const final_vars = try ara.alloc(struct { []const u8, VarVal }, var_map.size);
        var var_map_iter = var_map.iterator();
        var i: usize = 0;
        while (var_map_iter.next()) |entry| : (i += 1) {
            final_vars[i].@"0" = try ara.dupe(u8, entry.key_ptr.*);
            final_vars[i].@"1" = switch (entry.value_ptr.*) {
                .literal => |val| .{ .literal = try ara.dupe(u8, val) },
                .expr => |expr| .{ .expr = try ara.dupe(u8, expr) },
            };
        }

        return .{
            .name = try ara.dupe(u8, env.name),
            .vars = final_vars,
            .pkgs = try pkgs.toOwnedSlice(ara),
            .paths = try path_list.toOwnedSlice(ara),
            .mounts = try mounts.toOwnedSlice(ara),
            .calls = try calls.toOwnedSlice(ara),
            .pkg_links = try pkg_links.toOwnedSlice(ara),
            .path_links = try path_links.toOwnedSlice(ara),
            .mount_links = try mount_links.toOwnedSlice(ara),
            .vars_from_links = try vars_from_links.toOwnedSlice(ara),
        };
    }

    pub fn resolveLeaky(
        gpa: std.mem.Allocator,
        ara: std.mem.Allocator,
        io: std.Io,
        config: *const Weft,
        pipeline: *const Weft.Pipeline,
        deployment_id: Deployment.Id,
        mode: []const u8,
        dotenv: DotEnv,
        script: ?[]const u8,
    ) !@This() {
        const log = std.log.scoped(.task_resolve);
        if (script) |s|
            if (s.len > Spec.max_script_size) {
                log.err("Large scripts/binaries should be imported as source artifacts", .{});
                return error.ScriptTooLarge;
            };
        const env = try resolveEnvLeaky(gpa, ara, io, mode, config.environments.items, config.calls, dotenv, pipeline.environ(), pipeline.in);
        const outputs: []const []const u8 = if (pipeline.out) |o|
            o
        else
            try ara.dupe([]const u8, &.{pipeline.name});

        var keep: std.ArrayList(Weft.Keep) = try .initCapacity(ara, pipeline.keep.items.len);
        for (pipeline.keep.items) |k|
            if (Weft.stripMode(mode, k.@"0")) |name|
                keep.appendAssumeCapacity(.{ try ara.dupe(u8, name), try ara.dupe(u8, k.@"1") });

        return .{
            .base = .{
                .id = .{
                    .deployment = deployment_id,
                    .pipeline = pipeline.name,
                    .workspace = config.workspace,
                },
                .script = script,
                .timeout = pipeline.timeout,
                .vars = env.vars,
                .pkgs = env.pkgs,
                .paths = env.paths,
                .mounts = env.mounts,
                .inputs = pipeline.in,
                .outputs = outputs,
                .keep = try keep.toOwnedSlice(ara),
                .sibling = pipeline.sibling,
                .service = pipeline.service,
                .tune = pipeline.tune,
                .mode = mode,
                .restartable = pipeline.restart,
            },
            .calls = env.calls,
            .links = env.links,
        };
    }
};

pub fn createActiveLink(self: @This(), gpa: std.mem.Allocator, io: std.Io) !void {
    const task_dir_path = try gpa.print(paths.task, self.id.wpd());
    defer gpa.free(task_dir_path);
    const active_link_path = try gpa.printSentinel(paths.weft_active_link, .{self.id}, 0);
    defer gpa.free(active_link_path);
    try std.Io.Dir.cwd().symLinkAtomic(io, task_dir_path, active_link_path, .{ .is_directory = true });
}

pub fn deleteActiveLink(self: @This(), gpa: std.mem.Allocator, io: std.Io) void {
    const active_link_path = gpa.print(paths.weft_active_link, .{self.id}) catch return;
    defer gpa.free(active_link_path);
    std.Io.Dir.cwd().deleteFile(io, active_link_path) catch {};
}

pub const ActiveIterator = struct {
    dir: std.Io.Dir,
    iter: std.Io.Dir.Iterator,
    path: [std.posix.PATH_MAX]u8,

    pub fn init(io: std.Io) !@This() {
        const active_dir = try std.Io.Dir.cwd().openDir(io, paths.weft_active, .{ .iterate = true });
        const iter = active_dir.iterate();
        return .{
            .dir = active_dir,
            .iter = iter,
            .path = undefined,
        };
    }
    pub fn deinit(self: *@This(), io: std.Io) void {
        self.dir.close(io);
        self.* = undefined;
    }
    pub fn next(self: *@This(), io: std.Io) !?Task {
        const log = std.log.scoped(.active_tasks);
        const path = while (try self.iter.next(io)) |entry|
            if (entry.kind == .sym_link)
                break self.path[0..try self.dir.readLink(io, entry.name, &self.path)]
            else
                log.warn("Non symlink file type {any} in /var/lib/weft/active: {s}", .{ entry.kind, entry.name })
        else
            return null;

        return .{ .id = Id.fromTaskDir(path) orelse return error.InvalidTaskDir };
    }
};

pub fn iterate(io: std.Io) !ActiveIterator {
    return try .init(io);
}
