const std = @import("std");
const builtin = @import("builtin");

pub const Level = enum(u2) {
    err = @backingInt(std.log.Level.err),
    warn = @backingInt(std.log.Level.warn),
    info = @backingInt(std.log.Level.info),
    debug = @backingInt(std.log.Level.debug),
};

pub const default_level: Level = switch (builtin.mode) {
    .debug => .debug,
    .safe, .fast, .small => .info,
};
pub var log_level: std.atomic.Value(u8) = .init(@backingInt(default_level));

pub var cli_override: bool = false;

pub fn setLevel(level: Level) void {
    log_level.store(@backingInt(level), .monotonic);
}

pub fn parseCliPrefix(arg: []const u8) ?Level {
    return if (std.mem.eql(u8, arg, ".debug"))
        .debug
    else if (std.mem.eql(u8, arg, ".info"))
        .info
    else if (std.mem.eql(u8, arg, ".warn"))
        .warn
    else if (std.mem.eql(u8, arg, ".err"))
        .err
    else
        null;
}

pub fn cliPrefix(level: Level) [:0]const u8 {
    return switch (level) {
        .debug => ".debug",
        .info => ".info",
        .warn => ".warn",
        .err => ".err",
    };
}

pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) void {
    if (@backingInt(level) > log_level.load(.monotonic))
        return;
    std.log.defaultLog(level, scope, fmt, args);
}
