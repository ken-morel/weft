const std = @import("std");

const log = @import("../../domain/log.zig").log;
const Task = @import("../../domain/Task.zig");
const Weft = @import("../../domain/Weft.zig");

pub fn resolve(
    gpa: std.mem.Allocator,
    io: std.Io,
    task: *const Task,
    do_sibling: Weft.Pipeline.HandleSibling,
) !bool {
    log(.supervisor_supervise, .info, "resolving sibling policies...", .{});

    if (do_sibling.poll == 0) {
        log(.supervisor_supervise, .err, "task has invalid sibling.poll of {d}", .{do_sibling.poll});
        return error.InvalidSiblingConfig;
    }

    var waited: u32 = 0;
    while (waited < do_sibling.wait) : (waited += do_sibling.poll) {
        const sibling = try firstActive(gpa, io, task) orelse break;
        const sibling_cgroup_name = try sibling.cgroupName(gpa);
        defer gpa.free(sibling_cgroup_name);
        log(.supervisor_supervise, .warn, "waiting {d}s for active sibling {s}...", .{ do_sibling.wait - waited, sibling_cgroup_name });
        try std.Io.sleep(io, .fromSeconds(do_sibling.poll), .awake);
    }
    if (waited == 0)
        log(.supervisor_supervise, .debug, "no active siblings found", .{})
    else
        log(.supervisor_supervise, .info, "well, waited long enough", .{});

    return switch (do_sibling.then) {
        .ignore => false,
        .kill => kill: {
            var tasks = try Task.iterate(io);
            defer tasks.deinit(io);
            while (try tasks.next(io)) |sibling|
                if (task.isSibling(sibling) and try sibling.isActive(gpa, io)) {
                    const name = try sibling.cgroupName(gpa);
                    defer gpa.free(name);
                    log(.supervisor_supervise, .info, "killing active sibling {s}", .{name});
                    try sibling.kill(gpa, io);
                };
            break :kill false;
        },
        .fail => if (try firstActive(gpa, io, task)) |_| fail: {
            log(.supervisor_supervise, .err, "sibling is still active after timeout; failing task", .{});
            break :fail error.SiblingRunning;
        } else false,
        .skip => if (try firstActive(gpa, io, task)) |_| skip: {
            log(.supervisor_supervise, .info, "sibling is active; skipping task", .{});
            break :skip true;
        } else false,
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
