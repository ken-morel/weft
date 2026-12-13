const std = @import("std");

const log = @import("../domain/log.zig").log;

pub const n = @import("zoton.zig");

const endian: std.lang.Endian = .little;

/// Serialization and deserialization options
pub const Options = struct {
    /// The serialized data contains a header
    header: bool = false,
    /// Whether to include a 64-bit type hash
    hash: bool = true,
};

pub fn has_repr(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "Zoto"),
        else => false,
    };
}

/// Get a 64-bit structural hash of type T
pub fn hash_type(comptime T: type) u64 {
    @setEvalBranchQuota(100_000);
    if (comptime has_repr(T))
        return hash_type(T.Zoto);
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
                h = (h ^ hash_type(f_type)) *% prime;
            }
        },

        .@"union" => |u| {
            if (u.tag_type) |tt|
                h = (h ^ hash_type(tt)) *% prime;
            for (u.field_names, u.field_types) |f_name, f_type| {
                for (f_name) |char|
                    h = (h ^ char) *% prime;
                h = (h ^ hash_type(f_type)) *% prime;
            }
        },

        .@"enum" => |e| {
            h = (h ^ hash_type(e.tag_type)) *% prime;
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
            h = (h ^ hash_type(p.child)) *% prime;
        },

        .array => |a| {
            h = (h ^ 0xBE5F) *% prime;
            h = (h ^ a.len) *% prime;
            h = (h ^ hash_type(a.child)) *% prime;
        },

        .optional => |o| {
            h = (h ^ 0xBEEF) *% prime;
            h = (h ^ hash_type(o.child)) *% prime;
        },

        .error_set => |es| if (es.error_names) |fields| {
            h = (h ^ 0xBAEF) *% prime;
            for (fields) |f| {
                for (f) |char|
                    h = (h ^ char) *% prime;
                h = (h ^ @as(u64, 0)) *% prime;
            }
        } else {
            h = (h ^ 0xA0EE) *% prime;
        },

        .error_union => |eu| {
            h = (h ^ hash_type(eu.error_set)) *% prime;
            h = (h ^ hash_type(eu.payload)) *% prime;
        },

        else => @compileError("Zoto does not support hashing type: " ++ @typeName(T)),
    }
    return h;
}

pub fn serialize(writer: *std.Io.Writer, comptime T: type, value: T, opts: Options) std.Io.Writer.Error!void {
    if (opts.header)
        try writer.writeAll("ZOTO");
    if (opts.hash)
        try write_int(writer, u64, comptime hash_type(T));
    try serialize_value(writer, T, value);
}
pub fn serialize_alloc(gpa: std.mem.Allocator, comptime T: type, value: T, opts: Options) (std.Io.Writer.Error || std.mem.Allocator.Error)![]const u8 {
    var allocating: std.Io.Writer.Allocating = .init(gpa);
    errdefer allocating.deinit();
    try serialize(&allocating.writer, T, value, opts);
    return try allocating.toOwnedSlice();
}

