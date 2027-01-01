const std = @import("std");

const race = @import("race");
const zoto = @import("zoto");
const zoton = @import("zoton");

const ClientInstall = @import("../client/ClientInstall.zig");
const Deployment = @import("../client/Deployment.zig");
const DaemonInstall = @import("../daemon/DaemonInstall.zig");
const Monitor = @import("../daemon/Monitor.zig");
const domain = @import("../domain/domain.zig");
const proto = @import("../domain/proto.zig");
const Scope = @import("../domain/Scope.zig");
const Task = @import("../domain/Task.zig");
const Weft = @import("../domain/Weft.zig");

pub const types = [_]type{
    Task.Status,
    Task.Spec,
    Task.Plan,
    Task.Plan.Call,
    Task.Usage,
    Task.Limits,
    Task,
    Task.Id,

    Scope.Namespace,
    Scope.Links,
    Scope.Ref,

    Deployment,
    Deployment.Id,
    Weft,
    Monitor.Stats,

    DaemonInstall.Config,
    ClientInstall.Config,

    proto.Request,
    proto.DaemonMsg,

    proto.ErrorMessage,

    proto.artifact.push.Req,
    proto.artifact.push.Res,
    proto.Rm(proto.artifact.push.Res),

    proto.artifact.pull.Req,
    proto.artifact.pull.Res,
    proto.Rm(proto.artifact.pull.Res),

    proto.artifact.has.Req,
    proto.artifact.has.Res,
    proto.Rm(proto.artifact.has.Res),

    proto.task.spawn.Req,
    proto.task.spawn.Res,
    proto.Rm(proto.task.spawn.Res),

    proto.task.poll.Req,
    proto.task.poll.Res,
    proto.Rm(proto.task.poll.Res),

    proto.task.kill.Req,
    proto.task.kill.Res,
    proto.Rm(proto.task.kill.Res),

    proto.system.stats.Req,

    proto.plugin.DaemonRequest,
    proto.plugin.call.Req,
    proto.plugin.call.Res,
    proto.Rm(proto.plugin.call.Res),
    proto.plugin.reload.Req,
    proto.plugin.reload.Res,
    proto.Rm(proto.plugin.reload.Res),

    proto.Pack,
};

pub const DecodeFormat = enum {
    zoton,
    json,
};

fn resolveTypeName(name: []const u8) ?[]const u8 {
    inline for (types) |T| {
        if (std.mem.eql(u8, name, @typeName(T)))
            return @typeName(T);
    }
    return null;
}

pub fn decodeStream(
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
                            try out.print("// zoto: {s}{s}\n", .{ @typeName(T), if (has_header) "" else " no-header" });
                            try zoton.serialize(gpa, out, T, val);
                            try out.writeByte('\n');
                        },
                        .json => {
                            try zoton.serializeJson(gpa, out, T, val);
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

fn parseZotonMeta(source: []const u8) ZotonMeta {
    var meta: ZotonMeta = .{};
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0)
            continue;
        if (!std.mem.startsWith(u8, line, "//"))
            break;
        const body = std.mem.trim(u8, line[2..], " \t");
        if (std.mem.startsWith(u8, body, "zoto:")) {
            var tokens = std.mem.tokenizeAny(u8, body["zoto:".len..], " \t");
            if (tokens.next()) |name|
                meta.type_name = name;
            while (tokens.next()) |flag| {
                if (std.mem.eql(u8, flag, "no-header"))
                    meta.header = false
                else if (std.mem.eql(u8, flag, "header"))
                    meta.header = true;
            }
        }
    }
    return meta;
}

const ZotonSpan = struct {
    start: usize,
    end: usize,
};

