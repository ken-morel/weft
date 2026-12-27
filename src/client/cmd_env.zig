const std = @import("std");

const proto = @import("../domain/proto.zig");
const Task = @import("../domain/Task.zig");
const Term = @import("../domain/Term.zig");
const Weft = @import("../domain/Weft.zig");
const Connection = @import("../wire/Connection.zig");
const Client = @import("Client.zig");
const ClientInstall = @import("ClientInstall.zig");
const Deployment = @import("Deployment.zig");
const Project = @import("Project.zig");
const Remote = @import("Remote.zig");
const View = @import("View.zig");
const log = std.log.scoped(.env);

fn ensurePackages(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: Project,
    inst: ClientInstall,
    config: Weft,
    name: []const u8,
    mode: []const u8,
    pkgs: []const []const u8,
    host_env: ?*std.process.Environ.Map,
) !void {
    if (pkgs.len == 0)
        return;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const cwd: std.Io.Dir = .cwd();
    const missing = pkg: for (pkgs) |pkg| {
        const store_path = try alloc.print("/var/lib/weft/nix/store/{s}", .{pkg});
        cwd.access(io, store_path, .{}) catch |err|
            if (err == error.FileNotFound)
                break :pkg true
            else
                return err;
    } else false;

    if (!missing)
        return;

    const remotes = try Remote.resolveRemotesLeaky(gpa, alloc, io, config, inst, project);
    const local_remote = Remote.find(remotes, "local") orelse blk: {
        const inst_remotes = try Remote.resolveRemotesLeaky(gpa, alloc, io, null, inst, project);
        break :blk Remote.find(inst_remotes, "local") orelse {
            log.err("local remote not configured", .{});
            return error.InvalidRemote;
        };
    };

    const dep_id: Deployment.Id = try .now(io);
    const task_id: Task.Id = .{
        .workspace = "@weft",
        .deployment = dep_id,
        .pipeline = name,
    };

    const clients: *Client.Manager = try .create(gpa, inst.identity, host_env);
    defer clients.destroy(io);
    clients.inst = inst;
    clients.project = project;

    var conn = clients.connect(
        io,
        local_remote.address,
    ) catch |err| {
        log.err("failed to connect to local daemon: {any}", .{err});
        return err;
    };
    defer conn.deinit();

    const buffer = try alloc.alloc(u8, Connection.max_packet_size);
    const spec: Task.Spec = .{
        .id = task_id,
        .script = null,
        .pkgs = pkgs,
        .mode = mode,
        .tune = .{},
    };

    var depl_buf = dep_id.toString();
    var view: View = .init(gpa, term, &depl_buf);
    defer view.deinit();

    try view.setTask(io, "local", name, mode, .{ .status = .preparing });

    try conn.sendObject(buffer, proto.Request, .task_spawn);
    try conn.sendObject(buffer, proto.task.spawn.Req, .{
        .plan = .{ .base = spec },
    });
    switch (try conn.recvObjectBuf(buffer, proto.Rm(proto.task.spawn.Res))) {
        .ok => {},
        .err => |err| {
            err.log(log, "Could not spawn task");
            return error.TaskSpawnFailed;
        },
    }

    var req_arena: std.heap.ArenaAllocator = .init(gpa);
    defer req_arena.deinit();
    const req_alloc = req_arena.allocator();

    var offset: u64 = 0;
    try conn.sendObject(buffer, proto.Request, .task_poll);

    const final_status: ?Task.Status = while (true) : (_ = req_arena.reset(.retain_capacity)) {
        try conn.sendObject(buffer, proto.task.poll.Req, .{
            .task = task_id,
            .logs_offset = offset,
        });

        const res = try conn.recvObject(req_alloc, proto.Rm(proto.task.poll.Res));
        const item = switch (res) {
            .ok => |v| v orelse break null,
            .err => |err| {
                err.log(log, "Error during task poll");
                return error.PollFailed;
            },
        };

        const more = if (item.logs) |logs| logs: {
            if (logs.data.len > 0)
                try view.printLogs(name, logs.data);
            offset = logs.end_offset;
            try view.setTask(io, "local", name, mode, .{ .log_offset = logs.end_offset });
            break :logs logs.more;
        } else 0;

        if (more > 0)
            continue;

        if (item.status) |s| {
            try view.setTask(io, "local", name, mode, .{ .status = s });
            switch (s) {
                .done, .skipped, .failed, .killed, .frozen => break s,
                else => {},
            }
        }

        try std.Io.sleep(io, .fromMilliseconds(200), .awake);
    };

    try conn.sendObject(buffer, proto.task.poll.Req, null);
    _ = conn.recvObjectBuf(buffer, proto.Rm(proto.task.poll.Res)) catch |err|
        if (err == error.Canceled)
            return error.Canceled;

    try view.update(io);
    try term.flush();

    if (final_status) |f| {
        if (f != .done)
            return error.EnvSetupFailed;
    } else return error.EnvSetupFailed;
}

