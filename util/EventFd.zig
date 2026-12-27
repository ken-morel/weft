const std = @import("std");

const EventFd = @This();

pub const Opts = union(enum) {
    manual: struct {
        initval: u32 = 0,
        nonblock: bool = true,
        cloexec: bool = true,
        semaphore: bool = false,
    },
    signal: struct {
        signals: []const std.os.linux.SIG,
        block: bool = true,
        nonblock: bool = true,
        cloexec: bool = true,
    },
    pid: struct {
        pid: std.posix.pid_t,
        nonblock: bool = false,
    },
    timer: struct {
        clock: std.os.linux.timerfd_clockid_t = .MONOTONIC,
        nonblock: bool = true,
        cloexec: bool = true,
    },
    fd: struct {
        fd: std.os.linux.fd_t,
        owned: bool = false,
    },
};

pub const PollItem = struct {
    ev: EventFd,
    events: i16 = std.os.linux.POLL.IN,
};

fd: std.os.linux.fd_t,
owned: bool = true,

pub fn init(init_opts: Opts) !@This() {
    return opts: switch (init_opts) {
        .manual => |opts| {
            var flags: u32 = 0;
            if (opts.cloexec)
                flags |= std.os.linux.EFD.CLOEXEC;
            if (opts.nonblock)
                flags |= std.os.linux.EFD.NONBLOCK;
            if (opts.semaphore)
                flags |= std.os.linux.EFD.SEMAPHORE;

            const rc = std.os.linux.eventfd(opts.initval, flags);
            break :opts if (std.os.linux.errno(rc) != .SUCCESS)
                error.EventfdFailed
            else
                .{
                    .fd = @intCast(rc),
                };
        },
        .signal => |opts| {
            var mask = std.os.linux.sigemptyset();
            for (opts.signals) |sig|
                std.os.linux.sigaddset(&mask, sig);

            var old_mask = std.os.linux.sigemptyset();
            if (opts.block and
                std.os.linux.errno(std.os.linux.sigprocmask(std.os.linux.SIG.BLOCK, &mask, &old_mask)) != .SUCCESS)
                break :opts error.SigprocmaskFailed;

            var flags: u32 = 0;
            if (opts.cloexec)
                flags |= std.os.linux.SFD.CLOEXEC;
            if (opts.nonblock)
                flags |= std.os.linux.SFD.NONBLOCK;

            const rc = std.os.linux.signalfd(-1, &mask, flags);
            if (std.os.linux.errno(rc) != .SUCCESS) {
                if (opts.block)
                    _ = std.os.linux.sigprocmask(std.os.linux.SIG.SETMASK, &old_mask, null);
                break :opts error.SignalfdFailed;
            }
            break :opts .{
                .fd = @intCast(rc),
            };
        },
        .pid => |opts| {
            const flags: u32 = if (opts.nonblock)
                @as(u32, 1 << @bitOffsetOf(std.os.linux.O, "NONBLOCK"))
            else
                0;
            const rc = std.os.linux.pidfd_open(opts.pid, flags);
            break :opts if (std.os.linux.errno(rc) != .SUCCESS)
                error.PidfdOpenFailed
            else
                .{
                    .fd = @intCast(rc),
                };
        },
        .timer => |opts| {
            const rc = std.os.linux.timerfd_create(opts.clock, .{
                .CLOEXEC = opts.cloexec,
                .NONBLOCK = opts.nonblock,
            });
            break :opts if (std.os.linux.errno(rc) != .SUCCESS)
                error.TimerfdCreateFailed
            else
                .{
                    .fd = @intCast(rc),
                };
        },
        .fd => |opts| .{
            .fd = opts.fd,
            .owned = opts.owned,
        },
    };
}

pub fn deinit(self: *@This()) void {
    if (self.owned)
        _ = std.os.linux.close(self.fd);
    self.* = undefined;
}

pub fn notify(self: @This(), count: u64) !void {
    const rc = std.os.linux.write(self.fd, std.mem.asBytes(&count), @sizeOf(u64));
    if (std.os.linux.errno(rc) != .SUCCESS or rc != @sizeOf(u64))
        return error.EventfdWriteFailed;
}

pub fn readCount(self: @This()) ?u64 {
    var count: u64 = 0;
    const rc = std.os.linux.read(self.fd, std.mem.asBytes(&count), @sizeOf(u64));
    return if (std.os.linux.errno(rc) != .SUCCESS or rc != @sizeOf(u64))
        null
    else
        count;
}

pub fn readSiginfo(self: @This()) ?std.os.linux.signalfd_siginfo {
    var info: std.os.linux.signalfd_siginfo = undefined;
    const rc = std.os.linux.read(self.fd, std.mem.asBytes(&info), @sizeOf(std.os.linux.signalfd_siginfo));
    return if (std.os.linux.errno(rc) != .SUCCESS or rc != @sizeOf(std.os.linux.signalfd_siginfo))
        null
    else
        info;
}

