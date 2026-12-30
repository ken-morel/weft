const std = @import("std");

const Term = @import("../domain/Term.zig");
const Connection = @import("../wire/Connection.zig");
const Client = @import("Client.zig");
const ClientInstall = @import("ClientInstall.zig");
const cmd_check = @import("cmd_check.zig");
const Deployment = @import("Deployment.zig");
const Project = @import("Project.zig");
const runner = @import("runner.zig");
const src = @import("src.zig");
const Step = @import("Step.zig");

const log = std.log.scoped(.cmd_do);

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: Project,
    inst: ClientInstall,
    do: union(enum) {
        start: struct {
            targets: []const Step,
        },
        retry: Deployment.Id,
    },
    follow: bool,
    env: ?*std.process.Environ.Map,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var alloc = arena.allocator();

    try cmd_check.run(gpa, io, project, &inst);

    const config = try project.getConfigLeaky(alloc, io);

    var deployment = switch (do) {
        .start => |start| blk: {
            const owned_targets = try alloc.dupe(Step, start.targets);
            for (owned_targets) |*tgt|
                if (std.mem.eql(u8, tgt.mode, ""))
                    tgt.mode = config.defaultMode() orelse unreachable;
            const deployment = try Deployment.init(io, config, owned_targets);
            try deployment.save(io, project);
            log.info("starting deployment {s}", .{&deployment.id.toString()});
            break :blk deployment;
        },
        .retry => |id| blk: {
            log.info("resuming deployment {s}", .{&id.toString()});
            var deployment = try project.loadDeploymentLeaky(gpa, alloc, io, id);
            deployment.config = try project.getConfigLeaky(alloc, io);
            break :blk deployment;
        },
    };

    try src.createSourcesLeaky(
        gpa,
        alloc,
        io,
        term,
        inst,
        project,
        &deployment,
    );

    try runner.runDeploymentLeaky(
        gpa,
        alloc,
        io,
        term,
        project,
        inst,
        &deployment,
        follow,
        env,
    );
}
