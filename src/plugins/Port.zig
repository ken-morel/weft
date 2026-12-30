const std = @import("std");

const race = @import("race");
const zoto = @import("zoto");
const zoton = @import("zoton");

const domain = @import("../domain/domain.zig");
const paths = @import("../domain/paths.zig");
const proto = @import("../domain/proto.zig");
const spawn = @import("../domain/spawn.zig").spawn;
const Task = @import("../domain/Task.zig");
const plugin = @import("../plugin.zig");

//TODO: Modify to use domain.Atomic(config); Make Config self contained without pointers and use std.Io.net.IpAddress instead of strings

const log = std.log.scoped(.plugin_port);

pub const name = "builtin.port";

pub const Argz = union(enum) {
    pub const doc = "Workspace-scoped port allocation, discovery, and zero-downtime TCP proxying";
    pub const doc_run = "Run the plugin process over stdin/stdout (invoked by the daemon)";
    pub const doc_install = "Install the plugin launcher under /var/lib/weft/plugin/ (requires root)";
    pub const doc_state = "Display saved port allocations, bindings, and proxies from state.zoto";

    run: struct {
        pub const doc = doc_run;
    },
    install: struct {
        pub const doc = doc_install;
    },
    state: struct {
        pub const doc = doc_state;
    },
};

pub const Config = struct {
    ports: u16 = 4,
    queue_size: u8 = 2,
    port_min: u16 = 0,
    port_max: u16 = 0,
    default_host: []const u8 = "127.0.0.1",
    allow_public_bind: bool = false,
    allow_privileged_ports: bool = false,
    grace_period_s: i64 = 30,
    pub fn dupe(self: *const @This(), gpa: std.mem.Allocator) !@This() {
        const host = try gpa.dupe(u8, self.default_host);
        errdefer gpa.free(host);
        var ret = self.*;
        ret.default_host = host;
        return ret;
    }
};

const state_dir = std.fmt.comptimePrint(paths.plugin_state, .{name});
const state_path = state_dir ++ "state.zoto";
const lock_path = state_dir ++ ".lock";

const zoto_options: zoto.Options = .{ .hash = true, .header = true };

const Allocation = struct {
    port: u16,
    task: Task.Id,
    created_at: i64,
};
const Binding = struct {
    workspace: []const u8,
    name: []const u8,
    port: u16,
    exposed: bool = false,
};
const Proxy = struct {
    listen_port: u16,
    host: []const u8,
    target_host: []const u8,
    active_port: u16,
    active_task: Task.Id,
    created_at: i64,
};

fn appendLeaky(ara: std.mem.Allocator, comptime T: type, slice: *[]T, item: T) !void {
    const grown = try ara.alloc(T, slice.len + 1);
    @memcpy(grown[0..slice.len], slice.*);
    grown[slice.len] = item;
    slice.* = grown;
}

inline fn swapRemove(comptime T: type, slice: *[]T, idx: usize) void {
    slice.*[idx] = slice.*[slice.len - 1];
    slice.* = slice.*[0 .. slice.len - 1];
}

