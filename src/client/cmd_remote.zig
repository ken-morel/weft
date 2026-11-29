const std = @import("std");

const log = @import("../domain/log.zig").log;
const Term = @import("../domain/Term.zig");
const ClientInstall = @import("ClientInstall.zig");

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

    const ssh_dest = try ara.print("{s}@{s}", .{ user, host });

    return .{
        .ssh_dest = ssh_dest,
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
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const target = try parse_target_leaky(alloc, ssh_target);

    const pubkey_hex: []const u8 = if (maybe_pubkey) |pk| pk else pk: {
        const client_pub = inst.identity.public_key();
        const hex = std.fmt.bytesToHex(client_pub, .lower);
        break :pk try alloc.dupe(u8, &hex);
    };

    log(.remote_register, .info, "registering client key on {s}...", .{target.ssh_dest});
    var reg_argv: std.ArrayList([]const u8) = .empty;
    try reg_argv.appendSlice(alloc, &.{ "ssh", "-o", "RemoteCommand=none", "-o", "RequestTTY=no" });
    if (target.port) |p|
        try reg_argv.appendSlice(alloc, &.{ "-p", p });
    try reg_argv.appendSlice(alloc, &.{
        target.ssh_dest,
        "/usr/local/bin/weft",
        "daemon",
        "register",
        pubkey_hex,
    });

    const reg_res = try std.process.run(alloc, io, .{
        .argv = reg_argv.items,
    });
    if (reg_res.term != .exited or reg_res.term.exited != 0) {
        log(.remote_register, .err,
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
        log(.remote_install, .err,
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
        log(.remote_install, .err,
            "remote installation failed (exit {any}):\nstderr: {s}\nstdout: {s}",
            .{ daemon_res.term, daemon_res.stderr, daemon_res.stdout },
        );
        return error.RemoteInstallFailed;
    }
    if (daemon_res.stdout.len > 0)
        log(.remote_install, .info, "daemon output:\n{s}", .{daemon_res.stdout});

    return try register(gpa, io, installation, ssh_target, null);
}
