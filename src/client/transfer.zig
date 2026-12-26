const std = @import("std");

const proto = @import("../domain/proto.zig");
const spawn = @import("../domain/spawn.zig").spawn;
const Task = @import("../domain/Task.zig");
const sizes = @import("sizes");
const Connection = @import("../wire/Connection.zig");
const transfer = @import("../wire/transfer.zig");
const View = @import("View.zig");

pub fn pullDir(
    gpa: std.mem.Allocator,
    io: std.Io,
    conn: *Connection,
    task_id: Task.Id,
    dir_path: []const u8,
    view: *View,
    remote_name: []const u8,
    artifact: []const u8,
    decompress: bool,
) !void {
    const conn_buffer = try gpa.alloc(u8, Connection.max_packet_size);
    defer gpa.free(conn_buffer);

    try conn.sendObject(conn_buffer, proto.Request, .artifact_pull);
    try conn.sendObject(
        conn_buffer,
        proto.artifact.pull.Req,
        .{ .id = task_id },
    );

    var status: transfer.Status = .init;

    var group: std.Io.Group = .init;

    _ = try spawn(io, transfer.pull, .{ gpa, io, conn, dir_path, decompress, &status }, .{ .group = &group });

    {
        errdefer group.cancel(io);
        while (!status.done.load(.acquire)) : (try io.sleep(.fromMilliseconds(100), .awake))
            try view.setTransfer(
                io,
                artifact,
                remote_name,
                status.getCompressed(),
                .pulling,
                progress(&status),
                status.bytes_sent.load(.monotonic),
                status.wire_bytes.load(.monotonic),
                status.speed.load(.monotonic),
            );
    }
    try group.await(io);
    if (status.err) |err|
        return err;

    switch (try conn.recvObjectBuf(conn_buffer, proto.Rm(proto.artifact.pull.Res))) {
        .ok => {},
        .err => |err| {
            err.log(std.log.scoped(.artifact_pull), "artifact pull failed");
            return error.TransferFailed;
        },
    }
    try view.setTransfer(
        io,
        artifact,
        remote_name,
        status.getCompressed(),
        .ready,
        1.0,
        status.bytes_sent.load(.monotonic),
        status.wire_bytes.load(.monotonic),
        status.speed.load(.monotonic),
    );
}

pub fn pushDir(
    gpa: std.mem.Allocator,
    io: std.Io,
    conn: *Connection,
    task_id: Task.Id,
    dir_path: []const u8,
    view: *View,
    remote_name: []const u8,
    artifact: []const u8,
    compress: bool,
) !void {
    const conn_buffer = try gpa.alloc(u8, Connection.max_packet_size);
    defer gpa.free(conn_buffer);

    try conn.sendObject(conn_buffer, proto.Request, .artifact_push);
    try conn.sendObject(conn_buffer, proto.artifact.push.Req, .{ .id = task_id });

    var status: transfer.Status = .init;

    {
        var group: std.Io.Group = .init;
        _ = try spawn(io, transfer.push, .{ gpa, io, conn, dir_path, compress, &status }, .{ .group = &group });

        errdefer group.cancel(io);
        while (!status.done.load(.acquire)) : (try io.sleep(.fromMilliseconds(200), .awake))
            try view.setTransfer(
                io,
                artifact,
                remote_name,
                status.getCompressed(),
                .pushing,
                progress(&status),
                status.bytes_sent.load(.monotonic),
                status.wire_bytes.load(.monotonic),
                status.speed.load(.monotonic),
            );

        try group.await(io);
    }
    if (status.err) |err|
        return err;

    switch (try conn.recvObjectBuf(conn_buffer, proto.Rm(proto.artifact.push.Res))) {
        .ok => {},
        .err => |err| {
            err.log(std.log.scoped(.artifact_push), "artifact push failed");
            return error.TransferFailed;
        },
    }
    try view.setTransfer(
        io,
        artifact,
        remote_name,
        status.getCompressed(),
        .ready,
        1.0,
        status.bytes_sent.load(.monotonic),
        status.wire_bytes.load(.monotonic),
        status.speed.load(.monotonic),
    );
}

