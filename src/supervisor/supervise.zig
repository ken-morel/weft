const std = @import("std");

const DaemonInstall = @import("../daemon/DaemonInstall.zig");
const World = @import("../daemon/World.zig");
const domain = @import("../domain/domain.zig");
const log = @import("../domain/log.zig").log;
const paths = @import("../domain/paths.zig");
const Task = @import("../domain/Task.zig");
const EventFd = @import("../util/EventFd.zig");

const fs = @import("supervise/fs.zig");
const pkgs = @import("supervise/pkgs.zig");
const siblings = @import("supervise/siblings.zig");
const Supervisor = @import("supervise/Supervisor.zig");

pub fn doSupervise(gpa: std.mem.Allocator, io: std.Io, task: Task, isolate: DaemonInstall.Isolate, max_nix_downloads: u8) !void {
    _ = std.os.linux.syscall3(.setpriority, 0, 0, 10);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const cwd: std.Io.Dir = .cwd();
    errdefer task.writeStatus(gpa, io, .{ .failed = error.TaskSpawnFailed }) catch {};

    redirect_stdio: {
        var io_arena: std.heap.ArenaAllocator = .init(gpa);
        defer io_arena.deinit();
        const io_alloc = io_arena.allocator();

        const log_path = try io_alloc.print(paths.task_log, task.id.wpd());
        const log_file = try cwd.createFile(io, log_path, .{
            .truncate = false,
            .permissions = domain.read_only_user_permissions,
        });
        defer log_file.close(io);

        const in_fifo_path = try io_alloc.printSentinel(paths.task_run_in, task.id.wpd(), 0);
        const in_fd = std.os.linux.open(in_fifo_path.ptr, .{ .ACCMODE = .RDWR }, 0);
        if (std.os.linux.errno(in_fd) == .SUCCESS) {
            const fd: std.os.linux.fd_t = @intCast(in_fd);
            if (fd != std.posix.STDIN_FILENO) {
                _ = std.os.linux.dup2(fd, std.posix.STDIN_FILENO);
                _ = std.os.linux.close(fd);
            }
        }

        _ = std.os.linux.dup2(log_file.handle, std.posix.STDOUT_FILENO);
        _ = std.os.linux.dup2(log_file.handle, std.posix.STDERR_FILENO);
        break :redirect_stdio;
    }

    const world: World = try World.locate(io, gpa) orelse return error.InWhilchWorldAmI;

    const cgroup_name = try task.cgroupName(gpa);
    defer gpa.free(cgroup_name);
    log(.supervisor_supervise, .info, "supervising task {s} in world {d}", .{ cgroup_name, world.uuid });

    const sig_fd: EventFd = try .init(.{ .signal = .{ .signals = &.{ .TERM, .TSTP, .CONT } } });
    defer sig_fd.deinit();

    const spec = try task.readSpec(gpa, alloc, io);
    try task.writeStatus(gpa, io, .preparing);
    try task.writeWorld(gpa, io, world.uuid);

    try fs.createRunDirs(gpa, io, cwd, task);
    defer fs.cleanupRunDirs(gpa, io, cwd, task);

    write_pid: {
        var pid_arena: std.heap.ArenaAllocator = .init(gpa);
        defer pid_arena.deinit();
        const pid_alloc = pid_arena.allocator();

        try domain.writeFileAtomic(
            io,
            cwd,
            try pid_alloc.print(paths.task_run_pid, task.id.wpd()),
            try pid_alloc.print("{d}", .{std.os.linux.getpid()}),
            .{ .replace = true },
        );
        break :write_pid;
    }

    if (try pkgs.prepare(gpa, io, task, spec.pkgs, sig_fd, max_nix_downloads))
        return;

    if (spec.script == null) {
        try fs.createEmptyArtifacts(gpa, io, cwd, task, spec.outputs);
        return try task.writeStatus(gpa, io, .done);
    }

    log(.supervisor_supervise, .debug, "task directories and active link ready", .{});

    const workspace = task.getWorkspace();
    const uid = try workspace.uid(gpa, io);
    try fs.prepareWorkspace(gpa, io, cwd, task, &spec, uid);

    const skip = if (spec.service == null or (spec.service orelse unreachable).siblings == .start)
        try siblings.resolve(gpa, io, &task, spec.sibling)
    else
        false;

    while (sig_fd.readSignal()) |sig|
        if (sig == .TERM) {
            log(.supervisor_supervise, .info, "task killed before spawn", .{});
            return try task.writeStatus(gpa, io, .killed);
        };

    var harvested = false;
    if (skip)
        log(.supervisor_supervise, .info, "task skipped", .{})
    else {
        var supervisor: Supervisor = try .init(gpa, io, cwd, task, &spec, isolate, sig_fd, uid);
        defer supervisor.deinit(gpa, io);

        try task.writeStatus(gpa, io, .running);

        const term = try supervisor.run(gpa, io, cwd);
        harvested = supervisor.harvested;

        if (!try supervisor.reportExit(gpa, io, term))
            return;
    }

    if (!harvested) {
        try task.writeStatus(gpa, io, .harvesting);
        try fs.harvestArtifacts(gpa, io, cwd, task, spec.outputs);
    }

    try task.writeStatus(gpa, io, if (skip) .skipped else .done);
    log(.supervisor_supervise, .info, "task completed and outputs harvested", .{});
}
