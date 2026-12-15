const std = @import("std");
const builtin = @import("builtin");

const log = @import("log.zig").log;

pub fn randomSecure(io: std.Io, buf: []u8) !void {
    io.randomSecure(buf) catch |err| if (err == error.EntropyUnavailable) {
        const S = struct {
            var warned = false;
        };
        if (!S.warned) {
            S.warned = true;
            log(.default, .warn, "CSPRNG unavailable ({any}); falling back to non-cryptographic io.random", .{err});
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

pub const AtomicDir = struct {
    parent_dir: std.Io.Dir,
    staging_path: []const u8,
    dst_path: []const u8,
    committed: bool = false,

    pub fn deinit(self: *@This(), gpa: std.mem.Allocator, io: std.Io) void {
        if (!self.committed)
            self.parent_dir.deleteTree(io, self.staging_path) catch {};
        gpa.free(self.staging_path);
    }

    pub fn replace(self: *@This(), io: std.Io) !void {
        self.parent_dir.deleteTree(io, self.dst_path) catch |err|
            if (err == error.Canceled)
                return err;
        try self.parent_dir.rename(self.staging_path, self.parent_dir, self.dst_path, io);
        self.committed = true;
    }

    pub fn link(self: *@This(), io: std.Io) !void {
        try self.parent_dir.rename(self.staging_path, self.parent_dir, self.dst_path, io);
        self.committed = true;
    }
};

pub fn createDirAtomic(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    dst_path: []const u8,
) !AtomicDir {
    const trimmed = std.mem.trimEnd(u8, dst_path, "/");
    if (std.fs.path.dirname(trimmed)) |parent|
        try dir.createDirPath(io, parent);

    const base = std.fs.path.basename(trimmed);
    var rand_bytes: [4]u8 = undefined;
    try randomSecure(io, &rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const staging_path = if (std.fs.path.dirname(trimmed)) |parent|
        try gpa.print("{s}/.{s}.tmp.{s}", .{ parent, base, &hex })
    else
        try gpa.print(".{s}.tmp.{s}", .{ base, &hex });
    errdefer gpa.free(staging_path);

    try dir.createDirPath(io, staging_path);
    return .{
        .parent_dir = dir,
        .staging_path = staging_path,
        .dst_path = trimmed,
    };
}

pub fn writeFileAtomic(
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    content: []const u8,
    opts: struct {
        replace: bool = false,
        permissions: std.Io.File.Permissions = .default_file,
    },
) !void {
    var atomic = try dir.createFileAtomic(io, path, .{
        .replace = opts.replace,
        .permissions = opts.permissions,
    });
    defer atomic.deinit(io);
    try atomic.file.writePositionalAll(io, content, 0);
    if (opts.replace)
        try atomic.replace(io)
    else
        try atomic.link(io);
}

pub fn spawnDetach(io: std.Io, spawn_options: std.process.SpawnOptions) !void {
    const pid = std.os.linux.fork();
    if (std.os.linux.errno(pid) != .SUCCESS)
        return error.ForkFailed;

    if (pid == 0) {
        if (std.os.linux.errno(std.os.linux.setsid()) != .SUCCESS)
            std.os.linux.exit_group(1);

        const child_pid = std.os.linux.fork();
        if (std.os.linux.errno(child_pid) != .SUCCESS)
            std.os.linux.exit_group(1);
        if (child_pid != 0)
            std.os.linux.exit_group(0);

        _ = std.process.spawn(io, spawn_options) catch |err| {
            _ = std.os.linux.write(std.posix.STDERR_FILENO, "spawn_detach failed: ", "spawn_detach failed: ".len);
            _ = std.os.linux.write(std.posix.STDERR_FILENO, @errorName(err).ptr, @errorName(err).len);
            _ = std.os.linux.write(std.posix.STDERR_FILENO, "\n", 1);
            if (@errorReturnTrace()) |trace|
                std.debug.dumpErrorReturnTrace(trace);
            std.os.linux.exit_group(1);
        };
        std.os.linux.exit_group(0);
    } else {
        var status: i32 = 0;
        _ = std.os.linux.waitpid(@intCast(pid), &status, 0);
    }
}

pub fn chown(parent: std.Io.Dir, sub_path: [:0]const u8, uid: u32, gid: u32) !void {
    const errno = std.os.linux.errno(std.os.linux.fchownat(parent.handle, sub_path.ptr, uid, gid, 0));
    if (errno != .SUCCESS) {
        log(.domain_chown, .err, "Chown on {s} to {d}:{d} failed with errno {any}", .{ sub_path, uid, gid, errno });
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