const State = struct {
    allocations: []Allocation = &.{},
    bindings: []Binding = &.{},
    proxies: []Proxy = &.{},

    fn lock(io: std.Io, mode: std.Io.File.Lock) !std.Io.File {
        const cwd: std.Io.Dir = .cwd();
        try cwd.createDirPath(io, state_dir);
        return try cwd.createFile(io, lock_path, .{ .lock = mode });
    }

    fn loadLeaky(ara: std.mem.Allocator, io: std.Io) !@This() {
        var raw: []const u8 = std.Io.Dir.cwd().readFileAlloc(
            io,
            state_path,
            ara,
            .unlimited,
        ) catch |err|
            if (err == error.FileNotFound)
                return .{}
            else
                return err;
        return try zoto.deserialize(ara, &raw, @This(), zoto_options);
    }

    fn save(self: @This(), gpa: std.mem.Allocator, io: std.Io) !void {
        const cwd: std.Io.Dir = .cwd();
        try cwd.createDirPath(io, state_dir);
        const data = try zoto.serializeAlloc(null, gpa, @This(), self, zoto_options);
        defer gpa.free(data);
        try race.writeFileAtomic(io, cwd, state_path, data, .{ .replace = true });
    }

    fn isPortReserved(self: @This(), port: u16) bool {
        for (self.allocations) |a|
            if (a.port == port)
                return true;
        for (self.bindings) |b|
            if (b.port == port)
                return true;
        for (self.proxies) |p|
            if (p.listen_port == port)
                return true;
        return false;
    }

    fn pickFreePort(self: @This(), io: std.Io, host: []const u8, config: Config) !u16 {
        if (config.port_min > 0 and config.port_max >= config.port_min) {
            const span: u32 = @as(u32, config.port_max) - @as(u32, config.port_min) + 1;
            var rand_bytes: [2]u8 = undefined;
            try domain.randomSecure(io, &rand_bytes);
            const start: u32 = std.mem.readInt(u16, &rand_bytes, .little) % span;
            var offset: u32 = 0;
            while (offset < span) : (offset += 1) {
                const candidate: u16 = @intCast(config.port_min + ((start + offset) % span));
                if (!self.isPortReserved(candidate) and try canBindPort(io, host, candidate))
                    return candidate;
            }
            return error.NoFreePort;
        } else return port: for (0..64) |_| {
            const addr = try std.Io.net.IpAddress.parse(host, 0);
            var srv = try addr.listen(io, .{ .reuse_address = true });
            const p = srv.socket.address.getPort();
            srv.deinit(io);
            if (p != 0 and !self.isPortReserved(p))
                break :port p;
        } else error.NoFreePort;
    }

    fn allocPortLeaky(self: *@This(), ara: std.mem.Allocator, io: std.Io, task_id: Task.Id, host: []const u8, config: Config) !u16 {
        const port = try self.pickFreePort(io, host, config);
        try appendLeaky(ara, Allocation, &self.allocations, .{ .port = port, .task = task_id, .created_at = nowSeconds(io) });
        log.info("allocated port {d} for {f}", .{ port, task_id });
        return port;
    }

    fn ensureAllocationLeaky(self: *@This(), ara: std.mem.Allocator, port: u16, task_id: Task.Id, created_at: i64) !void {
        for (self.allocations) |a|
            if (a.port == port)
                return;
        try appendLeaky(ara, Allocation, &self.allocations, .{ .port = port, .task = task_id, .created_at = created_at });
    }

    fn bindPortLeaky(
        self: *@This(),
        ara: std.mem.Allocator,
        io: std.Io,
        workspace: []const u8,
        bind_name: []const u8,
        exposed: bool,
        host: []const u8,
        config: Config,
    ) !struct { port: u16, changed: bool } {
        for (self.bindings) |*b|
            if (std.mem.eql(u8, b.workspace, workspace) and std.mem.eql(u8, b.name, bind_name)) {
                if (exposed and !b.exposed) {
                    b.exposed = true;
                    return .{ .port = b.port, .changed = true };
                }
                return .{ .port = b.port, .changed = false };
            };

        const port = try self.pickFreePort(io, host, config);
        try appendLeaky(ara, Binding, &self.bindings, .{
            .workspace = workspace,
            .name = bind_name,
            .port = port,
            .exposed = exposed,
        });
        log.info("bound {s} {s}:{s} -> {d}", .{
            if (exposed) "exposed" else "private",
            workspace,
            bind_name,
            port,
        });
        return .{ .port = port, .changed = true };
    }

    fn getExposedBinding(self: @This(), workspace: []const u8, bind_name: []const u8) ?u16 {
        return for (self.bindings) |b| {
            if (b.exposed and std.mem.eql(u8, b.workspace, workspace) and std.mem.eql(u8, b.name, bind_name))
                break b.port;
        } else null;
    }

    fn findProxy(self: *@This(), listen_port: u16) ?*Proxy {
        return for (self.proxies) |*p| {
            if (p.listen_port == listen_port)
                break p;
        } else null;
    }

    fn reap(self: *@This(), gpa: std.mem.Allocator, io: std.Io, grace_period_s: i64) std.Io.Cancelable!bool {
        var changed = false;
        var i: usize = 0;
        while (i < self.allocations.len) {
            const a = self.allocations[i];
            if (try isTaskDead(gpa, io, a.task, a.created_at, grace_period_s)) {
                log.info("reaped allocation port {d} ({f})", .{ a.port, a.task });
                swapRemove(Allocation, &self.allocations, i);
                changed = true;
            } else i += 1;
        }
        return changed;
    }
};

