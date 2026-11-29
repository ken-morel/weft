const std = @import("std");

const log = @import("../domain/log.zig").log;
const proto = @import("../domain/proto.zig");
const Task = @import("../domain/Task.zig");
const Term = @import("../domain/Term.zig");
const Weft = @import("../domain/Weft.zig");
const format_bytes = @import("../util/sizes.zig").format_bytes;
const Connection = @import("../wire/Connection.zig");
const Client = @import("Client.zig");
const client_remote = @import("Remote.zig");
const ClientInstall = @import("ClientInstall.zig");
const Deployment = @import("Deployment.zig");
const Project = @import("Project.zig");
const Remote = @import("Remote.zig");
const Step = @import("Step.zig");

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    project: Project,
    inst: ClientInstall,
    step: Step,
    deployment_spec: ?[]const u8,
    from: u64,
    env: ?*std.process.Environ.Map,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const dep_id = try project.resolve_deployment_id(io, deployment_spec);

    var deployment = project.load_deployment_leaky(gpa, alloc, io, dep_id) catch |err| {
        log(.follow, .err, "failed to load deployment: {any}", .{err});
        return err;
    };

    const remotes = try client_remote.resolve_remotes_leaky(gpa, alloc, io, deployment.config, inst, project);

    const pipeline_name = step.pipeline;
    const pipeline = deployment.config.get_pipeline(pipeline_name) orelse {
        log(.follow, .err, "pipeline '{s}' not found in deployment {s}", .{ pipeline_name, &deployment.id.to_string() });
        return error.InvalidPipeline;
    };

    const remote_name = if (std.mem.eql(u8, step.remote, "_"))
        for (deployment.artifacts) |art| {
            if (std.mem.eql(u8, art.pipeline, pipeline_name))
                break art.remote;
        } else for (deployment.running) |run_| {
            if (std.mem.eql(u8, run_.pipeline, pipeline_name))
                break run_.remote;
        } else if (deployment.config.select_remote_for(pipeline, "local")) |r| r.name else "local"
    else
        step.remote;

    const remote: *const Remote = for (remotes) |*rem| {
        if (std.mem.eql(u8, rem.name, remote_name))
            break rem;
    } else {
        log(.follow, .err, "remote '{s}' not found", .{remote_name});
        return error.InvalidRemote;
    };

    const key = try alloc.print("{s}.{s}", .{ remote_name, pipeline_name });

    const task_id: Task.Id = .{
        .workspace = deployment.config.workspace,
        .deployment = deployment.id,
        .pipeline = pipeline_name,
    };

    var offset: u64 = from;

    const buffer = try alloc.alloc(u8, Connection.max_packet_size);

    var clients: *Client.Manager = try .create(alloc, inst.identity, env);
    defer clients.destroy(io);

    var managed = clients.connect_blocking(
        io,
        remote.address,
    ) catch |e| {
        log(.follow, .err, "connection to remote '{s}' failed: {any}", .{ remote_name, e });
        return e;
    };
    defer managed.release(io);
    const client = managed.inner;

    var req_arena: std.heap.ArenaAllocator = .init(gpa);
    defer req_arena.deinit();
    const req_alloc = req_arena.allocator();

    var status: proto.task.poll.Status = null;
    const stdout: std.Io.File = .stdout();

    try stdout.writeStreamingAll(io, try alloc.print("{s} {s}", .{ "{", key }));

    try client.conn.send_object(buffer, proto.Request, .task_poll);

    while (true) : (_ = req_arena.reset(.retain_capacity)) {
        try client.conn.send_object(buffer, proto.task.poll.Req, .{
            .task = task_id,
            .logs_offset = offset,
        });

        const res = client.conn.recv_object(
            req_alloc,
            proto.R(proto.task.poll.Res),
        ) catch |e| {
            log(.follow, .err, "failed to receive poll reply: {any}", .{e});
            return e;
        };

        const data = res catch |e| {
            log(.follow, .err, "poll error from remote: {any}", .{e});
            return e;
        };

        if (data) |item| {
            status = item.status;
            const more = if (item.logs) |logs| logs: {
                try stdout.writeStreamingAll(io, logs.data);
                offset = logs.end_offset;
                break :logs logs.more;
            } else 0;
            if (more > 0)
                continue;
            if (status) |s| switch (s) {
                .done, .failed, .killed, .skipped, .frozen => break,
                else => {},
            };
        } else break;

        try std.Io.sleep(io, .fromSeconds(2), .awake);
    }

    if (status) |s| switch (s) {
        .harvesting, .done, .skipped => try stdout.writeStreamingAll(
            io,
            try alloc.print("{s} {s}", .{ "}", key }),
        ),
        .failed => try stdout.writeStreamingAll(
            io,
            try alloc.print("#.failed {s}", .{key}),
        ),
        .killed => try stdout.writeStreamingAll(
            io,
            try alloc.print("#.killed {s}", .{key}),
        ),

        .running, .preparing => {
            log(.follow, .err, "Task still running", .{});
            return error.TaskStillRunning;
        },
        .frozen => try stdout.writeStreamingAll(
            io,
            try alloc.print("- {s}", .{key}),
        ),
        .not_found => try stdout.writeStreamingAll(
            io,
            try alloc.print("#.not_found {s}", .{key}),
        ),
    };
}
