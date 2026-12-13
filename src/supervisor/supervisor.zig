const std = @import("std");

const DaemonInstall = @import("../daemon/DaemonInstall.zig");
const spawn_detach = @import("../domain/domain.zig").spawn_detach;
const Task = @import("../domain/Task.zig");
const World = @import("../daemon/World.zig");
const log = @import("../domain/log.zig").log;
pub const init = @import("init.zig");
pub const mount = @import("mount.zig");
pub const spawn = @import("spawn.zig");
pub const supervise = @import("supervise.zig");
pub const supervised = @import("supervised.zig");

pub fn spawn_supervisor(gpa: std.mem.Allocator, io: std.Io, id: Task.Id, isolate: DaemonInstall.Isolate, world: World) !void {
    const isolate_arg = try gpa.print("{d}", .{@backingInt(isolate)});
    defer gpa.free(isolate_arg);

    const path = try world.binary(gpa);

    defer gpa.free(path);

    try spawn_detach(io, .{
        .argv = &.{
            path,
            "supervisor",
            "supervise",
            id.workspace,
            id.pipeline,
            &id.deployment.to_string(),
            isolate_arg,
        },
    });
    log(.spawn_supervisor, .debug, "spawned: {s} supervisor supervise {s} {s} {s} {s}", .{ path, id.workspace, id.pipeline, &id.deployment.to_string(), isolate_arg });
}
