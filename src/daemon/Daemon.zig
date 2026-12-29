const std = @import("std");
const domain = @import("../domain/domain.zig");
const paths = @import("../domain/paths.zig");
const proto = @import("../domain/proto.zig");
const spawn = @import("../domain/spawn.zig").spawn;
const Task = @import("../domain/Task.zig");
const Workspace = @import("../domain/Workspace.zig");
const supervisor = @import("../supervisor/supervisor.zig");
const CGroup2 = @import("CGroup2");
const EventFd = @import("EventFd");
const sizes = @import("sizes");
const zoto = @import("zoto");
const Connection = @import("../wire/Connection.zig");
const Crypt = @import("../wire/Crypt.zig");
const DaemonInstall = @import("DaemonInstall.zig");
const handler = @import("handler.zig");
const Server = @import("Server.zig");
const StatsServer = @import("StatsServer.zig");
const ClientManager = @import("ClientManager.zig");
const Compermit = @import("compermit").Compermit;
const World = @import("World.zig");
const PluginManager = @import("PluginManager.zig");
const race = @import("race");

io: std.Io,
gpa: std.mem.Allocator,
config: race.RwLock(DaemonInstall.Config),
install: DaemonInstall,
server: Server,
stats_server: StatsServer,
clients: ClientManager,
plugins: PluginManager,
world: World,
sig_ev: EventFd,
stop_ev: EventFd,
spawn_lock: std.Io.Mutex = .init,

pub const AuthConn = struct {
    write_crypt: Crypt,
    read_crypt: Crypt,
    key: Crypt.Key,
};

pub fn deinit(self: *@This()) void {
    const log = std.log.scoped(.daemon);
    log.debug("stopping plugins", .{});
    self.plugins.deinit(self);
    log.debug("plugins stopped", .{});
    self.sig_ev.deinit();
    self.stop_ev.deinit();
    self.server.deinit(self.io);
    self.stats_server.deinit();
    self.clients.deinit(self.io);
    self.config.deinit(self.io);
    self.* = undefined;
    log.debug("daemon deinit complete", .{});
}

pub fn init(gpa: std.mem.Allocator, io: std.Io, install: DaemonInstall, world: World) !@This() {
    const log = std.log.scoped(.daemon);
    var sig_ev: EventFd = try .init(.{ .signal = .{
        .signals = &.{ .INT, .TERM },
    } });
    errdefer sig_ev.deinit();

    var stop_ev: EventFd = try .init(.{ .manual = .{} });
    errdefer stop_ev.deinit();

    var config_arena: std.heap.ArenaAllocator = .init(gpa);
    defer config_arena.deinit();
    const conf = try DaemonInstall.readConfig(config_arena.allocator(), io);
    if (!domain.log.cli_override)
        domain.log.setLevel(conf.log_level);

    log.info("{any}", .{conf});

    var server = try Server.init(
        io,
        conf.port,
    );
    errdefer server.deinit(io);

    var clients: ClientManager = .init(gpa);
    errdefer clients.deinit(io);
    try clients.reload(io, gpa);

    var stats_server: StatsServer = try .init(gpa, io);
    errdefer stats_server.deinit();
    stats_server.setLimits(conf.scale.max_clients, conf.scale.max_workers);
    stats_server.world = world.id;
    stats_server.stop_ev = .{ .fd = stop_ev.fd, .owned = false };

    const plugins: PluginManager = try .init(gpa, world);

    return .{
        .gpa = gpa,
        .io = io,
        .install = install,

        .config = .init(conf),

        .server = server,
        .stats_server = stats_server,
        .clients = clients,
        .plugins = plugins,
        .world = world,
        .sig_ev = sig_ev,
        .stop_ev = stop_ev,
    };
}

