const std = @import("std");

const log = @import("../domain/log.zig").log;
const proto = @import("../domain/proto.zig");
const Task = @import("../domain/Task.zig");
const Term = @import("../domain/Term.zig");
const argz = @import("../util/argz.zig");
const format_bytes = @import("../util/sizes.zig").format_bytes;
const wgraph = @import("../util/wgraph.zig");
const zoto = @import("../util/zoto.zig");
const Connection = @import("../wire/Connection.zig");
const Client = @import("Client.zig");
const ClientInstall = @import("ClientInstall.zig");
const Deployment = @import("Deployment.zig");
const Project = @import("Project.zig");
const Remote = @import("Remote.zig");
const runner = @import("runner.zig");
const Step = @import("Step.zig");

pub const ResolvedTarget = struct {
    remote: Remote,
    task_id: Task.Id,
    key: []const u8,
};

pub fn resolve_target_leaky(
    gpa: std.mem.Allocator,
    ara: std.mem.Allocator,
    io: std.Io,
    project: ?Project,
    inst: ClientInstall,
    step: Step,
    deployment_spec: ?[]const u8,
    workspace_override: ?[]const u8,
) !ResolvedTarget {
    if (project) |proj| {
        const parsed_dep: ?Deployment.Id = if (deployment_spec) |d|
            if (d.len == 8)
                Deployment.Id.parse(d) catch null
            else
                null
        else
            null;

        const dep_id: Deployment.Id = parsed_dep orelse
            try proj.resolve_deployment_id(io, deployment_spec);

        const maybe_dep: ?Deployment = proj.load_deployment_leaky(gpa, ara, io, dep_id) catch |err|
            if (err == error.DeploymentNotFound)
                null
            else
                return err;

        if (maybe_dep) |deployment| {
            const remotes = try Remote.resolve_remotes_leaky(gpa, ara, io, deployment.config, inst, proj);

            const remote_name = if (std.mem.eql(u8, step.remote, "_"))
                run_entry: for (deployment.running) |run_entry| {
                    if (std.mem.eql(u8, run_entry.pipeline, step.pipeline))
                        break :run_entry run_entry.remote;
                } else art: for (deployment.artifacts) |art| {
                    if (std.mem.eql(u8, art.pipeline, step.pipeline))
                        break :art art.remote;
                } else if (deployment.config.get_pipeline(step.pipeline)) |pl|
                    if (deployment.config.select_remote_for(pl, "local")) |r|
                        r.name
                    else
                        "local"
                else
                    "local"
            else
                step.remote;

            const remote: Remote = remote: {
                if (Step.is_valid_name(remote_name)) {
                    for (remotes) |rem|
                        if (std.mem.eql(u8, rem.name, remote_name))
                            break :remote rem;
                    log(.task, .err, "remote '{s}' not found", .{remote_name});
                    return error.RemoteNotFound;
                }
                break :remote .{
                    .name = remote_name,
                    .address = try .resolve_leaky(gpa, ara, io, remote_name, inst, proj),
                    .groups = "",
                };
            };

            const workspace = workspace_override orelse deployment.config.workspace;
            return .{
                .remote = remote,
                .task_id = .{
                    .workspace = workspace,
                    .deployment = dep_id,
                    .pipeline = step.pipeline,
                },
                .key = try ara.print("{s}.{s}", .{ remote.name, step.pipeline }),
            };
        }

        if (proj.get_config_leaky(ara, io)) |config| {
            const remotes = try Remote.resolve_remotes_leaky(gpa, ara, io, config, inst, proj);
            const remote_name = if (std.mem.eql(u8, step.remote, "_"))
                "local"
            else
                step.remote;

            const remote: Remote = remote: {
                if (Step.is_valid_name(remote_name)) {
                    for (remotes) |rem|
                        if (std.mem.eql(u8, rem.name, remote_name))
                            break :remote rem;
                    log(.task, .err, "remote '{s}' not found", .{remote_name});
                    return error.RemoteNotFound;
                }
                break :remote .{
                    .name = remote_name,
                    .address = try .resolve_leaky(gpa, ara, io, remote_name, inst, proj),
                    .groups = "",
                };
            };

            return .{
                .remote = remote,
                .task_id = .{
                    .workspace = workspace_override orelse config.workspace,
                    .deployment = dep_id,
                    .pipeline = step.pipeline,
                },
                .key = try ara.print("{s}.{s}", .{ remote.name, step.pipeline }),
            };
        } else |err| {
            if (workspace_override == null)
                return err;
        }
    }

    const workspace = workspace_override orelse {
        log(.task, .err, "not in a weft project; pass --workspace", .{});
        return error.MissingWorkspace;
    };
    const dep_str = deployment_spec orelse {
        log(.task, .err, "not in a weft project; pass --deployment", .{});
        return error.MissingDeployment;
    };
    const dep_id = try Deployment.Id.parse(dep_str);
    const remote_name = if (std.mem.eql(u8, step.remote, "_")) "local" else step.remote;

    const remote: Remote = remote: {
        if (Step.is_valid_name(remote_name)) {
            const remotes = try Remote.resolve_remotes_leaky(gpa, ara, io, null, inst, null);
            for (remotes) |rem|
                if (std.mem.eql(u8, rem.name, remote_name))
                    break :remote rem;
            log(.task, .err, "remote '{s}' not found", .{remote_name});
            return error.RemoteNotFound;
        }
        break :remote .{
            .name = remote_name,
            .address = try .resolve_leaky(gpa, ara, io, remote_name, inst, null),
            .groups = "",
        };
    };

    return .{
        .remote = remote,
        .task_id = .{
            .workspace = workspace,
            .deployment = dep_id,
            .pipeline = step.pipeline,
        },
        .key = try ara.print("{s}.{s}", .{ remote.name, step.pipeline }),
    };
}

