const std = @import("std");

const DaemonInstall = @import("../../daemon/DaemonInstall.zig");
const domain = @import("../../domain/domain.zig");
const paths = @import("../../domain/paths.zig");
const proto = @import("../../domain/proto.zig");
const Task = @import("../../domain/Task.zig");
const EventFd = @import("EventFd");
const zoto = @import("zoto");

const fs = @import("fs.zig");
const Sandbox = @import("Sandbox.zig");
const siblings = @import("siblings.zig");
const log = std.log.scoped(.supervisor_supervise);

const PendingAction = enum {
    none,
    kill,
    freeze,
};

task: Task,
spec: *const Task.Spec,
sandbox: Sandbox,
srv: std.Io.net.Server,
sig_fd: EventFd,
task_deadline_ns: ?i96,
service_deadline_ns: ?i96,

killed: bool = false,
skipped_at_ready: bool = false,
serving: bool = false,
timed_out: bool = false,
harvested: bool = false,
enter_serving: bool = false,
pending_action: PendingAction = .none,

pub fn init(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    task: Task,
    spec: *const Task.Spec,
    isolate: DaemonInstall.Isolate,
    sig_fd: EventFd,
    uid: u32,
) !@This() {
    var srv = try listenSocket(gpa, io, cwd, task, uid);
    errdefer {
        srv.deinit(io);
        unlinkSocket(gpa, io, task);
    }

    const sandbox: Sandbox = try .start(gpa, io, task, spec, isolate);
    const now_ns = std.Io.Clock.now(.awake, io).nanoseconds;

    return .{
        .task = task,
        .spec = spec,
        .sandbox = sandbox,
        .srv = srv,
        .sig_fd = sig_fd,
        .task_deadline_ns = if (spec.timeout) |secs|
            now_ns + @as(i96, secs) * std.time.ns_per_s
        else
            null,
        .service_deadline_ns = if (spec.service) |svc| switch (svc.ready) {
            .after, .within => |secs| now_ns + @as(i96, secs) * std.time.ns_per_s,
        } else null,
    };
}

pub fn deinit(self: *@This(), gpa: std.mem.Allocator, io: std.Io) void {
    self.sandbox.deinit(gpa, io);
    self.srv.deinit(io);
    unlinkSocket(gpa, io, self.task);
    self.* = undefined;
}

pub fn run(self: *@This(), gpa: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir) !std.process.Child.Term {
    const sock_ev: EventFd = .{
        .fd = self.srv.socket.handle,
        .owned = false,
    };
    while (true) {
        const timeout_ms = self.nextTimeoutMs(io);
        const ready = try EventFd.poll(3, .{ self.sandbox.pid_fd, self.sig_fd, sock_ev }, timeout_ms);
        if (ready.interrupted)
            continue;

        self.enter_serving = false;

        if (self.handleTimeout(gpa, io))
            continue;

        if (ready.isReadable(1))
            try self.handleSignals(gpa, io);

        if (ready.isReadable(2)) {
            try self.handleSocket(io);
            try self.applyPendingAction(gpa, io);
        }

        if (self.enter_serving and !self.serving and !self.killed and !self.timed_out)
            if (try self.transitionToServing(gpa, io, cwd))
                continue;

        if (ready.isReady(0))
            if (try self.sandbox.wait(self.killed)) |term|
                return term;
    }
}

pub fn reportExit(self: *const @This(), gpa: std.mem.Allocator, io: std.Io, term: std.process.Child.Term) !bool {
    defer switch (term) {
        .exited => |code| log.info("task exited with code {d}", .{code}),
        .signal => |sig| log.err("task terminated by signal {s}", .{@tagName(sig)}),
        .stopped => |sig| log.err("task stopped by signal {s}", .{@tagName(sig)}),
        .unknown => |code| log.err("task terminated with unknown status {d}", .{code}),
    };

    if (self.skipped_at_ready) {
        log.info("task skipped", .{});
        try self.task.writeStatus(gpa, io, .skipped);
    } else if (self.killed) {
        log.info("task killed", .{});
        try self.task.writeStatus(gpa, io, .killed);
    } else if (self.timed_out)
        try self.task.writeStatus(gpa, io, .{ .failed = error.TaskTimedOut })
    else switch (term) {
        .exited => |code| if (code != 0)
            try self.task.writeStatus(gpa, io, .{ .failed = code })
        else
            return true,
        .signal => |sig| try self.task.writeStatus(gpa, io, .{ .failed = 128 + @as(u16, @truncate(@backingInt(sig))) }),
        .stopped, .unknown => try self.task.writeStatus(gpa, io, .{ .failed = error.TaskSpawnFailed }),
    }
    return false;
}

