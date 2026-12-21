const std = @import("std");
const proto = @import("../domain/proto.zig");
const spawn = @import("../domain/spawn.zig").spawn;
const Task = @import("../domain/Task.zig");
const plugin = @import("../plugin.zig");
const zoto = @import("zoto");
const zoton = @import("zoton");
const domain = @import("../domain/domain.zig");

const log = std.log.scoped(.plugin_port);
pub const Argz = union(enum) {
    pub const doc = "Workspace-scoped port allocation, discovery, and zero-downtime TCP proxying";
    pub const doc_run = "Run the plugin process over stdin/stdout (invoked by the daemon)";
    pub const doc_install = "Install the plugin launcher under /var/lib/weft/plugin/ (requires root)";
    pub const doc_state = "Display saved port allocations, bindings, and proxies from the state file";

    run: struct {
        pub const doc = "Run the plugin process over stdin/stdout (invoked by the daemon)";
    },
    install: struct {
        pub const doc = "Install the plugin launcher under /var/lib/weft/plugin/ (requires root)";
    },
    state: struct {
        pub const doc = "Display saved port allocations, bindings, and proxies from the state file";
    },
};

pub fn handleCmd(gpa: std.mem.Allocator, io: std.Io, _: @FieldType(Argz, "state")) !void {
    var stdout: std.Io.File = .stdout();
    var write_buf: [4 << 10]u8 = undefined;
    var writer = stdout.writer(io, &write_buf);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var data: []const u8 = std.Io.Dir.cwd().readFileAlloc(
        io,
        save_path,
        arena.allocator(),
        .unlimited,
    ) catch |err|
        if (err == error.FileNotFound) {
            try writer.interface.print("No saved state at {s}\n", .{save_path});
            return try writer.interface.flush();
        } else return err;

    const saved = try zoto.deserialize(arena.allocator(), &data, Zoto, zoto_options);
    try zoton.serialize(&writer.interface, Zoto, saved);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
}

pub const manifest: plugin.Manifest = .{
    .ports = 16,
    .queue_size = 4,
};

const grace_period_ns: i96 = 30 * std.time.ns_per_s;

const Allocation = struct {
    port: u16,
    task: Task.Id,
    created_at: std.Io.Timestamp,
};

const Binding = struct {
    workspace: []const u8,
    name: []const u8,
    port: u16,
    task: Task.Id,
    created_at: std.Io.Timestamp,
};

const Proxy = struct {
    host: []const u8,
    listen_port: u16,
    workspace: []const u8,
    pipeline: []const u8,
    active_port: std.atomic.Value(u16),
    server: std.Io.net.Server,
    lock: std.Io.Mutex = .init,
    active_task: Task.Id,
    created_at: std.Io.Timestamp,
};

const SavedProxy = struct {
    host: []const u8,
    listen_port: u16,
    workspace: []const u8,
    pipeline: []const u8,
    active_port: u16,
    active_task: Task.Id,
    created_at: std.Io.Timestamp,
};

pub const Zoto = struct {
    allocations: []const Allocation,
    bindings: []const Binding,
    proxies: []const SavedProxy,
};

const save_path = "/var/lib/weft/plugin/builtin.port/state.zoto";

gpa: std.mem.Allocator,
io: std.Io,
lock: std.Io.Mutex = .init,
allocations: std.ArrayList(Allocation) = .empty,
bindings: std.ArrayList(Binding) = .empty,
proxies: std.ArrayList(*Proxy) = .empty,

const zoto_options: zoto.Options = .{
    .hash = true,
    .header = true,
};