const LiveProxy = struct {
    listen_port: u16,
    host: []const u8,
    target_lock: std.Io.Mutex = .init,
    target_addr: std.Io.net.IpAddress,
    active_port: std.atomic.Value(u16),
    closing: std.atomic.Value(bool) = .init(false),
    server: std.Io.net.Server,
    accept_group: std.Io.Group = .init,
};

gpa: std.mem.Allocator,
io: std.Io,
config_lock: std.Io.RwLock = .init,
config: Config,
proxies_lock: std.Io.Mutex = .init,
proxies: std.ArrayList(*LiveProxy) = .empty,
bg_group: *std.Io.Group,

pub fn getManifest(self: *@This()) plugin.Manifest {
    self.config_lock.lockUncancelable(self.io);
    defer self.config_lock.unlock(self.io);
    return .{ .ports = self.config.ports, .queue_size = self.config.queue_size };
}

pub fn handleCmd(gpa: std.mem.Allocator, io: std.Io, _: @FieldType(Argz, "state")) !void {
    var stdout: std.Io.File = .stdout();
    var write_buf: [4 << 10]u8 = undefined;
    var writer = stdout.writer(io, &write_buf);

    std.Io.Dir.cwd().access(
        io,
        state_path,
        .{},
    ) catch |err|
        if (err == error.FileNotFound) {
            try writer.interface.print("No saved state at {s}\n", .{state_path});
            return try writer.interface.flush();
        } else return err;

    const lock_file = try State.lock(io, .shared);
    defer lock_file.close(io);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const state = try State.loadLeaky(arena.allocator(), io);
    try zoton.serialize(null, &writer.interface, State, state);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
}

pub fn init(gpa: std.mem.Allocator, io: std.Io, config: Config) !@This() {
    const bg_group = try gpa.create(std.Io.Group);
    bg_group.* = .init;
    errdefer gpa.destroy(bg_group);

    var self: @This() = .{
        .gpa = gpa,
        .io = io,
        .config = try config.dupe(gpa),
        .bg_group = bg_group,
    };
    errdefer {
        self.bg_group.cancel(self.io);
        for (self.proxies.items) |proxy| {
            proxy.closing.store(true, .release);
            proxy.server.deinit(self.io);
            proxy.accept_group.cancel(self.io);
            self.gpa.free(proxy.host);
            self.gpa.destroy(proxy);
        }
        self.proxies.deinit(self.gpa);
        self.gpa.free(self.config.default_host);
    }

    const lock_file = try State.lock(io, .exclusive);
    defer lock_file.close(io);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ara = arena.allocator();

    var state: State = State.loadLeaky(ara, io) catch |err| err: {
        if (err == error.Canceled or err == error.OutOfMemory)
            return err;
        log.err("failed to load state from {s}: {any}, starting empty", .{ state_path, err });
        break :err .{};
    };

    var dirty = try state.reap(gpa, io, config.grace_period_s);

    var idx: usize = 0;
    while (idx < state.proxies.len) {
        const p = &state.proxies[idx];
        const active_dead = try isTaskDead(gpa, io, p.active_task, p.created_at, config.grace_period_s);
        const newest: ?Allocation = newest: {
            var best: ?Allocation = null;
            for (state.allocations) |a| {
                if (!sameOwner(a.task, p.active_task) or try isTaskDead(gpa, io, a.task, a.created_at, config.grace_period_s))
                    continue;
                if (best) |b| {
                    if (a.task.deployment.gt(b.task.deployment))
                        best = a;
                } else best = a;
            }
            break :newest best;
        };

        if (active_dead) if (newest) |na| {
            p.active_port = na.port;
            p.active_task = na.task;
            p.created_at = na.created_at;
            dirty = true;
            log.info("promoted proxy {s}:{d} -> {s}:{d} ({f})", .{ p.host, p.listen_port, p.target_host, p.active_port, p.active_task });
        } else {
            log.info("reaped dead proxy {s}:{d} ({f})", .{ p.host, p.listen_port, p.active_task });
            swapRemove(Proxy, &state.proxies, idx);
            dirty = true;
            continue;
        };

        const live = self.ensureLiveProxy(
            p.listen_port,
            p.host,
            p.target_host,
            p.active_port,
        ) catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            log.err("failed to restore proxy {s}:{d}: {any}", .{ p.host, p.listen_port, err });
            idx += 1;
            continue;
        };
        log.info("restored proxy {s}:{d} -> {s}:{d} ({f})", .{ p.host, p.listen_port, p.target_host, p.active_port, p.active_task });

        if (!active_dead) if (newest) |na|
            if (na.task.deployment.gt(p.active_task.deployment)) {
                const watched = try na.task.dupe(gpa);
                errdefer watched.freeDuped(gpa);
                log.info("resuming proxy swap watcher {s}:{d} for {f} (backend {d})", .{ p.host, p.listen_port, na.task, na.port });
                _ = try spawn(io, watchSwap, .{ gpa, io, live, watched, na.port, na.created_at, config.grace_period_s }, .{ .group = self.bg_group });
            };

        idx += 1;
    }

    if (dirty)
        state.save(gpa, io) catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            log.err("failed to save state after init: {any}", .{err});
        };

    log.info("initialized from {s}: {d} allocation(s), {d} binding(s), {d} live proxy(ies)", .{
        state_path, state.allocations.len, state.bindings.len, self.proxies.items.len,
    });
    return self;
}

