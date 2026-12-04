const std = @import("std");

const ClientInstall = @import("client/ClientInstall.zig");
const Deployment = @import("client/Deployment.zig");
const DaemonInstall = @import("daemon/DaemonInstall.zig");
const domain = @import("domain/domain.zig");
const log = @import("domain/log.zig").log;
const proto = @import("domain/proto.zig");
const Task = @import("domain/Task.zig");
const Weft = @import("domain/Weft.zig");
const Monitor = @import("util/Monitor.zig");
const zoto = @import("util/zoto.zig");
const zoton = @import("util/zoton.zig");

pub const types = [_]type{
    Task.Status,
    Task.Spec,
    Task.Usage,
    Task.Limits,
    Task,
    Task.Id,

    Deployment,
    Weft,
    Monitor.Stats,

    DaemonInstall.Config,
    DaemonInstall.Clients,
    DaemonInstall.Client,
    ClientInstall.Config,

    proto.Request,
    proto.DaemonMsg,

    proto.artifact.push.Req,
    proto.artifact.push.Res,
    proto.R(proto.artifact.push.Res),

    proto.artifact.pull.Req,
    proto.artifact.pull.Res,
    proto.R(proto.artifact.pull.Res),

    proto.artifact.has.Req,
    proto.artifact.has.Res,
    proto.R(proto.artifact.has.Res),

    proto.task.spawn.Req,
    proto.task.spawn.Res,
    proto.R(proto.task.spawn.Res),

    proto.task.poll.Req,
    proto.task.poll.Res,
    proto.R(proto.task.poll.Res),

    proto.task.kill.Req,
    proto.task.kill.Res,
    proto.R(proto.task.kill.Res),

    proto.system.stats.Req,

    proto.Pack,
};

pub const DecodeFormat = enum {
    zoton,
    json,
};

fn resolve_type_name(name: []const u8) ?[]const u8 {
    inline for (types) |T| {
        if (std.mem.eql(u8, name, @typeName(T)))
            return @typeName(T);
    }
    return null;
}

pub fn decode_stream(
    gpa: std.mem.Allocator,
    reader: *std.Io.Reader,
    out: *std.Io.Writer,
    format: DecodeFormat,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);

    var chunk: [4096]u8 = undefined;
    var first = true;
    var at_eof = false;

    while (true) {
        if (!at_eof) {
            var vec = [_][]u8{&chunk};
            const n = reader.readVec(&vec) catch |err| switch (err) {
                error.EndOfStream => eof: {
                    at_eof = true;
                    break :eof 0;
                },
                else => return err,
            };
            if (n > 0)
                try buf.appendSlice(gpa, chunk[0..n]);
        }

        var pos: usize = 0;
        decode_frames: while (pos < buf.items.len) {
            defer _ = arena.reset(.retain_capacity);

            const rest = buf.items[pos..];
            if (rest.len < 4) {
                if (!at_eof)
                    break :decode_frames;
                return error.BufferTooSmall;
            }

            const has_header = std.mem.startsWith(u8, rest, "ZOTO");
            const header_len: usize = if (has_header) 4 else 0;
            if (rest.len < header_len + @sizeOf(u64)) {
                if (!at_eof)
                    break :decode_frames;
                return error.BufferTooSmall;
            }

            const hash = std.mem.readInt(u64, rest[header_len..][0..@sizeOf(u64)], .little);
            const payload = rest[header_len + @sizeOf(u64) ..];

            const consumed = matched: inline for (types) |T| {
                if (hash == comptime zoto.hashType(T)) {
                    var parse_slice: []const u8 = payload;
                    const val = zoto.deserialize(alloc, &parse_slice, T, .{
                        .header = false,
                        .hash = false,
                    }) catch |err| switch (err) {
                        error.BufferTooSmall => {
                            if (!at_eof)
                                break :decode_frames;
                            return error.BufferTooSmall;
                        },
                        else => return err,
                    };

                    switch (format) {
                        .zoton => {
                            if (!first)
                                try out.writeByte('\n');
                            try out.print("// zoto: {s}\n", .{@typeName(T)});
                            try out.print("// header: {}\n", .{has_header});
                            try zoton.serialize(out, T, val);
                            try out.writeByte('\n');
                        },
                        .json => {
                            try zoton.serialize_json(out, T, val);
                            try out.writeByte('\n');
                        },
                    }
                    try out.flush();
                    break :matched rest.len - parse_slice.len;
                }
            } else return error.UnknownTypeHash;

            pos += consumed;
            first = false;
        }

        if (pos > 0) {
            const rem = buf.items.len - pos;
            if (rem > 0)
                std.mem.copyForwards(u8, buf.items[0..rem], buf.items[pos..]);
            buf.items.len = rem;
        }

        if (at_eof) {
            if (buf.items.len > 0)
                return error.BufferTooSmall;
            return;
        }
    }
}