fn listenSocket(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    task: Task,
    uid: u32,
) !std.Io.net.Server {
    const sock_path = try gpa.printSentinel(paths.task_run_sock, task.id.wpd(), 0);
    defer gpa.free(sock_path);

    std.Io.Dir.deleteFileAbsolute(
        io,
        sock_path,
    ) catch |err|
        if (err != error.FileNotFound)
            return err;

    const sock_addr: std.Io.net.UnixAddress = try .init(sock_path);
    var srv = try sock_addr.listen(io, .{});
    errdefer {
        srv.deinit(io);
        std.Io.Dir.deleteFileAbsolute(io, sock_path) catch {};
    }

    if (std.os.linux.errno(std.os.linux.fchmodat(std.os.linux.AT.FDCWD, sock_path.ptr, 0o600)) != .SUCCESS)
        return error.ChmodFailed;
    try domain.chown(cwd, sock_path, uid, uid);
    const fl_rc = std.os.linux.fcntl(srv.socket.handle, std.os.linux.F.GETFL, 0);
    if (std.os.linux.errno(fl_rc) == .SUCCESS)
        _ = std.os.linux.fcntl(
            srv.socket.handle,
            std.os.linux.F.SETFL,
            fl_rc | @backingInt(std.os.linux.O{ .NONBLOCK = true }),
        );
    return srv;
}

fn unlinkSocket(gpa: std.mem.Allocator, io: std.Io, task: Task) void {
    const sock_path = gpa.printSentinel(paths.task_run_sock, task.id.wpd(), 0) catch return;
    defer gpa.free(sock_path);
    std.Io.Dir.deleteFileAbsolute(io, sock_path) catch {};
}

fn nextTimeoutMs(self: *const @This(), io: std.Io) ?i32 {
    if (self.timed_out)
        return null;
    const next_dl: ?i96 = if (!self.serving)
        if (self.task_deadline_ns) |d|
            if (self.service_deadline_ns) |sd|
                @min(d, sd)
            else
                d
        else
            self.service_deadline_ns
    else
        self.task_deadline_ns;

    return if (next_dl) |dl| timeout_ms: {
        const now_ns = std.Io.Clock.now(.awake, io).nanoseconds;
        const rem_ns = dl - now_ns;
        break :timeout_ms if (rem_ns <= 0)
            0
        else
            @intCast(@min(@divFloor(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms), std.math.maxInt(i32)));
    } else null;
}

fn handleTimeout(self: *@This(), gpa: std.mem.Allocator, io: std.Io) bool {
    const poll_now = std.Io.Clock.now(.awake, io).nanoseconds;
    return if (!self.timed_out and self.task_deadline_ns != null and poll_now >= (self.task_deadline_ns orelse unreachable)) task_timeout: {
        log.err("task timed out after {d}s, terminating", .{self.spec.timeout orelse 0});
        self.timed_out = true;
        self.sandbox.kill(gpa, io);
        break :task_timeout true;
    } else if (!self.timed_out and !self.serving and self.service_deadline_ns != null and poll_now >= (self.service_deadline_ns orelse unreachable))
        switch ((self.spec.service orelse unreachable).ready) {
            .after => service_ready: {
                self.enter_serving = true;
                break :service_ready false;
            },
            .within => |secs| service_timeout: {
                log.err("service failed to become ready within {d}s, terminating", .{secs});
                self.timed_out = true;
                self.sandbox.kill(gpa, io);
                break :service_timeout true;
            },
        }
    else
        false;
}

fn handleSignals(self: *@This(), gpa: std.mem.Allocator, io: std.Io) std.Io.Cancelable!void {
    while (self.sig_fd.readSignal()) |sig| switch (sig) {
        .TERM => {
            log.info("received kill signal, terminating task", .{});
            self.killed = true;
            self.sandbox.kill(gpa, io);
        },
        .TSTP => {
            log.info("received freeze signal, freezing task", .{});
            try self.sandbox.freeze(gpa, io);
            self.task.writeStatus(
                gpa,
                io,
                .frozen,
            ) catch |err| {
                if (err == error.Canceled)
                    return error.Canceled;
                log.warn("failed to write frozen status: {s}", .{@errorName(err)});
            };
        },
        .CONT => {
            log.info("received unfreeze signal, unfreezing task", .{});
            try self.sandbox.unfreeze(gpa, io);
            const resume_status: Task.Status = if (self.serving) .serving else .running;
            self.task.writeStatus(
                gpa,
                io,
                resume_status,
            ) catch |err| {
                if (err == error.Canceled)
                    return error.Canceled;
                log.warn("failed to write resumed status: {s}", .{@errorName(err)});
            };
        },
        else => {},
    };
}

