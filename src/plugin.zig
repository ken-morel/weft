const std = @import("std");
const EventFd = @import("EventFd");
const Warp = @import("Warp");
const domain = @import("domain/domain.zig");
const paths = @import("domain/paths.zig");
const proto = @import("domain/proto.zig");
const spawn = @import("domain/spawn.zig").spawn;
const Task = @import("domain/Task.zig");
const zoto = @import("zoto");
const zoton = @import("zoton");

const log = std.log.scoped(.plugin);

pub const Manifest = proto.plugin.Manifest;

pub fn DefaultArgz(comptime description: []const u8) type {
    return union(enum) {
        pub const doc = description;
        pub const doc_run = "Run the plugin process over stdin/stdout (invoked by the daemon)";
        pub const doc_install = "Install the plugin launcher under /var/lib/weft/plugin/ (requires root)";

        run: struct {
            pub const doc = doc_run;
        },
        install: struct {
            pub const doc = doc_install;
        },
    };
}

fn defaultConfig(comptime C: type) C {
    return if (@hasDecl(C, "default"))
        C.default
    else
        .{};
}

fn loadConfigLeaky(ara: std.mem.Allocator, io: std.Io, config_path: []const u8, comptime C: type) !C {
    const content = std.Io.Dir.cwd().readFileAllocOptions(
        io,
        config_path,
        ara,
        .unlimited,
        .of(u8),
        0,
    ) catch |err|
        if (err == error.FileNotFound)
            return defaultConfig(C)
        else
            return err;
    return try zoton.deserializeLeaky(ara, ara, content, C);
}

pub fn install(comptime T: type, gpa: std.mem.Allocator, io: std.Io, name: []const u8) !void {
    const full_name = try std.mem.join(gpa, ".", &.{ "builtin", name });
    defer gpa.free(full_name);
    const dir_path = try gpa.print(paths.plugin, .{full_name});
    defer gpa.free(dir_path);
    const run_path = try gpa.print(paths.plugin_run, .{full_name});
    defer gpa.free(run_path);
    const script = try gpa.print("#!/bin/sh\nexec {s}\"$2\" plugin {s} run\n", .{ paths.weft_world_exe_prefix, name });
    defer gpa.free(script);

    const cwd: std.Io.Dir = .cwd();
    try cwd.createDirPath(io, dir_path);
    try cwd.writeFile(io, .{
        .sub_path = run_path,
        .data = script,
        .flags = .{ .permissions = .executable_file },
    });

    const config_path = try gpa.print(paths.weft_config_plugin, .{T.name});
    defer gpa.free(config_path);

    if (cwd.access(io, config_path, .{})) |_|
        log.info("keeping existing config at {s}", .{config_path})
    else |err| if (err == error.FileNotFound) {
        try cwd.createDirPath(io, paths.weft_config_plugins);
        var buf: [4 << 10]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try zoton.serialize(&writer, T.Config, defaultConfig(T.Config));
        try writer.writeByte('\n');
        try domain.writeFileAtomic(io, cwd, config_path, writer.buffered(), .{ .replace = false });
        log.info("wrote default config to {s}", .{config_path});
    } else return err;
}

pub const Context = struct {
    ara: std.mem.Allocator,
    warp: *Warp,
};

