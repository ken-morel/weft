const std = @import("std");

const domain = @import("../domain/domain.zig");
const paths = @import("../domain/paths.zig");
const Glob = @import("Glob");
const race = @import("race");
const Compermit = @import("compermit").Compermit;

name: []const u8,

pub fn validatePattern(pattern: []const u8) !void {
    if (pattern.len == 0 or (pattern[0] == '@' and pattern.len == 1))
        return error.EmptyPattern;
    var pat = pattern;
    if (pat[0] == '@')
        pat = pat[1..];
    if (std.mem.eql(u8, pat, ".") or pat[0] == '.' or std.mem.indexOf(u8, pat, "..") != null)
        return error.InvalidPatternGlob;
    var pat_it = std.mem.splitScalar(u8, pat, '.');
    while (pat_it.next()) |part| {
        if (part.len == 0 and pat_it.rest().len != 0)
            return error.InvalidPatternGlob;
        if (!std.mem.eql(u8, part, "_"))
            for (part) |c|
                if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-')
                    return error.InvalidPatternChar;
    }
}
pub fn validateWorkspaceName(name: []const u8) !void {
    if (name.len == 0 or (name[0] == '@' and name.len == 1))
        return error.EmptyName;
    var nam = name;
    if (nam[0] == '@')
        nam = nam[1..];
    var nam_it = std.mem.splitScalar(u8, nam, '.');
    while (nam_it.next()) |part| {
        if (part.len == 0)
            return error.InvalidSegmentLength;
        if (std.mem.eql(u8, part, "_"))
            return error.InvalidChar;
        for (part) |c|
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-')
                return error.InvalidChar;
    }
}
pub inline fn matches(self: @This(), pattern: []const u8) bool {
    return patternMatches(self.name, pattern);
}
pub fn patternMatches(name: []const u8, pattern: []const u8) bool {
    validatePattern(pattern) catch return false;
    validateWorkspaceName(name) catch return false;

    if (isSystemWorkspaceName(name) != isSystemWorkspaceName(pattern))
        return false;

    if (std.mem.eql(u8, name, pattern))
        return true;

    const name_body = if (isSystemWorkspaceName(name)) name[1..] else name;
    const pat_body = if (isSystemWorkspaceName(pattern)) pattern[1..] else pattern;

    var name_it = std.mem.splitScalar(u8, name_body, '.');
    var pattern_it = std.mem.splitScalar(u8, pat_body, '.');
    while (pattern_it.next()) |papart|
        if (std.mem.eql(u8, papart, "_")) {
            if (name_it.next() == null)
                return false;
        } else if (std.mem.eql(u8, papart, "")) {
            return true;
        } else if (name_it.next()) |name_part| {
            if (!std.mem.eql(u8, name_part, papart))
                return false;
        } else return false;
    return name_it.next() == null;
}

pub inline fn isSystemWorkspaceName(name: []const u8) bool {
    return name.len > 0 and name[0] == '@';
}

pub fn exists(self: @This(), gpa: std.mem.Allocator, io: std.Io) !bool {
    const w = try gpa.print(paths.workspace, .{self.name});
    defer gpa.free(w);
    return if (std.Io.Dir.cwd().access(io, w, .{})) |_|
        true
    else |err| if (err == error.FileNotFound)
        false
    else
        err;
}

pub fn initUidCounter(gpa: std.mem.Allocator, io: std.Io, start: u32) !void {
    const cwd: std.Io.Dir = .cwd();
    const lock = try cwd.createFile(io, paths.weft_workspace_uid, .{
        .truncate = false,
        .read = true,
        .lock = .exclusive,
    });
    defer lock.close(io);

    var buf: [32]u8 = undefined;
    const len = try lock.readPositionalAll(io, &buf, 0);
    if (len > 0)
        return;

    const txt = try gpa.print("{d}", .{start});
    defer gpa.free(txt);
    try lock.writePositionalAll(io, txt, 0);
}

pub fn uid(self: @This(), gpa: std.mem.Allocator, io: std.Io) !u32 {
    const cwd: std.Io.Dir = .cwd();

    const lock = try cwd.createFile(io, paths.weft_workspace_uid, .{
        .truncate = false,
        .read = true,
        .lock = .exclusive,
    });
    defer lock.close(io);

    const uid_path = try gpa.print(paths.workspace_uid, .{self.name});
    defer gpa.free(uid_path);

    var uid_buf: [32]u8 = undefined;
    if (cwd.readFile(io, uid_path, &uid_buf)) |txt| {
        return try std.fmt.parseInt(
            u32,
            std.mem.trim(u8, txt, " \n\r"),
            10,
        );
    } else |e| if (e == error.FileNotFound) {
        var next_uid_buf: [32]u8 = undefined;
        const len = try lock.readPositionalAll(io, &next_uid_buf, 0);

        var next_uid: u32 = 60000;
        if (len > 0) {
            const clean_global = std.mem.trim(u8, next_uid_buf[0..len], " \n\r");
            next_uid = try std.fmt.parseInt(u32, clean_global, 10);
        }

        const new_next_uid_txt = try gpa.print("{d}", .{next_uid + 1});
        defer gpa.free(new_next_uid_txt);
        try lock.writePositionalAll(io, new_next_uid_txt, 0);

        const local_uid_txt = try gpa.print("{d}\n", .{next_uid});
        defer gpa.free(local_uid_txt);

        try race.writeFileAtomic(io, cwd, uid_path, local_uid_txt, .{ .replace = true });
        return next_uid;
    } else return e;
}

pub const Permissions = Compermit(enum(u16) {
    task_spawn,
    task_kill,
    task_logs,
    task_monitor,
    task_restart,

    artifact_push,
    artifact_pull,

    cache_push,
    cache_pull,

    create,
}, struct {
    pub const read = &.{ .task_logs, .task_monitor, .artifact_pull, .cache_pull };
    pub const deploy = &.{ .task_spawn, .task_logs, .task_monitor, .task_restart, .artifact_push, .artifact_pull, .cache_push, .cache_pull };
    pub const monitor = &.{.task_monitor};
}, struct {
    pub const sudo = &.{};
});
