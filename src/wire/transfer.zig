const std = @import("std");

const zoto = @import("zoto");

const proto = @import("../domain/proto.zig");
const Connection = @import("Connection.zig");
const Packer = @import("Packer.zig");
const Pressor = @import("Pressor.zig");

const zoto_options: zoto.Options = .{
    .hash = false,
    .header = false,
};

pub const Status = struct {
    total: std.atomic.Value(u64) = .init(0),
    sent: std.atomic.Value(u64) = .init(0),
    file_total: std.atomic.Value(u64) = .init(0),
    file_sent: std.atomic.Value(u64) = .init(0),
    bytes_sent: std.atomic.Value(u64) = .init(0),
    wire_bytes: std.atomic.Value(u64) = .init(0),
    speed: std.atomic.Value(u64) = .init(0),
    window_bytes: u64 = 0,
    window_start: ?std.Io.Timestamp = null,
    done: std.atomic.Value(bool) = .init(false),
    compressed: std.atomic.Value(u8) = .init(0),
    err: ?anyerror = null,
    pub const init: @This() = .{};

    const speed_window_ms = 500;

    pub fn setCompressed(self: *@This(), value: ?bool) void {
        const raw: u8 = if (value) |v|
            if (v)
                2
            else
                1
        else
            0;
        self.compressed.store(raw, .monotonic);
    }

    pub fn getCompressed(self: *const @This()) ?bool {
        return switch (self.compressed.load(.monotonic)) {
            1 => false,
            2 => true,
            else => null,
        };
    }

    fn add(self: *@This(), io: std.Io, n: usize) void {
        _ = self.file_sent.fetchAdd(n, .monotonic);
        _ = self.bytes_sent.fetchAdd(n, .monotonic);
        self.window_bytes += n;

        const now: std.Io.Timestamp = .now(io, .awake);
        const start = self.window_start orelse {
            self.window_start = now;
            return;
        };
        const elapsed_ms: u64 = @intCast(@max(0, start.durationTo(now).toMilliseconds()));
        if (elapsed_ms < speed_window_ms)
            return;
        const raw = (self.window_bytes * 1000) / elapsed_ms;
        const prev = self.speed.load(.monotonic);
        self.speed.store(
            if (prev == 0)
                raw
            else
                (prev * 2 + raw) / 3,
            .monotonic,
        );
        self.window_bytes = 0;
        self.window_start = now;
    }

    fn addWire(self: *@This(), n: usize) void {
        _ = self.wire_bytes.fetchAdd(n, .monotonic);
    }

    fn reset(self: *@This(), io: std.Io) void {
        self.speed.store(0, .monotonic);
        self.window_bytes = 0;
        self.window_start = .now(io, .awake);
    }
};

fn sendPack(conn: *Connection, buffer: []u8, pack: proto.Pack, status: ?*Status) !void {
    var writer: std.Io.Writer = .fixed(buffer);
    try zoto.serialize(null, &writer, proto.Pack, pack, zoto_options);
    const bytes = writer.buffered();
    try conn.send(bytes);
    if (status) |s|
        s.addWire(bytes.len);
}

fn recvPack(conn: *Connection, buffer: []u8, status: ?*Status) !proto.Pack {
    const raw = try conn.recvBuf(buffer);
    if (status) |s|
        s.addWire(raw.len);
    var slice: []const u8 = raw;
    return try zoto.deserialize(null, &slice, proto.Pack, zoto_options);
}

pub fn pull(gpa: std.mem.Allocator, io: std.Io, conn: *Connection, dest: []const u8, decompress: bool, status: ?*Status) !void {
    _pull(
        gpa,
        io,
        conn,
        dest,
        decompress,
        status,
    ) catch |err| {
        if (status) |s| {
            s.err = err;
            s.done.store(true, .release);
        }
        return err;
    };
    if (status) |s|
        s.done.store(true, .release);
}

