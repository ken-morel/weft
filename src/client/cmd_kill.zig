const std = @import("std");

const log = @import("../domain/log.zig").log;
const proto = @import("../domain/proto.zig");
const Client = @import("Client.zig");
const ClientInstall = @import("ClientInstall.zig");
const cmd_task = @import("cmd_task.zig");
const Project = @import("Project.zig");
const Step = @import("Step.zig");

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    project: ?Project,
    inst: ClientInstall,
    step: Step,
    deployment_spec: ?[]const u8,
    workspace_override: ?[]const u8,
    env: ?*std.process.Environ.Map,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const target = try cmd_task.resolve_target_leaky(gpa, alloc, io, project, inst, step, deployment_spec, workspace_override);

    var clients: *Client.Manager = try .create(alloc, inst.identity, env);
    defer clients.destroy(io);

    const managed = clients.connect_blocking(io, target.remote.address) catch |err| {
        log(.kill, .err, "could not reach remote '{s}': {any}", .{ target.remote.name, err });
        return err;
    };
    defer managed.release(io);

    var send_buf: [256]u8 = undefined;
    try managed.inner.conn.send_object(&send_buf, proto.Request, .task_kill);
    try managed.inner.conn.send_object(&send_buf, proto.task.kill.Req, .{
        .workspace = target.task_id.workspace,
        .deployment = target.task_id.deployment,
        .pipeline = target.task_id.pipeline,
    });

    _ = try managed.inner.conn.recv_object(alloc, proto.R(proto.task.kill.Res)) catch |err| {
        log(.kill, .err, "remote failed to kill task: {any}", .{err});
        return err;
    };
}
