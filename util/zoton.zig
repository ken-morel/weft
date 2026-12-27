const std = @import("std");
const zoto = @import("zoto");

const log = std.log.scoped(.zoton);

pub const Error = std.mem.Allocator.Error || error{
    ParseZoton,
    InvalidType,
    InvalidInt,
    InvalidEnum,
    InvalidError,
    InvalidUnion,
    MissingField,
    UnknownField,
    LengthMismatch,
    UnsupportedAnyerror,
};

pub const Context = struct {
    ast: *const std.zig.Ast,
    zoir: *const std.zig.Zoir,

    pub fn logErr(self: @This(), node_idx: std.zig.Zoir.Node.Index, comptime fmt: []const u8, args: anytype) void {
        const tok = self.ast.firstToken(node_idx.getAstNode(self.zoir));
        const loc = self.ast.tokenLocation(0, tok);
        log.err("{d}:{d}: " ++ fmt, .{ loc.line + 1, loc.column + 1 } ++ args);
    }

    pub fn parseLeaky(
        self: @This(),
        ara: std.mem.Allocator,
        node_idx: std.zig.Zoir.Node.Index,
        comptime T: type,
    ) Error!T {
        return try fromZoirLeaky(ara, self, node_idx, T);
    }
};

pub fn Map(comptime V: type) type {
    return struct {
        pub const Entry = struct { []const u8, V };
        pub const empty: @This() = .{};

        items: []const Entry = &.{},

        pub fn init() @This() {
            return .empty;
        }

        pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
            gpa.free(self.items);
            self.* = undefined;
        }

        pub fn indexOf(self: @This(), key: []const u8) ?usize {
            return for (self.items, 0..) |entry, i| {
                if (std.mem.eql(u8, entry.@"0", key))
                    break i;
            } else null;
        }

        pub fn contains(self: @This(), key: []const u8) bool {
            return self.indexOf(key) != null;
        }

        pub fn get(self: @This(), key: []const u8) ?V {
            return if (self.indexOf(key)) |i|
                self.items[i].@"1"
            else
                null;
        }

        pub fn getPtr(self: @This(), key: []const u8) ?*const V {
            return if (self.indexOf(key)) |i|
                &self.items[i].@"1"
            else
                null;
        }

        pub fn getOrDefault(self: @This(), key: []const u8, default: V) V {
            return self.get(key) orelse default;
        }

        pub fn set(self: *@This(), gpa: std.mem.Allocator, key: []const u8, value: V) std.mem.Allocator.Error!void {
            if (self.indexOf(key)) |idx| {
                const next = try gpa.dupe(Entry, self.items);
                next[idx].@"1" = value;
                gpa.free(self.items);
                self.items = next;
            } else {
                const next = try gpa.alloc(Entry, self.items.len + 1);
                @memcpy(next[0..self.items.len], self.items);
                next[self.items.len] = .{ key, value };
                gpa.free(self.items);
                self.items = next;
            }
        }

        pub fn remove(self: *@This(), gpa: std.mem.Allocator, key: []const u8) std.mem.Allocator.Error!?Entry {
            const idx = self.indexOf(key) orelse return null;
            const removed = self.items[idx];
            if (self.items.len == 1) {
                gpa.free(self.items);
                self.items = &.{};
            } else {
                const next = try gpa.alloc(Entry, self.items.len - 1);
                @memcpy(next[0..idx], self.items[0..idx]);
                @memcpy(next[idx..], self.items[idx + 1 ..]);
                gpa.free(self.items);
                self.items = next;
            }
            return removed;
        }

        pub fn clone(self: @This(), gpa: std.mem.Allocator) std.mem.Allocator.Error!@This() {
            return if (self.items.len == 0)
                .empty
            else
                .{ .items = try gpa.dupe(Entry, self.items) };
        }

        pub fn _zotonSerialize(self: @This(), gpa: ?std.mem.Allocator, out: *std.Io.Writer, depth: usize) SerializeError(V)!void {
            if (self.items.len == 0)
                try out.writeAll(".{}")
            else {
                try out.writeAll(".{\n");
                for (self.items) |entry| {
                    try indent(out, depth + 1);
                    try out.print(".{f} = ", .{std.zig.fmtId(entry.@"0")});
                    try serializeValue(V, gpa, entry.@"1", out, depth + 1);
                    try out.writeAll(",\n");
                }
                try indent(out, depth);
                try out.writeAll("}");
            }
        }

        pub fn _jsonSerialize(self: @This(), gpa: ?std.mem.Allocator, jw: *std.json.Stringify) JsonSerializeError(V)!void {
            try jw.beginObject();
            for (self.items) |entry| {
                try jw.objectField(entry.@"0");
                try writeJsonValue(gpa, jw, V, entry.@"1");
            }
            try jw.endObject();
        }

        pub fn _zotonDeserializeLeaky(
            ara: std.mem.Allocator,
            ctx: Context,
            node_idx: std.zig.Zoir.Node.Index,
        ) Error!@This() {
            return switch (node_idx.get(ctx.zoir)) {
                .empty_literal => .{},
                .struct_literal => |sl| map: {
                    const entries = try ara.alloc(Entry, sl.names.len);
                    for (sl.names, 0..) |nts, i|
                        entries[i] = .{
                            try ara.dupe(u8, nts.get(ctx.zoir)),
                            if (comptime @typeInfo(V) == .error_set)
                                (try errorSetFromZoir(ctx, sl.vals.at(@intCast(i)), V)).err
                            else
                                try ctx.parseLeaky(ara, sl.vals.at(@intCast(i)), V),
                        };
                    break :map .{ .items = entries };
                },
                else => |node| {
                    ctx.logErr(node_idx, "expected map struct literal for {s}, found {s}", .{ @typeName(@This()), @tagName(node) });
                    return error.InvalidType;
                },
            };
        }
    };
}