pub fn readSignal(self: @This()) ?std.os.linux.SIG {
    return if (self.readSiginfo()) |info|
        @fromBackingInt(@intCast(info.signo))
    else
        null;
}

pub fn setSignals(self: @This(), signals: []const std.os.linux.SIG, block: bool) !void {
    var mask = std.os.linux.sigemptyset();
    for (signals) |sig|
        std.os.linux.sigaddset(&mask, sig);
    var old_mask = std.os.linux.sigemptyset();
    if (block and std.os.linux.errno(std.os.linux.sigprocmask(std.os.linux.SIG.BLOCK, &mask, &old_mask)) != .SUCCESS)
        return error.SigprocmaskFailed;
    const rc = std.os.linux.signalfd(self.fd, &mask, 0);
    if (std.os.linux.errno(rc) != .SUCCESS) {
        if (block)
            _ = std.os.linux.sigprocmask(std.os.linux.SIG.SETMASK, &old_mask, null);
        return error.SignalfdFailed;
    }
}

pub fn sendSignal(self: @This(), sig: std.os.linux.SIG) !void {
    const rc = std.os.linux.pidfd_send_signal(self.fd, sig, null, 0);
    return switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        .SRCH => error.ProcessNotFound,
        .PERM => error.PermissionDenied,
        else => error.PidfdSendSignalFailed,
    };
}

pub fn arm(self: @This(), initial_ns: i64, interval_ns: i64) !void {
    const spec: std.os.linux.itimerspec = .{
        .it_value = nsToTimespec(initial_ns),
        .it_interval = nsToTimespec(interval_ns),
    };
    const rc = std.os.linux.timerfd_settime(self.fd, .{}, &spec, null);
    if (std.os.linux.errno(rc) != .SUCCESS)
        return error.TimerfdSettimeFailed;
}

pub fn remaining(self: @This()) !std.os.linux.itimerspec {
    var curr: std.os.linux.itimerspec = undefined;
    const rc = std.os.linux.timerfd_gettime(self.fd, &curr);
    return if (std.os.linux.errno(rc) != .SUCCESS)
        error.TimerfdGettimeFailed
    else
        curr;
}

pub fn wait(self: @This(), timeout_ms: ?i32) !bool {
    return (try poll(1, .{self}, timeout_ms)).isReady(0);
}

pub fn PollResult(comptime n: usize) type {
    return struct {
        ready_count: usize,
        interrupted: bool,
        revents: [n]i16,

        pub fn timedOut(self: @This()) bool {
            return self.ready_count == 0 and !self.interrupted;
        }

        pub fn has(self: @This(), index: usize, mask: i16) bool {
            return (self.revents[index] & mask) != 0;
        }

        pub fn isReadable(self: @This(), index: usize) bool {
            return self.has(index, std.os.linux.POLL.IN);
        }

        pub fn isWritable(self: @This(), index: usize) bool {
            return self.has(index, std.os.linux.POLL.OUT);
        }

        pub fn isHangup(self: @This(), index: usize) bool {
            return self.has(index, std.os.linux.POLL.HUP);
        }

        pub fn isError(self: @This(), index: usize) bool {
            return self.has(index, std.os.linux.POLL.ERR | std.os.linux.POLL.NVAL);
        }

        pub fn isReady(self: @This(), index: usize) bool {
            return self.has(index, std.os.linux.POLL.IN | std.os.linux.POLL.HUP | std.os.linux.POLL.ERR);
        }
    };
}

pub fn poll(comptime n: usize, fds: [n]@This(), timeout_ms: ?i32) !PollResult(n) {
    var items: [n]PollItem = undefined;
    for (fds, 0..) |ev, i|
        items[i] = .{ .ev = ev };
    return try pollItems(n, items, timeout_ms);
}

pub fn pollItems(comptime n: usize, items: [n]PollItem, timeout_ms: ?i32) !PollResult(n) {
    var pfds: [n]std.os.linux.pollfd = undefined;
    for (items, 0..) |item, i|
        pfds[i] = .{ .fd = item.ev.fd, .events = item.events, .revents = 0 };

    const rc = std.os.linux.poll(&pfds, pfds.len, timeout_ms orelse -1);
    const err = std.os.linux.errno(rc);
    if (err == .INTR)
        return .{
            .ready_count = 0,
            .interrupted = true,
            .revents = @splat(0),
        }
    else if (err != .SUCCESS)
        return error.PollFailed
    else {
        var revents: [n]i16 = undefined;
        for (pfds, 0..) |pfd, i|
            revents[i] = pfd.revents;

        return .{
            .ready_count = rc,
            .interrupted = false,
            .revents = revents,
        };
    }
}

fn nsToTimespec(ns: i64) std.os.linux.timespec {
    return if (ns <= 0)
        .{ .sec = 0, .nsec = 0 }
    else
        .{
            .sec = @divTrunc(ns, std.time.ns_per_s),
            .nsec = @rem(ns, std.time.ns_per_s),
        };
}
