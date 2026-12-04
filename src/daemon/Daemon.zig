const std = @import("std");

const domain = @import("../domain/domain.zig");
const log = @import("../domain/log.zig").log;
const paths = @import("../domain/paths.zig");
const proto = @import("../domain/proto.zig");
const spawn = @import("../domain/spawn.zig").spawn;
const Task = @import("../domain/Task.zig");
const supervisor = @import("../supervisor/supervisor.zig");
const CGroup2 = @import("../util/CGroup2.zig");
const zoto = @import("../util/zoto.zig");
const Connection = @import("../wire/Connection.zig");
const Crypt = @import("../wire/Crypt.zig");
const DaemonInstall = @import("DaemonInstall.zig");
const handler = @import("handler.zig");
const Server = @import("Server.zig");
const StatsServer = @import("StatsServer.zig");

io: std.Io,
gpa: std.mem.Allocator,
config_arena: std.heap.ArenaAllocator,
clients_arena: std.heap.ArenaAllocator,
install: DaemonInstall,
server: Server,
config: DaemonInstall.Config,
stats_server: StatsServer,
clients: DaemonInstall.Clients,
clients_lock: std.Io.Mutex,

pub const AuthConn = struct {
    conn: Connection,
    key: Crypt.Key,
};

pub fn deinit(self: *@This()) void {
    self.server.deinit(self.io);
    self.stats_server.deinit();
    self.clients_arena.deinit();
    self.config_arena.deinit();
}

pub fn init(gpa: std.mem.Allocator, io: std.Io, install: DaemonInstall) !@This() {
    var config_arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer config_arena.deinit();
    const config = try DaemonInstall.read_config(config_arena.allocator(), io);

    log(.daemon, .info, "{any}", .{config});

    var server = try Server.init(
        io,
        config.port,
    );
    errdefer server.deinit(io);

    var clients_arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer clients_arena.deinit();
    const clients = try DaemonInstall.read_clients_leaky(clients_arena.allocator(), io);

    return .{
        .gpa = gpa,
        .config_arena = config_arena,
        .clients_arena = clients_arena,
        .io = io,
        .install = install,
        .config = config,
        .server = server,
        .stats_server = try .init(gpa, io),
        .clients = clients,
        .clients_lock = .init,
    };
}

pub fn is_authorized(self: *@This(), key: Crypt.Key) bool {
    const now = std.Io.Clock.now(.real, self.io);
    self.clients_lock.lockUncancelable(self.io);
    defer self.clients_lock.unlock(self.io);
    return self.clients.find_by_key(key, now) != null;
}

pub fn can_daemon(self: *@This(), key: Crypt.Key, comptime perm: @EnumLiteral()) bool {
    const now = std.Io.Clock.now(.real, self.io);
    self.clients_lock.lockUncancelable(self.io);
    defer self.clients_lock.unlock(self.io);
    const client = self.clients.find_by_key(key, now) orelse return false;
    return client.daemon.has_literal(.sudo) or client.daemon.has_literal(perm);
}

pub fn workspace_perms(self: *@This(), key: Crypt.Key, workspace: []const u8) DaemonInstall.WorkspacePermissions {
    const now = std.Io.Clock.now(.real, self.io);
    self.clients_lock.lockUncancelable(self.io);
    defer self.clients_lock.unlock(self.io);
    const client = self.clients.find_by_key(key, now) orelse return .none;
    return client.perms_for(workspace);
}

pub fn can_workspace(self: *@This(), key: Crypt.Key, workspace: []const u8, comptime perm: @EnumLiteral()) bool {
    return self.workspace_perms(key, workspace).has_literal(perm);
}

pub fn can_create_workspace(self: *@This(), key: Crypt.Key, workspace: []const u8) bool {
    const now = std.Io.Clock.now(.real, self.io);
    self.clients_lock.lockUncancelable(self.io);
    defer self.clients_lock.unlock(self.io);
    const client = self.clients.find_by_key(key, now) orelse return false;
    return if (client.daemon.has_literal(.sudo))
        true
    else perms: {
        const ws_perms = client.perms_for(workspace);
        break :perms !ws_perms.is_none() and
            (client.daemon.has_literal(.workspace_create) or ws_perms.has_literal(.workspace_create));
    };
}