pub fn NamedMap(comptime key_field: @EnumLiteral(), comptime V: type) type {
    const key_name = @tagName(key_field);
    const info = @typeInfo(V);
    if (info != .@"struct" or info.@"struct".is_tuple)
        @compileError("zoton.NamedMap requires a non-tuple struct type, got " ++ @typeName(V));
    if (!@hasField(V, key_name))
        @compileError("zoton.NamedMap key field '" ++ key_name ++ "' does not exist on " ++ @typeName(V));
    if (@FieldType(V, key_name) != []const u8)
        @compileError("zoton.NamedMap key field '" ++ key_name ++ "' on " ++ @typeName(V) ++ " must be []const u8");

    return struct {
        items: []const V = &.{},

        pub fn get(self: @This(), key: []const u8) ?*const V {
            return for (self.items) |*item| {
                if (std.mem.eql(u8, @field(item.*, key_name), key))
                    break item;
            } else null;
        }

        pub fn _zotonSerialize(self: @This(), gpa: ?std.mem.Allocator, out: *std.Io.Writer, depth: usize) SerializeError(V)!void {
            if (self.items.len == 0)
                try out.writeAll(".{}")
            else {
                try out.writeAll(".{\n");
                for (self.items) |item| {
                    try indent(out, depth + 1);
                    try out.print(".{f} = ", .{std.zig.fmtId(@field(item, key_name))});
                    try serializeStruct(V, gpa, item, out, depth + 1, key_name);
                    try out.writeAll(",\n");
                }
                try indent(out, depth);
                try out.writeAll("}");
            }
        }

        pub fn _jsonSerialize(self: @This(), gpa: ?std.mem.Allocator, jw: *std.json.Stringify) JsonSerializeError(V)!void {
            try jw.beginObject();
            for (self.items) |item| {
                try jw.objectField(@field(item, key_name));
                try writeJsonStruct(gpa, jw, V, item, key_name);
            }
            try jw.endObject();
        }

        pub fn _zotonDeserializeLeaky(
            ara: std.mem.Allocator,
            ctx: Context,
            node_idx: std.zig.Zoir.Node.Index,
        ) Error!@This() {
            return switch (node_idx.get(ctx.zoir)) {
                .empty_literal => .{},
                .struct_literal => |sl| map: {
                    const entries = try ara.alloc(V, sl.names.len);
                    for (sl.names, 0..) |nts, i| {
                        const key = try ara.dupe(u8, nts.get(ctx.zoir));
                        entries[i] = try parseStructLeaky(ara, ctx, sl.vals.at(@intCast(i)), V, key_name, key);
                    }
                    break :map .{ .items = entries };
                },
                else => |node| {
                    ctx.logErr(node_idx, "expected map struct literal for {s}, found {s}", .{ @typeName(@This()), @tagName(node) });
                    return error.InvalidType;
                },
            };
        }
    };
}

pub fn SerializeError(comptime T: type) type {
    return std.Io.Writer.Error || zoto.CustomErrorSet(T, "zotoFrom", "_zotonSerialize");
}

pub fn JsonSerializeError(comptime T: type) type {
    return std.Io.Writer.Error || zoto.CustomErrorSet(T, "zotoFrom", "_jsonSerialize");
}

fn isHiddenField(comptime name: []const u8) bool {
    return std.mem.startsWith(u8, name, "__");
}

pub fn indent(out: *std.Io.Writer, depth: usize) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < depth) : (i += 1)
        try out.writeAll("  ");
}

