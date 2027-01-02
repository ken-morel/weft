const std = @import("std");
const builtin = @import("builtin");

pub const Color = enum {
    black,
    red,
    green,
    yellow,
    blue,
    magenta,
    cyan,
    white,
    bright_black,
    bright_red,
    bright_green,
    bright_yellow,
    bright_blue,
    bright_magenta,
    bright_cyan,
    bright_white,
    dim,
    bold,
    reset,

    pub fn toStyle(self: @This()) std.Io.Terminal.Style {
        return switch (self) {
            .black => .{ .color = .black },
            .red => .{ .color = .red },
            .green => .{ .color = .green },
            .yellow => .{ .color = .yellow },
            .blue => .{ .color = .blue },
            .magenta => .{ .color = .magenta },
            .cyan => .{ .color = .cyan },
            .white => .{ .color = .white },
            .bright_black => .{ .color = .bright_black },
            .bright_red => .{ .color = .bright_red },
            .bright_green => .{ .color = .bright_green },
            .bright_yellow => .{ .color = .bright_yellow },
            .bright_blue => .{ .color = .bright_blue },
            .bright_magenta => .{ .color = .bright_magenta },
            .bright_cyan => .{ .color = .bright_cyan },
            .bright_white => .{ .color = .bright_white },
            .dim => .{ .weight = .dim },
            .bold => .{ .weight = .bold },
            .reset => .reset,
        };
    }
};

pub const Size = struct {
    rows: u16,
    cols: u16,
};

const default_size: Size = .{ .rows = 24, .cols = 80 };

file: std.Io.File,
file_writer: std.Io.File.Writer,
buffer: []u8,
mode: std.Io.Terminal.Mode,
style: std.Io.Terminal.Style = .reset,
is_tty: bool,
io: std.Io,
mutex: std.Io.Mutex = .init,

pub fn init(gpa: std.mem.Allocator, io: std.Io) !@This() {
    const file = std.Io.File.stdout();
    const buffer = try gpa.alloc(u8, 4 << 10);
    const mode = std.Io.Terminal.Mode.detect(io, file, false, false) catch |err|
        if (err == error.Canceled)
            return err
        else
            .no_color;
    return .{
        .file = file,
        .file_writer = file.writer(io, buffer),
        .buffer = buffer,
        .mode = mode,
        .is_tty = mode == .escape_codes,
        .io = io,
    };
}

pub fn deinit(self: *@This(), gpa: std.mem.Allocator, _: std.Io) void {
    gpa.free(self.buffer);
    self.* = undefined;
}

pub inline fn writer(self: *@This()) *std.Io.Writer {
    return &self.file_writer.interface;
}

fn flushUnlocked(self: *@This()) !void {
    try self.writer().flush();
}

pub fn flush(self: *@This()) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    try self.flushUnlocked();
}

pub fn terminal(self: *@This()) std.Io.Terminal {
    return .{ .writer = self.writer(), .mode = self.mode, .style = self.style };
}

fn colorUnlocked(self: *@This(), color: Color) void {
    var t = self.terminal();
    t.setStyle(color.toStyle()) catch {};
    self.style = t.style;
}

fn escapeUnlocked(self: *@This(), comptime fmt: []const u8, args: anytype) void {
    if (self.is_tty)
        self.writer().print(fmt, args) catch {};
}

fn escape(self: *@This(), comptime fmt: []const u8, args: anytype) void {
    if (!self.is_tty)
        return;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const prev = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(prev);
    self.escapeUnlocked(fmt, args);
}

pub fn setColor(self: *@This(), color: Color) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const prev = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(prev);
    self.colorUnlocked(color);
}

pub fn setReverse(self: *@This(), enable: bool) void {
    if (enable)
        self.escape("\x1b[7m", .{})
    else
        self.escape("\x1b[27m", .{});
}

pub fn clearLine(self: *@This()) void {
    self.escape("\x1b[2K\r", .{});
}

pub fn clearToEnd(self: *@This()) void {
    self.escape("\x1b[J", .{});
}

pub fn moveUp(self: *@This(), n: u16) void {
    if (n > 0)
        self.escape("\x1b[{d}A", .{n});
}

pub fn clearAbove(self: *@This(), lines: u16) void {
    if (!self.is_tty or lines == 0)
        return;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const prev = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(prev);
    self.escapeUnlocked("\x1b[{d}A", .{lines});
    self.escapeUnlocked("\x1b[J", .{});
}

pub fn headerInterval(self: *@This(), footer_lines: u16) usize {
    const rows: usize = self.getSize().rows;
    const h = if (rows > 0) rows else 24;
    const eff = if (h > footer_lines + 4) h - footer_lines else h;
    return @max(5, (eff * 2) / 3);
}

pub fn rule(self: *@This(), max_width: usize) void {
    const width: usize = @max(@min(@as(usize, self.getSize().cols), max_width), 10);
    var buf: [512]u8 = undefined;
    const glyph = "─";
    var pos: usize = 0;
    for (0..width) |_|
        if (pos + glyph.len <= buf.len) {
            @memcpy(buf[pos..][0..glyph.len], glyph);
            pos += glyph.len;
        };
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const prev = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(prev);
    self.escapeUnlocked("\x1b[2K\r", .{});
    self.colorUnlocked(.dim);
    self.writer().print("{s}", .{buf[0..pos]}) catch {};
    self.colorUnlocked(.reset);
    self.writer().writeByte('\n') catch {};
    self.flushUnlocked() catch {};
}

pub fn print(self: *@This(), comptime fmt: []const u8, args: anytype) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const prev = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(prev);
    self.writer().print(fmt, args) catch {};
    self.flushUnlocked() catch {};
}

