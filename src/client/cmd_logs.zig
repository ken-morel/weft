const std = @import("std");

const log = @import("../domain/log.zig").log;
const proto = @import("../domain/proto.zig");
const Connection = @import("../wire/Connection.zig");
const Client = @import("Client.zig");
const ClientInstall = @import("ClientInstall.zig");
const cmd_task = @import("cmd_task.zig");
const Project = @import("Project.zig");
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

    const target = try cmd_task.resolve_target_leaky(gpa, alloc, io, project, inst, step, deployment_spec, null);

    var offset: u64 = from;
    const buffer = try alloc.alloc(u8, Connection.max_packet_size);

    var clients: *Client.Manager = try .create(alloc, inst.identity, env);
    defer clients.destroy(io);

    var managed = clients.connect_blocking(io, target.remote.address) catch |e| {
        log(.follow, .err, "connection to remote '{s}' failed: {any}", .{ target.remote.name, e });
        return e;
    };
    defer managed.release(io);
    const client = managed.inner;

    var req_arena: std.heap.ArenaAllocator = .init(gpa);
    defer req_arena.deinit();
    const req_alloc = req_arena.allocator();

    var status: proto.task.poll.Status = null;
    const stdout: std.Io.File = .stdout();

    try stdout.writeStreamingAll(io, try alloc.print("{s} {s}", .{ "{", target.key }));

    try client.conn.send_object(buffer, proto.Request, .task_poll);
    defer {
        client.conn.send_object(buffer, proto.task.poll.Req, null) catch {};
        if (client.conn.recv_object_buf(buffer, proto.R(proto.task.poll.Res))) |res|
            _ = res catch {}
        else |_| {}
    }

    while (true) : (_ = req_arena.reset(.retain_capacity)) {
        try client.conn.send_object(buffer, proto.task.poll.Req, .{
            .task = target.task_id,
            .logs_offset = offset,
        });

        const res = client.conn.recv_object(req_alloc, proto.R(proto.task.poll.Res)) catch |e| {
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
            try alloc.print("{s} {s}", .{ "}", target.key }),
        ),
        .failed => try stdout.writeStreamingAll(
            io,
            try alloc.print("#.failed {s}", .{target.key}),
        ),
        .killed => try stdout.writeStreamingAll(
            io,
            try alloc.print("#.killed {s}", .{target.key}),
        ),
        .running, .preparing => {
            log(.follow, .err, "Task still running", .{});
            return error.TaskStillRunning;
        },
        .frozen => try stdout.writeStreamingAll(
            io,
            try alloc.print("- {s}", .{target.key}),
        ),
        .not_found => try stdout.writeStreamingAll(
            io,
            try alloc.print("#.not_found {s}", .{target.key}),
        ),
    };
}