fn isMultilineString(val: []const u8) bool {
    if (std.mem.indexOfScalar(u8, val, '\n') == null)
        return false;
    if (!std.unicode.utf8ValidateSlice(val))
        return false;
    return for (val) |c| {
        if ((c < 0x20 and c != '\n' and c != '\t') or c == 0x7f)
            break false;
    } else true;
}

fn writeString(val: []const u8, out: *std.Io.Writer, depth: usize) std.Io.Writer.Error!void {
    if (isMultilineString(val)) {
        var lines = std.mem.splitScalar(u8, val, '\n');
        try out.writeByte('\n');
        while (lines.next()) |line| {
            try indent(out, depth + 1);
            try out.print("\\\\{s}\n", .{line});
        }
        try indent(out, depth);
    } else try out.print("\"{f}\"", .{std.zig.fmtString(val)});
}

fn isAmbiguousErrorUnionPayload(comptime P: type) bool {
    return switch (@typeInfo(P)) {
        .@"enum", .error_set, .error_union, .@"union" => true,
        .@"struct" => |s| blk: {
            if (s.is_tuple)
                break :blk false;
            var visible_count: usize = 0;
            var only_name: []const u8 = "";
            for (s.field_names) |f_name| {
                if (isHiddenField(f_name))
                    continue;
                visible_count += 1;
                only_name = f_name;
            }
            break :blk visible_count == 1 and (std.mem.eql(u8, only_name, "ok") or std.mem.eql(u8, only_name, "err"));
        },
        else => false,
    };
}

pub fn serialize(gpa: ?std.mem.Allocator, out: *std.Io.Writer, comptime T: type, val: T) SerializeError(T)!void {
    try serializeValue(T, gpa, val, out, 0);
}

pub fn serializeJson(gpa: ?std.mem.Allocator, out: *std.Io.Writer, comptime T: type, val: T) JsonSerializeError(T)!void {
    var jw: std.json.Stringify = .{ .writer = out };
    try writeJsonValue(gpa, &jw, T, val);
}

fn writeJsonStruct(
    gpa: ?std.mem.Allocator,
    jw: *std.json.Stringify,
    comptime T: type,
    val: T,
    comptime omit_field: ?[]const u8,
) JsonSerializeError(T)!void {
    const s = @typeInfo(T).@"struct";
    try jw.beginObject();
    inline for (s.field_names, s.field_types) |f_name, f_type| {
        const skip = comptime f_type == void or isHiddenField(f_name) or
            (if (omit_field) |omit| std.mem.eql(u8, f_name, omit) else false);
        if (!skip) {
            try jw.objectField(f_name);
            try writeJsonValue(gpa, jw, f_type, @field(val, f_name));
        }
    }
    try jw.endObject();
}

fn writeJsonValue(gpa: ?std.mem.Allocator, jw: *std.json.Stringify, comptime T: type, val: T) JsonSerializeError(T)!void {
    if (comptime zoto.hasRepr(T)) {
        var arena: ?std.heap.ArenaAllocator = if (gpa) |g|
            .init(g)
        else
            null;
        defer if (arena) |a|
            a.deinit();

        const repr = try zoto.zotoFrom(T)(if (arena) |*a|
            a.allocator()
        else
            null, val);
        return try writeJsonValue(gpa, jw, T.Zoto, repr);
    } else if (comptime zoto.hasDecl(T, "_jsonSerialize"))
        return try val._jsonSerialize(gpa, jw);

    switch (@typeInfo(T)) {
        .void => {
            try jw.beginObject();
            try jw.endObject();
        },
        .bool, .int, .@"enum", .error_set => try jw.write(val),
        .float => if (std.math.isNan(val) or std.math.isInf(val))
            try jw.write(null)
        else
            try jw.write(val),
        .error_union => |eu| {
            try jw.beginObject();
            if (val) |payload| {
                try jw.objectField("ok");
                try writeJsonValue(gpa, jw, eu.payload, payload);
            } else |err| {
                try jw.objectField("err");
                try jw.write(@errorName(err));
            }
            try jw.endObject();
        },
        .optional => |o| if (val) |payload|
            try writeJsonValue(gpa, jw, o.child, payload)
        else
            try jw.write(null),
        .pointer => |p| switch (p.size) {
            .slice => if (p.child == u8)
                try jw.write(val)
            else {
                try jw.beginArray();
                for (val) |item|
                    try writeJsonValue(gpa, jw, p.child, item);
                try jw.endArray();
            },
            .one => try writeJsonValue(gpa, jw, p.child, val.*),
            else => @compileError("Unsupported pointer size for json: " ++ @typeName(T)),
        },
        .array => |a| if (a.child == u8)
            try jw.write(@as([]const u8, &val))
        else {
            try jw.beginArray();
            for (val) |item|
                try writeJsonValue(gpa, jw, a.child, item);
            try jw.endArray();
        },
        .@"struct" => |s| if (s.is_tuple) {
            try jw.beginArray();
            inline for (s.field_names, s.field_types) |f_name, f_type|
                try writeJsonValue(gpa, jw, f_type, @field(val, f_name));
            try jw.endArray();
        } else try writeJsonStruct(gpa, jw, T, val, null),
        .@"union" => |u| {
            if (u.tag_type == null)
                @compileError("Union must be tagged for json: " ++ @typeName(T));
            switch (val) {
                inline else => |payload, tag| if (@TypeOf(payload) == void)
                    try jw.write(@tagName(tag))
                else {
                    try jw.beginObject();
                    try jw.objectField(@tagName(tag));
                    try writeJsonValue(gpa, jw, @TypeOf(payload), payload);
                    try jw.endObject();
                },
            }
        },
        else => @compileError("Unsupported type for json serialization: " ++ @typeName(T)),
    }
}

