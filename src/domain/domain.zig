const std = @import("std");
const builtin = @import("builtin");

const build = @import("build");
pub const errs = @import("errs");

pub const log = @import("log.zig");

pub const Stat = struct {
    mtime: i96,
    atime: ?i96,
    permissions: u12,

    pub fn from(stat: std.Io.File.Stat) @This() {
        return .{
            .mtime = stat.mtime.nanoseconds,
            .atime = if (stat.atime) |a|
                a.nanoseconds
            else
                null,
            .permissions = if (@hasDecl(std.Io.File.Permissions, "toMode"))
                @truncate(stat.permissions.toMode())
            else
                0,
        };
    }

    pub fn applyFile(self: @This(), io: std.Io, file: std.Io.File) !void {
        try file.setTimestamps(io, .{
            .access_timestamp = if (self.atime) |a|
                .{ .new = .fromNanoseconds(a) }
            else
                .unchanged,
            .modify_timestamp = .{ .new = .fromNanoseconds(self.mtime) },
        });
        if (comptime @hasDecl(std.Io.File.Permissions, "fromMode"))
            if (self.permissions != 0)
                try file.setPermissions(io, .fromMode(self.permissions));
    }

    pub fn applyDir(self: @This(), io: std.Io, root: std.Io.Dir, sub_path: []const u8) !void {
        try root.setTimestamps(io, sub_path, .{
            .follow_symlinks = false,
            .access_timestamp = if (self.atime) |a|
                .{ .new = .fromNanoseconds(a) }
            else
                .unchanged,
            .modify_timestamp = .{ .new = .fromNanoseconds(self.mtime) },
        });
        if (comptime @hasDecl(std.Io.File.Permissions, "fromMode"))
            if (self.permissions != 0)
                try root.setFilePermissions(io, sub_path, .fromMode(self.permissions), .{});
    }
};

pub const version_short = if (build.git_commit) |c|
    std.fmt.comptimePrint(
        "v{s}.{s}+{s}",
        .{
            build.version_str,
            @tagName(builtin.mode),
            c,
        },
    )
else
    std.fmt.comptimePrint(
        "v{s}.{s}",
        .{
            build.version_str,
            @tagName(builtin.mode),
        },
    );

pub const target_triple = std.fmt.comptimePrint(
    "{t}-{t}",
    .{
        builtin.target.cpu.arch,
        builtin.target.os.tag,
    },
);

pub const version_desc = if (build.build_time) |t|
    std.fmt.comptimePrint(
        "{s} {s} from {s}",
        .{
            version_short,
            target_triple,
            t,
        },
    )
else
    std.fmt.comptimePrint(
        "{s} {s}",
        .{
            version_short,
            target_triple,
        },
    );

pub fn randomSecure(io: std.Io, buf: []u8) !void {
    return try io.randomSecure(buf);
}

pub const read_only_user_permissions: std.Io.File.Permissions = if (builtin.os.tag != .windows and std.posix.mode_t != u0)
    .fromMode(0o600)
else
    .default_file;

pub const readable_file_permissions: std.Io.File.Permissions = if (builtin.os.tag != .windows and std.posix.mode_t != u0)
    .fromMode(0o644)
else
    .default_file;

pub fn isValidName(name: []const u8, allow_at: bool) bool {
    if (name.len == 0 or name.len > 64)
        return false;
    const body = if (allow_at and name[0] == '@')
        name[1..]
    else
        name;
    if (body.len == 0 or std.mem.eql(u8, body, ".") or std.mem.eql(u8, body, ".."))
        return false;
    return for (body) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_')
            break false;
    } else true;
}

pub fn isSafeRelPath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/')
        return false;
    var iter = std.mem.splitScalar(u8, path, '/');
    return while (iter.next()) |part| {
        if (std.mem.eql(u8, part, "..") or std.mem.indexOfScalar(u8, part, 0) != null)
            break false;
    } else true;
}

pub fn isSafeAbsPath(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/')
        return false;
    var iter = std.mem.splitScalar(u8, path, '/');
    return while (iter.next()) |part| {
        if (std.mem.eql(u8, part, "..") or std.mem.indexOfScalar(u8, part, 0) != null)
            break false;
    } else true;
}