pub fn ensure_workspace_write(
    self: *@This(),
    key: Crypt.Key,
    workspace: []const u8,
    comptime perm: @EnumLiteral(),
) !void {
    if (!domain.is_valid_name(workspace, true))
        return error.InvalidName;
    if (!self.can_workspace(key, workspace, perm))
        return error.Unauthorized;

    var ws_buf: [128]u8 = undefined;
    const ws_dir = std.fmt.bufPrint(&ws_buf, paths.workspace, .{workspace}) catch return error.NameTooLong;
    const exists = if (std.Io.Dir.cwd().access(self.io, ws_dir, .{})) |_|
        true
    else |_|
        false;
    if (!exists and !self.can_create_workspace(key, workspace))
        return error.Unauthorized;
}

pub fn reload(self: *@This()) !void {
    var new_clients_arena: std.heap.ArenaAllocator = .init(self.gpa);
    errdefer new_clients_arena.deinit();
    const new_clients = try DaemonInstall.read_clients_leaky(new_clients_arena.allocator(), self.io);

    var new_config_arena: std.heap.ArenaAllocator = .init(self.gpa);
    errdefer new_config_arena.deinit();
    const new_config = try DaemonInstall.read_config(new_config_arena.allocator(), self.io);

    var old_clients_arena: std.heap.ArenaAllocator = undefined;
    var old_config_arena: std.heap.ArenaAllocator = undefined;
    {
        self.clients_lock.lockUncancelable(self.io);
        defer self.clients_lock.unlock(self.io);

        old_clients_arena = self.clients_arena;
        old_config_arena = self.config_arena;

        self.clients_arena = new_clients_arena;
        self.clients = new_clients;
        self.config_arena = new_config_arena;
        self.config = new_config;
    }
    old_clients_arena.deinit();
    old_config_arena.deinit();

    log(.daemon_keys, .info, "Daemon reloaded ({d} clients)", .{self.clients.items.len});
    log(.daemon, .info, "{any}", .{self.config});
}

pub fn run_client_server(self: *@This()) !void {
    log(.client_server, .info, "listening on TCP :{d}", .{self.config.port});

    var group: std.Io.Group = .init;
    defer group.cancel(self.io);

    var permits: std.Io.Semaphore = .{ .permits = self.config.scale.max_workers };

    while (true) {
        try permits.wait(self.io);

        const stream: std.Io.net.Stream = req: while (true)
            break :req self.server.accept(self.io) catch |err| {
                if (err == error.Canceled)
                    return;
                log(.client_server, .err, "accept error: {any}", .{err});
                try std.Io.sleep(self.io, .fromMilliseconds(100), .awake);
                continue :req;
            };

        _ = try spawn(self.io, &group, handler.handle, .{ self, &permits, stream });
    }
}

pub fn run_system_server(self: *@This()) !void {
    while (true) {
        self._run_system_server() catch |err| {
            if (err == error.Canceled)
                return err
            else {
                if (@errorReturnTrace()) |trace|
                    std.debug.dumpErrorReturnTrace(trace);
                log(.system_server, .err, "system server recoverable error: {any}", .{err});
            }
        };
    }
}
pub fn _run_system_server(self: *@This()) !void {
    var group: std.Io.Group = .init;
    defer group.cancel(self.io);

    defer std.Io.Dir.deleteFileAbsolute(self.io, paths.weft_socket) catch {};

    const addr: std.Io.net.UnixAddress = try .init(paths.weft_socket);
    std.Io.Dir.deleteFileAbsolute(self.io, paths.weft_socket) catch |err|
        if (err != error.FileNotFound)
            return err;

    var srv = try addr.listen(self.io, .{});
    defer srv.deinit(self.io);

    var buff: [4 << 10]u8 = undefined;

    var conn: std.Io.net.Stream = undefined;
    var reader: std.Io.net.Stream.Reader = undefined;

    const Run = union(enum) {
        accept,
        read_cmd,
        done,
        invalid_request: []const u8,
    };
    log(.system_server, .info, "listening on socket {s}", .{paths.weft_socket});
    var req_arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer req_arena.deinit();
    run: switch (@as(Run, .accept)) {
        .accept => {
            conn = try srv.accept(self.io);
            reader = conn.reader(self.io, &buff);
            continue :run .read_cmd;
        },
        .read_cmd => {
            reader.interface.readSliceAll(&buff) catch |err| {
                if (err != error.EndOfStream)
                    return err;
            };
            var slice: []const u8 = &buff;
            const cmd = try zoto.deserialize(
                null,
                &slice,
                proto.DaemonMsg,
                .{ .header = true },
            );
            log(.system_server, .info, "received command: {any}", .{cmd});
            switch (cmd) {
                .reload => {
                    self.reload() catch |err|
                        log(.system_server, .err, "failed to reload keys: {any}", .{err});
                    continue :run .done;
                },
            }
        },
        .invalid_request => |msg| {
            log(.system_server, .err, "invalid request: {s}", .{msg});
            conn.close(self.io);
        },
        .done => {
            conn.close(self.io);
            _ = req_arena.reset(.free_all);
            continue :run .accept;
        },
    }
}

