const std = @import("std");

const log = @import("../domain/log.zig").log;
const paths = @import("../domain/paths.zig");
const proto = @import("../domain/proto.zig");
const Task = @import("../domain/Task.zig");
const zoto = @import("../util/zoto.zig");

pub fn reload(io: std.Io) void {
    const addr: std.Io.net.UnixAddress = std.Io.net.UnixAddress.init(paths.weft_socket) catch |err| {
        log(.clinternal_reloadkeys, .debug, "failed to initialize socket address {s}: {any}", .{ paths.weft_socket, err });
        return;
    };

    var stream = addr.connect(io) catch |err| {
        log(.clinternal_reloadkeys, .debug, "daemon socket not available {s}: {any}", .{ paths.weft_socket, err });
        return;
    };
    defer stream.close(io);
    var writer_buf: [1 << 5]u8 = undefined;
    var writer = stream.writer(io, &writer_buf);

    zoto.serialize(
        &writer.interface,
        proto.DaemonMsg,
        .reload,
        .{ .header = true },
    ) catch |err| {
        log(.clinternal_reloadkeys, .warn, "failed to serialize reload keys message: {any}", .{err});
        return;
    };
    writer.interface.flush() catch |err| {
        log(.clinternal_reloadkeys, .warn, "failed to flush reload keys notification: {any}", .{err});
        return;
    };
}