fn serialize_value(writer: *std.Io.Writer, comptime T: type, value: T) std.Io.Writer.Error!void {
    if (comptime has_repr(T))
        return try serialize_value(writer, T.Zoto, T.zoto_to(value));
    const info = @typeInfo(T);

    switch (info) {
        inline .int => try write_int(writer, T, value),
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
            try serialize_value(writer, o.child, payload);
        } else try writer.writeByte(std.math.minInt(u8)),
        inline .@"struct" => |s| if (s.layout == .@"bitpack")
            try write_int(writer, s.backing_integer orelse unreachable, @backingInt(value))
        else inline for (s.field_names, s.field_types) |f_name, f_type|
            try serialize_value(
                writer,
                f_type,
                @field(value, f_name),
            ),

        inline .@"enum" => try write_int(writer, std.meta.BackingInt(T), @backingInt(value)),
        inline .@"union" => {
            try writer.writeByte(@intCast(@backingInt(std.meta.activeTag(value))));
            switch (value) {
                inline else => |payload| try serialize_value(
                    writer,
                    @TypeOf(payload),
                    payload,
                ),
            }
        },
        inline .pointer => |p| switch (p.size) {
            inline .slice => {
                try writer.writeInt(u64, value.len, endian);
                for (value) |item|
                    try serialize_value(writer, p.child, item);
            },
            inline .one => try serialize_value(writer, p.child, value.*),
            inline else => @compileError("Unsupported pointer size for zoto: " ++ @typeName(T)),
        },
        inline .array => |a| for (value) |item|
            try serialize_value(writer, a.child, item),
        inline .error_set => |es| if (es.error_names != null)
            try serialize_value(writer, []const u8, @errorName(value))
        else
            try serialize_value(writer, u16, @intFromError(value)),
        inline .error_union => |eu| if (value) |payload| {
            try writer.writeByte(1);
            try serialize_value(writer, eu.payload, payload);
        } else |err| {
            try writer.writeByte(0);
            try serialize_value(writer, eu.error_set, err);
        },
        inline .void => {},
        else => @compileError("Unsupported type for zoto serialization: " ++ @typeName(T)),
    }
}

pub fn deserialize(ara: ?std.mem.Allocator, src: *[]const u8, comptime T: type, opts: Options) DeserializeError!T {
    if (opts.header) {
        const header = try read_slice(src, 4);
        if (!std.mem.eql(u8, header, "ZOTO")) {
            log(.zoto, .err, "invalid zoto header for {s}", .{@typeName(T)});
            return error.InvalidHeader;
        }
    }

    if (opts.hash) {
        const actual_hash = try read_int(src, u64);
        if (actual_hash != comptime hash_type(T)) {
            log(.zoto, .err, "type hash mismatch for {s}: expected 0x{x:0>16}, got 0x{x:0>16}", .{
                @typeName(T),
                comptime hash_type(T),
                actual_hash,
            });
            return error.TypeMismatch;
        }
    }

    return try deserialize_value(ara, src, T);
}

pub fn VersionedResult(comptime Latest: type) type {
    return struct {
        value: Latest,
        upgraded: bool,
    };
}

fn upgrade_to_latest_leaky(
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
        return try upgrade_to_latest_leaky(versions, idx + 1, next, ara);
    }
}

pub fn deserialize_versioned_leaky(
    ara: ?std.mem.Allocator,
    src: *[]const u8,
    comptime versions: anytype,
    opts: Options,
) !VersionedResult(versions[versions.len - 1]) {
    const Latest = versions[versions.len - 1];
    if (opts.header) {
        const header = try read_slice(src, 4);
        if (!std.mem.eql(u8, header, "ZOTO")) {
            log(.zoto, .err, "invalid zoto header for versioned {s}", .{@typeName(Latest)});
            return error.InvalidHeader;
        }
    }

    const actual_hash = try read_int(src, u64);
    comptime var idx: usize = versions.len;
    inline while (idx > 0) {
        idx -= 1;
        const V = versions[idx];
        if (actual_hash == comptime hash_type(V)) {
            const val = try deserialize_value(ara, src, V);
            return .{
                .value = try upgrade_to_latest_leaky(versions, idx, val, ara),
                .upgraded = idx + 1 < versions.len,
            };
        }
    }

    log(.zoto, .err, "unknown versioned type hash 0x{x:0>16} for {s}", .{ actual_hash, @typeName(Latest) });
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
    ZotoReprDeserializeError,
};

fn deserialize_error_set(src: *[]const u8, comptime E: type) DeserializeError!struct { err: E } {
    return if (@typeInfo(E).error_set.error_names) |fields| blk: {
        const name = try deserialize_value(null, src, []const u8);
        break :blk inline for (fields) |f| {
            if (std.mem.eql(u8, name, f))
                break .{ .err = @field(E, f) };
        } else {
            log(.zoto, .err, "unknown error '{s}' for {s}", .{ name, @typeName(E) });
            break :blk error.InvalidError;
        };
    } else .{ .err = @errorFromInt(try read_int(src, u16)) };
}

