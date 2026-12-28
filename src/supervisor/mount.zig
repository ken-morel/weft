const std = @import("std");
const linux = std.os.linux;

pub const Ms = bitpack struct(u32) {
    read_only: bool = false,
    no_suid: bool = false,
    no_dev: bool = false,
    no_exec: bool = false,
    _a: u10 = 0,
    rec: bool = false,
    _b: u3 = 0,
    private: bool = false,
    _c: u13 = 0,
};

pub const OPEN_TREE = struct {
    pub const CLONE: u32 = 1 << 0;
    pub const CLOEXEC: u32 = @backingInt(linux.O{ .CLOEXEC = true });
};

pub const MOVE_MOUNT = struct {
    pub const F_EMPTY_PATH: u32 = 0x04;
};

pub const MountAttrFlag = bitpack struct(u64) {
    read_only: bool = false,
    no_suid: bool = false,
    no_dev: bool = false,
    no_exec: bool = false,
    _a: u16 = 0,
    idmap: bool = false,
    _b: u43 = 0,
};

pub const MountAttr = extern struct {
    attr_set: MountAttrFlag = .{},
    attr_clr: MountAttrFlag = .{},
    propagation: u64 = 0,
    userns_fd: u64 = 0,
};

pub const BindOpts = struct {
    read_only: bool = true,
    allow_exec: bool = false,
    allow_dev: bool = false,
    idmap: ?u32 = null,
    proc_root: []const u8 = "/proc",
};

pub fn isolate() !void {
    const rc = linux.mount(
        "none",
        "/",
        null,
        @backingInt(Ms{
            .rec = true,
            .private = true,
        }),
        0,
    );
    if (linux.errno(rc) != .SUCCESS)
        return error.MountFailed;
}

pub fn mountFs(src: [:0]const u8, target: [:0]const u8, fstype: [:0]const u8, options: ?[:0]const u8, allow_exec: bool) !void {
    const rc = linux.mount(
        src.ptr,
        target.ptr,
        fstype.ptr,
        @backingInt(Ms{
            .no_suid = true,
            .no_dev = true,
            .no_exec = !allow_exec,
        }),
        if (options) |o| @intFromPtr(o.ptr) else 0,
    );
    if (linux.errno(rc) != .SUCCESS)
        return error.MountFailed;
}

fn writeProcFile(path: [:0]const u8, data: []const u8) !void {
    const fd_rc = linux.openat(
        linux.AT.FDCWD,
        path.ptr,
        .{ .ACCMODE = .WRONLY, .CLOEXEC = true },
        0,
    );
    if (linux.errno(fd_rc) != .SUCCESS)
        return error.IdmapWriteFailed;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);
    const w_rc = linux.write(fd, data.ptr, data.len);
    if (linux.errno(w_rc) != .SUCCESS or w_rc != data.len)
        return error.IdmapWriteFailed;
}

fn createIdmapUserns(target_id: u32, proc_root: []const u8) !linux.fd_t {
    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS)
        return error.IdmapPipeFailed;

    const pid_rc = linux.syscall5(.clone, linux.CLONE.NEWUSER | @intFromEnum(linux.SIG.CHLD), 0, 0, 0, 0);
    if (linux.errno(pid_rc) != .SUCCESS) {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
        return error.IdmapCloneFailed;
    }

    const pid: linux.pid_t = @intCast(pid_rc);
    if (pid == 0) {
        _ = linux.close(fds[1]);
        var byte: [1]u8 = undefined;
        _ = linux.read(fds[0], &byte, 1);
        _ = linux.close(fds[0]);
        linux.exit_group(0);
    }

    _ = linux.close(fds[0]);
    defer {
        _ = linux.close(fds[1]);
        var status: u32 = 0;
        _ = linux.waitpid(pid, @ptrCast(&status), 0);
    }

    var map_buf: [64]u8 = undefined;
    const map_data = try std.fmt.bufPrint(&map_buf, "0 {d} 1\n", .{target_id});

    var path_buf: [64]u8 = undefined;
    const uid_path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/{d}/uid_map", .{ proc_root, pid }, 0);
    try writeProcFile(uid_path, map_data);

    const gid_path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/{d}/gid_map", .{ proc_root, pid }, 0);
    try writeProcFile(gid_path, map_data);

    const ns_path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/{d}/ns/user", .{ proc_root, pid }, 0);
    const ns_rc = linux.openat(
        linux.AT.FDCWD,
        ns_path.ptr,
        .{ .ACCMODE = .RDONLY, .CLOEXEC = true },
        0,
    );
    if (linux.errno(ns_rc) != .SUCCESS)
        return error.IdmapOpenNsFailed;
    return @intCast(ns_rc);
}

