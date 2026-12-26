const std = @import("std");
const domain = @import("../domain/domain.zig");

const Pack = union(enum) {
    file: []const u8,
    folder: []const u8,
    data: []const u8,

    pub const max_size = @import("Pressor.zig").chunk_size;
};

root: std.Io.Dir,
walker: ?std.Io.Dir.Walker = null,
handle: ?std.Io.File = null,

pub fn packerTake(gpa: std.mem.Allocator, dir: std.Io.Dir) !@This() {
    return .{
        .root = dir,
        .walker = try dir.walk(gpa),
    };
}
pub fn packer(gpa: std.mem.Allocator, io: std.Io, folder: std.Io.Dir) !@This() {
    const dir = folder.openDir(io, ".", .{ .iterate = true });
    return .{
        .root = dir,
        .walker = try dir.walk(gpa),
    };
}
pub fn unpacker(dir: std.Io.Dir) @This() {
    return .{
        .root = dir,
    };
}

pub fn deinit(self: *@This(), io: std.Io) void {
    if (self.walker) |*walker|
        walker.deinit(io);
    if (self.handle) |handle|
        handle.close(io);
    self.* = undefined;
}

pub fn get(self: *@This(), io: std.Io, buffer: []u8) !?Pack {
    if (self.walker == null)
        return error.NotAnUnpacker;
    const readable = buffer[0..@min(buffer.len, Pack.max_size)];
    next: while (true) {
        if (self.handle) |file_handle| {
            const read = file_handle.readStreaming(
                io,
                &.{readable},
            ) catch |err|
                if (err == error.EndOfStream) {
                    file_handle.close(io);
                    self.handle = null;
                    continue :next;
                } else return err;
            return .{ .data = readable[0..read] };
        } else if (self.walker) |*walker| {
            const entry = try walker.next(io) orelse return null;

            switch (entry.kind) {
                .directory => return .{ .folder = entry.path },
                .file => {
                    self.handle = try entry.dir.openFile(io, entry.basename, .{});
                    return .{ .file = entry.path };
                },
                else => continue :next,
            }
        } else return error.NotAnUnpacker;
    }
}
pub fn put(self: *@This(), io: std.Io, pack: Pack) !void {
    switch (pack) {
        .folder => |path| {
            if (!domain.isSafeRelPath(path))
                return error.InvalidPath;
            try self.root.createDirPath(io, path);
        },
        .file => |path| {
            if (!domain.isSafeRelPath(path))
                return error.InvalidPath;
            if (std.fs.path.dirname(path)) |parent_dir|
                try self.root.createDirPath(io, parent_dir);
            if (self.handle) |h| {
                h.close(io);
                self.handle = null;
            }
            self.handle = try self.root.createFile(io, path, .{ .truncate = true });
        },
        .data => |data| {
            const file_handle = self.handle orelse return error.FileNotOpened;
            try file_handle.writeStreamingAll(io, data);
        },
    }
}
