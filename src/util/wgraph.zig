const std = @import("std");
const format_bytes = @import("sizes.zig").format_bytes;

pub const Options = struct {
    term: *std.Io.Terminal,
    color: bool = true,
    col_size: u8 = 10,
    col_sep: []const u8 = "  ",
};

pub const Scale = enum {
    linear,
    log,
};

pub const Threshold = struct { f64, std.Io.Terminal.Color };

pub const CellOptions = struct {
    name: ?[]const u8 = null,
    hidden: bool = false,
    col_size: ?u8 = null,
    scale: Scale = .linear,
    colors: []const Threshold = &.{
        .{ -25, .bright_cyan },
        .{ -5, .cyan },
        .{ 0, .green },
        .{ 5, .yellow },
        .{ 25, .bright_red },
    },
    range: struct { f64, f64 } = .{ 0, 100 },

    pub const default: CellOptions = .{};

    pub fn color(self: @This(), val: f64, prev: ?f64, default_color: std.Io.Terminal.Color) std.Io.Terminal.Color {
        const delta = if (prev) |p| switch (self.scale) {
            .linear => val - p,
            .log => blk: {
                const floor = @max(self.range[0], 1.0);
                const v_eff = @max(val, floor);
                const p_eff = @max(p, floor);
                break :blk @log2(v_eff) - @log2(p_eff);
            },
        } else 0;

        if (delta > 0) {
            var best_thresh: ?f64 = null;
            var best_color: std.Io.Terminal.Color = default_color;
            for (self.colors) |entry| {
                const sd, const sc = entry;
                if (sd > 0 and delta >= sd)
                    if (best_thresh == null or sd > (best_thresh orelse unreachable)) {
                        best_thresh = sd;
                        best_color = sc;
                    };
            }
            if (best_thresh != null)
                return best_color;
        } else if (delta < 0) {
            var best_thresh: ?f64 = null;
            var best_color: std.Io.Terminal.Color = default_color;
            for (self.colors) |entry| {
                const sd, const sc = entry;
                if (sd < 0 and delta <= sd)
                    if (best_thresh == null or sd < (best_thresh orelse unreachable)) {
                        best_thresh = sd;
                        best_color = sc;
                    };
            }
            if (best_thresh != null)
                return best_color;
        }

        return for (self.colors) |entry| {
            const sd, const sc = entry;
            if (sd == 0)
                break sc;
        } else default_color;
    }

    pub fn filled(self: @This(), val: f64, size: u8) u8 {
        if (size == 0)
            return 0;
        const min, const max = self.range;
        if (max <= min)
            return 0;

        return switch (self.scale) {
            .linear => blk: {
                const v = @max(min, @min(max, val));
                const ratio = (v - min) / (max - min);
                break :blk @intFromFloat(@round(ratio * @as(f64, @floatFromInt(size))));
            },
            .log => blk: {
                if (val <= 0)
                    break :blk 0;
                const floor = @max(min, 1.0);
                if (max <= floor or val <= floor)
                    break :blk 1;
                const v = @min(max, val);
                const ratio = @log2(v / floor) / @log2(max / floor);
                const raw: u8 = @intFromFloat(@round(ratio * @as(f64, @floatFromInt(size))));
                break :blk @max(1, @min(size, raw));
            },
        };
    }

    pub fn render(self: @This(), opts: Options, prev: ?f64, val: ?f64, str: []const u8) !void {
        if (!opts.color) {
            try opts.term.writer.writeAll(str);
            return;
        }
        const v = val orelse {
            try opts.term.setColor(.dim);
            try opts.term.writer.writeAll(str);
            try opts.term.setColor(.reset);
            return;
        };
        const main_color = self.color(v, prev, .green);
        const fill: usize = @min(@as(usize, self.filled(v, @intCast(str.len))), str.len);
        if (fill > 0) {
            try opts.term.writer.writeAll("\x1b[7m");
            try opts.term.setColor(main_color);
            try opts.term.writer.writeAll(str[0..fill]);
            try opts.term.writer.writeAll("\x1b[27m");
        }
        if (fill < str.len) {
            try opts.term.setColor(.dim);
            try opts.term.writer.writeAll(str[fill..]);
        }
        try opts.term.setColor(.reset);
    }
};

pub const Plain = struct { ?f64, []const u8 };

