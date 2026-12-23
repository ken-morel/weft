const std = @import("std");
const plugin = @import("../plugin.zig");
const zoto = @import("zoto");
const zoton = @import("zoton");
const domain = @import("../domain/domain.zig");
const proto = @import("../domain/proto.zig");

const paths = @import("../domain/paths.zig");
const log = std.log.scoped(.plugin_secrets);

const Scope = @import("../domain/Scope.zig");

pub const name = "builtin.secrets";

pub const max_secret_size = 32 << 10;

pub const Argz = union(enum) {
    pub const doc = "Workspace-scoped port allocation, discovery, and zero-downtime TCP proxying";
    pub const doc_run = "Run the plugin process over stdin/stdout (invoked by the daemon)";
    pub const doc_install = "Install the plugin launcher under /var/lib/weft/plugin/ (requires root)";
    pub const doc_set = "Save a secret into the workspace";
    pub const doc_list = "List workspaces and secrets";

    run: struct {
        pub const doc = doc_run;
    },
    install: struct {
        pub const doc = doc_install;
    },
    set: struct {
        pub const doc = doc_set;

        workspace: []const u8,
        name: []const u8,
    },
    list: struct {
        pub const doc = doc_list;
        pub const doc_workspace = "If specified, list secrets in the specified workspace";

        workspace: ?[]const u8 = null,
    },
};

pub const Config = struct {
    ports: u16 = 16,
    queue_size: u8 = 4,
};

const state_dir_path = std.fmt.comptimePrint(paths.plugin_state, .{name});

pub const SecretStore = struct {
    path: []const u8,

    pub const Iterator = struct {
        inner: std.Io.Dir.Iterator,

        pub fn iterate(io: std.Io, path: []const u8) !@This() {
            const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
            defer dir.close(io);

            return .{
                .inner = dir.iterate(),
            };
        }
        pub fn next(self: *@This(), io: std.Io) ![]const u8 {
            return if (try self.inner.next(io)) |e|
                e.name
            else
                null;
        }
        pub fn deinit(self: *@This()) void {
            self.* = undefined;
        }
    };

    pub fn init(gpa: std.mem.Allocator, path: []const u8) !@This() {
        return .{
            .path = try gpa.dupe(u8, path),
        };
    }
    pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
        gpa.free(self.path);
        self.* = undefined;
    }

    pub fn iterStores(self: @This(), io: std.Io) Iterator {
        return .iterate(io, self.path);
    }

    pub fn iterSecrets(self: @This(), gpa: std.mem.Allocator, io: std.Io, store: []const u8) Iterator {
        const path = try std.fs.path.join(gpa, &.{ self.path, store });
        defer gpa.free(path);
        return .iterate(io, path);
    }

    pub fn set(self: @This(), gpa: std.mem.Allocator, io: std.Io, store: []const u8, secret: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(gpa, &.{ self.path, store, secret });
        defer gpa.free(path);

        try domain.writeFileAtomic(
            io,
            .cwd(),
            path,
            data,
            .{ .replace = true, .permissions = domain.read_only_user_permissions },
        );
    }

    pub fn get(self: @This(), gpa: std.mem.Allocator, io: std.Io, store: []const u8, secret: []const u8) !?[]const u8 {
        const path = try std.fs.path.join(gpa, &.{ self.path, store, secret });
        defer gpa.free(path);

        return std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            gpa,
            .limited(max_secret_size),
        ) catch |err|
            if (err == error.FileNotFound)
                null
            else
                err;
    }
};

gpa: std.mem.Allocator,
io: std.Io,
config: Config,
config_lock: std.Io.RwLock,
store: SecretStore,

pub fn getManifest(self: *@This()) plugin.Manifest {
    const io = self.io;

    self.config_lock.lockSharedUncancelable(io);
    defer self.config_lock.unlockShared(io);
    return .{
        .ports = self.config.ports,
        .queue_size = self.config.queue_size,
    };
}

pub fn init(gpa: std.mem.Allocator, io: std.Io, config: Config) !@This() {
    return .{
        .gpa = gpa,
        .io = io,
        .config = config,
        .config_lock = .init,
        .store = .init(gpa, state_dir_path),
    };
}
pub fn deinit(self: *@This()) void {
    self.config_lock.lockUncancelable(self.io);
    self.store.deinit(self.gpa);
    self.* = undefined;
}

pub fn call(
    self: *@This(),
    ctx: *plugin.Context,
    req: proto.plugin.call.Req,
) proto.plugin.call.Res {
    const io = self.io;
    const gpa = self.gpa;
    var namespace: Scope.Namespace = .empty;

    if (std.mem.cutPrefix(u8, req.spec, "get:")) |names| {
        var iter = std.mem.splitScalar(u8, names, ',');
        while (iter.next()) |entry| {
            const content = try self.store.get(
                gpa,
                io,
                req.task.workspace,
                entry,
            ) orelse
                return error.PluginError;
            errdefer gpa.free(content);
            try namespace.vars.set(ctx.ara, entry, content);
        }
    } else return proto.plugin.call.Error.PluginInvalidArgument;
    return .{
        .namespace = namespace,
    };
}
