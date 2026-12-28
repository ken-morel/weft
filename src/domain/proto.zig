const std = @import("std");

const zoto = @import("zoto");

const Deployment = @import("../client/Deployment.zig");
const World = @import("../daemon/World.zig");
const Task = @import("../domain/Task.zig");
const Weft = @import("../domain/Weft.zig");
const Scope = @import("Scope.zig");

pub const ErrorMessage = struct {
    name: []const u8,
    desc: ?[]const u8,

    pub inline fn take(n: []const u8, d: ?[]const u8) @This() {
        return .{ .name = n, .desc = d };
    }
    pub inline fn from(ara: std.mem.Allocator, n: []const u8, d: ?[]const u8) !@This() {
        return try take(n, d).dupe(ara);
    }
    pub fn dupe(self: @This(), ara: std.mem.Allocator) !@This() {
        return .{
            .name = try ara.dupe(u8, self.name),
            .desc = if (self.desc) |d|
                try ara.dupe(u8, d)
            else
                null,
        };
    }
    pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        if (self.desc) |d|
            gpa.free(d);
        self.* = undefined;
    }
    pub fn log(self: @This(), l: anytype, msg: ?[]const u8) void {
        if (self.desc) |d|
            l.err("{s}: {s}: {s}", .{ msg orelse "Error", self.name, d })
        else
            l.err("{s}: {s}", .{ msg orelse "Error", self.name });
    }
    pub fn format(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.desc) |d|
            try writer.print("{s}: {s}", .{ self.name, d })
        else
            try writer.writeAll(self.name);
    }
};
pub fn Rm(comptime T: type) type {
    return union(enum) {
        pub inline fn unwrap(val: anyerror!@This(), msg: ?[]const u8) std.Io.Cancelable!@This() {
            return val catch |err|
                if (err == error.Canceled)
                    error.Canceled
                else
                    .{ .err = .take(@errorName(err), msg) };
        }

        pub inline fn rewrap(val: anyerror!T, msg: ?[]const u8) std.Io.Cancelable!@This() {
            return if (val) |v|
                .{ .ok = v }
            else |err| if (err == error.Canceled)
                error.Canceled
            else
                .{ .err = .take(@errorName(err), msg) };
        }
        ok: T,
        err: ErrorMessage,
    };
}

pub const PackType = enum(u8) {
    header = 0x7a,
    pull = 0x04,
    push = 0x02,
    folder = 0xab,
    file = 0xaa,
    data = 0xea,
    compressed_data = 0xeb,
    end = 0xff,
    file_end = 0xfe,
    folder_end = 0xfd,
};
pub const Pack = union(PackType) {
    pub const Pull = bitpack struct(u8) {
        can_decompress: bool,
        __pad: u7 = 0,
    };
    pub const Push = bitpack struct(u72) {
        compress: bool,
        total_files: u64,
        __pad: u7 = 0,
    };
    pub const File = bitpack struct(u2) {
        mtime: i96,
        atime: i96,
        size: u64,
        permissions: u12,
        has_atime: bool,
        __pad: u3 = 0,

        fn from(stat: std.Io.File.Stat) @This() {
            return .{
                .size = stat.size,
                .mtime = stat.mtime.nanoseconds,
                .atime = if (stat.atime) |a| a.nanoseconds else 0,
                .permissions = if (@hasDecl(std.Io.File.Permissions, "toMode"))
                    @truncate(stat.permissions.toMode())
                else
                    0,
                .has_atime = stat.atime != null,
            };
        }

        fn apply(self: @This(), io: std.Io, file: std.Io.File) !void {
            try file.setTimestamps(io, .{
                .access_timestamp = if (self.has_atime)
                    .{ .new = .fromNanoseconds(self.atime) }
                else
                    .unchanged,
                .modify_timestamp = .{ .new = .fromNanoseconds(self.mtime) },
            });
            if (@hasDecl(std.Io.File.Permissions, "fromMode"))
                try file.setPermissions(io, .fromMode(self.permissions));
        }
    };
    const hash = zoto.hashType(@This());

    header,
    pull: Pull,
    push: Push,
    folder,
    file,
    data,
    compressed_data,
    end,
    file_end,
    folder_end,
};

