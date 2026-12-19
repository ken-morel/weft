const std = @import("std");
const Warp = @import("Warp");
const proto = @import("domain/proto.zig");
const spawn = @import("domain/spawn.zig").spawn;
const zoto = @import("zoto");
const Task = @import("domain/Task.zig");

pub const Manifest = proto.plugin.Manifest;

pub fn Plugin(comptime T: type) type {
    _ = @as(Manifest, T.manifest);
    _ = @as(fn (*T, Task.Spec) anyerror!void, T.handle_task_spawn);
    _ = @as(fn (*T, Task.Spec) anyerror!void, T.handle_task_spawn);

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
        ) (@typeInfo(@typeInfo(@TypeOf(T.init)).@"fn".return_type.?).error_union.error_set ||
            std.Io.Writer.Error ||
            std.Io.Reader.Error ||
            std.mem.Allocator.Error ||
            error{})!@This() {
            var warp: Warp = try .init(gpa, io, reader, writer, 5, 2);
            errdefer warp.deinit(io);

            std.debug.print("Writing manifest: {d}\n", .{@backingInt(T.manifest)});

            try writer.writeAll(@ptrCast(&@backingInt(T.manifest)));
            try writer.flush();

            var config: proto.plugin.Config = undefined;
            try reader.readSliceAll(@ptrCast(&config));

            const plugin: T = try .init(gpa, io);
            return .{
                .io = io,
                .gpa = gpa,
                .warp = warp,
                .inner = plugin,
            };
        }
        fn handle(self: *@This(), io: std.Io, _zocket: Warp.Zocket) !void {
            var zocket = _zocket;
            defer zocket.close(io) catch {};

            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const alloc = arena.allocator();

            const raw = try zocket.recv(io) orelse return;
            defer self.warp.gpa.free(raw);

            var slice: []const u8 = raw;
            const req = try zoto.deserialize(alloc, &slice, proto.plugin.DaemonRequest, .{});

            std.log.info("Received request: {any}", .{req});

            switch (req) {
                .notify_task_spawn => |spec| {
                    try T.handle_task_spawn(&self.inner, spec.spec);
                },
                .plugin_call => |call| {
                    const reply = T.handle_plugin_call(&self.inner, alloc, call);
                    const data = try zoto.serializeAlloc(
                        alloc,
                        proto.plugin.call.Error!proto.plugin.call.Res,
                        reply,
                        .{},
                    );
                    try zocket.send(io, data);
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

                _ = try spawn(io, handle, .{ self, io, zocket }, .{
                    .group = &group,
                });

                _ = arena.reset(.{ .retain_with_limit = 64 << 10 });
            }

            try group.await(io);
        }

        pub fn main(in: std.process.Init) !void {
            var stdin: std.Io.File = .stdin();
            var stdout: std.Io.File = .stdout();
            var read_buf: [4 << 10]u8 = undefined;
            var write_buf: [4 << 10]u8 = undefined;

            var reader = stdin.reader(in.io, &read_buf);
            var writer = stdout.writer(in.io, &write_buf);

            var plugin: @This() = try .init(in.gpa, in.io, &reader.interface, &writer.interface);

            try plugin.run(in.io);
        }
    };
}