const ZotonMeta = struct {
    type_name: ?[]const u8 = null,
    header: ?bool = null,
};

fn parse_zoton_meta(source: []const u8) ZotonMeta {
    var meta: ZotonMeta = .{};
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0)
            continue;
        if (!std.mem.startsWith(u8, line, "//"))
            break;
        const body = std.mem.trim(u8, line[2..], " \t");
        if (std.mem.startsWith(u8, body, "zoto:"))
            meta.type_name = std.mem.trim(u8, body["zoto:".len..], " \t")
        else if (std.mem.startsWith(u8, body, "header:")) {
            const val = std.mem.trim(u8, body["header:".len..], " \t");
            if (std.mem.eql(u8, val, "true"))
                meta.header = true
            else if (std.mem.eql(u8, val, "false"))
                meta.header = false;
        }
    }
    return meta;
}

const ZotonSpan = struct {
    start: usize,
    end: usize,
};

fn next_zoton_span(source: [:0]const u8, at_eof: bool) !?ZotonSpan {
    var tok: std.zig.Tokenizer = .init(source);
    const t0 = tok.next();
    if (t0.tag == .eof)
        return null;

    switch (t0.tag) {
        .period => {
            const t1 = tok.next();
            switch (t1.tag) {
                .eof => return if (at_eof) error.ParseZoton else null,
                .l_brace => {
                    var depth: usize = 1;
                    while (true) {
                        const t = tok.next();
                        switch (t.tag) {
                            .l_brace => depth += 1,
                            .r_brace => {
                                depth -= 1;
                                if (depth == 0)
                                    return .{ .start = t0.loc.start, .end = t.loc.end };
                            },
                            .eof => return if (at_eof)
                                .{ .start = t0.loc.start, .end = source.len }
                            else
                                null,
                            else => {},
                        }
                    }
                },
                .identifier => {
                    if (!at_eof and t1.loc.end == source.len)
                        return null;
                    return .{ .start = t0.loc.start, .end = t1.loc.end };
                },
                else => return if (!at_eof and t1.loc.end == source.len)
                    null
                else
                    error.ParseZoton,
            }
        },
        .minus, .plus => {
            const t1 = tok.next();
            switch (t1.tag) {
                .eof => return if (at_eof) error.ParseZoton else null,
                .number_literal, .identifier => {
                    if (!at_eof and t1.loc.end == source.len)
                        return null;
                    return .{ .start = t0.loc.start, .end = t1.loc.end };
                },
                else => return if (!at_eof and t1.loc.end == source.len)
                    null
                else
                    error.ParseZoton,
            }
        },
        .string_literal, .char_literal => return .{ .start = t0.loc.start, .end = t0.loc.end },
        .identifier, .number_literal => {
            if (!at_eof and t0.loc.end == source.len)
                return null;
            return .{ .start = t0.loc.start, .end = t0.loc.end };
        },
        .multiline_string_literal_line => {
            var end = t0.loc.end;
            while (true) {
                const t = tok.next();
                switch (t.tag) {
                    .multiline_string_literal_line => end = t.loc.end,
                    .eof => return if (at_eof) .{ .start = t0.loc.start, .end = end } else null,
                    else => return .{ .start = t0.loc.start, .end = end },
                }
            }
        },
        .invalid => return if (!at_eof and t0.loc.end == source.len) null else error.ParseZoton,
        else => return error.ParseZoton,
    }
}

