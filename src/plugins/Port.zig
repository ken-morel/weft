const std = @import("std");
const domain = @import("../domain/domain.zig");
const paths = @import("../domain/paths.zig");
const proto = @import("../domain/proto.zig");
const spawn = @import("../domain/spawn.zig").spawn;
const Task = @import("../domain/Task.zig");
const plugin = @import("../plugin.zig");
const zoton = @import("zoton");

const log = std.log.scoped(.plugin_port);

pub const Argz = union(enum) {
    pub const doc = "Workspace-scoped port allocation, discovery, and zero-downtime TCP proxying";
    pub const doc_run = "Run the plugin process over stdin/stdout (invoked by the daemon)";
    pub const doc_install = "Install the plugin launcher under /var/lib/weft/plugin/ (requires root)";
    pub const doc_state = "Display saved port allocations, bindings, and proxies from the state directory";

    run: struct {
        pub const doc = "Run the plugin process over stdin/stdout (invoked by the daemon)";
    },
    install: struct {
        pub const doc = "Install the plugin launcher under /var/lib/weft/plugin/ (requires root)";
    },
    state: struct {
        pub const doc = "Display saved port allocations, bindings, and proxies from the state directory";
    },
};

pub const manifest: plugin.Manifest = .{
    .ports = 16,
    .queue_size = 4,
};

const plugin_dir = std.fmt.comptimePrint(paths.plugin, .{"builtin.port"});
const state_dir = plugin_dir ++ "state/";
const lock_path = state_dir ++ ".lock";
const allocations_dir = state_dir ++ "allocations/";
const bindings_dir = state_dir ++ "bindings/";
const proxies_dir = state_dir ++ "proxies/";

const grace_period_s: i64 = 30;

const Allocation = struct {
    port: u16,
    task: Task.Id,
    created_at: i64,
};

const Binding = struct {
    workspace: []const u8,
    name: []const u8,
    port: u16,
    task: Task.Id,
    created_at: i64,
};

const Proxy = struct {
    listen_port: u16,
    host: []const u8,
    active_port: u16,
    active_task: Task.Id,
    created_at: i64,
};

const StateSnapshot = struct {
    allocations: []const Allocation,
    bindings: []const Binding,
    proxies: []const Proxy,
};

const LiveProxy = struct {
    listen_port: u16,
    host: []const u8,
    active_port: std.atomic.Value(u16),
    server: std.Io.net.Server,
};

gpa: std.mem.Allocator,
io: std.Io,
proxies_lock: std.Io.Mutex = .init,
proxies: std.ArrayList(*LiveProxy) = .empty,

pub fn handleCmd(gpa: std.mem.Allocator, io: std.Io, _: @FieldType(Argz, "state")) !void {
    var stdout: std.Io.File = .stdout();
    var write_buf: [4 << 10]u8 = undefined;
    var writer = stdout.writer(io, &write_buf);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    std.Io.Dir.cwd().access(io, state_dir, .{}) catch |err|
        if (err == error.FileNotFound) {
            try writer.interface.print("No state directory at {s}\n", .{state_dir});
            return try writer.interface.flush();
        } else return err;

    const lock_file = try Store.lock(io);
    defer lock_file.close(io);

    const snapshot = try Store.readSnapshotLeaky(arena.allocator(), io);
    try zoton.serialize(&writer.interface, StateSnapshot, snapshot);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
}