pub const Time = struct {
    pub const cell_options: CellOptions = .{
        .col_size = 19,
    };

    inner: std.Io.Timestamp,

    pub fn format(self: @This(), buf: []u8) !Plain {
        const ns = self.inner.nanoseconds;
        const epoch_seconds: u64 = if (ns > 0) @intCast(@divTrunc(ns, std.time.ns_per_s)) else 0;
        const epoch: std.time.epoch.EpochSeconds = .{ .secs = epoch_seconds };
        const day_seconds = epoch.getDaySeconds();

        const day = epoch.getEpochDay();
        const yd = day.calculateYearDay();
        const md = yd.calculateMonthDay();

        return .{ null, try std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
            yd.year,
            @backingInt(md.month),
            md.day_index + 1,
            day_seconds.getHoursIntoDay(),
            day_seconds.getMinutesIntoHour(),
            day_seconds.getSecondsIntoMinute(),
        }) };
    }
};

pub const Percent = struct {
    pub const cell_options: CellOptions = .{
        .col_size = 5,
    };

    val: u16,
    limit: u16 = 100,

    pub fn format(self: @This(), buf: []u8) !Plain {
        const lim: f64 = @floatFromInt(@max(self.limit, 1));
        const pct = (@as(f64, @floatFromInt(self.val)) * 100.0) / lim;
        return .{
            pct,
            try std.fmt.bufPrint(buf, "{d}%", .{self.val}),
        };
    }
};

pub const Load = struct {
    pub const cell_options: CellOptions = .{
        .col_size = 6,
    };

    val: f32,
    cores: u16 = 1,

    pub fn format(self: @This(), buf: []u8) !Plain {
        const lim: f64 = @floatFromInt(@max(self.cores, 1));
        const pct = (@as(f64, self.val) * 100.0) / lim;
        return .{
            pct,
            try std.fmt.bufPrint(buf, "{d:.2}", .{self.val}),
        };
    }
};

pub const Count = struct {
    pub const cell_options: CellOptions = .{
        .col_size = 6,
    };

    val: u64,
    limit: ?u64 = null,

    pub fn format(self: @This(), buf: []u8) !Plain {
        const metric: ?f64 = if (self.limit) |lim|
            if (lim > 0)
                (@as(f64, @floatFromInt(self.val)) * 100.0) / @as(f64, @floatFromInt(lim))
            else
                null
        else
            @floatFromInt(self.val);
        return .{
            metric,
            try std.fmt.bufPrint(buf, "{d}", .{self.val}),
        };
    }
};

pub const Bytes = struct {
    pub const cell_options: CellOptions = .{
        .col_size = 10,
        .scale = .log,
        .range = .{ 1024 * 1024, 16 * 1024 * 1024 * 1024 },
    };

    bytes: u64,

    pub fn format(self: @This(), buf: []u8) !Plain {
        return .{
            @floatFromInt(self.bytes),
            try format_bytes(buf, self.bytes),
        };
    }
};

pub const Usage = struct {
    pub const cell_options: CellOptions = .{
        .col_size = 10,
    };

    used: u64,
    total: ?u64 = null,

    pub fn format(self: @This(), buf: []u8) !Plain {
        const tot = self.total orelse return .{
            null,
            try format_bytes(buf, self.used),
        };
        if (tot == 0)
            return .{ null, "-" };
        const pct = (@as(f64, @floatFromInt(self.used)) * 100.0) / @as(f64, @floatFromInt(tot));
        return .{
            pct,
            try format_bytes(buf, self.used),
        };
    }
};

pub const Rate = struct {
    pub const cell_options: CellOptions = .{
        .col_size = 12,
        .scale = .log,
        .range = .{ 5 * 1024, 200 * 1024 * 1024 },
        .colors = &.{
            .{ -1.0, .bright_cyan },
            .{ -0.3, .cyan },
            .{ 0.0, .green },
            .{ 0.3, .yellow },
            .{ 1.0, .bright_red },
        },
    };

    bytes_per_sec: u64,

    pub fn format(self: @This(), buf: []u8) !Plain {
        if (self.bytes_per_sec == 0)
            return .{ 0, "0 B/s" };
        var b_buf: [32]u8 = undefined;
        const b_str = try format_bytes(&b_buf, self.bytes_per_sec);
        return .{
            @floatFromInt(self.bytes_per_sec),
            try std.fmt.bufPrint(buf, "{s}/s", .{b_str}),
        };
    }
};