fn serializeStruct(
    comptime T: type,
    gpa: ?std.mem.Allocator,
    val: T,
    out: *std.Io.Writer,
    depth: usize,
    comptime omit_field: ?[]const u8,
) SerializeError(T)!void {
    const s = @typeInfo(T).@"struct";
    const visible_count = comptime count: {
        var n: usize = 0;
        for (s.field_names) |f_name| {
            if (isHiddenField(f_name))
                continue;
            if (omit_field) |omit|
                if (std.mem.eql(u8, f_name, omit))
                    continue;
            n += 1;
        }
        break :count n;
    };

    if (visible_count == 0)
        try out.writeAll(".{}")
    else {
        try out.writeAll(".{\n");
        inline for (s.field_names, s.field_types) |f_name, f_type| {
            const skip = comptime isHiddenField(f_name) or
                (if (omit_field) |omit| std.mem.eql(u8, f_name, omit) else false);
            if (!skip) {
                try indent(out, depth + 1);
                try out.print(".{f} = ", .{std.zig.fmtId(f_name)});
                try serializeValue(f_type, gpa, @field(val, f_name), out, depth + 1);
                try out.writeAll(",\n");
            }
        }
        try indent(out, depth);
        try out.writeAll("}");
    }
}

pub fn serializeValue(comptime T: type, gpa: ?std.mem.Allocator, val: T, out: *std.Io.Writer, depth: usize) SerializeError(T)!void {
    if (comptime zoto.hasRepr(T)) {
        var arena: ?std.heap.ArenaAllocator = if (gpa) |g|
            .init(g)
        else
            null;
        defer if (arena) |*a|
            a.deinit();
        const repr = try zoto.zotoFrom(T)(if (arena) |*a|
            a.allocator()
        else
            null, val);
        return try serializeValue(T.Zoto, gpa, repr, out, depth);
    }
    if (comptime zoto.hasDecl(T, "_zotonSerialize"))
        return try val._zotonSerialize(gpa, out, depth);

    switch (@typeInfo(T)) {
        .void => try out.writeAll(".{}"),
        .bool => try out.print("{}", .{val}),
        .int => try out.print("{d}", .{val}),
        .float => if (std.math.isNan(val))
            try out.writeAll("nan")
        else if (std.math.isPositiveInf(val))
            try out.writeAll("inf")
        else if (std.math.isNegativeInf(val))
            try out.writeAll("-inf")
        else
            try out.print("{d}", .{val}),
        .@"enum" => try out.print(".{f}", .{std.zig.fmtId(@tagName(val))}),
        .error_set => try out.print(".{f}", .{std.zig.fmtId(@errorName(val))}),
        .error_union => |eu| if (comptime isAmbiguousErrorUnionPayload(eu.payload)) {
            if (val) |payload| {
                try out.writeAll(".{ .ok = ");
                try serializeValue(eu.payload, gpa, payload, out, depth);
                try out.writeAll(" }");
            } else |err| try out.print(".{{ .err = .{f} }}", .{std.zig.fmtId(@errorName(err))});
        } else if (val) |payload|
            try serializeValue(eu.payload, gpa, payload, out, depth)
        else |err|
            try out.print(".{f}", .{std.zig.fmtId(@errorName(err))}),
        .optional => if (val) |payload|
            try serializeValue(@TypeOf(payload), gpa, payload, out, depth)
        else
            try out.writeAll("null"),
        .pointer => |p| switch (p.size) {
            .slice => if (p.child == u8)
                try writeString(val, out, depth)
            else if (val.len == 0)
                try out.writeAll(".{}")
            else if (val.len == 1) {
                try out.writeAll(".{ ");
                try serializeValue(p.child, gpa, val[0], out, depth + 1);
                try out.writeAll(" }");
            } else {
                try out.writeAll(".{\n");
                for (val) |item| {
                    try indent(out, depth + 1);
                    try serializeValue(p.child, gpa, item, out, depth + 1);
                    try out.writeAll(",\n");
                }
                try indent(out, depth);
                try out.writeAll("}");
            },
            .one => try serializeValue(p.child, gpa, val.*, out, depth),
            else => @compileError("Unsupported pointer size for zoton: " ++ @typeName(T)),
        },
        .array => |a| if (a.child == u8)
            try out.print("\"{f}\"", .{std.zig.fmtString(&val)})
        else if (val.len == 0)
            try out.writeAll(".{}")
        else if (val.len == 1) {
            try out.writeAll(".{ ");
            try serializeValue(a.child, gpa, val[0], out, depth + 1);
            try out.writeAll(" }");
        } else {
            try out.writeAll(".{\n");
            for (val) |item| {
                try indent(out, depth + 1);
                try serializeValue(a.child, gpa, item, out, depth + 1);
                try out.writeAll(",\n");
            }
            try indent(out, depth);
            try out.writeAll("}");
        },
        .@"struct" => |s| if (s.is_tuple) {
            if (s.field_names.len == 0)
                try out.writeAll(".{}")
            else {
                try out.writeAll(".{\n");
                inline for (s.field_names, s.field_types) |f_name, f_type| {
                    try indent(out, depth + 1);
                    try serializeValue(f_type, gpa, @field(val, f_name), out, depth + 1);
                    try out.writeAll(",\n");
                }
                try indent(out, depth);
                try out.writeAll("}");
            }
        } else try serializeStruct(T, gpa, val, out, depth, null),
        .@"union" => |u| {
            if (u.tag_type == null)
                @compileError("Union must be tagged for zoton: " ++ @typeName(T));
            switch (val) {
                inline else => |payload, tag| if (@TypeOf(payload) == void)
                    try out.print(".{f}", .{std.zig.fmtId(@tagName(tag))})
                else {
                    try out.print(".{{ .{f} = ", .{std.zig.fmtId(@tagName(tag))});
                    try serializeValue(@TypeOf(payload), gpa, payload, out, depth);
                    try out.writeAll(" }");
                },
            }
        },
        else => @compileError("Unsupported type for zoton serialization: " ++ @typeName(T)),
    }
}

