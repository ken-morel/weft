const std = @import("std");

const proto = @import("../domain/proto.zig");
const Weft = @import("../domain/Weft.zig");
const Remote = Weft.Remote;
const Connection = @import("../wire/Connection.zig");
const Packer = @import("../wire/Packer.zig");
const Pressor = @import("../wire/Pressor.zig");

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

    const speed_window_ms = 200;

    pub fn setCompressed(self: *@This(), value: ?bool) void {
        const raw: u8 = if (value) |v|
            if (v) 2 else 1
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
        self.speed.store(if (prev == 0) raw else (prev * 2 + raw) / 3, .monotonic);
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

pub fn pull(gpa: std.mem.Allocator, io: std.Io, conn: *Connection, dest: []const u8, decompress: bool, status: ?*Status) !void {
    _pull(gpa, io, conn, dest, decompress, status) catch |err| {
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
    defer packer.deinit(io);
    const pressor_buffer = try alloc.alloc(u8, Pressor.buffer_size);
    var pressor: Pressor = .init(pressor_buffer);
    const decompress_buffer = try alloc.alloc(u8, Pressor.chunk_size);

    const conn_buffer = try alloc.alloc(u8, Connection.max_packet_size);

    const pull_pkt = try std.fmt.bufPrint(
        conn_buffer,
        "pack{c}{s}",
        .{
            @backingInt(proto.Pack.pull),
            std.mem.asBytes(&proto.Pack.Pull{
                .can_decompress = decompress,
            }),
        },
    );
    try conn.send(pull_pkt);
    if (status) |s|
        s.addWire(pull_pkt.len);
    const header_bytes = try conn.recvBuf(conn_buffer);
    if (status) |s|
        s.addWire(header_bytes.len);
    if (header_bytes.len != 4 + 1 + @sizeOf(proto.Pack.Push) or
        !std.mem.eql(u8, header_bytes[0..4], "pack") or
        header_bytes[4] != @backingInt(proto.Pack.push))
        return error.InvalidHeader;

    var header: proto.Pack.Push = undefined;
    @memcpy(std.mem.asBytes(&header), header_bytes[5..]);

    if (status) |s| {
        _ = s.total.fetchAdd(header.total_files, .monotonic);
        s.setCompressed(header.compress);
        s.reset(io);
    }

    while (true) {
        const data = try conn.recvBuf(conn_buffer);
        if (status) |s|
            s.addWire(data.len);
        if (data.len < 5 or !std.mem.eql(u8, data[0..4], "pack"))
            return error.ExpectedPackHeader;

        switch (data[4]) {
            @backingInt(proto.PackType.header) => {
                if (data.len != 13)
                    return error.InvalidPack;
                if (status) |s| {
                    const total_files = std.mem.readInt(u64, data[5..13], .little);
                    _ = s.total.fetchAdd(total_files, .monotonic);
                }
            },
            @backingInt(proto.PackType.file) => {
                if (data.len <= 13)
                    return error.InvalidPack;
                const size = std.mem.readInt(u64, data[5..13], .little);
                try packer.put(io, .{ .file = data[13..] });
                if (status) |s| {
                    s.file_total.store(size, .monotonic);
                    s.file_sent.store(0, .monotonic);
                    _ = s.sent.fetchAdd(1, .monotonic);
                }
            },
            @backingInt(proto.PackType.folder) => try packer.put(io, .{ .folder = data[5..] }),
            @backingInt(proto.PackType.data) => {
                const bytes = data[5..];
                if (status) |s|
                    s.add(io, bytes.len);
                try packer.put(io, .{ .data = bytes });
            },
            @backingInt(proto.PackType.compressed_data) => {
                if (!decompress)
                    return error.CompressedData;

                const compressed = data[5..];
                var input: std.Io.Reader = .fixed(compressed);
                var output: std.Io.Writer = .fixed(decompress_buffer);
                try pressor.decompress(&input, &output);
                const bytes = output.buffered();
                try packer.put(io, .{ .data = bytes });
                if (status) |s|
                    s.add(io, bytes.len);
            },
            @backingInt(proto.PackType.end) => break,
            else => return error.InvalidPack,
        }
    }
}

pub fn push(gpa: std.mem.Allocator, io: std.Io, conn: *Connection, source: []const u8, compress: bool, status: ?*Status) !void {
    _push(gpa, io, conn, source, compress, status) catch |err| {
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
    const read_buffer = try alloc.alloc(u8, Connection.max_packet_size - 20);
    const send_buffer = try alloc.alloc(u8, Connection.max_packet_size);

    const dir = try std.Io.Dir.cwd().openDir(io, source, .{ .iterate = true });
    defer dir.close(io);

    const total_files: u64 = total_files: {
        var count_walker = try dir.walk(gpa);
        defer count_walker.deinit(io);
        var count: u32 = 0;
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

    var packer: Packer = try Packer.packerTake(
        gpa,
        dir,
    );
    defer packer.deinit(io);

    const header_bytes = try conn.recvBuf(read_buffer);
    if (status) |s|
        s.addWire(header_bytes.len);
    if (header_bytes.len != 4 + 1 + @sizeOf(proto.Pack.Pull) or
        !std.mem.eql(u8, header_bytes[0..4], "pack") or
        header_bytes[4] != @backingInt(proto.Pack.pull))
        return error.InvalidHeader;

    var header: proto.Pack.Pull = undefined;
    @memcpy(std.mem.asBytes(&header), header_bytes[5..]);

    const compress = allow_compress and header.can_decompress;
    if (status) |s|
        s.setCompressed(compress);

    const push_pkt = try std.fmt.bufPrint(
        send_buffer,
        "pack{c}{s}",
        .{
            @backingInt(proto.Pack.push),
            std.mem.asBytes(&proto.Pack.Push{
                .total_files = total_files,
                .compress = compress,
            }),
        },
    );
    try conn.send(push_pkt);
    if (status) |s|
        s.addWire(push_pkt.len);

    var pressor: Pressor = if (compress)
        .init(try alloc.alloc(u8, Pressor.buffer_size))
    else
        undefined;

    const compressed_buffer: []u8 = if (compress)
        try alloc.alloc(u8, Pressor.chunk_size)
    else
        &.{};

    while (try packer.get(io, read_buffer)) |pack| switch (pack) {
        .file => |path| {
            const fsize = fsize: {
                const f = try dir.openFile(io, path, .{ .mode = .read_only });
                defer f.close(io);
                break :fsize try f.length(io);
            };
            if (status) |s| {
                _ = s.sent.fetchAdd(1, .monotonic);
                s.file_total.store(fsize, .monotonic);
                s.file_sent.store(0, .monotonic);
            }
            var fsize_buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &fsize_buf, fsize, .little);
            const file_pkt = try std.fmt.bufPrint(send_buffer, "pack{c}{s}{s}", .{ @backingInt(proto.PackType.file), &fsize_buf, path });
            try conn.send(file_pkt);
            if (status) |s|
                s.addWire(file_pkt.len);
        },
        .folder => |path| {
            const folder_pkt = try std.fmt.bufPrint(send_buffer, "pack{c}{s}", .{ @backingInt(proto.PackType.folder), path });
            try conn.send(folder_pkt);
            if (status) |s|
                s.addWire(folder_pkt.len);
        },
        .data => |bytes| {
            const data, const is_compressed = if (compress) blk: {
                var reader: std.Io.Reader = .fixed(bytes);
                var writer: std.Io.Writer = .fixed(compressed_buffer);
                if (pressor.compress(&reader, &writer)) |_| {
                    if (writer.buffered().len < bytes.len)
                        break :blk .{ writer.buffered(), true }
                    else
                        break :blk .{ bytes, false };
                } else |err| {
                    if (err != error.WriteFailed)
                        return err;
                    break :blk .{ bytes, false };
                }
            } else .{ bytes, false };

            const data_pkt = try std.fmt.bufPrint(
                send_buffer,
                "pack{c}{s}",
                .{
                    if (is_compressed)
                        @backingInt(proto.PackType.compressed_data)
                    else
                        @backingInt(proto.PackType.data),
                    data,
                },
            );
            try conn.send(data_pkt);
            if (status) |s| {
                s.add(io, bytes.len);
                s.addWire(data_pkt.len);
            }
        },
    };
    const end_pkt = try std.fmt.bufPrint(send_buffer, "pack{c}", .{@backingInt(proto.PackType.end)});
    try conn.send(end_pkt);
    if (status) |s|
        s.addWire(end_pkt.len);
}