fn deserialize_value(ara: ?std.mem.Allocator, src: *[]const u8, comptime T: type) DeserializeError!T {
    if (comptime has_repr(T)) {
        const repr = try deserialize_value(ara, src, T.Zoto);
        return if (comptime @typeInfo(@typeInfo(@TypeOf(T.zoto_from)).@"fn".return_type.?) == .error_union)
            T.zoto_from(repr) catch error.ZotoReprDeserializeError
        else
            T.zoto_from(repr);
    }
    switch (@typeInfo(T)) {
        inline .int => return try read_int(src, T),
        inline .float => |f| {
            const IntT = comptime @Int(.unsigned, f.bits);
            const raw_bits = try read_int(src, IntT);
            return @bitCast(raw_bits);
        },

        inline .bool => {
            const val = try read_byte(src);
            return if (val == std.math.maxInt(u8))
                true
            else if (val == std.math.minInt(u8))
                false
            else {
                log(.zoto, .err, "invalid bool byte 0x{x:0>2}", .{val});
                return error.InvalidByte;
            };
        },

        inline .optional => |o| {
            const has_value = try read_byte(src);
            return if (has_value == std.math.maxInt(u8))
                if (comptime @typeInfo(o.child) == .error_set)
                    @as(T, (try deserialize_error_set(src, o.child)).err)
                else
                    try deserialize_value(ara, src, o.child)
            else if (has_value == std.math.minInt(u8))
                null
            else {
                log(.zoto, .err, "invalid optional byte 0x{x:0>2} for {s}", .{ has_value, @typeName(T) });
                return error.InvalidByte;
            };
        },

        inline .@"struct" => |s| if (s.layout == .@"bitpack")
            return @fromBackingInt(try read_int(src, s.backing_integer orelse unreachable))
        else {
            var result: T = undefined;
            inline for (s.field_names, s.field_types) |f_name, f_type|
                @field(result, f_name) = if (comptime @typeInfo(f_type) == .error_set)
                    (try deserialize_error_set(src, f_type)).err
                else
                    try deserialize_value(ara, src, f_type);
            return result;
        },

        inline .@"enum" => return @fromBackingInt(try read_int(src, std.meta.BackingInt(T))),
        inline .@"union" => |u| {
            const tag_id = try read_byte(src);
            const tag_type = u.tag_type orelse @compileError("Union must be tagged for zoto: " ++ @typeName(T));

            inline for (u.field_names, u.field_types) |f_name, f_type|
                if (@backingInt(@field(tag_type, f_name)) == tag_id)
                    return @unionInit(
                        T,
                        f_name,
                        if (comptime @typeInfo(f_type) == .error_set)
                            (try deserialize_error_set(src, f_type)).err
                        else
                            try deserialize_value(ara, src, f_type),
                    );

            log(.zoto, .err, "invalid union tag {d} for {s}", .{ tag_id, @typeName(T) });
            return error.InvalidUnionTag;
        },

        inline .pointer => |p| switch (p.size) {
            inline .slice => {
                const len = try read_int(src, u64);
                if (p.child == u8)
                    return try read_slice(src, len)
                else if (ara) |alloc_| {
                    var slice = try alloc_.alloc(p.child, len);
                    errdefer alloc_.free(slice);

                    for (0..len) |i|
                        slice[i] = if (comptime @typeInfo(p.child) == .error_set)
                            (try deserialize_error_set(src, p.child)).err
                        else
                            try deserialize_value(ara, src, p.child);

                    return slice;
                } else if (comptime !has_pointers(p.child)) {
                    const raw_bytes = try read_slice(src, len * @sizeOf(p.child));
                    const typed_ptr: [*]const p.child = @ptrCast(@alignCast(raw_bytes.ptr));
                    return @constCast(typed_ptr[0..len]);
                } else {
                    log(.zoto, .err, "allocator required to deserialize {s}", .{@typeName(T)});
                    return error.AllocationRequired;
                }
            },
            inline .one => {
                if (ara) |alloc_| {
                    const ptr = try alloc_.create(p.child);
                    errdefer alloc_.destroy(ptr);

                    ptr.* = if (comptime @typeInfo(p.child) == .error_set)
                        (try deserialize_error_set(src, p.child)).err
                    else
                        try deserialize_value(ara, src, p.child);
                    return ptr;
                } else if (comptime !has_pointers(p.child)) {
                    const raw_bytes = try read_slice(src, @sizeOf(p.child));
                    return @as(*const p.child, @ptrCast(@alignCast(raw_bytes.ptr)));
                } else {
                    log(.zoto, .err, "allocator required to deserialize {s}", .{@typeName(T)});
                    return error.AllocationRequired;
                }
            },
            else => @compileError("Unsupported pointer size for zoto: " ++ @typeName(T)),
        },

        inline .array => |a| {
            var arr: T = undefined;
            for (0..a.len) |i| {
                arr[i] = if (comptime @typeInfo(a.child) == .error_set)
                    (try deserialize_error_set(src, a.child)).err
                else
                    try deserialize_value(ara, src, a.child);
            }
            return arr;
        },

        inline .error_union => |eu| {
            const is_payload = try read_byte(src);
            return if (is_payload == 1)
                @as(T, try deserialize_value(ara, src, eu.payload))
            else if (is_payload == 0)
                @as(T, (try deserialize_error_set(src, eu.error_set)).err)
            else {
                log(.zoto, .err, "invalid error_union byte 0x{x:0>2} for {s}", .{ is_payload, @typeName(T) });
                return error.InvalidByte;
            };
        },

        inline .void => return {},
        else => @compileError("Unsupported type for zoto deserialization: " ++ @typeName(T)),
    }
}