pub fn _pull(gpa: std.mem.Allocator, io: std.Io, conn: *Connection, dest: []const u8, decompress: bool, status: ?*Status) !void {
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, dest, .{});
    defer dir.close(io);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    var packer: Packer = .unpacker(dir);
    defer packer.deinit(gpa, io);
    const conn_buffer = try alloc.alloc(u8, Connection.max_packet_size);

    try sendPack(conn, conn_buffer, .{ .pull = .{
        .can_decompress = decompress,
    } }, status);

    const header = switch (try recvPack(conn, conn_buffer, status)) {
        .push => |h| h,
        else => return error.InvalidHeader,
    };

    var pressor: Pressor = if (header.compress)
        .init(try alloc.alloc(u8, Pressor.buffer_size))
    else
        undefined;
    const decompress_buffer: []u8 = if (header.compress)
        try alloc.alloc(u8, Pressor.chunk_size)
    else
        &.{};

    if (status) |s| {
        _ = s.total.fetchAdd(header.total_files, .monotonic);
        s.setCompressed(header.compress);
        s.reset(io);
    }

    pack: while (true) switch (try recvPack(conn, conn_buffer, status)) {
        .file => |file| {
            try packer.put(gpa, io, .{ .file = file });
            if (status) |s| {
                s.file_total.store(file.size, .monotonic);
                s.file_sent.store(0, .monotonic);
                _ = s.sent.fetchAdd(1, .monotonic);
            }
        },
        .end_file => try packer.put(gpa, io, .end_file),
        .folder => |folder| try packer.put(gpa, io, .{ .folder = folder }),
        .end_folder => try packer.put(gpa, io, .end_folder),
        .data => |bytes| {
            if (status) |s|
                s.add(io, bytes.len);
            try packer.put(gpa, io, .{ .data = bytes });
        },
        .compressed_data => |compressed| {
            if (!decompress or !header.compress)
                return error.CompressedData;

            var input: std.Io.Reader = .fixed(compressed);
            var output: std.Io.Writer = .fixed(decompress_buffer);
            try pressor.decompress(&input, &output);
            const bytes = output.buffered();
            try packer.put(gpa, io, .{ .data = bytes });
            if (status) |s|
                s.add(io, bytes.len);
        },
        .end => {
            try packer.put(gpa, io, .end);
            break :pack;
        },
        .pull, .push => return error.InvalidPack,
    };
}

pub fn push(gpa: std.mem.Allocator, io: std.Io, conn: *Connection, source: []const u8, compress: bool, status: ?*Status) !void {
    _push(
        gpa,
        io,
        conn,
        source,
        compress,
        status,
    ) catch |err| {
        if (status) |s| {
            s.err = err;
            s.done.store(true, .release);
        }
        return err;
    };
    if (status) |s|
        s.done.store(true, .release);
}

pub fn _push(gpa: std.mem.Allocator, io: std.Io, conn: *Connection, source: []const u8, allow_compress: bool, status: ?*Status) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const read_buffer = try alloc.alloc(u8, Packer.max_chunk_size);
    const send_buffer = try alloc.alloc(u8, Connection.max_packet_size);

    const dir = try std.Io.Dir.cwd().openDir(io, source, .{ .iterate = true });
    defer dir.close(io);

    const total_files: u64 = total_files: {
        var count_walker = try dir.walk(gpa);
        defer count_walker.deinit(io);
        var count: u64 = 0;
        while (try count_walker.next(io)) |entry|
            if (entry.kind == .file) {
                count += 1;
            };
        break :total_files count;
    };
    if (status) |s| {
        _ = s.total.fetchAdd(total_files, .monotonic);
        s.done.store(false, .release);
        s.reset(io);
    }

    var packer: Packer = try .packerTake(gpa, dir);
    defer packer.deinit(gpa, io);

    const header = switch (try recvPack(conn, send_buffer, status)) {
        .pull => |h| h,
        else => return error.InvalidHeader,
    };

    const compress = allow_compress and header.can_decompress;
    if (status) |s|
        s.setCompressed(compress);

    try sendPack(conn, send_buffer, .{ .push = .{
        .total_files = total_files,
        .compress = compress,
    } }, status);

    var pressor: Pressor = if (compress)
        .init(try alloc.alloc(u8, Pressor.buffer_size))
    else
        undefined;

    const compressed_buffer: []u8 = if (compress)
        try alloc.alloc(u8, Pressor.chunk_size)
    else
        &.{};

    while (try packer.get(gpa, io, read_buffer)) |pack| switch (pack) {
        .file => |file| {
            if (status) |s| {
                _ = s.sent.fetchAdd(1, .monotonic);
                s.file_total.store(file.size, .monotonic);
                s.file_sent.store(0, .monotonic);
            }
            try sendPack(conn, send_buffer, .{ .file = file }, status);
        },
        .end_file => try sendPack(conn, send_buffer, .end_file, status),
        .folder => |folder| try sendPack(conn, send_buffer, .{ .folder = folder }, status),
        .end_folder => try sendPack(conn, send_buffer, .end_folder, status),
        .data => |bytes| {
            const wire_pack: proto.Pack = if (compress) wire_pack: {
                var reader: std.Io.Reader = .fixed(bytes);
                var writer: std.Io.Writer = .fixed(compressed_buffer);
                if (pressor.compress(&reader, &writer)) |_| {
                    break :wire_pack if (writer.buffered().len < bytes.len)
                        .{ .compressed_data = writer.buffered() }
                    else
                        .{ .data = bytes };
                } else |err| if (err != error.WriteFailed)
                    return err
                else
                    break :wire_pack .{ .data = bytes };
            } else .{ .data = bytes };

            try sendPack(conn, send_buffer, wire_pack, status);
            if (status) |s|
                s.add(io, bytes.len);
        },
        .compressed_data, .end, .pull, .push => unreachable,
    };
    try sendPack(conn, send_buffer, .end, status);
}
