const std = @import("std");
const EventFd = @import("EventFd");
const Warp = @import("Warp");
const paths = @import("domain/paths.zig");
const proto = @import("domain/proto.zig");
const spawn = @import("domain/spawn.zig").spawn;
const zoto = @import("zoto");
const Task = @import("domain/Task.zig");

const log = std.log.scoped(.plugin);

pub const Manifest = proto.plugin.Manifest;

pub fn DefaultArgz(comptime description: []const u8) type {
    return union(enum) {
        pub const doc = description;
        pub const doc_run = "Run the plugin process over stdin/stdout (invoked by the daemon)";
        pub const doc_install = "Install the plugin launcher under /var/lib/weft/plugin/ (requires root)";

        run: struct {
            pub const doc = "Run the plugin process over stdin/stdout (invoked by the daemon)";
        },
        install: struct {
            pub const doc = "Install the plugin launcher under /var/lib/weft/plugin/ (requires root)";
        },
    };
}

pub fn install(gpa: std.mem.Allocator, io: std.Io, name: []const u8) !void {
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
}

pub const Context = struct {
    ara: std.mem.Allocator,
    warp: *Warp,
};

pub fn Plugin(comptime T: type) type {
    const manifest = @as(Manifest, T.manifest);
    const handle_task_spawn = if (@hasDecl(T, "handle_task_spawn"))
        @as(?fn (*T, *Context, Task.Spec) proto.plugin.call.Error!void, T.handle_task_spawn)
    else
        null;
    const handle_plugin_call =
        if (@hasDecl(T, "handle_plugin_call"))
            @as(?fn (*T, *Context, proto.plugin.call.Req) proto.plugin.call.Error!proto.plugin.call.Res, T.handle_plugin_call)
        else
            null;

    const init_error = @typeInfo(@typeInfo(@TypeOf(T.init)).@"fn".return_type.?).error_union.error_set;

    const plugin_init =
        @as(fn (std.mem.Allocator, std.Io) init_error!T, T.init);

    const plugin_deinit = if (@hasDecl(T, "deinit"))
        @as(?fn (*T) void, T.deinit)
    else
        null;

    return struct {
        warp: Warp,
        gpa: std.mem.Allocator,
        io: std.Io,
        sig_ev: EventFd,
        inner: T,

        pub fn init(
            gpa: std.mem.Allocator,
            io: std.Io,
            reader: *std.Io.Reader,
            writer: *std.Io.Writer,
        ) (init_error ||
            std.Io.Writer.Error ||
            std.Io.Reader.Error ||
            std.mem.Allocator.Error ||
            zoto.MethodErrUnion(EventFd, "init"))!@This() {
            var sig_ev: EventFd = try .init(.{ .signal = .{
                .signals = &.{ .INT, .TERM },
            } });
            errdefer sig_ev.deinit();

            var warp: Warp = try .init(gpa, io, reader, writer, manifest.ports, manifest.queue_size);
            errdefer warp.deinit(io);

            try writer.writeAll(@ptrCast(&@backingInt(manifest)));
            try writer.flush();

            var config: proto.plugin.Config = undefined;
            try reader.readSliceAll(@ptrCast(&config));

            const plugin: T = try plugin_init(gpa, io);
            return .{
                .io = io,
                .gpa = gpa,
                .warp = warp,
                .sig_ev = sig_ev,
                .inner = plugin,
            };
        }

        pub fn deinit(self: *@This()) void {
            if (plugin_deinit) |de|
                de(&self.inner);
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
            };

            switch (req) {
                .notify_task_spawn => |spec| if (comptime handle_task_spawn) |func|
                    try func(&self.inner, &ctx, spec.spec),
                .plugin_call => |call| if (comptime handle_plugin_call) |func| {
                    const reply = func(&self.inner, &ctx, call);
                    const data = try zoto.serializeAlloc(
                        alloc,
                        proto.plugin.call.Error!proto.plugin.call.Res,
                        reply,
                        .{},
                    );
                    try zocket.send(self.io, data);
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