pub fn reload(self: *@This()) !void {
    const log = std.log.scoped(.daemon);
    log.debug("Acquiring configuraiton lock for reload", .{});

    var new_config_arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer new_config_arena.deinit();

    const new_config = try DaemonInstall.readConfig(new_config_arena.allocator(), self.io);

    self.config.write(self.io, &new_config);
    if (!domain.log.cli_override)
        domain.log.setLevel(new_config.log_level);

    //BUG: Apply a rwlock on configuraton too
    self.stats_server.setLimits(new_config.scale.max_clients, new_config.scale.max_workers);

    log.info("reloaded config: {any}", .{self.config});

    try self.clients.reload(self.io, self.gpa);
    try self.plugins.reloadAll(self.io);
}

pub fn runClientServer(self: *@This()) !void {
    const log = std.log.scoped(.client_server);
    const initial_config = self.config.clone(self.io);
    log.info("listening on TCP :{d}", .{initial_config.port});
    defer log.debug("client_server exited", .{});

    var group: std.Io.Group = .init;
    defer group.cancel(self.io);

    var client_permits: std.Io.Semaphore = .{ .permits = initial_config.scale.max_clients };
    var worker_permits: std.Io.Semaphore = .{ .permits = initial_config.scale.max_workers };

    while (true) {
        const res = EventFd.poll(
            2,
            .{
                .{ .fd = self.server.listener.socket.handle, .owned = false },
                self.stop_ev,
            },
            null,
        ) catch |err| {
            log.err("poll error: {any}", .{err});
            try std.Io.sleep(self.io, .fromMilliseconds(100), .awake);
            continue;
        };
        if (res.interrupted)
            continue;
        if (res.isReady(1))
            return;
        if (!res.isReady(0))
            continue;

        const stream: std.Io.net.Stream = self.server.accept(self.io) catch |err| {
            if (err == error.Canceled)
                return;
            log.err("accept error: {any}", .{err});
            try std.Io.sleep(self.io, .fromMilliseconds(100), .awake);
            continue;
        };

        _ = spawn(
            self.io,
            handler.handle,
            .{ self, &worker_permits, stream },
            .{ .group = &group, .permits = &client_permits },
        ) catch |err| {
            stream.close(self.io);
            return err;
        };
    }
}

pub fn runSystemServer(self: *@This()) !void {
    const log = std.log.scoped(.system_server);
    defer log.debug("system_server exited", .{});
    while (true) {
        self.runSystemServerInner() catch |err| {
            if (err == error.Canceled)
                return err
            else {
                if (@errorReturnTrace()) |trace|
                    std.debug.dumpErrorReturnTrace(trace);
                log.err("system server recoverable error: {any}", .{err});
            }
        };
    }
}
fn runSystemServerInner(self: *@This()) !void {
    const log = std.log.scoped(.system_server);
    var group: std.Io.Group = .init;
    defer group.cancel(self.io);

    defer std.Io.Dir.deleteFileAbsolute(self.io, paths.weft_socket) catch {};

    const addr: std.Io.net.UnixAddress = try .init(paths.weft_socket);
    std.Io.Dir.deleteFileAbsolute(self.io, paths.weft_socket) catch |err|
        if (err != error.FileNotFound)
            return err;

    var srv = try addr.listen(self.io, .{});
    defer srv.deinit(self.io);

    const sock_z = try std.posix.toPosixPath(paths.weft_socket);
    if (std.os.linux.errno(std.os.linux.fchmodat(std.os.linux.AT.FDCWD, &sock_z, 0o600)) != .SUCCESS)
        return error.ChmodFailed;

    log.info("listening on socket {s}", .{paths.weft_socket});
    while (true) {
        const res = try EventFd.poll(
            2,
            .{
                .{ .fd = srv.socket.handle, .owned = false },
                self.stop_ev,
            },
            null,
        );
        if (res.interrupted)
            continue;
        if (res.isReady(1))
            return error.Canceled;
        if (!res.isReady(0))
            continue;

        var conn = try srv.accept(self.io);
        self.handleSystemConn(&conn) catch |err| {
            if (err == error.Canceled)
                return err;
            log.warn("system socket error: {any}", .{err});
        };
    }
}

