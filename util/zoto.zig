const std = @import("std");
const builtin = @import("builtin");

const log = std.log.scoped(.zoto);

const endian: std.lang.Endian = .little;

/// Serialization and deserialization options
pub const Options = struct {
    /// The serialized data contains a header
    header: bool = false,
    /// Whether to include a 64-bit type hash
    hash: bool = true,
};

pub fn hasDecl(comptime T: type, comptime name: []const u8) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, name),
        else => false,
    };
}

pub fn hasRepr(comptime T: type) bool {
    return hasDecl(T, "Zoto");
}

pub fn ReturnErrUnion(comptime func: anytype) type {
    return switch (@typeInfo(@typeInfo(@TypeOf(func)).@"fn".return_type orelse unreachable)) {
        .error_union => |u| u.error_set,
        .error_set => |u| u,
        else => error{},
    };
}

pub fn returnsError(comptime func: anytype) bool {
    return switch (@typeInfo(@typeInfo(@TypeOf(func)).@"fn".return_type orelse unreachable)) {
        .error_union, .error_set => true,
        else => false,
    };
}

fn containsType(comptime seen: []const type, comptime T: type) bool {
    return for (seen) |S| {
        if (S == T)
            break true;
    } else false;
}

pub fn CustomErrorSet(
    comptime T: type,
    comptime repr_method: ?[]const u8,
    comptime custom_method: ?[]const u8,
) type {
    @setEvalBranchQuota(100_000);
    return CustomErrorSetSeen(T, repr_method, custom_method, &.{});
}

fn CustomErrorSetSeen(
    comptime T: type,
    comptime repr_method: ?[]const u8,
    comptime custom_method: ?[]const u8,
    comptime seen: []const type,
) type {
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque", .optional, .pointer, .array, .error_union => {},
        else => return error{},
    }
    return if (comptime containsType(seen, T))
        error{}
    else res: {
        const next_seen = seen ++ &[_]type{T};

        if (comptime hasRepr(T)) {
            const self_err = if (comptime repr_method) |m|
                if (comptime hasDecl(T, m))
                    ReturnErrUnion(@field(T, m))
                else
                    error{}
            else
                error{};
            break :res self_err || CustomErrorSetSeen(T.Zoto, repr_method, custom_method, next_seen);
        }

        if (comptime custom_method) |m|
            if (comptime hasDecl(T, m))
                break :res ReturnErrUnion(@field(T, m));

        break :res switch (@typeInfo(T)) {
            .@"struct" => |s| err_set: {
                var E: type = error{};
                for (s.field_types) |f_type|
                    E = E || CustomErrorSetSeen(f_type, repr_method, custom_method, next_seen);
                break :err_set E;
            },
            .@"union" => |u| err_set: {
                var E: type = error{};
                for (u.field_types) |f_type|
                    E = E || CustomErrorSetSeen(f_type, repr_method, custom_method, next_seen);
                break :err_set E;
            },
            .optional => |o| CustomErrorSetSeen(o.child, repr_method, custom_method, next_seen),
            .pointer => |p| switch (p.size) {
                .slice, .one => CustomErrorSetSeen(p.child, repr_method, custom_method, next_seen),
                else => error{},
            },
            .array => |a| CustomErrorSetSeen(a.child, repr_method, custom_method, next_seen),
            .error_union => |eu| CustomErrorSetSeen(eu.payload, repr_method, custom_method, next_seen),
            else => error{},
        };
    };
}

pub fn SerializeError(comptime T: type) type {
    return std.Io.Writer.Error || CustomErrorSet(T, "zotoFrom", null);
}

pub fn SerializeAllocError(comptime T: type) type {
    return std.mem.Allocator.Error || SerializeError(T);
}

pub fn DeserializeErrorFor(comptime T: type) type {
    return DeserializeError || CustomErrorSet(T, "zotoTo", null);
}

/// Get a 64-bit structural hash of type T
pub fn hashType(comptime T: type) u64 {
    @setEvalBranchQuota(100_000);
    return hashTypeSeen(T, &.{});
}