pub fn deserializeLeaky(
    gpa: std.mem.Allocator,
    ara: std.mem.Allocator,
    source: [:0]const u8,
    comptime T: type,
) Error!T {
    var ast = try std.zig.Ast.parse(gpa, source, .{ .mode = .zon });
    defer ast.deinit(gpa);

    var zoir = try std.zig.ZonGen.generate(gpa, ast, .{});
    defer zoir.deinit(gpa);

    if (zoir.hasCompileErrors()) {
        for (zoir.compile_errors) |err| {
            const msg = err.msg.get(&zoir);
            if (err.token.unwrap()) |tok| {
                const loc = ast.tokenLocation(0, tok);
                log.err("{d}:{d}: {s}", .{ loc.line + 1, loc.column + 1, msg });
            } else log.err("{s}", .{msg});
        }
        return error.ParseZoton;
    }

    return try fromZoirLeaky(ara, .{ .ast = &ast, .zoir = &zoir }, .root, T);
}

fn errorSetFromZoir(ctx: Context, node_idx: std.zig.Zoir.Node.Index, comptime E: type) Error!struct { err: E } {
    const fields = @typeInfo(E).error_set.error_names orelse {
        ctx.logErr(node_idx, "cannot deserialize open error set 'anyerror'", .{});
        return error.UnsupportedAnyerror;
    };
    return switch (node_idx.get(ctx.zoir)) {
        .enum_literal => |nts| blk: {
            const name = nts.get(ctx.zoir);
            break :blk inline for (fields) |f| {
                if (std.mem.eql(u8, name, f))
                    break .{ .err = @field(E, f) };
            } else {
                ctx.logErr(node_idx, "unknown error '.{s}' for {s}", .{ name, @typeName(E) });
                break :blk error.InvalidError;
            };
        },
        else => |node| {
            ctx.logErr(node_idx, "expected error literal for {s}, found {s}", .{ @typeName(E), @tagName(node) });
            return error.InvalidType;
        },
    };
}