pub fn format(comptime T: type, val: T, buf: []u8) !Plain {
    if (T == []const u8)
        return .{ null, val };

    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => try T.format(val, buf),
        .@"enum" => if (@hasDecl(T, "format"))
            try T.format(val, buf)
        else
            .{ @floatFromInt(@backingInt(val)), @tagName(val) },
        .optional => |Opt| if (val) |v|
            try format(Opt.child, v, buf)
        else
            .{ null, "-" },
        .int, .comptime_int => .{
            @floatFromInt(val),
            try std.fmt.bufPrint(buf, "{d}", .{val}),
        },
        .float, .comptime_float => .{
            @floatCast(val),
            try std.fmt.bufPrint(buf, "{d:.2}", .{val}),
        },
        .bool => .{
            if (val) 1.0 else 0.0,
            if (val) "true" else "false",
        },
        .pointer => |P| if (P.size == .one and @typeInfo(P.child) == .array and @typeInfo(P.child).array.child == u8)
            .{ null, val }
        else
            @compileError("wgraph.format does not support pointer type " ++ @typeName(T)),
        else => @compileError("wgraph.format does not support type " ++ @typeName(T)),
    };
}

fn default_label(comptime raw: []const u8) []const u8 {
    comptime {
        var buf: [raw.len]u8 = undefined;
        for (raw, 0..) |c, i|
            buf[i] = if (c == '_') ' ' else std.ascii.toUpper(c);
        const final = buf;
        return &final;
    }
}

fn center_into(dst: []u8, src: []const u8) void {
    @memset(dst, ' ');
    if (src.len >= dst.len)
        @memcpy(dst, src[0..dst.len])
    else {
        const pad = (dst.len - src.len) / 2;
        @memcpy(dst[pad .. pad + src.len], src);
    }
}

pub fn cell_opts(comptime D: type, comptime name: []const u8, comptime T: type) CellOptions {
    const base = type_cell_opts(T);
    var res: CellOptions = if (@hasDecl(D, "cell_" ++ name))
        @field(D, "cell_" ++ name)
    else
        return base;
    if (res.col_size == null)
        res.col_size = base.col_size;
    return res;
}

fn type_cell_opts(comptime T: type) CellOptions {
    return switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union", .@"opaque" => if (@hasDecl(T, "cell_options"))
            @field(T, "cell_options")
        else
            .default,
        .optional => |Opt| type_cell_opts(Opt.child),
        else => .default,
    };
}

pub fn Graph(comptime D: type) type {
    const Di = @typeInfo(D).@"struct";
    return struct {
        prev: ?D = null,
        curr: ?D = null,

        pub fn width(opts: Options) usize {
            var total: usize = 0;
            var first = true;
            inline for (Di.field_names, Di.field_types) |field_name, field_type| {
                const copts = comptime cell_opts(D, field_name, field_type);
                if (comptime copts.hidden)
                    continue;
                if (!first)
                    total += opts.col_sep.len;
                first = false;
                total += copts.col_size orelse opts.col_size;
            }
            return total;
        }

        pub fn header(
            self: @This(),
            io: std.Io,
            opts: Options,
        ) !void {
            _ = io;
            _ = self;
            if (opts.color)
                try opts.term.setColor(.bold);
            var first = true;
            inline for (Di.field_names, Di.field_types) |_name, field_type| {
                const copts = comptime cell_opts(D, _name, field_type);
                if (comptime copts.hidden)
                    continue;
                if (!first)
                    try opts.term.writer.writeAll(opts.col_sep);
                first = false;

                const col_w = copts.col_size orelse opts.col_size;
                var col_buf: [256]u8 = undefined;
                const col = col_buf[0..col_w];
                const label = copts.name orelse comptime default_label(_name);
                center_into(col, label);

                try opts.term.writer.writeAll(col);
            }
            if (opts.color)
                try opts.term.setColor(.reset);
            try opts.term.writer.writeByte('\n');
        }

        pub fn set(self: *@This(), data: D) void {
            self.prev = self.curr;
            self.curr = data;
        }

        pub fn draw_row(self: @This(), io: std.Io, opts: Options) !void {
            const curr = self.curr orelse return error.Empty;
            const prev = self.prev;
            var first = true;
            inline for (Di.field_names, Di.field_types) |field_name, field_type| {
                const copts = comptime cell_opts(D, field_name, field_type);
                if (comptime copts.hidden)
                    continue;
                if (!first)
                    try opts.term.writer.writeAll(opts.col_sep);
                first = false;

                try @This()._cell(
                    io,
                    opts,
                    copts,
                    field_type,
                    @field(curr, field_name),
                    if (prev) |p|
                        @field(p, field_name)
                    else
                        null,
                );
            }
            try opts.term.writer.writeByte('\n');
        }

        pub inline fn _cell(
            io: std.Io,
            opts: Options,
            copts: CellOptions,
            comptime T: type,
            val: T,
            prev: ?T,
        ) !void {
            _ = io;
            const col_w = copts.col_size orelse opts.col_size;
            var raw_buf: [64]u8 = undefined;
            const float_val, const text = try format(T, val, &raw_buf);

            var prev_buf: [64]u8 = undefined;
            const prev_float: ?f64 = if (prev) |p|
                (try format(T, p, &prev_buf)).@"0"
            else
                null;

            var cell_buf: [256]u8 = undefined;
            const cell = cell_buf[0..col_w];
            center_into(cell, text);

            try copts.render(opts, prev_float, float_val, cell);
        }
    };
}