fn hashTypeSeen(comptime T: type, comptime seen: []const type) u64 {
    if (comptime containsType(seen, T))
        return 0xC7C1E5EED;
    const next_seen = seen ++ &[_]type{T};
    if (comptime hasRepr(T))
        return hashTypeSeen(T.Zoto, next_seen);
    var h: u64 = @intCast(14695981039346656037);
    const prime = 1099511628211;

    const info = @typeInfo(T);

    for (@tagName(info)) |char|
        h = (h ^ char) *% prime;

    switch (info) {
        .void => {},
        .bool => h = (h ^ @as(u64, 1)) *% prime,
        .int => |i| {
            h = (h ^ i.bits) *% prime;
            h = (h ^ @backingInt(i.signedness)) *% prime;
        },
        .float => |f| h = (f.bits ^ h) *% prime,
        .@"struct" => |s| {
            for (s.field_names, s.field_types) |f_name, f_type| {
                for (f_name) |char|
                    h = (h ^ char) *% prime;
                h = (h ^ hashTypeSeen(f_type, next_seen)) *% prime;
            }
        },

        .@"union" => |u| {
            if (u.tag_type) |tt|
                h = (h ^ hashTypeSeen(tt, next_seen)) *% prime;
            for (u.field_names, u.field_types) |f_name, f_type| {
                for (f_name) |char|
                    h = (h ^ char) *% prime;
                h = (h ^ hashTypeSeen(f_type, next_seen)) *% prime;
            }
        },

        .@"enum" => |e| {
            h = (h ^ hashTypeSeen(e.tag_type, next_seen)) *% prime;
            const tag_bits = @bitSizeOf(e.tag_type);
            const U = @Int(.unsigned, tag_bits);
            inline for (e.field_names, e.field_values) |f_name, f_value| {
                inline for (f_name) |char|
                    h = (h ^ char) *% prime;
                h = (h ^ @as(u64, 0)) *% prime;
                if (tag_bits > 0) {
                    const raw: U = @bitCast(@as(e.tag_type, f_value));
                    comptime var shift: usize = 0;
                    inline while (shift < tag_bits) : (shift += 64) {
                        const shifted = raw >> shift;
                        const chunk: u64 = if (tag_bits <= 64) shifted else @truncate(shifted);
                        h = (h ^ chunk) *% prime;
                    }
                }
            }
        },

        .pointer => |p| {
            h = (h ^ 0xCAFE) *% prime;
            h = (h ^ @backingInt(p.size)) *% prime;
            h = (h ^ @as(u64, if (p.attrs.@"const") 1 else 0)) *% prime;
            h = (h ^ hashTypeSeen(p.child, next_seen)) *% prime;
        },

        .array => |a| {
            h = (h ^ 0xBE5F) *% prime;
            h = (h ^ a.len) *% prime;
            h = (h ^ hashTypeSeen(a.child, next_seen)) *% prime;
        },

        .optional => |o| {
            h = (h ^ 0xBEEF) *% prime;
            h = (h ^ hashTypeSeen(o.child, next_seen)) *% prime;
        },

        .error_set => |es| if (es.error_names) |fields| {
            h = (h ^ 0xBAEF) *% prime;
            for (fields) |f| {
                for (f) |char|
                    h = (h ^ char) *% prime;
                h = (h ^ @as(u64, 0)) *% prime;
            }
        } else @compileError("Zoto does not support unbounded error set (anyerror)"),

        .error_union => |eu| {
            h = (h ^ hashTypeSeen(eu.error_set, next_seen)) *% prime;
            h = (h ^ hashTypeSeen(eu.payload, next_seen)) *% prime;
        },

        else => @compileError("Zoto does not support hashing type: " ++ @typeName(T)),
    }
    return h;
}

fn isRawCopyable(comptime T: type) bool {
    if (comptime builtin.cpu.arch.endian() != .little)
        return false;
    return switch (@typeInfo(T)) {
        .int => |i| i.bits >= 8 and i.bits % 8 == 0 and @sizeOf(T) * 8 == i.bits,
        .float => |f| f.bits >= 8 and f.bits % 8 == 0 and @sizeOf(T) * 8 == f.bits,
        else => false,
    };
}

fn ErrorIndex(comptime count: usize) type {
    return if (count <= 256)
        u8
    else
        u16;
}

