const std = @import("std");

const proto = @import("../domain/proto.zig");
const zoto = @import("zoto");
const log = std.log.scoped(.supervised);

pub fn request(io: std.Io, environ_map: *const std.process.Environ.Map, req: proto.supervised.Req) !void {
    const sock_path = environ_map.get("WEFT_SUPERVISOR_SOCK") orelse return error.NotSupervised;
    const addr: std.Io.net.UnixAddress = try .init(sock_path);

    var stream = try addr.connect(io);
    defer stream.close(io);

    var wbuf: [128]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    try zoto.serialize(null, &writer.interface, proto.supervised.Req, req, .{ .header = true });
    try writer.interface.flush();

    var rbuf: [256]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var msg_buf: [256]u8 = undefined;
    var n_read: usize = 0;
    while (n_read < msg_buf.len) {
        const n = reader.interface.readSliceShort(msg_buf[n_read..]) catch |err|
            if (err == error.EndOfStream)
                break
            else
                return err;
        if (n == 0)
            break;
        n_read += n;
    }
    if (n_read == 0)
        return error.EndOfStream;

    var slice: []const u8 = msg_buf[0..n_read];
    const res = try zoto.deserialize(null, &slice, proto.Rm(proto.supervised.Res), .{ .header = true });
    switch (res) {
        .ok => {},
        .err => |err| {
            err.log(log, "Supervisor rejected request");
            return error.SupervisorError;
        },
    }
}
