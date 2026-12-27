const std = @import("std");

const atomic_lock_name = ".atomic.lock";

fn isTempDirName(name: []const u8) bool {
    return name.len > 1 and
        name[0] == '.' and
        (std.mem.indexOf(u8, name, ".tmp.") != null or std.mem.indexOf(u8, name, ".bak.") != null);
}

pub const AtomicDir = struct {
    parent_dir: std.Io.Dir,
    staging_path: []const u8,
    dst_path: []const u8,
    lock_file: std.Io.File,
    committed: bool = false,

    pub fn deinit(self: *@This(), gpa: std.mem.Allocator, io: std.Io) void {
        if (!self.committed)
            self.parent_dir.deleteTree(io, self.staging_path) catch {};
        self.lock_file.close(io);
        gpa.free(self.staging_path);
        self.* = undefined;
    }

    pub fn replace(self: *@This(), io: std.Io) !void {
        const base = std.fs.path.basename(self.dst_path);
        var rand_bytes: [8]u8 = undefined;
        io.random(&rand_bytes);
        const hex = std.fmt.bytesToHex(rand_bytes, .lower);
        var bak_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const bak_path = if (std.fs.path.dirname(self.dst_path)) |parent|
            try std.fmt.bufPrint(&bak_buf, "{s}/.{s}.bak.{s}", .{ parent, base, &hex })
        else
            try std.fmt.bufPrint(&bak_buf, ".{s}.bak.{s}", .{ base, &hex });

        const has_backup = if (self.parent_dir.rename(self.dst_path, self.parent_dir, bak_path, io)) |_|
            true
        else |err| if (err == error.FileNotFound)
            false
        else
            return err;

        self.parent_dir.rename(self.staging_path, self.parent_dir, self.dst_path, io) catch |err| {
            if (has_backup)
                self.parent_dir.rename(bak_path, self.parent_dir, self.dst_path, io) catch {};
            return err;
        };
        self.committed = true;

        if (has_backup)
            self.parent_dir.deleteTree(io, bak_path) catch |err|
                if (err == error.Canceled)
                    return error.Canceled;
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
    const parent_opt = std.fs.path.dirname(trimmed);
    if (parent_opt) |parent|
        try dir.createDirPath(io, parent);

    const parent_dir = try dir.openDir(io, parent_opt orelse ".", .{ .iterate = true });
    defer parent_dir.close(io);

    gc: {
        const gc_lock = parent_dir.createFile(io, atomic_lock_name, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err|
            if (err == error.WouldBlock)
                break :gc
            else
                return err;
        defer gc_lock.close(io);

        var iter = parent_dir.iterate();
        while (try iter.next(io)) |entry|
            if (entry.kind == .directory and isTempDirName(entry.name))
                parent_dir.deleteTree(io, entry.name) catch |err|
                    if (err == error.Canceled)
                        return error.Canceled;

        break :gc;
    }

    const lock_file = try parent_dir.createFile(io, atomic_lock_name, .{
        .truncate = false,
        .lock = .shared,
    });
    errdefer lock_file.close(io);

    const base = std.fs.path.basename(trimmed);
    var last_err: anyerror = error.PathAlreadyExists;
    for (0..8) |_| {
        var rand_bytes: [8]u8 = undefined;
        io.random(&rand_bytes);
        const hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const staging_path = if (parent_opt) |parent|
            try gpa.print("{s}/.{s}.tmp.{s}", .{ parent, base, &hex })
        else
            try gpa.print(".{s}.tmp.{s}", .{ base, &hex });

        if (dir.createDir(io, staging_path, .default_dir)) |_|
            return .{
                .parent_dir = dir,
                .staging_path = staging_path,
                .dst_path = trimmed,
                .lock_file = lock_file,
            }
        else |err| {
            gpa.free(staging_path);
            if (err != error.PathAlreadyExists)
                return err;
            last_err = err;
        }
    }
    return last_err;
}

pub fn writeFileAtomic(
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    content: []const u8,
    opts: struct {
        replace: bool,
        permissions: std.Io.File.Permissions = .default_file,
    },
) !void {
    var atomic = try dir.createFileAtomic(io, path, .{
        .replace = opts.replace,
        .permissions = opts.permissions,
    });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, content);
    if (opts.replace)
        try atomic.replace(io)
    else
        try atomic.link(io);
}

pub fn RwLock(comptime T: type) type {
    return struct {
        inner: T,
        mutex: std.Io.RwLock,

        pub inline fn init(value: T) @This() {
            return .{
                .inner = value,
                .mutex = .init,
            };
        }
        pub inline fn deinit(self: *@This(), io: std.Io) void {
            self.mutex.lockUncancelable(io);
            self.* = undefined;
        }

        pub inline fn lock(self: *@This(), io: std.Io) !*T {
            try self.mutex.lock(io);
            return &self.inner;
        }
        pub inline fn unlock(self: *@This(), io: std.Io) void {
            self.mutex.unlock(io);
        }

        pub inline fn lockShared(self: *@This(), io: std.Io) !*const T {
            try self.mutex.lockShared(io);
            return &self.inner;
        }
        pub inline fn unlockShared(self: *@This(), io: std.Io) void {
            self.mutex.unlockShared(io);
        }

        pub inline fn clone(self: *@This(), io: std.Io) T {
            self.mutex.lockSharedUncancelable(io);
            defer self.mutex.unlockShared(io);
            return self.inner;
        }
        pub inline fn write(self: *@This(), io: std.Io, val: *const T) void {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.inner = val.*;
        }
    };
}