pub fn bind(source: [:0]const u8, target: [:0]const u8, opts: BindOpts) !void {
    const tree_flags: usize = if (opts.idmap != null)
        OPEN_TREE.CLONE | OPEN_TREE.CLOEXEC
    else
        OPEN_TREE.CLONE | OPEN_TREE.CLOEXEC | linux.AT.RECURSIVE;
    const tree_rc = linux.syscall3(
        .open_tree,
        @bitCast(@as(isize, linux.AT.FDCWD)),
        @intFromPtr(source.ptr),
        tree_flags,
    );
    if (linux.errno(tree_rc) != .SUCCESS)
        return error.OpenTreeFailed;

    const tree_fd: linux.fd_t = @intCast(tree_rc);
    defer _ = linux.close(tree_fd);

    const userns_fd: ?linux.fd_t = if (opts.idmap) |idmap|
        try createIdmapUserns(idmap, opts.proc_root)
    else
        null;
    defer if (userns_fd) |fd| {
        _ = linux.close(fd);
    };

    var attr: MountAttr = .{
        .attr_set = .{
            .no_suid = true,
        },
    };
    if (opts.read_only)
        attr.attr_set.read_only = true;
    if (!opts.allow_exec)
        attr.attr_set.no_exec = true;
    if (!opts.allow_dev)
        attr.attr_set.no_dev = true;
    if (userns_fd) |fd| {
        attr.attr_set.idmap = true;
        attr.userns_fd = @intCast(fd);
    }

    const setattr_flags: usize = if (userns_fd != null)
        linux.AT.EMPTY_PATH
    else
        linux.AT.EMPTY_PATH | linux.AT.RECURSIVE;
    const setattr_rc = linux.syscall5(
        .mount_setattr,
        @intCast(tree_fd),
        @intFromPtr(""),
        setattr_flags,
        @intFromPtr(&attr),
        @sizeOf(MountAttr),
    );
    if (linux.errno(setattr_rc) != .SUCCESS)
        return error.MountSetAttrFailed;

    const move_rc = linux.syscall5(
        .move_mount,
        @intCast(tree_fd),
        @intFromPtr(""),
        @bitCast(@as(isize, linux.AT.FDCWD)),
        @intFromPtr(target.ptr),
        MOVE_MOUNT.F_EMPTY_PATH,
    );
    if (linux.errno(move_rc) != .SUCCESS)
        return error.MoveMountFailed;
}

pub fn lockReadOnly(target_mount_path: [:0]const u8) !void {
    var attr: MountAttr = .{
        .attr_set = .{
            .read_only = true,
            .no_suid = true,
            .no_dev = true,
        },
    };
    // Note: AT.RECURSIVE is intentionally omitted so child mounts (/work, /out/{name}) stay RW.
    const rc = linux.syscall5(
        .mount_setattr,
        @bitCast(@as(isize, linux.AT.FDCWD)),
        @intFromPtr(target_mount_path.ptr),
        linux.AT.SYMLINK_NOFOLLOW,
        @intFromPtr(&attr),
        @sizeOf(MountAttr),
    );
    if (linux.errno(rc) != .SUCCESS)
        return error.LockReadOnlyFailed;
}

pub fn pivotRoot(new_root: [:0]const u8) !void {
    if (linux.errno(linux.chdir(new_root.ptr)) != .SUCCESS)
        return error.ChdirFailed;

    const pivot_rc = linux.syscall2(.pivot_root, @intFromPtr("."), @intFromPtr("."));
    if (linux.errno(pivot_rc) != .SUCCESS)
        return error.PivotRootFailed;

    const umount_rc = linux.umount2(".", linux.MNT.DETACH);
    if (linux.errno(umount_rc) != .SUCCESS)
        return error.UmountOldRootFailed;
    if (linux.errno(linux.chdir("/")) != .SUCCESS)
        return error.ChdirRootFailed;
}