test "CellOptions color and filled" {
    const opts: CellOptions = .{};
    try std.testing.expectEqual(std.Io.Terminal.Color.green, opts.color(50, null, .white));
    try std.testing.expectEqual(std.Io.Terminal.Color.green, opts.color(50, 50, .white));
    try std.testing.expectEqual(std.Io.Terminal.Color.green, opts.color(52, 50, .white));
    try std.testing.expectEqual(std.Io.Terminal.Color.yellow, opts.color(55, 50, .white));
    try std.testing.expectEqual(std.Io.Terminal.Color.bright_red, opts.color(80, 50, .white));
    try std.testing.expectEqual(std.Io.Terminal.Color.cyan, opts.color(40, 50, .white));
    try std.testing.expectEqual(std.Io.Terminal.Color.bright_cyan, opts.color(20, 50, .white));

    try std.testing.expectEqual(@as(u8, 0), opts.filled(0, 10));
    try std.testing.expectEqual(@as(u8, 5), opts.filled(50, 10));
    try std.testing.expectEqual(@as(u8, 10), opts.filled(150, 10));

    const rate_opts = Rate.cell_options;
    try std.testing.expectEqual(@as(u8, 0), rate_opts.filled(0, 10));
    try std.testing.expectEqual(@as(u8, 1), rate_opts.filled(512, 10));
    try std.testing.expectEqual(@as(u8, 10), rate_opts.filled(300 * 1024 * 1024, 10));
    try std.testing.expectEqual(std.Io.Terminal.Color.green, rate_opts.color(1024, 512, .white));
    try std.testing.expectEqual(std.Io.Terminal.Color.bright_red, rate_opts.color(40 * 1024, 10 * 1024, .white));
    try std.testing.expectEqual(std.Io.Terminal.Color.bright_cyan, rate_opts.color(10 * 1024, 40 * 1024, .white));
}

test "Graph header and draw_row" {
    const Sample = struct {
        pub const cell_secret: CellOptions = .{ .hidden = true };
        pub const cell_ram: CellOptions = .{ .name = "MEM" };

        time: Time,
        cpu: Percent,
        ram: Usage,
        swap: Usage,
        secret: u32,
        net_rx: Rate,
    };

    var out_buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out_buf);
    var term: std.Io.Terminal = .{
        .writer = &writer,
        .mode = .no_color,
    };
    const opts: Options = .{
        .term = &term,
        .color = false,
        .col_size = 10,
    };

    try std.testing.expectEqual(@as(usize, 19 + 5 + 10 + 10 + 12 + 4 * 2), Graph(Sample).width(opts));

    var g: Graph(Sample) = .{};
    try g.header(std.testing.io, opts);
    g.set(.{
        .time = .{ .inner = .{ .nanoseconds = 0 } },
        .cpu = .{ .val = 42 },
        .ram = .{ .used = 512 * 1024 * 1024, .total = 1024 * 1024 * 1024 },
        .swap = .{ .used = 0, .total = 0 },
        .secret = 99,
        .net_rx = .{ .bytes_per_sec = 0 },
    });
    try g.draw_row(std.testing.io, opts);

    const rendered = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, rendered, "TIME") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "MEM") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "NET RX") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "SECRET") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "1970-01-01 00:00:00") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "42%") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "-") != null);
}