fn varIntSize(val: u64) usize {
    var v = val;
    var n: usize = 1;
    while (v >= 0x80) : (v >>= 7)
        n += 1;
    return n;
}

fn hasAnyRepr(comptime T: type, comptime seen: []const type) bool {
    @setEvalBranchQuota(100_000);
    if (comptime containsType(seen, T))
        return false;
    if (comptime hasRepr(T))
        return true;
    const next_seen = seen ++ &[_]type{T};
    return switch (@typeInfo(T)) {
        .@"struct" => |s| for (s.field_types) |f_type| {
            if (comptime hasAnyRepr(f_type, next_seen))
                break true;
        } else false,
        .@"union" => |u| for (u.field_types) |f_type| {
            if (comptime hasAnyRepr(f_type, next_seen))
                break true;
        } else false,
        .optional => |o| hasAnyRepr(o.child, next_seen),
        .pointer => |p| switch (p.size) {
            .slice, .one => hasAnyRepr(p.child, next_seen),
            else => false,
        },
        .array => |a| hasAnyRepr(a.child, next_seen),
        .error_union => |eu| hasAnyRepr(eu.payload, next_seen),
        else => false,
    };
}

pub fn serializedSize(comptime T: type, value: T, opts: Options) ?usize {
    if (comptime hasAnyRepr(T, &.{}))
        return null;
    var size: usize = 0;
    if (opts.header)
        size += 4;
    if (opts.hash)
        size += 8;
    return size + serializedValueSize(T, value);
}

fn serializedValueSize(comptime T: type, value: T) usize {
    return switch (@typeInfo(T)) {
        .int => |i| @divCeil(i.bits, 8),
        .float => |f| @divCeil(f.bits, 8),
        .bool => 1,
        .void => 0,
        .optional => |o| if (value) |payload|
            1 + serializedValueSize(o.child, payload)
        else
            1,
        .@"struct" => |s| if (s.layout == .@"bitpack")
            @divCeil(@typeInfo(s.backing_integer orelse unreachable).int.bits, 8)
        else s: {
            var total: usize = 0;
            inline for (s.field_names, s.field_types) |f_name, f_type|
                total += serializedValueSize(f_type, @field(value, f_name));
            break :s total;
        },
        .@"enum" => @divCeil(@typeInfo(std.meta.BackingInt(T)).int.bits, 8),
        .@"union" => |u| u: {
            const tag_type = u.tag_type orelse @compileError("Union must be tagged for zoto: " ++ @typeName(T));
            const tag_size = @divCeil(@typeInfo(std.meta.BackingInt(tag_type)).int.bits, 8);
            break :u tag_size + switch (value) {
                inline else => |payload| serializedValueSize(@TypeOf(payload), payload),
            };
        },
        .pointer => |p| switch (p.size) {
            .slice => sl: {
                var total = varIntSize(value.len);
                if (comptime p.child == u8)
                    total += value.len
                else if (comptime isRawCopyable(p.child))
                    total += value.len * @sizeOf(p.child)
                else for (value) |item|
                    total += serializedValueSize(p.child, item);
                break :sl total;
            },
            .one => serializedValueSize(p.child, value.*),
            else => @compileError("Unsupported pointer size for zoto: " ++ @typeName(T)),
        },
        .array => |a| if (comptime a.child == u8)
            a.len
        else if (comptime isRawCopyable(a.child))
            a.len * @sizeOf(a.child)
        else arr: {
            var total: usize = 0;
            for (value) |item|
                total += serializedValueSize(a.child, item);
            break :arr total;
        },
        .error_set => |es| if (es.error_names) |fields|
            @sizeOf(ErrorIndex(fields.len))
        else
            @compileError("Zoto does not support unbounded error set (anyerror)"),
        .error_union => |eu| if (value) |payload|
            1 + serializedValueSize(eu.payload, payload)
        else |err|
            1 + serializedValueSize(eu.error_set, err),
        else => @compileError("Unsupported type for zoto serialization: " ++ @typeName(T)),
    };
}

