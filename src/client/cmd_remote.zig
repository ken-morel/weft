const std = @import("std");

const log = @import("../domain/log.zig").log;
const proto = @import("../domain/proto.zig");
const Term = @import("../domain/Term.zig");
const Monitor = @import("../util/Monitor.zig");
const format_bytes = @import("../util/sizes.zig").format_bytes;
const wgraph = @import("../util/wgraph.zig");
const zoto = @import("../util/zoto.zig");
const Client = @import("Client.zig");
const ClientInstall = @import("ClientInstall.zig");
const Remote = @import("Remote.zig");

const TargetInfo = struct {
    ssh_dest: []const u8,
    host: []const u8,
    port: ?[]const u8,
};

fn parse_target_leaky(ara: std.mem.Allocator, raw: []const u8) !TargetInfo {
    var user: []const u8 = "root";
    var rest = raw;

    if (std.mem.indexOfScalar(u8, raw, '@')) |at_idx| {
        user = raw[0..at_idx];
        rest = raw[at_idx + 1 ..];
    }

    var host: []const u8 = rest;
    var maybe_port: ?[]const u8 = null;

    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |colon_idx| {
        const candidate_port = rest[colon_idx + 1 ..];
        if (candidate_port.len > 0 and (std.fmt.parseInt(u16, candidate_port, 10) catch null) != null) {
            host = rest[0..colon_idx];
            maybe_port = candidate_port;
        }
    }

    return .{
        .ssh_dest = try ara.print("{s}@{s}", .{ user, host }),
        .host = host,
        .port = maybe_port,
    };
}

pub fn register(
    gpa: std.mem.Allocator,
    io: std.Io,
    inst: *const ClientInstall,
    ssh_target: []const u8,
    maybe_pubkey: ?[]const u8,
    maybe_name: ?[]const u8,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const target = try parse_target_leaky(alloc, ssh_target);

    const pubkey_hex: []const u8 = if (maybe_pubkey) |pk| pk else pubkey_hex: {
        const client_pub = inst.identity.public_key();
        const hex = std.fmt.bytesToHex(client_pub, .lower);
        break :pubkey_hex try alloc.dupe(u8, &hex);
    };
    const client_name: []const u8 = maybe_name orelse
        try alloc.print("client-{s}", .{pubkey_hex[0..@min(8, pubkey_hex.len)]});

    log(.remote_register, .info, "registering client '{s}' on {s}...", .{ client_name, target.ssh_dest });
    var reg_argv: std.ArrayList([]const u8) = .empty;
    try reg_argv.appendSlice(alloc, &.{ "ssh", "-o", "RemoteCommand=none", "-o", "RequestTTY=no" });
    if (target.port) |p|
        try reg_argv.appendSlice(alloc, &.{ "-p", p });
    try reg_argv.appendSlice(alloc, &.{
        target.ssh_dest,
        "/usr/local/bin/weft",
        "daemon",
        "client",
        "register",
        client_name,
        pubkey_hex,
        "sudo",
    });

    const reg_res = try std.process.run(alloc, io, .{
        .argv = reg_argv.items,
    });
    if (reg_res.term != .exited or reg_res.term.exited != 0) {
        log(
            .remote_register,
            .err,
            "remote client registration failed (exit {any}):\nstderr: {s}\nstdout: {s}",
            .{ reg_res.term, reg_res.stderr, reg_res.stdout },
        );
        return error.RemoteRegisterFailed;
    }
    log(.remote_register, .info, "successfully registered client key on {s}", .{target.ssh_dest});
}

