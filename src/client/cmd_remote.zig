const std = @import("std");
const errs = @import("errs");

const domain = @import("../domain/domain.zig");
const proto = @import("../domain/proto.zig");
const Term = @import("../domain/Term.zig");
const argz = @import("argz");
const Monitor = @import("../daemon/Monitor.zig");
const formatBytes = @import("sizes").formatBytes;
const formatDuration = @import("sizes").formatDuration;
const wgraph = @import("wgraph");
const zoto = @import("zoto");
const Client = @import("Client.zig");
const ClientInstall = @import("ClientInstall.zig");
const Remote = @import("Remote.zig");

const TargetInfo = struct {
    ssh_dest: []const u8,
    host: []const u8,
    port: ?[]const u8,
};

fn isSafeSshField(s: []const u8) bool {
    if (s.len == 0 or s[0] == '-')
        return false;
    return for (s) |c| {
        if (c <= 0x20 or c == 0x7f)
            break false;
    } else true;
}

fn shellQuoteLeaky(ara: std.mem.Allocator, arg: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(ara, '\'');
    for (arg) |c|
        if (c == '\'')
            try out.appendSlice(ara, "'\\''")
        else
            try out.append(ara, c);
    try out.append(ara, '\'');
    return try out.toOwnedSlice(ara);
}

fn parseTargetLeaky(ara: std.mem.Allocator, raw: []const u8) !TargetInfo {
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

    if (!isSafeSshField(user) or !isSafeSshField(host))
        return error.InvalidTarget;

    return .{
        .ssh_dest = try ara.print("{s}@{s}", .{ user, host }),
        .host = host,
        .port = maybe_port,
    };
}

fn isSafeTag(s: []const u8) bool {
    if (s.len == 0)
        return false;
    return for (s) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-' and c != '+')
            break false;
    } else true;
}

