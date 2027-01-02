const std = @import("std");

pub const max_size: usize = 1 << 20;
pub const nix_base32_alphabet = "0123456789abcdfghijklmnpqrsvwxyz";

raw: []const u8,
store_path: []const u8,
url: []const u8,
compression: []const u8,
file_hash: ?[]const u8 = null,
file_size: u64 = 0,
nar_hash: []const u8,
nar_size: u64 = 0,
references: []const u8 = "",
deriver: ?[]const u8 = null,
sig: ?[]const u8 = null,

pub const PackageHash = bitpack struct(u160) {
    inner: u160,

    pub fn parse(str: []const u8) !@This() {
        if (str.len != 32)
            return error.InvalidLength;
        var inner: u160 = 0;
        for (str, 0..) |c, i| {
            const digit: u160 = std.mem.indexOfScalar(
                u8,
                nix_base32_alphabet,
                c,
            ) orelse return error.InvalidHash;
            inner |= digit << @intCast(i * 5);
        }
        return .{ .inner = inner };
    }

    pub fn hex(self: @This()) [32]u8 {
        var hash: [32]u8 = undefined;
        for (&hash, 0..) |*d, i|
            d.* = nix_base32_alphabet[@as(usize, @intCast((self.inner >> @intCast(i * 5)) & 0x1F))];
        return hash;
    }

    pub fn eql(a: @This(), b: @This()) bool {
        return a.inner == b.inner;
    }

    pub fn format(self: @This(), w: *std.Io.Writer) !void {
        try w.writeAll(&self.hex());
    }
};

pub fn validatePkgId(pkg_id: []const u8) !void {
    if (pkg_id.len < 32 or pkg_id.len > 244)
        return error.InvalidLength;
    _ = try PackageHash.parse(pkg_id[0..32]);
    if (pkg_id.len > 32 and pkg_id[32] != '-')
        return error.MissingPackageHashSeperator;
    if (std.mem.indexOfAny(u8, pkg_id, "/\x00") != null or
        std.mem.indexOf(u8, pkg_id, "..") != null)
        return error.InvalidCharacter;
}

pub fn validateStorePath(store_path: []const u8) !void {
    if (std.mem.cutPrefix(u8, store_path, "/nix/store/")) |base|
        try validatePkgId(base)
    else
        return error.InvalidStorePath;
}

pub fn validateNarUrl(url: []const u8) !void {
    if (std.mem.cutPrefix(u8, url, "nar/")) |rest| {
        if (rest.len == 0 or std.mem.eql(u8, rest, ".") or std.mem.eql(u8, rest, ".."))
            return error.InvalidNarUrl;
        if (std.mem.indexOfAny(u8, rest, "/\\\x00?# \t\r\n") != null)
            return error.InvalidCharacter;
    } else return error.InvalidNarUrl;
}

pub fn parseNixSha256(encoded: []const u8) ![32]u8 {
    return if (std.mem.startsWith(u8, encoded, "sha256:")) digest: {
        const digest = encoded["sha256:".len..];
        if (digest.len == 52) {
            var out: [32]u8 = @splat(0);
            for (0..digest.len) |i| {
                const c = digest[digest.len - 1 - i];
                const digit: u8 = @intCast(std.mem.indexOfScalar(u8, nix_base32_alphabet, c) orelse return error.InvalidCharacter);
                const bit_pos = i * 5;
                const byte_idx = bit_pos / 8;
                const bit_idx: u3 = @intCast(bit_pos % 8);
                out[byte_idx] |= digit << bit_idx;
                if (bit_idx > 3) {
                    const overflow = digit >> @intCast(8 - @as(u4, bit_idx));
                    if (byte_idx + 1 < out.len)
                        out[byte_idx + 1] |= overflow
                    else if (overflow != 0)
                        return error.NixHashOverflow;
                }
            }
            break :digest out;
        } else if (digest.len == 64) {
            var out: [32]u8 = undefined;
            _ = try std.fmt.hexToBytes(&out, digest);
            break :digest out;
        } else return error.UnsupportedHash;
    } else if (std.mem.startsWith(u8, encoded, "sha256-")) b64: {
        const digest = encoded["sha256-".len..];
        const decoded_len = try std.base64.standard.Decoder.calcSizeForSlice(digest);
        if (decoded_len != 32)
            return error.InvalidB64HashLength;
        var out: [32]u8 = undefined;
        try std.base64.standard.Decoder.decode(&out, digest);
        break :b64 out;
    } else error.UnsupportedHash;
}

pub fn parse(data: []const u8) !@This() {
    var result: @This() = .{
        .raw = data,
        .store_path = "",
        .url = "",
        .compression = "",
        .nar_hash = "",
    };

    var iter = std.mem.splitScalar(u8, data, '\n');
    while (iter.next()) |line| {
        if (line.len == 0)
            continue;
        if (val("StorePath:", line)) |v|
            result.store_path = v
        else if (val("URL:", line)) |v|
            result.url = v
        else if (val("Compression:", line)) |v|
            result.compression = v
        else if (val("FileHash:", line)) |v|
            result.file_hash = v
        else if (val("FileSize:", line)) |v|
            result.file_size = std.fmt.parseInt(u64, v, 10) catch return error.InvalidFileSize
        else if (val("NarHash:", line)) |v|
            result.nar_hash = v
        else if (val("NarSize:", line)) |v|
            result.nar_size = std.fmt.parseInt(u64, v, 10) catch 0
        else if (val("References:", line)) |v|
            result.references = v
        else if (val("Deriver:", line)) |v|
            result.deriver = v
        else if (val("Sig:", line)) |v|
            result.sig = v;
    }
    if (result.file_hash) |fh|
        _ = try parseNixSha256(fh)
    else if (result.compression.len != 0 and !std.mem.eql(u8, result.compression, "none"))
        return error.MissingFileHash;
    try validateNarUrl(result.url);
    try validateStorePath(result.store_path);
    _ = try parseNixSha256(result.nar_hash);

    return if (result.nar_size == 0)
        error.InvalidNarSize
    else
        result;
}

fn val(prefix: []const u8, line: []const u8) ?[]const u8 {
    return if (std.mem.cutPrefix(u8, line, prefix)) |p|
        std.mem.trim(u8, p, " \r")
    else
        null;
}

pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
    gpa.free(self.raw);
    self.* = undefined;
}

pub fn fetch(gpa: std.mem.Allocator, client: *std.http.Client, hash: PackageHash) !@This() {
    const url = try gpa.print("https://cache.nixos.org/{s}.narinfo", .{&hash.hex()});
    defer gpa.free(url);

    var redirect_buf: [8 << 10]u8 = undefined;
    var transfer_buf: [4 << 10]u8 = undefined;

    var req = try client.request(.GET, try .parse(url), .{
        .redirect_behavior = @fromBackingInt(@intCast(5)),
    });
    defer req.deinit();

    try req.sendBodiless();

    var resp = try req.receiveHead(&redirect_buf);
    switch (resp.head.status) {
        .ok => {},
        else => return error.InvalidHttpResponse,
    }

    const data = try resp.reader(&transfer_buf).allocRemaining(gpa, .limited(max_size));
    errdefer gpa.free(data);
    return try @This().parse(data);
}

pub fn iterReferences(self: @This()) std.mem.SplitIterator(u8, .scalar) {
    return std.mem.splitScalar(u8, self.references, ' ');
}
