const std = @import("std");

const zoton = @import("zoton.zig");

pub fn Compermit(comptime T: type, comptime whitelist: type, comptime blacklist: type) type {
    const fields = switch (@typeInfo(T)) {
        .@"enum" => |e| e.field_names,
        else => @compileError("Compermit takes an enum"),
    };

    return bitpack struct(Int) {
        const This = @This();
        pub const Int = @Int(.unsigned, fields.len);
        pub const Literal = T;
        pub const field_names = fields;
        pub const Flags = @Struct(
            .@"bitpack",
            Int,
            fields,
            &@splat(bool),
            &@splat(.{}),
        );

        pub const none: @This() = @fromBackingInt(0);
        pub const all: @This() = @fromBackingInt(~@backingInt(none.flags));

        flags: Flags = @fromBackingInt(0),

        pub fn eql(self: @This(), other: @This()) bool {
            return @backingInt(self) == @backingInt(other);
        }

        pub fn template(name: []const u8) ?@This() {
            if (std.mem.eql(u8, name, "none"))
                return .none;
            if (std.mem.eql(u8, name, "all"))
                return .all;
            return inline for (@typeInfo(whitelist).@"struct".decl_names) |decl| {
                if (std.mem.eql(u8, decl, name))
                    break none.with_literal(@field(whitelist, decl), true);
            } else inline for (@typeInfo(blacklist).@"struct".decl_names) |decl| {
                if (std.mem.eql(u8, decl, name))
                    break all.with_literal(@field(blacklist, decl), false);
            } else null;
        }

        pub fn literal(name: []const u8) ?Literal {
            return inline for (fields) |field| {
                if (std.mem.eql(u8, field, name))
                    break @field(Literal, field);
            } else null;
        }

        pub fn has(self: @This(), p: Literal) bool {
            return switch (p) {
                inline else => |cp| @field(self.flags, @tagName(cp)),
            };
        }

        pub fn with(self: @This(), keys: []const Literal, val: bool) @This() {
            var r = self;
            for (keys) |d|
                switch (d) {
                    inline else => |cd| @field(r.flags, @tagName(cd)) = val,
                };
            return r;
        }

        pub fn with_literal(self: @This(), comptime keys: anytype, val: bool) @This() {
            var r = self;
            inline for (keys) |d|
                @field(r.flags, @tagName(@as(Literal, d))) = val;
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
                else if (literal(head)) |lit|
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
                    r.flags = @fromBackingInt(if (add)
                        @backingInt(r.flags) | @backingInt(t.flags)
                    else
                        @backingInt(r.flags) & ~@backingInt(t.flags))
                else if (literal(tok)) |lit|
                    r = r.with(&.{lit}, add)
                else
                    return error.InvalidPermission;
                pos = end;
            }
            return r;
        }

        pub fn format(self: @This(), out: *std.Io.Writer) std.Io.Writer.Error!void {
            if (self.eql(.none))
                return try out.writeAll("none");
            inline for (@typeInfo(blacklist).@"struct".decl_names) |decl|
                if (self.eql(all.with_literal(@field(blacklist, decl), false)))
                    return try out.writeAll(decl);
            inline for (@typeInfo(whitelist).@"struct".decl_names) |decl|
                if (self.eql(none.with_literal(@field(whitelist, decl), true)))
                    return try out.writeAll(decl);
            var first = true;
            inline for (fields) |field|
                if (@field(self.flags, field)) {
                    if (!first)
                        try out.writeByte('+')
                    else
                        first = false;
                    try out.writeAll(field);
                };
        }

        pub fn read_dir(io: std.Io, dir: std.Io.Dir) !@This() {
            var r: @This() = .none;
            var iter = dir.iterate();
            while (try iter.next(io)) |entry|
                if (entry.kind == .file)
                    inline for (fields) |field| {
                        if (std.mem.eql(u8, field, entry.name)) {
                            @field(r.flags, field) = true;
                            break;
                        }
                    } else return error.InvalidFlag
                else
                    return error.InvalidFileKind;
            return r;
        }
        pub fn write_dir(self: @This(), io: std.Io, dir: std.Io.Dir) !void {
            var iter = dir.iterate();
            while (try iter.next(io)) |entry| {
                if (entry.kind == .file)
                    try dir.deleteFile(io, entry.name);
            }
            inline for (fields) |field|
                if (@field(self.flags, field))
                    try dir.writeFile(io, .{ .sub_path = field, .data = "" });
        }
    };
}