pub fn serialize(gpa: ?std.mem.Allocator, writer: *std.Io.Writer, comptime T: type, value: T, opts: Options) SerializeError(T)!void {
    if (opts.header)
        try writer.writeAll("ZOTO");
    if (opts.hash)
        try writeInt(writer, u64, comptime hashType(T));
    var arena: ?std.heap.ArenaAllocator = if (gpa) |g|
        .init(g)
    else
        null;
    defer if (arena) |a|
        a.deinit();
    const repr_alloc: ?std.mem.Allocator = if (arena) |*a|
        a.allocator()
    else
        null;
    try serializeValue(repr_alloc, writer, T, value);
}
pub fn serializeAlloc(gpa: ?std.mem.Allocator, ara: std.mem.Allocator, comptime T: type, value: T, opts: Options) SerializeAllocError(T)![]const u8 {
    if (serializedSize(T, value, opts)) |exact_size| {
        const buf = try ara.alloc(u8, exact_size);
        errdefer ara.free(buf);
        var fixed: std.Io.Writer = .fixed(buf);
        try serialize(gpa, &fixed, T, value, opts);
        return buf;
    }
    var allocating: std.Io.Writer.Allocating = .init(ara);
    errdefer allocating.deinit();
    try serialize(gpa, &allocating.writer, T, value, opts);
    return try allocating.toOwnedSlice();
}
pub fn zotoFrom(T: type) fn (?std.mem.Allocator, T) ReturnErrUnion(T.zotoFrom)!T.Zoto {
    return T.zotoFrom;
}

pub fn zotoTo(T: type) fn (?std.mem.Allocator, T.Zoto) ReturnErrUnion(T.zotoTo)!T {
    return T.zotoTo;
}
fn serializeValue(gpa: ?std.mem.Allocator, writer: *std.Io.Writer, comptime T: type, value: T) SerializeError(T)!void {
    if (comptime hasRepr(T)) {
        const repr = try zotoFrom(T)(gpa, value);
        return try serializeValue(gpa, writer, T.Zoto, repr);
    }
    const info = @typeInfo(T);

    switch (info) {
        inline .int => try writeInt(writer, T, value),
        inline .float => |f| try writer.writeInt(
            @Int(.unsigned, f.bits),
            @bitCast(value),
            endian,
        ),

        inline .bool => try writer.writeByte(
            if (value)
                std.math.maxInt(u8)
            else
                std.math.minInt(u8),
        ),
        inline .optional => |o| if (value) |payload| {
            try writer.writeByte(std.math.maxInt(u8));
            try serializeValue(gpa, writer, o.child, payload);
        } else try writer.writeByte(std.math.minInt(u8)),
        inline .@"struct" => |s| if (s.layout == .@"bitpack")
            try writeInt(writer, s.backing_integer orelse unreachable, @backingInt(value))
        else inline for (s.field_names, s.field_types) |f_name, f_type|
            try serializeValue(
                gpa,
                writer,
                f_type,
                @field(value, f_name),
            ),

        inline .@"enum" => try writeInt(writer, std.meta.BackingInt(T), @backingInt(value)),
        inline .@"union" => |u| {
            const tag_type = u.tag_type orelse @compileError("Union must be tagged for zoto: " ++ @typeName(T));
            try writeInt(writer, std.meta.BackingInt(tag_type), @backingInt(std.meta.activeTag(value)));
            switch (value) {
                inline else => |payload| try serializeValue(
                    gpa,
                    writer,
                    @TypeOf(payload),
                    payload,
                ),
            }
        },
        inline .pointer => |p| switch (p.size) {
            inline .slice => {
                try writeVarInt(writer, value.len);
                if (comptime p.child == u8)
                    try writer.writeAll(value)
                else if (comptime isRawCopyable(p.child))
                    try writer.writeAll(std.mem.sliceAsBytes(value))
                else for (value) |item|
                    try serializeValue(gpa, writer, p.child, item);
            },
            inline .one => try serializeValue(gpa, writer, p.child, value.*),
            inline else => @compileError("Unsupported pointer size for zoto: " ++ @typeName(T)),
        },
        inline .array => |a| if (comptime a.child == u8)
            try writer.writeAll(&value)
        else if (comptime isRawCopyable(a.child))
            try writer.writeAll(std.mem.sliceAsBytes(&value))
        else for (value) |item|
            try serializeValue(gpa, writer, a.child, item),
        inline .error_set => |es| if (es.error_names) |fields| {
            const IdxT = ErrorIndex(fields.len);
            const name = @errorName(value);
            inline for (fields, 0..) |f, i| {
                if (std.mem.eql(u8, name, f)) {
                    try writeInt(writer, IdxT, @intCast(i));
                    return;
                }
            }
            unreachable;
        } else @compileError("Zoto does not support unbounded error set (anyerror)"),
        inline .error_union => |eu| if (value) |payload| {
            try writer.writeByte(1);
            try serializeValue(gpa, writer, eu.payload, payload);
        } else |err| {
            try writer.writeByte(0);
            try serializeValue(gpa, writer, eu.error_set, err);
        },
        inline .void => {},
        else => @compileError("Unsupported type for zoto serialization: " ++ @typeName(T)),
    }
}

