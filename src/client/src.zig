const std = @import("std");

const domain = @import("../domain/domain.zig");
const Term = @import("../domain/Term.zig");
const Glob = @import("Glob");
const Walker = @import("Walker");
const Connection = @import("../wire/Connection.zig");
const Client = @import("Client.zig");
const ClientInstall = @import("ClientInstall.zig");
const Deployment = @import("Deployment.zig");
const Project = @import("Project.zig");
const runner = @import("runner.zig");

fn globMatchesPath(glob: Glob, path: []const u8, is_dir: bool) bool {
    if (glob.match(path, is_dir))
        return true;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, i, '/')) |slash| {
        if (glob.match(path[0..slash], true))
            return true;
        i = slash + 1;
    }
    return false;
}

pub fn createSourcesLeaky(gpa: std.mem.Allocator, ara: std.mem.Allocator, io: std.Io, _: *Term, _: ClientInstall, project: Project, deployment: *Deployment) !void {
    const sources = deployment.config.getSources();

    source: for (sources) |source| {
        const name, const spec = source;
        if (!domain.isValidName(name, false))
            return error.InvalidName;
        var source_iter = std.mem.splitScalar(u8, spec, '\n');
        const folder = std.mem.trim(u8, source_iter.next() orelse unreachable, " \t\r");
        if (!domain.isSafeRelPath(folder))
            return error.InvalidPath;
        const source_dir_path = source_dir_path: {
            const source_name = try std.mem.join(gpa, "", &.{ "@", name });
            defer gpa.free(source_name);
            break :source_dir_path try project.artifactDirPath(gpa, io, deployment.id, source_name);
        };
        defer gpa.free(source_dir_path);

        source_exists: {
            std.Io.Dir.cwd().access(io, source_dir_path, .{}) catch |err|
                if (err == error.FileNotFound)
                    break :source_exists
                else
                    return err;
            continue :source;
        }

        const parent = std.fs.path.dirname(source_dir_path) orelse ".";
        try std.Io.Dir.cwd().createDirPath(io, parent);

        const temp_name = try std.fmt.allocPrint(gpa, ".tmp-{s}", .{name});
        defer gpa.free(temp_name);
        const temp_dir_path = try std.fs.path.join(gpa, &.{ parent, temp_name });
        defer gpa.free(temp_dir_path);

        std.Io.Dir.cwd().deleteTree(io, temp_dir_path) catch |err|
            if (err != error.FileNotFound)
                return err;
        try std.Io.Dir.cwd().createDirPath(io, temp_dir_path);
        errdefer std.Io.Dir.cwd().deleteTree(io, temp_dir_path) catch {};

        const temp_dir = try std.Io.Dir.cwd().openDir(io, temp_dir_path, .{});
        defer temp_dir.close(io);

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const alloc = arena.allocator();

        var globs: std.ArrayList(Glob) = .empty;
        var has_includes = false;
        while (source_iter.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#')
                continue;
            const glob: Glob = .parse(line, null);
            if (!glob.negated)
                has_includes = true;
            try globs.append(alloc, glob);
        }

        var walk_root = try project.dir.openDir(io, folder, .{ .iterate = true });
        defer walk_root.close(io);
        var walker: Walker = try .init(&arena, io, walk_root);
        defer walker.deinit(io, &arena);

        var dir_stats: std.ArrayList(struct { path: []const u8, stat: domain.Stat }) = .empty;
        while (try walker.next(&arena, io)) |entry| {
            const path, const is_dir = switch (entry) {
                .file => |p| .{ p, false },
                .dir => |p| .{ p, true },
            };
            if (globs.items.len > 0) {
                var included = !has_includes;
                for (globs.items) |glob|
                    if (globMatchesPath(glob, path, is_dir)) {
                        included = !glob.negated;
                    };
                if (!included)
                    continue;
            }
            switch (entry) {
                .file => |p| {
                    const stat: domain.Stat = .from(try walk_root.statFile(io, p, .{ .follow_symlinks = false }));
                    try walk_root.copyFile(
                        p,
                        temp_dir,
                        p,
                        io,
                        .{
                            .make_path = true,
                            .replace = true,
                        },
                    );
                    try stat.applyDir(io, temp_dir, p);
                },
                .dir => |p| {
                    const stat: domain.Stat = .from(try walk_root.statFile(io, p, .{ .follow_symlinks = false }));
                    try temp_dir.createDirPath(io, p);
                    try dir_stats.append(alloc, .{
                        .path = try alloc.dupe(u8, p),
                        .stat = stat,
                    });
                },
            }
        }

        var idx = dir_stats.items.len;
        while (idx > 0) {
            idx -= 1;
            const entry = dir_stats.items[idx];
            try entry.stat.applyDir(io, temp_dir, entry.path);
        }

        try std.Io.Dir.cwd().rename(
            temp_dir_path,
            std.Io.Dir.cwd(),
            source_dir_path,
            io,
        );
        try deployment.addSource(ara, name);
    }
}
