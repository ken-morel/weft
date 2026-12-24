const std = @import("std");

pub const AtomicDir = struct {
    parent_dir: std.Io.Dir,
    staging_path: []const u8,
    dst_path: []const u8,
    committed: bool = false,

    pub fn deinit(self: *@This(), gpa: std.mem.Allocator, io: std.Io) void {
        if (!self.committed)
            self.parent_dir.deleteTree(io, self.staging_path) catch {};
        gpa.free(self.staging_path);
        self.* = undefined;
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
    io.random(&rand_bytes);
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
            self.mutex.lock(io) catch {};
            self.* = undefined;
        }

        pub inline fn lock(self: *@This(), io: std.Io) !*T {
            try self.mutex.lock(io);
            return &self.inner;
        }
        pub inline fn unlock(self: *@This(), io: std.Io) void {
            try self.mutex.unlock(io);
        }

        pub inline fn lockShared(self: *@This(), io: std.Io) !*const T {
            try self.mutex.lockShared(io);
            return &self.inner;
        }
        pub inline fn unlockShared(self: *@This(), io: std.Io) void {
            try self.mutex.unlockShared(io);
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
