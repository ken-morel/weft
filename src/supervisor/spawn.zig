const std = @import("std");

const log = @import("../domain/log.zig").log;

pub fn do_spawn(
    gpa: std.mem.Allocator,
    io: std.Io,
    uid: u32,
    entry: []const u8,
    cgroup_fd: ?std.os.linux.fd_t,
    env_map: *std.process.Environ.Map,
) !void {
    _ = std.os.linux.syscall3(.setpriority, 0, 0, 0);
    _ = io;
    log(.supervisor_spawn, .debug, "spawning {s}", .{entry});

    if (cgroup_fd) |fd| {
        const self_pid = "0\n";
        var written: usize = 0;
        while (written < self_pid.len) {
            const rc = std.os.linux.write(fd, self_pid[written..].ptr, self_pid.len - written);
            const err = std.os.linux.errno(rc);
            if (err == .INTR)
                continue;
            if (err != .SUCCESS) {
                _ = std.os.linux.close(fd);
                log(.supervisor_spawn, .err, "failed to attach to cgroup: {s}", .{@tagName(err)});
                return error.CGroupAttachFailed;
            }
            written += rc;
        }
        _ = std.os.linux.close(fd);

        if (std.os.linux.errno(std.os.linux.unshare(std.os.linux.CLONE.NEWCGROUP)) != .SUCCESS)
            return error.UnshareCgroupFailed;
        log(.supervisor_spawn, .debug, "attached to cgroup and unshared cgroup namespace", .{});
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    log(.supervisor_spawn, .debug, "dropping privileges to uid {d}", .{uid});
    if (std.os.linux.errno(std.os.linux.syscall2(.setgroups, 0, 0)) != .SUCCESS)
        return error.SetGroupsFailed;
    if (std.os.linux.errno(std.os.linux.setresgid(uid, uid, uid)) != .SUCCESS)
        return error.SetGidFailed;
    if (std.os.linux.errno(std.os.linux.setresuid(uid, uid, uid)) != .SUCCESS)
        return error.SetUidFailed;
    if (std.os.linux.errno(std.os.linux.prctl(@backingInt(std.os.linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS)
        return error.NoNewPrivsFailed;

    const envp = try alloc.allocSentinel(?[*:0]const u8, env_map.count(), null);
    for (envp, env_map.keys(), env_map.values()) |*e, k, v|
        e.* = try alloc.printSentinel("{s}={s}", .{ k, v }, 0);

    const entry_z = try alloc.dupeSentinel(u8, entry, 0);
    const exec_rc = std.os.linux.execve(entry_z, &.{ entry_z, null }, envp.ptr);
    const errno = std.os.linux.errno(exec_rc);

    log(.supervisor_spawn, .err, "Could not execute child entry: {any}", .{errno});
    return error.ExecFailed;
}