pub fn deserialize(ara: ?std.mem.Allocator, src: *[]const u8, comptime T: type, opts: Options) DeserializeErrorFor(T)!T {
    if (opts.header) {
        const header = try readSlice(src, 4);
        if (!std.mem.eql(u8, header, "ZOTO")) {
            log.err("invalid zoto header for {s}", .{@typeName(T)});
            return error.InvalidHeader;
        }
    }

    if (opts.hash) {
        const expected_hash = comptime hashType(T);
        const actual_hash = try readInt(src, u64);
        if (actual_hash != expected_hash) {
            log.err("type hash mismatch for {s}: expected 0x{x:0>16}, got 0x{x:0>16}", .{
                @typeName(T),
                expected_hash,
                actual_hash,
            });
            return error.TypeMismatch;
        }
    }

    return try deserializeValue(ara, src, T);
}

pub fn VersionedResult(comptime Latest: type) type {
    return struct {
        value: Latest,
        upgraded: bool,
    };
}

fn upgradeToLatestLeaky(
    comptime versions: anytype,
    comptime idx: usize,
    val: versions[idx],
    ara: ?std.mem.Allocator,
) !versions[versions.len - 1] {
    if (comptime idx + 1 == versions.len)
        return val
    else {
        const alloc = ara orelse return error.AllocationRequired;
        const next = try val.upgrade(alloc);
        return try upgradeToLatestLeaky(versions, idx + 1, next, ara);
    }
}

pub fn deserializeVersionedLeaky(
    ara: ?std.mem.Allocator,
    src: *[]const u8,
    comptime versions: anytype,
    opts: Options,
) !VersionedResult(versions[versions.len - 1]) {
    const Latest = versions[versions.len - 1];
    if (opts.header) {
        const header = try readSlice(src, 4);
        if (!std.mem.eql(u8, header, "ZOTO")) {
            log.err("invalid zoto header for versioned {s}", .{@typeName(Latest)});
            return error.InvalidHeader;
        }
    }

    const actual_hash = try readInt(src, u64);
    comptime var idx: usize = versions.len;
    inline while (idx > 0) {
        idx -= 1;
        const V = versions[idx];
        if (actual_hash == comptime hashType(V)) {
            const val = try deserializeValue(ara, src, V);
            return .{
                .value = try upgradeToLatestLeaky(versions, idx, val, ara),
                .upgraded = idx + 1 < versions.len,
            };
        }
    }

    log.err("unknown versioned type hash 0x{x:0>16} for {s}", .{ actual_hash, @typeName(Latest) });
    return error.TypeMismatch;
}

pub const DeserializeError = std.mem.Allocator.Error || error{
    BufferTooSmall,
    InvalidUnionTag,
    InvalidByte,
    InvalidError,
    AllocationRequired,
    InvalidHeader,
    TypeMismatch,
};

fn deserializeErrorSet(src: *[]const u8, comptime E: type) DeserializeError!struct { err: E } {
    return if (@typeInfo(E).error_set.error_names) |fields| blk: {
        if (comptime fields.len == 0)
            break :blk error.InvalidError;
        const table = comptime table: {
            var arr: [fields.len]E = undefined;
            for (fields, 0..) |f, i|
                arr[i] = @field(E, f);
            break :table arr;
        };
        const idx = try readInt(src, ErrorIndex(fields.len));
        if (idx >= fields.len) {
            log.err("invalid error index {d} for {s}", .{ idx, @typeName(E) });
            return error.InvalidError;
        }
        break :blk .{ .err = table[idx] };
    } else @compileError("Zoto does not support unbounded error set (anyerror)");
}