pub fn spawn(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: Project,
    inst: ClientInstall,
    step: Step,
    deployment_spec: ?[]const u8,
    follow: bool,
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

    return try runner.run_task(alloc, io, term, project, inst, &deployment, step, follow, env);
}

const TaskMonitorRow = struct {
    pub const cell_status: wgraph.CellOptions = .{
        .col_size = 10,
    };
    pub const cell_ram: wgraph.CellOptions = .{
        .colors = &.{
            .{ -5, .bright_cyan },
            .{ -2, .cyan },
            .{ 0, .green },
            .{ 2, .yellow },
            .{ 5, .bright_red },
        },
    };
    pub const cell_swap: wgraph.CellOptions = cell_ram;
    pub const cell_io_rx: wgraph.CellOptions = .{
        .scale = .log,
        .range = .{ 100 * 1024, 200 * 1024 * 1024 },
        .colors = wgraph.Rate.cell_options.colors,
    };
    pub const cell_io_tx: wgraph.CellOptions = cell_io_rx;
    pub const cell_pids: wgraph.CellOptions = .{
        .colors = &.{
            .{ -10, .bright_cyan },
            .{ -2, .cyan },
            .{ 0, .green },
            .{ 2, .yellow },
            .{ 10, .bright_red },
        },
    };

    time: wgraph.Time,
    status: []const u8,
    cpu: wgraph.Percent,
    throt: wgraph.Percent,
    ram: wgraph.Usage,
    peak: wgraph.Bytes,
    swap: wgraph.Usage,
    io_rx: wgraph.Rate,
    io_tx: wgraph.Rate,
    pids: wgraph.Count,
};

