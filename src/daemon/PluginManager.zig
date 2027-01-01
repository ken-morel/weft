const std = @import("std");

const errs = @import("errs");
const Warp = @import("Warp");
const zoto = @import("zoto");

const paths = @import("../domain/paths.zig");
const proto = @import("../domain/proto.zig");
const Scope = @import("../domain/Scope.zig");
const spawn = @import("../domain/spawn.zig").spawn;
const Task = @import("../domain/Task.zig");
const Crypt = @import("../wire/Crypt.zig");
const Daemon = @import("Daemon.zig");
const handler = @import("handler.zig");
const World = @import("World.zig");

pub const Plugin = struct {
    child: std.process.Child,
    reader: std.Io.File.Reader,
    writer: std.Io.File.Writer,
    warp: Warp,
    client_key: Crypt.Key,
    warp_task: ?std.Io.Future(std.Io.Cancelable!void),

    pub fn load(daemon: *Daemon, name: []const u8) !*@This() {
        const log = std.log.scoped(.plugin_load);
        const io = daemon.io;
        const gpa = daemon.gpa;
        const dir = try gpa.print(paths.plugin, .{name});
        defer gpa.free(dir);
        const run = try gpa.print(paths.plugin_run, .{name});
        defer gpa.free(run);

        log.info("Launching plugin {s} from {s}", .{ name, run });

        const client_key = try daemon.clients.registerPlugin(io, gpa, name);
        errdefer daemon.clients.unregisterPlugin(io, client_key);

        const world_id = daemon.world.id.toString();
        var child = try std.process.spawn(io, .{
            .argv = &.{ run, name, &world_id },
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
            .client_key = client_key,
            .warp_task = null,
        };

        var manifest: proto.plugin.Manifest = undefined;
        try self.reader.interface.readSliceAll(@ptrCast(&manifest));

        var config: proto.plugin.Config = .{
            .ports = manifest.ports,
            .queue_size = manifest.queue_size,
        };
        try self.writer.interface.writeAll(@ptrCast(&config));
        try self.writer.interface.flush();

        self.warp = try .init(gpa, io, &self.reader.interface, &self.writer.interface, manifest.ports, manifest.queue_size);
        errdefer self.warp.deinit(io);
        self.warp_task = try spawn(io, handler.serveWarp, .{ daemon, null, client_key, &self.warp }, .{}) orelse unreachable;
        return self;
    }
    pub fn destroy(self: *@This(), daemon: *Daemon) void {
        const io = daemon.io;
        const gpa = daemon.gpa;
        self.warp.shutdown(io);
        if (self.child.stdin) |s| {
            s.close(io);
            self.child.stdin = null;
        }
        if (self.child.id) |pid| {
            _ = std.os.linux.kill(pid, .TERM);
            _ = self.child.wait(io) catch {};
        } else self.child.kill(io);
        if (self.warp_task) |*t|
            t.cancel(io) catch {};
        self.warp.deinit(io);
        daemon.clients.unregisterPlugin(io, self.client_key);
        gpa.free(self.reader.interface.buffer);
        gpa.free(self.writer.interface.buffer);
        gpa.destroy(self);
    }
};

lock: std.Io.RwLock,
plugins: std.StringHashMapUnmanaged(*Plugin),
world: World,
gpa: std.mem.Allocator,

pub inline fn init(gpa: std.mem.Allocator, world: World) !@This() {
    return .{
        .lock = .init,
        .gpa = gpa,
        .plugins = .empty,
        .world = world,
    };
}
pub fn deinit(self: *@This(), daemon: *Daemon) void {
    var iter = self.plugins.iterator();
    while (iter.next()) |entry| {
        const log = std.log.scoped(.plugin_manager);
        log.debug("destroying plugin {s}", .{entry.key_ptr.*});
        self.gpa.free(entry.key_ptr.*);
        entry.value_ptr.*.destroy(daemon);
    }
    self.plugins.deinit(self.gpa);
    self.* = undefined;
}
pub fn loadAll(self: *@This(), daemon: *Daemon) !void {
    const dir = try std.Io.Dir.cwd().openDir(daemon.io, paths.weft_plugin, .{ .iterate = true, .follow_symlinks = true });
    defer dir.close(daemon.io);
    var iter = dir.iterate();
    while (try iter.next(daemon.io)) |entry| {
        if (entry.kind != .directory)
            continue;
        try self.load(daemon, entry.name);
    }
}

pub fn load(self: *@This(), daemon: *Daemon, name: []const u8) !void {
    try self.lock.lock(daemon.io);
    defer self.lock.unlock(daemon.io);

    if (self.plugins.contains(name))
        return error.PluginAlreadyLoaded;
    const owned_name = try self.gpa.dupe(u8, name);
    errdefer self.gpa.free(owned_name);
    const plugin: *Plugin = try .load(daemon, name);
    errdefer plugin.destroy(daemon);
    try self.plugins.put(self.gpa, owned_name, plugin);
}
pub fn unload(self: *@This(), daemon: *Daemon, name: []const u8) !void {
    try self.lock.lock(daemon.io);
    defer self.lock.unlock(daemon.io);
    const plugin = self.plugins.fetchRemove(name) orelse return error.PluginNotLoaded;
    self.gpa.free(plugin.key);
    plugin.value.destroy(daemon);
}

pub fn lockPlugin(self: *@This(), io: std.Io, name: []const u8) !?*Plugin {
    try self.lock.lockShared(io);
    return self.plugins.get(name) orelse blk: {
        self.lock.unlockShared(io);
        break :blk null;
    };
}
pub fn releasePlugin(self: *@This(), io: std.Io) void {
    self.lock.unlockShared(io);
}

pub fn notifyTaskSpawn(self: *@This(), io: std.Io, spec: Task.Spec) !void {
    const log = std.log.scoped(.plugin_manager);
    try self.lock.lockShared(io);
    defer self.lock.unlockShared(io);
    const payload = try zoto.serializeAlloc(null, self.gpa, proto.plugin.DaemonRequest, .{ .notify_task_spawn = .{ .spec = spec } }, .{});
    defer self.gpa.free(payload);

    {
        var iter = self.plugins.iterator();

        while (iter.next()) |entry| {
            log.debug("Notifying plugin: {s}", .{entry.key_ptr.*});
            const plugin = entry.value_ptr.*;
            var zocket = plugin.warp.connect(io) catch |err| {
                try errs.nonFatal(err);
                log.err("Failed to connect to plugin {s}: {any}", .{ entry.key_ptr.*, err });
                continue;
            };
            defer zocket.close(io) catch |err|
                log.err("Error closing zocket: {any}", .{err});
            zocket.send(io, payload) catch |err| {
                try errs.nonFatal(err);
                log.err("Failed to notify plugin {s}: {any}", .{ entry.key_ptr.*, err });
            };
        }
    }
}

pub fn reload(self: *@This(), io: std.Io, name: []const u8) !void {
    const log = std.log.scoped(.plugin_manager);
    const plugin = try self.lockPlugin(io, name) orelse return error.PluginNotLoaded;
    defer self.releasePlugin(io);

    log.info("Reloading plugin: {s}", .{name});
    var zocket = try plugin.warp.connect(io);
    defer zocket.close(io) catch |err|
        log.err("Error closing zocket: {any}", .{err});

    const payload = try zoto.serializeAlloc(null, self.gpa, proto.plugin.DaemonRequest, .reload, .{});
    defer self.gpa.free(payload);
    try zocket.send(io, payload);

    const reply = try zocket.recv(io) orelse return error.PluginReloadError;
    defer zocket.free(reply);
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    var ptr: []const u8 = reply;
    switch (try zoto.deserialize(arena.allocator(), &ptr, proto.Rm(proto.plugin.reload.Res), .{})) {
        .ok => {},
        .err => |err| {
            err.log(log, "Plugin reload failed");
            return error.PluginReloadError;
        },
    }
}

pub fn reloadAll(self: *@This(), io: std.Io) !void {
    const log = std.log.scoped(.plugin_manager);
    try self.lock.lockShared(io);
    defer self.lock.unlockShared(io);

    const payload = try zoto.serializeAlloc(null, self.gpa, proto.plugin.DaemonRequest, .reload, .{});
    defer self.gpa.free(payload);

    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();

    var iter = self.plugins.iterator();
    while (iter.next()) |entry| {
        defer _ = arena.reset(.retain_capacity);
        log.info("Reloading plugin: {s}", .{entry.key_ptr.*});
        const plugin = entry.value_ptr.*;
        var zocket = plugin.warp.connect(io) catch |err| {
            try errs.nonFatal(err);
            log.err("Error connecting to plugin '{s}' for reload: {any}", .{ entry.key_ptr.*, err });
            continue;
        };
        defer zocket.close(io) catch |err|
            log.err("Error closing zocket: {any}", .{err});
        zocket.send(io, payload) catch |err| {
            try errs.nonFatal(err);
            log.err("Error sending reload to plugin '{s}': {any}", .{ entry.key_ptr.*, err });
            continue;
        };
        const reply = (zocket.recv(io) catch |err| {
            try errs.nonFatal(err);
            log.err("Error receiving reload reply from plugin '{s}': {any}", .{ entry.key_ptr.*, err });
            continue;
        }) orelse continue;
        defer zocket.free(reply);
        var ptr: []const u8 = reply;
        const res = zoto.deserialize(arena.allocator(), &ptr, proto.Rm(proto.plugin.reload.Res), .{}) catch |err| {
            log.err("Error decoding reload reply from plugin '{s}': {any}", .{ entry.key_ptr.*, err });
            continue;
        };
        switch (res) {
            .ok => {},
            .err => |err| err.log(log, entry.key_ptr.*),
        }
    }
}

pub fn pluginCallLeaky(
    self: *@This(),
    ara: std.mem.Allocator,
    io: std.Io,
    task_id: Task.Id,
    call: []const u8,
    namespace: Scope.Namespace,
) !proto.Rm(proto.plugin.call.Res) {
    var iter = std.mem.splitScalar(u8, call, ':');
    const name = iter.next() orelse return error.InvalidPluginCall;
    if (name.len == 0)
        return error.InvalidPluginCall;
    const spec = iter.rest();

    const plugin = try self.lockPlugin(io, name) orelse return error.PluginNotLoaded;
    defer self.releasePlugin(io);
    var zocket = try plugin.warp.connect(io);
    defer zocket.close(io) catch {};

    {
        const payload = try zoto.serializeAlloc(
            null,
            self.gpa,
            proto.plugin.DaemonRequest,
            .{ .plugin_call = .{
                .task = task_id,
                .spec = spec,
                .namespace = namespace,
            } },
            .{},
        );
        defer self.gpa.free(payload);
        try zocket.send(io, payload);
    }
    return obj: {
        const log = std.log.scoped(.plugin_manager);
        const reply = try zocket.recv(io) orelse return error.PluginCallError;
        defer zocket.free(reply);
        var ptr: []const u8 = try ara.dupe(u8, reply);
        const res = try zoto.deserialize(ara, &ptr, proto.Rm(proto.plugin.call.Res), .{});
        if (res == .err)
            res.err.log(log, call);
        break :obj res;
    };
}
