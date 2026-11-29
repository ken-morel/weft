const std = @import("std");
const builtin = @import("builtin");

const Term = @import("Term.zig");

pub const Level = enum(u8) {
    trace,
    debug,
    info,
    warn,
    err,
};
pub const default_level: Level = switch (builtin.mode) {
    .debug => .debug,
    .safe, .fast, .small => .info,
};
pub var log_level: std.atomic.Value(Level) = .init(default_level);

pub fn log(comptime scope: @EnumLiteral(), comptime level: Level, comptime fmt: []const u8, args: anytype) void {
    if (@backingInt(level) < @backingInt(log_level.load(.monotonic)))
        return;
    const io = std.Options.debug_io;
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    var buffer: [1 << 5]u8 = undefined;

    const stderr = std.debug.lockStderr(&buffer).terminal();
    defer std.debug.unlockStderr();
    stderr.setColor(.bright_black) catch {};
    stderr.writer.writeAll("[") catch {};
    stderr.setColor(switch (level) {
        .err => .red,
        .warn => .yellow,
        .info => .green,
        .debug => .magenta,
        .trace => .cyan,
    }) catch {};
    stderr.writer.writeAll(@tagName(level)) catch {};
    stderr.setColor(.bold) catch {};
    stderr.setColor(.dim) catch {};
    stderr.writer.print("{any}", .{scope}) catch {};
    stderr.writer.print("] ", .{}) catch {};
    stderr.setColor(.reset) catch {};
    stderr.writer.print(fmt ++ "\n", args) catch {};
}
