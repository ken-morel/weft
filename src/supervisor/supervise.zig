const std = @import("std");

const DaemonInstall = @import("../daemon/DaemonInstall.zig");
const domain = @import("../domain/domain.zig");
const chown = domain.chown;
const log = @import("../domain/log.zig").log;
const paths = @import("../domain/paths.zig");
const spawn = @import("../domain/spawn.zig").spawn;
const Task = @import("../domain/Task.zig");
const Weft = @import("../domain/Weft.zig");
const nix = @import("../nix/nix.zig");
const EventFd = @import("../util/EventFd.zig");
const zoto = @import("../util/zoto.zig");
const supervised = @import("supervised.zig");

const default_max_pids = 256;
const max_freeze_depth = 64;

fn handle_siblings(
    gpa: std.mem.Allocator,
    io: std.Io,
    task: *const Task,
    do_sibling: Weft.Pipeline.HandleSibling,
) !bool {
    log(.supervisor_supervise, .info, "resolving sibling policies...", .{});

    if (do_sibling.poll == 0) {
        log(.supervisor_supervise, .err, "task has invalid sibling.poll of {d}", .{do_sibling.poll});
        return error.InvalidSiblingConfig;
    }

    var waited: u32 = 0;
    while (waited < do_sibling.wait) : (waited += do_sibling.poll) {
        const sibling = try first_active_sibling(gpa, io, task) orelse break;
        const sibling_cgroup_name = try sibling.cgroup_name(gpa);
        defer gpa.free(sibling_cgroup_name);
        log(.supervisor_supervise, .warn, "waiting {d}s for active sibling {s}...", .{ do_sibling.wait - waited, sibling_cgroup_name });
        try std.Io.sleep(io, .fromSeconds(do_sibling.poll), .awake);
    }
    if (waited == 0)
        log(.supervisor_supervise, .debug, "no active siblings found", .{});
    if (waited > 0)
        log(.supervisor_supervise, .info, "well, waited long enough", .{});

    switch (do_sibling.then) {
        .ignore => {},
        .kill => {
            var siblings = try task.siblings(io, true);
            defer siblings.deinit(io);
            while (try siblings.next(io)) |sibling|
                if (try sibling.is_active(gpa, io)) {
                    const name = try sibling.cgroup_name(gpa);
                    defer gpa.free(name);
                    log(.supervisor_supervise, .info, "killing active sibling {s}", .{name});
                    try sibling.kill(gpa, io);
                };
        },
        .fail => if (try first_active_sibling(gpa, io, task)) |_| {
            log(.supervisor_supervise, .err, "sibling is still active after timeout; failing task", .{});
            return error.SiblingRunning;
        },
        .skip => if (try first_active_sibling(gpa, io, task)) |_| {
            log(.supervisor_supervise, .info, "sibling is active; skipping task", .{});
            return true;
        },
    }
    return false;
}

fn first_active_sibling(gpa: std.mem.Allocator, io: std.Io, task: *const Task) !?Task {
    var siblings = try task.siblings(io, true);
    defer siblings.deinit(io);
    return while (try siblings.next(io)) |sibling| {
        if (try sibling.is_active(gpa, io))
            break sibling;
    } else null;
}
fn freeze_dir(io: std.Io, dir: std.Io.Dir, depth: u8) !void {
    if (depth > max_freeze_depth) {
        log(.supervisor_freeze_dir, .err, "Artifact directory too nested to freeze. Limit={d}", .{max_freeze_depth});
        return error.FreezeTooDeep;
    }

    try chown(dir, ".", 0, 0);
    const dir_mode = (try dir.stat(io)).permissions.toMode();
    _ = std.os.linux.fchmod(dir.handle, 0o444 | (dir_mode & 0o111));

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        const name_z = try std.posix.toPosixPath(entry.name);
        _ = std.os.linux.fchownat(dir.handle, &name_z, 0, 0, std.os.linux.AT.SYMLINK_NOFOLLOW);

        if (entry.kind == .directory) {
            var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
            defer sub.close(io);
            try freeze_dir(io, sub, depth + 1);
        } else if (entry.kind == .file) {
            var f = try dir.openFile(io, entry.name, .{});
            defer f.close(io);
            const file_mode = (try f.stat(io)).permissions.toMode();
            _ = std.os.linux.fchmod(f.handle, 0o444 | (file_mode & 0o111));
        }
    }
}