fn deserializeValue(ara: ?std.mem.Allocator, src: *[]const u8, comptime T: type) DeserializeErrorFor(T)!T {
    if (comptime hasRepr(T)) {
        const repr = try deserializeValue(ara, src, T.Zoto);
        return zotoTo(T)(ara, repr);
    }
    switch (@typeInfo(T)) {
        inline .int => return try readInt(src, T),
        inline .float => |f| {
            const IntT = comptime @Int(.unsigned, f.bits);
            const raw_bits = try readInt(src, IntT);
            return @bitCast(raw_bits);
        },

        inline .bool => {
            const val = try readByte(src);
            return if (val == std.math.maxInt(u8))
                true
            else if (val == std.math.minInt(u8))
                false
            else {
                log.err("invalid bool byte 0x{x:0>2}", .{val});
                return error.InvalidByte;
            };
        },

        inline .optional => |o| {
            const has_value = try readByte(src);
            return if (has_value == std.math.maxInt(u8))
                if (comptime @typeInfo(o.child) == .error_set)
                    @as(T, (try deserializeErrorSet(src, o.child)).err)
                else
                    try deserializeValue(ara, src, o.child)
            else if (has_value == std.math.minInt(u8))
                null
            else {
                log.err("invalid optional byte 0x{x:0>2} for {s}", .{ has_value, @typeName(T) });
                return error.InvalidByte;
            };
        },

        inline .@"struct" => |s| if (s.layout == .@"bitpack")
            return @fromBackingInt(try readInt(src, s.backing_integer orelse unreachable))
        else {
            var result: T = undefined;
            inline for (s.field_names, s.field_types) |f_name, f_type|
                @field(result, f_name) = if (comptime @typeInfo(f_type) == .error_set)
                    (try deserializeErrorSet(src, f_type)).err
                else
                    try deserializeValue(ara, src, f_type);
            return result;
        },

        inline .@"enum" => |e| {
            const raw = try readInt(src, std.meta.BackingInt(T));
            return if (comptime e.mode == .exhaustive)
                std.enums.fromInt(T, raw) orelse
                    return error.InvalidByte
            else
                @fromBackingInt(raw);
        },
        inline .@"union" => |u| {
            const tag_type = u.tag_type orelse @compileError("Union must be tagged for zoto: " ++ @typeName(T));
            const raw_tag = try readInt(src, std.meta.BackingInt(tag_type));
            const tag = std.enums.fromInt(tag_type, raw_tag) orelse {
                log.err("invalid union tag {d} for {s}", .{ raw_tag, @typeName(T) });
                return error.InvalidUnionTag;
            };
            return switch (tag) {
                inline else => |t| union_val: {
                    const f_name = @tagName(t);
                    const f_type = @FieldType(T, f_name);
                    break :union_val @unionInit(
                        T,
                        f_name,
                        if (comptime @typeInfo(f_type) == .error_set)
                            (try deserializeErrorSet(src, f_type)).err
                        else
                            try deserializeValue(ara, src, f_type),
                    );
                },
            };
        },

        inline .pointer => |p| switch (p.size) {
            inline .slice => {
                const len = try readVarInt(src);
                const len_usize = std.math.cast(usize, len) orelse
                    return error.BufferTooSmall;
                if (comptime p.child == u8)
                    return try readSlice(src, len_usize)
                else if (ara) |alloc_| {
                    if (comptime isRawCopyable(p.child)) {
                        if (len_usize > src.len / @sizeOf(p.child))
                            return error.BufferTooSmall;
                        const slice = try alloc_.alloc(p.child, len_usize);
                        errdefer alloc_.free(slice);
                        @memcpy(std.mem.sliceAsBytes(slice), try readSlice(src, len_usize * @sizeOf(p.child)));
                        return slice;
                    }
                    if (@sizeOf(p.child) > 0 and len_usize > src.len)
                        return error.BufferTooSmall;
                    var slice = try alloc_.alloc(p.child, len_usize);
                    errdefer alloc_.free(slice);

                    for (0..len_usize) |i|
                        slice[i] = if (comptime @typeInfo(p.child) == .error_set)
                            (try deserializeErrorSet(src, p.child)).err
                        else
                            try deserializeValue(ara, src, p.child);

                    return slice;
                } else {
                    log.err("allocator required to deserialize {s}", .{@typeName(T)});
                    return error.AllocationRequired;
                }
            },
            inline .one => {
                if (ara) |alloc_| {
                    const ptr = try alloc_.create(p.child);
                    errdefer alloc_.destroy(ptr);

                    ptr.* = if (comptime @typeInfo(p.child) == .error_set)
                        (try deserializeErrorSet(src, p.child)).err
                    else
                        try deserializeValue(ara, src, p.child);
                    return ptr;
                } else {
                    log.err("allocator required to deserialize {s}", .{@typeName(T)});
                    return error.AllocationRequired;
                }
            },
            else => @compileError("Unsupported pointer size for zoto: " ++ @typeName(T)),
        },

        inline .array => |a| if (comptime a.child == u8)
            return (try readSlice(src, a.len))[0..a.len].*
        else if (comptime isRawCopyable(a.child)) {
            var arr: T = undefined;
            @memcpy(std.mem.sliceAsBytes(&arr), try readSlice(src, a.len * @sizeOf(a.child)));
            return arr;
        } else {
            var arr: T = undefined;
            for (0..a.len) |i| {
                arr[i] = if (comptime @typeInfo(a.child) == .error_set)
                    (try deserializeErrorSet(src, a.child)).err
                else
                    try deserializeValue(ara, src, a.child);
            }
            return arr;
        },

        inline .error_union => |eu| {
            const is_payload = try readByte(src);
            return if (is_payload == 1)
                @as(T, try deserializeValue(ara, src, eu.payload))
            else if (is_payload == 0)
                @as(T, (try deserializeErrorSet(src, eu.error_set)).err)
            else {
                log.err("invalid error_union byte 0x{x:0>2} for {s}", .{ is_payload, @typeName(T) });
                return error.InvalidByte;
            };
        },

        inline .void => return {},
        else => @compileError("Unsupported type for zoto deserialization: " ++ @typeName(T)),
    }
}