fn handleSystemConn(self: *@This(), conn: *std.Io.net.Stream) !void {
    const log = std.log.scoped(.system_server);
    defer conn.close(self.io);

    const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };
    var cred: Ucred = undefined;
    var cred_len: std.os.linux.socklen_t = @sizeOf(Ucred);
    const cred_rc = std.os.linux.getsockopt(
        conn.socket.handle,
        std.os.linux.SOL.SOCKET,
        std.os.linux.SO.PEERCRED,
        std.mem.asBytes(&cred).ptr,
        &cred_len,
    );
    if (std.os.linux.errno(cred_rc) != .SUCCESS or cred.uid != 0)
        return error.Unauthorized;

    var rbuf: [4 << 10]u8 = undefined;
    var msg_buf: [4 << 10]u8 = undefined;
    var reader = conn.reader(self.io, &rbuf);
    var total: usize = 0;
    while (total < msg_buf.len) {
        const n = reader.interface.readSliceShort(msg_buf[total..]) catch |err| {
            if (err == error.EndOfStream)
                break;
            return err;
        };
        if (n == 0)
            break;
        total += n;
    }
    if (total == 0)
        return error.EmptyRequest;

    var slice: []const u8 = msg_buf[0..total];
    const cmd = try zoto.deserialize(
        null,
        &slice,
        proto.DaemonMsg,
        .{ .header = true },
    );
    log.info("received command: {any}", .{cmd});
    switch (cmd) {
        .reload => self.reload() catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            log.err("failed to reload keys: {any}", .{err});
        },
    }
}

fn recoverActiveTasks(self: *@This()) !void {
    const log = std.log.scoped(.respawn_active);
    var tasks = Task.iterate(self.io) catch |err|
        if (err == error.FileNotFound) return else return err;
    defer tasks.deinit(self.io);

    var spec_arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer spec_arena.deinit();

    while (try tasks.next(self.io)) |task| {
        defer _ = spec_arena.reset(.retain_capacity);
        const alloc = spec_arena.allocator();

        const id = try task.id.toString(alloc);

        const status = task.readStatus(self.gpa, self.io) catch |err| {
            if (err == error.Canceled or err == error.OutOfMemory)
                return err;
            log.warn("removing dead active task '{s}' (status unreadable: {any})", .{ id, err });
            task.deleteActiveLink(self.gpa, self.io);
            continue;
        };

        switch (status) {
            .done, .skipped, .failed, .killed, .not_found => {
                log.info("removing dead active symlink '{s}' (status: {s})", .{ id, @tagName(status) });
                task.deleteActiveLink(self.gpa, self.io);
            },
            .preparing, .running, .serving, .harvesting, .frozen => {
                const running = try task.isActive(self.gpa, self.io);
                if (running)
                    continue;

                const spec = task.readSpec(self.gpa, alloc, self.io) catch |err| {
                    if (err == error.Canceled or err == error.OutOfMemory)
                        return err;
                    log.warn("task '{s}' is inactive and spec unreadable ({any}); removing dead symlink", .{ id, err });
                    task.writeStatus(self.gpa, self.io, .killed) catch |werr|
                        if (werr == error.Canceled)
                            return error.Canceled;
                    task.deleteActiveLink(self.gpa, self.io);
                    continue;
                };
                const world = task.readWorld(self.gpa, self.io) catch |err| {
                    if (err == error.Canceled or err == error.OutOfMemory)
                        return err;
                    log.warn("couldn't read world of task {s}: {any}", .{ id, err });
                    continue;
                };

                if (spec.restartable) {
                    log.info("respawning inactive restartable task {s}", .{id});
                    const config = self.config.clone(self.io);
                    supervisor.spawnSupervisor(
                        self.gpa,
                        self.io,
                        task.id,
                        config.isolate,
                        config.scale.max_nix_downloads,
                        config.retention.keep_nar,
                        .{ .id = world },
                    ) catch |err| {
                        if (err == error.Canceled)
                            return error.Canceled;
                        log.err("failed to respawn task {s}: {any}", .{ id, err });
                    };
                } else {
                    log.info("task {s} is inactive and not restartable; marking killed and removing symlink", .{id});
                    task.writeStatus(self.gpa, self.io, .killed) catch |werr|
                        if (werr == error.Canceled)
                            return error.Canceled;
                    task.deleteActiveLink(self.gpa, self.io);
                }
            },
        }
    }
}