pub fn load(gpa: std.mem.Allocator, io: std.Io) !@This() {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var data: []const u8 = try std.Io.Dir.cwd().readFileAlloc(io, save_path, arena.allocator(), .unlimited);

    const saved = try zoto.deserialize(arena.allocator(), &data, Zoto, zoto_options);
    var self: @This() = .{
        .gpa = gpa,
        .io = io,
    };
    errdefer self.deinit();

    try self.allocations.ensureTotalCapacity(gpa, saved.allocations.len);
    for (saved.allocations) |a| {
        const owned_task = try a.task.dupe(gpa);
        errdefer owned_task.freeDuped(gpa);
        self.allocations.appendAssumeCapacity(.{
            .port = a.port,
            .task = owned_task,
            .created_at = a.created_at,
        });
    }

    try self.bindings.ensureTotalCapacity(gpa, saved.bindings.len);
    for (saved.bindings) |b| {
        const owned_ws = try gpa.dupe(u8, b.workspace);
        errdefer gpa.free(owned_ws);
        const owned_name = try gpa.dupe(u8, b.name);
        errdefer gpa.free(owned_name);
        const owned_task = try b.task.dupe(gpa);
        errdefer owned_task.freeDuped(gpa);
        self.bindings.appendAssumeCapacity(.{
            .workspace = owned_ws,
            .name = owned_name,
            .port = b.port,
            .task = owned_task,
            .created_at = b.created_at,
        });
    }

    try self.proxies.ensureTotalCapacity(gpa, saved.proxies.len);
    for (saved.proxies) |p| {
        if (isTaskDead(gpa, io, p.active_task, p.created_at)) {
            log.info("skipping dead saved proxy {s}:{d} ({s}/{s}/{d})", .{
                p.host,
                p.listen_port,
                p.active_task.workspace,
                p.active_task.pipeline,
                p.active_task.deployment,
            });
            continue;
        }

        const addr = std.Io.net.IpAddress.parse(
            p.host,
            p.listen_port,
        ) catch |err| {
            log.err("failed to parse saved proxy address {s}:{d}: {any}", .{ p.host, p.listen_port, err });
            continue;
        };
        var srv = addr.listen(
            io,
            .{ .reuse_address = true },
        ) catch |err| {
            log.err("failed to bind saved proxy {s}:{d}: {any}", .{ p.host, p.listen_port, err });
            continue;
        };
        errdefer srv.deinit(io);

        const owned_host = try gpa.dupe(u8, p.host);
        errdefer gpa.free(owned_host);
        const owned_ws = try gpa.dupe(u8, p.workspace);
        errdefer gpa.free(owned_ws);
        const owned_pipe = try gpa.dupe(u8, p.pipeline);
        errdefer gpa.free(owned_pipe);
        const owned_task = try p.active_task.dupe(gpa);
        errdefer owned_task.freeDuped(gpa);

        const proxy = try gpa.create(Proxy);
        errdefer gpa.destroy(proxy);
        proxy.* = .{
            .host = owned_host,
            .listen_port = p.listen_port,
            .workspace = owned_ws,
            .pipeline = owned_pipe,
            .active_port = .init(p.active_port),
            .server = srv,
            .active_task = owned_task,
            .created_at = p.created_at,
        };

        self.proxies.appendAssumeCapacity(proxy);
        log.info("restored proxy {s}:{d} -> 127.0.0.1:{d} ({s}/{s}/{d})", .{
            p.host,
            p.listen_port,
            p.active_port,
            p.workspace,
            p.pipeline,
            p.active_task.deployment,
        });
        _ = try spawn(io, acceptLoop, .{ gpa, io, proxy }, .{});
    }

    log.info("loaded state from {s}: {d} allocation(s), {d} binding(s), {d} proxy(ies)", .{
        save_path,
        self.allocations.items.len,
        self.bindings.items.len,
        self.proxies.items.len,
    });

    return self;
}

pub fn init(gpa: std.mem.Allocator, io: std.Io) !@This() {
    return load(gpa, io) catch |err| err: {
        if (err == error.FileNotFound)
            log.info("no saved state at {s}, starting empty", .{save_path})
        else {
            log.err("Error loading saved state: {any}", .{err});
            if (@errorReturnTrace()) |trace|
                std.debug.dumpErrorReturnTrace(trace);
        }
        break :err .{
            .gpa = gpa,
            .io = io,
        };
    };
}

pub fn deinit(self: *@This()) void {
    const gpa = self.gpa;
    for (self.allocations.items) |a|
        a.task.freeDuped(gpa);
    self.allocations.deinit(gpa);

    for (self.bindings.items) |b| {
        gpa.free(b.workspace);
        gpa.free(b.name);
        b.task.freeDuped(gpa);
    }
    self.bindings.deinit(gpa);

    for (self.proxies.items) |proxy| {
        proxy.server.deinit(self.io);
        gpa.free(proxy.host);
        gpa.free(proxy.workspace);
        gpa.free(proxy.pipeline);
        proxy.active_task.freeDuped(gpa);
        gpa.destroy(proxy);
    }
    self.proxies.deinit(gpa);
    self.* = undefined;
}

