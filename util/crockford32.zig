const std = @import("std");

pub const alphabet = "0123456789abcdefghjkmnpqrstvwxyz";

const decode_table: [128]u8 = blk: {
    var table: [128]u8 = @splat(255);
    for (alphabet, 0..) |c, idx| {
        table[c] = @intCast(idx);
        if (c >= 'a' and c <= 'z')
            table[c - 'a' + 'A'] = @intCast(idx);
    }
    break :blk table;
};

pub inline fn encodedLen(comptime T: type) usize {
    return @divCeil(@bitSizeOf(T), 5);
}

pub fn encode(comptime T: type, value: T) [encodedLen(T)]u8 {
    const len = comptime encodedLen(T);
    var buf: [len]u8 = undefined;
    var v = value;
    var i: usize = len;
    while (i > 0) {
        i -= 1;
        buf[i] = alphabet[@as(usize, @intCast(v & 0x1F))];
        v >>= 5;
    }
    return buf;
}

pub fn decode(comptime T: type, str: []const u8) !T {
    const len = comptime encodedLen(T);
    const extra_bits = comptime len * 5 - @bitSizeOf(T);
    if (str.len != len)
        return error.InvalidLength;
    var val: T = 0;
    for (str, 0..) |c, i| {
        if (c >= 128)
            return error.InvalidCharacter;
        const digit = decode_table[c];
        if (digit == 255)
            return error.InvalidCharacter;
        if (extra_bits > 0 and i == 0 and digit >= (@as(u8, 1) << @intCast(5 - extra_bits)))
            return error.Overflow;
        val = (val << 5) | @as(T, digit);
    }
    return val;
}

pub fn Id(comptime T: type, comptime R: type, comptime opts: struct {
    precision: u96 = 1000,
}) type {
    _ = @typeInfo(T).int;
    _ = @typeInfo(R).int;
    std.debug.assert(opts.precision > 0);
    const Backing = @Int(.unsigned, @bitSizeOf(T) + @bitSizeOf(R));
    return bitpack struct(Backing) {
        random: R,
        timestamp: T,
        const Int = Backing;
        const This = @This();

        pub fn now(io: std.Io) !@This() {
            return .{
                .random = r: {
                    var r: R = undefined;
                    try io.randomSecure(std.mem.asBytes(&r));
                    break :r r;
                },
                .timestamp = t: {
                    const timestamp: std.Io.Timestamp = .now(io, .real);
                    const ns: u96 = @intCast(@max(0, timestamp.nanoseconds));
                    break :t @as(T, @truncate(@divTrunc(ns, opts.precision)));
                },
            };
        }
        pub inline fn format(self: @This(), w: *std.Io.Writer) !void {
            try w.writeAll(&self.toString());
        }
        pub inline fn toString(self: @This()) [encodedLen(Int)]u8 {
            return encode(Int, @backingInt(self));
        }
        pub inline fn parse(input: []const u8) !@This() {
            return @fromBackingInt(try decode(Int, input));
        }

        pub inline fn eql(a: @This(), b: @This()) bool {
            return @backingInt(a) == @backingInt(b);
        }
        pub inline fn gt(a: @This(), b: @This()) bool {
            return @backingInt(a) > @backingInt(b);
        }
        pub inline fn lt(a: @This(), b: @This()) bool {
            return @backingInt(a) < @backingInt(b);
        }

        // pub const HashMapContext = struct {
        //     pub fn hash(_: @This(), s: This) u64 {
        //         return std.hash.Wyhash.hash(0, std.mem.asBytes(&s));
        //     }
        //     pub fn eql(_: @This(), a: This, b: This) bool {
        //         return a.eql(b);
        //     }
        // };
        // pub fn HashMap(comptime V: type) type {
        //     return std.HashMapUnmanaged(@This(), V, HashMapContext, std.hash_map.default_max_load_percentage);
        // }
    };
}
pub const CCId = Id(u96, u32, .{});
