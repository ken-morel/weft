const std = @import("std");

const argz = @import("argz");
const formatBytes = @import("sizes").formatBytes;
const formatDuration = @import("sizes").formatDuration;
const wgraph = @import("wgraph");
const zoto = @import("zoto");

const proto = @import("../domain/proto.zig");
const Task = @import("../domain/Task.zig");
const Term = @import("../domain/Term.zig");
const Connection = @import("../wire/Connection.zig");
const Client = @import("Client.zig");
const ClientInstall = @import("ClientInstall.zig");
const cmd_check = @import("cmd_check.zig");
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

pub fn resolveTargetLeaky(
    gpa: std.mem.Allocator,
    ara: std.mem.Allocator,
    io: std.Io,
    project: ?Project,
    inst: ClientInstall,
    step: Step,
    deployment_spec: ?[]const u8,
    workspace_override: ?[]const u8,
) !ResolvedTarget {
    const log = std.log.scoped(.task);
    if (project) |proj| {
        const parsed_dep: ?Deployment.Id = if (deployment_spec) |d|
            if (d.len == 8)
                Deployment.Id.parse(d) catch null
            else
                null
        else
            null;

        const dep_id: Deployment.Id = parsed_dep orelse if (deployment_spec) |_|
            try proj.resolveDeploymentId(io, deployment_spec)
        else
            try proj.latestDeploymentIdForStep(gpa, io, step) orelse {
                log.err("no deployments found", .{});
                return error.NoDeployments;
            };

        const maybe_dep: ?Deployment = proj.loadDeploymentLeaky(gpa, ara, io, dep_id) catch |err|
            if (err == error.DeploymentNotFound)
                null
            else
                return err;

        if (maybe_dep) |deployment| {
            const remotes = try Remote.resolveRemotesLeaky(gpa, ara, io, deployment.config, inst, proj);

            const remote_name = if (std.mem.eql(u8, step.remote, "_"))
                deployment.remoteForPipeline(step.pipeline) orelse
                    if (deployment.config.getPipeline(step.pipeline)) |pl|
                        if (deployment.config.selectRemoteFor(pl, "local")) |r|
                            r.name
                        else
                            "local"
                    else
                        "local"
            else
                step.remote;

            const remote: Remote = remote: {
                if (Step.isValidName(remote_name)) {
                    for (remotes) |rem|
                        if (std.mem.eql(u8, rem.name, remote_name))
                            break :remote rem;
                    log.err("remote '{s}' not found", .{remote_name});
                    return error.RemoteNotFound;
                }
                break :remote .{
                    .name = remote_name,
                    .address = try .resolveLeaky(gpa, ara, io, remote_name, inst, proj),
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

        if (proj.getConfigLeaky(ara, io)) |config| {
            const remotes = try Remote.resolveRemotesLeaky(gpa, ara, io, config, inst, proj);
            const remote_name = if (std.mem.eql(u8, step.remote, "_"))
                "local"
            else
                step.remote;

            const remote: Remote = remote: {
                if (Step.isValidName(remote_name)) {
                    for (remotes) |rem|
                        if (std.mem.eql(u8, rem.name, remote_name))
                            break :remote rem;
                    log.err("remote '{s}' not found", .{remote_name});
                    return error.RemoteNotFound;
                }
                break :remote .{
                    .name = remote_name,
                    .address = try .resolveLeaky(gpa, ara, io, remote_name, inst, proj),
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
            if (err != error.ConfigNotFound or workspace_override == null)
                return err;
        }
    }

    const workspace = workspace_override orelse {
        log.err("not in a weft project; pass --workspace", .{});
        return error.MissingWorkspace;
    };
    const dep_str = deployment_spec orelse {
        log.err("not in a weft project; pass --deployment", .{});
        return error.MissingDeployment;
    };
    const dep_id = try Deployment.Id.parse(dep_str);
    const remote_name = if (std.mem.eql(u8, step.remote, "_")) "local" else step.remote;

    const remote: Remote = remote: {
        if (Step.isValidName(remote_name)) {
            const remotes = try Remote.resolveRemotesLeaky(gpa, ara, io, null, inst, null);
            for (remotes) |rem|
                if (std.mem.eql(u8, rem.name, remote_name))
                    break :remote rem;
            log.err("remote '{s}' not found", .{remote_name});
            return error.RemoteNotFound;
        }
        break :remote .{
            .name = remote_name,
            .address = try .resolveLeaky(gpa, ara, io, remote_name, inst, null),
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
    _step: Step,
    deployment_spec: ?[]const u8,
    follow: bool,
    env: ?*std.process.Environ.Map,
) !void {
    const log = std.log.scoped(.spawn);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    try cmd_check.run(gpa, io, project, &inst);

    const config = try project.getConfigLeaky(alloc, io);
    var step = _step;
    if (step.modeUnresolved())
        step.mode = config.defaultMode() orelse unreachable;

    const dep_id = if (deployment_spec) |dep_str|
        project.findDeploymentId(io, dep_str) catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            log.err("deployment '{s}' not found or ambiguous: {any}", .{ dep_str, err });
            return error.InvalidDeploymentId;
        }
    else
        try project.latestDeploymentId(io) orelse {
            log.err("no deployments found in weft/do", .{});
            return error.NoDeployments;
        };

    var deployment = try project.loadDeploymentLeaky(gpa, alloc, io, dep_id);
    deployment.config = config;

    return try runner.runTaskLeaky(gpa, alloc, io, term, project, inst, &deployment, step, follow, env);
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
    const log = std.log.scoped(.task_monitor);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const target = try resolveTargetLeaky(gpa, alloc, io, project, inst, step, deployment_spec, workspace_override);

    var clients: *Client.Manager = try .create(gpa, inst.identity, env);
    defer clients.destroy(io);
    clients.inst = inst;
    clients.project = project;

    const buffer = try alloc.alloc(u8, Connection.max_packet_size);
    const stdout: std.Io.File = .stdout();

    var footer_lines: u16 = 0;
    defer if (!raw) {
        term.clearAbove(footer_lines);
        term.flush() catch {};
    };

    var maybe_conn: ?Client.Connection = null;
    defer if (maybe_conn) |*c| {
        c.sendObject(buffer, proto.task.poll.Req, null) catch {};
        _ = c.recvObjectBuf(buffer, proto.Rm(proto.task.poll.Res)) catch {};
        c.deinit();
    };

    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();

    var graph: wgraph.WGraph(TaskMonitorRow) = .{};
    var lines_since_header: usize = 0;
    var samples_count: u32 = 0;
    var cached_limits: Task.Limits = .{};
    var cached_info: ?proto.task.poll.Info = null;
    var prev_usage: ?Task.Usage = null;

    while (true) {
        defer _ = frame_arena.reset(.retain_capacity);

        const conn = if (maybe_conn) |*c| c else conn: {
            var new_conn = clients.connect(io, target.remote.address) catch |err| {
                if (err == error.Canceled or err == error.OutOfMemory)
                    return err;
                log.warn("connection to remote '{s}' failed ({s}), retrying...", .{ target.remote.name, @errorName(err) });
                try std.Io.sleep(io, .fromSeconds(2), .awake);
                continue;
            };
            new_conn.sendObject(buffer, proto.Request, .task_poll) catch |err| {
                new_conn.deinit();
                clients.disconnect(io, target.remote.address);
                if (err == error.Canceled or err == error.OutOfMemory)
                    return err;
                log.warn("lost connection to remote '{s}' ({s}), retrying...", .{ target.remote.name, @errorName(err) });
                try std.Io.sleep(io, .fromSeconds(2), .awake);
                continue;
            };
            maybe_conn = new_conn;
            break :conn &(maybe_conn orelse unreachable);
        };

        conn.sendObject(buffer, proto.task.poll.Req, .{
            .task = target.task_id,
            .logs_offset = null,
            .include_limits = samples_count == 0,
            .include_info = cached_info == null,
        }) catch |err| {
            conn.deinit();
            maybe_conn = null;
            clients.disconnect(io, target.remote.address);
            if (err == error.Canceled or err == error.OutOfMemory)
                return err;
            log.warn("lost connection to remote '{s}' ({s}), retrying...", .{ target.remote.name, @errorName(err) });
            try std.Io.sleep(io, .fromSeconds(2), .awake);
            continue;
        };

        const res = conn.recvObject(frame_arena.allocator(), proto.Rm(proto.task.poll.Res)) catch |err| {
            conn.deinit();
            maybe_conn = null;
            clients.disconnect(io, target.remote.address);
            if (err == error.Canceled or err == error.OutOfMemory)
                return err;
            log.warn("lost connection to remote '{s}' ({s}), retrying...", .{ target.remote.name, @errorName(err) });
            try std.Io.sleep(io, .fromSeconds(2), .awake);
            continue;
        };
        const item = switch (res) {
            .ok => |v| v orelse return,
            .err => |err| {
                err.log(log, "Task poll failed");
                return error.PollFailed;
            },
        };

        if (item.limits) |lim|
            cached_limits = lim;
        if (item.info) |inf| {
            cached_info = .{
                .world = inf.world,
                .daemon_version = try alloc.dupe(u8, inf.daemon_version),
                .started = inf.started,
                .timeout = inf.timeout,
                .mode = try alloc.dupe(u8, inf.mode),
                .is_service = inf.is_service,
                .restartable = inf.restartable,
            };
        }

        samples_count += 1;

        const is_terminal = if (item.status) |s| switch (s) {
            .preparing, .running, .serving, .harvesting, .frozen => false,
            .done, .skipped, .failed, .killed, .not_found => true,
        } else true;

        if (raw) {
            var writer: std.Io.Writer = .fixed(buffer);
            try zoto.serialize(null, &writer, proto.task.poll.Res, item, .{ .header = true });
            try stdout.writeStreamingAll(io, writer.buffered());
            if (is_terminal)
                return;
            if (max_samples) |max|
                if (samples_count >= max)
                    return;
            try std.Io.sleep(io, .{ .nanoseconds = @max(interval.ns, 50 * std.time.ns_per_ms) }, .awake);
            continue;
        }

        term.clearAbove(footer_lines);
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
                term.clearLine();
            term.styled(.bold, "task: ", .{});
            term.styled(Term.taskColor(target.key), "{s}", .{target.key});
            term.styled(.dim, "   workspace: ", .{});
            term.print("{s}", .{target.task_id.workspace});
            term.styled(.dim, "   deployment: ", .{});
            term.print("{s}", .{&target.task_id.deployment.toString()});
            if (cached_info) |inf| {
                if (inf.mode.len > 0) {
                    term.styled(.dim, "   mode: ", .{});
                    term.print("{s}", .{inf.mode});
                }
                if (inf.daemon_version.len > 0) {
                    term.styled(.dim, "   weft: ", .{});
                    term.print("{s}", .{inf.daemon_version});
                }
                if (inf.world) |w| {
                    term.styled(.dim, "   world: ", .{});
                    term.print("{s}", .{&w.toString()});
                }
            }
            term.println("", .{});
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

        if (samples_count == 1 or lines_since_header >= term.headerInterval(footer_lines)) {
            if (term.is_tty)
                term.clearLine();
            try graph.header(io, graph_opts);
            lines_since_header = 0;
        }

        if (term.is_tty)
            term.clearLine();
        try graph.drawRow(io, graph_opts);
        lines_since_header += 1;

        if (term.is_tty) footer: {
            var lines: u16 = 0;
            term.rule(wgraph.WGraph(TaskMonitorRow).width(graph_opts));
            lines += 1;

            var cpu_tot_buf: [32]u8 = undefined;
            var cpu_usr_buf: [32]u8 = undefined;
            var cpu_sys_buf: [32]u8 = undefined;
            term.clearLine();
            term.styled(.dim, "status: ", .{});
            if (item.status_time) |st_time| {
                const age_ns = usage.time.nanoseconds - st_time.nanoseconds;
                if (age_ns >= 0) {
                    var age_buf: [32]u8 = undefined;
                    term.print("{s} ({s})", .{ status_str, formatDuration(&age_buf, age_ns) });
                } else term.print("{s}", .{status_str});
            } else term.print("{s}", .{status_str});
            term.styled(.dim, "   cpu total: ", .{});
            term.print("{s} (user {s}, sys {s})", .{
                formatDuration(&cpu_tot_buf, @as(i96, usage.cpu_usec) * std.time.ns_per_us),
                formatDuration(&cpu_usr_buf, @as(i96, usage.user_usec) * std.time.ns_per_us),
                formatDuration(&cpu_sys_buf, @as(i96, usage.system_usec) * std.time.ns_per_us),
            });
            if (usage.oom_kills > 0) {
                term.styled(.bright_red, "   oom kills: {d}", .{usage.oom_kills});
            }
            term.println("", .{});
            lines += 1;

            var mem_max_buf: [32]u8 = undefined;
            var mem_high_buf: [32]u8 = undefined;
            var swp_max_buf: [32]u8 = undefined;
            const mem_max_str = if (cached_limits.memory_max) |m| formatBytes(&mem_max_buf, m) catch "..." else "max";
            const mem_high_str = if (cached_limits.memory_high) |m| formatBytes(&mem_high_buf, m) catch "..." else "max";
            const swp_max_str = if (cached_limits.swap_max) |m| formatBytes(&swp_max_buf, m) catch "..." else "max";

            term.clearLine();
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

            if (cached_info) |inf| {
                term.clearLine();
                term.styled(.dim, "info: ", .{});
                if (inf.started) |started| {
                    const up_ns = usage.time.nanoseconds - started.nanoseconds;
                    if (up_ns >= 0) {
                        var up_buf: [32]u8 = undefined;
                        term.print("up:{s}", .{formatDuration(&up_buf, up_ns)});
                    } else term.print("up:-", .{});
                } else term.print("up:-", .{});
                term.styled(.dim, "   timeout: ", .{});
                if (inf.timeout) |to| {
                    var to_buf: [32]u8 = undefined;
                    term.print("{s}", .{formatDuration(&to_buf, @as(i96, to) * std.time.ns_per_s)});
                } else term.print("none", .{});
                if (inf.is_service)
                    term.print("   service", .{});
                if (inf.restartable)
                    term.print("   restartable", .{});
                term.println("", .{});
                lines += 1;
            }

            footer_lines = lines;
            term.clearToEnd();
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
    const log = std.log.scoped(.kill);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const target = try resolveTargetLeaky(gpa, alloc, io, project, inst, step, deployment_spec, workspace_override);

    var clients: *Client.Manager = try .create(gpa, inst.identity, env);
    defer clients.destroy(io);
    clients.inst = inst;
    clients.project = project;

    var conn = clients.connect(io, target.remote.address) catch |err| {
        log.err("could not reach remote '{s}': {any}", .{ target.remote.name, err });
        return err;
    };
    defer conn.deinit();

    var send_buf: [256]u8 = undefined;
    try conn.sendObject(&send_buf, proto.Request, .task_kill);
    try conn.sendObject(&send_buf, proto.task.kill.Req, .{
        .workspace = target.task_id.workspace,
        .deployment = target.task_id.deployment,
        .pipeline = target.task_id.pipeline,
    });

    const res = conn.recvObject(alloc, proto.Rm(proto.task.kill.Res)) catch |err| {
        log.err("remote failed to kill task: {any}", .{err});
        return err;
    };
    switch (res) {
        .ok => {},
        .err => |err| {
            err.log(log, "Failed to kill task");
            return error.TaskKillFailed;
        },
    }
}

pub fn logs(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: ?Project,
    inst: ClientInstall,
    step: Step,
    deployment_spec: ?[]const u8,
    workspace_override: ?[]const u8,
    from: u64,
    follow: bool,
    env: ?*std.process.Environ.Map,
) !void {
    const log = std.log.scoped(.task_logs);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const target = try resolveTargetLeaky(gpa, alloc, io, project, inst, step, deployment_spec, workspace_override);
    const dep_str = target.task_id.deployment.toString();

    var offset: u64 = from;
    const buffer = try alloc.alloc(u8, Connection.max_packet_size);

    var clients: *Client.Manager = try .create(gpa, inst.identity, env);
    defer clients.destroy(io);
    clients.inst = inst;
    clients.project = project;

    var conn = clients.connect(io, target.remote.address) catch |e| {
        log.err("connection to remote '{s}' failed: {any}", .{ target.remote.name, e });
        return e;
    };
    defer conn.deinit();

    var req_arena: std.heap.ArenaAllocator = .init(gpa);
    defer req_arena.deinit();
    const req_alloc = req_arena.allocator();

    var status: proto.task.poll.Status = null;
    const stdout: std.Io.File = .stdout();

    try conn.sendObject(buffer, proto.Request, .task_poll);
    defer {
        conn.sendObject(buffer, proto.task.poll.Req, null) catch {};
        _ = conn.recvObjectBuf(buffer, proto.Rm(proto.task.poll.Res)) catch {};
    }

    var header_printed = false;
    var wrote_logs = false;
    var ends_with_newline = true;

    while (true) : (_ = req_arena.reset(.retain_capacity)) {
        try conn.sendObject(buffer, proto.task.poll.Req, .{
            .task = target.task_id,
            .logs_offset = offset,
        });

        const res = conn.recvObject(req_alloc, proto.Rm(proto.task.poll.Res)) catch |e| {
            log.err("failed to receive poll reply: {any}", .{e});
            return e;
        };

        const item = switch (res) {
            .ok => |v| v orelse break,
            .err => |err| {
                err.log(log, "Poll error from remote");
                return error.PollFailed;
            },
        };
        status = item.status;

        if (status) |s| if (s == .not_found) {
            if (term.is_tty and header_printed) {
                if (wrote_logs and !ends_with_newline)
                    term.println("", .{});
                term.rule(term.getSize().cols);
            }
            log.err("task '{s}' not found (workspace '{s}', deployment '{s}')", .{
                target.key,
                target.task_id.workspace,
                &dep_str,
            });
            return error.TaskNotFound;
        };

        if (term.is_tty and !header_printed) {
            header_printed = true;
            term.clearLine();
            term.styled(.bold, "task: ", .{});
            term.styled(Term.taskColor(target.key), "{s}", .{target.key});
            term.styled(.dim, "   workspace: ", .{});
            term.print("{s}", .{target.task_id.workspace});
            term.styled(.dim, "   deployment: ", .{});
            term.println("{s}", .{&dep_str});
            term.rule(term.getSize().cols);
        }

        const more = if (item.logs) |l| l: {
            if (l.data.len > 0) {
                try stdout.writeStreamingAll(io, l.data);
                wrote_logs = true;
                ends_with_newline = l.data[l.data.len - 1] == '\n';
            }
            offset = l.end_offset;
            break :l l.more;
        } else 0;

        if (more > 0)
            continue;

        if (status) |s| switch (s) {
            .done, .failed, .killed, .skipped, .frozen, .not_found => break,
            .preparing, .running, .serving, .harvesting => {
                if (!follow)
                    break;
            },
        } else break;

        try std.Io.sleep(io, .fromMilliseconds(250), .awake);
    }

    if (term.is_tty and header_printed) {
        if (wrote_logs and !ends_with_newline)
            term.println("", .{});
        term.rule(term.getSize().cols);
        term.styled(.dim, "status: ", .{});
        if (status) |s| switch (s) {
            .done => term.styled(.green, "done", .{}),
            .skipped => term.styled(.yellow, "skipped", .{}),
            .frozen => term.styled(.cyan, "frozen", .{}),
            .serving => term.styled(.green, "serving", .{}),
            .running => term.styled(.cyan, "running", .{}),
            .preparing => term.styled(.dim, "preparing", .{}),
            .harvesting => term.styled(.cyan, "harvesting", .{}),
            .killed => term.styled(.bright_red, "killed", .{}),
            .not_found => term.styled(.bright_red, "not_found", .{}),
            .failed => |code| if (code) |c|
                term.styled(.bright_red, "failed (exit code {d})", .{c})
            else |e|
                term.styled(.bright_red, "failed ({any})", .{e}),
        } else term.styled(.dim, "unknown", .{});
        term.styled(.dim, "   task: ", .{});
        term.styled(Term.taskColor(target.key), "{s}", .{target.key});
        term.styled(.dim, "   deployment: ", .{});
        term.println("{s}", .{&dep_str});
    }
}
