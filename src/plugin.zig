const std = @import("std");
const race = @import("race");
const EventFd = @import("EventFd");
const Warp = @import("Warp");
const domain = @import("domain/domain.zig");
const paths = @import("domain/paths.zig");
const proto = @import("domain/proto.zig");
const spawn = @import("domain/spawn.zig").spawn;
const Task = @import("domain/Task.zig");
const Connection = @import("wire/Connection.zig");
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

fn loadConfigLeaky(ara: std.mem.Allocator, io: std.Io, config_path: []const u8, comptime C: type) !C {
    const content = std.Io.Dir.cwd().readFileAllocOptions(
        io,
        config_path,
        ara,
        .unlimited,
        .of(u8),
        0,
    ) catch |err|
        if (err == error.FileNotFound) {
            log.warn("config not found at {s}, using defaults", .{config_path});
            return C{};
        } else return err;
    return try zoton.deserializeLeaky(ara, ara, content, C);
}

pub fn installBuiltin(comptime T: type, gpa: std.mem.Allocator, io: std.Io) !void {
    const dir_path = try gpa.print(paths.plugin, .{T.name});
    defer gpa.free(dir_path);
    const run_path = try gpa.print(paths.plugin_run, .{T.name});
    defer gpa.free(run_path);
    const script = try gpa.print(
        \\#!/bin/sh
        \\exec {s}"$2" plugin {s} run
        \\
    , .{
        paths.weft_world_exe_prefix,
        std.mem.cutPrefix(u8, T.name, "builtin.") orelse unreachable,
    });
    defer gpa.free(script);

    const cwd: std.Io.Dir = .cwd();
    try cwd.createDirPath(io, dir_path);
    try cwd.writeFile(io, .{
        .sub_path = run_path,
        .data = script,
        .flags = .{ .permissions = .executable_file },
    });

    const config_dir = try gpa.print(paths.weft_config_plugin, .{T.name});
    defer gpa.free(config_dir);
    const config_path = try gpa.print(paths.weft_config_plugin_file, .{T.name});
    defer gpa.free(config_path);

    if (cwd.access(io, config_path, .{})) |_|
        log.info("keeping existing config at {s}", .{config_path})
    else |err| if (err == error.FileNotFound) {
        try cwd.createDirPath(io, config_dir);
        var buf: [4 << 10]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try zoton.serialize(gpa, &writer, T.Config, T.Config{});
        try writer.writeByte('\n');
        try race.writeFileAtomic(io, cwd, config_path, writer.buffered(), .{ .replace = false });
        log.info("wrote default config to {s}", .{config_path});
    } else return err;
}

pub const Context = struct {
    ara: std.mem.Allocator,
    warp: *Warp,
    plugin_name: []const u8,

    pub fn connect(self: *@This(), io: std.Io) !Connection {
        return .init(io, try self.warp.connect(io));
    }

    pub fn defaultWorkspace(self: *@This()) ![]const u8 {
        return try self.ara.print("@plugin.{s}", .{self.plugin_name});
    }

    fn callDaemon(
        self: *@This(),
        gpa: std.mem.Allocator,
        io: std.Io,
        req_type: proto.Request,
        comptime Req: type,
        req: Req,
        comptime Res: type,
    ) !proto.Rm(Res) {
        var conn = try self.connect(io);
        defer conn.deinit();

        var buf: [64]u8 = undefined;
        try conn.sendObject(&buf, proto.Request, req_type);

        const payload = try zoto.serializeAlloc(null, gpa, Req, req, .{ .hash = true, .header = true });
        defer gpa.free(payload);
        try conn.send(payload);

        return try conn.recvObject(self.ara, proto.Rm(Res));
    }

    pub fn taskSpawn(self: *@This(), gpa: std.mem.Allocator, io: std.Io, plan: Task.Plan) !proto.Rm(proto.task.spawn.Res) {
        var scoped = plan;
        if (scoped.base.id.workspace.len == 0)
            scoped.base.id.workspace = try self.defaultWorkspace();
        return try self.callDaemon(gpa, io, .task_spawn, proto.task.spawn.Req, .{ .plan = scoped }, proto.task.spawn.Res);
    }

    pub fn taskPoll(self: *@This(), gpa: std.mem.Allocator, io: std.Io, req: proto.task.poll.Req) !proto.Rm(proto.task.poll.Res) {
        return try self.callDaemon(gpa, io, .task_poll, proto.task.poll.Req, req, proto.task.poll.Res);
    }

    pub fn taskKill(self: *@This(), gpa: std.mem.Allocator, io: std.Io, req: proto.task.kill.Req) !proto.Rm(proto.task.kill.Res) {
        var scoped = req;
        if (scoped.workspace.len == 0)
            scoped.workspace = try self.defaultWorkspace();
        return try self.callDaemon(gpa, io, .task_kill, proto.task.kill.Req, scoped, proto.task.kill.Res);
    }
};