pub fn init(gpa: std.mem.Allocator, io: std.Io) !@This() {
    var self: @This() = .{
        .gpa = gpa,
        .io = io,
    };
    errdefer self.deinit();

    const lock_file = try Store.lock(io);
    defer lock_file.close(io);

    Store.reapAllocations(gpa, io);
    Store.reapBindings(gpa, io);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const snapshot = try Store.readSnapshotLeaky(arena.allocator(), io);

    for (snapshot.proxies) |p| {
        const active_dead = isTaskDead(gpa, io, p.active_task, p.created_at);
        var rec = p;

        // Find the newest live allocation for the same (workspace, pipeline)
        // so mid-rollout restarts either promote or resume watching.
        var newest_alloc: ?Allocation = null;
        for (snapshot.allocations) |a| {
            if (!sameOwner(a.task, p.active_task) or isTaskDead(gpa, io, a.task, a.created_at))
                continue;
            if (newest_alloc == null or a.task.deployment.gt(newest_alloc.?.task.deployment))
                newest_alloc = a;
        }

        if (active_dead) {
            if (newest_alloc) |na| {
                rec.active_port = na.port;
                rec.active_task = na.task;
                rec.created_at = na.created_at;
                Store.writeProxy(io, rec) catch |err|
                    log.err("failed to promote proxy {s}:{d}: {any}", .{ rec.host, rec.listen_port, err });
                log.info("promoted proxy {s}:{d} -> 127.0.0.1:{d} ({f})", .{ rec.host, rec.listen_port, rec.active_port, rec.active_task });
            } else {
                log.info("reaped dead proxy {s}:{d} ({f})", .{ p.host, p.listen_port, p.active_task });
                Store.deleteProxy(io, p.listen_port);
                continue;
            }
        }

        const live = self.ensureLiveProxy(rec.listen_port, rec.host, rec.active_port) catch |err| {
            log.err("failed to restore proxy {s}:{d}: {any}", .{ rec.host, rec.listen_port, err });
            continue;
        };
        log.info("restored proxy {s}:{d} -> 127.0.0.1:{d} ({f})", .{ rec.host, rec.listen_port, rec.active_port, rec.active_task });

        if (!active_dead) if (newest_alloc) |na| {
            if (na.task.deployment.gt(rec.active_task.deployment)) {
                const watched = try na.task.dupe(gpa);
                errdefer watched.freeDuped(gpa);
                log.info("resuming proxy swap watcher {s}:{d} for {f} (backend {d})", .{ rec.host, rec.listen_port, na.task, na.port });
                _ = try spawn(io, watchSwap, .{ gpa, io, live, watched, na.port, na.created_at }, .{});
            }
        };
    }

    log.info("initialized from {s}: {d} allocation(s), {d} binding(s), {d} live proxy(ies)", .{
        state_dir, snapshot.allocations.len, snapshot.bindings.len, self.proxies.items.len,
    });
    return self;
}

pub fn deinit(self: *@This()) void {
    const gpa = self.gpa;
    for (self.proxies.items) |proxy| {
        proxy.server.deinit(self.io);
        gpa.free(proxy.host);
        gpa.destroy(proxy);
    }
    self.proxies.deinit(gpa);
    self.* = undefined;
}

pub fn handle_plugin_call(
    self: *@This(),
    ctx: *plugin.Context,
    call: proto.plugin.call.Req,
) proto.plugin.call.Error!proto.plugin.call.Res {
    const io = self.io;
    const lock_file = Store.lock(io) catch |err| {
        log.err("failed to acquire state lock: {any}", .{err});
        return error.PluginError;
    };
    defer lock_file.close(io);

    Store.reapAllocations(self.gpa, io);
    Store.reapBindings(self.gpa, io);

    const port = try self.dispatchCall(ctx.ara, io, call);
    return portResLeaky(ctx.ara, port) catch |err| {
        log.err("failed to build port response: {any}", .{err});
        return error.PluginError;
    };
}

