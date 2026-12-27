const std = @import("std");

const Project = @import("../client/Project.zig");
const spawn = @import("../domain/spawn.zig").spawn;
const Weft = @import("../domain/Weft.zig");
const Warp = @import("Warp");
pub const Connection = @import("../wire/Connection.zig");
const Crypt = @import("../wire/Crypt.zig");
const Identity = @import("../wire/Identity.zig");
const Nonce = @import("../wire/Nonce.zig");
const ClientInstall = @import("ClientInstall.zig");
const Remote = @import("Remote.zig");

const Client = @This();

pub const Transport = union(enum) {
    net: struct {
        stream: std.Io.net.Stream,
        reader: std.Io.net.Stream.Reader,
        writer: std.Io.net.Stream.Writer,
    },
    stdio: struct {
        child: std.process.Child,
        reader: std.Io.File.Reader,
        writer: std.Io.File.Writer,
    },
};

const raw_buf_len: usize = 4 << 10;
const crypt_read_buf_len: usize = 64;
const total_buf_len: usize = raw_buf_len * 2 + Crypt.stream_chunk_size * 2 + crypt_read_buf_len;

address: Remote.Address,
transport: Transport,
buffer: []u8,
crypt_reader: Crypt.Reader,
crypt_writer: Crypt.Writer,
warp: Warp,
pump_group: std.Io.Group,

fn createTake(
    gpa: std.mem.Allocator,
    io: std.Io,
    address: Remote.Address,
    transport: Transport,
    identity: Identity,
) !*@This() {
    const self = try gpa.create(@This());
    errdefer gpa.destroy(self);

    var addr_clone = try address.dupe(gpa);
    errdefer addr_clone.deinit(gpa);

    const buffer = try gpa.alloc(u8, total_buf_len);
    errdefer gpa.free(buffer);

    self.address = addr_clone;
    self.transport = transport;
    self.buffer = buffer;
    self.pump_group = .init;

    const reader_buf = buffer[0..raw_buf_len];
    const writer_buf = buffer[raw_buf_len .. raw_buf_len * 2];
    const crypt_chunk_buf = buffer[raw_buf_len * 2 .. raw_buf_len * 2 + Crypt.stream_chunk_size];
    const crypt_w_buf = buffer[raw_buf_len * 2 + Crypt.stream_chunk_size .. raw_buf_len * 2 + Crypt.stream_chunk_size * 2];
    const crypt_r_buf = buffer[raw_buf_len * 2 + Crypt.stream_chunk_size * 2 ..];

    const reader, const writer = switch (self.transport) {
        .net => |*n| n: {
            n.reader = n.stream.reader(io, reader_buf);
            n.writer = n.stream.writer(io, writer_buf);
            break :n .{ &n.reader.interface, &n.writer.interface };
        },
        .stdio => |*s| s: {
            s.reader = (s.child.stdout orelse unreachable).reader(io, reader_buf);
            s.writer = (s.child.stdin orelse unreachable).writer(io, writer_buf);
            break :s .{ &s.reader.interface, &s.writer.interface };
        },
    };

    const temp_dh = std.crypto.dh.X25519.KeyPair.generate(io);
    const out_nonce = try Nonce.random(io);

    const hello: Crypt.ClientHello = .{
        .client_public = identity.publicKey(),
        .client_temp_pub = temp_dh.public_key,
        .client_nonce = out_nonce.toBytes(),
    };

    try writer.writeAll(std.mem.asBytes(&hello));
    try writer.flush();

    var challenge_msg: Crypt.ServerChallenge = undefined;
    try reader.readSliceAll(std.mem.asBytes(&challenge_msg));
    switch (challenge_msg.status) {
        .ok => {},
        .unauthorized => return error.ClientUnauthorized,
        else => return error.InvalidServerChallenge,
    }

    const transcript = Crypt.handshakeTranscript(&hello, &challenge_msg);
    const sig = try identity.sign(&transcript);

    const auth: Crypt.ClientAuth = .{
        .signature = sig.toBytes(),
    };
    try writer.writeAll(std.mem.asBytes(&auth));
    try writer.flush();

    const shared_secret = try std.crypto.dh.X25519.scalarmult(
        temp_dh.secret_key,
        challenge_msg.server_temp_pub,
    );
    const keys = Crypt.deriveKeys(&shared_secret, &transcript);

    var in_nonce_bytes = challenge_msg.server_nonce;
    const in_nonce = try Nonce.fromBytes(&in_nonce_bytes);

    self.crypt_reader = .init(reader, .init(&keys.s2c, in_nonce), crypt_chunk_buf, crypt_r_buf);
    self.crypt_writer = .init(writer, .init(&keys.c2s, out_nonce), crypt_w_buf);

    self.warp = try Warp.init(
        gpa,
        io,
        &self.crypt_reader.interface,
        &self.crypt_writer.interface,
        @max(1, challenge_msg.max_zockets),
        @max(1, challenge_msg.queue_size),
    );
    errdefer self.warp.deinit(io);

    _ = try spawn(io, Warp.run, .{ &self.warp, io, null }, .{ .group = &self.pump_group });
    return self;
}