pub fn deinit(self: *@This()) void {
    self.bg_group.cancel(self.io);
    for (self.proxies.items) |proxy| {
        proxy.closing.store(true, .release);
        proxy.server.deinit(self.io);
        proxy.accept_group.cancel(self.io);
        self.gpa.free(proxy.host);
        self.gpa.destroy(proxy);
    }
    self.proxies.deinit(self.gpa);
    self.gpa.destroy(self.bg_group);
    self.gpa.free(self.config.default_host);
    self.* = undefined;
}

pub fn call(
    self: *@This(),
    ctx: *plugin.Context,
    req: proto.plugin.call.Req,
) !proto.Rm(proto.plugin.call.Res) {
    try self.config_lock.lockShared(self.io);
    defer self.config_lock.unlockShared(self.io);
    const config = self.config;
    const is_cross_ws = if (std.mem.lastIndexOfScalar(u8, req.spec, '.')) |dot|
        dot > 0
    else
        false;

    const lock_file = State.lock(
        self.io,
        if (is_cross_ws)
            .shared
        else
            .exclusive,
    ) catch |err| {
        if (err == error.Canceled)
            return error.Canceled;
        log.err("failed to acquire state lock: {any}", .{err});
        return .{ .err = .take(@errorName(err), "failed to acquire port state lock") };
    };
    defer lock_file.close(self.io);

    var state = State.loadLeaky(ctx.ara, self.io) catch |err| {
        if (err == error.Canceled)
            return error.Canceled;
        log.err("failed to load state: {any}", .{err});
        return .{ .err = .take(@errorName(err), "failed to load port state") };
    };

    const reaped = if (is_cross_ws)
        false
    else
        try state.reap(self.gpa, self.io, config.grace_period_s);

    const result = switch (try self.resolveCallLeaky(ctx.ara, self.io, config, &state, req)) {
        .ok => |v| v,
        .err => |err| return .{ .err = err },
    };
    if (!is_cross_ws and (result.changed or reaped))
        state.save(self.gpa, self.io) catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            log.err("failed to save state: {any}", .{err});
            return .{ .err = .take(@errorName(err), "failed to save port state") };
        };

    var vars: zoton.Map([]const u8) = .empty;
    const port_str = try ctx.ara.print("{d}", .{result.port});
    try vars.set(ctx.ara, "port", port_str);
    return .{ .ok = .{
        .namespace = .{ .vars = vars },
    } };
}

