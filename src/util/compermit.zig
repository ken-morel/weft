const std = @import("std");

pub fn Compermit(comptime T: type, comptime I: type, comptime whitelist: type, comptime blacklist: type) type {
    const fields = switch (@typeInfo(T)) {
        .@"enum" => |e| e.field_names,
        else => @compileError("Compermit takes an emum"),
    };
    if (@typeInfo(I).int.bits < fields.len)
        @compileError(std.fmt.comptimePrint("Backing Int needs to be at least u{d}", .{fields.len}));

    return bitpack struct(I) {
        pub const none: @This() = @fromBackingInt(0);
        pub const all: @This() = @fromBackingInt(~@backingInt(none));
        pub const Literal = T;
        pub const Int = I;

        inner: [fields.len]bool,

        pub fn idx(t: anytype) usize {
            return inline for (fields, 0..) |field, i| {
                if (std.mem.eql(u8, field, @tagName(t)))
                    break i;
            } else unreachable;
        }
        pub fn literal(comptime t: @EnumLiteral()) Literal {
            return @as(Literal, t);
        }

        pub fn template(name: []const u8) ?@This() {
            return inline for (@typeInfo(whitelist).@"struct".decl_names) |decl| {
                if (std.mem.eql(u8, decl, name))
                    break none.with_literal(@field(whitelist, decl));
            } else inline for (@typeInfo(blacklist).@"struct".decl_names) |decl| {
                if (std.mem.eql(u8, decl, name))
                    break all.without_literal(@field(blacklist, decl));
            } else null;
        }
        pub fn has(self: @This(), p: Literal) bool {
            return self.inner[idx(p)];
        }

        pub fn with(self: @This(), keys: []const Literal, val: bool) @This() {
            var r = self;
            for (keys) |d|
                r.inner[idx(d)] = val;
            return r;
        }

        pub fn has_literal(self: @This(), comptime p: @EnumLiteral()) bool {
            return self.inner[idx(literal(p))];
        }
        pub fn with_literal(self: @This(), comptime keys: []const @EnumLiteral(), val: bool) @This() {
            var r = self;
            for (keys) |d|
                r.inner[idx(literal(d))] = val;
            return r;
        }
    };
}
