const std = @import("std");

const errs = @import("errs");
const formatBytes = @import("sizes").formatBytes;

const paths = @import("../domain/paths.zig");
const spawn = @import("../domain/spawn.zig").spawn;
pub const devbox = @import("devbox.zig");
pub const NarInfo = @import("NarInfo.zig");
const NarUnpacker = @import("NarUnpacker.zig");

const install_lock_path = paths.weft_nix ++ "nar/.lock";
const download_locks_dir = paths.weft_nix ++ "nar/.locks";
const max_nix_install_retries = 5;
const max_http_attempts: usize = 4;
const max_nar_file_size: u64 = 4 << 30;
const max_nar_size: u64 = 16 << 30;

pub const ResolvedPkg = struct {
    pkg_id: []const u8,
    narinfo: ?NarInfo,
    installed: bool,
};

pub const Closure = struct {
    items: []ResolvedPkg,

    pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
        for (self.items) |*item| {
            if (item.narinfo) |*info|
                info.deinit(gpa);
            gpa.free(item.pkg_id);
        }
        gpa.free(self.items);
        self.* = undefined;
    }
};

const Node = struct {
    narinfo: ?NarInfo = null,
    installed: bool = false,
};

const HashingReader = struct {
    inner: *std.Io.Reader,
    hasher: std.crypto.hash.sha2.Sha256,
    bytes_read: u64 = 0,
    max_bytes: u64,
    overflow: bool = false,
    interface: std.Io.Reader,

    fn init(inner: *std.Io.Reader, max_bytes: u64, buffer: []u8) @This() {
        return .{
            .inner = inner,
            .hasher = .init(.{}),
            .max_bytes = max_bytes,
            .interface = .{
                .vtable = &.{
                    .stream = stream,
                },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *@This() = @alignCast(@fieldParentPtr("interface", r));
        const dest = try w.writableSliceGreedy(1);
        const max_len = limit.minInt(dest.len);
        const n = self.inner.readSliceShort(dest[0..max_len]) catch return error.ReadFailed;
        if (n == 0)
            return error.EndOfStream;
        self.bytes_read += n;
        if (self.bytes_read > self.max_bytes) {
            self.overflow = true;
            return error.ReadFailed;
        }
        self.hasher.update(dest[0..n]);
        w.advance(n);
        return n;
    }
};

fn verifyNarInfoMatchesPkgId(info: NarInfo, pkg_id: []const u8) bool {
    if (!NarInfo.isValidStorePath(info.store_path))
        return false;
    return std.mem.eql(u8, std.fs.path.basename(info.store_path), pkg_id);
}

fn isPkgInstalled(gpa: std.mem.Allocator, io: std.Io, pkg_id: []const u8) !bool {
    const cwd: std.Io.Dir = .cwd();
    const pkg_store_path = try std.fs.path.join(gpa, &.{ paths.weft_nix_store, pkg_id });
    defer gpa.free(pkg_store_path);

    if (cwd.access(io, pkg_store_path, .{})) |_|
        return true
    else |err|
        return if (err == error.FileNotFound)
            false
        else
            err;
}

fn fetchFrontierItem(
    gpa: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    pkg_id: []const u8,
    permits: *std.Io.Semaphore,
    out: *Node,
    first_err: *std.atomic.Value(u16),
) !void {
    if (first_err.load(.acquire) != 0)
        return;

    const result = fetchFrontierItemInner(gpa, io, client, pkg_id, permits) catch |err| {
        if (err != error.Canceled)
            _ = first_err.cmpxchgStrong(0, @intFromError(err), .acq_rel, .monotonic);
        return err;
    };
    out.* = result;
}

fn fetchFrontierItemInner(
    gpa: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    pkg_id: []const u8,
    permits: *std.Io.Semaphore,
) !Node {
    const log = std.log.scoped(.nix);
    if (!NarInfo.isValidPkgId(pkg_id))
        return error.InvalidHash;
    const pkg_hash = pkg_id[0..32];

    const installed = try isPkgInstalled(gpa, io, pkg_id);
    if (installed) {
        if (try readCachedNarinfo(gpa, io, pkg_hash)) |info| {
            if (verifyNarInfoMatchesPkgId(info, pkg_id))
                return .{ .narinfo = info, .installed = true };
            var bad = info;
            bad.deinit(gpa);
        }
        return .{ .narinfo = null, .installed = true };
    }

    try permits.wait(io);
    defer permits.post(io);

    var info = try fetchNarinfo(gpa, io, client, pkg_hash);
    if (!verifyNarInfoMatchesPkgId(info, pkg_id)) {
        info.deinit(gpa);
        log.warn("cached narinfo store path mismatch for {s}, refetching...", .{pkg_id});
        info = try fetchNarinfoRemote(gpa, io, client, pkg_hash);
        if (!verifyNarInfoMatchesPkgId(info, pkg_id)) {
            info.deinit(gpa);
            return error.StorePathMismatch;
        }
    }
    errdefer info.deinit(gpa);

    try cacheNarinfo(gpa, io, info, false);
    return .{ .narinfo = info, .installed = false };
}

pub fn resolveClosure(
    gpa: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    root_pkg_ids: []const []const u8,
    max_workers: u8,
) !Closure {
    const log = std.log.scoped(.nix);

    for (root_pkg_ids) |pkg_id|
        if (!NarInfo.isValidPkgId(pkg_id))
            return error.InvalidHash;

    var map: std.StringHashMapUnmanaged(Node) = .empty;
    defer {
        var it = map.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.narinfo) |*info|
                info.deinit(gpa);
            gpa.free(entry.key_ptr.*);
        }
        map.deinit(gpa);
    }

    var frontier: std.ArrayList([]const u8) = .empty;
    defer {
        for (frontier.items) |id|
            gpa.free(id);
        frontier.deinit(gpa);
    }

    var queued: std.StringHashMapUnmanaged(void) = .empty;
    defer queued.deinit(gpa);

    for (root_pkg_ids) |pkg_id| {
        if (queued.contains(pkg_id))
            continue;
        const owned = try gpa.dupe(u8, pkg_id);
        errdefer gpa.free(owned);
        try frontier.append(gpa, owned);
        try queued.put(gpa, owned, {});
    }

    var permits: std.Io.Semaphore = .{ .permits = @max(1, max_workers) };

    while (frontier.items.len > 0) {
        const results = try gpa.alloc(Node, frontier.items.len);
        defer gpa.free(results);
        @memset(results, .{});

        errdefer for (results) |*r| {
            if (r.narinfo) |*info|
                info.deinit(gpa);
        };

        var first_err: std.atomic.Value(u16) = .init(0);
        var group: std.Io.Group = .init;
        errdefer group.cancel(io);

        for (frontier.items, 0..) |pkg_id, i|
            _ = try spawn(
                io,
                fetchFrontierItem,
                .{ gpa, io, client, pkg_id, &permits, &results[i], &first_err },
                .{ .group = &group },
            );

        try group.await(io);
        const err_code = first_err.load(.acquire);
        if (err_code != 0)
            return @errorFromInt(err_code);

        for (frontier.items, results) |pkg_id, res| {
            try map.put(gpa, pkg_id, res);
        }

        var next_frontier: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (next_frontier.items) |id|
                gpa.free(id);
            next_frontier.deinit(gpa);
        }

        for (frontier.items, results) |pkg_id, res| {
            const info = res.narinfo orelse continue;
            var refs = info.iterReferences();
            while (refs.next()) |dep| {
                if (dep.len == 0 or std.mem.eql(u8, dep, pkg_id))
                    continue;
                if (!NarInfo.isValidPkgId(dep))
                    return error.InvalidNarInfo;
                if (map.contains(dep) or queued.contains(dep))
                    continue;
                const dep_owned = try gpa.dupe(u8, dep);
                errdefer gpa.free(dep_owned);
                try next_frontier.append(gpa, dep_owned);
                try queued.put(gpa, dep_owned, {});
            }
        }

        frontier.deinit(gpa);
        frontier = next_frontier;
    }

    const Frame = struct {
        pkg_id: []const u8,
        expanded: bool,
    };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(gpa);

    var visited: std.StringHashMapUnmanaged(void) = .empty;
    defer visited.deinit(gpa);

    var ordered: std.ArrayList(ResolvedPkg) = .empty;
    errdefer ordered.deinit(gpa);

    for (root_pkg_ids) |root| {
        if (visited.contains(root))
            continue;
        try stack.append(gpa, .{ .pkg_id = root, .expanded = false });
        while (stack.pop()) |frame| {
            if (frame.expanded) {
                if (map.fetchRemove(frame.pkg_id)) |kv|
                    try ordered.append(gpa, .{
                        .pkg_id = kv.key,
                        .narinfo = kv.value.narinfo,
                        .installed = kv.value.installed,
                    });
                continue;
            }
            if (visited.contains(frame.pkg_id))
                continue;
            try visited.put(gpa, frame.pkg_id, {});
            try stack.append(gpa, .{ .pkg_id = frame.pkg_id, .expanded = true });

            if (map.get(frame.pkg_id)) |node| {
                if (node.narinfo) |info| {
                    var refs = info.iterReferences();
                    while (refs.next()) |dep| {
                        if (dep.len == 0 or std.mem.eql(u8, dep, frame.pkg_id))
                            continue;
                        if (!visited.contains(dep) and map.contains(dep))
                            try stack.append(gpa, .{ .pkg_id = dep, .expanded = false });
                    }
                }
            }
        }
    }

    std.mem.reverse(ResolvedPkg, ordered.items);

    var to_install: usize = 0;
    for (ordered.items) |item| {
        if (!item.installed)
            to_install += 1;
        log.debug("resolved nix pkg: {s} (installed={})", .{ item.pkg_id, item.installed });
    }
    log.info("resolved {d} nix package(s) ({d} to install)", .{ ordered.items.len, to_install });

    return .{ .items = try ordered.toOwnedSlice(gpa) };
}