fn resolveCallLeaky(
    self: *@This(),
    ara: std.mem.Allocator,
    io: std.Io,
    config: Config,
    state: *State,
    req: proto.plugin.call.Req,
) !proto.Rm(struct { port: u16, changed: bool }) {
    const host = req.namespace.vars.get("host") orelse config.default_host;
    const target_host = req.namespace.vars.get("target_host") orelse config.default_host;
    if (!isAllowedHost(host, config))
        return .{ .err = .take("Unauthorized", try ara.print("host '{s}' is not permitted (set allow_public_bind = true to allow non-loopback binds)", .{host})) };
    if (!isAllowedHost(target_host, config))
        return .{ .err = .take("Unauthorized", try ara.print("target_host '{s}' is not permitted", .{target_host})) };
    const spec = req.spec;

    if (spec.len == 0) {
        const port = state.allocPortLeaky(ara, io, req.task, host, config) catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            log.err("alloc failed for {f}: {any}", .{ req.task, err });
            return .{ .err = .take(@errorName(err), try ara.print("failed to allocate port on {s}", .{host})) };
        };
        return .{ .ok = .{ .port = port, .changed = true } };
    }

    const parsed: struct { port: u16, changed: bool, is_proxy: bool } = if (std.mem.lastIndexOfScalar(u8, spec, '.')) |dot| dot: {
        const tail = spec[dot + 1 ..];
        if (dot == 0) {
            const is_proxy = std.mem.startsWith(u8, tail, "@");
            const bind_name = if (is_proxy)
                tail[1..]
            else
                tail;
            if (!domain.isValidName(bind_name, false))
                return .{ .err = .take("InvalidArgument", try ara.print("invalid exposed port name '{s}'", .{bind_name})) };
            const res = state.bindPortLeaky(ara, io, req.task.workspace, bind_name, true, host, config) catch |err| {
                if (err == error.Canceled)
                    return error.Canceled;
                log.err("bind '.{s}' failed for {f}: {any}", .{ bind_name, req.task, err });
                return .{ .err = .take(@errorName(err), try ara.print("failed to bind exposed port '.{s}' on {s}", .{ bind_name, host })) };
            };
            break :dot .{ .port = res.port, .changed = res.changed, .is_proxy = is_proxy };
        } else {
            const target_ws = spec[0..dot];
            if (!domain.isValidName(target_ws, true) or !domain.isValidName(tail, false))
                return .{ .err = .take("InvalidArgument", try ara.print("invalid port reference '{s}'", .{spec})) };
            const port = state.getExposedBinding(target_ws, tail) orelse {
                log.debug("exposed port {s}.{s} not found", .{ target_ws, tail });
                return .{ .err = .take("NotFound", try ara.print("exposed port '{s}.{s}' not found", .{ target_ws, tail })) };
            };
            break :dot .{ .port = port, .changed = false, .is_proxy = false };
        }
    } else local: {
        const is_proxy = std.mem.startsWith(u8, spec, "@");
        const raw = if (is_proxy)
            spec[1..]
        else
            spec;
        if (std.fmt.parseInt(u16, raw, 10)) |fixed_port| {
            if (fixed_port == 0 or !is_proxy)
                return .{ .err = .take(
                    "InvalidArgument",
                    try ara.print(
                        "invalid port spec '{s}' (fixed ports require '@' prefix and must be non-zero)",
                        .{spec},
                    ),
                ) };

            if (!isAllowedListenPort(fixed_port, config))
                return .{ .err = .take(
                    "Unauthorized",
                    try ara.print(
                        "fixed port {d} is outside the permitted port policy",
                        .{fixed_port},
                    ),
                ) };

            break :local .{ .port = fixed_port, .changed = false, .is_proxy = true };
        } else |_| {}
        if (!domain.isValidName(raw, false))
            return .{ .err = .take("InvalidArgument", try ara.print("invalid port name '{s}'", .{raw})) };
        const res = state.bindPortLeaky(ara, io, req.task.workspace, raw, false, host, config) catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            log.err("bind '{s}' failed for {f}: {any}", .{ raw, req.task, err });
            return .{ .err = .take(@errorName(err), try ara.print("failed to bind port '{s}' on {s}", .{ raw, host })) };
        };
        break :local .{ .port = res.port, .changed = res.changed, .is_proxy = is_proxy };
    };

    if (!parsed.is_proxy)
        return .{ .ok = .{ .port = parsed.port, .changed = parsed.changed } };

    const backend_port = self.setupProxyLeaky(ara, io, config, state, req.task, host, target_host, parsed.port) catch |err| {
        if (err == error.Canceled)
            return error.Canceled;
        log.err("proxy {s}:{d} failed for {f}: {any}", .{ host, parsed.port, req.task, err });
        return .{ .err = .take(@errorName(err), try ara.print("failed to setup proxy on {s}:{d}", .{ host, parsed.port })) };
    };
    return .{ .ok = .{ .port = backend_port, .changed = true } };
}

