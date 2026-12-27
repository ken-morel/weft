const crockford32 = @import("crockford32");
const Task = @import("../domain/Task.zig");
const std = @import("std");
const errs = @import("errs");
const paths = @import("../domain/paths.zig");

pub const Id = crockford32.Id(u30, u10, .{ .precision = 250 * std.time.ns_per_ms });

id: Id,

const World = @This();

pub fn argzParse(gpa: std.mem.Allocator, io: ?std.Io, str: []const u8) anyerror!@This() {
    _ = gpa;
    _ = io;
    return try .parse(str);
}
pub fn fromExePath(path: []const u8) !?@This() {
    return if (std.mem.startsWith(u8, path, paths.weft_world_exe_prefix))
        .{
            .id = try .parse(path[paths.weft_world_exe_prefix.len..]),
        }
    else
        null;
}
pub fn parse(name: []const u8) !@This() {
    const prefix = "weft.";
    return if (!std.mem.startsWith(u8, name, prefix))
        error.InvalidWorldExeName
    else
        .{ .id = try .parse(name[prefix.len..]) };
}
pub fn locate(io: std.Io, gpa: std.mem.Allocator) !?@This() {
    const exe_path = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(exe_path);
    return try fromExePath(exe_path);
}

pub inline fn binary(self: @This(), gpa: std.mem.Allocator) ![:0]const u8 {
    return try gpa.printSentinel(paths.weft_world_exe, .{&self.id.toString()}, 0);
}

pub inline fn lock(io: std.Io) !std.Io.File {
    const log = std.log.scoped(.world);
    log.info("aquiring lock on {s}", .{paths.weft_world_lock});
    return try std.Io.Dir.cwd().createFile(io, paths.weft_world_lock, .{ .lock = .exclusive });
}

pub fn gc(gpa: std.mem.Allocator, io: std.Io) !void {
    const log = std.log.scoped(.world_cleanup);
    var worlds = try iterate(io);
    defer worlds.deinit(io);
    log.info("Running world gc", .{});
    while (try worlds.next(io)) |world| { //PERF: O(n^2)
        var tasks = try Task.iterate(io);
        defer tasks.deinit(io);
        while (try tasks.next(io)) |task| {
            const world_id = (try errs.ignore(
                task.readWorld(gpa, io),
                error{ FileNotFound, InvalidLength, InvalidCharacter, Overflow },
            )) orelse continue;
            if (world.id.eql(world_id))
                break;
        } else {
            const path = try world.binary(gpa);
            defer gpa.free(path);
            log.info("GC collecting world {s}", .{path});
            std.Io.Dir.cwd().deleteFile(io, path) catch |err| {
                try errs.nonFatal(err);
                log.err("Could not drop world {s}: {any}", .{ path, err });
            };
        }
    }
    log.info("GC done", .{});
}
pub fn snapshot(gpa: std.mem.Allocator, io: std.Io) !@This() {
    const log = std.log.scoped(.world_snapshot);
    const world_id: Id = try .now(io);
    const cwd: std.Io.Dir = .cwd();

    const exe_path = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(exe_path);

    const bin = try gpa.print(paths.weft_world_exe, .{&world_id.toString()});
    defer gpa.free(bin);

    log.info("Snapshoting current executable {s} into world {s}", .{ exe_path, bin });

    cwd.hardLink(
        exe_path,
        cwd,
        bin,
        io,
        .{ .follow_symlinks = true },
    ) catch |err| {
        try errs.nonFatal(err);
        log.warn("Could not hard link {s} to {s}({any}). Falling back to a copy...", .{ exe_path, bin, err });
        try cwd.copyFile(
            exe_path,
            .cwd(),
            bin,
            io,
            .{ .permissions = .executable_file },
        );
    };
    return .{ .id = world_id };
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
    pub fn deinit(self: *@This(), io: std.Io) void {
        self.dir.close(io);
        self.* = undefined;
    }
};
pub fn iterate(io: std.Io) !Iterator {
    return try .init(io);
}