fn handle_signal(sig: std.posix.SIG) callconv(.c) void {
    log(.handle_signal, .info, "received {s}, shutting down", .{@tagName(sig)});

    std.process.exit(0);
}

fn recover_active_tasks(self: *@This()) !void {
    var active_dir = std.Io.Dir.cwd().openDir(self.io, paths.weft_active, .{ .iterate = true }) catch |err| {
        log(.respawn_active, .warn, "could not open {s}: {any}", .{ paths.weft_active, err });
        return err;
    };
    defer active_dir.close(self.io);

    var spec_arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer spec_arena.deinit();

    var iter = active_dir.iterate();
    while (try iter.next(self.io)) |entry| {
        defer _ = spec_arena.reset(.retain_capacity);

        var link_buf: [std.posix.PATH_MAX]u8 = undefined;
        const link_len = active_dir.readLink(self.io, entry.name, &link_buf) catch continue;

        const tid = Task.Id.from_task_dir(link_buf[0..link_len]) orelse {
            log(.respawn_active, .warn, "removing unparseable active symlink '{s}'", .{entry.name});
            active_dir.deleteFile(self.io, entry.name) catch {};
            continue;
        };

        const task: Task = .{ .id = tid };
        const status = task.read_status(self.gpa, self.io) catch |err| {
            log(.respawn_active, .warn, "removing dead active symlink '{s}' (status unreadable: {any})", .{ entry.name, err });
            active_dir.deleteFile(self.io, entry.name) catch {};
            continue;
        };

        switch (status) {
            .done, .skipped, .failed, .killed, .not_found => {
                log(.respawn_active, .info, "removing dead active symlink '{s}' (status: {s})", .{ entry.name, @tagName(status) });
                active_dir.deleteFile(self.io, entry.name) catch {};
            },
            .preparing, .running, .harvesting, .frozen => {
                const running = task.is_active(self.gpa, self.io) catch false;
                if (running)
                    continue;

                const spec = task.read_spec(self.gpa, spec_arena.allocator(), self.io) catch |err| {
                    log(.respawn_active, .warn, "task '{s}' is inactive and spec unreadable ({any}); removing dead symlink", .{ entry.name, err });
                    task.write_status(self.gpa, self.io, .killed) catch {};
                    active_dir.deleteFile(self.io, entry.name) catch {};
                    continue;
                };

                if (spec.restartable) {
                    log(.respawn_active, .info, "respawning inactive restartable task {s}/{s}/{d}", .{ tid.workspace, tid.pipeline, tid.deployment });
                    supervisor.spawn_supervisor(
                        self.gpa,
                        self.io,
                        task.id,
                        self.config.isolate,
                    ) catch |err|
                        log(.respawn_active, .err, "failed to respawn task {s}/{s}/{d}: {any}", .{ tid.workspace, tid.pipeline, tid.deployment, err });
                } else {
                    log(.respawn_active, .info, "task {s}/{s}/{d} is inactive and not restartable; marking killed and removing symlink", .{ tid.workspace, tid.pipeline, tid.deployment });
                    task.write_status(self.gpa, self.io, .killed) catch {};
                    active_dir.deleteFile(self.io, entry.name) catch {};
                }
            },
        }
    }
}