pub fn install(
    gpa: std.mem.Allocator,
    io: std.Io,
    ssh_target: []const u8,
    version: ?[]const u8,
    extra_args: []const []const u8,
) !void {
    const log = std.log.scoped(.remote_install);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const target = try parseTargetLeaky(alloc, ssh_target);
    log.info("local weft version: {s}", .{domain.version_desc});

    if (version) |tag| {
        if (!isSafeTag(tag)) {
            log.err("invalid release version/tag '{s}'", .{tag});
            return error.InvalidVersion;
        }
        const quoted_tag = try shellQuoteLeaky(alloc, tag);
        const remote_cmd = try alloc.print(
            \\set -eu
            \\arch=$(uname -m)
            \\case "$arch" in
            \\  x86_64|amd64) arch=x86_64 ;;
            \\  aarch64|arm64) arch=aarch64 ;;
            \\  riscv64) arch=riscv64 ;;
            \\  *) echo "unsupported architecture: $arch" >&2; exit 1 ;;
            \\esac
            \\url="https://github.com/ken-morel/weft/releases/download/"{s}"/weft-linux-${{arch}}.tar.gz"
            \\umask 077
            \\tmp=$(mktemp -d /usr/local/bin/.weft.XXXXXX)
            \\trap 'rm -rf "$tmp"' EXIT
            \\if command -v curl >/dev/null 2>&1; then
            \\  curl -fsSL "$url" -o "$tmp/weft.tar.gz"
            \\elif command -v wget >/dev/null 2>&1; then
            \\  wget -qO "$tmp/weft.tar.gz" "$url"
            \\else
            \\  echo "neither curl nor wget is installed" >&2
            \\  exit 1
            \\fi
            \\tar -xzf "$tmp/weft.tar.gz" -C "$tmp" weft
            \\chmod 0755 "$tmp/weft"
            \\mv -f "$tmp/weft" /usr/local/bin/weft
        , .{quoted_tag});

        log.info("downloading and installing weft '{s}' from GitHub on {s}...", .{ tag, target.ssh_dest });
        var dl_argv: std.ArrayList([]const u8) = .empty;
        try dl_argv.appendSlice(alloc, &.{ "ssh", "-o", "RemoteCommand=none", "-o", "RequestTTY=no" });
        if (target.port) |p|
            try dl_argv.appendSlice(alloc, &.{ "-p", p });
        try dl_argv.appendSlice(alloc, &.{ "--", target.ssh_dest, remote_cmd });

        var dl_child = try std.process.spawn(io, .{
            .argv = dl_argv.items,
            .stdin = .ignore,
            .stdout = .inherit,
            .stderr = .inherit,
        });
        const dl_term = try dl_child.wait(io);
        if (dl_term != .exited or dl_term.exited != 0) {
            log.err("remote binary download/install failed (exit code {any})", .{dl_term});
            return error.RemoteInstallFailed;
        }
    } else {
        const exe_path = try std.process.executablePathAlloc(io, alloc);

        log.info("uploading and installing weft binary on {s}...", .{target.ssh_dest});
        var exe_file = try std.Io.Dir.openFileAbsolute(io, exe_path, .{});
        defer exe_file.close(io);

        var install_argv: std.ArrayList([]const u8) = .empty;
        try install_argv.appendSlice(alloc, &.{ "ssh", "-C", "-o", "RemoteCommand=none", "-o", "RequestTTY=no" });
        if (target.port) |p|
            try install_argv.appendSlice(alloc, &.{ "-p", p });
        try install_argv.appendSlice(alloc, &.{
            "--",
            target.ssh_dest,
            "umask 077 && tmp=$(mktemp /usr/local/bin/.weft.XXXXXX) && trap 'rm -f \"$tmp\"' EXIT && cat > \"$tmp\" && chmod 0755 \"$tmp\" && mv -f \"$tmp\" /usr/local/bin/weft",
        });

        var upload_child = try std.process.spawn(io, .{
            .argv = install_argv.items,
            .stdin = .pipe,
            .stdout = .inherit,
            .stderr = .inherit,
        });
        {
            errdefer upload_child.kill(io);
            var stdin_file = upload_child.stdin orelse return error.NoStdin;
            var rbuf: [16 << 10]u8 = undefined;
            var wbuf: [16 << 10]u8 = undefined;
            var reader = exe_file.reader(io, &rbuf);
            var writer = stdin_file.writer(io, &wbuf);
            _ = try reader.interface.streamRemaining(&writer.interface);
            try writer.interface.flush();
            stdin_file.close(io);
            upload_child.stdin = null;
        }
        const upload_term = try upload_child.wait(io);
        if (upload_term != .exited or upload_term.exited != 0) {
            log.err("remote binary upload/install failed (exit code {any})", .{upload_term});
            return error.RemoteInstallFailed;
        }
    }

    var ver_argv: std.ArrayList([]const u8) = .empty;
    try ver_argv.appendSlice(alloc, &.{ "ssh", "-o", "RemoteCommand=none", "-o", "RequestTTY=no" });
    if (target.port) |p|
        try ver_argv.appendSlice(alloc, &.{ "-p", p });
    try ver_argv.appendSlice(alloc, &.{
        "--",
        target.ssh_dest,
        "/usr/local/bin/weft",
        "version",
    });
    const ver_res = try std.process.run(alloc, io, .{
        .argv = ver_argv.items,
    });
    if (ver_res.term == .exited and ver_res.term.exited == 0)
        log.info("installed remote weft version: {s}", .{std.mem.trim(u8, ver_res.stdout, " \t\r\n")})
    else
        log.warn("could not query remote weft version (exit {any})", .{ver_res.term});

    log.info("running daemon install on {s}...", .{target.ssh_dest});
    var daemon_argv: std.ArrayList([]const u8) = .empty;
    try daemon_argv.appendSlice(alloc, &.{ "ssh", "-o", "RemoteCommand=none", "-o", "RequestTTY=no" });
    if (target.port) |p|
        try daemon_argv.appendSlice(alloc, &.{ "-p", p });
    try daemon_argv.appendSlice(alloc, &.{
        "--",
        target.ssh_dest,
        "/usr/local/bin/weft",
        "daemon",
        "install",
    });
    for (extra_args) |arg|
        try daemon_argv.append(alloc, try shellQuoteLeaky(alloc, arg));

    const daemon_res = try std.process.run(alloc, io, .{
        .argv = daemon_argv.items,
    });
    if (daemon_res.term != .exited or daemon_res.term.exited != 0) {
        log.err(
            "remote installation failed (exit {any}):\nstderr: {s}\nstdout: {s}",
            .{ daemon_res.term, daemon_res.stderr, daemon_res.stdout },
        );
        return error.RemoteInstallFailed;
    }
    if (daemon_res.stdout.len > 0)
        log.info("daemon output:\n{s}", .{daemon_res.stdout});
}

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
    pub const cell_tasks: wgraph.CellOptions = .{
        .col_size = 5,
        .scale = .linear,
        .range = .{ 0, 16 },
        .colors = wgraph.Rate.cell_options.colors,
    };
    pub const cell_warps: wgraph.CellOptions = .{
        .col_size = 5,
        .colors = cell_ram.colors,
    };
    pub const cell_zockets: wgraph.CellOptions = .{
        .name = "zocks",
        .col_size = 5,
        .colors = cell_ram.colors,
    };
    pub const cell_rss: wgraph.CellOptions = .{
        .col_size = 8,
        .scale = .linear,
        .range = .{ 0, 25 * 1024 * 1024 },
        .colors = cell_ram.colors,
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
    tasks: wgraph.Count,
    warps: wgraph.Count,
    zockets: wgraph.Count,
    rss: wgraph.Bytes,
};

