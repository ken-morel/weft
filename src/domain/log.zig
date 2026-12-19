const std = @import("std");
const builtin = @import("builtin");

/// Runtime log level filter for `std.log`. Lower is more severe (`std.log.Level` order).
pub const Level = enum(u8) { err, warn, info, debug };
pub const default_level: Level = switch (builtin.mode) {
    .debug => .debug,
    .safe, .fast, .small => .info,
};
pub var log_level: std.atomic.Value(Level) = .init(default_level);

/// Install as `std_options.logFn`; filters on the runtime `log_level`.
pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) void {
    if (@backingInt(level) > @backingInt(log_level.load(.monotonic)))
        return;
    std.log.defaultLog(level, scope, fmt, args);
}