pub fn save(self: *@This()) !void {
    const saved_proxies = try self.gpa.alloc(SavedProxy, self.proxies.items.len);
    defer self.gpa.free(saved_proxies);
    for (self.proxies.items, saved_proxies) |p, *dst| {
        dst.* = .{
            .host = p.host,
            .listen_port = p.listen_port,
            .workspace = p.workspace,
            .pipeline = p.pipeline,
            .active_port = p.active_port.load(.acquire),
            .active_task = p.active_task,
            .created_at = p.created_at,
        };
    }

    const data = try zoto.serializeAlloc(self.gpa, Zoto, .{
        .allocations = self.allocations.items,
        .bindings = self.bindings.items,
        .proxies = saved_proxies,
    }, zoto_options);
    defer self.gpa.free(data);

    try domain.writeFileAtomic(self.io, .cwd(), save_path, data, .{ .replace = true });
}

pub fn handle_plugin_call(
    self: *@This(),
    ctx: *plugin.Context,
    call: proto.plugin.call.Req,
) proto.plugin.call.Error!proto.plugin.call.Res {
    const io = self.io;
    const ara = ctx.ara;
    self.lock.lock(io) catch |err| {
        log.err("failed to acquire lock: {any}", .{err});
        return error.PluginError;
    };
    defer self.lock.unlock(io);

    const reaped = self.reapInactive(io);

    if (std.mem.eql(u8, call.spec, "alloc")) {
        const port = self.allocPort(io, call.task) catch |err| {
            log.err("alloc failed for {s}/{s}/{d}: {any}", .{ call.task.workspace, call.task.pipeline, call.task.deployment, err });
            return error.PluginError;
        };
        self.save() catch |err|
            log.err("failed to save state after alloc: {any}", .{err});
        return portResLeaky(ara, port) catch |err| {
            log.err("failed to build alloc response: {any}", .{err});
            return error.PluginError;
        };
    } else if (std.mem.startsWith(u8, call.spec, "bind:")) {
        const name = call.spec["bind:".len..];
        if (name.len == 0) {
            log.debug("empty binding name in '{s}' ({s}/{s}/{d})", .{ call.spec, call.task.workspace, call.task.pipeline, call.task.deployment });
            return error.PluginInvalidArgument;
        }
        const port = self.bindPort(io, call.task, name) catch |err| {
            log.err("bind '{s}' failed for {s}/{s}/{d}: {any}", .{ name, call.task.workspace, call.task.pipeline, call.task.deployment, err });
            return error.PluginError;
        };
        self.save() catch |err|
            log.err("failed to save state after bind: {any}", .{err});
        return portResLeaky(ara, port) catch |err| {
            log.err("failed to build bind response: {any}", .{err});
            return error.PluginError;
        };
    } else if (std.mem.startsWith(u8, call.spec, "get:")) {
        if (reaped)
            self.save() catch |err|
                log.err("failed to save state after reap: {any}", .{err});
        const name = call.spec["get:".len..];
        if (name.len == 0) {
            log.debug("empty binding name in '{s}' ({s}/{s}/{d})", .{ call.spec, call.task.workspace, call.task.pipeline, call.task.deployment });
            return error.PluginInvalidArgument;
        }
        const port = self.getBinding(call.task.workspace, name) orelse {
            log.debug("binding {s}:{s} not found ({s}/{s}/{d})", .{ call.task.workspace, name, call.task.workspace, call.task.pipeline, call.task.deployment });
            return error.PluginInvalidArgument;
        };
        return portResLeaky(ara, port) catch |err| {
            log.err("failed to build get response: {any}", .{err});
            return error.PluginError;
        };
    } else if (std.mem.startsWith(u8, call.spec, "proxy:")) {
        const port_str = call.spec["proxy:".len..];
        const listen_port = std.fmt.parseInt(u16, port_str, 10) catch {
            log.debug("invalid proxy port '{s}' ({s}/{s}/{d})", .{ port_str, call.task.workspace, call.task.pipeline, call.task.deployment });
            return error.PluginInvalidArgument;
        };
        if (listen_port == 0) {
            log.debug("proxy port must be > 0 ({s}/{s}/{d})", .{ call.task.workspace, call.task.pipeline, call.task.deployment });
            return error.PluginInvalidArgument;
        }
        const host = call.namespace.vars.get("host") orelse "127.0.0.1";
        const port = self.setupProxy(
            io,
            call.task,
            host,
            listen_port,
        ) catch |err| {
            if (err == error.PortInUseByOther) {
                log.debug("proxy {s}:{d} already in use by another task ({s}/{s}/{d})", .{ host, listen_port, call.task.workspace, call.task.pipeline, call.task.deployment });
                return error.PluginError;
            } else {
                log.err("proxy {s}:{d} failed for {s}/{s}/{d}: {any}", .{ host, listen_port, call.task.workspace, call.task.pipeline, call.task.deployment, err });
                return error.PluginError;
            }
        };
        self.save() catch |err|
            log.err("failed to save state after proxy: {any}", .{err});
        return portResLeaky(ara, port) catch |err| {
            log.err("failed to build proxy response: {any}", .{err});
            return error.PluginError;
        };
    } else {
        if (reaped)
            self.save() catch |err|
                log.err("failed to save state after reap: {any}", .{err});
        log.debug("unknown call spec '{s}' ({s}/{s}/{d})", .{ call.spec, call.task.workspace, call.task.pipeline, call.task.deployment });
        return error.PluginInvalidArgument;
    }
}

