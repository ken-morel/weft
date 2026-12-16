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
    recv_consumed: u16,
    remote: ?u16,
};

gpa: std.mem.Allocator,
arena: std.heap.ArenaAllocator,

ports: []Port,
foreign: []?u16,
queue_size: u8,
dead: std.atomic.Value(bool),
ports_semaphore: std.Io.Semaphore,
ports_lock: std.Io.Mutex,

reader: *std.Io.Reader,
writer: *std.Io.Writer,
read_lock: std.Io.Mutex,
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
            self.port.recv_consumed += 1;
            if (self.port.recv_consumed >= @max(1, self.warp.queue_size / 2)) {
                const credits = self.port.recv_consumed;
                self.port.recv_consumed = 0;
                self.warp.writeFrame(io, self.port, .credit, credits, &.{}) catch {};
            }
        }
        return item;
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
        .ports_semaphore = .{ .permits = n_ports },
        .ports_lock = .init,
        .reader = r,
        .writer = w,
        .read_lock = .init,
        .write_lock = .init,
    };
}

pub fn deinit(self: *@This()) void {
    self.arena.deinit();
}

pub fn shutdown(self: *@This(), io: std.Io) void {
    if (self.dead.swap(true, .acq_rel))
        return;
    for (self.ports) |*port| {
        port.peer_closed.store(true, .release);
        port.queue.close(io);
        port.send_credits.post(io);
    }
    self.ports_semaphore.post(io);
}

pub fn lockPort(self: *@This(), io: std.Io) !*Port {
    if (self.dead.load(.acquire))
        return error.Closed;
    try self.ports_semaphore.wait(io);
    if (self.dead.load(.acquire)) {
        self.ports_semaphore.post(io);
        return error.Closed;
    }
    errdefer self.ports_semaphore.post(io);

    try self.ports_lock.lock(io);
    defer self.ports_lock.unlock(io);

    return for (self.ports) |*port| {
        if (!port.used) {
            port.used = true;
            port.peer_closed.store(false, .release);
            port.send_credits = .{ .permits = self.queue_size };
            port.recv_consumed = 0;
            break port;
        }
    } else unreachable;
}

pub fn releasePort(self: *@This(), io: std.Io, idx: u16) void {
    self.ports_lock.lockUncancelable(io);
    var drain_buf: [8]?[]const u8 = undefined;
    while (true) {
        const n = self.ports[idx].queue.getUncancelable(io, &drain_buf, 0) catch break;
        if (n == 0)
            break;
        for (drain_buf[0..n]) |item|
            if (item) |slice|
                self.gpa.free(slice);
    }
    self.ports[idx].used = false;
    self.ports[idx].remote = null;
    self.ports[idx].peer_closed.store(false, .release);
    self.ports[idx].recv_consumed = 0;
    self.ports_lock.unlock(io);
    self.ports_semaphore.post(io);
}

fn resolvePort(self: *@This(), io: std.Io, header: Header, clear_foreign: bool) !?*Port {
    const idx = if (header.initiator) idx: {
        if (header.port >= self.foreign.len) {
            self.shutdown(io);
            return error.InvalidPort;
        }
        try self.ports_lock.lock(io);
        defer self.ports_lock.unlock(io);
        const mapped = self.foreign[header.port] orelse return null;
        if (clear_foreign)
            self.foreign[header.port] = null;
        break :idx mapped;
    } else if (header.port >= self.ports.len) {
        self.shutdown(io);
        return error.InvalidPort;
    } else header.port;

    const port = &self.ports[idx];
    return if (port.used and port.generation == header.generation)
        port
    else
        null;
}

pub fn accept(self: *@This(), io: std.Io) !Zocket {
    try self.read_lock.lock(io);
    defer self.read_lock.unlock(io);

    return while (true) {
        const header: Header = @bitCast(self.reader.takeInt(
            u64,
            .little,
        ) catch |err| {
            self.shutdown(io);
            return err;
        });
        switch (header.kind) {
            .open => {
                std.debug.assert(header.initiator);
                if (header.port >= self.foreign.len) {
                    self.shutdown(io);
                    return error.InvalidPort;
                }
                const port = try self.lockPort(io);
                port.generation = header.generation;
                port.remote = header.port;

                try self.ports_lock.lock(io);
                self.foreign[header.port] = port.id;
                self.ports_lock.unlock(io);

                break .{ .warp = self, .port = port };
            },
            .close => if (try self.resolvePort(io, header, true)) |port| {
                port.peer_closed.store(true, .release);
                port.send_credits.post(io);
                port.queue.putOne(io, null) catch {};
            },
            .credit => if (try self.resolvePort(io, header, false)) |port|
                for (0..header.len) |_|
                    port.send_credits.post(io),
            .data => {
                const data = self.reader.readAllocAll(
                    self.gpa,
                    header.len,
                ) catch |err| {
                    self.shutdown(io);
                    return err;
                };
                if (try self.resolvePort(io, header, false)) |port| {
                    port.queue.putOne(io, data) catch self.gpa.free(data);
                } else {
                    log.err("Out of order packet ({d} bytes)", .{data.len});
                    self.gpa.free(data);
                }
            },
        }
    };
}

pub fn connect(self: *@This(), io: std.Io) !Zocket {
    const port = try self.lockPort(io);
    errdefer self.releasePort(io, port.id);

    port.generation +%= 1;
    port.remote = null;
    try self.writeFrame(io, port, .open, 0, &.{});
    return .{ .port = port, .warp = self };
}

pub fn send(self: *@This(), io: std.Io, port: *Port, data: []const u8) !void {
    if (data.len > std.math.maxInt(u16))
        return error.PayloadTooLarge;
    if (self.dead.load(.acquire) or port.peer_closed.load(.acquire))
        return error.Closed;

    try port.send_credits.wait(io);
    if (self.dead.load(.acquire) or port.peer_closed.load(.acquire))
        return error.Closed;

    return try self.writeFrame(io, port, .data, @intCast(data.len), data);
}

fn writeFrame(self: *@This(), io: std.Io, port: *Port, kind: Kind, len: u16, payload: []const u8) !void {
    try self.write_lock.lock(io);
    defer self.write_lock.unlock(io);

    if (self.dead.load(.acquire))
        return if (kind == .close or kind == .credit) {} else error.Closed;

    const header: Header = .{
        .generation = port.generation,
        .initiator = port.remote == null,
        .port = port.remote orelse port.id,
        .kind = kind,
        .len = len,
    };
    try self.writer.writeInt(u64, @bitCast(header), .little);
    if (payload.len > 0)
        try self.writer.writeAll(payload);
    return try self.writer.flush();
}
