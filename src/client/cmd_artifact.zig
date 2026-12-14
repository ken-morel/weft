const std = @import("std");

const log = @import("../domain/log.zig").log;
const proto = @import("../domain/proto.zig");
const Task = @import("../domain/Task.zig");
const Term = @import("../domain/Term.zig");
const Weft = @import("../domain/Weft.zig");
const Client = @import("Client.zig");
const client_remote = @import("Remote.zig");
const ClientInstall = @import("ClientInstall.zig");
const Deployment = @import("Deployment.zig");
const Project = @import("Project.zig");
const Remote = @import("Remote.zig");
const transfer = @import("transfer.zig");
const View = @import("View.zig");

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: Project,
    inst: ClientInstall,
    direction: enum { pull, push },
    name: []const u8,
    remote_name: []const u8,
    deployment_spec: ?[]const u8,
    env: ?*std.process.Environ.Map,
) !void {
    var clients: *Client.Manager = try .create(gpa, inst.identity, env);
    defer clients.destroy(io);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const dep_id = try project.resolveDeploymentId(io, deployment_spec);

    const config = try project.getConfigLeaky(alloc, io);
    const remotes = try client_remote.resolveRemotesLeaky(gpa, alloc, io, config, inst, project);
    const remote: *const Remote = for (remotes) |*rem| {
        if (std.mem.eql(u8, rem.name, remote_name))
            break rem;
    } else {
        log(.artifact, .err, "remote '{s}' not found", .{remote_name});
        return error.InvalidRemote;
    };

    const artifact_path = try project.artifactDirPath(gpa, io, dep_id, name);
    defer gpa.free(artifact_path);

    const task_id: Task.Id = .{
        .deployment = dep_id,
        .pipeline = name,
        .workspace = config.workspace,
    };

    var depl_buf = dep_id.toString();
    var view: View = .init(gpa, term, &depl_buf);
    defer view.deinit();

    const status: View.TransferItem.Status = if (direction == .pull) .pulling else .pushing;

    try view.setTransfer(io, name, remote_name, null, status, 0.0, null, null, null);

    var managed = clients.connectBlocking(
        io,
        remote.address,
    ) catch |err| {
        log(.artifact, .err, "connection to remote '{s}' failed: {any}", .{ remote_name, err });
        return err;
    };
    defer managed.release(io);
    const client = managed.inner;

    if (direction == .push) {
        std.Io.Dir.cwd().access(io, artifact_path, .{}) catch |err| {
            if (err == error.FileNotFound)
                log(.artifact, .err, "artifact '{s}' not found in deployment {s}", .{ name, &dep_id.toString() })
            else
                log(.artifact, .err, "artifact '{s}' cannot be read: {any}", .{ name, err });
            return err;
        };
        try transfer.pushDir(gpa, io, &client.conn, task_id, artifact_path, &view, remote_name, name, inst.config.compress);
    } else {
        transfer.pullDir(gpa, io, &client.conn, task_id, artifact_path, &view, remote_name, name, inst.config.decompress) catch |err| {
            if (err == error.ArtifactNotFound)
                log(.artifact, .err, "artifact '{s}' not found on remote '{s}'", .{ name, remote_name });
            return err;
        };
    }

    try view.setTransfer(io, name, remote_name, null, .ready, 1.0, null, null, null);

    term.success("Transferred {s}@{s}", .{ name, remote_name });
}

pub fn register(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: Project,
    name: []const u8,
    remote_name: []const u8,
    deployment_spec: ?[]const u8,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    if (!Weft.isValidArtifactName(name)) {
        log(.artifact, .err, "invalid artifact name '{s}'", .{name});
        return error.InvalidArtifactName;
    }

    const dep_id = try project.resolveDeploymentId(io, deployment_spec);
    const config = try project.getConfigLeaky(alloc, io);

    const remote = config.findRemote(remote_name) orelse {
        log(.artifact, .err, "remote '{s}' not found", .{remote_name});
        return error.InvalidRemote;
    };

    var deployment = try project.loadDeploymentLeaky(gpa, alloc, io, dep_id);
    try deployment.addArtifact(alloc, .{
        .remote = remote.name,
        .pipeline = if (config.getProducer(name)) |producer| producer.name else name,
        .name = name,
    });
    try deployment.save(io, project);

    const artifact_path = try project.artifactDirPath(gpa, io, dep_id, name);
    defer gpa.free(artifact_path);

    if (std.fs.path.dirname(artifact_path)) |parent|
        try std.Io.Dir.cwd().createDirPath(io, parent);

    term.println("{s}", .{artifact_path});
}

pub fn path(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: Project,
    name: []const u8,
    deployment_spec: ?[]const u8,
) !void {
    if (!Weft.isValidArtifactName(name)) {
        log(.artifact, .err, "invalid artifact name '{s}'", .{name});
        return error.InvalidArtifactName;
    }

    const dep_id = try project.resolveDeploymentId(io, deployment_spec);
    const artifact_path = try project.artifactDirPath(gpa, io, dep_id, name);
    defer gpa.free(artifact_path);

    term.println("{s}", .{artifact_path});
}