pub fn resolveEnvsLeaky(
    gpa: std.mem.Allocator,
    ara: std.mem.Allocator,
    io: std.Io,
    config: Weft,
    project: Project,
    mode: []const u8,
    names_spec: []const u8,
) !Task.Spec.Env {
    var pkgs: std.ArrayList([]const u8) = .empty;
    defer pkgs.deinit(ara);

    var paths_list: std.ArrayList([]const u8) = .empty;
    defer paths_list.deinit(ara);

    var vars_map: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer vars_map.deinit(ara);

    var iter = std.mem.splitScalar(u8, names_spec, ',');
    while (iter.next()) |env_name| {
        if (env_name.len == 0) {
            log.err("empty environment name in '{s}'", .{names_spec});
            return error.InvalidArgument;
        }

        const target_env: Weft.Env = if (config.getPipeline(env_name)) |pipeline|
            pipeline.environ()
        else if (config.getEnvironment(env_name)) |env_cfg|
            env_cfg.*
        else {
            log.err("pipeline or environment '{s}' not found in weft/weft.zon", .{env_name});
            return error.EnvironNotFound;
        };

        const resolved = try Task.Plan.resolveEnvLeaky(
            gpa,
            ara,
            io,
            mode,
            config.environments.items,
            config.calls,
            project.env,
            target_env,
            null,
        );
        if (resolved.calls.len > 0)
            log.warn("environment '{s}' defines {d} plugin call(s) which are skipped by `weft env`", .{ env_name, resolved.calls.len });

        for (resolved.pkgs) |pkg|
            for (pkgs.items) |existing| {
                if (std.mem.eql(u8, existing, pkg))
                    break;
            } else try pkgs.append(ara, pkg);

        for (resolved.paths) |p|
            for (paths_list.items) |existing| {
                if (std.mem.eql(u8, existing, p))
                    break;
            } else try paths_list.append(ara, p);

        for (resolved.vars) |kv|
            try vars_map.put(ara, kv.@"0", kv.@"1");
    }

    const vars = try ara.alloc(struct { []const u8, []const u8 }, vars_map.size);
    var vars_iter = vars_map.iterator();
    var i: usize = 0;
    while (vars_iter.next()) |entry| : (i += 1) {
        vars[i].@"0" = entry.key_ptr.*;
        vars[i].@"1" = entry.value_ptr.*;
    }

    return .{
        .pkgs = try pkgs.toOwnedSlice(ara),
        .paths = try paths_list.toOwnedSlice(ara),
        .vars = vars,
    };
}

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: Project,
    inst: ClientInstall,
    env_spec: []const u8,
    cmds: [][]const u8,
    host_env: ?*std.process.Environ.Map,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const mode, const names_spec = if (std.mem.findScalar(u8, env_spec, ':')) |sep|
        .{ env_spec[0..sep], env_spec[sep + 1 ..] }
    else
        .{ "default", env_spec };

    if (mode.len == 0 or names_spec.len == 0) {
        log.err("invalid environment specifier '{s}'", .{env_spec});
        return error.InvalidArgument;
    }

    const config = try project.getConfigLeaky(alloc, io);
    if (!config.hasMode(mode)) {
        log.err("mode '{s}' not found in weft/weft.zon", .{mode});
        return error.InvalidMode;
    }

    const resolved = try resolveEnvsLeaky(
        gpa,
        alloc,
        io,
        config,
        project,
        mode,
        names_spec,
    );

    try ensurePackages(
        gpa,
        io,
        term,
        project,
        inst,
        config,
        names_spec,
        mode,
        resolved.pkgs,
        host_env,
    );

    var child_env: std.process.Environ.Map = .init(gpa);
    defer child_env.deinit();

    if (host_env) |he| {
        var iter = he.iterator();
        while (iter.next()) |entry|
            try child_env.put(entry.key_ptr.*, entry.value_ptr.*);
    }

    const base_path = child_env.get("PATH") orelse "/usr/bin:/bin";
    try resolved.apply(gpa, &child_env, base_path, "/nix/store", mode, config.workspace);
    try child_env.put("WEFT_ENV", names_spec);

    const shell = child_env.get("SHELL") orelse "/bin/sh";
    const argv: []const []const u8 = if (cmds.len > 0)
        cmds
    else
        &.{shell};

    const argv_z = try alloc.allocSentinel(?[*:0]const u8, argv.len + 2, null);
    argv_z[0] = "env";
    argv_z[1] = "--";
    for (argv, argv_z[2..]) |arg, *dst|
        dst.* = try alloc.dupeSentinel(u8, arg, 0);

    const envp_z = try alloc.allocSentinel(?[*:0]const u8, child_env.count(), null);
    for (envp_z, child_env.keys(), child_env.values()) |*dst, k, v|
        dst.* = try alloc.printSentinel("{s}={s}", .{ k, v }, 0);

    const uid = std.os.linux.getuid();
    const gid = std.os.linux.getgid();
    var uid_map_buf: [64]u8 = undefined;
    var gid_map_buf: [64]u8 = undefined;
    const uid_map = try std.fmt.bufPrint(&uid_map_buf, "{d} {d} 1\n", .{ uid, uid });
    const gid_map = try std.fmt.bufPrint(&gid_map_buf, "{d} {d} 1\n", .{ gid, gid });

    log.info("running command", .{});
    const pid_rc = std.os.linux.fork();
    const fork_err = std.os.linux.errno(pid_rc);
    if (fork_err != .SUCCESS) {
        log.err("fork failed: {s}", .{@tagName(fork_err)});
        return error.ForkFailed;
    }

    if (pid_rc == 0) {
        if (std.os.linux.errno(std.os.linux.unshare(std.os.linux.CLONE.NEWUSER | std.os.linux.CLONE.NEWNS)) != .SUCCESS) {
            const msg = "error(env): unshare(CLONE_NEWUSER | CLONE_NEWNS) failed\n";
            _ = std.os.linux.write(2, msg.ptr, msg.len);
            std.os.linux.exit_group(126);
        }

        setgroups: {
            const rc = std.os.linux.openat(std.os.linux.AT.FDCWD, "/proc/self/setgroups", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
            if (std.os.linux.errno(rc) != .SUCCESS)
                break :setgroups;
            const fd: std.os.linux.fd_t = @intCast(rc);
            defer _ = std.os.linux.close(fd);
            _ = std.os.linux.write(fd, "deny", 4);
        }

        for ([_]struct { path: [*:0]const u8, data: []const u8 }{
            .{ .path = "/proc/self/uid_map", .data = uid_map },
            .{ .path = "/proc/self/gid_map", .data = gid_map },
        }) |map| {
            const rc = std.os.linux.openat(std.os.linux.AT.FDCWD, map.path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
            if (std.os.linux.errno(rc) != .SUCCESS) {
                const msg = "error(env): failed to open uid_map/gid_map\n";
                _ = std.os.linux.write(2, msg.ptr, msg.len);
                std.os.linux.exit_group(126);
            }
            const fd: std.os.linux.fd_t = @intCast(rc);
            defer _ = std.os.linux.close(fd);
            const wrc = std.os.linux.write(fd, map.data.ptr, map.data.len);
            if (std.os.linux.errno(wrc) != .SUCCESS or wrc != map.data.len) {
                const msg = "error(env): failed to write uid_map/gid_map\n";
                _ = std.os.linux.write(2, msg.ptr, msg.len);
                std.os.linux.exit_group(126);
            }
        }

        if (std.os.linux.errno(std.os.linux.mount(null, "/", null, std.os.linux.MS.REC | std.os.linux.MS.PRIVATE, 0)) != .SUCCESS) {
            const msg = "error(env): failed to make mounts private\n";
            _ = std.os.linux.write(2, msg.ptr, msg.len);
            std.os.linux.exit_group(126);
        }

        const bind_err = std.os.linux.errno(std.os.linux.mount("/var/lib/weft/nix/store", "/nix/store", null, std.os.linux.MS.BIND | std.os.linux.MS.REC, 0));
        if (bind_err != .SUCCESS) {
            const msg = if (bind_err == .NOENT)
                "error(env): /nix/store mountpoint does not exist (run 'sudo mkdir -p /nix/store' once)\n"
            else
                "error(env): failed to bind-mount /var/lib/weft/nix/store onto /nix/store\n";
            _ = std.os.linux.write(2, msg.ptr, msg.len);
            std.os.linux.exit_group(126);
        }

        _ = std.os.linux.mount(null, "/nix/store", null, std.os.linux.MS.BIND | std.os.linux.MS.REMOUNT | std.os.linux.MS.RDONLY | std.os.linux.MS.REC, 0);

        if (std.os.linux.errno(std.os.linux.execve("/usr/bin/env", argv_z.ptr, envp_z.ptr)) == .NOENT)
            _ = std.os.linux.execve("/bin/env", argv_z.ptr, envp_z.ptr);
        const msg = "error(env): failed to exec env\n";
        _ = std.os.linux.write(2, msg.ptr, msg.len);
        std.os.linux.exit_group(127);
    } else {
        const child_pid: std.os.linux.pid_t = @intCast(pid_rc);
        var status: u32 = 0;
        while (true) {
            const werr = std.os.linux.errno(std.os.linux.waitpid(child_pid, @ptrCast(&status), 0));
            if (werr == .INTR)
                continue
            else if (werr != .SUCCESS)
                return error.WaitFailed
            else
                break;
        }

        const code: u8 = if (std.os.linux.W.IFEXITED(status))
            std.os.linux.W.EXITSTATUS(status)
        else if (std.os.linux.W.IFSIGNALED(status))
            128 + @as(u8, @truncate(@backingInt(std.os.linux.W.TERMSIG(status))))
        else
            1;
        if (code != 0)
            std.process.exit(code);
    }
}