pub fn start(gpa: std.mem.Allocator, io: std.Io) !void {
    try paths.ensureDirs(io);
    if (try World.locate(io, gpa)) |world| {
        var daemon: @This() = try .init(gpa, io, try .init(io), world);
        defer daemon.deinit();
        try daemon.run();
    } else {
        const lock = try World.lock(io);
        defer lock.close(io);

        try World.gc(gpa, io);
        const world = try World.snapshot(gpa, io);

        const path = try world.binary(gpa);
        defer gpa.free(path);

        const log = std.log.scoped(.daemon_start);
        log.info("Spawning `{s} daemon run`", .{path});

        const envp = [_:null]?[*:0]const u8{};
        const rc = if (domain.log.cli_override) blk: {
            const prefix = domain.log.cliPrefix(@fromBackingInt(@as(u2, @truncate(domain.log.log_level.load(.monotonic)))));
            const argv = [_:null]?[*:0]const u8{ path, prefix, "daemon", "run" };
            break :blk std.os.linux.execve(path, &argv, &envp);
        } else blk: {
            const argv = [_:null]?[*:0]const u8{ path, "daemon", "run" };
            break :blk std.os.linux.execve(path, &argv, &envp);
        };

        const errno = std.os.linux.errno(rc);
        if (errno != .SUCCESS) {
            log.err("execve failed with errno: {any}", .{errno});
            return error.DaemonSpawnFailed;
        }
    }
}

pub fn run(self: *@This()) !void {
    const log = std.log.scoped(.daemon);
    _ = std.os.linux.syscall3(.setpriority, 0, 0, 10);
    const cwd: std.Io.Dir = .cwd();
    const pid = std.os.linux.getpid();
    var pid_buf: [16]u8 = undefined;
    const pid_str = std.fmt.bufPrint(&pid_buf, "{d}\n", .{pid}) catch unreachable;
    try cwd.createDirPath(self.io, paths.weft_run);
    try race.writeFileAtomic(self.io, cwd, paths.weft_pid, pid_str, .{ .replace = true });
    defer std.Io.Dir.cwd().deleteFile(self.io, paths.weft_pid) catch {};

    DaemonInstall.setupBin(self.gpa, self.io) catch |err| {
        if (err == error.Canceled)
            return error.Canceled;
        log.warn("could not setup bin dir: {any}", .{err});
    };

    if (self.config.clone(self.io).isolate.cgroups) init_cgroup: {
        var root_cg = CGroup2.initAbsoluteTake("/sys/fs/cgroup");
        for ([_][]const u8{ "+cpu", "+memory", "+io", "+pids" }) |ctrl|
            root_cg.subtreeControlSet(self.gpa, self.io, ctrl) catch |err| {
                if (err == error.FileNotFound)
                    log.err("cgroup v2 is not mounted at /sys/fs/cgroup (missing /sys/fs/cgroup/cgroup.subtree_control); mount cgroup2 or set isolate.cgroups = false in {s}", .{paths.weft_config_file});
                return err;
            };

        var weft_cg = try CGroup2.init(self.gpa, "weft");
        defer weft_cg.deinit(self.gpa);
        weft_cg.create(self.io) catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            log.warn("could not create /sys/fs/cgroup/weft: {any}", .{err});
        };
        for ([_][]const u8{ "+cpu", "+memory", "+io", "+pids" }) |ctrl|
            try weft_cg.subtreeControlSet(self.gpa, self.io, ctrl);
        break :init_cgroup;
    }
    try Workspace.initUidCounter(self.gpa, self.io, self.config.clone(self.io).uid_start);
    try self.plugins.loadAll(self);
    try self.recoverActiveTasks();

    var group: std.Io.Group = .init;
    _ = try spawn(self.io, runClientServer, .{self}, .{ .group = &group });
    _ = try spawn(self.io, StatsServer.run, .{ &self.stats_server, &self.clients }, .{ .group = &group });
    _ = try spawn(self.io, runSystemServer, .{self}, .{ .group = &group });

    log.info("starting on port {d} (pid {d})", .{ self.config.clone(self.io).port, std.os.linux.getpid() });

    while (true)
        if (try self.sig_ev.wait(null))
            if (self.sig_ev.readSignal()) |sig| {
                log.info("received {s}, shutting down", .{@tagName(sig)});
                break;
            };

    log.debug("canceling daemon tasks", .{});
    self.stop_ev.notify(1) catch {};

    const started: std.Io.Timestamp = .now(self.io, .boot);
    group.cancel(self.io);
    var dur_buf: [32]u8 = undefined;
    log.info("stopped in {s}", .{sizes.formatDuration(&dur_buf, started.durationTo(.now(self.io, .boot)).nanoseconds)});
}