fn parseStructLeaky(
    ara: std.mem.Allocator,
    ctx: Context,
    node_idx: std.zig.Zoir.Node.Index,
    comptime T: type,
    comptime inject_field: ?[]const u8,
    inject_val: ?[]const u8,
) Error!T {
    const s = @typeInfo(T).@"struct";
    const zoir = ctx.zoir;
    const node = node_idx.get(zoir);

    inline for (s.field_names, s.field_types, s.field_attrs) |f_name, f_type, f_attr| {
        if (comptime isHiddenField(f_name)) {
            if (comptime f_attr.defaultValue(f_type) == null)
                @compileError("zoton: '__'-prefixed field '" ++ f_name ++ "' in " ++ @typeName(T) ++ " must have a default value");
        }
    }

    return switch (node) {
        .empty_literal => res: {
            var res: T = undefined;
            inline for (s.field_names, s.field_types, s.field_attrs) |f_name, f_type, f_attr| {
                const is_injected = comptime if (inject_field) |inj| std.mem.eql(u8, f_name, inj) else false;
                if (is_injected)
                    @field(res, f_name) = inject_val orelse unreachable
                else if (comptime isHiddenField(f_name))
                    @field(res, f_name) = comptime f_attr.defaultValue(f_type) orelse unreachable
                else
                    @field(res, f_name) = f_attr.defaultValue(f_type) orelse {
                        ctx.logErr(node_idx, "missing required field '.{s}' in {s}", .{ f_name, @typeName(T) });
                        return error.MissingField;
                    };
            }
            break :res res;
        },
        .struct_literal => |sl| res: {
            for (sl.names, 0..) |nts, i| {
                const name = nts.get(zoir);
                const known = inline for (s.field_names) |f_name| {
                    const forbidden = comptime isHiddenField(f_name) or
                        (if (inject_field) |inj| std.mem.eql(u8, f_name, inj) else false);
                    if (!forbidden and std.mem.eql(u8, name, f_name))
                        break true;
                } else false;
                if (!known) {
                    ctx.logErr(sl.vals.at(@intCast(i)), "unknown field '.{s}' in {s}", .{ name, @typeName(T) });
                    return error.UnknownField;
                }
            }
            var res: T = undefined;
            inline for (s.field_names, s.field_types, s.field_attrs) |f_name, f_type, f_attr| {
                const is_injected = comptime if (inject_field) |inj| std.mem.eql(u8, f_name, inj) else false;
                if (is_injected)
                    @field(res, f_name) = inject_val orelse unreachable
                else if (comptime isHiddenField(f_name))
                    @field(res, f_name) = comptime f_attr.defaultValue(f_type) orelse unreachable
                else {
                    const found_idx: ?u32 = idx: for (sl.names, 0..) |nts, i| {
                        if (std.mem.eql(u8, nts.get(zoir), f_name))
                            break :idx @intCast(i);
                    } else null;
                    @field(res, f_name) = if (found_idx) |i|
                        if (comptime @typeInfo(f_type) == .error_set)
                            (try errorSetFromZoir(ctx, sl.vals.at(i), f_type)).err
                        else
                            try fromZoirLeaky(ara, ctx, sl.vals.at(i), f_type)
                    else
                        f_attr.defaultValue(f_type) orelse {
                            ctx.logErr(node_idx, "missing required field '.{s}' in {s}", .{ f_name, @typeName(T) });
                            return error.MissingField;
                        };
                }
            }
            break :res res;
        },
        else => {
            ctx.logErr(node_idx, "expected struct {s}, found {s}", .{ @typeName(T), @tagName(node) });
            return error.InvalidType;
        },
    };
}