fn nextZotonSpan(source: [:0]const u8, at_eof: bool) !?ZotonSpan {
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

pub fn encodeStream(
    gpa: std.mem.Allocator,
    reader: *std.Io.Reader,
    out: *std.Io.Writer,
    type_override: ?[]const u8,
    header_override: ?bool,
) !void {
    const log = std.log.scoped(.zoto_encode);
    const fixed_type: ?[]const u8 = if (type_override) |name|
        resolveTypeName(name) orelse {
            log.err("unknown zoto type '{s}'", .{name});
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
            const span = (try nextZotonSpan(rest, at_eof)) orelse break :encode_items;

            const meta = parseZotonMeta(rest[0..span.start]);
            if (fixed_type == null) {
                if (meta.type_name) |name| {
                    active_type = resolveTypeName(name) orelse {
                        log.err("unknown zoto type '{s}'", .{name});
                        return error.UnknownType;
                    };
                }
            }
            if (header_override == null) {
                if (meta.header) |h|
                    active_header = h;
            }

            const type_name = active_type orelse {
                log.err("missing zoto type; add '// zoto: <type>' header or pass --type", .{});
                return error.MissingType;
            };
            const has_header = active_header orelse true;
            const expr_z = try alloc.dupeSentinel(u8, rest[span.start..span.end], 0);

            inline for (types) |T| {
                if (std.mem.eql(u8, type_name, @typeName(T))) {
                    const val = try zoton.deserializeLeaky(gpa, alloc, expr_z, T);
                    try zoto.serialize(gpa, out, T, val, .{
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

fn openInput(io: std.Io, file: []const u8) !std.Io.File {
    return if (std.mem.eql(u8, file, "-"))
        std.Io.File.stdin()
    else
        try std.Io.Dir.cwd().openFile(io, file, .{});
}

fn writeOutput(io: std.Io, out_path: []const u8, bytes: []const u8) !void {
    if (std.mem.eql(u8, out_path, "-")) {
        var buf: [4096]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writerStreaming(io, &buf);
        try stdout_writer.interface.writeAll(bytes);
        try stdout_writer.interface.flush();
    } else try race.writeFileAtomic(io, .cwd(), out_path, bytes, .{ .replace = true });
}

pub fn runDecode(
    gpa: std.mem.Allocator,
    io: std.Io,
    file: []const u8,
    out_path: []const u8,
    format: DecodeFormat,
) !void {
    const is_stdin = std.mem.eql(u8, file, "-");
    const in_file = try openInput(io, file);
    defer if (!is_stdin)
        in_file.close(io);

    var in_reader = in_file.readerStreaming(io, &.{});

    if (std.mem.eql(u8, out_path, "-")) {
        var wbuf: [4096]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writerStreaming(io, &wbuf);
        try decodeStream(gpa, &in_reader.interface, &stdout_writer.interface, format);
        try stdout_writer.interface.flush();
    } else {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try decodeStream(gpa, &in_reader.interface, &out.writer, format);
        try race.writeFileAtomic(io, .cwd(), out_path, out.written(), .{ .replace = true });
    }
}

pub fn runEncode(
    gpa: std.mem.Allocator,
    io: std.Io,
    file: []const u8,
    out_path: []const u8,
    type_override: ?[]const u8,
    header_override: ?bool,
) !void {
    const is_stdin = std.mem.eql(u8, file, "-");
    const in_file = try openInput(io, file);
    defer if (!is_stdin)
        in_file.close(io);

    var in_reader = in_file.readerStreaming(io, &.{});

    if (std.mem.eql(u8, out_path, "-")) {
        var wbuf: [4096]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writerStreaming(io, &wbuf);
        try encodeStream(gpa, &in_reader.interface, &stdout_writer.interface, type_override, header_override);
        try stdout_writer.interface.flush();
    } else {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try encodeStream(gpa, &in_reader.interface, &out.writer, type_override, header_override);
        try race.writeFileAtomic(io, .cwd(), out_path, out.written(), .{ .replace = true });
    }
}

fn promptReopen(io: std.Io) std.Io.Cancelable!bool {
    const tty = std.Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .read_write }) catch |err|
        if (err == error.Canceled)
            return error.Canceled
        else
            return false;
    defer tty.close(io);

    var wbuf: [64]u8 = undefined;
    var w = tty.writerStreaming(io, &wbuf);
    w.interface.writeAll("Re-open editor? [Y/n] ") catch {
        if (w.err) |we|
            if (we == error.Canceled)
                return error.Canceled;
        return false;
    };
    w.interface.flush() catch {
        if (w.err) |we|
            if (we == error.Canceled)
                return error.Canceled;
        return false;
    };

    var rbuf: [64]u8 = undefined;
    var r = tty.readerStreaming(io, &rbuf);
    const line = r.interface.takeDelimiterExclusive('\n') catch {
        if (r.err) |re|
            if (re == error.Canceled)
                return error.Canceled;
        return false;
    };
    const trimmed = std.mem.trim(u8, line, " \t\r");
    return trimmed.len == 0 or (trimmed[0] != 'n' and trimmed[0] != 'N');
}

pub fn runEdit(
    gpa: std.mem.Allocator,
    io: std.Io,
    file: []const u8,
    env: *std.process.Environ.Map,
) !void {
    const log = std.log.scoped(.zoto_edit);
    const is_stdio = std.mem.eql(u8, file, "-");

    var zoton_buf: std.Io.Writer.Allocating = .init(gpa);
    defer zoton_buf.deinit();
    {
        const in_file = try openInput(io, file);
        defer if (!is_stdio)
            in_file.close(io);
        var in_reader = in_file.readerStreaming(io, &.{});
        try decodeStream(gpa, &in_reader.interface, &zoton_buf.writer, .zoton);
    }

    var rand_bytes: [8]u8 = undefined;
    try domain.randomSecure(io, &rand_bytes);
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
            .stdin = if (is_stdio)
                .ignore
            else
                .inherit,
            .stdout = if (is_stdio)
                .ignore
            else
                .inherit,
            .stderr = .inherit,
            .environ_map = env,
        });
        const term = try child.wait(io);
        switch (term) {
            .exited => |code| if (code != 0) {
                log.err("editor exited with code {d}", .{code});
                return error.EditorFailed;
            },
            else => {
                log.err("editor terminated abnormally", .{});
                return error.EditorFailed;
            },
        }

        const tmp_file = try std.Io.Dir.openFileAbsolute(io, tmp_path, .{});
        defer tmp_file.close(io);
        var tmp_reader = tmp_file.readerStreaming(io, &.{});

        var encoded: std.Io.Writer.Allocating = .init(gpa);
        defer encoded.deinit();

        encodeStream(
            gpa,
            &tmp_reader.interface,
            &encoded.writer,
            null,
            null,
        ) catch |err| {
            if (err == error.OutOfMemory)
                return err;
            if (err == error.ReadFailed)
                if (tmp_reader.err) |re|
                    if (re == error.Canceled)
                        return error.Canceled;
            log.err("failed to encode edited ZOTON: {any}", .{err});
            if (try promptReopen(io))
                continue
            else
                return err;
        };

        try writeOutput(io, file, encoded.written());
        return;
    }
}
