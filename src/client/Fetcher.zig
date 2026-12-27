const std = @import("std");
const race = @import("race");

const proto = @import("../domain/proto.zig");
const spawn = @import("../domain/spawn.zig").spawn;
const Task = @import("../domain/Task.zig");
const Term = @import("../domain/Term.zig");
const Weft = @import("../domain/Weft.zig");
const Connection = @import("../wire/Connection.zig");
const Identity = @import("../wire/Identity.zig");
const Client = @import("Client.zig");
const ClientInstall = @import("ClientInstall.zig");
const Deployment = @import("Deployment.zig");
const Project = @import("Project.zig");
const Remote = @import("Remote.zig");
const transfer = @import("transfer.zig");
const View = @import("View.zig");

dep: *Deployment,
remotes: []const Remote,
pushing: std.StringHashMapUnmanaged(*std.Io.Mutex) = .empty,
pulling: std.StringHashMapUnmanaged(*std.Io.Mutex) = .empty,
map_mutex: std.Io.Mutex = .init,
gpa: std.mem.Allocator,
view: *View,
term: *Term,
project: *const Project,
depl: *std.Io.Mutex,
group: std.Io.Group = .init,
clients: *Client.Manager,
compress: bool,
decompress: bool,

pub fn deinit(self: *@This(), io: std.Io) void {
    const log = std.log.scoped(.fetcher_deinit);
    self.group.cancel(io);
    self.group.await(io) catch |err| {
        log.warn("Fetcher tasks failed to await cleanly during deinit: {any}", .{err});
    };
    var pushing_iter = self.pushing.iterator();
    while (pushing_iter.next()) |entry| {
        self.gpa.free(entry.key_ptr.*);
        self.gpa.destroy(entry.value_ptr.*);
    }
    var pulling_iter = self.pulling.iterator();
    while (pulling_iter.next()) |entry| {
        self.gpa.free(entry.key_ptr.*);
        self.gpa.destroy(entry.value_ptr.*);
    }
    self.pushing.deinit(self.gpa);
    self.pulling.deinit(self.gpa);
    self.* = undefined;
}

pub fn hasArtifact(self: *@This(), io: std.Io, remote: *const Remote, artifact: []const u8) !bool {
    const log = std.log.scoped(.artifact_has);
    var conn = try self.clients.connect(io, remote.address);
    defer conn.deinit();

    const task_id: Task.Id = .{
        .deployment = self.dep.id,
        .pipeline = artifact,
        .workspace = self.dep.config.workspace,
    };

    const buffer = try self.gpa.alloc(u8, Connection.max_packet_size);
    defer self.gpa.free(buffer);

    try conn.sendObject(buffer, proto.Request, .artifact_has);
    try conn.sendObject(buffer, proto.artifact.has.Req, .{ .id = task_id });

    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    return switch (try conn.recvObject(arena.allocator(), proto.Rm(proto.artifact.has.Res))) {
        .ok => |reply| reply.has,
        .err => |err| {
            err.log(log, "artifact_has failed");
            return error.RemoteError;
        },
    };
}

fn getMutex(self: *@This(), io: std.Io, map: *std.StringHashMapUnmanaged(*std.Io.Mutex), key_str: []const u8) !*std.Io.Mutex {
    self.map_mutex.lockUncancelable(io);
    defer self.map_mutex.unlock(io);

    if (map.get(key_str)) |m| {
        return m;
    }

    const key = try self.gpa.dupe(u8, key_str);
    errdefer self.gpa.free(key);
    const m = try self.gpa.create(std.Io.Mutex);
    m.* = .init;
    try map.put(self.gpa, key, m);
    return m;
}

pub fn fetch(self: *@This(), io: std.Io, artifact: []const u8) !void {
    const log = std.log.scoped(.artifact_fetch);
    if (Weft.isSourceArtifact(artifact)) {
        const artifact_path = try self.project.artifactDirPath(self.gpa, io, self.dep.id, artifact);
        defer self.gpa.free(artifact_path);
        return std.Io.Dir.cwd().access(io, artifact_path, .{}) catch |err| {
            if (err == error.FileNotFound) {
                log.err("Source artifact {s} couldn't be found", .{artifact});
                return error.InvalidSourceArtifact;
            } else return err;
        };
    }

    const m = try self.getMutex(io, &self.pulling, artifact);
    try m.lock(io);
    defer m.unlock(io);

    const artifact_path = try self.project.artifactDirPath(self.gpa, io, self.dep.id, artifact);
    defer self.gpa.free(artifact_path);

    std.Io.Dir.cwd().access(io, artifact_path, .{}) catch |err| {
        if (err == error.FileNotFound)
            try self.pullArtifact(io, artifact)
        else
            return err;
    };
}

