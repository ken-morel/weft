const std = @import("std");

const domain = @import("../../domain/domain.zig");
const paths = @import("../../domain/paths.zig");
const Task = @import("../../domain/Task.zig");

const max_freeze_depth = 64;

pub fn createRunDirs(gpa: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir, task: Task) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    try cwd.createDirPath(io, try alloc.print(paths.task_run_root, task.id.wpd()));
    try cwd.createDirPath(io, try alloc.print(paths.task_run, task.id.wpd()));
    try cwd.createDirPath(io, try alloc.print(paths.scratch, task.id.wpd()));
    return try task.createActiveLink(gpa, io);
}

pub fn cleanupRunDirs(gpa: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir, task: Task) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    if (alloc.print(paths.task_run, task.id.wpd())) |p|
        cwd.deleteTree(io, p) catch {}
    else |_| {}
    if (alloc.print(paths.scratch, task.id.wpd())) |p|
        cwd.deleteTree(io, p) catch {}
    else |_| {}
    task.deleteActiveLink(gpa, io);
}

pub fn prepareWorkspace(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    task: Task,
    spec: *const Task.Spec,
    uid: u32,
) !void {
    const log = std.log.scoped(.supervisor_supervise);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const home_path = try alloc.printSentinel(paths.workspace_home, task.id.w(), 0);
    try cwd.createDirPath(io, home_path);
    try domain.chown(cwd, home_path, uid, uid);

    const cwd_path = try alloc.printSentinel(paths.scratch_cwd, task.id.wpd(), 0);
    try cwd.createDirPath(io, cwd_path);
    try domain.chown(cwd, cwd_path, uid, uid);

    for (spec.outputs) |output| {
        const out_sub = try alloc.printSentinel(paths.scratch_output, task.id.wpd_(output), 0);
        try cwd.createDirPath(io, out_sub);
        try domain.chown(cwd, out_sub, uid, uid);
    }

    for (spec.keep) |k| {
        const keep_host = try alloc.printSentinel(paths.keep, task.id.w_(k.@"0"), 0);
        try cwd.createDirPath(io, keep_host);
        try domain.chown(cwd, keep_host, uid, uid);
    }
    log.debug("prepared home/cwd/outputs/keep directories", .{});
}

pub fn createEmptyArtifacts(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    task: Task,
    output_names: []const []const u8,
) !void {
    const log = std.log.scoped(.supervisor_supervise);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    log.debug("Creating empty outputs for pipeline", .{});
    for (output_names) |output| {
        defer _ = arena.reset(.free_all);

        const artifact_path = try alloc.print(paths.artifact, task.id.w_d(output));

        cwd.deleteTree(
            io,
            artifact_path,
        ) catch |e|
            if (e != error.FileNotFound)
                return e;
        try cwd.createDirPath(io, artifact_path);
    }
}

pub fn harvestArtifacts(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    task: Task,
    output_names: []const []const u8,
) !void {
    const log = std.log.scoped(.supervisor_supervise);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    log.info("harvesting {d} output(s)", .{output_names.len});
    for (output_names) |output| {
        defer _ = arena.reset(.free_all);
        log.debug("harvesting output {s}", .{output});
        const out_sub = try alloc.printSentinel(paths.scratch_output, task.id.wpd_(output), 0);

        {
            var staged = try cwd.openDir(io, out_sub, .{ .iterate = true });
            defer staged.close(io);
            try freezeDir(io, staged, 0);
        }

        const artifact_path = try alloc.print(paths.artifact, task.id.w_d(output));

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

fn freezeDir(io: std.Io, dir: std.Io.Dir, depth: u8) !void {
    const log = std.log.scoped(.supervisor_freeze_dir);
    if (depth > max_freeze_depth) {
        log.err("Artifact directory too nested to freeze. Limit={d}", .{max_freeze_depth});
        return error.FreezeTooDeep;
    }

    try domain.chown(dir, ".", 0, 0);
    const dir_mode = (try dir.stat(io)).permissions.toMode();
    _ = std.os.linux.fchmod(dir.handle, 0o444 | (dir_mode & 0o111));

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        const name_z = try std.posix.toPosixPath(entry.name);
        _ = std.os.linux.fchownat(dir.handle, &name_z, 0, 0, std.os.linux.AT.SYMLINK_NOFOLLOW);

        if (entry.kind == .directory) {
            var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
            defer sub.close(io);
            try freezeDir(io, sub, depth + 1);
        } else if (entry.kind == .file) {
            var f = try dir.openFile(io, entry.name, .{});
            defer f.close(io);
            const file_mode = (try f.stat(io)).permissions.toMode();
            _ = std.os.linux.fchmod(f.handle, 0o444 | (file_mode & 0o111));
        }
    }
}