fn portResLeaky(ara: std.mem.Allocator, port: u16) !proto.plugin.call.Res {
    var vars: zoton.Map([]const u8) = .empty;
    const port_str = try ara.print("{d}", .{port});
    try vars.set(ara, "port", port_str);
    return .{
        .namespace = .{
            .vars = vars,
        },
    };
}

fn isTaskDead(gpa: std.mem.Allocator, io: std.Io, id: Task.Id, created_at: std.Io.Timestamp) bool {
    const task: Task = .{ .id = id };
    if (task.readStatus(gpa, io)) |status|
        return switch (status) {
            .done, .failed, .killed, .skipped => true,
            .preparing, .running, .serving, .harvesting, .frozen, .not_found => false,
        }
    else |_| {
        const now = std.Io.Clock.now(.awake, io);
        if (now.nanoseconds - created_at.nanoseconds < grace_period_ns)
            return false;
        return !(task.isActive(gpa, io) catch false);
    }
}

fn reapInactive(self: *@This(), io: std.Io) bool {
    var reaped: bool = false;
    var i: usize = 0;
    while (i < self.allocations.items.len) {
        const item = self.allocations.items[i];
        if (isTaskDead(self.gpa, io, item.task, item.created_at)) {
            log.info("reaped allocation port {d} ({s}/{s}/{d})", .{
                item.port,
                item.task.workspace,
                item.task.pipeline,
                item.task.deployment,
            });
            item.task.freeDuped(self.gpa);
            _ = self.allocations.swapRemove(i);
            reaped = true;
        } else i += 1;
    }

    var j: usize = 0;
    while (j < self.bindings.items.len) {
        const item = self.bindings.items[j];
        if (isTaskDead(self.gpa, io, item.task, item.created_at)) {
            log.info("reaped binding {s}:{s} port {d} ({s}/{s}/{d})", .{
                item.workspace,
                item.name,
                item.port,
                item.task.workspace,
                item.task.pipeline,
                item.task.deployment,
            });
            self.gpa.free(item.workspace);
            self.gpa.free(item.name);
            item.task.freeDuped(self.gpa);
            _ = self.bindings.swapRemove(j);
            reaped = true;
        } else j += 1;
    }
    return reaped;
}

fn isPortAllocated(self: @This(), port: u16) bool {
    return for (self.allocations.items) |a| {
        if (a.port == port)
            break true;
    } else false;
}

fn pickFreePort(self: @This(), io: std.Io) !u16 {
    var attempt: u8 = 0;
    while (attempt < 64) : (attempt += 1) {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var srv = try addr.listen(io, .{ .reuse_address = true });
        const port = srv.socket.address.getPort();
        srv.deinit(io);
        if (port != 0 and !self.isPortAllocated(port))
            return port;
    }
    return error.NoFreePort;
}

fn allocPort(self: *@This(), io: std.Io, task_id: Task.Id) !u16 {
    const port = try self.pickFreePort(io);
    const owned_task = try task_id.dupe(self.gpa);
    errdefer owned_task.freeDuped(self.gpa);
    try self.allocations.append(self.gpa, .{
        .port = port,
        .task = owned_task,
        .created_at = std.Io.Clock.now(.awake, io),
    });
    log.info("allocated port {d} for {s}/{s}/{d}", .{
        port,
        task_id.workspace,
        task_id.pipeline,
        task_id.deployment,
    });
    return port;
}