pub fn upload(self: *@This(), io: std.Io, remote: *const Remote, artifact: []const u8) !void {
    if (try self.hasArtifact(io, remote, artifact)) {
        try self.view.setTransfer(io, artifact, remote.name, null, .ready, 1.0, null, null, null);
        return;
    }

    try self.fetch(io, artifact);

    const push_id = try std.mem.join(self.gpa, ".", &.{ remote.name, artifact });
    defer self.gpa.free(push_id);

    const m = try self.getMutex(io, &self.pushing, push_id);
    try m.lock(io);
    defer m.unlock(io);

    if (try self.hasArtifact(io, remote, artifact))
        return;
    try self.pushArtifact(io, remote, artifact);
}

pub fn pushArtifact(self: *@This(), io: std.Io, remote: *const Remote, artifact: []const u8) !void {
    const log = std.log.scoped(.artifact_push);
    log.debug("pushing artifact '{s}' to remote '{s}'", .{ artifact, remote.name });
    try self.view.setTransfer(io, artifact, remote.name, null, .pushing, 0.0, null, null, null);
    defer self.view.setTransfer(io, artifact, remote.name, null, .ready, 1.0, null, null, null) catch {};

    const artifact_dir_path = try self.project.artifactDirPath(self.gpa, io, self.dep.id, artifact);
    defer self.gpa.free(artifact_dir_path);

    var conn = try self.clients.connect(io, remote.address);
    defer conn.deinit();

    const task_id: Task.Id = .{
        .deployment = self.dep.id,
        .pipeline = artifact,
        .workspace = self.dep.config.workspace,
    };

    try transfer.pushDir(
        self.gpa,
        io,
        &conn,
        task_id,
        artifact_dir_path,
        self.view,
        remote.name,
        artifact,
        self.compress,
    );
    log.debug("finished pushing artifact '{s}' to remote '{s}'", .{ artifact, remote.name });
}

pub fn pullArtifact(self: *@This(), io: std.Io, artifact: []const u8) !void {
    const log = std.log.scoped(.artifact_pull);
    const remote: *const Remote = remote: {
        try self.depl.lock(io);
        defer self.depl.unlock(io);
        for (self.dep.artifacts) |*art| {
            if (std.mem.eql(u8, art.name, artifact))
                for (self.remotes) |*rem|
                    if (std.mem.eql(u8, rem.name, art.remote))
                        break :remote rem;
        } else return error.ArtifactNotFound;
    };

    log.debug("pulling artifact '{s}' from remote '{s}'", .{ artifact, remote.name });
    try self.view.setTransfer(io, artifact, remote.name, null, .pulling, 0.0, null, null, null);
    defer self.view.setTransfer(io, artifact, remote.name, null, .ready, 1.0, null, null, null) catch {};

    const artifact_path = try self.project.artifactDirPath(self.gpa, io, self.dep.id, artifact);
    defer self.gpa.free(artifact_path);

    var conn = try self.clients.connect(io, remote.address);
    defer conn.deinit();

    const task_id: Task.Id = .{
        .deployment = self.dep.id,
        .pipeline = artifact,
        .workspace = self.dep.config.workspace,
    };

    var atomic = try race.createDirAtomic(self.gpa, io, .cwd(), artifact_path);
    defer atomic.deinit(self.gpa, io);

    try transfer.pullDir(
        self.gpa,
        io,
        &conn,
        task_id,
        atomic.staging_path,
        self.view,
        remote.name,
        artifact,
        self.decompress,
    );
    try atomic.replace(io);
    log.debug("finished pulling artifact '{s}' from remote '{s}'", .{ artifact, remote.name });
}

pub fn spawnFetch(self: *@This(), io: std.Io, artifact: []const u8) !void {
    const key = try self.gpa.dupe(u8, artifact);
    errdefer self.gpa.free(key);

    _ = try spawn(io, fetchWrapper, .{ self, io, key }, .{ .group = &self.group });
}

fn fetchWrapper(self: *@This(), io: std.Io, key: []const u8) !void {
    const log = std.log.scoped(.artifact_fetch);
    defer self.gpa.free(key);

    for (0..3) |attempt| {
        if (attempt > 0)
            try std.Io.sleep(io, .fromSeconds(1), .awake);

        self.fetch(io, key) catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            if (attempt < 2)
                continue;

            log.err("failed to fetch artifact {s}: {any}", .{ key, err });
            return;
        };

        return;
    }
}

pub fn isIdle(self: *@This(), io: std.Io) bool {
    return self.view.isTransfersIdle(io);
}

pub fn awaitAll(self: *@This(), io: std.Io) !void {
    try self.group.await(io);
}
