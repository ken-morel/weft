const std = @import("std");

const DaemonInstall = @import("../daemon/DaemonInstall.zig");
const World = @import("../daemon/World.zig");
const domain = @import("../domain/domain.zig");
const chown = domain.chown;
const paths = @import("../domain/paths.zig");
const Task = @import("../domain/Task.zig");
const mount = @import("mount.zig");
const log = std.log.scoped(.supervisor_init);

fn bringUpLoopback() !void {
    const linux = std.os.linux;
    const sock_rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(sock_rc) != .SUCCESS)
        return error.LoopbackSocketFailed;
    const fd: linux.fd_t = @intCast(sock_rc);
    defer _ = linux.close(fd);

    var ifr: linux.ifreq = std.mem.zeroes(linux.ifreq);
    @memcpy(ifr.ifrn.name[0..2], "lo");

    if (linux.errno(linux.ioctl(fd, linux.SIOCGIFFLAGS, @intFromPtr(&ifr))) != .SUCCESS)
        return error.LoopbackGetFlagsFailed;

    ifr.ifru.flags.UP = true;
    ifr.ifru.flags.RUNNING = true;

    if (linux.errno(linux.ioctl(fd, linux.SIOCSIFFLAGS, @intFromPtr(&ifr))) != .SUCCESS)
        return error.LoopbackSetFlagsFailed;
}

