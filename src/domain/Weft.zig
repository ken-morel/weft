const std = @import("std");

const Glob = @import("Glob");
const zoton = @import("zoton");

const Scope = @import("Scope.zig");

pub const Keep = struct {
    []const u8,
    []const u8,
};

pub const Pipeline = struct {
    const Input = []const u8;
    const Output = []const u8;
    pub const HandleSibling = struct {
        then: union(enum) {
            kill,
            ignore,
            fail,
            skip,
        },
        wait: u32 = 0,
        poll: u32 = 5,
    };
    pub const Run = union(enum) {
        script: []const u8,
        file: []const u8,
        nothing,
    };
    pub const Tune = struct {
        const Cpu = struct {
            max: ?u64 = null,
            quota: ?u64 = null,
        };
        const Mem = struct {
            max: ?u64 = null,
            high: ?u64 = null,
            oom_score_adjust: ?i32 = null,
            swap: Swap = .{},
            const Swap = struct {
                max: ?u64 = null,
            };
        };
        const Net = struct {
            private: bool = false,
            hosts: []const u8 =
                \\127.0.0.1 localhost localhost.localdomain
                \\::1 localhost localhost.localdomain
                \\
            ,
        };
        const Io = struct {
            io_weight: ?u32 = null,
            pids_max: ?u64 = null,
            isolate_host_bin: bool = false,
        };
        cpu: Cpu = .{},
        mem: Mem = .{},
        net: Net = .{},
        io: Io = .{},
    };

    pub const Service = struct {
        ready: union(enum) {
            after: u32,
            within: u32,
        },
        siblings: enum {
            start,
            ready,
        } = .start,
    };

    name: []const u8,
    in: []const Input = &.{},
    out: ?[]const Output = null,
    run: ?Run = null,
    tune: Tune = .{},
    timeout: ?u32 = null,
    retries: u16 = 10,
    restart: bool = false,

    sibling: HandleSibling = .{ .then = .ignore },
    service: ?Service = null,
    keep: zoton.Map([]const u8) = .{},
    on: ?[]const []const u8 = null,

    env: struct {
        uses: []const []const u8 = &.{},
        vars: zoton.Map(?[]const u8) = .{},
        pkgs: []const []const u8 = &.{},
        paths: []const []const u8 = &.{},
        mounts: []const Scope.Mount = &.{},
        namespace: Env.Namespace = .{},
    } = .{},

    pub fn environ(self: @This()) Env {
        return .{
            .uses = self.env.uses,
            .vars = self.env.vars,
            .pkgs = self.env.pkgs,
            .paths = self.env.paths,
            .mounts = self.env.mounts,
            .namespace = self.env.namespace,
            .name = self.name,
        };
    }
    pub fn produces(self: @This(), artifact: []const u8) bool {
        return if (self.out) |outs|
            for (outs) |out| {
                if (std.mem.eql(u8, out, artifact))
                    return true;
            } else false
        else
            std.mem.eql(u8, self.name, artifact);
    }
    pub fn matchesRemote(self: @This(), remote: anytype) bool {
        return if (self.on) |on_list|
            for (on_list) |target| {
                if (remoteHasGroup(remote, target))
                    break true;
            } else false
        else
            true;
    }
};
pub const Remote = struct {
    name: []const u8,
    address: ?[]const u8 = null,
    groups: []const u8 = "",
};

pub fn remoteHasGroup(remote: anytype, group: []const u8) bool {
    var iter = std.mem.splitScalar(u8, remote.groups, ' ');
    return while (iter.next()) |item| {
        if (item.len > 0 and std.mem.eql(u8, item, group))
            break true;
    } else false;
}

modes: []const []const u8 = &.{"default"},
environments: zoton.NamedMap(.name, Env) = .{},
calls: zoton.NamedMap(.bind, PluginCall) = .{},
workspace: []const u8,
sources: zoton.Map([]const u8) = .{ .items = &.{.{ "src", ".\n!/weft" }} },

pipelines: zoton.NamedMap(.name, Pipeline) = .{},
remotes: zoton.NamedMap(.name, Remote) = .{
    .items = &.{.{ .name = "local", .groups = "local" }},
},

pub fn getPipeline(self: @This(), name: []const u8) ?*const Pipeline {
    return self.pipelines.get(name);
}

pub fn findRemote(self: @This(), name: []const u8) ?Remote {
    return if (self.remotes.get(name)) |r|
        r.*
    else
        null;
}

pub fn selectRemoteFor(self: @This(), pipeline: *const Pipeline, group: []const u8) ?Remote {
    for (self.remotes.items) |remote|
        if (remoteHasGroup(remote, group))
            if (pipeline.matchesRemote(remote))
                return remote;
    return null;
}

pub fn getProducer(self: @This(), output: []const u8) ?*const Pipeline {
    return pipeline: for (self.pipelines.items) |*pipeline| {
        for (pipeline.out orelse &.{pipeline.name}) |out|
            if (std.mem.eql(u8, out, output))
                break :pipeline pipeline;
    } else null;
}
pub inline fn getSources(self: @This()) []const struct { []const u8, []const u8 } {
    return self.sources.items;
}

pub inline fn isSourceArtifact(p: []const u8) bool {
    return p.len > 0 and p[0] == '@';
}

pub fn getEnvironment(self: @This(), name: []const u8) ?*const Env {
    return self.environments.get(name);
}

pub const PluginCall = struct {
    bind: []const u8,
    call: []const u8,
    vars: zoton.Map([]const u8) = .{},
    artifacts: zoton.Map([]const u8) = .{},
    namespace: struct {
        vars: zoton.Map(Scope.Ref) = .{},
    } = .{},
};

pub const Env = struct {
    pub const Namespace = struct {
        calls: []const []const u8 = &.{},
        uses: []const []const u8 = &.{},
        vars: zoton.Map(Scope.Ref) = .{},
        vars_from: []const []const u8 = &.{},
        pkgs: []const []const u8 = &.{},
        paths: []const []const u8 = &.{},
        mounts: []const []const u8 = &.{},
    };

    name: []const u8,
    uses: []const []const u8 = &.{},
    vars: zoton.Map(?[]const u8) = .{},
    pkgs: []const []const u8 = &.{},
    paths: []const []const u8 = &.{},
    mounts: []const Scope.Mount = &.{},
    namespace: Namespace = .{},
};
pub fn hasMode(self: @This(), mode: []const u8) bool {
    return for (self.modes) |m| {
        if (std.mem.eql(u8, m, mode))
            break true;
    } else false;
}
pub inline fn defaultMode(self: @This()) ?[]const u8 {
    return if (self.modes.len > 0)
        self.modes[0]
    else
        null;
}

pub fn stripMode(mode: ?[]const u8, name: []const u8) ?[]const u8 {
    return if (std.mem.findScalar(u8, name, ':')) |sep|
        if (mode != null and !std.mem.eql(u8, mode orelse unreachable, name[0..sep]))
            null
        else if (sep == name.len - 1)
            name[0..sep]
        else
            name[sep + 1 ..]
    else
        name;
}

pub fn isValidArtifactName(name: []const u8) bool {
    return name.len > 0 and
        (std.ascii.isAlphanumeric(name[0]) or name[0] == '@') and
        for (name[1..]) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.')
                break false;
        } else true;
}
