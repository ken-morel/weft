const std = @import("std");

const domain = @import("../domain/domain.zig");
const Task = @import("../domain/Task.zig");
const Term = @import("../domain/Term.zig");
const Weft = @import("../domain/Weft.zig");
const crockford32 = @import("crockford32");
const zoton = @import("zoton");
const Project = @import("Project.zig");
pub const Step = @import("Step.zig");

pub const Id = bitpack struct(u40) {
    raw: u40,
    const epoch_ms: u64 = 1_783_974_723_000;

    pub fn now(io: std.Io) !@This() {
        const wall_ms = @as(u64, @intCast(std.Io.Clock.now(.real, io).toMilliseconds()));
        const ms_since_epoch = wall_ms -| epoch_ms;
        const ticks: u40 = @truncate(ms_since_epoch / 250);
        var salt: [2]u8 = undefined;
        try domain.randomSecure(io, &salt);
        const salt_u10: u40 = std.mem.readInt(u16, &salt, .little) & 0x3FF;

        return @fromBackingInt((ticks << 10) | salt_u10);
    }

    pub fn toString(self: @This()) [8]u8 {
        return crockford32.encode(u40, @backingInt(self));
    }

    pub fn parse(str: []const u8) !@This() {
        return @fromBackingInt(try crockford32.decode(u40, str));
    }

    pub fn format(self: @This(), writer: *std.Io.Writer) !void {
        try writer.writeAll(&self.toString());
    }

    pub fn formatNumber(self: @This(), writer: *std.Io.Writer, num: std.fmt.Number) !void {
        _ = num;
        return self.format(writer);
    }

    pub const Zoto = [8]u8;
    pub fn zotoTo(_: ?std.mem.Allocator, z: Zoto) !@This() {
        return parse(&z);
    }
    pub fn zotoFrom(_: ?std.mem.Allocator, s: @This()) !Zoto {
        return s.toString();
    }

    pub inline fn gt(a: @This(), b: @This()) bool {
        return @backingInt(a) > @backingInt(b);
    }
    pub inline fn lt(a: @This(), b: @This()) bool {
        return @backingInt(a) < @backingInt(b);
    }
    pub inline fn eql(a: @This(), b: @This()) bool {
        return @backingInt(a) == @backingInt(b);
    }
};

id: Id,

config: Weft,
artifacts: []Artifact = &.{},
sources: [][]const u8 = &.{},
done: [][]const u8 = &.{},
running: []Step = &.{},
failed: []Failed = &.{},
targets: []Step = &.{},

pub const Artifact = struct {
    remote: []const u8,
    pipeline: []const u8,
    name: []const u8,
};
pub const Failed = struct {
    pub const StatusError = Task.Status.TaskError || error{ TaskKilled, TaskNotFound };
    retries_left: u16,
    remote: []const u8,
    pipeline: []const u8,
    status: StatusError!u16,
};

pub fn getArtifact(self: @This(), output: []const u8) ?Artifact {
    return for (self.artifacts) |art| {
        if (std.mem.eql(u8, output, art.name))
            break art;
    } else null;
}

pub fn isDone(self: @This(), pipeline: []const u8) bool {
    return for (self.done) |name| {
        if (std.mem.eql(u8, name, pipeline))
            break true;
    } else false;
}

pub fn addDone(self: *@This(), gpa: std.mem.Allocator, pipeline: []const u8) !void {
    if (self.isDone(pipeline))
        return;
    self.done = try gpa.realloc(self.done, self.done.len + 1);
    self.done[self.done.len - 1] = try gpa.dupe(u8, pipeline);
}

pub fn nextTarget(self: @This()) ?Step {
    return for (self.targets) |target| {
        if (self.isDone(target.pipeline))
            continue
        else
            break target;
    } else null;
}

