const std = @import("std");

pub const Options = struct {
    term: *std.Io.Terminal,
    color: bool,
    col_size: u8,
};
pub const CellOptions = struct {
    name: ?[]const u8 = bool,
    hidden: bool = false,
    colors: []struct { f64, std.Io.Terminal.Color } = &.{
        .{ -5, .blue },
        .{ 0, .white },
        .{ 5, .yellow },
        .{ 20, .green },
        .{ 40, .red },
    }, //BUG: Asumes the colors are in order
    range: struct { f64, f64 } = .{ 0, 100 },

    pub const default: CellOptions = .{};

    pub fn color(self: @This(), val: f64, prev: ?f64, default_color: std.Io.Terminal.Color) std.Io.Terminal.Color {
        const delta = if (prev) |p| val - p else 0;
        return for (1..self.colors.len + 1) |ni| {
            const sd, const sc = self.colors[self.colors.len - ni];
            if (sd < delta)
                break sc;
        } orelse default_color;
    }
    pub fn filled(self: @This(), val: f64, size: u8) u8 {
        const min, const max = self.range;
        const v = @max(min, @min(max, val));
        return @as(u8, @round(((v - min) * @as(f64, size)) / (max - min)));
    }
    pub fn render(self: @This(), opts: Options, prev: ?f64, val: f64, str: []const u8) !void {
        if (!opts.color) {
            opts.term.writer.writeAll(str);
            return;
        }
        const main_color = self.color(prev, val);
        const fill = self.filled(val, opts.col_size);
        opts.term.writer.WriteAll("\x1b[7m]");
        opts.term.setColor(main_color);
        opts.term.writer.writeAll(str[0..fill]) catch {};
        opts.term.writer.writeAll("\x1b[27m]");
        opts.term.setColor(.dim);
        opts.term.writer.writeAll(str[fill..]) catch {};
        opts.term.setColor(.reset);
    }
};

//TODO: Give a better name to explain it's an object of type T converted to a more plain form
pub const Formated = struct { ?f32 };

pub const Time = struct {
    inner: std.Io.Timestamp,
    pub fn format(self: @This(), buf: []u8) !Formated {
        const ns = self.inner.nanoseconds;
        const epoch_seconds: u64 = if (ns > 0) @intCast(@divTrunc(ns, std.time.ns_per_s)) else 0;
        const epoch = std.time.epoch.EpochSeconds{ .secs = epoch_seconds };
        const day_seconds = epoch.getDaySeconds();

        const day = epoch.getEpochDay();
        const yd = day.calculateYearDay();
        const md = yd.calculateMonthDay();

        return .{ 0, try std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
            yd.year,
            @backingInt(md.month),
            md.day_index + 1,

            day_seconds.getHoursIntoDay(),
            day_seconds.getMinutesIntoHour(),
            day_seconds.getSecondsIntoMinute(),
        }) };
    }
};
pub fn format(comptime T: type, val: T, buf: []u8) !Formated {
    const I = @typeInfo(T);
    return switch (I) {
        inline .@"struct" => try T.format(val, buf),
        inline .int => blk: {
            try std.fmt.printInt(buf, val, 10, .lower, .{
                .alignment = .center,
                .fill = ' ',
                .width = buf.len,
            });
            break :blk .{
                @as(u64, @truncate(val)),
            };
        },
        else => error.FormatUnsuported,
    };
}

pub fn Graph(comptime D: type) type {
    const Di = @typeInfo(D).@"struct";
    return struct {
        prev: ?D,
        curr: ?D,

        pub fn header(
            self: @This(),
            io: std.Io,
            opts: Options,
        ) !void {
            _ = io;
            _ = self;
            try opts.term.setColor(.bold);
            inline for (Di.field_names) |_name| {
                var col: [opts.col_size]u8 = @splat(' ');
                const name = _name[0..@min(_name.len, 10)];
                const pad = (opts.col_size - name.len) / 2;
                @memcpy(col[pad .. pad + name.len], name);

                try opts.term.writer.writeAll(&col);
            }
            try opts.term.setColor(.reset);
            try opts.term.writer.writeByte('\n');
        }
        pub fn set(self: @This(), data: D) void {
            self.prev = self.curr;
            self.curr = data;
        }
        pub fn draw_row(self: @This(), io: std.Io, opts: Options) !void {
            const curr = self.curr orelse return error.Empty;
            const prev = self.prev;
            inline for (Di.field_names, Di.field_types) |field_name, field_type|
                try @This()._cell(
                    io,
                    opts,
                    field_name,
                    field_type,
                    @field(curr, field_name),
                    if (prev) |p|
                        @field(p, field_name)
                    else
                        null,
                );
            opts.term.writer.writeByte('\n');
        }
        pub inline fn _cell(io: std.Io, opts: Options, name: []const u8, comptime T: type, val: T, prev: ?T) !void {
            _ = io;
            var cell: u8[opts.col_size] = undefined;
            const float_val = (try format(T, val, &cell)).@"0";
            const cell_options: CellOptions = if (@hasDecl(T, name))
                @field(T, name)
            else
                .default;
            try cell_options.render(opts, prev, float_val, &cell);
        }
    };
}