fn harvest_outputs(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    task: Task,
    outputs: []const []const u8,
) !void {
    var barena: std.heap.ArenaAllocator = .init(gpa);
    defer barena.deinit();
    const balloc = barena.allocator();

    log(.supervisor_supervise, .info, "harvesting {d} output(s)", .{outputs.len});
    for (outputs) |output| {
        defer _ = barena.reset(.free_all);
        log(.supervisor_supervise, .debug, "harvesting output {s}", .{output});
        const out_sub = try balloc.printSentinel(paths.scratch_output, task.id.wpd_(output), 0);

        {
            var staged = try cwd.openDir(io, out_sub, .{ .iterate = true });
            defer staged.close(io);
            try freeze_dir(io, staged, 0);
        }

        const artifact_path = try balloc.print(paths.artifact, task.id.w_d(output));

        cwd.deleteTree(
            io,
            artifact_path,
        ) catch |e|
            if (e != error.FileNotFound)
                return e;

        if (std.fs.path.dirname(artifact_path)) |artifact_parent|
            try cwd.createDirPath(io, artifact_parent);

        try cwd.rename(out_sub, cwd, artifact_path, io);
    }
}

pub fn do_supervise(gpa: std.mem.Allocator, io: std.Io, task: Task, isolate: DaemonInstall.Isolate) !void {
    _ = std.os.linux.syscall3(.setpriority, 0, 0, 10);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    var barena: std.heap.ArenaAllocator = .init(gpa);
    defer barena.deinit();
    const balloc = barena.allocator();

    const cwd: std.Io.Dir = .cwd();

    const run_dir_path = try alloc.print(paths.task_run, task.id.wpd());
    const run_root_path = try alloc.print(paths.task_run_root, task.id.wpd());
    const task_dir_path = try alloc.print(paths.task, task.id.wpd());
    const scratch_path = try alloc.print(paths.scratch, task.id.wpd());
    const active_link_path = try alloc.printSentinel(paths.active_link, task.id.wpd(), 0);
    const in_fifo_path = try alloc.printSentinel(paths.task_run_in, task.id.wpd(), 0);

    {
        const log_path = try balloc.print(paths.task_log, task.id.wpd());
        const log_file = try cwd.createFile(io, log_path, .{
            .truncate = false,
            .permissions = domain.read_only_user_permissions,
        });

        const in_fd = std.os.linux.open(in_fifo_path.ptr, .{ .ACCMODE = .RDWR }, 0);
        if (std.os.linux.errno(in_fd) == .SUCCESS) {
            const fd: std.os.linux.fd_t = @intCast(in_fd);
            if (fd != std.posix.STDIN_FILENO) {
                _ = std.os.linux.dup2(fd, std.posix.STDIN_FILENO);
                _ = std.os.linux.close(fd);
            }
        }

        defer log_file.close(io);
        _ = std.os.linux.dup2(log_file.handle, std.posix.STDOUT_FILENO);
        _ = std.os.linux.dup2(log_file.handle, std.posix.STDERR_FILENO);
    }

    const cgroup_name = try task.cgroup_name(gpa);
    defer gpa.free(cgroup_name);
    log(.supervisor_supervise, .info, "supervising task {s}", .{cgroup_name});

    const sig_fd: EventFd = try .signal(&.{ .TERM, .TSTP, .CONT }, .{});
    defer sig_fd.deinit();

    const spec = try task.read_spec(gpa, alloc, io);
    try task.write_status(gpa, io, .preparing);
    errdefer task.write_status(gpa, io, .{ .failed = error.TaskSpawnFailed }) catch {};

    ensure_dirs: {
        try cwd.createDirPath(io, run_root_path);
        try cwd.createDirPath(io, run_dir_path);
        try cwd.createDirPath(io, scratch_path);
        try cwd.symLinkAtomic(
            io,
            task_dir_path,
            active_link_path,
            .{ .is_directory = true },
        );
        break :ensure_dirs;
    }
    defer {
        cwd.deleteTree(io, run_dir_path) catch {};
        cwd.deleteTree(io, scratch_path) catch {};
        cwd.deleteFile(io, active_link_path) catch {};
    }
    write_pid: {
        defer _ = barena.reset(.free_all);
        try domain.write_file_atomic(
            io,
            cwd,
            try balloc.print(paths.task_run_pid, task.id.wpd()),
            try balloc.print("{d}", .{std.os.linux.getpid()}),
            .{ .replace = true },
        );
        break :write_pid;
    }

    if (spec.pkgs.len > 0) {
        log(.supervisor_supervise, .info, "preparing {d} nix package(s)...", .{spec.pkgs.len});
        var client: std.http.Client = .{
            .io = io,
            .allocator = gpa,
        };
        defer client.deinit();

        const done_ev: EventFd = try .manual(.{});
        defer done_ev.deinit();

        var group: std.Io.Group = .init;
        defer group.cancel(io);
        var first_err: std.atomic.Value(u16) = .init(0);
        var permits: std.Io.Semaphore = .{ .permits = nix.max_parallel_downloads };

        for (spec.pkgs) |pkg| {
            try spawn(io, struct {
                fn run(g: std.mem.Allocator, i: std.Io, c: *std.http.Client, p: []const u8, ev: EventFd, err_out: *std.atomic.Value(u16), sem: *std.Io.Semaphore) !void {
                    defer ev.notify(1) catch {};
                    log(.supervisor_supervise, .debug, "installing nix package {s}", .{p});
                    nix.install_package(
                        g,
                        i,
                        c,
                        p,
                        sem,
                    ) catch |err| {
                        if (err != error.Canceled)
                            _ = err_out.cmpxchgStrong(
                                0,
                                @intFromError(err),
                                .acq_rel,
                                .monotonic,
                            );
                        return err;
                    };
                }
            }.run, .{ gpa, io, &client, pkg, done_ev, &first_err, &permits }, .{ .group = &group, .permits = &permits });
        }

        var done: u64 = 0;
        while (done < spec.pkgs.len) {
            const ready = try EventFd.poll(2, .{ done_ev, sig_fd }, null);
            if (ready.is_readable(1))
                while (sig_fd.read_signal()) |sig|
                    if (sig == .TERM) {
                        log(.supervisor_supervise, .warn, "task killed while fetching nix packages", .{});
                        group.cancel(io);
                        try task.write_status(gpa, io, .killed);
                        return;
                    };
            if (ready.is_readable(0))
                done += done_ev.read_count() orelse 0;
        }

        try group.await(io);
        const err_code = first_err.load(.acquire);
        if (err_code != 0)
            return @errorFromInt(err_code);
        log(.supervisor_supervise, .info, "all nix packages installed", .{});
    }

    if (spec.script == null) {
        log(.supervisor_supervise, .debug, "Creating empty outputs for pipeline", .{});
        for (spec.outputs) |output| {
            defer _ = barena.reset(.free_all);

            const artifact_path = try balloc.print(paths.artifact, task.id.w_d(output));

            cwd.deleteTree(
                io,
                artifact_path,
            ) catch |e|
                if (e != error.FileNotFound)
                    return e;
            try cwd.createDirPath(io, artifact_path);
        }
        try task.write_status(gpa, io, .done);
        return;
    }

    log(.supervisor_supervise, .debug, "task directories and active link ready", .{});

    const workspace = task.get_workspace();
    const uid = try workspace.uid(gpa, io);

    prepare_files: {
        defer _ = barena.reset(.free_all);
        const home_path = try balloc.printSentinel(paths.workspace_home, task.id.w(), 0);
        try cwd.createDirPath(io, home_path);
        try chown(cwd, home_path, uid, uid);

        const cwd_path = try balloc.printSentinel(paths.scratch_cwd, task.id.wpd(), 0);
        try cwd.createDirPath(io, cwd_path);
        try chown(cwd, cwd_path, uid, uid);

        for (spec.outputs) |output| {
            const out_sub = try balloc.printSentinel(paths.scratch_output, task.id.wpd_(output), 0);
            try cwd.createDirPath(io, out_sub);
            try chown(cwd, out_sub, uid, uid);
        }

        for (spec.keep) |k| {
            const keep_host = try balloc.printSentinel(paths.keep, task.id.w_(k.@"0"), 0);
            try cwd.createDirPath(io, keep_host);
            try chown(cwd, keep_host, uid, uid);
        }
        break :prepare_files;
    }
    log(.supervisor_supervise, .debug, "prepared home/cwd/outputs/keep directories", .{});

    const skip = if (spec.service == null or (spec.service orelse unreachable).siblings == .start)
        try handle_siblings(gpa, io, &task, spec.sibling)
    else
        false;
    var harvested = false;

    while (sig_fd.read_signal()) |sig|
        if (sig == .TERM) {
            log(.supervisor_supervise, .info, "task killed before spawn", .{});
            try task.write_status(gpa, io, .killed);
            return;
        };

    if (skip)
        log(.supervisor_supervise, .info, "task skipped", .{})
    else {
        if (isolate.pid) {
            if (std.os.linux.errno(std.os.linux.unshare(std.os.linux.CLONE.NEWPID)) != .SUCCESS)
                return error.UnsharePidFailed;
            log(.supervisor_supervise, .debug, "unshared pid namespace", .{});
        }

        const maybe_cgroup = if (isolate.cgroups) cg: {
            var cgroup = try task.cgroup(gpa);
            try cgroup.create(io);
            log(.supervisor_supervise, .debug, "Configuring cgroup: {s}", .{cgroup.path});
            log(.supervisor_supervise, .debug, "cgroup created", .{});

            const tune = &spec.tune;
            if ((tune.cpu.quota orelse tune.cpu.max) != null)
                try cgroup.cpu_max_set(gpa, io, tune.cpu.quota, tune.cpu.max);
            if (tune.io.io_weight) |w|
                try cgroup.io_weight_set(gpa, io, w);
            if (tune.mem.max) |r|
                try cgroup.memory_max_set(gpa, io, r);
            if (tune.mem.high) |r|
                try cgroup.memory_high_set(gpa, io, r);
            if (tune.mem.swap.max) |s|
                try cgroup.memory_swap_max_set(gpa, io, s);
            try cgroup.pids_max_set(gpa, io, tune.io.pids_max orelse default_max_pids);
            log(.supervisor_supervise, .debug, "cgroup configured", .{});
            break :cg cgroup;
        } else null;
        var cgroup_mut = maybe_cgroup;
        defer if (cgroup_mut) |*cgroup| {
            cgroup.kill(gpa, io) catch {};
            cgroup.destroy(io) catch {};
            cgroup.deinit(gpa);
        };

        const sock_path = try alloc.printSentinel(paths.task_run_sock, task.id.wpd(), 0);
        std.Io.Dir.deleteFileAbsolute(io, sock_path) catch |err|
            if (err != error.FileNotFound)
                return err;
        const sock_addr: std.Io.net.UnixAddress = try .init(sock_path);
        var sock_srv = try sock_addr.listen(io, .{});
        defer sock_srv.deinit(io);
        defer std.Io.Dir.deleteFileAbsolute(io, sock_path) catch {};
        try chown(cwd, sock_path, uid, uid);
        _ = std.os.linux.fchmodat(std.os.linux.AT.FDCWD, sock_path.ptr, 0o600);

        const isolate_arg = try alloc.print("{d}", .{@backingInt(isolate)});
        var depl_buf = task.id.deployment.to_string();
        const child = try std.process.spawn(io, .{
            .argv = &.{
                "/proc/self/exe",
                "supervisor",
                "init",
                task.id.workspace,
                task.id.pipeline,
                &depl_buf,
                isolate_arg,
            },
        });
        const child_pid: std.posix.pid_t = child.id orelse unreachable;
        defer if (!isolate.cgroups) {
            _ = std.os.linux.kill(-child_pid, .KILL);
            _ = std.os.linux.kill(child_pid, .KILL);
        };
        errdefer _ = std.os.linux.kill(child_pid, .KILL);

        const pid_fd: EventFd = try .pid(child_pid, .{});
        defer pid_fd.deinit();
        const sock_ev: EventFd = .from_fd(sock_srv.socket.handle);

        log(.supervisor_supervise, .debug, "task running in sandbox (pid {d})", .{child_pid});

        try task.write_status(gpa, io, .running);

        const deadline_ns: ?i96 = if (spec.timeout) |secs|
            std.Io.Clock.now(.awake, io).nanoseconds + @as(i96, secs) * std.time.ns_per_s
        else
            null;
        const service_deadline_ns: ?i96 = if (spec.service) |svc| switch (svc.ready) {
            .after, .within => |secs| std.Io.Clock.now(.awake, io).nanoseconds + @as(i96, secs) * std.time.ns_per_s,
        } else null;

        var child_status: u32 = 0;
        var killed = false;
        var skipped_at_ready = false;
        var serving = false;
        var timed_out = false;
        const term: std.process.Child.Term = term: {
            while (true) {
                const now_ns = std.Io.Clock.now(.awake, io).nanoseconds;
                const next_dl: ?i96 = if (!serving)
                    if (deadline_ns) |d|
                        if (service_deadline_ns) |sd|
                            @min(d, sd)
                        else
                            d
                    else
                        service_deadline_ns
                else
                    deadline_ns;

                const timeout_ms: ?i32 = if (next_dl) |dl| timeout_ms: {
                    const rem_ns = dl - now_ns;
                    if (rem_ns <= 0)
                        break :timeout_ms 0;
                    const rem_ms = @divFloor(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
                    break :timeout_ms @intCast(@min(rem_ms, std.math.maxInt(i32)));
                } else null;

                const ready = try EventFd.poll(3, .{ pid_fd, sig_fd, sock_ev }, timeout_ms);
                if (ready.interrupted)
                    continue;

                var enter_serving = false;
                if (ready.timed_out()) {
                    const poll_now = std.Io.Clock.now(.awake, io).nanoseconds;
                    if (deadline_ns != null and !timed_out and poll_now >= (deadline_ns orelse unreachable)) {
                        log(.supervisor_supervise, .err, "task timed out after {d}s, terminating", .{spec.timeout orelse 0});
                        timed_out = true;
                        if (cgroup_mut) |*cgroup|
                            cgroup.kill(gpa, io) catch {}
                        else {
                            _ = std.os.linux.kill(-child_pid, .KILL);
                            _ = std.os.linux.kill(child_pid, .KILL);
                        }
                        continue;
                    }
                    if (!serving and service_deadline_ns != null and poll_now >= (service_deadline_ns orelse unreachable)) {
                        const svc = spec.service orelse unreachable;
                        switch (svc.ready) {
                            .after => enter_serving = true,
                            .within => |secs| {
                                log(.supervisor_supervise, .err, "service failed to become ready within {d}s, terminating", .{secs});
                                timed_out = true;
                                if (cgroup_mut) |*cgroup|
                                    cgroup.kill(gpa, io) catch {}
                                else {
                                    _ = std.os.linux.kill(-child_pid, .KILL);
                                    _ = std.os.linux.kill(child_pid, .KILL);
                                }
                                continue;
                            },
                        }
                    }
                }

                if (ready.is_readable(1))
                    while (sig_fd.read_signal()) |sig| switch (sig) {
                        .TERM => {
                            log(.supervisor_supervise, .info, "received kill signal, terminating task", .{});
                            killed = true;
                            if (cgroup_mut) |*cgroup|
                                cgroup.kill(gpa, io) catch |err|
                                    log(.supervisor_supervise, .warn, "failed to kill cgroup: {s}", .{@errorName(err)})
                            else {
                                _ = std.os.linux.kill(-child_pid, .KILL);
                                _ = std.os.linux.kill(child_pid, .KILL);
                            }
                        },
                        .TSTP => {
                            log(.supervisor_supervise, .info, "received freeze signal, freezing task", .{});
                            if (cgroup_mut) |*cgroup|
                                cgroup.frozen_set(gpa, io, true) catch |err|
                                    log(.supervisor_supervise, .warn, "failed to freeze cgroup: {s}", .{@errorName(err)})
                            else {
                                _ = std.os.linux.kill(-child_pid, .STOP);
                                _ = std.os.linux.kill(child_pid, .STOP);
                            }
                            task.write_status(gpa, io, .frozen) catch |err|
                                log(.supervisor_supervise, .warn, "failed to write frozen status: {s}", .{@errorName(err)});
                        },
                        .CONT => {
                            log(.supervisor_supervise, .info, "received unfreeze signal, unfreezing task", .{});
                            if (cgroup_mut) |*cgroup|
                                cgroup.frozen_set(gpa, io, false) catch |err|
                                    log(.supervisor_supervise, .warn, "failed to unfreeze cgroup: {s}", .{@errorName(err)})
                            else {
                                _ = std.os.linux.kill(-child_pid, .CONT);
                                _ = std.os.linux.kill(child_pid, .CONT);
                            }
                            const resume_status: Task.Status = if (serving) .serving else .running;
                            task.write_status(gpa, io, resume_status) catch |err|
                                log(.supervisor_supervise, .warn, "failed to write resumed status: {s}", .{@errorName(err)});
                        },
                        else => {},
                    };

                if (ready.is_readable(2)) {
                    if (sock_srv.accept(io)) |accepted| {
                        var conn = accepted;
                        defer conn.close(io);

                        var rbuf: [256]u8 = undefined;
                        var reader = conn.reader(io, &rbuf);
                        _ = reader.interface.fillMore() catch {};
                        var slice: []const u8 = reader.interface.buffered();
                        if (zoto.deserialize(null, &slice, supervised.Req, .{ .header = true })) |req| {
                            const res: supervised.Res = switch (req) {
                                .ready => if (spec.service != null) ready: {
                                    if (!serving)
                                        enter_serving = true;
                                    break :ready .ok;
                                } else .{ .err = .not_a_service },
                            };
                            var wbuf: [128]u8 = undefined;
                            var writer = conn.writer(io, &wbuf);
                            zoto.serialize(&writer.interface, supervised.Res, res, .{ .header = true }) catch {};
                            writer.interface.flush() catch {};
                        } else |_| {}
                    } else |_| {}
                }

                if (enter_serving and !serving and !killed and !timed_out) {
                    const svc = spec.service orelse unreachable;
                    if (svc.siblings == .ready) {
                        const do_skip = handle_siblings(gpa, io, &task, spec.sibling) catch |err| {
                            if (cgroup_mut) |*cgroup|
                                cgroup.kill(gpa, io) catch {}
                            else {
                                _ = std.os.linux.kill(-child_pid, .KILL);
                                _ = std.os.linux.kill(child_pid, .KILL);
                            }
                            return err;
                        };
                        if (do_skip) {
                            skipped_at_ready = true;
                            if (cgroup_mut) |*cgroup|
                                cgroup.kill(gpa, io) catch {}
                            else {
                                _ = std.os.linux.kill(-child_pid, .KILL);
                                _ = std.os.linux.kill(child_pid, .KILL);
                            }
                            continue;
                        }
                    }
                    if (!harvested) {
                        harvest_outputs(gpa, io, cwd, task, spec.outputs) catch |err|
                            log(.supervisor_supervise, .warn, "failed to harvest service outputs: {s}", .{@errorName(err)});
                        harvested = true;
                    }
                    serving = true;
                    log(.supervisor_supervise, .info, "service ready, transitioning to serving", .{});
                    task.write_status(gpa, io, .serving) catch |err|
                        log(.supervisor_supervise, .warn, "failed to write serving status: {s}", .{@errorName(err)});
                }

                if (ready.is_ready(0)) {
                    const res = std.os.linux.waitpid(child_pid, @ptrCast(&child_status), 0);
                    if (std.os.linux.errno(res) == .INTR)
                        continue;
                    if (std.os.linux.errno(res) != .SUCCESS) {
                        if (killed)
                            break :term .{ .signal = .KILL };
                        log(.supervisor_supervise, .err, "waitpid error: {s}", .{@tagName(std.os.linux.errno(res))});
                        return error.TaskFailed;
                    }
                    if (std.os.linux.W.IFEXITED(child_status))
                        break :term .{ .exited = std.os.linux.W.EXITSTATUS(child_status) }
                    else if (std.os.linux.W.IFSIGNALED(child_status))
                        break :term .{ .signal = std.os.linux.W.TERMSIG(child_status) }
                    else if (std.os.linux.W.IFSTOPPED(child_status))
                        continue
                    else
                        break :term .{ .unknown = child_status };
                }
            }
        };

        handle_killed: {
            defer switch (term) {
                .exited => |code| log(.supervisor_supervise, .info, "task exited with code {d}", .{code}),
                .signal => |sig| log(.supervisor_supervise, .err, "task terminated by signal {s}", .{@tagName(sig)}),
                .stopped => |sig| log(.supervisor_supervise, .err, "task stopped by signal {s}", .{@tagName(sig)}),
                .unknown => |code| log(.supervisor_supervise, .err, "task terminated with unknown status {d}", .{code}),
            };
            if (skipped_at_ready) {
                log(.supervisor_supervise, .info, "task skipped", .{});
                try task.write_status(gpa, io, .skipped);
            } else if (killed) {
                log(.supervisor_supervise, .info, "task killed", .{});
                try task.write_status(gpa, io, .killed);
            } else if (timed_out) {
                try task.write_status(gpa, io, .{
                    .failed = error.TaskTimedOut,
                });
            } else switch (term) {
                .exited => |code| if (code != 0)
                    try task.write_status(gpa, io, .{ .failed = code })
                else
                    break :handle_killed,
                .signal => |sig| try task.write_status(gpa, io, .{ .failed = 128 + @as(u16, @truncate(@backingInt(sig))) }),
                .stopped, .unknown => try task.write_status(gpa, io, .{ .failed = error.TaskSpawnFailed }),
            }
            return;
        }
    }
    if (!harvested) {
        try task.write_status(gpa, io, .harvesting);
        try harvest_outputs(gpa, io, cwd, task, spec.outputs);
    }

    if (skip)
        try task.write_status(gpa, io, .skipped)
    else
        try task.write_status(gpa, io, .done);

    log(.supervisor_supervise, .info, "task completed and outputs harvested", .{});
}