pub fn pullCache(
    gpa: std.mem.Allocator,
    io: std.Io,
    conn: *Connection,
    cache_id: proto.cache.Id,
    dir_path: []const u8,
    view: *View,
    remote_name: []const u8,
    cache_name: []const u8,
    decompress: bool,
) !void {
    const conn_buffer = try gpa.alloc(u8, Connection.max_packet_size);
    defer gpa.free(conn_buffer);

    try conn.sendObject(conn_buffer, proto.Request, .cache_pull);
    try conn.sendObject(
        conn_buffer,
        proto.cache.pull.Req,
        .{ .id = cache_id },
    );

    var status: transfer.Status = .init;
    var group: std.Io.Group = .init;

    _ = try spawn(io, transfer.pull, .{ gpa, io, conn, dir_path, decompress, &status }, .{ .group = &group });

    {
        errdefer group.cancel(io);

        while (!status.done.load(.acquire)) : (try io.sleep(.fromMilliseconds(200), .awake))
            try view.setTransfer(
                io,
                cache_name,
                remote_name,
                status.getCompressed(),
                .pulling,
                progress(&status),
                status.bytes_sent.load(.monotonic),
                status.wire_bytes.load(.monotonic),
                status.speed.load(.monotonic),
            );
    }
    try group.await(io);
    if (status.err) |err|
        return err;

    switch (try conn.recvObjectBuf(conn_buffer, proto.Rm(proto.cache.pull.Res))) {
        .ok => {},
        .err => |err| {
            err.log(std.log.scoped(.cache_pull), "cache pull failed");
            return error.TransferFailed;
        },
    }
    try view.setTransfer(
        io,
        cache_name,
        remote_name,
        status.getCompressed(),
        .ready,
        1.0,
        status.bytes_sent.load(.monotonic),
        status.wire_bytes.load(.monotonic),
        status.speed.load(.monotonic),
    );
}

pub fn pushCache(
    gpa: std.mem.Allocator,
    io: std.Io,
    conn: *Connection,
    cache_id: proto.cache.Id,
    dir_path: []const u8,
    view: *View,
    remote_name: []const u8,
    cache_name: []const u8,
    compress: bool,
) !void {
    const conn_buffer = try gpa.alloc(u8, Connection.max_packet_size);
    defer gpa.free(conn_buffer);

    try conn.sendObject(conn_buffer, proto.Request, .cache_push);
    try conn.sendObject(conn_buffer, proto.cache.push.Req, .{ .id = cache_id });

    var status: transfer.Status = .init;
    var group: std.Io.Group = .init;
    _ = try spawn(io, transfer.push, .{ gpa, io, conn, dir_path, compress, &status }, .{ .group = &group });

    {
        errdefer group.cancel(io);
        while (!status.done.load(.acquire)) : (try io.sleep(.fromMilliseconds(100), .awake))
            try view.setTransfer(
                io,
                cache_name,
                remote_name,
                status.getCompressed(),
                .pushing,
                progress(&status),
                status.bytes_sent.load(.monotonic),
                status.wire_bytes.load(.monotonic),
                status.speed.load(.monotonic),
            );
    }
    try group.await(io);
    if (status.err) |err|
        return err;

    switch (try conn.recvObjectBuf(conn_buffer, proto.Rm(proto.cache.push.Res))) {
        .ok => {},
        .err => |err| {
            err.log(std.log.scoped(.cache_push), "cache push failed");
            return error.TransferFailed;
        },
    }
    try view.setTransfer(
        io,
        cache_name,
        remote_name,
        status.getCompressed(),
        .ready,
        1.0,
        status.bytes_sent.load(.monotonic),
        status.wire_bytes.load(.monotonic),
        status.speed.load(.monotonic),
    );
}

fn progress(status: *const transfer.Status) f32 {
    if (status.done.load(.acquire))
        return 1.0;
    const total = status.total.load(.monotonic);
    if (total == 0)
        return 0.0;
    const file_total = status.file_total.load(.monotonic);
    const file_sent = status.file_sent.load(.monotonic);
    const sent = status.sent.load(.monotonic);
    const file_ratio: f32 = if (file_total > 0)
        @as(f32, @floatFromInt(file_sent)) / @as(f32, @floatFromInt(file_total))
    else
        0.0;
    const files_done: f32 = if (sent > 0)
        @as(f32, @floatFromInt(sent - 1))
    else
        0.0;
    const total_float: f32 = @floatFromInt(total);
    return std.math.clamp((files_done + file_ratio) / total_float, 0.0, 1.0);
}
