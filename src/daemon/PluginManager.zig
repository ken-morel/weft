const std = @import("std");
const paths = @import("../domain/paths.zig");
const Warp = @import("../util/Warp.zig");
const proto = @import("../domain/proto.zig");
const spawn = @import("../domain/spawn.zig").spawn;
const log = @import("../domain/log.zig").log;

pub const Plugin = struct {
    child: std.process.Child,
    reader: std.Io.File.Reader,
    writer: std.Io.File.Writer,
    warp: Warp,
    warp_task: ?std.Io.Future(std.Io.Cancelable!void),

    pub fn load(io: std.Io, gpa: std.mem.Allocator, name: []const u8) !*@This() {
        const dir = try gpa.print(paths.plugin, .{name});
        defer gpa.free(dir);
        const run = try gpa.print(paths.plugin_run, .{name});
        defer gpa.free(run);

        log(.plugin_load, .info, "Launching plugin {s} from {s}", .{ name, run });

        var child = try std.process.spawn(io, .{
            .argv = &.{run},
            .cwd = .{ .path = dir },
            .stderr = .inherit,
            .stdin = .pipe,
            .stdout = .pipe,
        });
        errdefer child.kill(io);
        const stdin = child.stdin orelse return error.NoStdin;
        const stdout = child.stdout orelse return error.NoStdout;

        const read_buf = try gpa.alloc(u8, 4 << 10);
        errdefer gpa.free(read_buf);
        const write_buf = try gpa.alloc(u8, 4 << 10);
        errdefer gpa.free(write_buf);
        const self = try gpa.create(@This());
        errdefer gpa.destroy(self);
        self.* = .{
            .child = child,
            .reader = stdout.reader(io, read_buf),
            .writer = stdin.writer(io, write_buf),
            .warp = undefined,
            .warp_task = null,
        };

        var config: proto.plugin.Config = .{};
        try self.writer.interface.writeAll(@ptrCast(&config));

        var manifest: proto.plugin.Manifest = undefined;
        try self.reader.interface.readSliceAll(@ptrCast(&manifest));

        self.warp = try .init(gpa, io, &self.reader.interface, &self.writer.interface, manifest.ports, manifest.queue_size);
        self.warp_task = try spawn(io, Warp.run, .{ &self.warp, io }, .{}) orelse unreachable;
        return self;
    }
    pub fn destroy(self: *@This(), gpa: std.mem.Allocator, io: std.Io) void {
        self.warp.deinit(io);
        self.child.kill(io);
        if (self.warp_task) |*t|
            t.cancel(io) catch {};
        gpa.destroy(self);
    }
};

lock: std.Io.RwLock,
plugins: std.StringHashMapUnmanaged(*Plugin),

gpa: std.mem.Allocator,

pub inline fn init(gpa: std.mem.Allocator) !@This() {
    return .{
        .lock = .init,
        .gpa = gpa,
        .plugins = .empty,
    };
}
pub fn loadAll(self: *@This(), io: std.Io) !void {
    const dir = try std.Io.Dir.cwd().openDir(io, paths.weft_plugin, .{ .iterate = true, .follow_symlinks = true });
    defer dir.close(io);
    var iter = dir.iterate();
    while (try iter.next(io)) |entry|
        try self.load(io, entry.name);
}

pub fn load(self: *@This(), io: std.Io, name: []const u8) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);

    if (self.plugins.contains(name))
        return error.PluginAlreadyLoaded;
    const owned_name = try self.gpa.dupe(u8, name);
    errdefer self.gpa.free(owned_name);
    const plugin: *Plugin = try .load(io, self.gpa, name);
    errdefer plugin.destroy(self.gpa, io);
    try self.plugins.put(self.gpa, owned_name, plugin);
}
pub fn unload(self: *@This(), io: std.Io, name: []const u8) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);
    const plugin = self.plugins.fetchRemove(name) orelse return error.PluginNotLoaded;
    self.gpa.free(plugin.key);
    plugin.value.deinit(io);
}

pub fn lockPlugin(self: *@This(), io: std.Io, name: []const u8) !?*Plugin {
    try self.lock.lockShared(io);
    errdefer self.lock.unlockShared(io);
    const plugin = self.plugins.getPtr(name) orelse return null;
    try plugin.lock(io);
    errdefer plugin.release(io);
    return plugin;
}
pub fn releasePlugin(self: *@This(), io: std.Io) void {
    self.lock.unlockShared(io);
}
