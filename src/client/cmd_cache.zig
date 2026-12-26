const std = @import("std");
const race = @import("race");

const proto = @import("../domain/proto.zig");
const Term = @import("../domain/Term.zig");
const Weft = @import("../domain/Weft.zig");
const Client = @import("Client.zig");
const client_remote = @import("Remote.zig");
const ClientInstall = @import("ClientInstall.zig");
const Project = @import("Project.zig");
const Remote = @import("Remote.zig").Remote;
const transfer = @import("transfer.zig");
const View = @import("View.zig");
const log = std.log.scoped(.cache);
const domain = @import("../domain/domain.zig");

const Target = struct {
    remote: []const u8,
    cache: ?[]const u8,
};

fn parseTarget(spec: []const u8) !Target {
    const dot = std.mem.indexOfScalar(u8, spec, '.');
    if (dot) |idx| {
        const remote = spec[0..idx];
        const cache = spec[idx + 1 ..];
        if (!domain.isValidName(remote, false) or !domain.isValidName(cache, false))
            return error.InvalidTarget
        else
            return .{
                .remote = remote,
                .cache = cache,
            };
    } else if (!domain.isValidName(spec, false))
        return error.InvalidTarget
    else
        return .{
            .remote = spec,
            .cache = null,
        };
}

fn findRemote(remotes: []const Remote, name: []const u8) ?*const Remote {
    for (remotes) |*rem| {
        if (std.mem.eql(u8, rem.name, name))
            return rem;
    }
    return null;
}

fn getConfigCaches(alloc: std.mem.Allocator, config: Weft) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(alloc);

    for (config.pipelines.items) |p| {
        for (p.keep.items) |k| {
            const already_has = for (list.items) |item| {
                if (std.mem.eql(u8, item, k.@"0"))
                    break true;
            } else false;

            if (!already_has)
                try list.append(alloc, k.@"0");
        }
    }
    return try list.toOwnedSlice(alloc);
}

fn localCacheExists(io: std.Io, project: Project, alloc: std.mem.Allocator, remote: []const u8, cache: []const u8) !bool {
    const rel_path = try std.fs.path.join(alloc, &.{ "weft", "cache", remote, cache });
    defer alloc.free(rel_path);

    var dir = project.dir.openDir(io, rel_path, .{}) catch |err| {
        if (err == error.FileNotFound or err == error.NotDir)
            return false
        else
            return err;
    };
    dir.close(io);
    return true;
}

fn getLocalCaches(alloc: std.mem.Allocator, io: std.Io, project: Project, remote: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(alloc);

    const rel_path = try std.fs.path.join(alloc, &.{ "weft", "cache", remote });
    defer alloc.free(rel_path);

    var dir = project.dir.openDir(io, rel_path, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound or err == error.NotDir)
            return &.{}
        else
            return err;
    };
    defer dir.close(io);

    var iter = dir.iterate();
    while (try iter.next(io)) |entry|
        if (entry.kind == .directory)
            try list.append(alloc, try alloc.dupe(u8, entry.name));
    return try list.toOwnedSlice(alloc);
}

pub fn path(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: Project,
    source: []const u8,
) !void {
    const target = parseTarget(source) catch |err| {
        log.err("invalid cache target '{s}': expected <remote> or <remote>.<cache>", .{source});
        return err;
    };

    const cache_path = try project.cacheDirPath(gpa, io, target.remote, target.cache);
    defer gpa.free(cache_path);

    term.println("{s}", .{cache_path});
}

pub fn pull(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: Project,
    config: Weft,
    inst: ClientInstall,
    source: []const u8,
    env: ?*std.process.Environ.Map,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const target = parseTarget(source) catch |err| {
        log.err("invalid cache target '{s}': expected <remote> or <remote>.<cache>", .{source});
        return err;
    };

    const remotes = try client_remote.resolveRemotesLeaky(gpa, alloc, io, config, inst, project);
    const remote = findRemote(remotes, target.remote) orelse {
        log.err("remote '{s}' not found", .{target.remote});
        return error.InvalidRemote;
    };

    const caches: []const []const u8 = if (target.cache) |c|
        &.{c}
    else caches: {
        const cfg_caches = try getConfigCaches(alloc, config);
        if (cfg_caches.len == 0) {
            log.warn("no caches configured for workspace '{s}'", .{config.workspace});
            return;
        } else break :caches cfg_caches;
    };

    var clients: *Client.Manager = try .create(gpa, inst.identity, env);
    defer clients.destroy(io);
    clients.inst = inst;
    clients.project = project;

    var view: View = .init(gpa, term, null);
    defer view.deinit();

    var conn = try clients.connect(io, remote.address);
    defer conn.deinit();

    for (caches) |cache_name| {
        const local_path = try project.cacheDirPath(alloc, io, target.remote, cache_name);
        defer alloc.free(local_path);

        try view.setTransfer(io, cache_name, target.remote, null, .pulling, 0.0, null, null, null);

        var atomic = try race.createDirAtomic(gpa, io, .cwd(), local_path);
        defer atomic.deinit(gpa, io);
        transfer.pullCache(
            gpa,
            io,
            &conn,
            .{ .workspace = config.workspace, .name = cache_name },
            atomic.staging_path,
            &view,
            target.remote,
            cache_name,
            inst.config.decompress,
        ) catch |err| {
            if (err == error.FileNotFound or err == error.ArtifactNotFound) {
                log.err("cache '{s}' not found on remote '{s}'", .{ cache_name, target.remote });
                return error.CacheNotFound;
            } else return err;
        };

        try view.setTransfer(io, cache_name, target.remote, null, .ready, 1.0, null, null, null);
        try atomic.replace(io);
        term.success("Pulled {s}@{s}", .{ cache_name, target.remote });
    }
}