pub fn doInit(gpa: std.mem.Allocator, io: std.Io, task: Task, isolate: DaemonInstall.Isolate) !void {
    const empty_mask = std.os.linux.sigemptyset();
    _ = std.os.linux.sigprocmask(std.os.linux.SIG.SETMASK, &empty_mask, null);
    _ = std.os.linux.syscall3(.setpriority, 0, 0, comptime @bitCast(@as(isize, -10)));

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    var barena: std.heap.ArenaAllocator = .init(gpa);
    defer barena.deinit();
    const balloc = barena.allocator();

    const spec = try task.readSpec(gpa, alloc, io);
    log.info("spawning task {f}", .{task.id});
    const workspace = task.getWorkspace();
    const uid = try workspace.uid(alloc, io);
    const username = try alloc.print("weft-{s}", .{workspace.name});

    const rootfs_path = try alloc.printSentinel(paths.task_run_root, task.id.wpd(), 0);
    const host_home = try alloc.printSentinel(paths.workspace_home, task.id.w(), 0);
    const host_cwd = try alloc.printSentinel(paths.scratch_cwd, task.id.wpd(), 0);
    const host_sock = try alloc.printSentinel(paths.task_run_sock, task.id.wpd(), 0);
    const cwd: std.Io.Dir = .cwd();

    var cgroup_procs_file: ?std.Io.File = if (isolate.cgroups) cg: {
        defer _ = barena.reset(.retain_capacity);
        const cgroup = try task.cgroup(balloc);
        const procs_path = try std.fs.path.join(balloc, &.{ cgroup.path, "cgroup.procs" });
        break :cg try cwd.openFile(io, procs_path, .{ .mode = .write_only });
    } else null;
    defer if (cgroup_procs_file) |f|
        f.close(io);

    if (!isolate.cgroups or (!isolate.mount and !isolate.pid))
        _ = std.os.linux.setsid();

    if (isolate.mount) {
        const isolate_bin = isolate.bin or spec.tune.io.isolate_host_bin;
        var flags: usize = std.os.linux.CLONE.NEWNS | std.os.linux.CLONE.NEWUTS | std.os.linux.CLONE.NEWIPC;
        if (isolate.net and spec.tune.net.private)
            flags |= std.os.linux.CLONE.NEWNET;

        if (std.os.linux.errno(std.os.linux.unshare(flags)) != .SUCCESS)
            return error.UnshareFailed;
        if (isolate.net and spec.tune.net.private)
            try bringUpLoopback();
        log.debug("unshared namespaces", .{});

        try mount.isolate();
        try mount.mountFs("tmpfs", rootfs_path, "tmpfs", "size=16m,mode=0755", true);
        if (std.os.linux.errno(std.os.linux.chdir(rootfs_path.ptr)) != .SUCCESS)
            return error.ChdirFailed;

        log.debug("rootfs tmpfs mounted", .{});

        {
            var rootfs_dir = try cwd.openDir(io, rootfs_path, .{});
            defer rootfs_dir.close(io);

            const user_home_rel = try gpa.printSentinel("home/{s}", .{username}, 0);
            defer gpa.free(user_home_rel);
            for ([_][]const u8{
                "nix/store", "bin", "usr/local/bin", "run/weft",
                "proc",      "tmp", "dev/shm",       "etc",
                "work",      "in",  "out",           user_home_rel,
            }) |dir|
                try rootfs_dir.createDirPath(io, dir);

            _ = std.os.linux.symlinkat("/bin", rootfs_dir.handle, "usr/bin");

            const mounts = [_][:0]const u8{ "/lib", "/lib64", "/usr/lib", "/usr/lib64" };
            var has_mount: [mounts.len]bool = @splat(false);
            if (!isolate_bin) for (mounts, &has_mount) |m, *h| {
                const stat = cwd.statFile(
                    io,
                    m,
                    .{ .follow_symlinks = true },
                ) catch |e|
                    if (e != error.FileNotFound)
                        return e
                    else
                        continue;
                if (stat.kind == .directory) {
                    try rootfs_dir.createDirPath(io, m[1..]);
                    h.* = true;
                } else log.warn("stat on {s} reported kind {any}", .{ m, stat.kind });
            };

            const script = spec.script orelse unreachable;
            try rootfs_dir.writeFile(io, .{
                .data = script,
                .sub_path = "entry",
                .flags = .{ .permissions = .executable_file },
            });

            {
                defer _ = barena.reset(.retain_capacity);
                const passwd = try balloc.print(
                    \\root:x:0:0:root:/root:/bin/sh
                    \\{s}:x:{d}:{d}:{s}:/home/{s}:/bin/sh
                    \\nobody:x:65534:65534:nobody:/nonexistent:/bin/false
                ,
                    .{ username, uid, uid, username, username },
                );
                try rootfs_dir.writeFile(
                    io,
                    .{ .data = passwd, .sub_path = "etc/passwd" },
                );

                const group = try balloc.print(
                    \\root:x:0:
                    \\{s}:x:{d}:
                    \\nobody:x:65534:
                ,
                    .{ username, uid },
                );
                try rootfs_dir.writeFile(
                    io,
                    .{ .data = group, .sub_path = "etc/group" },
                );

                try rootfs_dir.writeFile(
                    io,
                    .{
                        .data = spec.tune.net.hosts,
                        .sub_path = "etc/hosts",
                    },
                );
            }

            try mount.bind(
                paths.weft_nix_store,
                "nix/store",
                .{ .read_only = true, .allow_exec = true },
            );
            if (!isolate_bin) host_bin: {
                try mount.bind(
                    paths.weft_bin,
                    "bin",
                    .{ .read_only = true, .allow_exec = true },
                );

                for (mounts, has_mount) |m, h|
                    if (h)
                        try mount.bind(
                            m,
                            m[1..],
                            .{ .read_only = true, .allow_exec = true },
                        );

                //TODO: Check if we need to link more things in /etc
                if (cwd.statFile(io, "/etc/ld.so.cache", .{ .follow_symlinks = true })) |_| {
                    try rootfs_dir.writeFile(io, .{ .data = "", .sub_path = "etc/ld.so.cache" });
                    try mount.bind("/etc/ld.so.cache", "etc/ld.so.cache", .{ .read_only = true });
                } else |err| if (err != error.FileNotFound)
                    return err;
                break :host_bin;
            }

            if (!spec.tune.net.private) {
                try rootfs_dir.writeFile(io, .{ .data = "", .sub_path = "etc/resolv.conf" });
                try mount.bind("/etc/resolv.conf", "etc/resolv.conf", .{ .read_only = true });

                inline for (.{
                    .{ "/etc/ssl", "etc/ssl" },
                    .{ "/etc/ca-certificates", "etc/ca-certificates" },
                    .{ "/etc/pki", "etc/pki" },
                }) |cert_pair| if (cwd.openDir(io, cert_pair.@"0", .{})) |dir| {
                    dir.close(io);
                    try rootfs_dir.createDirPath(io, cert_pair.@"1");
                    try mount.bind(cert_pair.@"0", cert_pair.@"1", .{ .read_only = true });
                } else |err| if (err != error.FileNotFound)
                    return err;
            }

            try mount.bind(host_home, user_home_rel, .{ .read_only = false, .allow_exec = true });
            try mount.bind(host_cwd, "work", .{ .read_only = false, .allow_exec = true });

            const world: World = .{ .id = try task.readWorld(balloc, io) };
            const weft_exe = try world.binary(balloc);
            try rootfs_dir.writeFile(io, .{ .data = "", .sub_path = "usr/local/bin/weft" });
            try mount.bind(weft_exe, "usr/local/bin/weft", .{ .read_only = true, .allow_exec = true });

            try rootfs_dir.writeFile(io, .{ .data = "", .sub_path = "run/weft/supervisor.sock" });
            try mount.bind(host_sock, "run/weft/supervisor.sock", .{ .read_only = false });

            try mount.mountFs("proc", "proc", "proc", null, false);
            const tmp_cap: u64 = if (spec.tune.mem.max) |m| @min(m, 512 << 20) else 512 << 20;
            const shm_cap: u64 = if (spec.tune.mem.max) |m| @min(m, 256 << 20) else 256 << 20;
            const tmp_opts = try balloc.printSentinel("mode=1777,size={d}", .{tmp_cap}, 0);
            const shm_opts = try balloc.printSentinel("mode=1777,size={d}", .{shm_cap}, 0);
            try mount.mountFs("tmpfs", "tmp", "tmpfs", tmp_opts, true);
            try mount.mountFs("tmpfs", "dev/shm", "tmpfs", shm_opts, false);

            inline for (.{ "null", "zero", "full", "random", "urandom" }) |dev| {
                try rootfs_dir.writeFile(
                    io,
                    .{ .data = "", .sub_path = "dev/" ++ dev },
                );
                try mount.bind(
                    "/dev/" ++ dev,
                    "dev/" ++ dev,
                    .{ .read_only = false, .allow_dev = true },
                );
            }

            for (spec.inputs) |inp| {
                defer _ = barena.reset(.retain_capacity);
                const target_in = try balloc.printSentinel(
                    "in/{s}",
                    .{inp},
                    0,
                );
                try rootfs_dir.createDirPath(io, target_in);
                const host_in = try balloc.printSentinel(
                    paths.artifact,
                    task.id.w_d(inp),
                    0,
                );
                try mount.bind(
                    host_in,
                    target_in,
                    .{ .read_only = true, .allow_exec = true },
                );
            }

            for (spec.outputs) |out| {
                defer _ = barena.reset(.retain_capacity);
                const target_out = try balloc.printSentinel(
                    "out/{s}",
                    .{out},
                    0,
                );
                try rootfs_dir.createDirPath(io, target_out);
                const host_out = try balloc.printSentinel(
                    paths.scratch_output,
                    task.id.wpd_(out),
                    0,
                );
                try mount.bind(host_out, target_out, .{ .read_only = false, .allow_exec = true });
            }

            for (spec.keep) |k| {
                defer _ = barena.reset(.retain_capacity);
                const target_keep = try std.fs.path.joinZ(balloc, &.{ "work", k.@"1" });
                try domain.createDirPathOwned(io, rootfs_dir, target_keep, uid);
            }
            for (spec.keep) |k| {
                defer _ = barena.reset(.retain_capacity);
                const target_keep = try std.fs.path.joinZ(balloc, &.{ "work", k.@"1" });
                const host_keep = try balloc.printSentinel(
                    paths.keep,
                    task.id.w_(k.@"0"),
                    0,
                );
                try mount.bind(
                    host_keep,
                    target_keep,
                    .{ .read_only = false, .allow_exec = true },
                );
            }
            for (spec.mounts) |m| {
                defer _ = barena.reset(.retain_capacity);
                const target, const mode, const source = m;
                const target_nul = try balloc.dupeSentinel(u8, target, 0);
                switch (mode) {
                    .read, .read_write, .shared => {
                        const source_host = if (std.fs.path.isAbsolute(source))
                            try balloc.dupeSentinel(u8, source, 0)
                        else
                            try balloc.printSentinel("{s}/{s}", .{ host_cwd, source }, 0);
                        if (cwd.openDir(io, source_host, .{})) |d| {
                            d.close(io);
                            try domain.createDirPathOwned(io, rootfs_dir, target, null);
                        } else |err| if (err != error.NotDir)
                            return err
                        else {
                            const parent, const owns_parent = if (std.fs.path.dirname(target)) |p|
                                .{ try domain.openDirPathSafe(rootfs_dir, p, null), true }
                            else
                                .{ rootfs_dir, false };
                            defer if (owns_parent) {
                                _ = std.os.linux.close(parent.handle);
                            };
                            const base = std.fs.path.basename(target);
                            const base_z = try std.posix.toPosixPath(base);
                            const fd_rc = std.os.linux.openat(
                                parent.handle,
                                &base_z,
                                .{
                                    .ACCMODE = .WRONLY,
                                    .CREAT = true,
                                    .EXCL = true,
                                    .NOFOLLOW = true,
                                    .CLOEXEC = true,
                                },
                                0o600,
                            );
                            switch (std.os.linux.errno(fd_rc)) {
                                .SUCCESS => _ = std.os.linux.close(@intCast(fd_rc)),
                                .EXIST => {
                                    const st = try parent.statFile(io, base, .{ .follow_symlinks = false });
                                    if (st.kind != .file)
                                        return error.UnsafePath;
                                },
                                else => return error.UnsafePath,
                            }
                        }
                        try mount.bind(
                            source_host,
                            target_nul,
                            .{
                                .read_only = (mode == .read),
                                .allow_exec = true,
                                .idmap = if (mode == .shared)
                                    uid
                                else
                                    null,
                                .proc_root = "proc",
                            },
                        );
                    },
                    .tmpfs => {
                        try domain.createDirPathOwned(io, rootfs_dir, target, null);
                        const mount_opts = try balloc.printSentinel("mode=1777,size={d}", .{tmp_cap}, 0);
                        try mount.mountFs(
                            "tmpfs",
                            target_nul,
                            "tmpfs",
                            mount_opts,
                            true,
                        );
                    },
                }
            }
        }

        log.debug("sandbox filesystem ready", .{});
        try mount.lockReadOnly(".");
        try mount.pivotRoot(".");
        if (std.os.linux.errno(std.os.linux.chdir("/work")) != .SUCCESS)
            return error.ChdirFailed;
    } else {
        if (isolate.net and spec.tune.net.private) {
            if (std.os.linux.errno(std.os.linux.unshare(std.os.linux.CLONE.NEWNET)) != .SUCCESS)
                return error.UnshareFailed;
            try bringUpLoopback();
        }

        try cwd.createDirPath(io, "/nix");

        cwd.symLink(
            io,
            paths.weft_nix_store,
            "/nix/store",
            .{ .is_directory = true },
        ) catch |e|
            if (e != error.PathAlreadyExists)
                return e;

        var rootfs_dir = try cwd.openDir(io, rootfs_path, .{});
        defer rootfs_dir.close(io);

        const script = spec.script orelse unreachable;
        try rootfs_dir.writeFile(io, .{
            .data = script,
            .sub_path = "entry",
            .flags = .{ .permissions = .executable_file },
        });

        try rootfs_dir.createDirPath(io, "in");
        for (spec.inputs) |inp| {
            defer _ = barena.reset(.retain_capacity);
            const host_in = try balloc.printSentinel(paths.artifact, task.id.w_d(inp), 0);
            const target_in = try balloc.printSentinel("in/{s}", .{inp}, 0);
            const err = std.os.linux.errno(std.os.linux.symlinkat(host_in.ptr, rootfs_dir.handle, target_in.ptr));
            if (err != .SUCCESS and err != .EXIST)
                return error.SymlinkFailed;
        }

        try rootfs_dir.createDirPath(io, "out");
        for (spec.outputs) |out| {
            defer _ = barena.reset(.retain_capacity);
            const host_out = try balloc.printSentinel(paths.scratch_output, task.id.wpd_(out), 0);
            const target_out = try balloc.printSentinel("out/{s}", .{out}, 0);
            const err = std.os.linux.errno(std.os.linux.symlinkat(host_out.ptr, rootfs_dir.handle, target_out.ptr));
            if (err != .SUCCESS and err != .EXIST)
                return error.SymlinkFailed;
        }

        var cwd_dir = try cwd.openDir(io, host_cwd, .{});
        defer cwd_dir.close(io);
        for (spec.keep) |k| {
            defer _ = barena.reset(.retain_capacity);
            const host_keep = try balloc.printSentinel(paths.keep, task.id.w_(k.@"0"), 0);
            const target_keep = try balloc.printSentinel("{s}", .{k.@"1"}, 0);
            if (std.fs.path.dirname(k.@"1")) |p|
                try domain.createDirPathOwned(io, cwd_dir, p, uid);
            const err = std.os.linux.errno(std.os.linux.symlinkat(host_keep.ptr, cwd_dir.handle, target_keep.ptr));
            if (err != .SUCCESS and err != .EXIST)
                return error.SymlinkFailed;
        }
        for (spec.mounts) |m| {
            defer _ = barena.reset(.retain_capacity);
            const target, const mode, const source = m;
            const target_nul = try balloc.dupeSentinel(u8, target, 0);
            if (std.fs.path.dirname(target)) |p|
                try domain.createDirPathOwned(io, cwd_dir, p, null);
            switch (mode) {
                .read, .read_write, .shared => {
                    const source_nul = if (std.fs.path.isAbsolute(source))
                        try balloc.dupeSentinel(u8, source, 0)
                    else
                        try balloc.printSentinel("{s}/{s}", .{ host_cwd, source }, 0);
                    const err = std.os.linux.errno(std.os.linux.symlinkat(source_nul.ptr, cwd_dir.handle, target_nul.ptr));
                    if (err != .SUCCESS and err != .EXIST)
                        return error.SymlinkFailed;
                },
                .tmpfs => {
                    var rand: [16]u8 = undefined;
                    io.random(&rand);
                    const scratch_path = try balloc.print(paths.scratch, task.id.wpd());
                    const tmp_path = try balloc.printSentinel("{s}tmp/{s}", .{ scratch_path, &std.fmt.bytesToHex(rand, .lower) }, 0);
                    try cwd.createDirPath(io, tmp_path);
                    try chown(cwd, tmp_path, uid, uid);
                    const err = std.os.linux.errno(std.os.linux.symlinkat(tmp_path.ptr, cwd_dir.handle, target_nul.ptr));
                    if (err != .SUCCESS and err != .EXIST)
                        return error.SymlinkFailed;
                },
            }
        }

        if (std.os.linux.errno(std.os.linux.chdir(host_cwd.ptr)) != .SUCCESS)
            return error.ChdirFailed;
    }

    var env_map = env_map: {
        var env_map: std.process.Environ.Map = .init(gpa);
        errdefer env_map.deinit();

        const home_val = if (isolate.mount)
            try alloc.print("/home/{s}", .{username})
        else
            host_home;

        try env_map.put("HOME", home_val);
        try env_map.put("USER", username);
        try env_map.put("LOGNAME", username);
        try env_map.put("TMPDIR", "/tmp");
        try env_map.put("IN", if (isolate.mount) "/in" else try alloc.print("{s}in", .{rootfs_path}));
        try env_map.put("OUT", if (isolate.mount) "/out" else try alloc.print("{s}out", .{rootfs_path}));
        try env_map.put("WEFT_PIPELINE", spec.id.pipeline);
        try env_map.put("WEFT_DEPLOYMENT", try alloc.dupe(u8, &spec.id.deployment.toString()));
        try env_map.put("WEFT_SUPERVISOR_SOCK", if (isolate.mount) "/run/weft/supervisor.sock" else host_sock);

        const base_path = if (isolate.mount)
            "/usr/local/bin:/bin"
        else
            "/usr/local/bin:" ++ paths.weft_bin ++ ":/usr/bin:/bin";

        const resolved_env: Task.Spec.Env = .{
            .vars = spec.vars,
            .pkgs = spec.pkgs,
            .paths = spec.paths,
        };
        try resolved_env.apply(gpa, &env_map, base_path, "/nix/store", spec.mode, spec.id.workspace);

        break :env_map env_map;
    };
    defer env_map.deinit();
    log.debug("environment ready, launching spawner", .{});

    const entry = if (isolate.mount)
        "/entry"
    else
        try alloc.print("{s}entry", .{rootfs_path});

    const uid_arg = try alloc.print("{d}", .{uid});
    const child = if (cgroup_procs_file) |f| child: {
        const fd_arg = try alloc.print("{d}", .{f.handle});
        const spawned = try std.process.spawn(io, .{
            .argv = &.{ "/proc/self/exe", "supervisor", "spawn", uid_arg, entry, "--cgroup-fd", fd_arg },
            .environ_map = &env_map,
            .inherit_files = &.{f},
        });
        f.close(io);
        cgroup_procs_file = null;
        break :child spawned;
    } else try std.process.spawn(io, .{
        .argv = &.{ "/proc/self/exe", "supervisor", "spawn", uid_arg, entry },
        .environ_map = &env_map,
    });
    _ = barena.reset(.free_all);
    const child_pid = child.id orelse unreachable;

    var status: u32 = 0;
    while (true) {
        const done = std.os.linux.waitpid(-1, @ptrCast(&status), 0);
        const err = std.os.linux.errno(done);
        if (err == .INTR)
            continue;
        if (err != .SUCCESS)
            return error.WaitFailed;
        log.debug("reaped pid {d}", .{done});
        if (done == child_pid) {
            const code: u8 = if (std.os.linux.W.IFEXITED(status))
                std.os.linux.W.EXITSTATUS(status)
            else
                128 + @as(u8, @truncate(@backingInt(std.os.linux.W.TERMSIG(status))));
            if (code != 0)
                log.err("task exited with code {d}", .{code})
            else
                log.info("task exited successfully", .{});
            std.os.linux.exit_group(code);
        }
    }
}