fn connectStats(
    io: std.Io,
    clients: *Client.Manager,
    remote: Remote,
    from: std.Io.Timestamp,
) !Client.Connection {
    const log = std.log.scoped(.monitor_connect);
    var conn = clients.connect(io, remote.address) catch |err| {
        log.err("failed to connect to daemon on remote '{s}': {any}", .{ remote.name, err });
        return err;
    };

    var req_buf: [256]u8 = undefined;
    conn.sendObject(&req_buf, proto.Request, .system_stats) catch |err| {
        conn.deinit();
        clients.disconnect(io, remote.address);
        return err;
    };
    conn.sendObject(&req_buf, proto.system.stats.Req, .{ .from = from }) catch |err| {
        conn.deinit();
        clients.disconnect(io, remote.address);
        return err;
    };
    return conn;
}

pub fn monitor(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    inst: ClientInstall,
    remote: Remote,
    from: argz.Timestamp,
    max_samples: ?u32,
    raw: bool,
) !void {
    const log = std.log.scoped(.monitor);
    var clients: *Client.Manager = try .create(gpa, inst.identity, inst.env);
    defer clients.destroy(io);
    clients.inst = inst;

    const initial_from = from.resolve(io);
    var maybe_conn: ?Client.Connection = try connectStats(io, clients, remote, initial_from);
    defer if (maybe_conn) |*c|
        c.deinit();

    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();

    const stream_buf = try gpa.alloc(u8, 64 << 10);
    defer gpa.free(stream_buf);

    const stdout: std.Io.File = .stdout();

    var footer_lines: u16 = 0;
    defer if (!raw) {
        term.clearAbove(footer_lines);
        term.flush() catch {};
    };

    var graph: wgraph.WGraph(MonitorRow) = .{};
    var lines_since_header: usize = 0;
    var samples_count: u32 = 0;

    var prev_stats: ?struct {
        time_ns: i96,
        disk_r: u64,
        disk_w: u64,
        net_rx: u64,
        net_tx: u64,
    } = null;

    const PrevTaskCpu = struct {
        time_ns: i96,
        cpu_usec: u64,
    };
    var prev_task_cpu: std.StringHashMapUnmanaged(PrevTaskCpu) = .empty;
    defer {
        var it = prev_task_cpu.keyIterator();
        while (it.next()) |k|
            gpa.free(k.*);
        prev_task_cpu.deinit(gpa);
    }

    while (true) {
        const conn = if (maybe_conn) |*c| c else {
            try std.Io.sleep(io, .fromSeconds(5), .real);
            const resume_ts: std.Io.Timestamp = if (prev_stats) |ps|
                .{ .nanoseconds = ps.time_ns + 1 }
            else
                initial_from;
            maybe_conn = try errs.swallow(connectStats(io, clients, remote, resume_ts));
            continue;
        };

        const raw_packet = conn.recvBuf(stream_buf) catch |err| {
            conn.deinit();
            maybe_conn = null;
            clients.disconnect(io, remote.address);
            try errs.nonFatal(err);
            continue;
        };

        var slice: []const u8 = raw_packet;
        while (slice.len > 0) {
            defer _ = frame_arena.reset(.retain_capacity);

            var parse_slice = slice;
            const stats = zoto.deserialize(frame_arena.allocator(), &parse_slice, Monitor.Stats, .{ .header = true, .hash = true }) catch |err| {
                if (err == error.BufferTooSmall or err == error.EndOfStream)
                    break;
                log.err("failed to decode stats packet: {any}", .{err});
                return err;
            };

            const pkt = slice[0 .. slice.len - parse_slice.len];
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
                try stdout.writeStreamingAll(io, pkt);
                if (max_samples) |max|
                    if (samples_count >= max)
                        return;
                continue;
            }

            term.clearAbove(footer_lines);
            footer_lines = 0;

            if (samples_count == 1) banner: {
                var ram_t_buf: [32]u8 = undefined;
                var swp_t_buf: [32]u8 = undefined;
                var disk_t_buf: [32]u8 = undefined;
                const ram_t_str = formatBytes(&ram_t_buf, stats.ram.total) catch "...";
                const swp_t_str = formatBytes(&swp_t_buf, stats.swap.total) catch "...";
                const disk_t_str = formatBytes(&disk_t_buf, stats.disk.total) catch "...";

                if (term.is_tty)
                    term.clearLine();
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
                term.print("{s}", .{disk_t_str});
                if (stats.daemon.version.len > 0) {
                    term.styled(.dim, "   weft: ", .{});
                    term.print("{s}", .{stats.daemon.version});
                }
                if (stats.daemon.world) |w| {
                    term.styled(.dim, "   world: ", .{});
                    term.print("{s}", .{&w.toString()});
                }
                term.println("", .{});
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
                .tasks = .{ .val = @intCast(stats.active_tasks.len) },
                .warps = .{ .val = stats.daemon.warps[0], .limit = stats.daemon.warps[1] },
                .zockets = .{ .val = stats.daemon.zockets[0], .limit = stats.daemon.zockets[1] },
                .rss = .{ .bytes = stats.daemon.rss_bytes },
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
                term.rule(wgraph.WGraph(MonitorRow).width(graph_opts));
                lines += 1;

                term.clearLine();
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

                term.clearLine();
                term.styled(.dim, "ram: ", .{});
                term.print("{s}/{s} ({d}%, avail {s}, cache {s})", .{
                    formatBytes(&ram_u_buf, stats.ram.used) catch "...",
                    formatBytes(&ram_t_buf, stats.ram.total) catch "...",
                    ram_pct,
                    formatBytes(&ram_a_buf, stats.ram.avail) catch "...",
                    formatBytes(&ram_c_buf, stats.ram.cached) catch "...",
                });
                if (stats.swap.total > 0) {
                    var swp_u_buf: [32]u8 = undefined;
                    var swp_t_buf: [32]u8 = undefined;
                    term.styled(.dim, "   swap: ", .{});
                    term.print("{s}/{s}", .{
                        formatBytes(&swp_u_buf, stats.swap.used) catch "...",
                        formatBytes(&swp_t_buf, stats.swap.total) catch "...",
                    });
                }
                term.styled(.dim, "   disk: ", .{});
                term.println("{s}/{s} ({d}%)", .{
                    formatBytes(&disk_u_buf, stats.disk.used) catch "...",
                    formatBytes(&disk_t_buf, stats.disk.total) catch "...",
                    disk_pct,
                });
                lines += 1;

                var rss_buf: [32]u8 = undefined;
                term.clearLine();
                term.styled(.dim, "weft: ", .{});
                if (stats.daemon.version.len > 0)
                    term.print("{s}   ", .{stats.daemon.version});
                if (stats.daemon.world) |w|
                    term.print("world:{s}   ", .{&w.toString()});
                term.print("{d}/{d} warps   {d}/{d} zockets   {s} rss\n", .{
                    stats.daemon.warps[0],
                    stats.daemon.warps[1],
                    stats.daemon.zockets[0],
                    stats.daemon.zockets[1],
                    formatBytes(&rss_buf, stats.daemon.rss_bytes) catch "...",
                });
                lines += 1;

                if (stats.active_tasks.len == 0) {
                    term.clearLine();
                    term.styledLn(.dim, "  (no active tasks on {s})", .{remote.name});
                    lines += 1;
                } else for (stats.active_tasks) |active| {
                    const task_key = try frame_arena.allocator().print("{s}.{s}", .{ active.id.workspace, active.id.pipeline });
                    const dep_str = active.id.deployment.toString();
                    var st_buf: [32]u8 = undefined;
                    const status_label = if (active.status_time) |st_time| blk: {
                        const age_ns = stats.time.nanoseconds - st_time.nanoseconds;
                        if (age_ns >= 0)
                            break :blk try frame_arena.allocator().print("{s} {s}", .{ @tagName(active.status), formatDuration(&st_buf, age_ns) });
                        break :blk @tagName(active.status);
                    } else @tagName(active.status);
                    term.clearLine();
                    if (active.mode.len > 0)
                        term.styled(Term.taskColor(task_key), "! {s} {s}:{s} ({s})", .{
                            &dep_str,
                            active.mode,
                            task_key,
                            status_label,
                        })
                    else
                        term.styled(Term.taskColor(task_key), "! {s} {s} ({s})", .{
                            &dep_str,
                            task_key,
                            status_label,
                        });
                    if (active.started) |started| {
                        const up_ns = stats.time.nanoseconds - started.nanoseconds;
                        if (up_ns >= 0) {
                            var up_buf: [32]u8 = undefined;
                            term.print("  up:{s}", .{formatDuration(&up_buf, up_ns)});
                        }
                    }
                    if (active.timeout) |to| {
                        var to_buf: [32]u8 = undefined;
                        term.print("  timeout:{s}", .{formatDuration(&to_buf, @as(i96, to) * std.time.ns_per_s)});
                    }
                    term.println("", .{});

                    term.clearLine();
                    term.styled(.dim, "   ", .{});
                    if (active.world) |w|
                        term.styled(.dim, "world:{s}", .{&w.toString()})
                    else
                        term.styled(.dim, "world:-", .{});
                    if (active.usage) |u| {
                        const map_key = try frame_arena.allocator().print("{s}:{s}:{s}", .{ active.id.workspace, active.id.pipeline, &dep_str });
                        const cpu_pct: ?u64 = if (prev_task_cpu.get(map_key)) |prev| pct: {
                            const dt_ns = u.time.nanoseconds - prev.time_ns;
                            if (dt_ns <= 0)
                                break :pct null;
                            const dt_usec: u64 = @intCast(@max(1, @divTrunc(dt_ns, std.time.ns_per_us)));
                            const d_cpu = u.cpu_usec -| prev.cpu_usec;
                            break :pct @min(9999, (d_cpu * 100) / dt_usec);
                        } else null;

                        if (prev_task_cpu.getPtr(map_key)) |entry|
                            entry.* = .{ .time_ns = u.time.nanoseconds, .cpu_usec = u.cpu_usec }
                        else {
                            const owned_key = try gpa.dupe(u8, map_key);
                            prev_task_cpu.put(gpa, owned_key, .{ .time_ns = u.time.nanoseconds, .cpu_usec = u.cpu_usec }) catch
                                gpa.free(owned_key);
                        }

                        var cpu_tot_buf: [32]u8 = undefined;
                        var mem_buf: [32]u8 = undefined;
                        var swap_buf: [32]u8 = undefined;
                        const cpu_tot = formatDuration(&cpu_tot_buf, @as(i96, u.cpu_usec) * std.time.ns_per_us);
                        if (cpu_pct) |pct|
                            term.styled(.dim, "  cpu:{d}% ({s})", .{ pct, cpu_tot })
                        else
                            term.styled(.dim, "  cpu:- ({s})", .{cpu_tot});
                        term.styled(.dim, "  ram:{s}  swap:{s}  pids:{d}", .{
                            formatBytes(&mem_buf, u.memory_bytes) catch "...",
                            formatBytes(&swap_buf, u.swap_bytes) catch "...",
                            u.pids,
                        });
                    }
                    term.println("", .{});
                    lines += 2;
                }

                footer_lines = lines;
                term.clearToEnd();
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
    }
}