fn isAllowedHost(host: []const u8, config: Config) bool {
    const addr = std.Io.net.IpAddress.parse(host, 0) catch return false;
    if (config.allow_public_bind or std.mem.eql(u8, host, config.default_host))
        return true;
    return switch (addr) {
        .ip4 => |v4| v4.bytes[0] == 127,
        .ip6 => |v6| std.mem.eql(u8, &v6.bytes, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }),
    };
}

fn isAllowedListenPort(port: u16, config: Config) bool {
    return if (port < 1024 and !config.allow_privileged_ports)
        false
    else if (config.port_min > 0 and config.port_max >= config.port_min)
        port >= config.port_min and port <= config.port_max
    else
        true;
}

fn sameOwner(a: Task.Id, b: Task.Id) bool {
    return std.mem.eql(u8, a.workspace, b.workspace) and std.mem.eql(u8, a.pipeline, b.pipeline);
}

fn nowSeconds(io: std.Io) i64 {
    return std.Io.Clock.now(.real, io).toSeconds();
}

fn canBindPort(io: std.Io, host: []const u8, port: u16) std.Io.Cancelable!bool {
    const addr = std.Io.net.IpAddress.parse(host, port) catch return false;
    var srv = addr.listen(io, .{ .reuse_address = true }) catch |err|
        if (err == error.Canceled)
            return error.Canceled
        else
            return false;
    srv.deinit(io);
    return true;
}

fn isTaskDead(gpa: std.mem.Allocator, io: std.Io, id: Task.Id, created_at: i64, grace_period_s: i64) std.Io.Cancelable!bool {
    const task: Task = .{ .id = id };
    return if (task.readStatus(gpa, io)) |status| switch (status) {
        .done, .failed, .killed, .skipped => true,
        .preparing, .running, .serving, .harvesting, .frozen, .not_found => false,
    } else |err| dead: {
        if (err == error.Canceled)
            return error.Canceled;
        const now = nowSeconds(io);
        break :dead if (now >= created_at and now - created_at < grace_period_s)
            false
        else
            !(task.isActive(gpa, io) catch |aerr|
                if (aerr == error.Canceled)
                    return error.Canceled
                else
                    false);
    };
}

fn ensureLiveProxy(self: *@This(), listen_port: u16, host: []const u8, target_host: []const u8, active_port: u16) !*LiveProxy {
    const parsed_target = try std.Io.net.IpAddress.parse(target_host, 0);

    try self.proxies_lock.lock(self.io);
    defer self.proxies_lock.unlock(self.io);

    for (self.proxies.items) |proxy| {
        if (proxy.listen_port != listen_port)
            continue;
        if (!std.mem.eql(u8, proxy.host, host)) {
            const addr = try std.Io.net.IpAddress.parse(host, listen_port);
            var new_srv = try addr.listen(self.io, .{ .reuse_address = true });
            errdefer new_srv.deinit(self.io);
            const owned_host = try self.gpa.dupe(u8, host);
            errdefer self.gpa.free(owned_host);

            proxy.closing.store(true, .release);
            proxy.server.deinit(self.io);
            proxy.accept_group.cancel(self.io);
            proxy.accept_group = .init;
            proxy.closing.store(false, .release);
            proxy.server = new_srv;
            self.gpa.free(proxy.host);
            proxy.host = owned_host;
            _ = try spawn(self.io, acceptLoop, .{ self.io, self.bg_group, proxy }, .{ .group = &proxy.accept_group });
        }
        try proxy.target_lock.lock(self.io);
        proxy.target_addr = parsed_target;
        proxy.target_lock.unlock(self.io);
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
        .target_addr = parsed_target,
        .active_port = .init(active_port),
        .server = srv,
    };

    try self.proxies.append(self.gpa, proxy);
    _ = try spawn(self.io, acceptLoop, .{ self.io, self.bg_group, proxy }, .{ .group = &proxy.accept_group });
    return proxy;
}