fn handleSocket(self: *@This(), io: std.Io) std.Io.Cancelable!void {
    var conn = self.srv.accept(io) catch |err|
        if (err == error.Canceled)
            return error.Canceled
        else
            return;
    defer conn.close(io);

    const tv: std.os.linux.timeval = .{ .sec = 0, .usec = 250_000 };
    _ = std.os.linux.setsockopt(
        conn.socket.handle,
        std.os.linux.SOL.SOCKET,
        std.os.linux.SO.RCVTIMEO,
        std.mem.asBytes(&tv).ptr,
        @sizeOf(std.os.linux.timeval),
    );
    _ = std.os.linux.setsockopt(
        conn.socket.handle,
        std.os.linux.SOL.SOCKET,
        std.os.linux.SO.SNDTIMEO,
        std.mem.asBytes(&tv).ptr,
        @sizeOf(std.os.linux.timeval),
    );

    var rbuf: [256]u8 = undefined;
    var reader = conn.reader(io, &rbuf);
    _ = reader.interface.fillMore() catch {
        if (reader.err) |re|
            if (re == error.Canceled)
                return error.Canceled;
    };
    var slice: []const u8 = reader.interface.buffered();

    const req = zoto.deserialize(null, &slice, proto.supervised.Req, .{ .header = true }) catch return;
    const res: proto.Rm(proto.supervised.Res) = self.handleRequest(req);

    var wbuf: [128]u8 = undefined;
    var writer = conn.writer(io, &wbuf);
    zoto.serialize(null, &writer.interface, proto.Rm(proto.supervised.Res), res, .{ .header = true }) catch {};
    writer.interface.flush() catch {
        if (writer.err) |we|
            if (we == error.Canceled)
                return error.Canceled;
    };
}

fn handleRequest(self: *@This(), req: proto.supervised.Req) proto.Rm(proto.supervised.Res) {
    return switch (req) {
        .ready => if (self.spec.service != null) ready: {
            if (!self.serving)
                self.enter_serving = true;
            break :ready .{ .ok = .{} };
        } else .{ .err = .take("NotAService", "task is not configured as a service") },
        .kill => kill: {
            self.pending_action = .kill;
            break :kill .{ .ok = .{} };
        },
        .freeze => freeze: {
            self.pending_action = .freeze;
            break :freeze .{ .ok = .{} };
        },
    };
}

fn applyPendingAction(self: *@This(), gpa: std.mem.Allocator, io: std.Io) std.Io.Cancelable!void {
    const action = self.pending_action;
    self.pending_action = .none;
    switch (action) {
        .none => {},
        .kill => {
            log.info("task requested kill, terminating task", .{});
            self.killed = true;
            self.sandbox.kill(gpa, io);
        },
        .freeze => {
            log.info("task requested freeze, freezing task", .{});
            try self.sandbox.freeze(gpa, io);
            self.task.writeStatus(
                gpa,
                io,
                .frozen,
            ) catch |err| {
                if (err == error.Canceled)
                    return error.Canceled;
                log.warn("failed to write frozen status: {s}", .{@errorName(err)});
            };
        },
    }
}

fn transitionToServing(self: *@This(), gpa: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir) !bool {
    const svc = self.spec.service orelse unreachable;
    if (svc.siblings == .ready) {
        const res = siblings.resolve(
            gpa,
            io,
            &self.task,
            self.spec.sibling,
            self.sig_fd,
            self.sandbox.pid_fd,
        ) catch |err| {
            self.sandbox.kill(gpa, io);
            return err;
        };
        switch (res) {
            .proceed => {},
            .skip => {
                self.skipped_at_ready = true;
                self.sandbox.kill(gpa, io);
                return true;
            },
            .killed => {
                self.killed = true;
                self.sandbox.kill(gpa, io);
                return true;
            },
        }
    }
    if (!self.harvested) {
        fs.harvestArtifacts(
            gpa,
            io,
            cwd,
            self.task,
            self.spec.outputs,
            true,
        ) catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            log.warn("failed to harvest service outputs: {s}", .{@errorName(err)});
        };
        self.harvested = true;
    }
    self.serving = true;
    log.info("service ready, transitioning to serving", .{});
    self.task.writeStatus(
        gpa,
        io,
        .serving,
    ) catch |err| {
        if (err == error.Canceled)
            return error.Canceled;
        log.warn("failed to write serving status: {s}", .{@errorName(err)});
    };
    return false;
}
