const std = @import("std");

const spawn = @import("../../domain/spawn.zig").spawn;
const Task = @import("../../domain/Task.zig");
const nix = @import("../../nix/nix.zig");
const EventFd = @import("EventFd");
const NarInfo = @import("NarInfo");
const log = std.log.scoped(.supervisor_supervise);

pub fn prepare(
    gpa: std.mem.Allocator,
    io: std.Io,
    task: Task,
    pkg_list: []const []const u8,
    sig_fd: EventFd,
    max_downloads: u8,
    keep_nar: bool,
) !bool {
    if (pkg_list.len == 0)
        return false;

    log.info("preparing {d} nix package(s)...", .{pkg_list.len});
    var client: std.http.Client = .{
        .io = io,
        .allocator = gpa,
    };
    defer client.deinit();

    const hashes = try gpa.alloc(NarInfo.PackageHash, pkg_list.len);
    defer gpa.free(hashes);
    for (pkg_list, hashes) |pkg_id, *hash| {
        try NarInfo.validatePkgId(pkg_id);
        hash.* = try .parse(pkg_id[0..32]);
    }

    var permits: std.Io.Semaphore = .{ .permits = @max(1, max_downloads) };

    var done_ev: EventFd = try .init(.{ .manual = .{} });
    defer done_ev.deinit();

    var group: std.Io.Group = .init;
    defer group.cancel(io);
    var first_err: std.atomic.Value(u16) = .init(0);

    _ = try spawn(io, struct {
        fn run(
            g: std.mem.Allocator,
            i: std.Io,
            c: *std.http.Client,
            pkgs: []const NarInfo.PackageHash,
            sem: *std.Io.Semaphore,
            ev: EventFd,
            err_out: *std.atomic.Value(u16),
            kn: bool,
        ) !void {
            defer ev.notify(1) catch {};
            nix.installPackages(
                g,
                i,
                c,
                pkgs,
                sem,
                kn,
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
    }.run, .{ gpa, io, &client, hashes, &permits, done_ev, &first_err, keep_nar }, .{ .group = &group });

    var done: u64 = 0;
    while (done < 1) {
        const ready = try EventFd.poll(2, .{ done_ev, sig_fd }, null);
        if (ready.isReadable(1))
            while (sig_fd.readSignal()) |sig|
                if (sig == .TERM) {
                    log.warn("task killed while fetching nix packages", .{});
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
        log.info("all nix packages installed", .{});
        break :installed false;
    };
}