pub fn encode_stream(
    gpa: std.mem.Allocator,
    reader: *std.Io.Reader,
    out: *std.Io.Writer,
    type_override: ?[]const u8,
    header_override: ?bool,
) !void {
    const fixed_type: ?[]const u8 = if (type_override) |name|
        resolve_type_name(name) orelse {
            log(.zoto_encode, .err, "unknown zoto type '{s}'", .{name});
            return error.UnknownType;
        }
    else
        null;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);

    var active_type: ?[]const u8 = fixed_type;
    var active_header: ?bool = header_override;
    var chunk: [4096]u8 = undefined;
    var at_eof = false;

    while (true) {
        if (!at_eof) {
            var vec = [_][]u8{&chunk};
            const n = reader.readVec(&vec) catch |err| switch (err) {
                error.EndOfStream => eof: {
                    at_eof = true;
                    break :eof 0;
                },
                else => return err,
            };
            if (n > 0)
                try buf.appendSlice(gpa, chunk[0..n]);
        }

        try buf.append(gpa, 0);
        const data_len = buf.items.len - 1;

        var pos: usize = 0;
        encode_items: while (pos < data_len) {
            defer _ = arena.reset(.retain_capacity);

            const rest: [:0]const u8 = buf.items[pos..data_len :0];
            const span = (try next_zoton_span(rest, at_eof)) orelse break :encode_items;

            const meta = parse_zoton_meta(rest[0..span.start]);
            if (fixed_type == null) {
                if (meta.type_name) |name| {
                    active_type = resolve_type_name(name) orelse {
                        log(.zoto_encode, .err, "unknown zoto type '{s}'", .{name});
                        return error.UnknownType;
                    };
                }
            }
            if (header_override == null) {
                if (meta.header) |h|
                    active_header = h;
            }

            const type_name = active_type orelse {
                log(.zoto_encode, .err, "missing zoto type; add '// zoto: <type>' header or pass --type", .{});
                return error.MissingType;
            };
            const has_header = active_header orelse true;
            const expr_z = try alloc.dupeSentinel(u8, rest[span.start..span.end], 0);

            inline for (types) |T| {
                if (std.mem.eql(u8, type_name, @typeName(T))) {
                    const val = try zoton.deserialize_leaky(gpa, alloc, expr_z, T);
                    try zoto.serialize(out, T, val, .{
                        .header = has_header,
                        .hash = true,
                    });
                    try out.flush();
                    break;
                }
            } else unreachable;

            pos += span.end;
        }

        buf.items.len = data_len;
        if (pos > 0) {
            const rem = data_len - pos;
            if (rem > 0)
                std.mem.copyForwards(u8, buf.items[0..rem], buf.items[pos..data_len]);
            buf.items.len = rem;
        }

        if (at_eof)
            return;
    }
}

fn open_input(io: std.Io, file: []const u8) !std.Io.File {
    return if (std.mem.eql(u8, file, "-"))
        std.Io.File.stdin()
    else
        try std.Io.Dir.cwd().openFile(io, file, .{});
}

fn write_output(io: std.Io, out_path: []const u8, bytes: []const u8) !void {
    if (std.mem.eql(u8, out_path, "-")) {
        var buf: [4096]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writerStreaming(io, &buf);
        try stdout_writer.interface.writeAll(bytes);
        try stdout_writer.interface.flush();
    } else try domain.write_file_atomic(io, .cwd(), out_path, bytes, .{ .replace = true });
}