fn dispatchCall(
    self: *@This(),
    ara: std.mem.Allocator,
    io: std.Io,
    call: proto.plugin.call.Req,
) proto.plugin.call.Error!u16 {
    if (std.mem.eql(u8, call.spec, "alloc")) {
        return Store.allocPort(io, call.task) catch |err| {
            log.err("alloc failed for {f}: {any}", .{ call.task, err });
            return error.PluginError;
        };
    } else if (std.mem.startsWith(u8, call.spec, "bind:")) {
        const name = call.spec["bind:".len..];
        if (!domain.isValidName(name, false))
            return error.PluginInvalidArgument;
        return Store.bindPort(self.gpa, io, call.task, name) catch |err| {
            log.err("bind '{s}' failed for {f}: {any}", .{ name, call.task, err });
            return error.PluginError;
        };
    } else if (std.mem.startsWith(u8, call.spec, "get:")) {
        const name = call.spec["get:".len..];
        if (!domain.isValidName(name, false))
            return error.PluginInvalidArgument;
        return Store.getBinding(self.gpa, io, call.task.workspace, name) orelse {
            log.debug("binding {s}:{s} not found", .{ call.task.workspace, name });
            return error.PluginInvalidArgument;
        };
    } else if (std.mem.startsWith(u8, call.spec, "proxy:")) {
        const listen_port = std.fmt.parseInt(u16, call.spec["proxy:".len..], 10) catch
            return error.PluginInvalidArgument;
        if (listen_port == 0)
            return error.PluginInvalidArgument;
        const host = call.namespace.vars.get("host") orelse "127.0.0.1";
        return self.setupProxy(ara, io, call.task, host, listen_port) catch |err| {
            log.err("proxy {s}:{d} failed for {f}: {any}", .{ host, listen_port, call.task, err });
            return error.PluginError;
        };
    } else {
        log.debug("unknown call spec '{s}'", .{call.spec});
        return error.PluginInvalidArgument;
    }
}

fn portResLeaky(ara: std.mem.Allocator, port: u16) !proto.plugin.call.Res {
    var vars: zoton.Map([]const u8) = .empty;
    try vars.set(ara, "port", try ara.print("{d}", .{port}));
    return .{ .namespace = .{ .vars = vars } };
}

fn sameOwner(a: Task.Id, b: Task.Id) bool {
    return std.mem.eql(u8, a.workspace, b.workspace) and std.mem.eql(u8, a.pipeline, b.pipeline);
}

fn nowSeconds(io: std.Io) i64 {
    return std.Io.Clock.now(.real, io).toSeconds();
}

fn isTaskDead(gpa: std.mem.Allocator, io: std.Io, id: Task.Id, created_at: i64) bool {
    const task: Task = .{ .id = id };
    if (task.readStatus(gpa, io)) |status|
        return switch (status) {
            .done, .failed, .killed, .skipped => true,
            .preparing, .running, .serving, .harvesting, .frozen, .not_found => false,
        }
    else |_| {
        const now = nowSeconds(io);
        if (now >= created_at and now - created_at < grace_period_s)
            return false;
        return !(task.isActive(gpa, io) catch false);
    }
}

fn ensureLiveProxy(self: *@This(), listen_port: u16, host: []const u8, active_port: u16) !*LiveProxy {
    try self.proxies_lock.lock(self.io);
    defer self.proxies_lock.unlock(self.io);

    for (self.proxies.items) |proxy| {
        if (proxy.listen_port != listen_port)
            continue;
        if (!std.mem.eql(u8, proxy.host, host)) {
            const addr = try std.Io.net.IpAddress.parse(host, listen_port);
            proxy.server.deinit(self.io);
            proxy.server = try addr.listen(self.io, .{ .reuse_address = true });
            const owned_host = try self.gpa.dupe(u8, host);
            self.gpa.free(proxy.host);
            proxy.host = owned_host;
            _ = try spawn(self.io, acceptLoop, .{ self.io, proxy }, .{});
        }
        proxy.active_port.store(active_port, .release);
        return proxy;
    }

    const addr = try std.Io.net.IpAddress.parse(host, listen_port);
    var srv = try addr.listen(self.io, .{ .reuse_address = true });
    errdefer srv.deinit(self.io);

    const owned_host = try self.gpa.dupe(u8, host);
    errdefer self.gpa.free(owned_host);

    const proxy = try self.gpa.create(LiveProxy);
    errdefer self.gpa.destroy(proxy);
    proxy.* = .{
        .listen_port = listen_port,
        .host = owned_host,
        .active_port = .init(active_port),
        .server = srv,
    };

    try self.proxies.append(self.gpa, proxy);
    _ = try spawn(self.io, acceptLoop, .{ self.io, proxy }, .{});
    return proxy;
}

