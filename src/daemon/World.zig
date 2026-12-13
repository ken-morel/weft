const UUIDv7 = @import("../util/UUIDv7.zig");
const Task = @import("../domain/Task.zig");
const std = @import("std");
const paths = @import("../domain/paths.zig");
const log = @import("../domain/log.zig").log;

uuid: UUIDv7,

const World = @This();

pub fn argz_parse(gpa: std.mem.Allocator, io: ?std.Io, str: []const u8) anyerror!@This() {
    _ = gpa;
    _ = io;
    return try .parse(str);
}
pub fn from_exe_path(path: []const u8) !?@This() {
    return if (std.mem.startsWith(u8, path, paths.weft_world_exe_prefix))
        .{
            .uuid = try .parse(path[paths.weft_world_exe_prefix.len..]),
        }
    else
        null;
}
pub fn parse(name: []const u8) !@This() {
    const prefix = "weft.";
    return if (!std.mem.startsWith(u8, name, prefix))
        error.InvalidWorldExeName
    else
        .{ .uuid = try .parse(name[prefix.len..]) };
}
pub fn locate(io: std.Io, gpa: std.mem.Allocator) !?@This() {
    const exe_path = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(exe_path);
    return try from_exe_path(exe_path);
}

pub inline fn binary(self: @This(), gpa: std.mem.Allocator) ![:0]const u8 {
    return try gpa.printSentinel(paths.weft_world_exe, .{&self.uuid.to_string()}, 0);
}

pub inline fn lock(io: std.Io) !std.Io.File {
    log(.world, .info, "aquiring lock on {s}", .{paths.weft_world_lock});
    return try std.Io.Dir.cwd().createFile(io, paths.weft_world_lock, .{ .lock = .exclusive });
}

pub fn gc(gpa: std.mem.Allocator, io: std.Io) !void {
    var worlds = try iterate(io);
    defer worlds.deinit(io);
    log(.world_cleanup, .info, "Running world gc", .{});
    while (try worlds.next(io)) |world| { //PERF: O(n^2)
        var tasks = try Task.iterate(io);
        defer tasks.deinit(io);
        while (try tasks.next(io)) |task| {
            const world_id = try task.read_world(gpa, io);
            if (world.uuid.eql(world_id))
                break;
        } else {
            const path = try world.binary(gpa);
            defer gpa.free(path);
            log(.world_cleanup, .info, "GC collecting world {s}", .{path});
            std.Io.Dir.cwd().deleteFile(io, path) catch |err| {
                log(.world_cleanup, .err, "Could not drop world {s}: {any}", .{ path, err });
            };
        }
    }
    log(.world_cleanup, .info, "GC done", .{});
}
pub fn snapshot(gpa: std.mem.Allocator, io: std.Io) !@This() {
    const world_id: UUIDv7 = try .now(io);
    const cwd: std.Io.Dir = .cwd();

    const exe_path = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(exe_path);

    const bin = try gpa.print(paths.weft_world_exe, .{&world_id.to_string()});
    defer gpa.free(bin);

    log(.world_snapshot, .info, "Snapshoting current executable {s} into world {s}", .{ exe_path, bin });

    cwd.hardLink(
        exe_path,
        cwd,
        bin,
        io,
        .{ .follow_symlinks = true },
    ) catch |err| {
        log(.world_snapshot, .warn, "Could not hard link {s} to {s}({any}). Falling back to a copy...", .{ exe_path, bin, err });
        try cwd.copyFile( //TODO: Use copyFileAbsolute
            exe_path,
            .cwd(),
            bin,
            io,
            .{ .permissions = .executable_file },
        );
    };
    return .{ .uuid = world_id };
}

pub const Iterator = struct {
    dir: std.Io.Dir,
    iter: std.Io.Dir.Iterator,

    pub fn init(io: std.Io) !@This() {
        const dir = try std.Io.Dir.cwd().openDir(io, paths.weft_world, .{ .iterate = true });
        const iter = dir.iterate();
        return .{
            .dir = dir,
            .iter = iter,
        };
    }
    pub fn next(self: *@This(), io: std.Io) !?World {
        return while (try self.iter.next(io)) |entry|
            break World.parse(entry.name) catch continue
        else
            null;
    }
    pub fn deinit(self: @This(), io: std.Io) void {
        self.dir.close(io);
    }
};
pub fn iterate(io: std.Io) !Iterator {
    return try .init(io);
}
