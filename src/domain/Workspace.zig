const std = @import("std");

const domain = @import("../domain/domain.zig");
const paths = @import("../domain/paths.zig");
const Glob = @import("../util/Glob.zig");
const Compermit = @import("../util/compermit.zig").Compermit;

name: []const u8,

pub fn validate_pattern(pattern: []const u8) !void {
    if (pattern.len == 0 or (pattern[0] == '@' and pattern.len == 1))
        return error.EmptyPattern;
    if (std.mem.eql(u8, pattern, "."))
        return error.InvalidPatternGlob;
    var pat = pattern;
    if (pat[0] == '@')
        pat = pat[1..];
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
pub fn validate_workspace_name(name: []const u8) !void {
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
    return pattern_matches(self.name, pattern);
}
pub fn pattern_matches(name: []const u8, pattern: []const u8) bool {
    validate_pattern(pattern) catch return false;
    validate_workspace_name(name) catch return false;

    if (is_system_workspace_name(name) != is_system_workspace_name(pattern))
        return false;

    if (std.mem.eql(u8, name, pattern))
        return true;

    const name_body = if (is_system_workspace_name(name)) name[1..] else name;
    const pat_body = if (is_system_workspace_name(pattern)) pattern[1..] else pattern;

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

pub inline fn is_system_workspace_name(name: []const u8) bool {
    return name.len > 0 and name[0] == '@';
}

pub fn exists(self: @This(), gpa: std.mem.Allocator, io: std.Io) !bool {
    const w = try gpa.print(paths.workspace, .{self.name});
    return if (std.Io.Dir.cwd().access(io, w, .{})) |_|
        true
    else |err| if (err == error.FileNotFound)
        false
    else
        err;
}

pub fn uid(self: @This(), gpa: std.mem.Allocator, io: std.Io) !u32 {
    const cwd: std.Io.Dir = .cwd();

    const lock = lock: {
        break :lock cwd.openFile(io, paths.weft_workspace_uid, .{
            .lock = .exclusive,
            .mode = .read_write,
        }) catch |err|
            if (err == error.FileNotFound)
                break :lock try cwd.createFile(io, paths.weft_workspace_uid, .{
                    .lock = .exclusive,
                    .read = true,
                })
            else
                return err;
    };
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

        try domain.write_file_atomic(io, cwd, uid_path, local_uid_txt, .{});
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