pub fn nextStep(self: @This(), term: *Term) !?Step {
    const log = std.log.scoped(.nextStep);
    var prev_done = true;
    return target: for (self.targets) |*target| {
        if (target.barrier and !prev_done)
            break :target null;
        if (self.isDone(target.pipeline))
            continue :target;

        prev_done = false;
        break switch (try self.resolveStep(term, target.pipeline, 0)) {
            .waits, .running => continue :target,
            .needs => |n| blk: {
                const needed = self.config.getPipeline(n) orelse return error.InvalidPipeline;
                const r = self.config.findRemote(target.remote) orelse {
                    log.err("remote '{s}' not found for pipeline '{s}'", .{ target.remote, n });
                    return error.InvalidRemote;
                };
                if (!needed.matchesRemote(r)) {
                    log.err("pipeline '{s}' cannot run on remote '{s}' (does not match .on)", .{ n, target.remote });
                    return error.InvalidRemote;
                }

                break :blk .{
                    .remote = target.remote,
                    .pipeline = n,
                    .mode = target.mode,
                };
            },
            .runnable => {
                break :target .{
                    .remote = target.remote,
                    .pipeline = target.pipeline,
                    .mode = target.mode,
                };
            },
            .done, .failed, .needs_failed => continue :target,
        };
    } else null;
}

pub const StepStatus = union(enum) {
    waits: []const u8,
    needs: []const u8,
    needs_failed: []const u8,
    done,
    running,
    runnable,
    failed,
};

const resolve_pipeline_max_depth: u16 = 100;

pub fn resolveStep(self: @This(), term: *Term, pipeline_name: []const u8, depth: u16) !StepStatus {
    const log = std.log.scoped(.pipeline_resolve);
    if (depth >= resolve_pipeline_max_depth)
        return error.CyclicPipeline;
    const pipeline = self.config.getPipeline(pipeline_name) orelse return error.InvalidPipeline;
    if (self.isDone(pipeline.name))
        return .done;
    if (self.getRunning(pipeline.name)) |_|
        return .running;

    if (self.getFailed(pipeline.name)) |f|
        return if (f.retries_left > 0)
            .runnable
        else
            .failed;

    var waiting: ?[]const u8 = null;
    var needs: ?[]const u8 = null;
    var failed: ?[]const u8 = null;

    input: for (pipeline.in) |in| {
        if (Weft.isSourceArtifact(in))
            continue :input;
        const producer = self.config.getProducer(in) orelse {
            log.err("Pipeline {s} has input {s} not provided by any other pipeline", .{ pipeline_name, in });

            return error.InvalidInput;
        };
        switch (try self.resolveStep(
            term,
            producer.name,
            depth + 1,
        )) {
            .done => continue :input,
            .running => waiting = producer.name,
            .waits => |task| waiting = task,
            .needs => |task| needs = task,
            .runnable => needs = producer.name,
            .failed => failed = producer.name,
            .needs_failed => |p| failed = p,
        }
    }

    return if (needs) |task|
        .{ .needs = task }
    else if (waiting) |task|
        .{ .waits = task }
    else if (failed) |f|
        .{ .needs_failed = f }
    else
        .runnable;
}
pub fn getRunning(self: @This(), pipeline: []const u8) ?*const Step {
    return for (self.running) |*running| {
        if (std.mem.eql(u8, running.pipeline, pipeline))
            break running;
    } else null;
}
pub fn getFailed(self: @This(), pipeline: []const u8) ?*const Failed {
    return for (self.failed) |*failed| {
        if (std.mem.eql(u8, failed.pipeline, pipeline))
            break failed;
    } else null;
}
pub fn remoteForPipeline(self: @This(), pipeline: []const u8) ?[]const u8 {
    for (self.running) |entry|
        if (std.mem.eql(u8, entry.pipeline, pipeline))
            return entry.remote;
    for (self.artifacts) |art|
        if (std.mem.eql(u8, art.pipeline, pipeline))
            return art.remote;
    for (self.failed) |f|
        if (std.mem.eql(u8, f.pipeline, pipeline))
            return f.remote;
    for (self.targets) |t|
        if (std.mem.eql(u8, t.pipeline, pipeline))
            return t.remote;
    return null;
}
pub fn containsStep(self: @This(), step: Step) bool {
    const explicit_remote = !std.mem.eql(u8, step.remote, "_");
    for (self.running) |entry|
        if (std.mem.eql(u8, entry.pipeline, step.pipeline) and
            (!explicit_remote or std.mem.eql(u8, entry.remote, step.remote)))
            return true;
    for (self.artifacts) |art|
        if (std.mem.eql(u8, art.pipeline, step.pipeline) and
            (!explicit_remote or std.mem.eql(u8, art.remote, step.remote)))
            return true;
    for (self.failed) |f|
        if (std.mem.eql(u8, f.pipeline, step.pipeline) and
            (!explicit_remote or std.mem.eql(u8, f.remote, step.remote)))
            return true;
    for (self.targets) |t|
        if (std.mem.eql(u8, t.pipeline, step.pipeline) and
            (!explicit_remote or std.mem.eql(u8, t.remote, step.remote)))
            return true;
    if (self.isDone(step.pipeline)) {
        if (!explicit_remote)
            return true;
        for (self.targets) |t|
            if (std.mem.eql(u8, t.remote, step.remote))
                return true;
    }
    return false;
}
pub fn completed(self: @This()) bool {
    return self.nextTarget() == null;
}