fn bindPort(self: *@This(), io: std.Io, task_id: Task.Id, name: []const u8) !u16 {
    const port = try self.allocPort(io, task_id);
    const now = std.Io.Clock.now(.awake, io);

    for (self.bindings.items) |*b|
        if (std.mem.eql(u8, b.workspace, task_id.workspace) and std.mem.eql(u8, b.name, name)) {
            const owned_task = try task_id.dupe(self.gpa);
            b.task.freeDuped(self.gpa);
            b.port = port;
            b.task = owned_task;
            b.created_at = now;
            log.info("rebound {s}:{s} -> port {d} ({s}/{s}/{d})", .{
                task_id.workspace,
                name,
                port,
                task_id.workspace,
                task_id.pipeline,
                task_id.deployment,
            });
            return port;
        };

    const owned_ws = try self.gpa.dupe(u8, task_id.workspace);
    errdefer self.gpa.free(owned_ws);
    const owned_name = try self.gpa.dupe(u8, name);
    errdefer self.gpa.free(owned_name);
    const owned_task = try task_id.dupe(self.gpa);
    errdefer owned_task.freeDuped(self.gpa);

    try self.bindings.append(self.gpa, .{
        .workspace = owned_ws,
        .name = owned_name,
        .port = port,
        .task = owned_task,
        .created_at = now,
    });
    log.info("bound {s}:{s} -> port {d} ({s}/{s}/{d})", .{
        task_id.workspace,
        name,
        port,
        task_id.workspace,
        task_id.pipeline,
        task_id.deployment,
    });
    return port;
}

fn getBinding(self: @This(), workspace: []const u8, name: []const u8) ?u16 {
    return for (self.bindings.items) |b| {
        if (std.mem.eql(u8, b.workspace, workspace) and std.mem.eql(u8, b.name, name))
            break b.port;
    } else null;
}

fn setupProxy(self: *@This(), io: std.Io, task_id: Task.Id, host: []const u8, listen_port: u16) !u16 {
    const backend_port = try self.allocPort(io, task_id);
    const now = std.Io.Clock.now(.awake, io);

    for (self.proxies.items) |proxy|
        if (proxy.listen_port == listen_port) {
            try proxy.lock.lock(io);
            defer proxy.lock.unlock(io);

            const same_owner = std.mem.eql(u8, proxy.workspace, task_id.workspace) and
                std.mem.eql(u8, proxy.pipeline, task_id.pipeline);
            const old_dead = isTaskDead(self.gpa, io, proxy.active_task, proxy.created_at);

            if (!same_owner and !old_dead)
                return error.PortInUseByOther;

            if (old_dead or proxy.active_task.deployment.eql(task_id.deployment)) {
                const owned_task = try task_id.dupe(self.gpa);
                if (!same_owner) {
                    const owned_ws = try self.gpa.dupe(u8, task_id.workspace);
                    errdefer self.gpa.free(owned_ws);
                    const owned_pipe = try self.gpa.dupe(u8, task_id.pipeline);
                    self.gpa.free(proxy.workspace);
                    self.gpa.free(proxy.pipeline);
                    proxy.workspace = owned_ws;
                    proxy.pipeline = owned_pipe;
                }
                proxy.active_task.freeDuped(self.gpa);
                proxy.active_task = owned_task;
                proxy.created_at = now;
                proxy.active_port.store(backend_port, .release);
                log.info("proxy {s}:{d} switched immediately -> 127.0.0.1:{d} ({s}/{s}/{d})", .{
                    proxy.host,
                    proxy.listen_port,
                    backend_port,
                    task_id.workspace,
                    task_id.pipeline,
                    task_id.deployment,
                });
            } else {
                const watched = try task_id.dupe(self.gpa);
                errdefer watched.freeDuped(self.gpa);
                log.info("proxy {s}:{d} watching {s}/{s}/{d} (backend {d}) for swap", .{
                    proxy.host,
                    proxy.listen_port,
                    task_id.workspace,
                    task_id.pipeline,
                    task_id.deployment,
                    backend_port,
                });
                _ = try spawn(io, watchSwap, .{ self, io, proxy, watched, backend_port, now }, .{});
            }
            return backend_port;
        };

    const addr = try std.Io.net.IpAddress.parse(host, listen_port);
    var srv = try addr.listen(io, .{ .reuse_address = true });
    errdefer srv.deinit(io);

    const owned_host = try self.gpa.dupe(u8, host);
    errdefer self.gpa.free(owned_host);
    const owned_ws = try self.gpa.dupe(u8, task_id.workspace);
    errdefer self.gpa.free(owned_ws);
    const owned_pipe = try self.gpa.dupe(u8, task_id.pipeline);
    errdefer self.gpa.free(owned_pipe);
    const owned_task = try task_id.dupe(self.gpa);
    errdefer owned_task.freeDuped(self.gpa);

    const proxy = try self.gpa.create(Proxy);
    errdefer self.gpa.destroy(proxy);
    proxy.* = .{
        .host = owned_host,
        .listen_port = listen_port,
        .workspace = owned_ws,
        .pipeline = owned_pipe,
        .active_port = .init(backend_port),
        .server = srv,
        .active_task = owned_task,
        .created_at = now,
    };

    try self.proxies.append(self.gpa, proxy);
    log.info("proxy listening on {s}:{d} -> 127.0.0.1:{d} ({s}/{s}/{d})", .{
        host,
        listen_port,
        backend_port,
        task_id.workspace,
        task_id.pipeline,
        task_id.deployment,
    });
    _ = try spawn(io, acceptLoop, .{ self.gpa, io, proxy }, .{});
    return backend_port;
}

