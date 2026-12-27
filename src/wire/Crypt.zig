const std = @import("std");
const XChaCha20Poly1305 = std.crypto.aead.chacha_poly.XChaCha20Poly1305;

const Crypt = @This();

const proto = @import("../domain/proto.zig");
pub const zoto = @import("zoto");
pub const Identity = @import("Identity.zig");
pub const Nonce = @import("Nonce.zig");

secret: [32]u8,
nonce: Nonce,

pub const packet_size = std.math.maxInt(u16);

pub fn init(secret: *const [32]u8, nonce: Nonce) @This() {
    return .{
        .secret = secret.*,
        .nonce = nonce,
    };
}

pub fn encrypt(self: *@This(), tag: *[16]u8, data: []u8) !void {
    return try self.encryptAad(tag, data, &.{});
}
pub fn encryptAad(self: *@This(), tag: *[16]u8, data: []u8, aad: []const u8) !void {
    if (data.len > packet_size)
        return error.MessageToLarge;
    const nonce = self.nonce.toBytes();
    try self.inc();
    XChaCha20Poly1305.encrypt(
        data,
        tag,
        data,
        aad,
        nonce,
        self.secret,
    );
}
pub fn decrypt(self: *@This(), tag: *[16]u8, data: []u8) !void {
    return try self.decryptAad(tag, data, &.{});
}
pub fn decryptAad(self: *@This(), tag: *[16]u8, data: []u8, aad: []const u8) !void {
    if (data.len > packet_size)
        return error.MessageToLarge;
    const nonce = self.nonce.toBytes();
    try self.inc();

    try XChaCha20Poly1305.decrypt(
        data,
        data,
        tag.*,
        aad,
        nonce,
        self.secret,
    );
}

pub fn inc(self: *@This()) !void {
    return try self.nonce.inc();
}
pub fn dec(self: *@This()) void {
    self.nonce.dec();
}

pub const magick: [4]u8 = "weft".*;

pub const ClientHello = extern struct {
    magic: [4]u8 = magick,
    client_public: [Identity.public_length]u8,
    client_temp_pub: [32]u8,
    client_nonce: [24]u8,
};

pub const ServerChallenge = extern struct {
    pub const Status = enum(u8) {
        ok = 0,
        unauthorized = 1,
        _,
    };

    status: Status,
    challenge: [32]u8,
    server_temp_pub: [32]u8,
    server_nonce: [24]u8,
    queue_size: u8,
    max_zockets: u16,
};

pub const ClientAuth = extern struct {
    signature: [Identity.signature_length]u8,
};

pub const SessionKeys = struct {
    c2s: Key,
    s2c: Key,
};

pub fn handshakeTranscript(hello: *const ClientHello, challenge: *const ServerChallenge) [32]u8 {
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
    hasher.update("weft-handshake-v1");
    hasher.update(std.mem.asBytes(hello));
    hasher.update(std.mem.asBytes(challenge));
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

pub fn deriveKeys(shared_secret: *const [32]u8, transcript: *const [32]u8) SessionKeys {
    const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
    const prk = Hkdf.extract(transcript, shared_secret);
    var c2s: Key = undefined;
    var s2c: Key = undefined;
    Hkdf.expand(&c2s, "weft-c2s-key", prk);
    Hkdf.expand(&s2c, "weft-s2c-key", prk);
    return .{
        .c2s = c2s,
        .s2c = s2c,
    };
}

pub const Key = [32]u8;

pub const stream_chunk_size: usize = 16 << 10;

pub const Writer = struct {
    inner: *std.Io.Writer,
    crypt: Crypt,
    interface: std.Io.Writer,
    err: ?anyerror = null,
    finished: bool = false,

    pub fn init(inner: *std.Io.Writer, crypt: Crypt, buffer: []u8) @This() {
        std.debug.assert(buffer.len > 0 and buffer.len <= stream_chunk_size);
        return .{
            .inner = inner,
            .crypt = crypt,
            .interface = .{
                .vtable = &.{ .drain = drain, .flush = flush },
                .buffer = buffer,
            },
        };
    }

    fn sendChunk(self: *@This(), plain: []u8) !void {
        if (plain.len == 0)
            return;
        if (self.finished)
            return error.WriteFailed;
        var hdr: [3]u8 = undefined;
        std.mem.writeInt(u16, hdr[0..2], @intCast(plain.len), .little);
        hdr[2] = 0;
        var tag: [16]u8 = undefined;
        try self.crypt.encryptAad(&tag, plain, &hdr);
        try self.inner.writeAll(&hdr);
        try self.inner.writeAll(plain);
        return try self.inner.writeAll(&tag);
    }

    pub fn finish(self: *@This()) !void {
        if (self.finished)
            return;
        if (self.interface.end > 0) {
            try self.sendChunk(self.interface.buffer[0..self.interface.end]);
            self.interface.end = 0;
        }
        self.finished = true;
        const hdr: [3]u8 = .{ 0, 0, 1 };
        var tag: [16]u8 = undefined;
        try self.crypt.encryptAad(&tag, &.{}, &hdr);
        try self.inner.writeAll(&hdr);
        try self.inner.writeAll(&tag);
        return try self.inner.flush();
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *@This() = @alignCast(@fieldParentPtr("interface", w));
        return self.drainInner(
            w,
            data,
            splat,
        ) catch |e| {
            self.err = e;
            return error.WriteFailed;
        };
    }

    fn drainInner(self: *@This(), w: *std.Io.Writer, data: []const []const u8, splat: usize) !usize {
        if (w.end > 0) {
            try self.sendChunk(w.buffer[0..w.end]);
            w.end = 0;
        }
        var packed_len: usize = 0;
        for (data, 0..) |slice, i| {
            const reps = if (i + 1 == data.len) splat else 1;
            for (0..reps) |_| {
                if (slice.len == 0 or packed_len == w.buffer.len)
                    break;
                const take = @min(slice.len, w.buffer.len - packed_len);
                @memcpy(w.buffer[packed_len .. packed_len + take], slice[0..take]);
                packed_len += take;
                if (take < slice.len)
                    break;
            }
            if (packed_len == w.buffer.len)
                break;
        }
        try self.sendChunk(w.buffer[0..packed_len]);
        return packed_len;
    }

    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *@This() = @alignCast(@fieldParentPtr("interface", w));
        try std.Io.Writer.defaultFlush(w);
        self.inner.flush() catch |e| {
            self.err = e;
            return error.WriteFailed;
        };
    }
};