pub fn run_decode(
    gpa: std.mem.Allocator,
    io: std.Io,
    file: []const u8,
    out_path: []const u8,
    format: DecodeFormat,
) !void {
    const is_stdin = std.mem.eql(u8, file, "-");
    const in_file = try open_input(io, file);
    defer if (!is_stdin)
        in_file.close(io);

    var in_reader = in_file.readerStreaming(io, &.{});

    if (std.mem.eql(u8, out_path, "-")) {
        var wbuf: [4096]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writerStreaming(io, &wbuf);
        try decode_stream(gpa, &in_reader.interface, &stdout_writer.interface, format);
        try stdout_writer.interface.flush();
    } else {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try decode_stream(gpa, &in_reader.interface, &out.writer, format);
        try domain.write_file_atomic(io, .cwd(), out_path, out.written(), .{ .replace = true });
    }
}

pub fn run_encode(
    gpa: std.mem.Allocator,
    io: std.Io,
    file: []const u8,
    out_path: []const u8,
    type_override: ?[]const u8,
    header_override: ?bool,
) !void {
    const is_stdin = std.mem.eql(u8, file, "-");
    const in_file = try open_input(io, file);
    defer if (!is_stdin)
        in_file.close(io);

    var in_reader = in_file.readerStreaming(io, &.{});

    if (std.mem.eql(u8, out_path, "-")) {
        var wbuf: [4096]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writerStreaming(io, &wbuf);
        try encode_stream(gpa, &in_reader.interface, &stdout_writer.interface, type_override, header_override);
        try stdout_writer.interface.flush();
    } else {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try encode_stream(gpa, &in_reader.interface, &out.writer, type_override, header_override);
        try domain.write_file_atomic(io, .cwd(), out_path, out.written(), .{ .replace = true });
    }
}

fn prompt_reopen(io: std.Io) bool {
    const tty = std.Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .read_write }) catch return false;
    defer tty.close(io);

    var wbuf: [64]u8 = undefined;
    var w = tty.writerStreaming(io, &wbuf);
    w.interface.writeAll("Re-open editor? [Y/n] ") catch return false;
    w.interface.flush() catch return false;

    var rbuf: [64]u8 = undefined;
    var r = tty.readerStreaming(io, &rbuf);
    const line = r.interface.takeDelimiterExclusive('\n') catch return false;
    const trimmed = std.mem.trim(u8, line, " \t\r");
    return trimmed.len == 0 or (trimmed[0] != 'n' and trimmed[0] != 'N');
}

