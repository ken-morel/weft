const std = @import("std");
const race = @import("race");
const domain = @import("../domain/domain.zig");
const paths = @import("../domain/paths.zig");
const proto = @import("../domain/proto.zig");
const Scope = @import("../domain/Scope.zig");
const Task = @import("../domain/Task.zig");
const plugin = @import("../plugin.zig");

const log = std.log.scoped(.plugin_secrets);

pub const name = "builtin.secrets";

pub const max_secret_size = 32 << 10;

pub const Argz = union(enum) {
    pub const doc = "Workspace-scoped secret storage and injection";
    pub const doc_run = "Run the plugin process over stdin/stdout (invoked by the daemon)";
    pub const doc_install = "Install the plugin launcher under /var/lib/weft/plugin/ (requires root)";
    pub const doc_get = "Read a secret from a workspace";
    pub const doc_set = "Save a secret into a workspace (reads stdin if -value is omitted)";
    pub const doc_list = "List workspaces and secrets";

    run: struct {
        pub const doc = doc_run;
    },
    install: struct {
        pub const doc = doc_install;
    },
    get: struct {
        pub const doc = doc_get;

        workspace: []const u8,
        name: []const u8,
    },
    set: struct {
        pub const doc = doc_set;
        pub const doc_value = "Secret value (reads from stdin if omitted)";

        workspace: []const u8,
        name: []const u8,
        value: ?[]const u8 = null,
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
        dir: std.Io.Dir,
        inner: std.Io.Dir.Iterator,

        pub fn iterate(io: std.Io, path: []const u8) !@This() {
            const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
            return .{
                .dir = dir,
                .inner = dir.iterate(),
            };
        }

        pub fn next(self: *@This(), io: std.Io) !?[]const u8 {
            return if (try self.inner.next(io)) |e|
                e.name
            else
                null;
        }

        pub fn deinit(self: *@This(), io: std.Io) void {
            self.dir.close(io);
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

    pub fn iterStores(self: @This(), io: std.Io) !Iterator {
        return try .iterate(io, self.path);
    }

    pub fn iterSecrets(self: @This(), gpa: std.mem.Allocator, io: std.Io, store: []const u8) !Iterator {
        const path = try std.fs.path.join(gpa, &.{ self.path, store });
        defer gpa.free(path);
        return try .iterate(io, path);
    }

    pub fn set(self: @This(), gpa: std.mem.Allocator, io: std.Io, store: []const u8, secret: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(self.path)) |parent|
            try std.Io.Dir.cwd().createDirPath(io, parent);
        const state_z = try std.posix.toPosixPath(self.path);
        switch (std.os.linux.errno(std.os.linux.mkdirat(std.os.linux.AT.FDCWD, &state_z, 0o700))) {
            .SUCCESS => {},
            .EXIST => if (std.os.linux.errno(std.os.linux.fchmodat(std.os.linux.AT.FDCWD, &state_z, 0o700)) != .SUCCESS)
                return error.ChmodFailed,
            else => return error.CreateDirFailed,
        }

        const store_dir = try std.fs.path.join(gpa, &.{ self.path, store });
        defer gpa.free(store_dir);
        const store_z = try std.posix.toPosixPath(store_dir);
        switch (std.os.linux.errno(std.os.linux.mkdirat(std.os.linux.AT.FDCWD, &store_z, 0o700))) {
            .SUCCESS => {},
            .EXIST => if (std.os.linux.errno(std.os.linux.fchmodat(std.os.linux.AT.FDCWD, &store_z, 0o700)) != .SUCCESS)
                return error.ChmodFailed,
            else => return error.CreateDirFailed,
        }

        const path = try std.fs.path.join(gpa, &.{ store_dir, secret });
        defer gpa.free(path);

        try race.writeFileAtomic(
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
config: race.RwLock(Config),
store: SecretStore,

pub fn getManifest(self: *@This()) plugin.Manifest {
    const config = self.config.clone(self.io);
    return .{
        .ports = config.ports,
        .queue_size = config.queue_size,
    };
}

pub fn init(gpa: std.mem.Allocator, io: std.Io, config: Config) !@This() {
    return .{
        .gpa = gpa,
        .io = io,
        .config = .init(config),
        .store = try .init(gpa, state_dir_path),
    };
}

pub fn deinit(self: *@This()) void {
    self.store.deinit(self.gpa);
    self.* = undefined;
}

pub fn handleCmd(gpa: std.mem.Allocator, io: std.Io, cmd: anytype) !void {
    const store: SecretStore = .{ .path = state_dir_path };
    var stdout: std.Io.File = .stdout();
    var write_buf: [4 << 10]u8 = undefined;
    var writer = stdout.writer(io, &write_buf);

    switch (@TypeOf(cmd)) {
        @FieldType(Argz, "get") => {
            if (!domain.isValidName(cmd.workspace, true) or !domain.isValidName(cmd.name, false))
                return error.InvalidName;
            const content = try store.get(gpa, io, cmd.workspace, cmd.name) orelse {
                log.err("secret '{s}' not found in workspace '{s}'", .{ cmd.name, cmd.workspace });
                return error.SecretNotFound;
            };
            defer gpa.free(content);
            try writer.interface.writeAll(content);
            try writer.interface.flush();
        },
        @FieldType(Argz, "set") => {
            if (!domain.isValidName(cmd.workspace, true) or !domain.isValidName(cmd.name, false))
                return error.InvalidName;
            if (cmd.value) |val| {
                log.warn("passing secret via -value exposes it in process argv; prefer piping via stdin", .{});
                if (val.len > max_secret_size)
                    return error.SecretTooLarge;
                try store.set(gpa, io, cmd.workspace, cmd.name, val);
            } else {
                var stdin: std.Io.File = .stdin();
                var read_buf: [4 << 10]u8 = undefined;
                var reader = stdin.reader(io, &read_buf);
                const data = try reader.interface.allocRemaining(gpa, .limited(max_secret_size));
                defer gpa.free(data);
                try store.set(gpa, io, cmd.workspace, cmd.name, data);
            }
            log.info("saved secret '{s}' in workspace '{s}'", .{ cmd.name, cmd.workspace });
        },
        @FieldType(Argz, "list") => {
            if (cmd.workspace) |ws| {
                if (!domain.isValidName(ws, true))
                    return error.InvalidName;
                var iter = store.iterSecrets(gpa, io, ws) catch |err|
                    if (err == error.FileNotFound)
                        return
                    else
                        return err;
                defer iter.deinit(io);
                while (try iter.next(io)) |secret|
                    try writer.interface.print("{s}\n", .{secret});
            } else {
                var stores = store.iterStores(io) catch |err|
                    if (err == error.FileNotFound)
                        return
                    else
                        return err;
                defer stores.deinit(io);
                while (try stores.next(io)) |ws| {
                    var secrets = store.iterSecrets(gpa, io, ws) catch |err| switch (err) {
                        error.FileNotFound, error.NotDir => continue,
                        else => return err,
                    };
                    defer secrets.deinit(io);
                    while (try secrets.next(io)) |secret|
                        try writer.interface.print("{s}/{s}\n", .{ ws, secret });
                }
            }
            try writer.interface.flush();
        },
        else => unreachable,
    }
}

pub fn call(
    self: *@This(),
    ctx: *plugin.Context,
    req: proto.plugin.call.Req,
) !proto.Rm(proto.plugin.call.Res) {
    const io = self.io;
    var namespace: Scope.Namespace = .empty;

    if (!domain.isValidName(req.task.workspace, true))
        return .{ .err = .take("InvalidArgument", try ctx.ara.print("invalid workspace name '{s}'", .{req.task.workspace})) };

    if (std.mem.cutPrefix(u8, req.spec, "get:")) |names| {
        if (names.len == 0)
            return .{ .err = .take("InvalidArgument", "expected at least one secret name after 'get:'") };

        var iter = std.mem.splitScalar(u8, names, ',');
        while (iter.next()) |entry| {
            if (!domain.isValidName(entry, false))
                return .{ .err = .take("InvalidArgument", try ctx.ara.print("invalid secret name '{s}'", .{entry})) };

            const content = try self.store.get(
                ctx.ara,
                io,
                req.task.workspace,
                entry,
            ) orelse
                return .{ .err = .take("NotFound", try ctx.ara.print("secret '{s}' not found in workspace '{s}'", .{ entry, req.task.workspace })) };

            try namespace.vars.set(ctx.ara, entry, content);
        }
    } else return .{ .err = .take("InvalidArgument", try ctx.ara.print("invalid call '{s}', expected 'get:<name>[,<name>...]'", .{req.spec})) };

    return .{ .ok = .{
        .namespace = namespace,
    } };
}

pub fn taskSpawn(_: *@This(), _: *plugin.Context, _: Task.Spec) !void {}

pub fn reload(self: *@This(), _: *plugin.Context, config: Config) !proto.Rm(proto.plugin.reload.Res) {
    self.config.write(self.io, &config);
    return .{ .ok = .{} };
}
