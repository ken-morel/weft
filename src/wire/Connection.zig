const std = @import("std");

const Warp = @import("../util/Warp.zig");
const zoto = @import("../util/zoto.zig");

pub const max_packet_size = std.math.maxInt(u16);

// fn zotoOptions(comptime T: type) zoto.Options {
//     const has_hash = switch (@typeInfo(T)) {
//         .@"struct", .@"union", .@"enum", .@"opaque" => !@hasDecl(T, "zoto_no_hash"),
//         else => true,
//     };
//     return .{
//         .hash = has_hash,
//         .header = false,
//     };
// }
const zoto_options: zoto.Options = .{
    .hash = true,
    .header = true,
};

io: std.Io,
zocket: Warp.Zocket,

pub fn init(io: std.Io, zocket: Warp.Zocket) @This() {
    return .{
        .io = io,
        .zocket = zocket,
    };
}

pub fn close(self: *@This()) !void {
    return try self.zocket.close(self.io);
}

pub fn release(self: *@This()) void {
    self.zocket.release(self.io);
}

pub fn deinit(self: *@This()) void {
    self.close() catch self.release();
}

pub fn send(self: *@This(), buffer: []const u8) !void {
    if (buffer.len > max_packet_size)
        return error.MessageTooLarge
    else
        return try self.zocket.send(self.io, buffer);
}

pub fn sendObject(self: *@This(), buffer: []u8, comptime T: type, data: T) !void {
    var writer: std.Io.Writer = .fixed(buffer);
    try zoto.serialize(&writer, T, data, zoto_options);
    return try self.send(writer.buffered());
}

pub fn recv(self: *@This(), alloc: std.mem.Allocator) ![]u8 {
    const raw = (try self.zocket.recv(self.io)) orelse return error.EndOfStream;
    defer self.zocket.warp.gpa.free(raw);
    return try alloc.dupe(u8, raw);
}

pub fn recvBuf(self: *@This(), buf: []u8) ![]u8 {
    const raw = (try self.zocket.recv(self.io)) orelse return error.EndOfStream;
    defer self.zocket.warp.gpa.free(raw);
    if (raw.len > buf.len)
        return error.BufferTooSmall;
    @memcpy(buf[0..raw.len], raw);
    return buf[0..raw.len];
}

pub fn recvObject(self: *@This(), ara: std.mem.Allocator, comptime T: type) !T {
    var data: []const u8 = try self.recv(ara);
    return try zoto.deserialize(ara, &data, T, zoto_options);
}

pub fn recvObjectBuf(self: *@This(), buf: []u8, comptime T: type) !T {
    var alloc: std.heap.FixedBufferAllocator = .init(buf);
    return self.recvObject(
        alloc.allocator(),
        T,
    ) catch |err| return if (err == error.OutOfMemory)
        error.BufferTooSmall
    else
        err;
}