pub fn run_edit(
    gpa: std.mem.Allocator,
    io: std.Io,
    file: []const u8,
    env: *std.process.Environ.Map,
) !void {
    const is_stdio = std.mem.eql(u8, file, "-");

    var zoton_buf: std.Io.Writer.Allocating = .init(gpa);
    defer zoton_buf.deinit();
    {
        const in_file = try open_input(io, file);
        defer if (!is_stdio)
            in_file.close(io);
        var in_reader = in_file.readerStreaming(io, &.{});
        try decode_stream(gpa, &in_reader.interface, &zoton_buf.writer, .zoton);
    }

    var rand_bytes: [8]u8 = undefined;
    try io.randomSecure(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_path = try gpa.print("/tmp/weft-zoto-{s}.zon", .{rand_hex});
    defer gpa.free(tmp_path);

    {
        const tmp_file = try std.Io.Dir.createFileAbsolute(io, tmp_path, .{
            .permissions = domain.read_only_user_permissions,
        });
        defer tmp_file.close(io);
        try tmp_file.writePositionalAll(io, zoton_buf.written(), 0);
    }
    defer std.Io.Dir.deleteFileAbsolute(io, tmp_path) catch {};

    const editor = env.get("VISUAL") orelse env.get("EDITOR") orelse "vi";
    const shell_cmd = try gpa.print(
        "{s} \"$1\"{s}",
        .{ editor, if (is_stdio) " </dev/tty >/dev/tty" else "" },
    );
    defer gpa.free(shell_cmd);

    while (true) {
        var child = try std.process.spawn(io, .{
            .argv = &.{ "sh", "-c", shell_cmd, "_", tmp_path },
            .stdin = if (is_stdio) .ignore else .inherit,
            .stdout = if (is_stdio) .ignore else .inherit,
            .stderr = .inherit,
            .environ_map = env,
        });
        const term = try child.wait(io);
        switch (term) {
            .exited => |code| if (code != 0) {
                log(.zoto_edit, .err, "editor exited with code {d}", .{code});
                return error.EditorFailed;
            },
            else => {
                log(.zoto_edit, .err, "editor terminated abnormally", .{});
                return error.EditorFailed;
            },
        }

        const tmp_file = try std.Io.Dir.openFileAbsolute(io, tmp_path, .{});
        defer tmp_file.close(io);
        var tmp_reader = tmp_file.readerStreaming(io, &.{});

        var encoded: std.Io.Writer.Allocating = .init(gpa);
        defer encoded.deinit();

        encode_stream(
            gpa,
            &tmp_reader.interface,
            &encoded.writer,
            null,
            null,
        ) catch |err| {
            log(.zoto_edit, .err, "failed to encode edited ZOTON: {any}", .{err});
            if (prompt_reopen(io))
                continue
            else
                return err;
        };

        try write_output(io, file, encoded.written());
        return;
    }
}

test "decode_stream and encode_stream multi-frame roundtrip" {
    var monitor: Monitor = .{};
    defer monitor.deinit(std.testing.allocator);

    const s1 = try monitor.fetch(std.testing.allocator, std.testing.io);
    defer s1.free(std.testing.allocator);
    const s2 = try monitor.fetch(std.testing.allocator, std.testing.io);
    defer s2.free(std.testing.allocator);

    var raw_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer raw_out.deinit();
    try zoto.serialize(&raw_out.writer, Monitor.Stats, s1, .{ .header = true });
    try zoto.serialize(&raw_out.writer, Monitor.Stats, s2, .{ .header = true });

    var raw_reader: std.Io.Reader = .fixed(raw_out.written());
    var zoton_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer zoton_out.deinit();
    try decode_stream(std.testing.allocator, &raw_reader, &zoton_out.writer, .zoton);

    const text = zoton_out.written();
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "// zoto:"));

    var zoton_reader: std.Io.Reader = .fixed(text);
    var reencoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer reencoded.deinit();
    try encode_stream(std.testing.allocator, &zoton_reader, &reencoded.writer, null, null);
    try std.testing.expectEqualSlices(u8, raw_out.written(), reencoded.written());
}

test "encode_stream multiple structs with single --type" {
    const input =
        \\.{ .workspace = "alpha", .deployment = "00000001", .pipeline = "build" }
        \\.{
        \\  .workspace = "beta",
        \\  .deployment = "00000002",
        \\  .pipeline = "test",
        \\}
    ;

    var in_reader: std.Io.Reader = .fixed(input);
    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try encode_stream(std.testing.allocator, &in_reader, &encoded.writer, @typeName(Task.Id), true);

    var bin_reader: std.Io.Reader = .fixed(encoded.written());
    var json_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json_out.deinit();
    try decode_stream(std.testing.allocator, &bin_reader, &json_out.writer, .json);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, json_out.written(), "\n"), '\n');
    const line1 = lines.next() orelse return error.TestUnexpectedResult;
    const line2 = lines.next() orelse return error.TestUnexpectedResult;
    try std.testing.expect(lines.next() == null);

    try std.testing.expectEqualStrings(
        "{\"workspace\":\"alpha\",\"deployment\":\"00000001\",\"pipeline\":\"build\"}",
        line1,
    );
    try std.testing.expectEqualStrings(
        "{\"workspace\":\"beta\",\"deployment\":\"00000002\",\"pipeline\":\"test\"}",
        line2,
    );
}