pub fn install(
    gpa: std.mem.Allocator,
    io: std.Io,
    installation: *const ClientInstall,
    ssh_target: []const u8,
    extra_args: []const []const u8,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const target = try parse_target_leaky(alloc, ssh_target);
    const exe_path = try std.process.executablePathAlloc(io, alloc);

    log(.remote_install, .info, "uploading weft binary to {s}...", .{target.ssh_dest});
    const scp_dst = try alloc.print("{s}:/tmp/weft", .{target.ssh_dest});

    const scp_argv: []const []const u8 = if (target.port) |p|
        &.{ "scp", "-o", "RemoteCommand=none", "-o", "RequestTTY=no", "-P", p, exe_path, scp_dst }
    else
        &.{ "scp", "-o", "RemoteCommand=none", "-o", "RequestTTY=no", exe_path, scp_dst };

    var scp_child = try std.process.spawn(io, .{
        .argv = scp_argv,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const scp_term = try scp_child.wait(io);
    if (scp_term != .exited or scp_term.exited != 0) {
        log(.remote_install, .err, "failed to copy binary to remote (exit code {any})", .{scp_term});
        return error.ScpFailed;
    }

    log(.remote_install, .info, "installing weft daemon on {s}...", .{target.ssh_dest});
    var install_argv: std.ArrayList([]const u8) = .empty;
    try install_argv.appendSlice(alloc, &.{ "ssh", "-o", "RemoteCommand=none", "-o", "RequestTTY=no" });
    if (target.port) |p|
        try install_argv.appendSlice(alloc, &.{ "-p", p });
    try install_argv.appendSlice(alloc, &.{
        target.ssh_dest,
        "sh -c 'cp /tmp/weft /usr/local/bin/weft.new && chmod +x /usr/local/bin/weft.new && mv -f /usr/local/bin/weft.new /usr/local/bin/weft && rm -f /tmp/weft'",
    });

    const setup_res = try std.process.run(alloc, io, .{
        .argv = install_argv.items,
    });
    if (setup_res.term != .exited or setup_res.term.exited != 0) {
        log(
            .remote_install,
            .err,
            "remote setup failed (exit {any}):\nstderr: {s}\nstdout: {s}",
            .{ setup_res.term, setup_res.stderr, setup_res.stdout },
        );
        return error.RemoteInstallFailed;
    }

    log(.remote_install, .info, "running daemon install on {s}...", .{target.ssh_dest});
    var daemon_argv: std.ArrayList([]const u8) = .empty;
    try daemon_argv.appendSlice(alloc, &.{ "ssh", "-o", "RemoteCommand=none", "-o", "RequestTTY=no" });
    if (target.port) |p|
        try daemon_argv.appendSlice(alloc, &.{ "-p", p });
    try daemon_argv.appendSlice(alloc, &.{
        target.ssh_dest,
        "/usr/local/bin/weft",
        "daemon",
        "install",
    });
    try daemon_argv.appendSlice(alloc, extra_args);

    const daemon_res = try std.process.run(alloc, io, .{
        .argv = daemon_argv.items,
    });
    if (daemon_res.term != .exited or daemon_res.term.exited != 0) {
        log(
            .remote_install,
            .err,
            "remote installation failed (exit {any}):\nstderr: {s}\nstdout: {s}",
            .{ daemon_res.term, daemon_res.stderr, daemon_res.stdout },
        );
        return error.RemoteInstallFailed;
    }
    if (daemon_res.stdout.len > 0)
        log(.remote_install, .info, "daemon output:\n{s}", .{daemon_res.stdout});

    register(
        gpa,
        io,
        installation,
        ssh_target,
        null,
        null,
    ) catch |err|
        log(.remote_install, .warn, "client registration step failed ({s}), continuing", .{@errorName(err)});
}

pub const MonitorFrom = union(enum) {
    earliest,
    now,
    lookback_ns: i96,
    timestamp: std.Io.Timestamp,

    pub fn argz_parse(_: std.mem.Allocator, _: ?std.Io, val: []const u8) !@This() {
        if (std.mem.eql(u8, val, "earliest"))
            return .earliest;
        if (std.mem.eql(u8, val, "now"))
            return .now;
        if (val.len >= 3 and val[0] == '-') {
            const unit = val[val.len - 1];
            const num = std.fmt.parseInt(i96, val[1 .. val.len - 1], 10) catch return error.InvalidArgument;
            if (num <= 0)
                return error.InvalidArgument;
            const mult: i96 = switch (unit) {
                's' => std.time.ns_per_s,
                'm' => std.time.ns_per_min,
                'h' => std.time.ns_per_hour,
                'd' => std.time.ns_per_day,
                else => return error.InvalidArgument,
            };
            return .{ .lookback_ns = num * mult };
        }
        if (val.len == 19 and val[4] == '-' and val[7] == '-' and val[10] == 'T' and val[13] == ':' and val[16] == ':') {
            const year = std.fmt.parseInt(i32, val[0..4], 10) catch return error.InvalidArgument;
            const month = std.fmt.parseInt(u32, val[5..7], 10) catch return error.InvalidArgument;
            const day = std.fmt.parseInt(u32, val[8..10], 10) catch return error.InvalidArgument;
            const hour = std.fmt.parseInt(u64, val[11..13], 10) catch return error.InvalidArgument;
            const min = std.fmt.parseInt(u64, val[14..16], 10) catch return error.InvalidArgument;
            const sec = std.fmt.parseInt(u64, val[17..19], 10) catch return error.InvalidArgument;
            if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or min > 59 or sec > 59)
                return error.InvalidArgument;
            const y: i64 = if (month <= 2) year - 1 else year;
            const era: i64 = @divFloor(y, 400);
            const yoe: i64 = y - era * 400;
            const m: i64 = month;
            const doy: i64 = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + day - 1;
            const doe: i64 = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
            const days: i64 = era * 146097 + doe - 719468;
            if (days < 0)
                return error.InvalidArgument;
            const epoch_secs: i96 = @as(i96, days) * 86400 + @as(i96, @intCast(hour * 3600 + min * 60 + sec));
            return .{ .timestamp = .{ .nanoseconds = epoch_secs * std.time.ns_per_s } };
        }
        return error.InvalidArgument;
    }

    pub fn resolve(self: @This(), io: std.Io) std.Io.Timestamp {
        return switch (self) {
            .earliest => .{ .nanoseconds = 0 },
            .now => std.Io.Clock.now(.real, io),
            .lookback_ns => |ns| .{ .nanoseconds = @max(0, std.Io.Clock.now(.real, io).nanoseconds - ns) },
            .timestamp => |ts| ts,
        };
    }
};

const MonitorRow = struct {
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
    pub const cell_disk: wgraph.CellOptions = .{
        .colors = &.{
            .{ -1, .bright_cyan },
            .{ -0.2, .cyan },
            .{ 0, .green },
            .{ 0.2, .yellow },
            .{ 1, .bright_red },
        },
    };
    pub const cell_disk_rx: wgraph.CellOptions = .{
        .scale = .log,
        .range = .{ 100 * 1024, 200 * 1024 * 1024 },
        .colors = wgraph.Rate.cell_options.colors,
    };
    pub const cell_disk_tx: wgraph.CellOptions = cell_disk_rx;
    pub const cell_tcp: wgraph.CellOptions = .{
        .scale = .log,
        .range = .{ 4, 4096 },
        .colors = wgraph.Rate.cell_options.colors,
    };

    time: wgraph.Time,
    cpu: wgraph.Percent,
    iow: wgraph.Percent,
    load: wgraph.Load,
    ram: wgraph.Usage,
    swap: wgraph.Usage,
    disk: wgraph.Usage,
    disk_rx: wgraph.Rate,
    disk_tx: wgraph.Rate,
    net_rx: wgraph.Rate,
    net_tx: wgraph.Rate,
    tcp: wgraph.Count,
};

fn connect_stats(
    io: std.Io,
    clients: *Client.Manager,
    remote: Remote,
    from: std.Io.Timestamp,
) !*Client.Managed {
    var managed = clients.connect_blocking(io, remote.address) catch |err| {
        log(.monitor_connect, .err, "failed to connect to daemon on remote '{s}': {any}", .{ remote.name, err });
        return err;
    };
    errdefer managed.release(io);

    var req_buf: [256]u8 = undefined;
    try managed.inner.conn.send_object(&req_buf, proto.Request, .system_stats);
    try managed.inner.conn.send_object(&req_buf, proto.system.stats.Req, .{ .from = from });
    return managed;
}

pub fn monitor(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    inst: ClientInstall,
    remote: Remote,
    from: MonitorFrom,
    max_samples: ?u32,
    raw: bool,
) !void {
    var clients: *Client.Manager = try .create(gpa, inst.identity, inst.env);
    defer clients.destroy(io);

    const initial_from = from.resolve(io);
    var maybe_client: ?*Client.Managed = try connect_stats(io, clients, remote, initial_from);
    defer if (maybe_client) |c|
        c.release(io);

    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();

    const stream_buf = try gpa.alloc(u8, 64 << 10);
    defer gpa.free(stream_buf);

    const stdout: std.Io.File = .stdout();

    var read_pos: usize = 0;
    var footer_lines: u16 = 0;
    defer if (!raw) {
        term.clear_above(footer_lines);
        term.flush() catch {};
    };

    var graph: wgraph.Graph(MonitorRow) = .{};
    var lines_since_header: usize = 0;
    var samples_count: u32 = 0;

    var prev_stats: ?struct {
        time_ns: i96,
        disk_r: u64,
        disk_w: u64,
        net_rx: u64,
        net_tx: u64,
    } = null;

    while (true) {
        const managed = maybe_client orelse {
            try std.Io.sleep(io, .fromSeconds(5), .real);
            const resume_ts: std.Io.Timestamp = if (prev_stats) |ps|
                .{ .nanoseconds = ps.time_ns + 1 }
            else
                initial_from;
            maybe_client = connect_stats(io, clients, remote, resume_ts) catch null;
            continue;
        };

        var iac = [_][]u8{stream_buf[read_pos..]};
        const n = managed.inner.conn.reader.readVec(&iac) catch {
            managed.release(io);
            maybe_client = null;
            read_pos = 0;
            continue;
        };
        if (n == 0) {
            managed.release(io);
            maybe_client = null;
            read_pos = 0;
            continue;
        }
        read_pos += n;

        var slice: []const u8 = stream_buf[0..read_pos];
        while (slice.len > 0) {
            defer _ = frame_arena.reset(.retain_capacity);

            var parse_slice = slice;
            const stats = zoto.deserialize(frame_arena.allocator(), &parse_slice, Monitor.Stats, .{ .header = true, .hash = true }) catch |err| {
                if (err == error.BufferTooSmall or err == error.EndOfStream)
                    break;
                log(.monitor, .err, "failed to decode stats packet: {any}", .{err});
                return err;
            };

            const raw_packet = slice[0 .. slice.len - parse_slice.len];
            slice = parse_slice;
            samples_count += 1;

            if (raw) {
                prev_stats = .{
                    .time_ns = stats.time.nanoseconds,
                    .disk_r = stats.disk.read_bytes,
                    .disk_w = stats.disk.write_bytes,
                    .net_rx = stats.net.rx_bytes,
                    .net_tx = stats.net.tx_bytes,
                };
                try stdout.writeStreamingAll(io, raw_packet);
                if (max_samples) |max|
                    if (samples_count >= max)
                        return;
                continue;
            }

            term.clear_above(footer_lines);
            footer_lines = 0;

            if (samples_count == 1) banner: {
                var ram_t_buf: [32]u8 = undefined;
                var swp_t_buf: [32]u8 = undefined;
                var disk_t_buf: [32]u8 = undefined;
                const ram_t_str = format_bytes(&ram_t_buf, stats.ram.total) catch "...";
                const swp_t_str = format_bytes(&swp_t_buf, stats.swap.total) catch "...";
                const disk_t_str = format_bytes(&disk_t_buf, stats.disk.total) catch "...";

                if (term.is_tty)
                    term.clear_line();
                term.styled(.bold, "remote: ", .{});
                term.styled(.cyan, "{s}", .{remote.name});
                term.styled(.dim, "   cpu: ", .{});
                term.print("{s} ({d}@{d}MHz)", .{ stats.cpu.model, stats.cpu.cores, stats.cpu.freq });
                term.styled(.dim, "   ram: ", .{});
                term.print("{s}", .{ram_t_str});
                if (stats.swap.total > 0) {
                    term.styled(.dim, "   swap: ", .{});
                    term.print("{s}", .{swp_t_str});
                }
                term.styled(.dim, "   disk: ", .{});
                term.println("{s}", .{disk_t_str});
                break :banner;
            }

            const rates: struct { drx: u64, dtx: u64, nrx: u64, ntx: u64 } = rates: {
                const ps = prev_stats orelse break :rates .{ .drx = 0, .dtx = 0, .nrx = 0, .ntx = 0 };
                const dt_ns = stats.time.nanoseconds - ps.time_ns;
                if (dt_ns <= 0)
                    break :rates .{ .drx = 0, .dtx = 0, .nrx = 0, .ntx = 0 };
                break :rates .{
                    .drx = @intCast(@divTrunc(@as(i128, stats.disk.read_bytes -| ps.disk_r) * std.time.ns_per_s, dt_ns)),
                    .dtx = @intCast(@divTrunc(@as(i128, stats.disk.write_bytes -| ps.disk_w) * std.time.ns_per_s, dt_ns)),
                    .nrx = @intCast(@divTrunc(@as(i128, stats.net.rx_bytes -| ps.net_rx) * std.time.ns_per_s, dt_ns)),
                    .ntx = @intCast(@divTrunc(@as(i128, stats.net.tx_bytes -| ps.net_tx) * std.time.ns_per_s, dt_ns)),
                };
            };

            graph.set(.{
                .time = .{ .inner = stats.time },
                .cpu = .{ .val = stats.cpu.usage },
                .iow = .{ .val = stats.cpu.iowait },
                .load = .{ .val = stats.load[0], .cores = stats.cpu.cores },
                .ram = .{ .used = stats.ram.used, .total = stats.ram.total },
                .swap = .{ .used = stats.swap.used, .total = stats.swap.total },
                .disk = .{ .used = stats.disk.used, .total = stats.disk.total },
                .disk_rx = .{ .bytes_per_sec = rates.drx },
                .disk_tx = .{ .bytes_per_sec = rates.dtx },
                .net_rx = .{ .bytes_per_sec = rates.nrx },
                .net_tx = .{ .bytes_per_sec = rates.ntx },
                .tcp = .{ .val = stats.net.tcp_conns },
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
                term.rule(wgraph.Graph(MonitorRow).width(graph_opts));
                lines += 1;

                term.clear_line();
                term.styled(.dim, "cpu: ", .{});
                term.print("{s} ({d}@{d}MHz", .{ stats.cpu.model, stats.cpu.cores, stats.cpu.freq });
                if (stats.cpu.steal > 0)
                    term.print(", steal {d}%", .{stats.cpu.steal});
                term.print(")", .{});
                term.styled(.dim, "   load: ", .{});
                term.print("{d:.2} {d:.2} {d:.2}", .{ stats.load[0], stats.load[1], stats.load[2] });
                if (stats.threads[1] > 0)
                    term.styled(.dim, " ({d}/{d} threads)", .{ stats.threads[0], stats.threads[1] });
                term.styled(.dim, "   tcp: ", .{});
                term.println("{d}", .{stats.net.tcp_conns});
                lines += 1;

                const ram_pct: u64 = if (stats.ram.total > 0) (stats.ram.used * 100) / stats.ram.total else 0;
                const disk_pct: u64 = if (stats.disk.total > 0) (stats.disk.used * 100) / stats.disk.total else 0;
                var ram_u_buf: [32]u8 = undefined;
                var ram_t_buf: [32]u8 = undefined;
                var ram_a_buf: [32]u8 = undefined;
                var ram_c_buf: [32]u8 = undefined;
                var disk_u_buf: [32]u8 = undefined;
                var disk_t_buf: [32]u8 = undefined;

                term.clear_line();
                term.styled(.dim, "ram: ", .{});
                term.print("{s}/{s} ({d}%, avail {s}, cache {s})", .{
                    format_bytes(&ram_u_buf, stats.ram.used) catch "...",
                    format_bytes(&ram_t_buf, stats.ram.total) catch "...",
                    ram_pct,
                    format_bytes(&ram_a_buf, stats.ram.avail) catch "...",
                    format_bytes(&ram_c_buf, stats.ram.cached) catch "...",
                });
                if (stats.swap.total > 0) {
                    var swp_u_buf: [32]u8 = undefined;
                    var swp_t_buf: [32]u8 = undefined;
                    term.styled(.dim, "   swap: ", .{});
                    term.print("{s}/{s}", .{
                        format_bytes(&swp_u_buf, stats.swap.used) catch "...",
                        format_bytes(&swp_t_buf, stats.swap.total) catch "...",
                    });
                }
                term.styled(.dim, "   disk: ", .{});
                term.println("{s}/{s} ({d}%)", .{
                    format_bytes(&disk_u_buf, stats.disk.used) catch "...",
                    format_bytes(&disk_t_buf, stats.disk.total) catch "...",
                    disk_pct,
                });
                lines += 1;

                if (stats.active_tasks.len == 0) {
                    term.clear_line();
                    term.styled_ln(.dim, "  (no active tasks on {s})", .{remote.name});
                    lines += 1;
                } else for (stats.active_tasks) |active| {
                    const task_key = try frame_arena.allocator().print("{s}.{s}", .{ active.id.workspace, active.id.pipeline });
                    term.clear_line();
                    term.styled_ln(Term.task_color(task_key), "! {s} {s}  ({s})", .{
                        &active.id.deployment.to_string(),
                        task_key,
                        @tagName(active.status),
                    });
                    lines += 1;
                }

                footer_lines = lines;
                term.clear_to_end();
                break :footer;
            }

            try term.flush();

            prev_stats = .{
                .time_ns = stats.time.nanoseconds,
                .disk_r = stats.disk.read_bytes,
                .disk_w = stats.disk.write_bytes,
                .net_rx = stats.net.rx_bytes,
                .net_tx = stats.net.tx_bytes,
            };

            if (max_samples) |max|
                if (samples_count >= max)
                    return;
        }

        if (slice.len > 0)
            std.mem.copyForwards(u8, stream_buf[0..slice.len], slice);

        read_pos = slice.len;
    }
}
