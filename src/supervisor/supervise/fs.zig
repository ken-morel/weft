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

        const artifact_path = std.mem.trimEnd(
            u8,
            try alloc.print(paths.artifact, task.id.w_d(output)),
            "/",
        );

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
    copy_live: bool,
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
        const artifact_path = std.mem.trimEnd(
            u8,
            try alloc.print(paths.artifact, task.id.w_d(output)),
            "/",
        );

        if (std.fs.path.dirname(artifact_path)) |artifact_parent|
            try cwd.createDirPath(io, artifact_parent);

        if (copy_live) {
            const stage_path = try alloc.print("{s}.staging", .{artifact_path});
            cwd.deleteTree(
                io,
                stage_path,
            ) catch |e|
                if (e != error.FileNotFound)
                    return e;
            try cwd.createDirPath(io, stage_path);
            errdefer cwd.deleteTree(io, stage_path) catch {};

            {
                var src_dir = try cwd.openDir(io, out_sub, .{ .iterate = true, .follow_symlinks = false });
                defer src_dir.close(io);
                var dst_dir = try cwd.openDir(io, stage_path, .{ .iterate = true });
                defer dst_dir.close(io);

                try copyDirNoFollow(io, src_dir, dst_dir, 0);
                try freezeDir(io, dst_dir, 0);
            }

            cwd.deleteTree(
                io,
                artifact_path,
            ) catch |e|
                if (e != error.FileNotFound)
                    return e;

            try cwd.rename(stage_path, cwd, artifact_path, io);
        } else {
            {
                var staged = try cwd.openDir(io, out_sub, .{ .iterate = true, .follow_symlinks = false });
                defer staged.close(io);
                try freezeDir(io, staged, 0);
            }

            cwd.deleteTree(
                io,
                artifact_path,
            ) catch |e|
                if (e != error.FileNotFound)
                    return e;

            try cwd.rename(out_sub, cwd, artifact_path, io);
        }
    }
}

fn copyDirNoFollow(io: std.Io, src: std.Io.Dir, dst: std.Io.Dir, depth: u8) !void {
    if (depth > max_freeze_depth)
        return error.FreezeTooDeep;

    var buf: [16 << 10]u8 = undefined;
    var link_buf: [std.posix.PATH_MAX]u8 = undefined;
    var iter = src.iterate();
    while (try iter.next(io)) |entry| switch (entry.kind) {
        .directory => {
            try dst.createDir(io, entry.name, .default_dir);
            var sub_src = try src.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
            defer sub_src.close(io);
            var sub_dst = try dst.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
            defer sub_dst.close(io);
            try copyDirNoFollow(io, sub_src, sub_dst, depth + 1);
        },
        .file => {
            var f_src = try src.openFile(io, entry.name, .{ .follow_symlinks = false });
            defer f_src.close(io);
            const src_mode = (try f_src.stat(io)).permissions.toMode();
            var f_dst = try dst.createFile(io, entry.name, .{ .exclusive = true });
            defer f_dst.close(io);
            var reader = f_src.reader(io, &buf);
            var wbuf: [16 << 10]u8 = undefined;
            var writer = f_dst.writer(io, &wbuf);
            _ = try reader.interface.streamRemaining(&writer.interface);
            try writer.interface.flush();
            if ((src_mode & 0o111) != 0)
                if (std.os.linux.errno(std.os.linux.fchmod(f_dst.handle, 0o444 | (src_mode & 0o111))) != .SUCCESS)
                    return error.ChmodFailed;
        },
        .sym_link => {
            const len = try src.readLink(io, entry.name, &link_buf);
            try dst.symLink(io, link_buf[0..len], entry.name, .{});
        },
        else => {},
    };
}

fn freezeDir(io: std.Io, dir: std.Io.Dir, depth: u8) !void {
    const log = std.log.scoped(.supervisor_freeze_dir);
    if (depth > max_freeze_depth) {
        log.err("Artifact directory too nested to freeze. Limit={d}", .{max_freeze_depth});
        return error.FreezeTooDeep;
    }

    try domain.chown(dir, ".", 0, 0);
    const dir_mode = (try dir.stat(io)).permissions.toMode();
    if (std.os.linux.errno(std.os.linux.fchmod(dir.handle, 0o444 | (dir_mode & 0o111))) != .SUCCESS)
        return error.ChmodFailed;

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        const name_z = try std.posix.toPosixPath(entry.name);
        if (std.os.linux.errno(std.os.linux.fchownat(dir.handle, &name_z, 0, 0, std.os.linux.AT.SYMLINK_NOFOLLOW)) != .SUCCESS)
            return error.ChownFailed;

        if (entry.kind == .directory) {
            var sub = try dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
            defer sub.close(io);
            try freezeDir(io, sub, depth + 1);
        } else if (entry.kind == .file) {
            var f = try dir.openFile(io, entry.name, .{ .follow_symlinks = false });
            defer f.close(io);
            const file_mode = (try f.stat(io)).permissions.toMode();
            if (std.os.linux.errno(std.os.linux.fchmod(f.handle, 0o444 | (file_mode & 0o111))) != .SUCCESS)
                return error.ChmodFailed;
        }
    }
}
