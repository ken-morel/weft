const domain = @import("../domain/domain.zig");

base: u128,
counter: u64,

pub fn init(base: u128) @This() {
    return .{
        .base = base,
        .counter = 0,
    };
}
pub fn zero() @This() {
    return .{
        .base = 0,
        .counter = 0,
    };
}

pub fn random(io: std.Io) !@This() {
    var seed: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
    try domain.randomSecure(io, &seed);
    var chacha = std.Random.DefaultCsprng.init(seed);
    const base = chacha.random().int(u128);
    return init(base);
}
pub fn inc(self: *@This()) !void {
    if (self.counter == std.math.maxInt(u64))
        return error.NonceExhausted;
    self.counter += 1;
}
pub fn dec(self: *@This()) void {
    self.counter -= 1;
}

pub fn write(self: @This(), out: *std.Io.Writer) !void {
    try out.writeInt(u128, self.base, .little);
    try out.writeInt(u64, self.counter, .little);
}
pub fn read(in: *std.Io.Reader) !@This() {
    var buff: [24]u8 = undefined;
    try in.readSliceAll(&buff);

    return fromBytes(&buff);
}
pub fn toBytes(self: @This()) [24]u8 {
    var n: [24]u8 = undefined;
    std.mem.writeInt(u128, n[0..16], self.base, .little);
    std.mem.writeInt(u64, n[16..], self.counter, .little);
    return n;
}
pub fn fromBytes(bytes: []const u8) !@This() {
    if (bytes.len != 24)
        return error.InvalidSize;
    const counter = std.mem.readVarInt(u64, bytes[16..], .little);
    if (counter != 0)
        return error.InvalidNonce;
    return .{
        .base = std.mem.readVarInt(u128, bytes[0..16], .little),
        .counter = counter,
    };
}

const std = @import("std");