pub fn push(
    gpa: std.mem.Allocator,
    io: std.Io,
    term: *Term,
    project: Project,
    config: Weft,
    inst: ClientInstall,
    source: []const u8,
    dest: ?[]const u8,
    env: ?*std.process.Environ.Map,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src = parseTarget(source) catch |err| {
        log.err("invalid source target '{s}': expected <remote> or <remote>.<cache>", .{source});
        return err;
    };

    const dst = if (dest) |d|
        parseTarget(d) catch |err| {
            log.err("invalid destination target '{s}': expected <remote> or <remote>.<cache>", .{d});
            return err;
        }
    else
        Target{
            .remote = src.remote,
            .cache = src.cache,
        };

    const remotes = try client_remote.resolveRemotesLeaky(gpa, alloc, io, config, inst, project);
    const dst_remote = findRemote(remotes, dst.remote) orelse {
        log.err("destination remote '{s}' not found", .{dst.remote});
        return error.InvalidRemote;
    };

    if (src.cache == null and dst.cache != null) {
        log.err("cannot push all caches from '{s}' to a single cache name '{s}'", .{ src.remote, dst.cache orelse unreachable });
        return error.InvalidTarget;
    }

    if (src.cache) |src_cache_name| {
        const dst_cache_name = if (dst.cache) |dc|
            dc
        else
            src_cache_name;

        if (!try localCacheExists(io, project, alloc, src.remote, src_cache_name)) {
            log.err("local cache '{s}.{s}' not found", .{ src.remote, src_cache_name });
            return error.CacheNotFound;
        }

        var clients: *Client.Manager = try .create(gpa, inst.identity, env);
        defer clients.destroy(io);
        clients.inst = inst;
        clients.project = project;

        var view: View = .init(gpa, term, null);
        defer view.deinit();

        var conn = try clients.connect(io, dst_remote.address);
        defer conn.deinit();

        const local_path = try project.cacheDirPath(alloc, io, src.remote, src_cache_name);
        defer alloc.free(local_path);

        try view.setTransfer(io, dst_cache_name, dst.remote, null, .pushing, 0.0, null, null, null);

        try transfer.pushCache(
            gpa,
            io,
            &conn,
            .{ .workspace = config.workspace, .name = dst_cache_name },
            local_path,
            &view,
            dst.remote,
            dst_cache_name,
            inst.config.compress,
        );

        try view.setTransfer(io, dst_cache_name, dst.remote, null, .ready, 1.0, null, null, null);
        term.success("Pushed {s}.{s} -> {s}.{s}", .{ src.remote, src_cache_name, dst.remote, dst_cache_name });
    } else {
        const local_caches = try getLocalCaches(alloc, io, project, src.remote);
        if (local_caches.len == 0) {
            log.err("no local caches found for remote '{s}'", .{src.remote});
            return error.CacheNotFound;
        }

        var clients: *Client.Manager = try .create(gpa, inst.identity, env);
        defer clients.destroy(io);
        clients.inst = inst;
        clients.project = project;

        var view: View = .init(gpa, term, null);
        defer view.deinit();

        var conn = try clients.connect(io, dst_remote.address);
        defer conn.deinit();

        for (local_caches) |c_name| {
            const local_path = try project.cacheDirPath(alloc, io, src.remote, c_name);
            defer alloc.free(local_path);

            try view.setTransfer(io, c_name, dst.remote, null, .pushing, 0.0, null, null, null);

            try transfer.pushCache(
                gpa,
                io,
                &conn,
                .{ .workspace = config.workspace, .name = c_name },
                local_path,
                &view,
                dst.remote,
                c_name,
                inst.config.compress,
            );

            try view.setTransfer(io, c_name, dst.remote, null, .ready, 1.0, null, null, null);
            term.success("Pushed {s}.{s} -> {s}.{s}", .{ src.remote, c_name, dst.remote, c_name });
        }
    }
}