fn setupProxy(
    self: *@This(),
    ara: std.mem.Allocator,
    io: std.Io,
    task_id: Task.Id,
    host: []const u8,
    listen_port: u16,
) !u16 {
    const now = nowSeconds(io);

    if (Store.readProxyLeaky(ara, io, listen_port)) |existing| {
        const same = sameOwner(existing.active_task, task_id);
        const old_dead = isTaskDead(self.gpa, io, existing.active_task, existing.created_at);

        if (!same and !old_dead)
            return error.PortInUseByOther;

        // Reuse existing backend allocation when the exact same task re-calls proxy.
        if (!old_dead and existing.active_task.eql(task_id) and std.mem.eql(u8, existing.host, host)) {
            Store.writeAllocation(io, .{ .port = existing.active_port, .task = task_id, .created_at = existing.created_at }) catch {};
            _ = try self.ensureLiveProxy(listen_port, host, existing.active_port);
            return existing.active_port;
        }

        const backend_port = try Store.allocPort(io, task_id);

        if (old_dead or existing.active_task.deployment.eql(task_id.deployment)) {
            _ = try self.ensureLiveProxy(listen_port, host, backend_port);
            try Store.writeProxy(io, .{
                .listen_port = listen_port,
                .host = host,
                .active_port = backend_port,
                .active_task = task_id,
                .created_at = now,
            });
            log.info("proxy {s}:{d} switched immediately -> 127.0.0.1:{d} ({f})", .{ host, listen_port, backend_port, task_id });
        } else {
            const live = try self.ensureLiveProxy(listen_port, existing.host, existing.active_port);
            const watched = try task_id.dupe(self.gpa);
            errdefer watched.freeDuped(self.gpa);
            log.info("proxy {s}:{d} watching {f} (backend {d}) for swap", .{ existing.host, listen_port, task_id, backend_port });
            _ = try spawn(io, watchSwap, .{ self.gpa, io, live, watched, backend_port, now }, .{});
        }
        return backend_port;
    }

    const backend_port = try Store.allocPort(io, task_id);
    _ = try self.ensureLiveProxy(listen_port, host, backend_port);
    try Store.writeProxy(io, .{
        .listen_port = listen_port,
        .host = host,
        .active_port = backend_port,
        .active_task = task_id,
        .created_at = now,
    });
    log.info("proxy listening on {s}:{d} -> 127.0.0.1:{d} ({f})", .{ host, listen_port, backend_port, task_id });
    return backend_port;
}

fn commitProxySwap(
    gpa: std.mem.Allocator,
    io: std.Io,
    proxy: *LiveProxy,
    new_task_id: Task.Id,
    new_port: u16,
    created_at: i64,
    reason: []const u8,
) !void {
    const lock_file = try Store.lock(io);
    defer lock_file.close(io);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const current = Store.readProxyLeaky(arena.allocator(), io, proxy.listen_port) orelse return;
    if (!sameOwner(current.active_task, new_task_id) or current.active_task.deployment.gt(new_task_id.deployment))
        return;

    try Store.writeProxy(io, .{
        .listen_port = proxy.listen_port,
        .host = current.host,
        .active_port = new_port,
        .active_task = new_task_id,
        .created_at = created_at,
    });
    proxy.active_port.store(new_port, .release);
    log.info("proxy {s}:{d} swapped ({s}) -> 127.0.0.1:{d} ({f})", .{ current.host, proxy.listen_port, reason, new_port, new_task_id });
}

