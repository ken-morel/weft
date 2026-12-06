const std = @import("std");

const log = @import("../domain/log.zig").log;
const zoto = @import("../util/zoto.zig");

pub const Req = union(enum) {
    ready,
};

pub const Res = union(enum) {
    ok,
    err: enum {
        not_a_service,
    },
};

pub fn ready(io: std.Io, environ_map: *const std.process.Environ.Map) !void {
    const sock_path = environ_map.get("WEFT_SUPERVISOR_SOCK") orelse return error.NotSupervised;
    const addr: std.Io.net.UnixAddress = try .init(sock_path);

    var stream = try addr.connect(io);
    defer stream.close(io);

    var wbuf: [128]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    try zoto.serialize(&writer.interface, Req, .ready, .{ .header = true });
    try writer.interface.flush();

    var rbuf: [256]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    reader.interface.readSliceAll(&rbuf) catch |err|
        if (err != error.EndOfStream)
            return err;
    var slice: []const u8 = reader.interface.buffered();
    if (slice.len == 0)
        slice = &rbuf;

    const res = try zoto.deserialize(null, &slice, Res, .{ .header = true });
    switch (res) {
        .ok => {},
        .err => |e| {
            log(.supervised, .err, "supervisor rejected ready: {s}", .{@tagName(e)});
            return error.SupervisorRejected;
        },
    }
}
