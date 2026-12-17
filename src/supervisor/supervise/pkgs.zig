const std = @import("std");

const log = @import("../../domain/log.zig").log;
const spawn = @import("../../domain/spawn.zig").spawn;
const Task = @import("../../domain/Task.zig");
const nix = @import("../../nix/nix.zig");
const EventFd = @import("../../util/EventFd.zig");

pub fn prepare(
    gpa: std.mem.Allocator,
    io: std.Io,
    task: Task,
    pkg_list: []const []const u8,
    sig_fd: EventFd,
    max_downloads: u8,
) !bool {
    if (pkg_list.len == 0)
        return false;

    log(.supervisor_supervise, .info, "preparing {d} nix package(s)...", .{pkg_list.len});
    var client: std.http.Client = .{
        .io = io,
        .allocator = gpa,
    };
    defer client.deinit();

    const done_ev: EventFd = try .init(.{ .manual = .{} });
    defer done_ev.deinit();

    var group: std.Io.Group = .init;
    defer group.cancel(io);
    var first_err: std.atomic.Value(u16) = .init(0);
    var permits: std.Io.Semaphore = .{ .permits = @max(1, max_downloads) };

    for (pkg_list) |pkg|
        _ = try spawn(io, struct {
            fn run(g: std.mem.Allocator, i: std.Io, c: *std.http.Client, p: []const u8, ev: EventFd, err_out: *std.atomic.Value(u16), sem: *std.Io.Semaphore) !void {
                defer ev.notify(1) catch {};
                log(.supervisor_supervise, .debug, "installing nix package {s}", .{p});
                nix.installPackage(
                    g,
                    i,
                    c,
                    p,
                    sem,
                ) catch |err| {
                    if (err != error.Canceled)
                        _ = err_out.cmpxchgStrong(
                            0,
                            @intFromError(err),
                            .acq_rel,
                            .monotonic,
                        );
                    return err;
                };
            }
        }.run, .{ gpa, io, &client, pkg, done_ev, &first_err, &permits }, .{ .group = &group });

    var done: u64 = 0;
    while (done < pkg_list.len) {
        const ready = try EventFd.poll(2, .{ done_ev, sig_fd }, null);
        if (ready.isReadable(1))
            while (sig_fd.readSignal()) |sig|
                if (sig == .TERM) {
                    log(.supervisor_supervise, .warn, "task killed while fetching nix packages", .{});
                    group.cancel(io);
                    try task.writeStatus(gpa, io, .killed);
                    return true;
                };
        if (ready.isReadable(0))
            done += done_ev.readCount() orelse 0;
    }

    try group.await(io);
    const err_code = first_err.load(.acquire);
    return if (err_code != 0)
        @errorFromInt(err_code)
    else installed: {
        log(.supervisor_supervise, .info, "all nix packages installed", .{});
        break :installed false;
    };
}