fn watchSwap(
    gpa: std.mem.Allocator,
    io: std.Io,
    proxy: *LiveProxy,
    new_task_id: Task.Id,
    new_port: u16,
    created_at: i64,
) !void {
    defer new_task_id.freeDuped(gpa);
    const new_task: Task = .{ .id = new_task_id };

    while (true) {
        if (new_task.readStatus(gpa, io)) |status| switch (status) {
            .serving => {
                try commitProxySwap(gpa, io, proxy, new_task_id, new_port, created_at, "serving");
                return;
            },
            .done, .failed, .killed, .skipped => {
                log.info("proxy :{d} canceled swap for {f} (status {s})", .{ proxy.listen_port, new_task_id, @tagName(status) });
                return;
            },
            .preparing, .running, .harvesting, .frozen, .not_found => {},
        } else |_| {
            const now = nowSeconds(io);
            if (now >= created_at and now - created_at > grace_period_s and !(new_task.isActive(gpa, io) catch false))
                return;
        }

        const old_dead = blk: {
            const lock_file = Store.lock(io) catch break :blk false;
            defer lock_file.close(io);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const current = Store.readProxyLeaky(arena.allocator(), io, proxy.listen_port) orelse return;
            if (current.active_task.deployment.gt(new_task_id.deployment))
                return;
            break :blk isTaskDead(gpa, io, current.active_task, current.created_at);
        };
        if (old_dead) {
            try commitProxySwap(gpa, io, proxy, new_task_id, new_port, created_at, "old task exited");
            return;
        }

        try io.sleep(.fromMilliseconds(100), .awake);
    }
}

fn acceptLoop(io: std.Io, proxy: *LiveProxy) !void {
    while (true) {
        const client = proxy.server.accept(io) catch |err|
            if (err == error.Canceled)
                return
            else
                continue;
        const target_port = proxy.active_port.load(.acquire);
        _ = spawn(io, forwardConn, .{ io, client, target_port }, .{}) catch {
            client.close(io);
        };
    }
}

fn pipeHalf(io: std.Io, src: std.Io.net.Stream, dst: std.Io.net.Stream) !void {
    defer dst.shutdown(io, .send) catch {};
    var rbuf: [8 << 10]u8 = undefined;
    var wbuf: [8 << 10]u8 = undefined;
    var reader = src.reader(io, &rbuf);
    var writer = dst.writer(io, &wbuf);
    while (true) {
        const data = reader.interface.peekGreedy(1) catch |err|
            if (err == error.EndOfStream) return else return err;
        try writer.interface.writeAll(data);
        try writer.interface.flush();
        reader.interface.toss(data.len);
    }
}

fn forwardConn(io: std.Io, client: std.Io.net.Stream, target_port: u16) !void {
    defer client.close(io);
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", target_port);
    const upstream = addr.connect(io, .{ .mode = .stream }) catch return;
    defer upstream.close(io);

    var group: std.Io.Group = .init;
    defer group.cancel(io);
    _ = try spawn(io, pipeHalf, .{ io, client, upstream }, .{ .group = &group });
    _ = try spawn(io, pipeHalf, .{ io, upstream, client }, .{ .group = &group });
    try group.await(io);
}

