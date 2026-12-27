const std = @import("std");

pattern: []const u8,
negated: bool,
only_dir: bool,
anchored: bool,
base_dir: ?[]const u8,

pub fn parse(raw: []const u8, base_dir: ?[]const u8) @This() {
    var pattern = raw;

    const negated = pattern.len > 0 and pattern[0] == '!';
    if (negated)
        pattern = pattern[1..];

    const only_dir = pattern.len > 0 and pattern[pattern.len - 1] == '/';
    if (only_dir) pattern = pattern[0 .. pattern.len - 1];

    var anchored = false;
    if (std.mem.startsWith(u8, pattern, "/")) {
        anchored = true;
        pattern = pattern[1..];
    } else if (std.mem.startsWith(u8, pattern, "./")) {
        anchored = true;
        pattern = pattern[2..];
    } else if (std.mem.indexOfScalar(u8, pattern, '/') != null) {
        anchored = true;
    }

    if (pattern.len > 0 and pattern[0] == '/')
        pattern = pattern[1..];

    const norm_base_dir: ?[]const u8 = if (base_dir) |bd| blk: {
        const trimmed = if (bd.len > 0 and bd[bd.len - 1] == '/') bd[0 .. bd.len - 1] else bd;
        // "." or "" both mean current directory → no prefix restriction
        break :blk if (trimmed.len == 0 or std.mem.eql(u8, trimmed, ".")) null else trimmed;
    } else null;

    return .{
        .pattern = pattern,
        .negated = negated,
        .only_dir = only_dir,
        .anchored = anchored,
        .base_dir = norm_base_dir,
    };
}

pub fn match(self: @This(), path: []const u8, is_dir: bool) bool {
    if (self.only_dir and !is_dir) return false;

    var rel_path = path;
    if (std.mem.startsWith(u8, rel_path, "./")) rel_path = rel_path[2..];
    if (rel_path.len > 0 and rel_path[0] == '/') rel_path = rel_path[1..];

    if (self.base_dir) |bd| {
        if (!std.mem.startsWith(u8, rel_path, bd)) return false;
        const after = rel_path[bd.len..];
        if (after.len == 0)
            return false
        else if (after[0] == '/')
            rel_path = after[1..]
        else
            return false;
    }

    if (self.anchored) return globMatch(self.pattern, rel_path);

    var rest: []const u8 = rel_path;
    while (true) {
        if (globMatch(self.pattern, rest)) return true;
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return false;
        rest = rest[slash + 1 ..];
    }
}

fn globMatch(pat: []const u8, str: []const u8) bool {
    var p: usize = 0;
    var s: usize = 0;
    var star_p: ?usize = null;
    var star_s: usize = 0;
    var dstar_p: ?usize = null;
    var dstar_s: usize = 0;
    var dstar_slash: bool = false;

    while (s < str.len) {
        if (p + 1 < pat.len and pat[p] == '*' and pat[p + 1] == '*') {
            p += 2;
            const slash = p < pat.len and pat[p] == '/';
            if (slash)
                p += 1;
            dstar_p = p;
            dstar_s = s;
            dstar_slash = slash;
            star_p = null;
            continue;
        }
        if (p < pat.len and pat[p] == '*') {
            p += 1;
            star_p = p;
            star_s = s;
            continue;
        }
        if (p < pat.len and ((pat[p] == '?' and str[s] != '/') or pat[p] == str[s])) {
            if (str[s] == '/')
                star_p = null;
            p += 1;
            s += 1;
            continue;
        }
        if (star_p) |sp| {
            if (star_s < str.len and str[star_s] != '/') {
                star_s += 1;
                s = star_s;
                p = sp;
                continue;
            }
            star_p = null;
        }
        if (dstar_p) |dp| {
            if (dstar_slash) {
                const next_slash = std.mem.indexOfScalarPos(u8, str, dstar_s, '/') orelse return false;
                dstar_s = next_slash + 1;
            } else {
                dstar_s += 1;
            }
            s = dstar_s;
            p = dp;
            star_p = null;
            continue;
        }
        return false;
    }

    while (p < pat.len) {
        if (p + 1 < pat.len and pat[p] == '*' and pat[p + 1] == '*') {
            p += 2;
            if (p < pat.len and pat[p] == '/')
                p += 1;
        } else if (pat[p] == '*') {
            p += 1;
        } else return false;
    }

    return true;
}
