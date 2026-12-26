const std = @import("std");

pub fn spawn(
    io: std.Io,
    comptime func: anytype,
    args: anytype,
    opts: struct {
        group: ?*std.Io.Group = null,
        permits: ?*std.Io.Semaphore = null,
    },
) (std.Io.ConcurrentError || std.Io.Cancelable)!?std.Io.Future(std.Io.Cancelable!void) {
    const S = struct {
        fn runner(i: std.Io, a: @TypeOf(args), p: ?*std.Io.Semaphore) std.Io.Cancelable!void {
            defer if (p) |permits|
                permits.post(i);
            @as(anyerror!void, @call(.auto, func, a)) catch |err|
                if (err == error.Canceled)
                    return error.Canceled
                else {
                    if (@errorReturnTrace()) |trace|
                        std.debug.dumpErrorReturnTrace(trace);
                    std.debug.print("Task error: {any}\n", .{err});
                };
        }
    };
    if (opts.permits) |p|
        try p.wait(io);
    errdefer if (opts.permits) |p|
        p.post(io);
    if (opts.group) |group|
        try group.concurrent(io, S.runner, .{ io, args, opts.permits })
    else
        return try io.concurrent(S.runner, .{ io, args, opts.permits });
    return null;
}