pub fn monitor(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: ?Project,
    inst: ClientInstall,
    step: Step,
    deployment_spec: ?[]const u8,
    workspace_override: ?[]const u8,
    max_samples: ?u32,
    interval: argz.Duration,
    raw: bool,
    env: ?*std.process.Environ.Map,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const target = try resolve_target_leaky(gpa, alloc, io, project, inst, step, deployment_spec, workspace_override);

    var clients: *Client.Manager = try .create(alloc, inst.identity, env);
    defer clients.destroy(io);

    var managed = clients.connect_blocking(io, target.remote.address) catch |err| {
        log(.task_monitor, .err, "connection to remote '{s}' failed: {any}", .{ target.remote.name, err });
        return err;
    };
    defer managed.release(io);
    const client = managed.inner;

    const buffer = try alloc.alloc(u8, Connection.max_packet_size);
    const stdout: std.Io.File = .stdout();

    var footer_lines: u16 = 0;
    defer if (!raw) {
        term.clear_above(footer_lines);
        term.flush() catch {};
    };

    try client.conn.send_object(buffer, proto.Request, .task_poll);
    defer {
        client.conn.send_object(buffer, proto.task.poll.Req, null) catch {};
        if (client.conn.recv_object_buf(buffer, proto.R(proto.task.poll.Res))) |res|
            _ = res catch {}
        else |_| {}
    }

    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();

    var graph: wgraph.Graph(TaskMonitorRow) = .{};
    var lines_since_header: usize = 0;
    var samples_count: u32 = 0;
    var cached_limits: Task.Limits = .{};
    var prev_usage: ?Task.Usage = null;

    while (true) {
        defer _ = frame_arena.reset(.retain_capacity);

        try client.conn.send_object(buffer, proto.task.poll.Req, .{
            .task = target.task_id,
            .logs_offset = null,
            .include_limits = samples_count == 0,
        });

        const res = try client.conn.recv_object(frame_arena.allocator(), proto.R(proto.task.poll.Res));
        const maybe_item = try res;
        const item = maybe_item orelse return;

        if (item.limits) |lim|
            cached_limits = lim;

        samples_count += 1;

        const is_terminal = if (item.status) |s| switch (s) {
            .preparing, .running, .serving, .harvesting, .frozen => false,
            .done, .skipped, .failed, .killed, .not_found => true,
        } else true;

        if (raw) {
            var writer: std.Io.Writer = .fixed(buffer);
            try zoto.serialize(&writer, proto.task.poll.Res, item, .{ .header = true });
            try stdout.writeStreamingAll(io, writer.buffered());
            if (is_terminal)
                return;
            if (max_samples) |max|
                if (samples_count >= max)
                    return;
            try std.Io.sleep(io, .{ .nanoseconds = @max(interval.ns, 50 * std.time.ns_per_ms) }, .awake);
            continue;
        }

        term.clear_above(footer_lines);
        footer_lines = 0;

        const cpu_limit_pct: u16 = if (cached_limits.cpu_quota) |q|
            if (cached_limits.cpu_period > 0)
                @intCast(@max(1, (q * 100) / cached_limits.cpu_period))
            else
                100
        else
            100;

        if (samples_count == 1) banner: {
            if (term.is_tty)
                term.clear_line();
            term.styled(.bold, "task: ", .{});
            term.styled(Term.task_color(target.key), "{s}", .{target.key});
            term.styled(.dim, "   workspace: ", .{});
            term.print("{s}", .{target.task_id.workspace});
            term.styled(.dim, "   deployment: ", .{});
            term.println("{s}", .{&target.task_id.deployment.to_string()});
            break :banner;
        }

        const usage = item.usage orelse Task.Usage{ .time = std.Io.Clock.now(.real, io) };
        const deltas: struct { cpu_pct: u16, throt_pct: u16, io_rx: u64, io_tx: u64 } = deltas: {
            const pu = prev_usage orelse break :deltas .{ .cpu_pct = 0, .throt_pct = 0, .io_rx = 0, .io_tx = 0 };
            const dt_ns = usage.time.nanoseconds - pu.time.nanoseconds;
            if (dt_ns <= 0)
                break :deltas .{ .cpu_pct = 0, .throt_pct = 0, .io_rx = 0, .io_tx = 0 };
            const dt_usec: u64 = @intCast(@max(1, @divTrunc(dt_ns, std.time.ns_per_us)));
            const d_cpu = usage.cpu_usec -| pu.cpu_usec;
            const d_throt = usage.throttled_usec -| pu.throttled_usec;
            break :deltas .{
                .cpu_pct = @intCast(@min(9999, (d_cpu * 100) / dt_usec)),
                .throt_pct = @intCast(@min(100, (d_throt * 100) / dt_usec)),
                .io_rx = @intCast(@divTrunc(@as(i128, usage.io_read_bytes -| pu.io_read_bytes) * std.time.ns_per_s, dt_ns)),
                .io_tx = @intCast(@divTrunc(@as(i128, usage.io_write_bytes -| pu.io_write_bytes) * std.time.ns_per_s, dt_ns)),
            };
        };

        const status_str = if (item.status) |s| @tagName(s) else "unknown";
        graph.set(.{
            .time = .{ .inner = usage.time },
            .status = status_str,
            .cpu = .{ .val = deltas.cpu_pct, .limit = cpu_limit_pct },
            .throt = .{ .val = deltas.throt_pct },
            .ram = .{ .used = usage.memory_bytes, .total = cached_limits.memory_max },
            .peak = .{ .bytes = usage.memory_peak_bytes },
            .swap = .{ .used = usage.swap_bytes, .total = cached_limits.swap_max },
            .io_rx = .{ .bytes_per_sec = deltas.io_rx },
            .io_tx = .{ .bytes_per_sec = deltas.io_tx },
            .pids = .{ .val = usage.pids, .limit = cached_limits.pids_max },
        });

        var raw_term = term.terminal();
        const graph_opts: wgraph.Options = .{
            .term = &raw_term,
            .color = term.is_tty,
            .col_sep = " ",
        };

        if (samples_count == 1 or lines_since_header >= term.header_interval(footer_lines)) {
            if (term.is_tty)
                term.clear_line();
            try graph.header(io, graph_opts);
            lines_since_header = 0;
        }

        if (term.is_tty)
            term.clear_line();
        try graph.draw_row(io, graph_opts);
        lines_since_header += 1;

        if (term.is_tty) footer: {
            var lines: u16 = 0;
            term.rule(wgraph.Graph(TaskMonitorRow).width(graph_opts));
            lines += 1;

            term.clear_line();
            term.styled(.dim, "status: ", .{});
            term.print("{s}", .{status_str});
            term.styled(.dim, "   cpu total: ", .{});
            term.print("{d}ms (user {d}ms, sys {d}ms)", .{
                usage.cpu_usec / 1000,
                usage.user_usec / 1000,
                usage.system_usec / 1000,
            });
            if (usage.oom_kills > 0) {
                term.styled(.bright_red, "   oom kills: {d}", .{usage.oom_kills});
            }
            term.println("", .{});
            lines += 1;

            var mem_max_buf: [32]u8 = undefined;
            var mem_high_buf: [32]u8 = undefined;
            var swp_max_buf: [32]u8 = undefined;
            const mem_max_str = if (cached_limits.memory_max) |m| format_bytes(&mem_max_buf, m) catch "..." else "max";
            const mem_high_str = if (cached_limits.memory_high) |m| format_bytes(&mem_high_buf, m) catch "..." else "max";
            const swp_max_str = if (cached_limits.swap_max) |m| format_bytes(&swp_max_buf, m) catch "..." else "max";

            term.clear_line();
            term.styled(.dim, "limits: ", .{});
            if (cached_limits.cpu_quota != null)
                term.print("cpu {d}%", .{cpu_limit_pct})
            else
                term.print("cpu max", .{});
            term.styled(.dim, "   mem: ", .{});
            term.print("{s} (high {s})", .{ mem_max_str, mem_high_str });
            term.styled(.dim, "   swap: ", .{});
            term.print("{s}", .{swp_max_str});
            term.styled(.dim, "   pids: ", .{});
            if (cached_limits.pids_max) |pm|
                term.println("{d}", .{pm})
            else
                term.println("max", .{});
            lines += 1;

            footer_lines = lines;
            term.clear_to_end();
            break :footer;
        }

        try term.flush();

        if (item.usage) |u|
            prev_usage = u;

        if (is_terminal)
            return;
        if (max_samples) |max|
            if (samples_count >= max)
                return;

        try std.Io.sleep(io, .{ .nanoseconds = @max(interval.ns, 50 * std.time.ns_per_ms) }, .awake);
    }
}

pub fn kill(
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

    const target = try resolve_target_leaky(gpa, alloc, io, project, inst, step, deployment_spec, workspace_override);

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

    const res = managed.inner.conn.recv_object(alloc, proto.R(proto.task.kill.Res)) catch |err| {
        log(.kill, .err, "remote failed to kill task: {any}", .{err});
        return err;
    };
    _ = try res;
}

pub fn logs(
    gpa: std.mem.Allocator,
    io: std.Io,
    project: ?Project,
    inst: ClientInstall,
    step: Step,
    deployment_spec: ?[]const u8,
    workspace_override: ?[]const u8,
    from: u64,
    env: ?*std.process.Environ.Map,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const target = try resolve_target_leaky(gpa, alloc, io, project, inst, step, deployment_spec, workspace_override);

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
            const more = if (item.logs) |l| l: {
                try stdout.writeStreamingAll(io, l.data);
                offset = l.end_offset;
                break :l l.more;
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
        .running, .serving, .preparing => {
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