pub const Reader = struct {
    inner: *std.Io.Reader,
    crypt: Crypt,
    chunk_buf: []u8,
    chunk_pos: usize = 0,
    chunk_len: usize = 0,
    interface: std.Io.Reader,
    err: ?anyerror = null,
    eof: bool = false,

    pub fn init(inner: *std.Io.Reader, crypt: Crypt, chunk_buf: []u8, read_buf: []u8) @This() {
        std.debug.assert(chunk_buf.len >= stream_chunk_size);
        return .{
            .inner = inner,
            .crypt = crypt,
            .chunk_buf = chunk_buf,
            .interface = .{
                .vtable = &.{ .stream = stream },
                .buffer = read_buf,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn readChunk(self: *@This()) !usize {
        if (self.eof)
            return error.EndOfStream;
        var hdr: [3]u8 = undefined;
        self.inner.readSliceAll(&hdr) catch |e| switch (e) {
            error.EndOfStream => return error.TruncatedStream,
            else => return e,
        };
        const len = std.mem.readInt(u16, hdr[0..2], .little);
        const flag = hdr[2];
        if (flag == 1) {
            if (len != 0)
                return error.InvalidChunkLength;
            var tag: [16]u8 = undefined;
            self.inner.readSliceAll(&tag) catch |e| switch (e) {
                error.EndOfStream => return error.TruncatedStream,
                else => return e,
            };
            try self.crypt.decryptAad(&tag, &.{}, &hdr);
            self.eof = true;
            return error.EndOfStream;
        }
        if (flag != 0 or len == 0 or len > self.chunk_buf.len)
            return error.InvalidChunkLength;
        const payload = self.chunk_buf[0..len];
        self.inner.readSliceAll(payload) catch |e| switch (e) {
            error.EndOfStream => return error.TruncatedStream,
            else => return e,
        };
        var tag: [16]u8 = undefined;
        self.inner.readSliceAll(&tag) catch |e| switch (e) {
            error.EndOfStream => return error.TruncatedStream,
            else => return e,
        };
        try self.crypt.decryptAad(&tag, payload, &hdr);
        return len;
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *@This() = @alignCast(@fieldParentPtr("interface", r));
        if (self.chunk_pos == self.chunk_len) {
            self.chunk_len = self.readChunk() catch |e| switch (e) {
                error.EndOfStream => return error.EndOfStream,
                else => {
                    self.err = e;
                    return error.ReadFailed;
                },
            };
            self.chunk_pos = 0;
        }
        const written = try w.write(limit.sliceConst(self.chunk_buf[self.chunk_pos..self.chunk_len]));
        self.chunk_pos += written;
        return written;
    }
};