fn connect(gpa: std.mem.Allocator, io: std.Io, addr: Remote.Address, identity: Identity, env: ?*const std.process.Environ.Map, timeout: std.Io.Timeout) !*@This() {
    const transport: Transport = transport: switch (addr) {
        .provided => return error.UnresolvedAddress,
        .stdio => |cmd| {
            if (cmd.len == 0)
                return error.EmptyCommand;

            const child = try std.process.spawn(io, .{
                .argv = cmd,
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .inherit,
                .environ_map = env,
            });
            break :transport .{
                .stdio = .{
                    .child = child,
                    .reader = undefined,
                    .writer = undefined,
                },
            };
        },
        .ip => |ip| {
            const stream = try ip.connect(io, .{
                .mode = .stream,
                .protocol = .tcp,
                // .timeout = timeout, //TODO: Reactivate as timeouts get's stabilized in master
            });
            _ = timeout;
            break :transport .{
                .net = .{
                    .stream = stream,
                    .reader = undefined,
                    .writer = undefined,
                },
            };
        },
    };
    errdefer switch (transport) {
        .stdio => |s| {
            var child = s.child;
            child.kill(io);
        },
        .net => |n| n.stream.close(io),
    };
    return try createTake(gpa, io, addr, transport, identity);
}

pub fn destroy(self: *@This(), alloc: std.mem.Allocator, io: std.Io) void {
    self.warp.shutdown(io);
    self.pump_group.cancel(io);
    self.crypt_writer.finish() catch {};
    switch (self.transport) {
        .net => |*n| n.stream.close(io),
        .stdio => |*s| s.child.kill(io),
    }
    self.warp.deinit(io);
    self.address.deinit(alloc);
    alloc.free(self.buffer);
    alloc.destroy(self);
}

const Provider = struct {
    arena: std.heap.ArenaAllocator,
    cmd: []const []const u8,
    child: std.process.Child,
    resolved: Remote.Address,
};

const max_resolve_depth = 8;