fn setupProxyLeaky(
    self: *@This(),
    ara: std.mem.Allocator,
    io: std.Io,
    config: Config,
    state: *State,
    task_id: Task.Id,
    host: []const u8,
    target_host: []const u8,
    listen_port: u16,
) !u16 {
    const now = nowSeconds(io);
    const grace_period_s = config.grace_period_s;

    for (state.bindings) |b|
        if (b.port == listen_port and !std.mem.eql(u8, b.workspace, task_id.workspace))
            return error.PortInUseByOther;
    for (state.allocations) |a|
        if (a.port == listen_port and !sameOwner(a.task, task_id) and !(try isTaskDead(self.gpa, io, a.task, a.created_at, grace_period_s)))
            return error.PortInUseByOther;

    if (state.findProxy(listen_port)) |existing| {
        const old_dead = try isTaskDead(self.gpa, io, existing.active_task, existing.created_at, grace_period_s);
        if (!sameOwner(existing.active_task, task_id) and !old_dead)
            return error.PortInUseByOther;

        if (!old_dead and existing.active_task.eql(task_id) and std.mem.eql(u8, existing.host, host) and std.mem.eql(u8, existing.target_host, target_host)) {
            try state.ensureAllocationLeaky(ara, existing.active_port, task_id, existing.created_at);
            _ = try self.ensureLiveProxy(listen_port, host, target_host, existing.active_port);
            return existing.active_port;
        }

        const backend_port = try state.allocPortLeaky(ara, io, task_id, target_host, config);
        if (old_dead or existing.active_task.deployment.eql(task_id.deployment)) {
            _ = try self.ensureLiveProxy(listen_port, host, target_host, backend_port);
            existing.* = .{
                .listen_port = listen_port,
                .host = host,
                .target_host = target_host,
                .active_port = backend_port,
                .active_task = task_id,
                .created_at = now,
            };
            log.info("proxy {s}:{d} switched immediately -> {s}:{d} ({f})", .{ host, listen_port, target_host, backend_port, task_id });
        } else {
            const live = try self.ensureLiveProxy(listen_port, existing.host, existing.target_host, existing.active_port);
            const watched = try task_id.dupe(self.gpa);
            errdefer watched.freeDuped(self.gpa);
            log.info("proxy {s}:{d} watching {f} (backend {d}) for swap", .{ existing.host, listen_port, task_id, backend_port });
            _ = try spawn(io, watchSwap, .{ self.gpa, io, live, watched, backend_port, now, grace_period_s }, .{ .group = self.bg_group });
        }
        return backend_port;
    } else {
        const backend_port = try state.allocPortLeaky(ara, io, task_id, target_host, config);
        _ = try self.ensureLiveProxy(listen_port, host, target_host, backend_port);
        try appendLeaky(ara, Proxy, &state.proxies, .{
            .listen_port = listen_port,
            .host = host,
            .target_host = target_host,
            .active_port = backend_port,
            .active_task = task_id,
            .created_at = now,
        });
        log.info("proxy listening on {s}:{d} -> {s}:{d} ({f})", .{ host, listen_port, target_host, backend_port, task_id });
        return backend_port;
    }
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
    const lock_file = try State.lock(io, .exclusive);
    defer lock_file.close(io);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var state = try State.loadLeaky(arena.allocator(), io);
    const current = state.findProxy(proxy.listen_port) orelse return;
    if (!sameOwner(current.active_task, new_task_id) or current.active_task.deployment.gt(new_task_id.deployment))
        return;

    const host = current.host;
    current.active_port = new_port;
    current.active_task = new_task_id;
    current.created_at = created_at;
    try state.save(gpa, io);
    proxy.active_port.store(new_port, .release);
    log.info("proxy {s}:{d} swapped ({s}) -> {s}:{d} ({f})", .{ host, proxy.listen_port, reason, current.target_host, new_port, new_task_id });
}