pub fn spawnDetach(_: std.Io, spawn_options: std.process.SpawnOptions) !void {
    if (spawn_options.argv.len == 0 or spawn_options.argv.len > 31)
        return error.InvalidArgv;

    var arg_buf: [4096]u8 = undefined;
    var argv_ptrs: [32:null]?[*:0]const u8 = @splat(null);
    var pos: usize = 0;
    for (spawn_options.argv, 0..) |arg, idx| {
        if (pos + arg.len + 1 > arg_buf.len)
            return error.ArgvTooLong;
        @memcpy(arg_buf[pos..][0..arg.len], arg);
        arg_buf[pos + arg.len] = 0;
        argv_ptrs[idx] = @ptrCast(&arg_buf[pos]);
        pos += arg.len + 1;
    }
    const exe_path = argv_ptrs[0] orelse return error.InvalidArgv;
    const envp = [_:null]?[*:0]const u8{};

    const pid = std.os.linux.fork();
    if (std.os.linux.errno(pid) != .SUCCESS)
        return error.ForkFailed;

    if (pid == 0) {
        if (std.os.linux.errno(std.os.linux.setsid()) != .SUCCESS)
            std.os.linux.exit_group(1);

        const intermediate_pid: i32 = @intCast(std.os.linux.getpid());
        const child_pid = std.os.linux.fork();
        if (std.os.linux.errno(child_pid) != .SUCCESS)
            std.os.linux.exit_group(1);
        if (child_pid != 0)
            std.os.linux.exit_group(0);

        while (std.os.linux.getppid() == intermediate_pid)
            _ = std.os.linux.sched_yield();

        if (spawn_options.stdin == .ignore or spawn_options.stdout == .ignore or spawn_options.stderr == .ignore) {
            const devnull = std.os.linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
            if (std.os.linux.errno(devnull) == .SUCCESS) {
                const fd: std.os.linux.fd_t = @intCast(devnull);
                if (spawn_options.stdin == .ignore) _ = std.os.linux.dup2(fd, std.posix.STDIN_FILENO);
                if (spawn_options.stdout == .ignore) _ = std.os.linux.dup2(fd, std.posix.STDOUT_FILENO);
                if (spawn_options.stderr == .ignore) _ = std.os.linux.dup2(fd, std.posix.STDERR_FILENO);
                if (fd > 2) _ = std.os.linux.close(fd);
            }
        }

        const rc = std.os.linux.execve(exe_path, &argv_ptrs, &envp);
        const err_name = @tagName(std.os.linux.errno(rc));
        _ = std.os.linux.write(std.posix.STDERR_FILENO, "spawnDetach execve failed: ", 27);
        _ = std.os.linux.write(std.posix.STDERR_FILENO, err_name.ptr, err_name.len);
        _ = std.os.linux.write(std.posix.STDERR_FILENO, "\n", 1);
        std.os.linux.exit_group(1);
    } else {
        var status: i32 = 0;
        _ = std.os.linux.waitpid(@intCast(pid), &status, 0);
    }
}

pub fn chown(parent: std.Io.Dir, sub_path: [:0]const u8, uid: u32, gid: u32) !void {
    const chown_log = std.log.scoped(.domain_chown);
    const errno = std.os.linux.errno(std.os.linux.fchownat(parent.handle, sub_path.ptr, uid, gid, std.os.linux.AT.SYMLINK_NOFOLLOW));
    if (errno != .SUCCESS) {
        chown_log.err("Chown on {s} to {d}:{d} failed with errno {any}", .{ sub_path, uid, gid, errno });
        return error.ChownFailed;
    }
}

pub fn openDirPathSafe(dir: std.Io.Dir, sub_path: []const u8, uid: ?u32) !std.Io.Dir {
    if (!isSafeRelPath(sub_path))
        return error.InvalidPath;

    var cur_fd = dir.handle;
    var owns_fd = false;
    errdefer if (owns_fd) {
        _ = std.os.linux.close(cur_fd);
    };

    var iter = std.mem.splitScalar(u8, sub_path, '/');
    while (iter.next()) |part| {
        if (part.len == 0)
            continue;
        const seg_z = try std.posix.toPosixPath(part);
        const mk_err = std.os.linux.errno(std.os.linux.mkdirat(cur_fd, &seg_z, 0o755));
        if (mk_err == .SUCCESS) {
            if (uid) |u|
                try chown(.{ .handle = cur_fd }, std.mem.sliceTo(&seg_z, 0), u, u);
        } else if (mk_err != .EXIST)
            return error.CreateDirFailed;

        const next_rc = std.os.linux.openat(
            cur_fd,
            &seg_z,
            .{
                .ACCMODE = .RDONLY,
                .DIRECTORY = true,
                .NOFOLLOW = true,
                .CLOEXEC = true,
            },
            0,
        );
        if (std.os.linux.errno(next_rc) != .SUCCESS)
            return error.UnsafePath;

        if (owns_fd)
            _ = std.os.linux.close(cur_fd);
        cur_fd = @intCast(next_rc);
        owns_fd = true;
    }

    return if (!owns_fd)
        error.InvalidPath
    else
        .{ .handle = cur_fd };
}

pub fn createDirPathOwned(_: std.Io, dir: std.Io.Dir, sub_path: []const u8, uid: ?u32) !void {
    const leaf = try openDirPathSafe(dir, sub_path, uid);
    _ = std.os.linux.close(leaf.handle);
}
