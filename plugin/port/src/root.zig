const std = @import("std");

const weft = @import("weft");

pub const manifest: weft.plugin.Manifest = .{
    .ports = 10,
    .queue_size = 2,
};

pub fn init(gpa: std.mem.Allocator, io: std.Io) !@This() {
    _ = gpa;
    _ = io;

    return .{};
}

pub fn handle_task_spawn(self: *@This(), spec: weft.Task.Spec) !void {
    _ = self;
    _ = spec;
}

pub fn handle_plugin_call(self: *@This(), ara: std.mem.Allocator, call: weft.proto.plugin.call.Req) weft.proto.plugin.call.Error!weft.proto.plugin.call.Res {
    _ = call;
    _ = ara;
    _ = self;
    return .{};
}