fn installResolvedItem(
    gpa: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    item: *ResolvedPkg,
    keep_nar: bool,
) anyerror!void {
    const log = std.log.scoped(.installPackage);
    const pkg_id = item.pkg_id;
    const pkg_hash = pkg_id[0..32];

    var last_err: anyerror = error.DownloadFailed;
    for (0..max_nix_install_retries) |i| {
        const force = i > 0;
        const step_res: anyerror!void = step: {
            if (try isPkgInstalled(gpa, io, pkg_id)) {
                item.installed = true;
                break :step {};
            }

            if (force or item.narinfo == null) {
                var fresh = try fetchNarinfoRemote(gpa, io, client, pkg_hash);
                if (!verifyNarInfoMatchesPkgId(fresh, pkg_id)) {
                    fresh.deinit(gpa);
                    break :step error.StorePathMismatch;
                }
                if (item.narinfo) |*old|
                    old.deinit(gpa);
                item.narinfo = fresh;
                try cacheNarinfo(gpa, io, fresh, force);
            }

            const info = item.narinfo orelse break :step error.InvalidNarInfo;
            try downloadNar(gpa, io, client, info, force);
            try installNar(gpa, io, info, keep_nar);
            item.installed = true;
        };

        if (step_res) |_|
            break
        else |err| {
            log.err("Error installing package {s}: {any}", .{ pkg_id, err });
            last_err = err;
            switch (err) {
                error.InvalidNarInfo,
                error.InvalidHttpResponse,
                error.EndOfStream,
                error.DownloadFailed,
                error.TransientHttpError,
                error.InvalidContentRange,
                error.NarHashMismatch,
                error.NarSizeMismatch,
                => log.info("retrying for the {d}'th time", .{i}),
                else => return err,
            }
        }
    } else {
        log.err("Failed to install {s} after {d} retries", .{ pkg_id, max_nix_install_retries });
        return last_err;
    }
}