fn watchSwap(
    self: *@This(),
    io: std.Io,
    proxy: *Proxy,
    new_task_id: Task.Id,
    new_port: u16,
    created_at: std.Io.Timestamp,
) !void {
    const gpa = self.gpa;
    defer new_task_id.freeDuped(gpa);
    const new_task: Task = .{ .id = new_task_id };

    while (true) {
        if (new_task.readStatus(gpa, io)) |status| switch (status) {
            .serving => {
                try self.lock.lock(io);
                defer self.lock.unlock(io);
                try proxy.lock.lock(io);
                defer proxy.lock.unlock(io);
                const owned = try new_task_id.dupe(gpa);
                proxy.active_task.freeDuped(gpa);
                proxy.active_task = owned;
                proxy.created_at = created_at;
                proxy.active_port.store(new_port, .release);
                log.info("proxy {s}:{d} swapped on serving -> 127.0.0.1:{d} ({s}/{s}/{d})", .{
                    proxy.host,
                    proxy.listen_port,
                    new_port,
                    new_task_id.workspace,
                    new_task_id.pipeline,
                    new_task_id.deployment,
                });
                self.save() catch |err|
                    log.err("failed to save state after proxy swap: {any}", .{err});
                return;
            },
            .done, .failed, .killed, .skipped => {
                log.info("proxy {s}:{d} canceled swap for {s}/{s}/{d} (status {s})", .{
                    proxy.host,
                    proxy.listen_port,
                    new_task_id.workspace,
                    new_task_id.pipeline,
                    new_task_id.deployment,
                    @tagName(status),
                });
                return;
            },
            .preparing, .running, .harvesting, .frozen, .not_found => {},
        } else |_| {
            const now = std.Io.Clock.now(.awake, io);
            if (now.nanoseconds - created_at.nanoseconds > grace_period_ns and !(new_task.isActive(gpa, io) catch false))
                return;
        }

        const old_dead = old_dead: {
            try proxy.lock.lock(io);
            defer proxy.lock.unlock(io);
            break :old_dead isTaskDead(gpa, io, proxy.active_task, proxy.created_at);
        };
        if (old_dead) {
            try self.lock.lock(io);
            defer self.lock.unlock(io);
            try proxy.lock.lock(io);
            defer proxy.lock.unlock(io);
            const owned = try new_task_id.dupe(gpa);
            proxy.active_task.freeDuped(gpa);
            proxy.active_task = owned;
            proxy.created_at = created_at;
            proxy.active_port.store(new_port, .release);
            log.info("proxy {s}:{d} swapped after old task exited -> 127.0.0.1:{d} ({s}/{s}/{d})", .{
                proxy.host,
                proxy.listen_port,
                new_port,
                new_task_id.workspace,
                new_task_id.pipeline,
                new_task_id.deployment,
            });
            self.save() catch |err|
                log.err("failed to save state after proxy swap: {any}", .{err});
            return;
        }

        try io.sleep(.fromMilliseconds(100), .awake);
    }
}

fn acceptLoop(gpa: std.mem.Allocator, io: std.Io, proxy: *Proxy) !void {
    while (true) {
        const client = proxy.server.accept(io) catch |err|
            if (err == error.Canceled)
                return
            else
                continue;
        const target_port = proxy.active_port.load(.acquire);
        _ = spawn(io, forwardConn, .{ gpa, io, client, target_port }, .{}) catch {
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
            if (err == error.EndOfStream)
                return
            else
                return err;
        try writer.interface.writeAll(data);
        try writer.interface.flush();
        reader.interface.toss(data.len);
    }
}

fn forwardConn(gpa: std.mem.Allocator, io: std.Io, client: std.Io.net.Stream, target_port: u16) !void {
    _ = gpa;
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
