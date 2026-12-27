const std = @import("std");

const DotEnv = @import("../domain/DotEnv.zig");
const Term = @import("../domain/Term.zig");
const Weft = @import("../domain/Weft.zig");
const zoton = @import("zoton");
const Deployment = @import("Deployment.zig");
const log = std.log.scoped(.resolve_deployment);

dir: std.Io.Dir,
env: DotEnv,

pub fn openLeaky(ara: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !@This() {
    return .{
        .dir = dir,
        .env = try .loadLeaky(ara, io, dir),
    };
}

pub fn resolveDeploymentId(self: @This(), io: std.Io, spec: ?[]const u8) !Deployment.Id {
    return if (spec) |dep_str|
        self.findDeploymentId(io, dep_str) catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            log.err("deployment '{s}' not found or ambiguous: {any}", .{ dep_str, err });
            return error.InvalidDeploymentId;
        }
    else
        try self.latestDeploymentId(io) orelse {
            log.err("no deployments found", .{});
            return error.NoDeployments;
        };
}

pub fn getConfigLeaky(self: @This(), ara: std.mem.Allocator, io: std.Io) !Weft {
    const content = self.dir.readFileAllocOptions(
        io,
        "weft/weft.zon",
        ara,
        .unlimited,
        .of(u8),
        0,
    ) catch |err|
        if (err == error.FileNotFound)
            return error.ConfigNotFound
        else
            return err;
    return try zoton.deserializeLeaky(ara, ara, content, Weft);
}

pub inline fn openDeploymentsDir(self: @This(), io: std.Io) !std.Io.Dir {
    return self.dir.createDirPathOpen(io, "weft/do", .{ .open_options = .{ .iterate = true } });
}
pub fn openDeploymentDir(self: @This(), io: std.Io, deployment: Deployment.Id) !std.Io.Dir {
    const deployments_dir = try self.openDeploymentsDir(io);
    defer deployments_dir.close(io);

    const deployment_name = deployment.toString();

    return try deployments_dir.createDirPathOpen(
        io,
        &deployment_name,
        .{ .open_options = .{ .iterate = true } },
    );
}

pub fn artifactDirPath(self: @This(), gpa: std.mem.Allocator, io: std.Io, deployment_id: Deployment.Id, pipeline: []const u8) ![]const u8 {
    const deployment_dir = try self.openDeploymentDir(io, deployment_id);
    defer deployment_dir.close(io);

    const deployment_dir_path = try deployment_dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(deployment_dir_path);

    return try std.fs.path.join(
        gpa,
        &.{ deployment_dir_path, pipeline },
    );
}
pub fn cacheDirPath(self: @This(), gpa: std.mem.Allocator, io: std.Io, remote: []const u8, cache: ?[]const u8) ![:0]const u8 {
    const project_path = try self.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(project_path);

    return try std.fs.path.joinZ(gpa, if (cache) |c| &.{
        project_path,
        "weft",
        "cache",
        remote,
        c,
    } else &.{
        project_path,
        "weft",
        "cache",
        remote,
    });
}

pub fn latestDeploymentId(self: @This(), io: std.Io) !?Deployment.Id {
    var deployments_dir = self.openDeploymentsDir(io) catch |err|
        if (err == error.FileNotFound)
            return null
        else
            return err;
    defer deployments_dir.close(io);

    var iter = deployments_dir.iterate();
    var latest: ?Deployment.Id = null;
    while (try iter.next(io)) |entry| {
        if (entry.kind != .directory)
            continue;
        const id = Deployment.Id.parse(entry.name) catch continue;
        if (latest) |curr| {
            if (id.gt(curr))
                latest = id;
        } else latest = id;
    }
    return latest;
}

fn cmpDeploymentIdGt(_: void, a: Deployment.Id, b: Deployment.Id) bool {
    return a.gt(b);
}