pub fn run(self: *@This()) !void {
    _ = std.os.linux.syscall3(.setpriority, 0, 0, 10);
    const cwd: std.Io.Dir = .cwd();
    const pid = std.os.linux.getpid();
    var pid_buf: [16]u8 = undefined;
    const pid_str = std.fmt.bufPrint(&pid_buf, "{d}\n", .{pid}) catch unreachable;
    try cwd.createDirPath(self.io, paths.weft_run);
    try domain.write_file_atomic(self.io, cwd, paths.weft_pid, pid_str, .{ .replace = true });
    defer std.Io.Dir.cwd().deleteFile(self.io, paths.weft_pid) catch {};

    try paths.ensure_dirs(self.io);
    DaemonInstall.setup_bin(self.gpa, self.io) catch |err|
        log(.daemon, .warn, "could not setup bin dir: {any}", .{err});

    if (self.config.isolate.cgroups) init_cgroup: {
        var root_cg = CGroup2.init_absolute_take("/sys/fs/cgroup");
        for ([_][]const u8{ "+cpu", "+memory", "+io", "+pids" }) |ctrl|
            try root_cg.subtree_control_set(self.gpa, self.io, ctrl);

        var weft_cg = CGroup2.init(self.gpa, "weft") catch break :init_cgroup;
        defer weft_cg.deinit(self.gpa);
        weft_cg.create(self.io) catch |err|
            log(.daemon, .warn, "could not create /sys/fs/cgroup/weft: {any}", .{err});
        for ([_][]const u8{ "+cpu", "+memory", "+io", "+pids" }) |ctrl|
            try weft_cg.subtree_control_set(self.gpa, self.io, ctrl);
    }
    try self.recover_active_tasks();

    var group: std.Io.Group = .init;

    _ = try spawn(self.io, &group, run_client_server, .{self});
    _ = try spawn(self.io, &group, StatsServer.run, .{&self.stats_server});
    _ = try spawn(self.io, &group, run_system_server, .{self});

    log(.daemon, .info, "starting on port {d} (pid {d})", .{ self.config.port, std.os.linux.getpid() });
    defer log(.daemon, .info, "stopped", .{});

    try group.await(self.io);
}

pub fn connect(self: *@This(), reader: *std.Io.Reader, writer: *std.Io.Writer) !AuthConn {
    var hello: Crypt.ClientHello = undefined;
    try reader.readSliceAll(std.mem.asBytes(&hello));
    if (!std.mem.eql(u8, &hello.magic, &Crypt.magick))
        return error.InvalidProtocol;

    const client_key: Crypt.Key = .{ .bytes = hello.client_public };
    if (!self.is_authorized(client_key)) {
        log(.client_server, .warn, "rejecting client: key not authorized", .{});
        var reject_msg: Crypt.ServerChallenge = .{
            .status = .unauthorized,
            .challenge = undefined,
            .server_nonce = undefined,
            .server_temp_pub = undefined,
        };
        try writer.writeAll(std.mem.asBytes(&reject_msg));
        try writer.flush();
        return error.ClientUnauthorized;
    }

    var challenge: [32]u8 = undefined;
    try self.io.randomSecure(&challenge);
    const temp_dh = std.crypto.dh.X25519.KeyPair.generate(self.io);
    const out_nonce = try Crypt.Nonce.random(self.io);

    const challenge_msg: Crypt.ServerChallenge = .{
        .status = .ok,
        .challenge = challenge,
        .server_temp_pub = temp_dh.public_key,
        .server_nonce = out_nonce.to_bytes(),
    };
    try writer.writeAll(std.mem.asBytes(&challenge_msg));
    try writer.flush();

    var auth: Crypt.ClientAuth = undefined;
    try reader.readSliceAll(std.mem.asBytes(&auth));

    const sign_data = Crypt.make_sign_data(&challenge, &temp_dh.public_key);
    Crypt.Identity.verify(hello.client_public, &sign_data, auth.signature) catch
        return error.AuthenticationFailed;

    const shared_secret = try std.crypto.dh.X25519.scalarmult(
        temp_dh.secret_key,
        hello.client_temp_pub,
    );

    var in_nonce_bytes = hello.client_nonce;
    const in_nonce = try Crypt.Nonce.from_bytes(&in_nonce_bytes);

    return .{
        .conn = .{
            .reader = reader,
            .writer = writer,
            .write_crypt = .init(&shared_secret, out_nonce),
            .read_crypt = .init(&shared_secret, in_nonce),
        },
        .key = client_key,
    };
}
