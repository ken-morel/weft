const std = @import("std");

const log = @import("../domain/log.zig").log;
const Term = @import("../domain/Term.zig");
const ClientInstall = @import("ClientInstall.zig");
const Project = @import("Project.zig");
const runner = @import("runner.zig");
const Step = @import("Step.zig");

pub fn spawn(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: Project,
    inst: ClientInstall,
    step: Step,
    deployment_spec: ?[]const u8,
    env: ?*std.process.Environ.Map,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const config = try project.get_config_leaky(alloc, io);

    const dep_id = if (deployment_spec) |dep_str|
        project.find_deployment_id(io, dep_str) catch |err| {
            log(.spawn, .err, "deployment '{s}' not found or ambiguous: {any}", .{ dep_str, err });
            return error.InvalidDeploymentId;
        }
    else
        try project.latest_deployment_id(io) orelse {
            log(.spawn, .err, "no deployments found in weft/do", .{});
            return error.NoDeployments;
        };

    var deployment = try project.load_deployment_leaky(gpa, alloc, io, dep_id);
    deployment.config = config;

    return runner.run_task(alloc, io, term, project, inst, &deployment, step, env);
}
