const std = @import("std");

pub fn formatBytes(buf: []u8, bytes: u64) std.fmt.BufPrintError![]const u8 {
    const f: f64 = @floatFromInt(bytes);
    return try if (bytes >= 1024 * 1024 * 1024)
        std.fmt.bufPrint(buf, "{d:.1} GB", .{f / (1024.0 * 1024.0 * 1024.0)})
    else if (bytes >= 1024 * 1024)
        std.fmt.bufPrint(buf, "{d:.1} MB", .{f / (1024.0 * 1024.0)})
    else if (bytes >= 1024)
        std.fmt.bufPrint(buf, "{d:.1} KB", .{f / 1024.0})
    else
        std.fmt.bufPrint(buf, "{d} B", .{bytes});
}

pub fn formatSpeedBytes(buf: []u8, bytes: u64) std.fmt.BufPrintError![]const u8 {
    const f: f64 = @floatFromInt(bytes);
    return try if (bytes >= 1024 * 1024 * 1024)
        std.fmt.bufPrint(buf, "{d:.1} GB/s", .{f / (1024.0 * 1024.0 * 1024.0)})
    else if (bytes >= 1024 * 1024)
        std.fmt.bufPrint(buf, "{d:.1} MB/s", .{f / (1024.0 * 1024.0)})
    else if (bytes >= 1024)
        std.fmt.bufPrint(buf, "{d:.1} KB/s", .{f / 1024.0})
    else
        std.fmt.bufPrint(buf, "{d} B/s", .{bytes});
}

pub fn formatDuration(buf: []u8, ns: i96) []const u8 {
    if (ns < 1_000)
        return std.fmt.bufPrint(buf, "{d}ns", .{ns}) catch "..."
    else if (ns < 1_000_000)
        return std.fmt.bufPrint(buf, "{d:.2}µs", .{@as(f64, @floatFromInt(ns)) / 1_000.0}) catch "..."
    else if (ns < 1_000_000_000)
        return std.fmt.bufPrint(buf, "{d:.2}ms", .{@as(f64, @floatFromInt(ns)) / 1_000_000.0}) catch "..."
    else if (ns < 60 * std.time.ns_per_s)
        return std.fmt.bufPrint(buf, "{d:.2}s", .{@as(f64, @floatFromInt(ns)) / 1_000_000_000.0}) catch "...";

    const total_s: i96 = @divTrunc(ns, std.time.ns_per_s);
    if (total_s < 3600) {
        const m = @divTrunc(total_s, 60);
        const s = @rem(total_s, 60);
        return if (s == 0)
            std.fmt.bufPrint(buf, "{d}m", .{m}) catch "..."
        else
            std.fmt.bufPrint(buf, "{d}m{d}s", .{ m, s }) catch "...";
    } else if (total_s < 86400) {
        const h = @divTrunc(total_s, 3600);
        const m = @divTrunc(@rem(total_s, 3600), 60);
        return if (m == 0)
            std.fmt.bufPrint(buf, "{d}h", .{h}) catch "..."
        else
            std.fmt.bufPrint(buf, "{d}h{d}m", .{ h, m }) catch "...";
    } else {
        const d = @divTrunc(total_s, 86400);
        const h = @divTrunc(@rem(total_s, 86400), 3600);
        return if (h == 0)
            std.fmt.bufPrint(buf, "{d}d", .{d}) catch "..."
        else
            std.fmt.bufPrint(buf, "{d}d{d}h", .{ d, h }) catch "...";
    }
}
