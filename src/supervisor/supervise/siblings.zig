const std = @import("std");

const Task = @import("../../domain/Task.zig");
const Weft = @import("../../domain/Weft.zig");
const EventFd = @import("EventFd");
const log = std.log.scoped(.supervisor_supervise);

pub const Result = enum {
    proceed,
    skip,
    killed,
};

pub fn resolve(
    gpa: std.mem.Allocator,
    io: std.Io,
    task: *const Task,
    do_sibling: Weft.Pipeline.HandleSibling,
    sig_fd: EventFd,
    pid_fd: ?EventFd,
) !Result {
    log.info("resolving sibling policies...", .{});

    if (do_sibling.poll == 0) {
        log.err("task has invalid sibling.poll of {d}", .{do_sibling.poll});
        return error.InvalidSiblingConfig;
    }

    const start_ns = std.Io.Clock.now(.awake, io).nanoseconds;
    const deadline_ns = start_ns +| @as(i96, do_sibling.wait) * std.time.ns_per_s;
    const poll_ns = @as(i96, do_sibling.poll) * std.time.ns_per_s;
    var waited = false;

    while (true) {
        const now_ns = std.Io.Clock.now(.awake, io).nanoseconds;
        if (now_ns >= deadline_ns)
            break;
        const sibling = try firstActive(gpa, io, task) orelse break;
        waited = true;

        const remaining_ns = deadline_ns - now_ns;
        const sleep_ns = @min(remaining_ns, poll_ns);
        const remaining_s: i96 = @divTrunc(remaining_ns + std.time.ns_per_s - 1, std.time.ns_per_s);
        const timeout_ms: i32 = @intCast(@min(@max(1, @divTrunc(sleep_ns, std.time.ns_per_ms)), std.math.maxInt(i32)));

        log.warn("waiting {d}s for active sibling {f}...", .{ remaining_s, sibling.id });

        if (pid_fd) |pfd| {
            const ready = try EventFd.poll(2, .{ sig_fd, pfd }, timeout_ms);
            if (ready.isReadable(0))
                while (sig_fd.readSignal()) |sig|
                    if (sig == .TERM)
                        return .killed;
            if (ready.isReady(1))
                return .proceed;
        } else {
            const ready = try EventFd.poll(1, .{sig_fd}, timeout_ms);
            if (ready.isReadable(0))
                while (sig_fd.readSignal()) |sig|
                    if (sig == .TERM)
                        return .killed;
        }
    }

    if (!waited)
        log.debug("no active siblings found", .{})
    else
        log.info("well, waited long enough", .{});

    return switch (do_sibling.then) {
        .ignore => .proceed,
        .kill => kill: {
            var tasks = try Task.iterate(io);
            defer tasks.deinit(io);
            while (try tasks.next(io)) |sibling|
                if (task.isSibling(sibling) and try sibling.isActive(gpa, io)) {
                    log.info("killing active sibling {f}", .{sibling.id});
                    try sibling.kill(gpa, io);
                };
            break :kill .proceed;
        },
        .fail => if (try firstActive(gpa, io, task)) |_| fail: {
            log.err("sibling is still active after timeout; failing task", .{});
            break :fail error.SiblingRunning;
        } else .proceed,
        .skip => if (try firstActive(gpa, io, task)) |_| skip: {
            log.info("sibling is active; skipping task", .{});
            break :skip .skip;
        } else .proceed,
    };
}

fn firstActive(gpa: std.mem.Allocator, io: std.Io, task: *const Task) !?Task {
    var tasks = try Task.iterate(io);
    defer tasks.deinit(io);
    return while (try tasks.next(io)) |sibling| {
        if (task.isSibling(sibling) and try sibling.isActive(gpa, io))
            break sibling;
    } else null;
}
