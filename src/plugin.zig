const std = @import("std");
const Warp = @import("Warp");
const paths = @import("domain/paths.zig");
const proto = @import("domain/proto.zig");
const spawn = @import("domain/spawn.zig").spawn;
const zoto = @import("zoto");
const Task = @import("domain/Task.zig");

pub const Manifest = proto.plugin.Manifest;

pub fn DefaultArgz(comptime description: []const u8) type {
    return union(enum) {
        pub const doc = description;
        pub const doc_run = "Run the plugin process over stdin/stdout (invoked by the daemon)";
        pub const doc_install = "Install the plugin launcher under /var/lib/weft/plugin/ (requires root)";
        pub const doc_uninstall = "Remove the plugin launcher from /var/lib/weft/plugin/ (requires root)";

        run: struct {
            pub const doc = "Run the plugin process over stdin/stdout (invoked by the daemon)";
        },
        install: struct {
            pub const doc = "Install the plugin launcher under /var/lib/weft/plugin/ (requires root)";
        },
        uninstall: struct {
            pub const doc = "Remove the plugin launcher from /var/lib/weft/plugin/ (requires root)";
        },
    };
}

pub fn install(gpa: std.mem.Allocator, io: std.Io, name: []const u8) !void {
    const dir_path = try gpa.print(paths.plugin, .{name});
    defer gpa.free(dir_path);
    const run_path = try gpa.print(paths.plugin_run, .{name});
    defer gpa.free(run_path);
    const script = try gpa.print("#!/bin/sh\nexec {s}$WEFT_WORLD plugin {s} run\n", .{ paths.weft_world_exe_prefix, name });
    defer gpa.free(script);

    const cwd: std.Io.Dir = .cwd();
    try cwd.createDirPath(io, dir_path);
    try cwd.writeFile(io, .{
        .sub_path = run_path,
        .data = script,
        .flags = .{ .permissions = .executable_file },
    });
}

pub fn uninstall(gpa: std.mem.Allocator, io: std.Io, name: []const u8) !void {
    const run_path = try gpa.print(paths.plugin_run, .{name});
    defer gpa.free(run_path);

    std.Io.Dir.cwd().deleteFile(io, run_path) catch |err|
        if (err != error.FileNotFound)
            return err;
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

    return struct {
        warp: Warp,
        gpa: std.mem.Allocator,
        io: std.Io,
        inner: T,

        pub fn init(
            gpa: std.mem.Allocator,
            io: std.Io,
            reader: *std.Io.Reader,
            writer: *std.Io.Writer,
        ) (init_error ||
            std.Io.Writer.Error ||
            std.Io.Reader.Error ||
            std.mem.Allocator.Error || error{})!@This() {
            var warp: Warp = try .init(gpa, io, reader, writer, 5, 2);
            errdefer warp.deinit(io);

            std.debug.print("Writing manifest: {d}\n", .{@backingInt(manifest)});

            try writer.writeAll(@ptrCast(&@backingInt(manifest)));
            try writer.flush();

            var config: proto.plugin.Config = undefined;
            try reader.readSliceAll(@ptrCast(&config));

            const plugin: T = try plugin_init(gpa, io);
            return .{
                .io = io,
                .gpa = gpa,
                .warp = warp,
                .inner = plugin,
            };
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

            std.log.info("Received request: {any}", .{req});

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
        pub fn run(self: *@This(), io: std.Io) !void {
            var group: std.Io.Group = .init;
            defer group.cancel(io);

            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();

            while (true) {
                errdefer group.cancel(io);
                var zocket = self.warp.accept(io) catch |err| {
                    if (err == error.EndOfStream or err == error.Canceled)
                        return;
                    std.log.err("Error running zocket loop: {any}", .{err});
                    continue;
                };
                errdefer zocket.close(io) catch {};

                _ = try spawn(io, handle, .{ self, zocket }, .{
                    .group = &group,
                });

                _ = arena.reset(.{ .retain_with_limit = 64 << 10 });
            }

            try group.await(io);
        }

        pub fn runStdio(gpa: std.mem.Allocator, io: std.Io) !void {
            var stdin: std.Io.File = .stdin();
            var stdout: std.Io.File = .stdout();
            var read_buf: [4 << 10]u8 = undefined;
            var write_buf: [4 << 10]u8 = undefined;

            var reader = stdin.reader(io, &read_buf);
            var writer = stdout.writer(io, &write_buf);

            var plugin: @This() = try .init(gpa, io, &reader.interface, &writer.interface);

            try plugin.run(io);
        }

        pub fn main(in: std.process.Init) !void {
            return try runStdio(in.gpa, in.io);
        }
    };
}
