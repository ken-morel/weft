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

pub fn isValidHash(hash: []const u8) bool {
    if (hash.len != 32)
        return false;
    return for (hash) |c| {
        if (std.mem.indexOfScalar(u8, nix_base32_alphabet, c) == null)
            break false;
    } else true;
}

pub fn isValidPkgId(pkg_id: []const u8) bool {
    if (pkg_id.len < 32 or pkg_id.len > 255)
        return false;
    if (!isValidHash(pkg_id[0..32]))
        return false;
    if (pkg_id.len > 32 and pkg_id[32] != '-')
        return false;
    if (std.mem.indexOfAny(u8, pkg_id, &.{ '/', 0 }) != null)
        return false;
    if (std.mem.indexOf(u8, pkg_id, "..") != null)
        return false;
    return true;
}

pub fn isValidStorePath(store_path: []const u8) bool {
    const prefix = "/nix/store/";
    if (!std.mem.startsWith(u8, store_path, prefix))
        return false;
    return isValidPkgId(store_path[prefix.len..]);
}

pub fn isValidNarUrl(url: []const u8) bool {
    const prefix = "nar/";
    if (!std.mem.startsWith(u8, url, prefix))
        return false;
    const rest = url[prefix.len..];
    if (rest.len == 0 or std.mem.eql(u8, rest, ".") or std.mem.eql(u8, rest, ".."))
        return false;
    return std.mem.indexOfAny(u8, rest, &.{ '/', '\\', 0, '?', '#', ' ', '\t', '\r', '\n' }) == null;
}

pub fn parseNixSha256(encoded: []const u8) ?[32]u8 {
    if (std.mem.startsWith(u8, encoded, "sha256:")) {
        const digest = encoded["sha256:".len..];
        if (digest.len == 52) {
            var out: [32]u8 = @splat(0);
            for (0..digest.len) |i| {
                const c = digest[digest.len - 1 - i];
                const digit: u8 = @intCast(std.mem.indexOfScalar(u8, nix_base32_alphabet, c) orelse return null);
                const bit_pos = i * 5;
                const byte_idx = bit_pos / 8;
                const bit_idx: u3 = @intCast(bit_pos % 8);
                out[byte_idx] |= digit << bit_idx;
                if (bit_idx > 3) {
                    const overflow = digit >> @intCast(8 - @as(u4, bit_idx));
                    if (byte_idx + 1 < out.len)
                        out[byte_idx + 1] |= overflow
                    else if (overflow != 0)
                        return null;
                }
            }
            return out;
        }
        if (digest.len == 64) {
            var out: [32]u8 = undefined;
            _ = std.fmt.hexToBytes(&out, digest) catch return null;
            return out;
        }
        return null;
    }
    if (std.mem.startsWith(u8, encoded, "sha256-")) {
        const digest = encoded["sha256-".len..];
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(digest) catch return null;
        if (decoded_len != 32)
            return null;
        var out: [32]u8 = undefined;
        std.base64.standard.Decoder.decode(&out, digest) catch return null;
        return out;
    }
    return null;
}

pub fn parse(data: []const u8) ?@This() {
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
            result.file_size = std.fmt.parseInt(u64, v, 10) catch return null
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

    if (!isValidStorePath(result.store_path) or !isValidNarUrl(result.url))
        return null;
    if (result.nar_size == 0 or parseNixSha256(result.nar_hash) == null)
        return null;
    if (result.file_hash) |fh| {
        if (parseNixSha256(fh) == null)
            return null;
    } else if (result.compression.len != 0 and !std.mem.eql(u8, result.compression, "none"))
        return null;

    return result;
}

fn val(prefix: []const u8, line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, prefix))
        return null;
    return std.mem.trim(u8, line[prefix.len..], " \r");
}

pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
    gpa.free(self.raw);
    self.* = undefined;
}

pub fn fetch(gpa: std.mem.Allocator, client: *std.http.Client, hash: []const u8) !@This() {
    if (!isValidHash(hash))
        return error.InvalidHash;
    const url = try gpa.print("https://cache.nixos.org/{s}.narinfo", .{hash});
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
    return @This().parse(data) orelse error.InvalidNarInfo;
}

pub fn iterReferences(self: @This()) std.mem.SplitIterator(u8, .scalar) {
    return std.mem.splitScalar(u8, self.references, ' ');
}
