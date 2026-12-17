const std = @import("std");
const Warp = @import("util/Warp.zig");
const proto = @import("domain/proto.zig");
const spawn = @import("domain/spawn.zig").spawn;

pub const Manifest = proto.plugin.Manifest;

pub fn Plugin(comptime T: type) type {
    const manifest: Manifest = T.manifest;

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

            std.debug.print("Writing manifest: {d}\n", .{@backingInt(manifest)});

            try writer.writeAll(@ptrCast(&@backingInt(manifest)));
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
        pub fn run(self: *@This(), io: std.Io) !void {
            var group: std.Io.Group = .init;

            _ = try spawn(io, @TypeOf(self.warp).run, .{ &self.warp, io }, .{
                .group = &group,
            });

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
