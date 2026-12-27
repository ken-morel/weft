const std = @import("std");
const log = std.log.scoped(.warp);

const Warp = @This();

pub const Kind = enum(u2) {
    open,
    data,
    close,
    credit,
};

pub const Header = bitpack struct(u64) {
    port: u16,
    generation: u16,
    initiator: bool,
    kind: Kind,
    len: u16 = 0,
    __pad: u13 = 0,
};

pub const Port = struct {
    id: u16,
    generation: u16,
    used: bool,
    peer_closed: std.atomic.Value(bool),
    queue: std.Io.Queue(?[]const u8),
    send_credits: std.Io.Semaphore,
    send_budget: std.atomic.Value(u16),
    recv_in_flight: std.atomic.Value(u16),
    recv_consumed: u16,
    remote: ?u16,
};

gpa: std.mem.Allocator,
arena: std.heap.ArenaAllocator,

ports: []Port,
foreign: []?u16,
queue_size: u8,
dead: std.atomic.Value(bool),
ports_lock: std.Io.Mutex,
ports_cond: std.Io.Condition,

reader: *std.Io.Reader,
writer: *std.Io.Writer,
write_lock: std.Io.Mutex,

pub const Zocket = struct {
    warp: *Warp,
    port: *Port,
    closed: bool = false,

    pub inline fn send(self: *@This(), io: std.Io, data: []const u8) !void {
        return if (self.closed)
            error.Closed
        else
            try self.warp.send(io, self.port, data);
    }

    pub fn recv(self: *@This(), io: std.Io) !?[]const u8 {
        const item = self.port.queue.getOne(
            io,
        ) catch |err| switch (err) {
            error.Closed => return null,
            error.Canceled => return error.Canceled,
        };
        if (item != null) {
            _ = self.port.recv_in_flight.fetchSub(1, .acq_rel);
            if (!self.port.peer_closed.load(.acquire)) {
                self.port.recv_consumed += 1;
                if (self.port.recv_consumed >= @max(1, self.warp.queue_size / 2)) {
                    const credits = self.port.recv_consumed;
                    self.port.recv_consumed = 0;
                    self.warp.writeFrame(io, self.port, .credit, credits, &.{}) catch |err|
                        if (err == error.Canceled)
                            return error.Canceled;
                }
            }
        }
        return item;
    }
    pub fn free(self: *@This(), data: []const u8) void {
        self.warp.gpa.free(data);
    }

    pub fn close(self: *@This(), io: std.Io) !void {
        if (self.closed)
            return;
        self.closed = true;
        defer self.warp.releasePort(io, self.port.id);
        try self.warp.writeFrame(io, self.port, .close, 0, &.{});
    }

    pub fn release(self: *@This(), io: std.Io) void {
        if (self.closed)
            return;
        self.closed = true;
        self.warp.releasePort(io, self.port.id);
    }
};

pub fn init(gpa: std.mem.Allocator, io: std.Io, r: *std.Io.Reader, w: *std.Io.Writer, n_ports: u16, queue_size: u8) !@This() {
    _ = io;
    std.debug.assert(queue_size > 0);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    const ports = try alloc.alloc(Port, n_ports);
    for (0..ports.len) |idx|
        ports[idx] = .{
            .id = @intCast(idx),
            .generation = 0,
            .used = false,
            .peer_closed = .init(false),
            .remote = null,
            .queue = .init(try alloc.alloc(?[]const u8, @as(usize, queue_size) + 1)),
            .send_credits = .{ .permits = queue_size },
            .send_budget = .init(queue_size),
            .recv_in_flight = .init(0),
            .recv_consumed = 0,
        };

    const foreign = try alloc.alloc(?u16, n_ports);
    @memset(foreign, null);

    return .{
        .gpa = gpa,
        .arena = arena,
        .ports = ports,
        .foreign = foreign,
        .queue_size = queue_size,
        .dead = .init(false),
        .ports_lock = .init,
        .ports_cond = .init,
        .reader = r,
        .writer = w,
        .write_lock = .init,
    };
}

