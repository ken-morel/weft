const std = @import("std");

const domain = @import("../domain/domain.zig");
const proto = @import("../domain/proto.zig");
const Pressor = @import("Pressor.zig");

pub const max_chunk_size = Pressor.chunk_size;

const OpenFolder = struct {
    path: []const u8,
    stat: ?domain.Stat = null,
};

root: std.Io.Dir,
walker: ?std.Io.Dir.Walker = null,
walker_done: bool = false,
pending: ?std.Io.Dir.Walker.Entry = null,
handle: ?std.Io.File = null,
file_stat: ?domain.Stat = null,
open_folders: std.ArrayList(OpenFolder) = .empty,

pub fn packerTake(gpa: std.mem.Allocator, dir: std.Io.Dir) !@This() {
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

pub fn deinit(self: *@This(), gpa: std.mem.Allocator, io: std.Io) void {
    if (self.walker) |*walker|
        walker.deinit(io);
    if (self.handle) |handle|
        handle.close(io);
    for (self.open_folders.items) |folder|
        gpa.free(folder.path);
    self.open_folders.deinit(gpa);
    self.* = undefined;
}

fn isChildPath(parent: []const u8, child: []const u8) bool {
    return child.len > parent.len and
        std.mem.startsWith(u8, child, parent) and
        child[parent.len] == '/';
}

pub fn get(self: *@This(), gpa: std.mem.Allocator, io: std.Io, buffer: []u8) !?proto.Pack {
    if (self.walker == null)
        return error.NotAnUnpacker;
    const readable = buffer[0..@min(buffer.len, max_chunk_size)];
    next: while (true) {
        if (self.handle) |file_handle| {
            const read = file_handle.readStreaming(
                io,
                &.{readable},
            ) catch |err|
                if (err == error.EndOfStream) {
                    file_handle.close(io);
                    self.handle = null;
                    return .end_file;
                } else return err;
            if (read == 0)
                continue :next;
            return .{ .data = readable[0..read] };
        } else if (self.walker) |*walker| {
            const entry = if (self.pending) |p|
                p
            else if (self.walker_done)
                null
            else if (try walker.next(io)) |e|
                e
            else entry: {
                self.walker_done = true;
                break :entry null;
            };

            if (entry) |e| {
                if (self.open_folders.items.len > 0) {
                    const top = self.open_folders.items[self.open_folders.items.len - 1];
                    if (!isChildPath(top.path, e.path)) {
                        self.pending = e;
                        const popped = self.open_folders.pop() orelse unreachable;
                        gpa.free(popped.path);
                        return .end_folder;
                    }
                }
                self.pending = null;
                switch (e.kind) {
                    .directory => {
                        const stat = try e.dir.statFile(io, e.basename, .{ .follow_symlinks = false });
                        const owned_path = try gpa.dupe(u8, e.path);
                        errdefer gpa.free(owned_path);
                        try self.open_folders.append(gpa, .{ .path = owned_path });
                        return .{ .folder = .{
                            .path = e.path,
                            .stat = .from(stat),
                        } };
                    },
                    .file => {
                        const file = try e.dir.openFile(io, e.basename, .{ .follow_symlinks = false });
                        errdefer file.close(io);
                        const stat = try file.stat(io);
                        self.handle = file;
                        return .{ .file = .{
                            .path = e.path,
                            .size = stat.size,
                            .stat = .from(stat),
                        } };
                    },
                    else => continue :next,
                }
            } else if (self.open_folders.pop()) |popped| {
                gpa.free(popped.path);
                return .end_folder;
            } else return null;
        } else return error.NotAnUnpacker;
    }
}

pub fn put(self: *@This(), gpa: std.mem.Allocator, io: std.Io, pack: proto.Pack) !void {
    switch (pack) {
        .folder => |folder| {
            if (!domain.isSafeRelPath(folder.path))
                return error.InvalidPath;
            try self.root.createDirPath(io, folder.path);
            const owned_path = try gpa.dupe(u8, folder.path);
            errdefer gpa.free(owned_path);
            try self.open_folders.append(gpa, .{
                .path = owned_path,
                .stat = folder.stat,
            });
        },
        .end_folder => {
            const popped = self.open_folders.pop() orelse return error.FolderNotOpened;
            defer gpa.free(popped.path);
            if (popped.stat) |stat|
                try stat.applyDir(io, self.root, popped.path);
        },
        .file => |file| {
            if (!domain.isSafeRelPath(file.path))
                return error.InvalidPath;
            if (self.handle != null)
                return error.FileAlreadyOpened;
            if (std.fs.path.dirname(file.path)) |parent_dir|
                try self.root.createDirPath(io, parent_dir);
            self.handle = try self.root.createFile(io, file.path, .{ .truncate = true });
            self.file_stat = file.stat;
        },
        .data => |data| {
            const file_handle = self.handle orelse return error.FileNotOpened;
            try file_handle.writeStreamingAll(io, data);
        },
        .end_file => {
            const file_handle = self.handle orelse return error.FileNotOpened;
            defer {
                file_handle.close(io);
                self.handle = null;
                self.file_stat = null;
            }
            if (self.file_stat) |stat|
                try stat.applyFile(io, file_handle);
        },
        .end => if (self.handle != null or self.open_folders.items.len != 0)
            return error.IncompletePack,
        else => return error.InvalidPack,
    }
}