fn writeVarInt(w: *std.Io.Writer, val: u64) !void {
    var v = val;
    while (v >= 0x80) : (v >>= 7)
        try w.writeByte(@as(u8, @truncate(v)) | 0x80);
    try w.writeByte(@truncate(v));
}

fn readVarInt(src: *[]const u8) !u64 {
    var result: u64 = 0;
    var shift: u6 = 0;
    for (0..10) |i| {
        const b = try readByte(src);
        if (i == 9 and b > 1)
            return error.BufferTooSmall;
        result |= @as(u64, b & 0x7f) << shift;
        if ((b & 0x80) == 0)
            return result;
        shift += 7;
    }
    return error.BufferTooSmall;
}

fn readByte(src: *[]const u8) !u8 {
    if (src.len < 1)
        return error.BufferTooSmall;
    const b = src.*[0];
    src.* = src.*[1..];
    return b;
}

fn readSlice(src: *[]const u8, len: usize) ![]const u8 {
    if (src.len < len)
        return error.BufferTooSmall;
    const s = src.*[0..len];
    src.* = src.*[len..];
    return s;
}

fn readInt(src: *[]const u8, comptime IntT: type) !IntT {
    const Int = comptime @typeInfo(IntT).int;
    const size = comptime @divCeil(Int.bits, 8);
    const I = comptime @Int(Int.signedness, size * 8);
    if (src.len < size)
        return error.BufferTooSmall;
    const val = std.mem.readInt(I, src.*[0..size], .little);
    src.* = src.*[size..];
    return @truncate(val);
}
fn writeInt(w: *std.Io.Writer, comptime IntT: type, val: IntT) !void {
    const Int = comptime @typeInfo(IntT).int;
    const I = comptime @Int(Int.signedness, @divCeil(Int.bits, 8) * 8);
    const i: I = @intCast(val);
    try w.writeInt(I, i, endian);
}
