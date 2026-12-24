const std = @import("std");
const builtin = @import("builtin");

pub fn randomSecure(io: std.Io, buf: []u8) !void {
    const log = std.log.scoped(.default);
    io.randomSecure(buf) catch |err| if (err == error.EntropyUnavailable) {
        const S = struct {
            var warned = false;
        };
        if (!S.warned) {
            S.warned = true;
            log.warn("CSPRNG unavailable ({any}); falling back to non-cryptographic io.random", .{err});
        }
        io.random(buf);
    } else return err;
}

pub const read_only_user_permissions = @as(std.Io.File.Permissions, if (builtin.os.tag == .linux)
    @fromBackingInt(@intCast(@as(u32, std.os.linux.S.IRUSR | std.os.linux.S.IWUSR)))
else
    .default_file);

pub const readable_file_permissions = @as(std.Io.File.Permissions, if (builtin.os.tag == .linux)
    @fromBackingInt(@intCast(@as(u32, std.os.linux.S.IRUSR | std.os.linux.S.IWUSR | std.os.linux.S.IRGRP | std.os.linux.S.IROTH)))
else
    .default_file);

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
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-')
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
        @memcpy(arg_buf[pos .. pos + arg.len], arg);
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
    const log = std.log.scoped(.domain_chown);
    const errno = std.os.linux.errno(std.os.linux.fchownat(parent.handle, sub_path.ptr, uid, gid, 0));
    if (errno != .SUCCESS) {
        log.err("Chown on {s} to {d}:{d} failed with errno {any}", .{ sub_path, uid, gid, errno });
        return error.ChownFailed;
    }
}

pub fn createDirPathOwned(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, uid: u32) !void {
    try dir.createDirPath(io, sub_path);
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    var end: usize = 0;
    while (end < sub_path.len) {
        end = std.mem.findScalarPos(u8, sub_path, end + 1, '/') orelse sub_path.len;
        if (end > buf.len - 1)
            return error.NameTooLong;
        @memcpy(buf[0..end], sub_path[0..end]);
        buf[end] = 0;
        try chown(dir, buf[0..end :0], uid, uid);
    }
}