pub fn latestDeploymentIdForStep(self: @This(), gpa: std.mem.Allocator, io: std.Io, step: Deployment.Step) !?Deployment.Id {
    var deployments_dir = self.openDeploymentsDir(io) catch |err|
        if (err == error.FileNotFound)
            return null
        else
            return err;
    defer deployments_dir.close(io);

    var ids: std.ArrayList(Deployment.Id) = .empty;
    defer ids.deinit(gpa);

    var iter = deployments_dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .directory)
            continue;
        const id = Deployment.Id.parse(entry.name) catch continue;
        try ids.append(gpa, id);
    }

    if (ids.items.len == 0)
        return null;

    std.mem.sort(Deployment.Id, ids.items, {}, cmpDeploymentIdGt);

    var scan_arena: std.heap.ArenaAllocator = .init(gpa);
    defer scan_arena.deinit();

    for (ids.items) |id| {
        defer _ = scan_arena.reset(.retain_capacity);
        const scan_alloc = scan_arena.allocator();
        const dep = self.loadDeploymentLeaky(scan_alloc, scan_alloc, io, id) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => continue,
        };
        if (dep.containsStep(step))
            return id;
    }

    return ids.items[0];
}

pub fn findDeploymentId(self: @This(), io: std.Io, query: []const u8) !Deployment.Id {
    if (Deployment.Id.parse(query)) |id|
        return id
    else |_| {}

    if (query.len < 2)
        return error.QueryTooShort;

    var deployments_dir = try self.openDeploymentsDir(io);
    defer deployments_dir.close(io);

    var iter = deployments_dir.iterate();
    var match: ?Deployment.Id = null;
    var count: usize = 0;

    while (try iter.next(io)) |entry| {
        if (entry.kind != .directory)
            continue;
        const id = Deployment.Id.parse(entry.name) catch continue;
        if (std.mem.endsWith(u8, entry.name, query)) {
            match = id;
            count += 1;
        }
    }

    if (count == 0)
        return error.DeploymentNotFound;
    if (count > 1)
        return error.AmbiguousDeploymentId;

    return match orelse unreachable;
}
pub fn uniqueDeploymentIdChars(self: @This(), io: std.Io, dep: Deployment.Id) !u8 {
    var deployments_dir = try self.openDeploymentsDir(io);
    defer deployments_dir.close(io);

    const dep_str = dep.toString();
    var pos: usize = 6;

    var iter = deployments_dir.iterate();

    while (try iter.next(io)) |entry| {
        if (entry.kind != .directory or std.mem.eql(u8, entry.name, &dep_str))
            continue;
        _ = Deployment.Id.parse(entry.name) catch continue;
        while (pos > 0 and std.mem.endsWith(u8, entry.name, dep_str[pos..]))
            pos -= 1;
    }
    return @intCast(dep_str.len - pos);
}

pub fn loadDeploymentLeaky(self: @This(), gpa: std.mem.Allocator, ara: std.mem.Allocator, io: std.Io, id: Deployment.Id) !Deployment {
    var dep_dir = try self.openDeploymentDir(io, id);
    defer dep_dir.close(io);

    const content = dep_dir.readFileAllocOptions(io, "deployment.zon", ara, .unlimited, .of(u8), 0) catch |err| {
        return if (err == error.FileNotFound)
            error.DeploymentNotFound
        else
            return err;
    };

    return try zoton.deserializeLeaky(gpa, ara, content, Deployment);
}

pub fn locateScriptInDir(io: std.Io, dir: std.Io.Dir, gpa: std.mem.Allocator, name: []const u8) !?[:0]const u8 {
    const iter_dir = try dir.openDir(io, ".", .{ .iterate = true });
    defer iter_dir.close(io);
    const script_with_dot = try std.mem.join(gpa, "", &.{ name, "." });
    defer gpa.free(script_with_dot);
    var iter = iter_dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind == .file and
            ((std.mem.startsWith(u8, entry.name, script_with_dot) and
                std.mem.countScalar(u8, entry.name[script_with_dot.len..], '.') == 0) or
                std.mem.eql(u8, entry.name, name)))
            return try dir.realPathFileAlloc(io, entry.name, gpa);
    } else return null;
}

pub fn locateScript(self: @This(), gpa: std.mem.Allocator, io: std.Io, name: []const u8) !?[:0]const u8 {
    var script_dir = self.dir.openDir(
        io,
        "weft",
        .{ .iterate = true },
    ) catch |err|
        return if (err == error.FileNotFound)
            null
        else
            err;
    defer script_dir.close(io);
    return locateScriptInDir(io, script_dir, gpa, name);
}