fn workerLoop(
    gpa: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    items: []ResolvedPkg,
    to_install: []const usize,
    next_idx: *std.atomic.Value(usize),
    first_err: *std.atomic.Value(u16),
    keep_nar: bool,
) !void {
    while (first_err.load(.acquire) == 0) {
        const idx = next_idx.fetchAdd(1, .monotonic);
        if (idx >= to_install.len)
            return;
        installResolvedItem(gpa, io, client, &items[to_install[idx]], keep_nar) catch |err| {
            if (err != error.Canceled)
                _ = first_err.cmpxchgStrong(0, @intFromError(err), .acq_rel, .monotonic);
            return err;
        };
    }
}

pub fn installPackages(
    gpa: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    pkg_list: []const []const u8,
    max_downloads: u8,
    keep_nar: bool,
) !void {
    if (pkg_list.len == 0)
        return;

    var closure = try resolveClosure(gpa, io, client, pkg_list, max_downloads);
    defer closure.deinit(gpa);

    var to_install: std.ArrayList(usize) = .empty;
    defer to_install.deinit(gpa);
    for (closure.items, 0..) |item, i|
        if (!item.installed)
            try to_install.append(gpa, i);

    if (to_install.items.len == 0)
        return;

    const worker_count = @min(to_install.items.len, @as(usize, @max(1, max_downloads)));
    var next_idx: std.atomic.Value(usize) = .init(0);
    var first_err: std.atomic.Value(u16) = .init(0);

    var group: std.Io.Group = .init;
    errdefer group.cancel(io);

    for (0..worker_count) |_|
        _ = try spawn(
            io,
            workerLoop,
            .{ gpa, io, client, closure.items, to_install.items, &next_idx, &first_err, keep_nar },
            .{ .group = &group },
        );

    try group.await(io);
    const err_code = first_err.load(.acquire);
    if (err_code != 0)
        return @errorFromInt(err_code);
}