fn watchSwap(
    gpa: std.mem.Allocator,
    io: std.Io,
    proxy: *LiveProxy,
    new_task_id: Task.Id,
    new_port: u16,
    created_at: i64,
    grace_period_s: i64,
) !void {
    defer new_task_id.freeDuped(gpa);
    const new_task: Task = .{ .id = new_task_id };

    var last: ?Task.Status = null;
    while (true) {
        if (try new_task.pollStatus(gpa, io, last, .fromMilliseconds(100), .fromMilliseconds(500))) |status| {
            last = status;
            switch (status) {
                .serving => return try commitProxySwap(gpa, io, proxy, new_task_id, new_port, created_at, "serving"),
                .done, .failed, .killed, .skipped => {
                    log.info("proxy :{d} canceled swap for {f} (status {s})", .{ proxy.listen_port, new_task_id, @tagName(status) });
                    return;
                },
                .preparing, .running, .harvesting, .frozen, .not_found => {},
            }
        } else if (last == null) {
            const now = nowSeconds(io);
            if (now >= created_at and now - created_at > grace_period_s and !(new_task.isActive(gpa, io) catch |err|
                if (err == error.Canceled)
                    return error.Canceled
                else
                    false))
                return;
        }

        const old_dead = old_dead: {
            const lock_file = State.lock(io, .shared) catch |err|
                if (err == error.Canceled)
                    return error.Canceled
                else
                    break :old_dead false;
            defer lock_file.close(io);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var state = State.loadLeaky(arena.allocator(), io) catch |err|
                if (err == error.Canceled)
                    return error.Canceled
                else
                    break :old_dead false;
            const current = state.findProxy(proxy.listen_port) orelse return;
            if (current.active_task.deployment.gt(new_task_id.deployment))
                return;
            break :old_dead try isTaskDead(gpa, io, current.active_task, current.created_at, grace_period_s);
        };
        if (old_dead)
            return try commitProxySwap(gpa, io, proxy, new_task_id, new_port, created_at, "old task exited");
    }
}

fn acceptLoop(io: std.Io, bg_group: *std.Io.Group, proxy: *LiveProxy) !void {
    while (!proxy.closing.load(.acquire)) {
        const client = proxy.server.accept(io) catch |err| {
            if (err == error.Canceled or proxy.closing.load(.acquire))
                return;
            switch (err) {
                error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => continue,
                else => return,
            }
        };
        proxy.target_lock.lock(io) catch {
            client.close(io);
            return;
        };
        var target = proxy.target_addr;
        proxy.target_lock.unlock(io);
        target.setPort(proxy.active_port.load(.acquire));
        _ = spawn(
            io,
            forwardConn,
            .{ io, client, target },
            .{ .group = bg_group },
        ) catch |err| {
            client.close(io);
            if (err == error.Canceled)
                return error.Canceled;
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

fn forwardConn(io: std.Io, client: std.Io.net.Stream, target: std.Io.net.IpAddress) !void {
    defer client.close(io);
    const upstream = target.connect(io, .{ .mode = .stream }) catch return;
    defer upstream.close(io);

    var group: std.Io.Group = .init;
    defer group.cancel(io);
    _ = try spawn(io, pipeHalf, .{ io, client, upstream }, .{ .group = &group });
    _ = try spawn(io, pipeHalf, .{ io, upstream, client }, .{ .group = &group });
    try group.await(io);
}

pub fn taskSpawn(_: *@This(), _: *plugin.Context, _: Task.Spec) !void {}

pub fn reload(self: *@This(), _: *plugin.Context, config: Config) !proto.Rm(proto.plugin.reload.Res) {
    const owned = try config.dupe(self.gpa);
    errdefer self.gpa.free(owned.default_host);

    try self.config_lock.lock(self.io);
    defer self.config_lock.unlock(self.io);

    self.gpa.free(self.config.default_host);
    self.config = owned;
    return .{ .ok = .{} };
}