pub fn connect(self: *@This(), reader: *std.Io.Reader, writer: *std.Io.Writer) !AuthConn {
    const log = std.log.scoped(.client_server);
    var hello: Crypt.ClientHello = undefined;
    try reader.readSliceAll(std.mem.asBytes(&hello));
    if (!std.mem.eql(u8, &hello.magic, &Crypt.magick))
        return error.InvalidProtocol;

    const client_key: Crypt.Key = hello.client_public;

    if (try self.clients.lock(self.io, .{ .key = client_key }, true)) |_| {
        self.clients.release(self.io);
    } else {
        log.warn("rejecting client: key not authorized", .{});
        var reject_msg: Crypt.ServerChallenge = std.mem.zeroes(Crypt.ServerChallenge);
        reject_msg.status = .unauthorized;
        try writer.writeAll(std.mem.asBytes(&reject_msg));
        try writer.flush();
        return error.ClientUnauthorized;
    }

    var challenge: [32]u8 = undefined;
    try domain.randomSecure(self.io, &challenge);
    const temp_dh = std.crypto.dh.X25519.KeyPair.generate(self.io);
    const out_nonce = try Crypt.Nonce.random(self.io);

    const config = self.config.clone(self.io);

    const challenge_msg: Crypt.ServerChallenge = .{
        .status = .ok,
        .challenge = challenge,
        .server_temp_pub = temp_dh.public_key,
        .server_nonce = out_nonce.toBytes(),
        .queue_size = @max(1, config.scale.queue_size),
        .max_zockets = @max(1, config.scale.max_workers),
    };
    try writer.writeAll(std.mem.asBytes(&challenge_msg));
    try writer.flush();

    var auth: Crypt.ClientAuth = undefined;
    try reader.readSliceAll(std.mem.asBytes(&auth));

    const transcript = Crypt.handshakeTranscript(&hello, &challenge_msg);
    Crypt.Identity.verify(hello.client_public, &transcript, auth.signature) catch
        return error.AuthenticationFailed;

    const shared_secret = try std.crypto.dh.X25519.scalarmult(
        temp_dh.secret_key,
        hello.client_temp_pub,
    );
    const keys = Crypt.deriveKeys(&shared_secret, &transcript);

    var in_nonce_bytes = hello.client_nonce;
    const in_nonce = try Crypt.Nonce.fromBytes(&in_nonce_bytes);

    return .{
        .write_crypt = .init(&keys.s2c, out_nonce),
        .read_crypt = .init(&keys.c2s, in_nonce),
        .key = client_key,
    };
}

pub const Permissions = Compermit(enum(u8) {
    /// access to daemon stats for every workspace and the system
    monitor,
    /// Full access to every workspace
    workspace,
    /// Full access to every system workspace
    workspace_system,
    /// Allow mounting arbitrary host paths via env.mounts
    host_mount,
    /// Allow calling for plugins
    plugin_call,
}, struct {
    pub const monitor = &.{.monitor};
    pub const default = &.{.plugin_call};
}, struct {
    pub const sudo = &.{};
});