pub fn installPackage(
    gpa: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    pkg_id: []const u8,
    max_downloads: u8,
    keep_nar: bool,
) !void {
    return try installPackages(gpa, io, client, &.{pkg_id}, max_downloads, keep_nar);
}

fn fetchNarinfoRemote(gpa: std.mem.Allocator, io: std.Io, client: *std.http.Client, hash: []const u8) !NarInfo {
    const log = std.log.scoped(.nix);
    if (!NarInfo.isValidHash(hash))
        return error.InvalidHash;
    var attempt: usize = 0;
    while (true)
        return NarInfo.fetch(gpa, client, hash) catch |err| {
            if (err == error.Canceled or err == error.OutOfMemory or attempt + 1 >= max_http_attempts or err == error.InvalidHash or err == error.InvalidNarInfo)
                return err;
            log.warn("narinfo fetch failed for {s} ({s}), retrying ({d}/{d})...", .{
                hash,
                @errorName(err),
                attempt + 1,
                max_http_attempts - 1,
            });
            try std.Io.sleep(io, .fromSeconds(5), .awake);
            attempt += 1;
            continue;
        };
}

pub fn readCachedNarinfo(gpa: std.mem.Allocator, io: std.Io, hash: []const u8) !?NarInfo {
    const log = std.log.scoped(.nix);
    if (!NarInfo.isValidHash(hash))
        return error.InvalidHash;
    const cwd: std.Io.Dir = .cwd();
    const path = try gpa.print(paths.weft_nix_narinfo_file, .{hash});
    defer gpa.free(path);
    if (cwd.openDir(io, paths.weft_nix_narinfo, .{})) |narinfo_dir| {
        defer narinfo_dir.close(io);
        if (narinfo_dir.readFileAlloc(io, path, gpa, .limited(NarInfo.max_size))) |content| {
            if (NarInfo.parse(content)) |info| {
                const base = std.fs.path.basename(info.store_path);
                if (base.len >= 32 and std.mem.eql(u8, base[0..32], hash))
                    return info;
            }
            gpa.free(content);
            log.warn("cached narinfo for {s} is invalid, refetching...", .{hash});
            narinfo_dir.deleteFile(io, path) catch |err|
                if (err != error.FileNotFound)
                    return err;
        } else |err| if (err != error.FileNotFound)
            return err;
    } else |err| if (err != error.FileNotFound)
        return err;
    return null;
}