pub fn Plugin(comptime T: type) type {
    const ConfigT = T.Config;
    const init_error = @typeInfo(@typeInfo(@TypeOf(T.init)).@"fn".return_type.?).error_union.error_set;

    const get_manifest: fn (ConfigT) Manifest = T.getManifest;
    const plugin_init: fn (std.mem.Allocator, std.Io, ConfigT) init_error!T = T.init;
    const plugin_deinit: fn (*T) void = T.deinit;
    const handle_task_spawn: fn (*T, *Context, ConfigT, Task.Spec) proto.plugin.call.Error!void = T.handle_task_spawn;
    const handle_plugin_call: fn (*T, *Context, ConfigT, proto.plugin.call.Req) proto.plugin.call.Error!proto.plugin.call.Res = T.handle_plugin_call;
    const handle_reload: fn (*T, *Context, ConfigT) proto.plugin.call.Error!void = T.handle_reload;

    return struct {
        warp: Warp,
        gpa: std.mem.Allocator,
        io: std.Io,
        sig_ev: EventFd,
        config_lock: std.Io.RwLock = .init,
        config_arena: std.heap.ArenaAllocator,
        config: ConfigT,
        inner: T,

        const config_path = std.fmt.comptimePrint(paths.weft_config_plugin, .{T.name});

        pub fn init(
            gpa: std.mem.Allocator,
            io: std.Io,
            reader: *std.Io.Reader,
            writer: *std.Io.Writer,
        ) !@This() {
            var sig_ev: EventFd = try .init(.{ .signal = .{
                .signals = &.{ .INT, .TERM },
            } });
            errdefer sig_ev.deinit();

            var config_arena: std.heap.ArenaAllocator = .init(gpa);
            errdefer config_arena.deinit();

            const cfg = try loadConfigLeaky(config_arena.allocator(), io, config_path, ConfigT);
            log.info("loaded config from {s}: {any}", .{ config_path, cfg });

            var inner = try plugin_init(gpa, io, cfg);
            errdefer plugin_deinit(&inner);

            const manifest = get_manifest(cfg);

            var warp: Warp = try .init(gpa, io, reader, writer, manifest.ports, manifest.queue_size);
            errdefer warp.deinit(io);

            var daemon_config: proto.plugin.Config = undefined;
            try reader.readSliceAll(@ptrCast(&daemon_config));

            try writer.writeAll(@ptrCast(&@backingInt(manifest)));
            try writer.flush();

            return .{
                .io = io,
                .gpa = gpa,
                .warp = warp,
                .sig_ev = sig_ev,
                .config_arena = config_arena,
                .config = cfg,
                .inner = inner,
            };
        }

        pub fn deinit(self: *@This()) void {
            plugin_deinit(&self.inner);
            self.sig_ev.deinit();
            self.warp.deinit(self.io);
            self.config_arena.deinit();
            self.* = undefined;
        }

        fn reloadConfig(self: *@This()) !void {
            var new_arena: std.heap.ArenaAllocator = .init(self.gpa);
            errdefer new_arena.deinit();

            const new_cfg = try loadConfigLeaky(new_arena.allocator(), self.io, config_path, ConfigT);

            try self.config_lock.lock(self.io);
            defer self.config_lock.unlock(self.io);

            self.config_arena.deinit();
            self.config_arena = new_arena;
            self.config = new_cfg;
            log.info("reloaded config from {s}: {any}", .{ config_path, self.config });
        }

        fn handle(self: *@This(), _zocket: Warp.Zocket) !void {
            var zocket = _zocket;
            defer zocket.close(self.io) catch {};

            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const alloc = arena.allocator();

            const raw = try zocket.recv(self.io) orelse return;
            defer self.warp.gpa.free(raw);

            var slice: []const u8 = raw;
            const req = try zoto.deserialize(alloc, &slice, proto.plugin.DaemonRequest, .{});

            var ctx: Context = .{
                .ara = alloc,
                .warp = &self.warp,
            };

            switch (req) {
                .notify_task_spawn => |spec| {
                    try self.config_lock.lockShared(self.io);
                    defer self.config_lock.unlockShared(self.io);
                    try handle_task_spawn(&self.inner, &ctx, self.config, spec.spec);
                },
                .plugin_call => |call| {
                    const reply = reply: {
                        try self.config_lock.lockShared(self.io);
                        defer self.config_lock.unlockShared(self.io);
                        break :reply handle_plugin_call(&self.inner, &ctx, self.config, call);
                    };
                    const data = try zoto.serializeAlloc(
                        alloc,
                        proto.plugin.call.Error!proto.plugin.call.Res,
                        reply,
                        .{},
                    );
                    try zocket.send(self.io, data);
                },
                .reload => {
                    self.reloadConfig() catch |err| {
                        log.err("{s}: failed to reload config: {any}", .{ @typeName(T), err });
                        return;
                    };
                    try self.config_lock.lockShared(self.io);
                    defer self.config_lock.unlockShared(self.io);
                    try handle_reload(&self.inner, &ctx, self.config);
                },
            }
        }

        fn acceptLoop(self: *@This(), io: std.Io, group: *std.Io.Group) !void {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();

            while (true) {
                var zocket = self.warp.accept(io) catch |err| {
                    if (err == error.EndOfStream or err == error.Canceled or err == error.ReadFailed)
                        return;
                    log.err("{s}: accept loop failed: {any}", .{ @typeName(T), err });
                    return;
                };
                errdefer zocket.close(io) catch {};

                _ = try spawn(io, handle, .{ self, zocket }, .{
                    .group = group,
                });

                _ = arena.reset(.{ .retain_with_limit = 64 << 10 });
            }
        }

        pub fn run(self: *@This(), io: std.Io) !void {
            var group: std.Io.Group = .init;
            defer group.cancel(io);

            _ = try spawn(io, acceptLoop, .{ self, io, &group }, .{ .group = &group });

            while (true)
                if (try self.sig_ev.wait(null))
                    if (self.sig_ev.readSignal()) |sig| {
                        log.info("{s}: received {s}, shutting down", .{ @typeName(T), @tagName(sig) });
                        break;
                    };
        }

        pub fn runStdio(gpa: std.mem.Allocator, io: std.Io) !void {
            var stdin: std.Io.File = .stdin();
            var stdout: std.Io.File = .stdout();
            var read_buf: [4 << 10]u8 = undefined;
            var write_buf: [4 << 10]u8 = undefined;

            var reader = stdin.reader(io, &read_buf);
            var writer = stdout.writer(io, &write_buf);

            var plugin: @This() = try .init(gpa, io, &reader.interface, &writer.interface);
            defer plugin.deinit();

            try plugin.run(io);
        }

        pub fn main(in: std.process.Init) !void {
            return try runStdio(in.gpa, in.io);
        }
    };
}