fn drainQueue(self: *@This(), io: std.Io, port: *Port) void {
    var drain_buf: [8]?[]const u8 = undefined;
    while (true) {
        const n = port.queue.getUncancelable(io, &drain_buf, 0) catch break;
        if (n == 0)
            break;
        for (drain_buf[0..n]) |item|
            if (item) |slice|
                self.gpa.free(slice);
    }
}

pub fn deinit(self: *@This(), io: std.Io) void {
    for (self.ports) |*port|
        self.drainQueue(io, port);
    self.arena.deinit();
    self.* = undefined;
}

pub fn shutdown(self: *@This(), io: std.Io) void {
    if (self.dead.swap(true, .acq_rel))
        return;
    self.ports_lock.lockUncancelable(io);
    for (self.ports) |*port| {
        port.peer_closed.store(true, .release);
        port.queue.close(io);
        port.send_credits.post(io);
    }
    self.ports_cond.broadcast(io);
    self.ports_lock.unlock(io);
}

fn findFreePort(self: *@This()) ?*Port {
    return for (self.ports) |*port| {
        if (!port.used)
            break port;
    } else null;
}

fn resetPort(self: *@This(), port: *Port, generation: u16, remote: ?u16) void {
    port.used = true;
    port.generation = generation;
    port.remote = remote;
    port.peer_closed.store(false, .release);
    port.send_credits = .{ .permits = self.queue_size };
    port.send_budget.store(self.queue_size, .release);
    port.recv_in_flight.store(0, .release);
    port.recv_consumed = 0;
}

pub fn releasePort(self: *@This(), io: std.Io, idx: u16) void {
    self.ports_lock.lockUncancelable(io);
    const port = &self.ports[idx];
    if (port.remote) |rem|
        if (rem < self.foreign.len and self.foreign[rem] == idx) {
            self.foreign[rem] = null;
        };
    self.drainQueue(io, port);
    port.used = false;
    port.remote = null;
    port.peer_closed.store(false, .release);
    port.recv_in_flight.store(0, .release);
    port.recv_consumed = 0;
    self.ports_cond.signal(io);
    self.ports_lock.unlock(io);
}

fn resolvePortLocked(self: *@This(), header: Header, clear_foreign: bool) !?*Port {
    const idx = if (header.initiator) idx: {
        if (header.port >= self.foreign.len)
            return error.InvalidPort;
        break :idx self.foreign[header.port] orelse return null;
    } else if (header.port >= self.ports.len)
        return error.InvalidPort
    else
        header.port;

    const port = &self.ports[idx];
    if (!port.used or port.generation != header.generation)
        return null;
    if (clear_foreign and header.initiator)
        self.foreign[header.port] = null;
    return port;
}