pub fn fetchNarinfo(gpa: std.mem.Allocator, io: std.Io, client: *std.http.Client, hash: []const u8) !NarInfo {
    if (!NarInfo.isValidHash(hash))
        return error.InvalidHash;
    if (try readCachedNarinfo(gpa, io, hash)) |info|
        return info;
    return try fetchNarinfoRemote(gpa, io, client, hash);
}

pub fn cacheNarinfo(gpa: std.mem.Allocator, io: std.Io, info: NarInfo, force: bool) !void {
    if (!NarInfo.isValidStorePath(info.store_path))
        return error.InvalidNarInfo;
    const cwd: std.Io.Dir = .cwd();
    const narinfo_dir = try cwd.openDir(io, paths.weft_nix_narinfo, .{});
    defer narinfo_dir.close(io);

    const store_base = std.fs.path.basename(info.store_path);
    const hash = store_base[0..32];
    const filename = try gpa.print(paths.weft_nix_narinfo_file, .{hash});
    defer gpa.free(filename);
    var atomic = try narinfo_dir.createFileAtomic(io, filename, .{
        .make_path = true,
        .replace = true,
    });
    defer atomic.deinit(io);

    try atomic.file.writeStreamingAll(io, info.raw);
    if (force)
        try atomic.replace(io)
    else
        atomic.link(io) catch |err|
            if (err != error.PathAlreadyExists)
                return err;
}

fn verifyNarFile(io: std.Io, file: std.Io.File, narinfo: NarInfo) !bool {
    const stat = try file.stat(io);
    const is_uncompressed = narinfo.compression.len == 0 or std.mem.eql(u8, narinfo.compression, "none");
    const expected_size = if (narinfo.file_size > 0)
        narinfo.file_size
    else if (is_uncompressed)
        narinfo.nar_size
    else
        0;
    if (expected_size > 0 and stat.size != expected_size)
        return false;

    const expected = if (narinfo.file_hash) |h|
        NarInfo.parseNixSha256(h)
    else if (is_uncompressed)
        NarInfo.parseNixSha256(narinfo.nar_hash)
    else
        null;
    if (expected == null)
        return false;

    var buf: [16 << 10]u8 = undefined;
    var reader = file.reader(io, &buf);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});

    while (true) {
        const slice = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        hasher.update(slice);
        reader.interface.toss(slice.len);
    }

    var actual: [32]u8 = undefined;
    hasher.final(&actual);
    return std.mem.eql(u8, &actual, &(expected orelse unreachable));
}

fn checkContentRangeOffset(head: std.http.Client.Response.Head, expected_offset: u64) bool {
    var prefix_buf: [48]u8 = undefined;
    const prefix = std.fmt.bufPrint(&prefix_buf, "bytes {d}-", .{expected_offset}) catch return false;

    var it = head.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "content-range"))
            return std.mem.startsWith(u8, header.value, prefix);
    }
    return false;
}