pub fn println(self: *@This(), comptime fmt: []const u8, args: anytype) void {
    self.print(fmt ++ "\n", args);
}

pub fn styled(self: *@This(), color: Color, comptime fmt: []const u8, args: anytype) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const prev = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(prev);
    self.colorUnlocked(color);
    self.writer().print(fmt, args) catch {};
    self.colorUnlocked(.reset);
    self.flushUnlocked() catch {};
}

pub fn styledLn(self: *@This(), color: Color, comptime fmt: []const u8, args: anytype) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const prev = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(prev);
    self.colorUnlocked(color);
    self.writer().print(fmt, args) catch {};
    self.colorUnlocked(.reset);
    self.writer().writeByte('\n') catch {};
    self.flushUnlocked() catch {};
}

pub fn getSize(self: *@This()) Size {
    const prev = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(prev);
    return if (!(self.file.isTty(self.io) catch false))
        default_size
    else if (builtin.os.tag == .windows)
        windowsSize(self.io, self.file)
    else
        posixSize(self.io, self.file);
}

fn windowsSize(io: std.Io, file: std.Io.File) Size {
    var info = std.os.windows.CONSOLE.USER_IO.GET_SCREEN_BUFFER_INFO;
    const status = info.operate(io, file) catch return default_size;
    const window = info.Data.dwWindowSize;
    return if (status == .SUCCESS and window.X > 0 and window.Y > 0)
        .{ .rows = @intCast(window.Y), .cols = @intCast(window.X) }
    else
        default_size;
}

fn posixSize(io: std.Io, file: std.Io.File) Size {
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const res = io.operate(.{ .device_io_control = .{
        .file = file,
        .code = std.posix.T.IOCGWINSZ,
        .arg = &ws,
    } }) catch return default_size;
    return if (res.device_io_control >= 0 and ws.row > 0 and ws.col > 0)
        .{ .rows = ws.row, .cols = ws.col }
    else
        default_size;
}

fn timestampUnlocked(self: *@This()) void {
    const ts = std.Io.Clock.now(.real, self.io);
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, ts.toSeconds())) };
    const day = es.getDaySeconds();
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    self.colorUnlocked(.dim);
    self.writer().print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} ", .{
        yd.year,
        @backingInt(md.month),
        md.day_index + 1,
        day.getHoursIntoDay(),
        day.getMinutesIntoHour(),
        day.getSecondsIntoMinute(),
    }) catch {};
    self.colorUnlocked(.reset);
}

fn tagged(
    self: *@This(),
    timestamp: bool,
    tag_color: Color,
    tag_text: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const prev = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(prev);
    self.escapeUnlocked("\x1b[2K\r", .{});
    if (timestamp)
        self.timestampUnlocked();
    self.colorUnlocked(tag_color);
    self.writer().writeAll(tag_text) catch {};
    self.colorUnlocked(.reset);
    self.writer().print(fmt ++ "\n", args) catch {};
    self.flushUnlocked() catch {};
}

pub fn writeEvent(self: *@This(), tag_color: Color, tag_text: []const u8, comptime fmt: []const u8, args: anytype) void {
    self.tagged(false, tag_color, tag_text, fmt, args);
}

pub fn success(self: *@This(), comptime fmt: []const u8, args: anytype) void {
    self.tagged(true, .green, "ok: ", fmt, args);
}

const task_palette = [_]Color{
    .cyan,
    .bright_yellow,
    .magenta,
    .bright_blue,
    .bright_cyan,
    .bright_magenta,
    .green,
    .yellow,
    .bright_green,
};

pub fn taskColor(name: []const u8) Color {
    var idx: u8 = 0x55;
    for (name) |c|
        idx *%= c;
    return task_palette[idx % task_palette.len];
}

fn taskLogUnlocked(self: *@This(), color: Color, prefix: []const u8, line: []const u8, width: usize) !void {
    const w = self.writer();
    const separator = " │ ";
    const gutter = prefix.len + 3;
    const line_width = if (width > gutter + 10) width - gutter else 10;

    self.escapeUnlocked("\x1b[2K\r", .{});
    self.colorUnlocked(color);
    try w.writeAll(prefix);
    try w.writeAll(separator);
    self.colorUnlocked(.reset);

    var rest = line;
    while (true) {
        var take: usize = 0;
        var cols: usize = 0;
        while (take < rest.len and cols < line_width) {
            if (rest[take] == 0x1b and take + 1 < rest.len and rest[take + 1] == '[') {
                var esc_end = take + 2;
                while (esc_end < rest.len and (rest[esc_end] < 0x40 or rest[esc_end] > 0x7e))
                    esc_end += 1;
                take = if (esc_end < rest.len) esc_end + 1 else rest.len;
                continue;
            }
            const cp_len = std.unicode.utf8ByteSequenceLength(rest[take]) catch 1;
            const step = @min(cp_len, rest.len - take);
            take += step;
            cols += 1;
        }
        try w.writeAll(rest[0..take]);
        try w.writeByte('\n');
        rest = rest[take..];
        if (rest.len == 0)
            break;
        try w.splatByteAll(' ', prefix.len);
        try w.writeAll(separator);
    }
}

pub fn printLogs(self: *@This(), task: []const u8, content: []const u8) !void {
    const color = taskColor(task);
    const width = self.getSize().cols;

    try self.mutex.lock(self.io);
    defer self.mutex.unlock(self.io);

    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, content, "\r\n"), '\n');
    while (lines.next()) |line|
        try self.taskLogUnlocked(color, task, std.mem.trimEnd(u8, line, "\r"), width);
    try self.flushUnlocked();
}