fn fromZoirLeaky(
    ara: std.mem.Allocator,
    ctx: Context,
    node_idx: std.zig.Zoir.Node.Index,
    comptime T: type,
) Error!T {
    if (comptime zoto.hasDecl(T, "Zoto")) {
        const repr = try fromZoirLeaky(ara, ctx, node_idx, T.Zoto);
        const res = T.zotoTo(ara, repr);
        return if (comptime @typeInfo(@TypeOf(res)) == .error_union)
            res catch |err| {
                if (err == error.OutOfMemory)
                    return error.OutOfMemory;
                ctx.logErr(node_idx, "invalid {s}: {any}", .{ @typeName(T), err });
                return error.InvalidType;
            }
        else
            res;
    }
    if (comptime zoto.hasDecl(T, "_zotonDeserializeLeaky"))
        return try T._zotonDeserializeLeaky(ara, ctx, node_idx);

    const zoir = ctx.zoir;
    const node = node_idx.get(zoir);
    return switch (@typeInfo(T)) {
        .void => switch (node) {
            .empty_literal => {},
            else => {
                ctx.logErr(node_idx, "expected void (.{{}}), found {s}", .{@tagName(node)});
                return error.InvalidType;
            },
        },
        .bool => switch (node) {
            .true => true,
            .false => false,
            else => {
                ctx.logErr(node_idx, "expected bool, found {s}", .{@tagName(node)});
                return error.InvalidType;
            },
        },
        .int => switch (node) {
            .int_literal => |lit| switch (lit) {
                .small => |v| std.math.cast(T, v) orelse {
                    ctx.logErr(node_idx, "integer {d} out of range for {s}", .{ v, @typeName(T) });
                    return error.InvalidInt;
                },
                .big => |b| b.toInt(T) catch {
                    ctx.logErr(node_idx, "integer out of range for {s}", .{@typeName(T)});
                    return error.InvalidInt;
                },
            },
            .char_literal => |c| std.math.cast(T, c) orelse {
                ctx.logErr(node_idx, "char literal out of range for {s}", .{@typeName(T)});
                return error.InvalidInt;
            },
            else => {
                ctx.logErr(node_idx, "expected {s}, found {s}", .{ @typeName(T), @tagName(node) });
                return error.InvalidType;
            },
        },
        .float => switch (node) {
            .float_literal => |f| @floatCast(f),
            .int_literal => |lit| switch (lit) {
                .small => |v| @floatFromInt(v),
                .big => |b| b.toFloat(T, .nearest_even)[0],
            },
            .pos_inf => std.math.inf(T),
            .neg_inf => -std.math.inf(T),
            .nan => std.math.nan(T),
            else => {
                ctx.logErr(node_idx, "expected {s}, found {s}", .{ @typeName(T), @tagName(node) });
                return error.InvalidType;
            },
        },
        .@"enum" => |e| switch (node) {
            .enum_literal => |nts| blk: {
                const name = nts.get(zoir);
                break :blk inline for (e.field_names) |f| {
                    if (std.mem.eql(u8, name, f))
                        break @field(T, f);
                } else {
                    ctx.logErr(node_idx, "unknown enum tag '.{s}' for {s}", .{ name, @typeName(T) });
                    break :blk error.InvalidEnum;
                };
            },
            else => {
                ctx.logErr(node_idx, "expected enum literal for {s}, found {s}", .{ @typeName(T), @tagName(node) });
                return error.InvalidType;
            },
        },
        .error_union => |eu| switch (node) {
            .struct_literal => |sl| if (sl.names.len == 1 and std.mem.eql(u8, sl.names[0].get(zoir), "err"))
                @as(T, (try errorSetFromZoir(ctx, sl.vals.at(0), eu.error_set)).err)
            else if (sl.names.len == 1 and std.mem.eql(u8, sl.names[0].get(zoir), "ok"))
                @as(T, try fromZoirLeaky(ara, ctx, sl.vals.at(0), eu.payload))
            else
                @as(T, try fromZoirLeaky(ara, ctx, node_idx, eu.payload)),
            .enum_literal => if (comptime !isAmbiguousErrorUnionPayload(eu.payload))
                @as(T, (try errorSetFromZoir(ctx, node_idx, eu.error_set)).err)
            else {
                ctx.logErr(node_idx, "ambiguous enum literal for {s}; use .{{ .ok = ... }} or .{{ .err = ... }}", .{@typeName(T)});
                return error.InvalidType;
            },
            else => @as(T, try fromZoirLeaky(ara, ctx, node_idx, eu.payload)),
        },
        .optional => |o| switch (node) {
            .null => null,
            else => if (comptime @typeInfo(o.child) == .error_set)
                @as(T, (try errorSetFromZoir(ctx, node_idx, o.child)).err)
            else
                try fromZoirLeaky(ara, ctx, node_idx, o.child),
        },
        .pointer => |p| switch (p.size) {
            .slice => switch (node) {
                .string_literal => |s| if (p.child == u8)
                    try ara.dupe(u8, s)
                else {
                    ctx.logErr(node_idx, "expected slice {s}, found string_literal", .{@typeName(T)});
                    return error.InvalidType;
                },
                .empty_literal => if (p.attrs.@"const")
                    &.{}
                else
                    try ara.alloc(p.child, 0),
                .array_literal => |range| slice: {
                    const out = try ara.alloc(p.child, range.len);
                    for (0..range.len) |i|
                        out[i] = if (comptime @typeInfo(p.child) == .error_set)
                            (try errorSetFromZoir(ctx, range.at(@intCast(i)), p.child)).err
                        else
                            try fromZoirLeaky(ara, ctx, range.at(@intCast(i)), p.child);
                    break :slice out;
                },
                else => {
                    ctx.logErr(node_idx, "expected slice {s}, found {s}", .{ @typeName(T), @tagName(node) });
                    return error.InvalidType;
                },
            },
            .one => ptr: {
                const ptr = try ara.create(p.child);
                ptr.* = if (comptime @typeInfo(p.child) == .error_set)
                    (try errorSetFromZoir(ctx, node_idx, p.child)).err
                else
                    try fromZoirLeaky(ara, ctx, node_idx, p.child);
                break :ptr ptr;
            },
            else => @compileError("Unsupported pointer size for zoton: " ++ @typeName(T)),
        },
        .array => |a| switch (node) {
            .string_literal => |s| if (a.child == u8) arr: {
                if (s.len != a.len) {
                    ctx.logErr(node_idx, "expected string length {d} for {s}, found {d}", .{ a.len, @typeName(T), s.len });
                    return error.LengthMismatch;
                }
                var arr: T = undefined;
                @memcpy(&arr, s);
                break :arr arr;
            } else {
                ctx.logErr(node_idx, "expected array {s}, found string_literal", .{@typeName(T)});
                return error.InvalidType;
            },
            .empty_literal => if (a.len == 0)
                .{}
            else {
                ctx.logErr(node_idx, "expected array length {d} for {s}, found 0", .{ a.len, @typeName(T) });
                return error.LengthMismatch;
            },
            .array_literal => |range| arr: {
                if (range.len != a.len) {
                    ctx.logErr(node_idx, "expected array length {d} for {s}, found {d}", .{ a.len, @typeName(T), range.len });
                    return error.LengthMismatch;
                }
                var arr: T = undefined;
                for (0..a.len) |i|
                    arr[i] = if (comptime @typeInfo(a.child) == .error_set)
                        (try errorSetFromZoir(ctx, range.at(@intCast(i)), a.child)).err
                    else
                        try fromZoirLeaky(ara, ctx, range.at(@intCast(i)), a.child);
                break :arr arr;
            },
            else => {
                ctx.logErr(node_idx, "expected array {s}, found {s}", .{ @typeName(T), @tagName(node) });
                return error.InvalidType;
            },
        },
        .@"struct" => |s| if (s.is_tuple) switch (node) {
            .empty_literal => if (s.field_names.len == 0)
                .{}
            else {
                ctx.logErr(node_idx, "expected tuple length {d} for {s}, found 0", .{ s.field_names.len, @typeName(T) });
                return error.LengthMismatch;
            },
            .array_literal => |range| tuple: {
                if (range.len != s.field_names.len) {
                    ctx.logErr(node_idx, "expected tuple length {d} for {s}, found {d}", .{ s.field_names.len, @typeName(T), range.len });
                    return error.LengthMismatch;
                }
                var res: T = undefined;
                inline for (s.field_names, s.field_types, 0..) |f_name, f_type, i|
                    @field(res, f_name) = if (comptime @typeInfo(f_type) == .error_set)
                        (try errorSetFromZoir(ctx, range.at(@intCast(i)), f_type)).err
                    else
                        try fromZoirLeaky(ara, ctx, range.at(@intCast(i)), f_type);
                break :tuple res;
            },
            else => {
                ctx.logErr(node_idx, "expected tuple {s}, found {s}", .{ @typeName(T), @tagName(node) });
                return error.InvalidType;
            },
        } else try parseStructLeaky(ara, ctx, node_idx, T, null, null),
        .@"union" => |u| blk: {
            if (u.tag_type == null)
                @compileError("Union must be tagged for zoton: " ++ @typeName(T));
            break :blk switch (node) {
                .enum_literal => |nts| tag: {
                    const name = nts.get(zoir);
                    break :tag inline for (u.field_names, u.field_types) |f_name, f_type| {
                        if (std.mem.eql(u8, name, f_name)) {
                            if (f_type == void)
                                break @unionInit(T, f_name, {})
                            else {
                                ctx.logErr(node_idx, "union variant '.{s}' in {s} requires a payload", .{ name, @typeName(T) });
                                break :tag error.InvalidUnion;
                            }
                        }
                    } else {
                        ctx.logErr(node_idx, "unknown union variant '.{s}' for {s}", .{ name, @typeName(T) });
                        break :tag error.InvalidUnion;
                    };
                },
                .struct_literal => |sl| tag: {
                    if (sl.names.len != 1) {
                        ctx.logErr(node_idx, "expected single-field union literal for {s}, found {d} fields", .{ @typeName(T), sl.names.len });
                        return error.InvalidUnion;
                    }
                    const name = sl.names[0].get(zoir);
                    break :tag inline for (u.field_names, u.field_types) |f_name, f_type| {
                        if (std.mem.eql(u8, name, f_name)) {
                            const payload = if (comptime @typeInfo(f_type) == .error_set)
                                (try errorSetFromZoir(ctx, sl.vals.at(0), f_type)).err
                            else
                                try fromZoirLeaky(ara, ctx, sl.vals.at(0), f_type);
                            break @unionInit(T, f_name, payload);
                        }
                    } else {
                        ctx.logErr(node_idx, "unknown union variant '.{s}' for {s}", .{ name, @typeName(T) });
                        break :tag error.InvalidUnion;
                    };
                },
                else => {
                    ctx.logErr(node_idx, "expected union {s}, found {s}", .{ @typeName(T), @tagName(node) });
                    return error.InvalidType;
                },
            };
        },
        else => @compileError("Unsupported type for zoton deserialization: " ++ @typeName(T)),
    };
}