test "decode_stream proto.task.poll.Res to json" {
    const dep_id = try Deployment.Id.parse("0000ABCD");
    const r1: proto.task.poll.Res = .{
        .task = .{ .workspace = "site", .deployment = dep_id, .pipeline = "site_build" },
        .logs = null,
        .status = .running,
        .usage = .{ .time = .{ .nanoseconds = 1_000_000 }, .cpu_usec = 500, .pids = 2 },
        .limits = .{ .cpu_quota = 200_000, .cpu_period = 100_000, .memory_max = 1024 },
    };
    const r2: proto.task.poll.Res = .{
        .task = .{ .workspace = "site", .deployment = dep_id, .pipeline = "site_build" },
        .logs = null,
        .status = .{ .failed = error.TaskTimedOut },
        .usage = null,
        .limits = null,
    };

    var raw_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer raw_out.deinit();
    try zoto.serialize(&raw_out.writer, proto.task.poll.Res, r1, .{ .header = true });
    try zoto.serialize(&raw_out.writer, proto.task.poll.Res, r2, .{ .header = true });

    var raw_reader: std.Io.Reader = .fixed(raw_out.written());
    var json_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json_out.deinit();
    try decode_stream(std.testing.allocator, &raw_reader, &json_out.writer, .json);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, json_out.written(), "\n"), '\n');
    const line1 = lines.next() orelse return error.TestUnexpectedResult;
    const line2 = lines.next() orelse return error.TestUnexpectedResult;
    try std.testing.expect(lines.next() == null);

    var p1 = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line1, .{});
    defer p1.deinit();
    const p1_status = p1.value.object.get("status") orelse return error.TestUnexpectedResult;
    const p1_task = p1.value.object.get("task") orelse return error.TestUnexpectedResult;
    const p1_dep = p1_task.object.get("deployment") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("running", p1_status.string);
    try std.testing.expectEqualStrings("0000abcd", p1_dep.string);

    var p2 = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line2, .{});
    defer p2.deinit();
    const p2_status = p2.value.object.get("status") orelse return error.TestUnexpectedResult;
    const p2_failed = p2_status.object.get("failed") orelse return error.TestUnexpectedResult;
    const p2_err = p2_failed.object.get("err") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("TaskTimedOut", p2_err.string);
}

test "encode_stream and decode_stream across tiny read chunks" {
    const ChunkReader = struct {
        data: []const u8,
        pos: usize = 0,
        step: usize,
        reader: std.Io.Reader,

        fn init(data: []const u8, step: usize) @This() {
            return .{
                .data = data,
                .step = step,
                .reader = .{
                    .vtable = &.{
                        .stream = stream_fn,
                        .readVec = read_vec_fn,
                    },
                    .buffer = &.{},
                    .seek = 0,
                    .end = 0,
                },
            };
        }

        fn stream_fn(_: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
            unreachable;
        }

        fn read_vec_fn(r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
            const self: *@This() = @fieldParentPtr("reader", r);
            if (self.pos >= self.data.len)
                return error.EndOfStream;
            const n = @min(self.step, @min(self.data.len - self.pos, data[0].len));
            @memcpy(data[0][0..n], self.data[self.pos .. self.pos + n]);
            self.pos += n;
            return n;
        }
    };

    const input = ".running\n.done\n.{ .failed = 42 }\n";
    var cr = ChunkReader.init(input, 3);
    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try encode_stream(std.testing.allocator, &cr.reader, &encoded.writer, @typeName(Task.Status), true);

    var br = ChunkReader.init(encoded.written(), 5);
    var json_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json_out.deinit();
    try decode_stream(std.testing.allocator, &br.reader, &json_out.writer, .json);

    try std.testing.expectEqualStrings(
        "\"running\"\n\"done\"\n{\"failed\":{\"ok\":42}}\n",
        json_out.written(),
    );
}