pub const artifact = struct {
    pub const push = struct {
        pub const Req = struct { id: Task.Id };
        pub const Res = struct {};
        pub const hash = zoto.hashType(struct { Req, Res });
    };
    pub const has = struct {
        pub const Req = struct {
            id: Task.Id,
        };
        pub const Res = struct {
            has: bool,
        };
        pub const hash = zoto.hashType(struct { Req, Res });
    };
    pub const pull = struct {
        pub const Req = struct {
            id: Task.Id,
        };
        pub const Res = struct {};
        const hash = zoto.hashType(struct { Req, Res });
    };
};
pub const cache = struct {
    pub const Id = struct {
        workspace: []const u8,
        name: []const u8,
    };
    pub const push = struct {
        pub const Req = struct { id: Id };
        pub const Res = struct {};
        const hash = zoto.hashType(struct { Req, Res });
    };
    pub const pull = struct {
        pub const Req = struct { id: Id };
        pub const Res = struct {};
        const hash = zoto.hashType(struct { Req, Res });
    };
    pub const has = struct {
        pub const Req = struct { id: Id };
        pub const Res = struct {
            has: bool,
        };
        const hash = zoto.hashType(struct { Req, Res });
    };
};
pub const task = struct {
    pub const spawn = struct {
        pub const Req = struct {
            plan: Task.Plan,
        };
        pub const Res = struct {};
        const hash = zoto.hashType(struct { Req, Res });
    };
    pub const poll = struct {
        pub const Status = ?Task.Status;
        pub const Logs = struct {
            data: []const u8,
            end_offset: u64,
            more: u64,
        };
        pub const Info = struct {
            world: ?World.Id = null,
            daemon_version: []const u8 = "",
            started: ?std.Io.Timestamp = null,
            timeout: ?u32 = null,
            mode: []const u8 = "",
            is_service: bool = false,
            restartable: bool = false,
        };
        pub const Req = ?struct {
            task: Task.Id,
            logs_offset: ?u64,
            include_limits: bool = false,
            include_info: bool = false,
        };
        pub const Res = ?struct {
            task: Task.Id,
            logs: ?Logs,
            status: Status,
            status_time: ?std.Io.Timestamp = null,
            usage: ?Task.Usage = null,
            limits: ?Task.Limits = null,
            info: ?Info = null,
        };
        const hash = zoto.hashType(struct { Req, Res });
    };
    pub const kill = struct {
        pub const Req = struct {
            workspace: []const u8 = "",
            deployment: Deployment.Id,
            pipeline: []const u8,
        };
        pub const Res = struct {};
        const hash = zoto.hashType(struct { Req, Res });
    };
};

pub const system = struct {
    pub const stats = struct {
        pub const Req = struct {
            from: std.Io.Timestamp,
        };
        const hash = zoto.hashType(struct { Req, void });
    };
};

pub const Request = enum(RR) {
    const RT = u4; // request type
    const RH = u64; // request schema hash
    const RR = @Int(.unsigned, @bitSizeOf(RT) + @bitSizeOf(RH));

    pub const Type = enum(RT) {
        artifact_push,
        artifact_pull,
        artifact_has,

        cache_push,
        cache_pull,
        cache_has,

        task_spawn,
        task_poll,
        task_kill,

        system_stats,
        _,
    };

    pub const Zoto = RR;

    pub fn zotoFrom(_: ?std.mem.Allocator, r: Request) !RR {
        return @backingInt(r);
    }
    pub fn zotoTo(_: ?std.mem.Allocator, v: RR) !@This() {
        return @fromBackingInt(v);
    }

    // request

    fn z(comptime h: u64, comptime v: Type) RR {
        return (@as(RR, @truncate(h)) << @bitSizeOf(RT)) + @backingInt(v);
    }

    artifact_push = z(artifact.push.hash, .artifact_push),
    artifact_pull = z(artifact.pull.hash, .artifact_pull),
    artifact_has = z(artifact.has.hash, .artifact_has),

    cache_push = z(cache.push.hash, .cache_push),
    cache_pull = z(cache.pull.hash, .cache_pull),
    cache_has = z(cache.has.hash, .cache_has),

    task_spawn = z(task.spawn.hash, .task_spawn),
    task_poll = z(task.poll.hash, .task_poll),
    task_kill = z(task.kill.hash, .task_kill),

    system_stats = z(system.stats.hash, .system_stats),
    _,

    pub fn hash(self: @This()) RH {
        return @truncate(@backingInt(self) >> @bitSizeOf(RT));
    }
    pub fn req(self: @This()) Type {
        return @fromBackingInt(@as(RT, @truncate(@backingInt(self))));
    }
};

pub const DaemonMsg = union(enum) {
    reload,

    const hash = zoto.hashType(@This());
};

pub const supervised = struct {
    pub const Req = union(enum) {
        ready,
        freeze,
        kill,
    };
    pub const Res = struct {};
};

pub const plugin = struct {
    pub const Error = error.PluginError;
    pub const Manifest = bitpack struct(u64) {
        ports: u16,
        queue_size: u8,
        __pad: u40 = 0,
    };
    pub const Config = bitpack struct(u64) {
        ports: u16,
        queue_size: u8,
        __pad: u40 = 0,
    };
    pub const DaemonRequest = union(enum) {
        notify_task_spawn: struct {
            spec: Task.Spec,
        },
        plugin_call: call.Req,
        reload,
    };

    pub const call = struct {
        pub const Req = struct {
            task: Task.Id,
            spec: []const u8,
            namespace: Scope.Namespace,
        };
        pub const Res = struct {
            namespace: Scope.Namespace,
        };
    };
    pub const reload = struct {
        pub const Req = struct {};
        pub const Res = struct {};
    };
};