pub fn downloadNar(gpa: std.mem.Allocator, io: std.Io, client: *std.http.Client, narinfo: NarInfo, force: bool) !void {
    const log = std.log.scoped(.nix);
    const cwd: std.Io.Dir = .cwd();

    if (!NarInfo.isValidStorePath(narinfo.store_path) or !NarInfo.isValidNarUrl(narinfo.url))
        return error.InvalidNarInfo;
    if (narinfo.file_size > max_nar_file_size)
        return error.DownloadTooLarge;

    const pkg_id = std.fs.path.basename(narinfo.store_path);
    const pkg_hash = pkg_id[0..32];

    const locks_dir = try cwd.createDirPathOpen(io, download_locks_dir, .{});
    defer locks_dir.close(io);
    const dl_lock = try locks_dir.createFile(io, pkg_hash, .{
        .lock = .exclusive,
        .lock_nonblocking = false,
        .truncate = false,
    });
    defer dl_lock.close(io);

    const nar_dir = try cwd.openDir(io, paths.weft_nix_nar, .{});
    defer nar_dir.close(io);

    const url = try gpa.print("https://cache.nixos.org/{s}", .{narinfo.url});
    defer gpa.free(url);

    const nar_name = std.fs.path.basename(narinfo.url);

    if (!force)
        if (nar_dir.openFile(io, nar_name, .{ .mode = .read_only })) |cached_file| {
            defer cached_file.close(io);
            if (try verifyNarFile(io, cached_file, narinfo))
                return;
            log.warn("cached nar {s} failed verification, redownloading...", .{nar_name});
        } else |e| if (e != error.FileNotFound)
            return e;

    const part_name = try gpa.print("{s}.part", .{nar_name});
    defer gpa.free(part_name);

    var part_file = try nar_dir.createFile(io, part_name, .{
        .read = true,
        .truncate = force,
    });
    defer part_file.close(io);

    var size_buf: [32]u8 = undefined;
    const size_str = formatBytes(&size_buf, narinfo.file_size) catch "...";

    const initial_stat = try part_file.stat(io);
    if (narinfo.file_size > 0 and initial_stat.size > narinfo.file_size) {
        log.warn("partial file {s} exceeds expected size ({d} > {d}), restarting...", .{
            part_name,
            initial_stat.size,
            narinfo.file_size,
        });
        try part_file.setLength(io, 0);
    } else if (initial_stat.size > 0) {
        var off_buf: [32]u8 = undefined;
        const off_str = formatBytes(&off_buf, initial_stat.size) catch "...";
        log.warn("resuming {s} for {s} ({s} / {s})...", .{ nar_name, pkg_id, off_str, size_str });
    } else log.warn("downloading {s} for {s} ({s})...", .{ nar_name, pkg_id, size_str });

    const redirect_buf = try gpa.alloc(u8, 8 << 10);
    defer gpa.free(redirect_buf);
    const transfer_buf = try gpa.alloc(u8, 4 << 10);
    defer gpa.free(transfer_buf);

    const max_bytes = if (narinfo.file_size > 0) narinfo.file_size else max_nar_file_size;

    var attempt: usize = 0;
    while (attempt < max_http_attempts) : (attempt += 1) {
        const offset = (try part_file.stat(io)).size;
        if (narinfo.file_size > 0 and offset == narinfo.file_size) {
            if (try verifyNarFile(io, part_file, narinfo)) {
                try nar_dir.rename(part_name, nar_dir, nar_name, io);
                return;
            }
            log.warn("verification failed for {s}, restarting download...", .{nar_name});
            try part_file.setLength(io, 0);
        }

        const dl_result = downloadAttempt(
            io,
            client,
            url,
            part_file,
            (try part_file.stat(io)).size,
            max_bytes,
            redirect_buf,
            transfer_buf,
        );

        if (dl_result) |_| {
            if (try verifyNarFile(io, part_file, narinfo)) {
                try nar_dir.rename(part_name, nar_dir, nar_name, io);
                return;
            }
            log.warn("verification failed for {s}, restarting download...", .{nar_name});
            try part_file.setLength(io, 0);
        } else |err| {
            if (err == error.Canceled)
                return err;
            if (attempt + 1 >= max_http_attempts)
                return err;
            log.warn("download failed for {s} ({s}), retrying  ({d}/{d})...", .{
                nar_name,
                @errorName(err),
                attempt + 1,
                max_http_attempts - 1,
            });
            try std.Io.sleep(io, .fromSeconds(5), .awake);
        }
    }

    return error.DownloadFailed;
}

