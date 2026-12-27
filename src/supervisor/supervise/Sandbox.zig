const std = @import("std");

const DaemonInstall = @import("../../daemon/DaemonInstall.zig");
const Task = @import("../../domain/Task.zig");
const Weft = @import("../../domain/Weft.zig");
const CGroup2 = @import("CGroup2");
const EventFd = @import("EventFd");
const log = std.log.scoped(.supervisor_supervise);

const default_max_pids = 256;

cgroup: ?CGroup2,
child_pid: std.posix.pid_t,
pid_fd: EventFd,
isolate: DaemonInstall.Isolate,
reaped: bool = false,

pub fn start(
    gpa: std.mem.Allocator,
    io: std.Io,
    task: Task,
    spec: *const Task.Spec,
    isolate: DaemonInstall.Isolate,
) !@This() {
    if (isolate.pid) {
        if (std.os.linux.errno(std.os.linux.unshare(std.os.linux.CLONE.NEWPID)) != .SUCCESS)
            return error.UnsharePidFailed;
        log.debug("unshared pid namespace", .{});
    }

    var cgroup = if (isolate.cgroups)
        try setupCgroup(gpa, io, task, &spec.tune)
    else
        null;
    errdefer if (cgroup) |*cg| {
        cg.kill(gpa, io) catch {};
        cg.destroy(io) catch {};
        cg.deinit(gpa);
    };

    const isolate_arg = try gpa.print("{d}", .{@backingInt(isolate)});
    defer gpa.free(isolate_arg);

    var depl_buf = task.id.deployment.toString();
    const child = try std.process.spawn(io, .{
        .argv = &.{
            "/proc/self/exe",
            "supervisor",
            "init",
            task.id.workspace,
            task.id.pipeline,
            &depl_buf,
            isolate_arg,
        },
    });
    const child_pid: std.posix.pid_t = child.id orelse unreachable;
    errdefer {
        if (!isolate.cgroups)
            _ = std.os.linux.kill(-child_pid, .KILL);
        _ = std.os.linux.kill(child_pid, .KILL);
    }

    const pid_fd: EventFd = try .init(.{ .pid = .{ .pid = child_pid } });
    log.debug("task running in sandbox (pid {d})", .{child_pid});

    return .{
        .cgroup = cgroup,
        .child_pid = child_pid,
        .pid_fd = pid_fd,
        .isolate = isolate,
    };
}

pub fn deinit(self: *@This(), gpa: std.mem.Allocator, io: std.Io) void {
    if (!self.reaped)
        self.pid_fd.sendSignal(.KILL) catch {};
    self.pid_fd.deinit();
    if (self.cgroup) |*cg| {
        cg.kill(gpa, io) catch {};
        cg.destroy(io) catch {};
        cg.deinit(gpa);
    } else if (!self.isolate.cgroups and !self.reaped) {
        _ = std.os.linux.kill(-self.child_pid, .KILL);
        _ = std.os.linux.kill(self.child_pid, .KILL);
    }
    self.* = undefined;
}

pub fn kill(self: *@This(), gpa: std.mem.Allocator, io: std.Io) void {
    if (self.cgroup) |*cg| {
        if (!self.reaped)
            self.pid_fd.sendSignal(.KILL) catch {};
        cg.kill(
            gpa,
            io,
        ) catch |err|
            log.warn("failed to kill cgroup: {s}", .{@errorName(err)});
    } else {
        _ = std.os.linux.kill(-self.child_pid, .KILL);
        _ = std.os.linux.kill(self.child_pid, .KILL);
    }
}

pub fn freeze(self: *@This(), gpa: std.mem.Allocator, io: std.Io) std.Io.Cancelable!void {
    if (self.cgroup) |*cg|
        cg.frozenSet(
            gpa,
            io,
            true,
        ) catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            log.warn("failed to freeze cgroup: {s}", .{@errorName(err)});
        }
    else {
        _ = std.os.linux.kill(-self.child_pid, .STOP);
        _ = std.os.linux.kill(self.child_pid, .STOP);
    }
}

pub fn unfreeze(self: *@This(), gpa: std.mem.Allocator, io: std.Io) std.Io.Cancelable!void {
    if (self.cgroup) |*cg|
        cg.frozenSet(
            gpa,
            io,
            false,
        ) catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            log.warn("failed to unfreeze cgroup: {s}", .{@errorName(err)});
        }
    else {
        _ = std.os.linux.kill(-self.child_pid, .CONT);
        _ = std.os.linux.kill(self.child_pid, .CONT);
    }
}

pub fn wait(self: *@This(), killed: bool) !?std.process.Child.Term {
    var child_status: u32 = 0;
    const res = std.os.linux.waitpid(self.child_pid, @ptrCast(&child_status), 0);
    const err = std.os.linux.errno(res);
    if (err == .INTR or (err == .SUCCESS and std.os.linux.W.IFSTOPPED(child_status)))
        return null;
    self.reaped = true;
    return if (err != .SUCCESS)
        if (killed)
            .{ .signal = .KILL }
        else wait_err: {
            log.err("waitpid error: {s}", .{@tagName(err)});
            break :wait_err error.TaskFailed;
        }
    else if (std.os.linux.W.IFEXITED(child_status))
        .{ .exited = std.os.linux.W.EXITSTATUS(child_status) }
    else if (std.os.linux.W.IFSIGNALED(child_status))
        .{ .signal = std.os.linux.W.TERMSIG(child_status) }
    else
        .{ .unknown = child_status };
}

fn setupCgroup(
    gpa: std.mem.Allocator,
    io: std.Io,
    task: Task,
    tune: *const Weft.Pipeline.Tune,
) !CGroup2 {
    var cgroup = try task.cgroup(gpa);
    errdefer cgroup.deinit(gpa);

    try cgroup.create(io);
    errdefer cgroup.destroy(io) catch {};

    log.debug("Configuring cgroup: {s}", .{cgroup.path});
    log.debug("cgroup created", .{});

    if ((tune.cpu.quota orelse tune.cpu.max) != null)
        try cgroup.cpuMaxSet(gpa, io, tune.cpu.quota, tune.cpu.max);
    if (tune.io.io_weight) |w|
        try cgroup.ioWeightSet(gpa, io, w);
    if (tune.mem.max) |r|
        try cgroup.memoryMaxSet(gpa, io, r);
    if (tune.mem.high) |r|
        try cgroup.memoryHighSet(gpa, io, r);
    if (tune.mem.swap.max) |s|
        try cgroup.memorySwapMaxSet(gpa, io, s);
    try cgroup.pidsMaxSet(gpa, io, tune.io.pids_max orelse default_max_pids);
    log.debug("cgroup configured", .{});
    return cgroup;
}