/// Filesystem-backed state store under `/var/lib/weft/plugin/builtin.port/state/`.
/// Every read/write must be guarded by `Store.lock(io)`.
const Store = struct {
    fn lock(io: std.Io) !std.Io.File {
        const cwd: std.Io.Dir = .cwd();
        try cwd.createDirPath(io, state_dir);
        return try cwd.createFile(io, lock_path, .{ .lock = .exclusive });
    }

    fn writeZoton(io: std.Io, path: []const u8, comptime T: type, val: T) !void {
        const cwd: std.Io.Dir = .cwd();
        if (std.fs.path.dirname(path)) |parent|
            try cwd.createDirPath(io, parent);
        var buf: [4 << 10]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try zoton.serialize(&writer, T, val);
        try writer.writeByte('\n');
        try domain.writeFileAtomic(io, cwd, path, writer.buffered(), .{ .replace = true });
    }

    fn readZotonLeaky(ara: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, comptime T: type) !T {
        const content = try dir.readFileAllocOptions(io, path, ara, .unlimited, .of(u8), 0);
        return try zoton.deserializeLeaky(ara, ara, content, T);
    }

    fn isPortAllocated(io: std.Io, port: u16) bool {
        var buf: [128]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}{d}", .{ allocations_dir, port }) catch unreachable;
        std.Io.Dir.cwd().access(io, path, .{}) catch return false;
        return true;
    }

    fn writeAllocation(io: std.Io, rec: Allocation) !void {
        var buf: [128]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}{d}", .{ allocations_dir, rec.port }) catch unreachable;
        try writeZoton(io, path, Allocation, rec);
    }

    fn writeBinding(io: std.Io, rec: Binding) !void {
        var buf: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}{s}/{s}", .{ bindings_dir, rec.workspace, rec.name });
        try writeZoton(io, path, Binding, rec);
    }

    fn writeProxy(io: std.Io, rec: Proxy) !void {
        var buf: [128]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}{d}", .{ proxies_dir, rec.listen_port }) catch unreachable;
        try writeZoton(io, path, Proxy, rec);
    }

    fn deleteProxy(io: std.Io, listen_port: u16) void {
        var buf: [128]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}{d}", .{ proxies_dir, listen_port }) catch unreachable;
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
    }

    fn readProxyLeaky(ara: std.mem.Allocator, io: std.Io, listen_port: u16) ?Proxy {
        var buf: [128]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}{d}", .{ proxies_dir, listen_port }) catch unreachable;
        return readZotonLeaky(ara, io, .cwd(), path, Proxy) catch null;
    }

    fn pickFreePort(io: std.Io) !u16 {
        var attempt: u8 = 0;
        while (attempt < 64) : (attempt += 1) {
            const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
            var srv = try addr.listen(io, .{ .reuse_address = true });
            const port = srv.socket.address.getPort();
            srv.deinit(io);
            if (port != 0 and !isPortAllocated(io, port))
                return port;
        }
        return error.NoFreePort;
    }

    fn allocPort(io: std.Io, task_id: Task.Id) !u16 {
        const port = try pickFreePort(io);
        try writeAllocation(io, .{ .port = port, .task = task_id, .created_at = nowSeconds(io) });
        log.info("allocated port {d} for {f}", .{ port, task_id });
        return port;
    }

    fn bindPort(gpa: std.mem.Allocator, io: std.Io, task_id: Task.Id, name: []const u8) !u16 {
        var buf: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}{s}/{s}", .{ bindings_dir, task_id.workspace, name });

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();

        if (readZotonLeaky(arena.allocator(), io, .cwd(), path, Binding)) |existing| {
            if (existing.task.eql(task_id) and !isTaskDead(gpa, io, existing.task, existing.created_at)) {
                writeAllocation(io, .{ .port = existing.port, .task = task_id, .created_at = existing.created_at }) catch {};
                log.info("reused binding {s}:{s} -> port {d}", .{ task_id.workspace, name, existing.port });
                return existing.port;
            }
        } else |_| {}

        const port = try allocPort(io, task_id);
        try writeBinding(io, .{
            .workspace = task_id.workspace,
            .name = name,
            .port = port,
            .task = task_id,
            .created_at = nowSeconds(io),
        });
        log.info("bound {s}:{s} -> port {d} ({f})", .{ task_id.workspace, name, port, task_id });
        return port;
    }

    fn getBinding(gpa: std.mem.Allocator, io: std.Io, workspace: []const u8, name: []const u8) ?u16 {
        var buf: [256]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}{s}/{s}", .{ bindings_dir, workspace, name }) catch return null;

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();

        const rec = readZotonLeaky(arena.allocator(), io, .cwd(), path, Binding) catch return null;
        if (isTaskDead(gpa, io, rec.task, rec.created_at)) {
            std.Io.Dir.cwd().deleteFile(io, path) catch {};
            return null;
        }
        return rec.port;
    }

    fn reapAllocations(gpa: std.mem.Allocator, io: std.Io) void {
        var dir = std.Io.Dir.cwd().openDir(io, allocations_dir, .{ .iterate = true }) catch return;
        defer dir.close(io);

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();

        var iter = dir.iterate();
        while (iter.next(io) catch null) |entry| {
            if (entry.kind != .file) continue;
            defer _ = arena.reset(.retain_capacity);

            const rec = readZotonLeaky(arena.allocator(), io, dir, entry.name, Allocation) catch {
                dir.deleteFile(io, entry.name) catch {};
                continue;
            };
            if (isTaskDead(gpa, io, rec.task, rec.created_at)) {
                log.info("reaped allocation port {d} ({f})", .{ rec.port, rec.task });
                dir.deleteFile(io, entry.name) catch {};
            }
        }
    }

    fn reapBindings(gpa: std.mem.Allocator, io: std.Io) void {
        var root = std.Io.Dir.cwd().openDir(io, bindings_dir, .{ .iterate = true }) catch return;
        defer root.close(io);

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();

        var ws_iter = root.iterate();
        while (ws_iter.next(io) catch null) |ws_entry| {
            if (ws_entry.kind != .directory) continue;
            var ws_dir = root.openDir(io, ws_entry.name, .{ .iterate = true }) catch continue;
            var remaining: usize = 0;
            var iter = ws_dir.iterate();
            while (iter.next(io) catch null) |entry| {
                if (entry.kind != .file) continue;
                defer _ = arena.reset(.retain_capacity);

                const rec = readZotonLeaky(arena.allocator(), io, ws_dir, entry.name, Binding) catch {
                    ws_dir.deleteFile(io, entry.name) catch {};
                    continue;
                };
                if (isTaskDead(gpa, io, rec.task, rec.created_at)) {
                    log.info("reaped binding {s}:{s} port {d}", .{ ws_entry.name, entry.name, rec.port });
                    ws_dir.deleteFile(io, entry.name) catch {};
                } else remaining += 1;
            }
            ws_dir.close(io);
            if (remaining == 0)
                root.deleteDir(io, ws_entry.name) catch {};
        }
    }

    fn readDirRecordsLeaky(ara: std.mem.Allocator, io: std.Io, dir_path: []const u8, comptime T: type) ![]const T {
        var list: std.ArrayList(T) = .empty;
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return list.items;
        defer dir.close(io);

        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const rec = readZotonLeaky(ara, io, dir, entry.name, T) catch continue;
            try list.append(ara, rec);
        }
        return list.items;
    }

    fn readSnapshotLeaky(ara: std.mem.Allocator, io: std.Io) !StateSnapshot {
        var bindings: std.ArrayList(Binding) = .empty;
        if (std.Io.Dir.cwd().openDir(io, bindings_dir, .{ .iterate = true })) |root_val| {
            var root = root_val;
            defer root.close(io);
            var ws_iter = root.iterate();
            while (try ws_iter.next(io)) |ws_entry| {
                if (ws_entry.kind != .directory) continue;
                var ws_dir = root.openDir(io, ws_entry.name, .{ .iterate = true }) catch continue;
                defer ws_dir.close(io);
                var iter = ws_dir.iterate();
                while (try iter.next(io)) |entry| {
                    if (entry.kind != .file) continue;
                    const rec = readZotonLeaky(ara, io, ws_dir, entry.name, Binding) catch continue;
                    try bindings.append(ara, rec);
                }
            }
        } else |_| {}

        return .{
            .allocations = try readDirRecordsLeaky(ara, io, allocations_dir, Allocation),
            .bindings = bindings.items,
            .proxies = try readDirRecordsLeaky(ara, io, proxies_dir, Proxy),
        };
    }
};
