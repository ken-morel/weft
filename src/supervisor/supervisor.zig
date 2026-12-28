const std = @import("std");

const DaemonInstall = @import("../daemon/DaemonInstall.zig");
const spawnDetach = @import("../domain/domain.zig").spawnDetach;
const Task = @import("../domain/Task.zig");
const World = @import("../daemon/World.zig");
const log = std.log.scoped(.spawnSupervisor);
pub const init = @import("init.zig");
pub const mount = @import("mount.zig");
pub const spawn = @import("spawn.zig");
pub const supervise = @import("supervise.zig");
pub const supervised = @import("supervised.zig");

pub fn spawnSupervisor(gpa: std.mem.Allocator, io: std.Io, id: Task.Id, isolate: DaemonInstall.Isolate, max_nix_downloads: u8, keep_nar: bool, world: World) !void {
    const isolate_arg = try gpa.print("{d}", .{@backingInt(isolate)});
    defer gpa.free(isolate_arg);
    const nix_dl_arg = try gpa.print("{d}", .{@max(1, max_nix_downloads)});
    defer gpa.free(nix_dl_arg);
    const keep_nar_arg = if (keep_nar) "true" else "false";

    const path = try world.binary(gpa);
    defer gpa.free(path);

    try spawnDetach(io, .{
        .argv = &.{
            path,
            "supervisor",
            "supervise",
            id.workspace,
            id.pipeline,
            &id.deployment.toString(),
            isolate_arg,
            nix_dl_arg,
            keep_nar_arg,
        },
    });
    log.debug("spawned: {s} supervisor supervise {s} {s} {s} {s} {s} {s}", .{ path, id.workspace, id.pipeline, &id.deployment.toString(), isolate_arg, nix_dl_arg, keep_nar_arg });
}