fn has_pointers(comptime T: type) bool {
    const info = @typeInfo(T);
    return switch (info) {
        .pointer, .error_set, .error_union => true,
        .@"struct" => |s| inline for (s.field_types) |f_type| {
            if (has_pointers(f_type))
                break true;
        } else false,
        .@"union" => |u| inline for (u.field_types) |f_type| {
            if (has_pointers(f_type))
                break true;
        } else false,
        .optional => |o| has_pointers(o.child),
        .array => |a| has_pointers(a.child),
        else => false,
    };
}

fn write_byte(buf: *[]u8, byte: u8) !void {
    if (buf.len < 1)
        return error.BufferTooSmall;
    buf.*[0] = byte;
    buf.* = buf.*[1..];
}

fn read_byte(src: *[]const u8) !u8 {
    if (src.len < 1)
        return error.BufferTooSmall;
    const b = src.*[0];
    src.* = src.*[1..];
    return b;
}

fn read_slice(src: *[]const u8, len: usize) ![]const u8 {
    if (src.len < len)
        return error.BufferTooSmall;
    const s = src.*[0..len];
    src.* = src.*[len..];
    return s;
}

fn read_int(src: *[]const u8, comptime IntT: type) !IntT {
    const Int = comptime @typeInfo(IntT).int;
    const size = comptime @divCeil(Int.bits, 8);
    const I = comptime @Int(Int.signedness, size * 8);
    if (src.len < size)
        return error.BufferTooSmall;
    const val = std.mem.readInt(I, src.*[0..size], .little);
    src.* = src.*[size..];
    return @truncate(val);
}
fn write_int(w: *std.Io.Writer, comptime IntT: type, val: IntT) !void {
    const Int = comptime @typeInfo(IntT).int;
    const I = comptime @Int(Int.signedness, @divCeil(Int.bits, 8) * 8);
    const i: I = @intCast(val);
    try w.writeInt(I, i, endian);
}
