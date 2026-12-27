const std = @import("std");
const builtin = @import("builtin");

const build = @import("build");

const Term = @import("../domain/Term.zig");
const Weft = @import("../domain/Weft.zig");
const zoton = @import("zoton");
const Identity = @import("../wire/Identity.zig");
const Deployment = @import("Deployment.zig");
const Project = @import("Project.zig");
const log = std.log.scoped(.client_install);

pub const key_file_name = "key";
pub const config_file_name = "config.zon";

pub const Config = struct {
    remotes: zoton.Map([]const u8) = .{
        .items = &.{.{ "local", "127.0.0.1:9338" }},
    },
    compress: bool = true,
    decompress: bool = true,
};

config_dir: std.Io.Dir,
data_dir: std.Io.Dir,
temp_dir: std.Io.Dir,
identity: Identity,
env: *const std.process.Environ.Map,
config: Config,

pub fn init(gpa: std.mem.Allocator, ara: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !@This() {
    const config_dir = try openConfigDir(gpa, io, env);
    const data_dir = try openDataDir(gpa, io, env);

    try data_dir.createDirPath(io, "temp");
    const temp_dir = try data_dir.openDir(io, "temp", .{ .iterate = true });

    const identity = try Identity.ensure(io, config_dir, key_file_name, false);
    try ensureConfig(io, config_dir);
    var self: @This() = .{
        .config_dir = config_dir,
        .data_dir = data_dir,
        .temp_dir = temp_dir,
        .identity = identity,
        .env = env,
        .config = undefined,
    };

    self.config = self.readConfigLeaky(gpa, ara, io) catch |err| {
        log.warn("failed to read config.zon: {any}", .{err});
        return err;
    };
    return self;
}

pub fn ensureConfig(io: std.Io, dir: std.Io.Dir) !void {
    if (dir.access(io, "client.zon", .{})) |_|
        return
    else |err|
        if (err != error.FileNotFound)
            return err;
    if (dir.access(io, config_file_name, .{})) |_|
        return
    else |err|
        if (err != error.FileNotFound)
            return err;

    var file = dir.createFile(io, config_file_name, .{
        .exclusive = true,
    }) catch |err|
        if (err == error.PathAlreadyExists)
            return
        else
            return err;
    defer file.close(io);

    var buf: [1 << 5]u8 = undefined;
    var writer = file.writer(io, &buf);
    try zoton.serialize(null, &writer.interface, Config, .{});
    try writer.flush();
}

pub fn readConfigLeaky(self: @This(), gpa: std.mem.Allocator, ara: std.mem.Allocator, io: std.Io) !Config {
    var filename: []const u8 = "client.zon";
    const content = self.config_dir.readFileAllocOptions(io, filename, ara, .unlimited, .of(u8), 0) catch |e| blk: {
        if (e == error.FileNotFound) {
            filename = config_file_name;
            break :blk self.config_dir.readFileAllocOptions(io, filename, ara, .unlimited, .of(u8), 0) catch |err|
                if (err == error.FileNotFound)
                    return .{}
                else
                    return err;
        } else return e;
    };
    return try zoton.deserializeLeaky(gpa, ara, content, Config);
}

pub fn locateScript(self: @This(), gpa: std.mem.Allocator, io: std.Io, name: []const u8) !?[:0]const u8 {
    return Project.locateScriptInDir(io, self.config_dir, gpa, name);
}
pub fn openTemp(self: @This(), io: std.Io, sub: []const u8) !std.Io.Dir {
    const uuid = (try Deployment.Id.now(io)).toString();

    try self.temp_dir.createDirPath(io, sub);
    var sub_dir = try self.temp_dir.openDir(io, sub, .{});
    defer sub_dir.close(io);

    try sub_dir.createDirPath(io, &uuid);
    return try sub_dir.openDir(io, &uuid, .{});
}

pub fn openConfigDir(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !std.Io.Dir {
    const path = path: {
        if (builtin.os.tag == .windows) {
            if (env.get("APPDATA")) |appdata| {
                const path = try std.fs.path.join(gpa, &.{ appdata, build.app_id });
                break :path path;
            } else {
                return error.NoAppData;
            }
        } else {
            const path = try if (env.get("XDG_CONFIG_HOME")) |xdg|
                std.fs.path.join(gpa, &.{ xdg, "weft" })
            else if (env.get("HOME")) |home|
                std.fs.path.join(gpa, &.{ home, ".config", "weft" })
            else
                return error.NoHomeFound;
            break :path path;
        }
    };
    defer gpa.free(path);
    return try std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
}

pub fn openDataDir(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !std.Io.Dir {
    const path = path: {
        if (builtin.os.tag == .windows) {
            if (env.get("LOCALAPPDATA")) |appdata| {
                const path = try std.fs.path.join(gpa, &.{ appdata, build.app_id });
                break :path path;
            } else {
                return error.NoAppData;
            }
        } else {
            break :path try if (env.get("HOME")) |home|
                std.fs.path.join(gpa, &.{ home, ".weft" })
            else
                return error.NoHomeFound;
        }
    };

    defer gpa.free(path);
    try std.Io.Dir.cwd().createDirPath(io, path);
    return try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
}
