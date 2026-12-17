const std = @import("std");

const plugin = @import("weft").plugin;

pub const manifest: plugin.Manifest = .{
    .ports = 10,
    .queue_size = 2,
};

pub fn init(gpa: std.mem.Allocator, io: std.Io) !@This() {
    _ = gpa;
    _ = io;

    return .{};
}

pub fn handle_task_spawn(self: *@This()) !void {
    _ = self;
}

pub fn handle_plugin_call(self: *@This()) !void {
    _ = self;
}