pub fn Plugin(comptime T: type) type {
    const ConfigT: type = T.Config;

    const plugin_name: []const u8 = T.name;

    const get_manifest: fn (*T) Manifest = T.getManifest;
    const plugin_init: fn (std.mem.Allocator, std.Io, ConfigT) zoto.ReturnErrUnion(T.init)!T = T.init;
    const plugin_deinit: fn (*T) void = T.deinit;
    const handle_task_spawn: fn (*T, *Context, Task.Spec) zoto.ReturnErrUnion(T.taskSpawn)!void = T.taskSpawn;
    const handle_plugin_call: fn (*T, *Context, proto.plugin.call.Req) zoto.ReturnErrUnion(T.call)!proto.Rm(proto.plugin.call.Res) = T.call;
    const handle_reload: fn (*T, *Context, ConfigT) zoto.ReturnErrUnion(T.reload)!proto.Rm(proto.plugin.reload.Res) = T.reload;

    return struct {
        warp: Warp,
        gpa: std.mem.Allocator,
        io: std.Io,
        sig_ev: EventFd,
        inner: T,

        pub const config_path = std.fmt.comptimePrint(paths.weft_config_plugin_file, .{plugin_name});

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
            defer config_arena.deinit();

            const cfg = try loadConfigLeaky(config_arena.allocator(), io, config_path, ConfigT);
            log.info("loaded config from {s}: {any}", .{ config_path, cfg });

            var inner = try plugin_init(gpa, io, cfg);
            errdefer plugin_deinit(&inner);

            const manifest = get_manifest(&inner);

            var warp: Warp = try .init(gpa, io, reader, writer, manifest.ports, manifest.queue_size);
            errdefer warp.deinit(io);

            try writer.writeAll(@ptrCast(&@backingInt(manifest)));
            try writer.flush();

            var daemon_config: proto.plugin.Config = undefined;
            try reader.readSliceAll(@ptrCast(&daemon_config));

            return .{
                .io = io,
                .gpa = gpa,
                .warp = warp,
                .sig_ev = sig_ev,
                .inner = inner,
            };
        }

        pub fn deinit(self: *@This()) void {
            plugin_deinit(&self.inner);
            self.sig_ev.deinit();
            self.warp.deinit(self.io);
            self.* = undefined;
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
                .plugin_name = plugin_name,
            };

            switch (req) {
                .notify_task_spawn => |spec| try handle_task_spawn(&self.inner, &ctx, spec.spec),
                .plugin_call => |call| {
                    const reply = handle_plugin_call(&self.inner, &ctx, call);
                    const data = try zoto.serializeAlloc(
                        null,
                        alloc,
                        proto.Rm(proto.plugin.call.Res),
                        try .unwrap(reply, "Internal error handling plugin call"),
                        .{},
                    );
                    try zocket.send(self.io, data);
                },
                .reload => {
                    const cfg = loadConfigLeaky(alloc, self.io, config_path, ConfigT) catch |err| {
                        if (err == error.Canceled)
                            return error.Canceled;
                        log.err("{s}: failed to reload config from {s}: {any}", .{ @typeName(T), config_path, err });
                        const data = try zoto.serializeAlloc(
                            null,
                            alloc,
                            proto.Rm(proto.plugin.reload.Res),
                            try .unwrap(err, "Failed to reload plugin config"),
                            .{},
                        );
                        try zocket.send(self.io, data);
                        return;
                    };
                    const reply = handle_reload(&self.inner, &ctx, cfg);
                    const data = try zoto.serializeAlloc(
                        null,
                        alloc,
                        proto.Rm(proto.plugin.reload.Res),
                        try .unwrap(reply, null),
                        .{},
                    );
                    try zocket.send(self.io, data);
                    log.info("reloaded config from {s}: {any}", .{ config_path, cfg });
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
            defer self.warp.shutdown(io);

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
