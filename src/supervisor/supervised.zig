const std = @import("std");

const log = @import("../domain/log.zig").log;
const proto = @import("../domain/proto.zig");
const zoto = @import("../util/zoto.zig");

pub fn request(io: std.Io, environ_map: *const std.process.Environ.Map, req: proto.supervised.Req) !void {
    const sock_path = environ_map.get("WEFT_SUPERVISOR_SOCK") orelse return error.NotSupervised;
    const addr: std.Io.net.UnixAddress = try .init(sock_path);

    var stream = try addr.connect(io);
    defer stream.close(io);

    var wbuf: [128]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    try zoto.serialize(&writer.interface, proto.supervised.Req, req, .{ .header = true });
    try writer.interface.flush();

    var rbuf: [256]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    reader.interface.readSliceAll(
        &rbuf,
    ) catch |err|
        if (err != error.EndOfStream)
            return err;
    var slice: []const u8 = reader.interface.buffered();
    if (slice.len == 0)
        slice = &rbuf;

    const res = try zoto.deserialize(null, &slice, proto.R(proto.supervised.Res), .{ .header = true });
    const payload = res catch |err| {
        log(.supervised, .err, "supervisor rejected {s}: {s}", .{ @tagName(req), @errorName(err) });
        return err;
    };
    switch (payload) {
        .ok => {},
    }
}