fn downloadAttempt(
    io: std.Io,
    client: *std.http.Client,
    url: []const u8,
    part_file: std.Io.File,
    initial_offset: u64,
    max_bytes: u64,
    redirect_buf: []u8,
    transfer_buf: []u8,
) !void {
    var range_buf: [48]u8 = undefined;
    var headers_buf: [1]std.http.Header = undefined;
    const extra_headers: []const std.http.Header = if (initial_offset > 0) blk: {
        const range_val = try std.fmt.bufPrint(&range_buf, "bytes={d}-", .{initial_offset});
        headers_buf[0] = .{ .name = "Range", .value = range_val };
        break :blk &headers_buf;
    } else &.{};

    var req = try client.request(.GET, try .parse(url), .{
        .redirect_behavior = @fromBackingInt(@intCast(5)),
        .extra_headers = extra_headers,
    });
    defer req.deinit();

    try req.sendBodiless();

    var resp = try req.receiveHead(redirect_buf);
    var write_offset: u64 = initial_offset;
    switch (resp.head.status) {
        .ok => {
            if (initial_offset > 0) {
                try part_file.setLength(io, 0);
                write_offset = 0;
            }
        },
        .partial_content => {
            if (initial_offset > 0 and !checkContentRangeOffset(resp.head, initial_offset)) {
                try part_file.setLength(io, 0);
                return error.InvalidContentRange;
            }
        },
        .range_not_satisfiable => {
            try part_file.setLength(io, 0);
            return error.RangeNotSatisfiable;
        },
        .too_many_requests, .internal_server_error, .bad_gateway, .service_unavailable, .gateway_timeout => {
            return error.TransientHttpError;
        },
        else => return error.InvalidHttpResponse,
    }

    const http_reader = resp.reader(transfer_buf);
    var buf: [16 << 10]u8 = undefined;
    var writer = part_file.writer(io, &buf);
    try writer.seekTo(write_offset);

    var chunk: [16 << 10]u8 = undefined;
    var written: u64 = 0;
    while (true) {
        const n = http_reader.readSliceShort(&chunk) catch |err| {
            writer.interface.flush() catch {};
            return err;
        };
        if (n == 0)
            break;
        written += n;
        if (write_offset + written > max_bytes) {
            writer.interface.flush() catch {};
            try part_file.setLength(io, 0);
            return error.DownloadTooLarge;
        }
        writer.interface.writeAll(chunk[0..n]) catch |err| {
            writer.interface.flush() catch {};
            return err;
        };
    }
    try writer.interface.flush();
}

fn verifyAndUnpack(
    gpa: std.mem.Allocator,
    io: std.Io,
    tmp_path: []const u8,
    inner: *std.Io.Reader,
    narinfo: NarInfo,
    expected_nar_hash: [32]u8,
) !void {
    var hash_buf: [16 << 10]u8 = undefined;
    var hashing: HashingReader = .init(inner, narinfo.nar_size, &hash_buf);

    NarUnpacker.unpack(gpa, io, tmp_path, &hashing.interface) catch |err| {
        if (hashing.overflow)
            return error.NarSizeMismatch;
        return err;
    };

    if (hashing.overflow)
        return error.NarSizeMismatch;
    if (hashing.interface.bufferedLen() != 0)
        return error.NarSizeMismatch;

    var tail_buf: [1]u8 = undefined;
    const extra = try hashing.inner.readSliceShort(&tail_buf);
    if (extra > 0)
        return error.NarSizeMismatch;
    if (hashing.bytes_read != narinfo.nar_size)
        return error.NarSizeMismatch;

    var actual: [32]u8 = undefined;
    hashing.hasher.final(&actual);
    if (!std.mem.eql(u8, &actual, &expected_nar_hash))
        return error.NarHashMismatch;
}