pub fn accept(self: *@This(), io: std.Io) !Zocket {
    while (true) {
        const header: Header = @fromBackingInt(try self.reader.takeInt(u64, .little));
        switch (header.kind) {
            .open => {
                if (!header.initiator)
                    return error.InvalidPort;
                if (header.port >= self.foreign.len)
                    return error.InvalidPort;

                try self.ports_lock.lock(io);
                if (self.foreign[header.port] != null) {
                    self.ports_lock.unlock(io);
                    return error.InvalidPort;
                }
                const maybe_port = self.findFreePort();
                if (maybe_port) |port| {
                    self.resetPort(port, header.generation, header.port);
                    self.foreign[header.port] = port.id;
                    const zocket: Zocket = .{ .warp = self, .port = port };
                    self.ports_lock.unlock(io);
                    return zocket;
                } else {
                    self.ports_lock.unlock(io);
                    self.writeHeader(io, .{
                        .port = header.port,
                        .generation = header.generation,
                        .initiator = false,
                        .kind = .close,
                    }, &.{}) catch |err|
                        if (err == error.Canceled)
                            return error.Canceled;
                }
            },
            .close => {
                try self.ports_lock.lock(io);
                defer self.ports_lock.unlock(io);
                if (try self.resolvePortLocked(header, true)) |port|
                    if (!port.peer_closed.swap(true, .acq_rel)) {
                        port.send_credits.post(io);
                        _ = port.queue.putUncancelable(io, &.{null}, 0) catch {};
                    };
            },
            .credit => {
                try self.ports_lock.lock(io);
                defer self.ports_lock.unlock(io);
                if (try self.resolvePortLocked(header, false)) |port| {
                    if (!port.peer_closed.load(.acquire)) {
                        const room = @as(u16, self.queue_size) -| port.send_budget.load(.acquire);
                        const add = @min(header.len, room);
                        if (add > 0) {
                            _ = port.send_budget.fetchAdd(add, .acq_rel);
                            for (0..add) |_|
                                port.send_credits.post(io);
                        }
                    }
                }
            },
            .data => {
                const valid = valid: {
                    try self.ports_lock.lock(io);
                    defer self.ports_lock.unlock(io);
                    break :valid (try self.resolvePortLocked(header, false)) != null;
                };
                if (!valid) {
                    try self.reader.discardAll(header.len);
                    log.err("Out of order packet ({d} bytes)", .{header.len});
                    continue;
                }

                const data = try self.reader.readAllocAll(self.gpa, header.len);
                errdefer self.gpa.free(data);

                try self.ports_lock.lock(io);
                defer self.ports_lock.unlock(io);
                if (try self.resolvePortLocked(header, false)) |port| {
                    if (port.peer_closed.load(.acquire) or port.recv_in_flight.load(.acquire) >= self.queue_size) {
                        log.warn("dropping packet ({d} bytes): receive queue full or closed", .{header.len});
                        self.gpa.free(data);
                    } else {
                        const n = port.queue.putUncancelable(io, &.{data}, 0) catch 0;
                        if (n == 1)
                            _ = port.recv_in_flight.fetchAdd(1, .acq_rel)
                        else
                            self.gpa.free(data);
                    }
                } else self.gpa.free(data);
            },
        }
    }
}
pub fn run(self: *@This(), io: std.Io, queue: ?*std.Io.Queue(Zocket)) !void {
    while (true) {
        var zocket = self.accept(io) catch |err| switch (err) {
            error.EndOfStream, error.ReadFailed => return,
            else => return err,
        };
        errdefer zocket.close(io) catch {};
        if (queue) |q|
            try q.putOne(io, zocket)
        else
            zocket.close(io) catch |err|
                if (err == error.Canceled)
                    return error.Canceled;
    }
}

pub fn connect(self: *@This(), io: std.Io) !Zocket {
    const port = port: {
        try self.ports_lock.lock(io);
        defer self.ports_lock.unlock(io);
        while (true) {
            if (self.dead.load(.acquire))
                return error.Closed;
            if (self.findFreePort()) |p| {
                self.resetPort(p, p.generation +% 1, null);
                break :port p;
            }
            try self.ports_cond.wait(io, &self.ports_lock);
        }
    };
    errdefer self.releasePort(io, port.id);

    try self.writeFrame(io, port, .open, 0, &.{});
    return .{ .port = port, .warp = self };
}

pub fn send(self: *@This(), io: std.Io, port: *Port, data: []const u8) !void {
    if (data.len > std.math.maxInt(u16))
        return error.PayloadTooLarge;
    if (self.dead.load(.acquire) or port.peer_closed.load(.acquire))
        return error.Closed;

    try port.send_credits.wait(io);
    if (self.dead.load(.acquire) or port.peer_closed.load(.acquire)) {
        port.send_credits.post(io);
        return error.Closed;
    }
    _ = port.send_budget.fetchSub(1, .acq_rel);

    return try self.writeFrame(io, port, .data, @intCast(data.len), data);
}

fn writeFrame(self: *@This(), io: std.Io, port: *Port, kind: Kind, len: u16, payload: []const u8) !void {
    return try self.writeHeader(io, .{
        .generation = port.generation,
        .initiator = port.remote == null,
        .port = port.remote orelse port.id,
        .kind = kind,
        .len = len,
    }, payload);
}

fn writeHeader(self: *@This(), io: std.Io, header: Header, payload: []const u8) !void {
    try self.write_lock.lock(io);
    defer self.write_lock.unlock(io);

    if (self.dead.load(.acquire))
        return if (header.kind == .close or header.kind == .credit) {} else error.Closed;

    try self.writer.writeInt(u64, @backingInt(header), .little);
    if (payload.len > 0)
        try self.writer.writeAll(payload);
    return try self.writer.flush();
}