pub const Manager = struct {
    clients: std.ArrayList(*Client),
    retired: std.ArrayList(*Client),
    lock: std.Io.Mutex,
    providers: std.ArrayList(*Provider),
    provider_lock: std.Io.Mutex,

    gpa: std.mem.Allocator,
    identity: Identity,
    env: ?*const std.process.Environ.Map,
    inst: ?ClientInstall = null,
    project: ?Project = null,

    timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromSeconds(30),
        .clock = .awake,
    } },

    pub fn create(gpa: std.mem.Allocator, identity: Identity, env: ?*const std.process.Environ.Map) !*@This() {
        const self = try gpa.create(@This());
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .clients = .empty,
            .retired = .empty,
            .lock = .init,
            .providers = .empty,
            .provider_lock = .init,
            .identity = identity,
            .env = env,
        };
        return self;
    }

    pub fn connect(self: *@This(), io: std.Io, addr: Remote.Address) !Connection {
        const log = std.log.scoped(.client_connect);
        var current = addr;
        const resolved: Remote.Address = for (0..max_resolve_depth) |_| {
            switch (current) {
                .provided => |cmd| current = try self.resolveProvided(io, cmd),
                .ip, .stdio => break current,
            }
        } else {
            log.err("remote address resolution is more than {d} levels deep", .{max_resolve_depth});
            return error.AddressResolutionTooDeep;
        };
        return try self.connectResolved(io, resolved);
    }

    fn resolveProvided(self: *@This(), io: std.Io, cmd: []const []const u8) !Remote.Address {
        const log = std.log.scoped(.client_provider);
        try self.provider_lock.lock(io);
        defer self.provider_lock.unlock(io);

        const provider: *Provider = for (self.providers.items) |p| {
            if (Remote.Address.cmdEql(p.cmd, cmd))
                break p;
        } else provider: {
            if (cmd.len == 0)
                return error.EmptyCommand;

            const new_provider = try self.gpa.create(Provider);
            errdefer self.gpa.destroy(new_provider);
            new_provider.arena = .init(self.gpa);
            errdefer new_provider.arena.deinit();
            const ara = new_provider.arena.allocator();

            new_provider.cmd = try Remote.Address.dupeCmd(ara, cmd);
            log.debug("spawning address provider '{s}'", .{cmd[0]});
            new_provider.child = try std.process.spawn(io, .{
                .argv = new_provider.cmd,
                .stdin = .ignore,
                .stdout = .pipe,
                .stderr = .inherit,
                .environ_map = self.env,
            });
            errdefer new_provider.child.kill(io);

            var buf: [1 << 9]u8 = undefined;
            var reader = (new_provider.child.stdout orelse unreachable).reader(io, &buf);
            const line = reader.interface.takeDelimiterExclusive(
                '\n',
            ) catch |err| {
                if (err == error.ReadFailed)
                    if (reader.err) |re|
                        if (re == error.Canceled)
                            return error.Canceled;
                log.err("address provider '{s}' did not print an address on its first line: {any}", .{ cmd[0], err });
                return error.ProviderNoAddress;
            };
            const addr_str = std.mem.trim(u8, line, " \t\r");
            log.debug("address provider '{s}' returned '{s}'", .{ cmd[0], addr_str });

            new_provider.resolved = try Remote.Address.resolveLeaky(ara, ara, io, addr_str, self.inst, self.project);
            try self.providers.append(self.gpa, new_provider);
            break :provider new_provider;
        };
        return provider.resolved;
    }

    fn retireLocked(self: *@This(), io: std.Io, c: *Client) void {
        c.warp.shutdown(io);
        self.retired.append(self.gpa, c) catch c.destroy(self.gpa, io);
    }

    fn getOrConnectClient(self: *@This(), io: std.Io, addr: Remote.Address) !*Client {
        try self.lock.lock(io);
        defer self.lock.unlock(io);

        var idx: usize = 0;
        while (idx < self.clients.items.len) {
            const c = self.clients.items[idx];
            if (c.address.cmp(addr)) {
                if (!c.warp.dead.load(.acquire))
                    return c;
                _ = self.clients.swapRemove(idx);
                self.retireLocked(io, c);
                continue;
            }
            idx += 1;
        }

        const client: *Client = try Client.connect(
            self.gpa,
            io,
            addr,
            self.identity,
            self.env,
            self.timeout,
        );
        errdefer client.destroy(self.gpa, io);

        try self.clients.append(self.gpa, client);
        return client;
    }

    pub fn disconnect(self: *@This(), io: std.Io, addr: Remote.Address) void {
        var current = addr;
        const resolved: Remote.Address = for (0..max_resolve_depth) |_| {
            switch (current) {
                .provided => |cmd| current = self.resolveProvided(io, cmd) catch return,
                .ip, .stdio => break current,
            }
        } else return;

        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);

        var idx: usize = 0;
        while (idx < self.clients.items.len) {
            const c = self.clients.items[idx];
            if (c.address.cmp(resolved)) {
                _ = self.clients.swapRemove(idx);
                self.retireLocked(io, c);
                continue;
            }
            idx += 1;
        }
    }

    fn evictClient(self: *@This(), io: std.Io, target: *Client) void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);

        var idx: usize = 0;
        while (idx < self.clients.items.len) {
            if (self.clients.items[idx] == target) {
                _ = self.clients.swapRemove(idx);
                self.retireLocked(io, target);
                return;
            }
            idx += 1;
        }
    }

    fn connectResolved(self: *@This(), io: std.Io, addr: Remote.Address) !Connection {
        const client = try self.getOrConnectClient(io, addr);
        const zocket = client.warp.connect(
            io,
        ) catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            self.evictClient(io, client);
            const fresh = try self.getOrConnectClient(io, addr);
            return .init(io, try fresh.warp.connect(io));
        };
        return .init(io, zocket);
    }

    pub fn destroy(self: *@This(), io: std.Io) void {
        for (self.clients.items) |c|
            c.destroy(self.gpa, io);
        self.clients.deinit(self.gpa);
        for (self.retired.items) |c|
            c.destroy(self.gpa, io);
        self.retired.deinit(self.gpa);
        for (self.providers.items) |p| {
            p.child.kill(io);
            p.arena.deinit();
            self.gpa.destroy(p);
        }
        self.providers.deinit(self.gpa);
        self.gpa.destroy(self);
    }
};