pub fn installNar(gpa: std.mem.Allocator, io: std.Io, narinfo: NarInfo, keep_nar: bool) !void {
    const log = std.log.scoped(.nix);
    const cwd: std.Io.Dir = .cwd();

    if (!NarInfo.isValidStorePath(narinfo.store_path) or !NarInfo.isValidNarUrl(narinfo.url))
        return error.InvalidNarInfo;
    if (narinfo.nar_size == 0 or narinfo.nar_size > max_nar_size)
        return error.NarSizeMismatch;
    const expected_nar_hash = NarInfo.parseNixSha256(narinfo.nar_hash) orelse return error.InvalidNarInfo;

    const nar_name = std.fs.path.basename(narinfo.url);
    const pkg_id = std.fs.path.basename(narinfo.store_path);
    const pkg_store_path = try std.fs.path.join(gpa, &.{ paths.weft_nix_store, pkg_id });
    defer gpa.free(pkg_store_path);

    const lock = try cwd.createFile(
        io,
        install_lock_path,
        .{
            .lock = .exclusive,
            .lock_nonblocking = false,
        },
    );
    defer lock.close(io);

    const nar_dir = try cwd.openDir(io, paths.weft_nix_nar, .{});
    defer nar_dir.close(io);

    if (cwd.access(io, pkg_store_path, .{})) |_| {
        if (!keep_nar)
            _ = try errs.ignore(nar_dir.deleteFile(io, nar_name), error{FileNotFound});
        return;
    } else |err| if (err != error.FileNotFound)
        return err;

    const file = try nar_dir.openFile(io, nar_name, .{ .mode = .read_only });
    defer file.close(io);

    var reader_buf: [4 << 10]u8 = undefined;
    var file_reader = file.reader(io, &reader_buf);

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_path = try gpa.print("{s}.tmp-{s}", .{ pkg_store_path, &hex });
    defer gpa.free(tmp_path);
    defer cwd.deleteTree(io, tmp_path) catch {};

    if (std.mem.eql(u8, narinfo.compression, "zstd")) {
        const zstd_buf = try gpa.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
        defer gpa.free(zstd_buf);
        var decompress = std.compress.zstd.Decompress.init(&file_reader.interface, zstd_buf, .{});
        try verifyAndUnpack(gpa, io, tmp_path, &decompress.reader, narinfo, expected_nar_hash);
    } else if (std.mem.eql(u8, narinfo.compression, "xz")) {
        const xz_buf = try gpa.alloc(u8, 8 << 20);
        defer gpa.free(xz_buf);
        var decompress = try std.compress.xz.Decompress.init(&file_reader.interface, gpa, xz_buf);
        defer decompress.deinit();
        try verifyAndUnpack(gpa, io, tmp_path, &decompress.reader, narinfo, expected_nar_hash);
    } else if (std.mem.eql(u8, narinfo.compression, "none") or narinfo.compression.len == 0)
        try verifyAndUnpack(gpa, io, tmp_path, &file_reader.interface, narinfo, expected_nar_hash)
    else {
        log.err("unsupported compression '{s}' for {s}", .{ narinfo.compression, pkg_id });
        return error.UnsupportedCompression;
    }

    try std.Io.Dir.renameAbsolute(tmp_path, pkg_store_path, io);
    if (!keep_nar)
        _ = try errs.ignore(nar_dir.deleteFile(io, nar_name), error{FileNotFound});
    log.debug("installed {s}", .{pkg_id});
}
