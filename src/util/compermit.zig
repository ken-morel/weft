const std = @import("std");

const zoton = @import("zoton.zig");

pub fn Compermit(comptime T: type, comptime whitelist: type, comptime blacklist: type) type {
    const fields = switch (@typeInfo(T)) {
        .@"enum" => |e| e.field_names,
        else => @compileError("Compermit takes an enum"),
    };
    const default_false: bool = false;
    const IntT = @Int(.unsigned, fields.len);
    const BitsT = @Struct(.@"bitpack", IntT, fields, &@splat(bool), &@splat(.{ .default_value_ptr = &default_false }));

    return struct {
        pub const Literal = T;
        pub const Bits = BitsT;
        pub const Int = IntT;
        pub const none: @This() = .{ .bits = @fromBackingInt(@as(Int, 0)) };
        pub const all: @This() = .{ .bits = @fromBackingInt(~@as(Int, 0)) };

        bits: Bits = .{},

        pub fn eql(self: @This(), other: @This()) bool {
            return @backingInt(self.bits) == @backingInt(other.bits);
        }

        pub fn is_none(self: @This()) bool {
            return @backingInt(self.bits) == 0;
        }

        pub fn template(name: []const u8) ?@This() {
            return if (std.mem.eql(u8, name, "none"))
                none
            else if (std.mem.eql(u8, name, "all"))
                all
            else inline for (@typeInfo(whitelist).@"struct".decl_names) |decl| {
                if (std.mem.eql(u8, decl, name))
                    break none.with_literal(@field(whitelist, decl), true);
            } else inline for (@typeInfo(blacklist).@"struct".decl_names) |decl| {
                if (std.mem.eql(u8, decl, name))
                    break all.with_literal(@field(blacklist, decl), false);
            } else null;
        }

        pub fn from_name(name: []const u8) ?Literal {
            return inline for (fields) |field| {
                if (std.mem.eql(u8, field, name))
                    break @field(Literal, field);
            } else null;
        }

        pub fn has(self: @This(), p: Literal) bool {
            return switch (p) {
                inline else => |tag| @field(self.bits, @tagName(tag)),
            };
        }

        pub fn has_literal(self: @This(), comptime p: @EnumLiteral()) bool {
            return @field(self.bits, @tagName(@as(Literal, p)));
        }

        pub fn with(self: @This(), keys: []const Literal, val: bool) @This() {
            var r = self;
            for (keys) |d|
                switch (d) {
                    inline else => |tag| @field(r.bits, @tagName(tag)) = val,
                };
            return r;
        }

        pub fn with_literal(self: @This(), comptime keys: anytype, val: bool) @This() {
            var r = self;
            inline for (keys) |d|
                @field(r.bits, @tagName(@as(Literal, d))) = val;
            return r;
        }

        pub fn apply(self: @This(), spec: []const u8) error{InvalidPermission}!@This() {
            if (spec.len == 0)
                return error.InvalidPermission;

            var r: @This() = self;
            var pos: usize = 0;

            if (spec[0] != '+' and spec[0] != '-') {
                const end = std.mem.indexOfAnyPos(u8, spec, 0, "+-") orelse spec.len;
                const head = spec[0..end];
                r = if (template(head)) |t|
                    t
                else if (from_name(head)) |lit|
                    none.with(&.{lit}, true)
                else
                    return error.InvalidPermission;
                pos = end;
            }

            while (pos < spec.len) {
                const add = spec[pos] == '+';
                pos += 1;
                const end = std.mem.indexOfAnyPos(u8, spec, pos, "+-") orelse spec.len;
                const tok = spec[pos..end];
                if (tok.len == 0)
                    return error.InvalidPermission;
                if (template(tok)) |t|
                    r.bits = @fromBackingInt(if (add)
                        @backingInt(r.bits) | @backingInt(t.bits)
                    else
                        @backingInt(r.bits) & ~@backingInt(t.bits))
                else if (from_name(tok)) |lit|
                    r = r.with(&.{lit}, add)
                else
                    return error.InvalidPermission;
                pos = end;
            }
            return r;
        }

        pub fn parse(spec: []const u8) error{InvalidPermission}!@This() {
            return try none.apply(spec);
        }

        pub fn zoton_serialize(self: @This(), out: *std.Io.Writer, _: usize) std.Io.Writer.Error!void {
            if (self.is_none())
                try out.writeAll(".{}")
            else {
                try out.writeAll(".{ ");
                var first = true;
                inline for (fields) |field|
                    if (@field(self.bits, field)) {
                        if (!first)
                            try out.writeAll(", ");
                        try out.print(".{f}", .{std.zig.fmtId(field)});
                        first = false;
                    };
                try out.writeAll(" }");
            }
        }

        pub fn json_serialize(self: @This(), jw: *std.json.Stringify) std.Io.Writer.Error!void {
            try jw.beginArray();
            inline for (fields) |field|
                if (@field(self.bits, field))
                    try jw.write(field);
            try jw.endArray();
        }

        pub fn zoton_deserialize_leaky(
            _: std.mem.Allocator,
            ctx: zoton.Context,
            node_idx: std.zig.Zoir.Node.Index,
        ) zoton.Error!@This() {
            return switch (node_idx.get(ctx.zoir)) {
                .empty_literal => none,
                .enum_literal => |nts| lit: {
                    const name = nts.get(ctx.zoir);
                    break :lit if (template(name)) |t|
                        t
                    else if (from_name(name)) |l|
                        none.with(&.{l}, true)
                    else {
                        ctx.log_err(node_idx, "unknown permission '.{s}'", .{name});
                        break :lit error.InvalidEnum;
                    };
                },
                .array_literal => |range| res: {
                    var r = none;
                    for (0..range.len) |i| {
                        const item_idx = range.at(@intCast(i));
                        switch (item_idx.get(ctx.zoir)) {
                            .enum_literal => |nts| {
                                const name = nts.get(ctx.zoir);
                                if (from_name(name)) |l|
                                    r = r.with(&.{l}, true)
                                else if (template(name)) |t|
                                    r.bits = @fromBackingInt(@backingInt(r.bits) | @backingInt(t.bits))
                                else {
                                    ctx.log_err(item_idx, "unknown permission '.{s}'", .{name});
                                    return error.InvalidEnum;
                                }
                            },
                            else => {
                                ctx.log_err(item_idx, "expected permission enum literal", .{});
                                return error.InvalidType;
                            },
                        }
                    }
                    break :res r;
                },
                else => {
                    ctx.log_err(node_idx, "expected permission list or literal", .{});
                    return error.InvalidType;
                },
            };
        }

        pub fn format(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            if (self.is_none())
                return try writer.writeAll("none");
            inline for (@typeInfo(blacklist).@"struct".decl_names) |decl|
                if (self.eql(all.with_literal(@field(blacklist, decl), false)))
                    return try writer.writeAll(decl);
            inline for (@typeInfo(whitelist).@"struct".decl_names) |decl|
                if (self.eql(none.with_literal(@field(whitelist, decl), true)))
                    return try writer.writeAll(decl);
            var first = true;
            inline for (fields) |field|
                if (@field(self.bits, field)) {
                    if (!first)
                        try writer.writeByte('+');
                    try writer.writeAll(field);
                    first = false;
                };
        }
    };
}