pub fn init(io: std.Io, config: Weft, targets: []Step) !@This() {
    const id = try Id.now(io);
    return .{
        .id = id,
        .config = config,
        .artifacts = &.{},
        .running = &.{},
        .targets = targets,
    };
}

pub fn addRunning(self: *@This(), alloc: std.mem.Allocator, step: Step) !void {
    for (self.running) |s|
        if (std.mem.eql(u8, s.remote, step.remote) and std.mem.eql(u8, s.pipeline, step.pipeline))
            return;
    self.running = try alloc.realloc(self.running, self.running.len + 1);
    self.running[self.running.len - 1] = step;
}

pub fn removeRunning(self: *@This(), gpa: std.mem.Allocator, remote: []const u8, pipeline: []const u8) void {
    var idx: usize = 0;
    while (idx < self.running.len) {
        const s = self.running[idx];
        if (std.mem.eql(u8, s.remote, remote) and std.mem.eql(u8, s.pipeline, pipeline)) {
            self.running[idx] = self.running[self.running.len - 1];
            self.running = gpa.realloc(self.running, self.running.len - 1) catch self.running[0 .. self.running.len - 1];
        } else idx += 1;
    }
}

pub fn addArtifact(self: *@This(), gpa: std.mem.Allocator, art: Artifact) !void {
    self.artifacts = try gpa.realloc(self.artifacts, self.artifacts.len + 1);
    self.artifacts[self.artifacts.len - 1] = art;
}

pub fn addSource(self: *@This(), gpa: std.mem.Allocator, src: []const u8) !void {
    self.sources = try gpa.realloc(self.sources, self.sources.len + 1);
    self.sources[self.sources.len - 1] = try gpa.dupe(u8, src);
}
pub fn addFailed(self: *@This(), gpa: std.mem.Allocator, failed: Failed) !void {
    for (self.failed) |*f| {
        if (std.mem.eql(u8, f.pipeline, failed.pipeline)) {
            f.retries_left -|= 1;
            f.remote = failed.remote;
            f.status = failed.status;
            break;
        }
    } else {
        self.failed = try gpa.realloc(self.failed, self.failed.len + 1);
        self.failed[self.failed.len - 1] = failed;
    }
}

pub fn removeFailed(self: *@This(), gpa: std.mem.Allocator, pipeline: []const u8) void {
    var idx: usize = 0;
    while (idx < self.failed.len) {
        if (std.mem.eql(u8, self.failed[idx].pipeline, pipeline)) {
            self.failed[idx] = self.failed[self.failed.len - 1];
            self.failed = gpa.realloc(self.failed, self.failed.len - 1) catch self.failed[0 .. self.failed.len - 1];
        } else idx += 1;
    }
}

pub fn clearFailed(self: *@This()) void {
    self.failed = &.{};
}

pub fn save(self: @This(), io: std.Io, proj: Project) !void {
    var buffer: [1 << 5]u8 = undefined;

    const deployments_dir = try proj.openDeploymentDir(io, self.id);
    defer deployments_dir.close(io);
    var atomic = try deployments_dir.createFileAtomic(io, "deployment.zon", .{
        .make_path = true,
        .replace = true,
    });
    defer atomic.deinit(io);
    var writer = atomic.file.writer(io, &buffer);
    try zoton.serialize(null, &writer.interface, @This(), self);
    try writer.flush();
    try atomic.replace(io);
}
