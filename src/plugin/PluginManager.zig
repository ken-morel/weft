const std = @import("std");
const paths = @import("../domain/paths.zig");

pub const Plugin = struct {
    child: std.process.Child,
    stdin: std.Io.File,
    stdout: std.Io.File,
    mutex: std.Io.Mutex,

    pub fn load(io: std.Io, gpa: std.mem.Allocator, name: []const u8) !@This() {
        const dir = try gpa.print(paths.plugin, .{name});
        defer gpa.free(dir);
        const run = try gpa.print(paths.plugin_run, .{name});
        defer gpa.free(run);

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
        return .{
            .child = child,
            .stdin = stdin,
            .stdout = stdout,
            .mutex = .init,
        };
    }
    pub fn deinit(self: *@This(), io: std.Io) void {
        self.mutex.lockUncancelable(io);
        self.stdin.close(io);
        self.stdout.close(io);
        self.child.kill(io);
        self.mutex.unlock(io);
    }
};

lock: std.Io.RwLock,
plugins: std.StringHashMapUnmanaged(Plugin),

gpa: std.mem.Allocator,

pub inline fn init(gpa: std.mem.Allocator) @This() {
    return .{
        .lock = .init,
        .gpa = gpa,
        .plugins = .empty,
    };
}

pub fn load(self: *@This(), gpa: std.mem.Allocator, io: std.Io, name: []const u8) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);

    if (self.plugins.contains(name))
        return error.PluginAlreadyLoaded;
    const owned_name = try self.gpa.dupe(u8, name);
    errdefer gpa.free(owned_name);
    const plugin: Plugin = try .load(io, gpa, name);
    errdefer plugin.deinit(io);
    try self.plugins.put(self.gpa, owned_name, plugin);
}
pub fn unload(self: *@This(), io: std.Io, name: []const u8) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);
    const plugin = self.plugins.fetchRemove(name) orelse return error.PluginNotLoaded;
    self.gpa.free(plugin.key);
    plugin.value.deinit(io);
}

pub fn lock_plugin(self: *@This(), io: std.Io, name: []const u8) !?*Plugin {
    try self.lock.lockShared(io);
    errdefer self.lock.unlockShared(io);
    const plugin = self.plugins.getPtr(name) orelse return null;
    try plugin.lock(io);
    errdefer plugin.release(io);
    return plugin;
}
pub fn release_plugin(self: *@This(), io: std.Io) void {
    self.lock.unlockShared(io);
}
