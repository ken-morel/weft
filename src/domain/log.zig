const std = @import("std");
const builtin = @import("builtin");

pub const default_level: std.log.Level = switch (builtin.mode) {
    .debug => .debug,
    .safe, .fast, .small => .info,
};
pub var log_level: std.atomic.Value(u8) = .init(@backingInt(default_level));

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
