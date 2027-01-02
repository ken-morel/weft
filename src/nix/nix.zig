const std = @import("std");

const errs = @import("errs");
const NarInfo = @import("NarInfo");
const sizes = @import("sizes");

const paths = @import("../domain/paths.zig");
const spawn = @import("../domain/spawn.zig").spawn;
pub const devbox = @import("devbox.zig");
const NarUnpacker = @import("NarUnpacker.zig");

const log = std.log.scoped(.nix);

const install_lock_path = paths.weft_nix ++ "nar/.lock";
const download_locks_dir = paths.weft_nix ++ "nar/.locks";
const max_nix_install_retries = 5;
const max_http_attempts: usize = 4;
const max_nar_file_size: u64 = 4 << 30;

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

fn isPkgInstalled(gpa: std.mem.Allocator, io: std.Io, pkg_id: []const u8) !bool {
    const pkg_store_path = try std.fs.path.join(gpa, &.{ paths.weft_nix_store, pkg_id });
    defer gpa.free(pkg_store_path);

    return if (std.Io.Dir.cwd().access(io, pkg_store_path, .{})) |_|
        true
    else |err| if (err == error.FileNotFound)
        false
    else
        err;
}

fn installPackageWorker(
    gpa: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    initial_info: NarInfo,
    permits: *std.Io.Semaphore,
    first_err: *std.atomic.Value(u16),
    keep_nar: bool,
) !void {
    var holding_permit = true;
    defer if (holding_permit)
        permits.post(io);

    if (first_err.load(.acquire) != 0)
        return;

    const pkg_id = std.fs.path.basename(initial_info.store_path);
    const hash: NarInfo.PackageHash = try .parse(pkg_id[0..32]);

    var info = initial_info;
    var owns_info = false;
    defer if (owns_info)
        info.deinit(gpa);

    var last_err: anyerror = error.DownloadFailed;
    for (0..max_nix_install_retries) |attempt| {
        const force = attempt > 0;
        const step_res: anyerror!void = step: {
            if (try isPkgInstalled(gpa, io, pkg_id))
                break :step {};
            if (!holding_permit) {
                try permits.wait(io);
                holding_permit = true;
            }
            if (force) {
                var fresh = try narinfo.fetchRemote(gpa, io, client, hash, max_http_attempts);
                errdefer fresh.deinit(gpa);
                try narinfo.cache(gpa, io, fresh, true);
                if (owns_info)
                    info.deinit(gpa);
                info = fresh;
                owns_info = true;
            }
            try downloadNar(gpa, io, client, info, force);
            holding_permit = false;
            permits.post(io);
            try installNar(gpa, io, info, keep_nar);
        };

        if (step_res) |_|
            return
        else |err| {
            if (err == error.Canceled)
                return err;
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
                => log.info("retrying for the {d}'th time", .{attempt}),
                else => {
                    _ = first_err.cmpxchgStrong(0, @intFromError(err), .acq_rel, .monotonic);
                    return err;
                },
            }
        }
    }
    log.err("Failed to install {s} after {d} retries", .{ pkg_id, max_nix_install_retries });
    _ = first_err.cmpxchgStrong(0, @intFromError(last_err), .acq_rel, .monotonic);
    return last_err;
}

pub fn installPackages(
    gpa: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    root_pkgs: []const NarInfo.PackageHash,
    permits: *std.Io.Semaphore,
    keep_nar: bool,
) !void {
    if (root_pkgs.len == 0)
        return;

    var packages: std.AutoHashMapUnmanaged(NarInfo.PackageHash, ?NarInfo) = .empty;
    defer {
        var iter = packages.valueIterator();
        while (iter.next()) |val|
            if (val.*) |*info|
                info.deinit(gpa);
        packages.deinit(gpa);
    }

    fetch_packages: {
        for (root_pkgs) |pkg|
            try packages.put(gpa, pkg, null);

        while (hash: {
            var iter = packages.iterator();
            break :hash while (iter.next()) |entry| {
                if (entry.value_ptr.* == null)
                    break entry.key_ptr.*;
            } else null;
        }) |hash| {
            var info = try narinfo.fetch(gpa, io, client, hash);
            errdefer info.deinit(gpa);
            try packages.put(gpa, hash, info);
            var iter = info.iterReferences();
            while (iter.next()) |ref| {
                if (ref.len < 32)
                    continue;
                const dep: NarInfo.PackageHash = try .parse(ref[0..32]);
                if (!dep.eql(hash)) {
                    const gop = try packages.getOrPut(gpa, dep);
                    if (!gop.found_existing)
                        gop.value_ptr.* = null;
                }
            }
        }
        break :fetch_packages;
    }

    var first_err: std.atomic.Value(u16) = .init(0);
    var group: std.Io.Group = .init;
    errdefer group.cancel(io);

    var iter = packages.iterator();
    while (iter.next()) |entry| {
        if (first_err.load(.acquire) != 0)
            break;
        const info = entry.value_ptr.* orelse continue;
        if (try isPkgInstalled(gpa, io, std.fs.path.basename(info.store_path)))
            continue;
        try permits.wait(io);
        errdefer permits.post(io);
        _ = try spawn(
            io,
            installPackageWorker,
            .{ gpa, io, client, info, permits, &first_err, keep_nar },
            .{ .group = &group },
        );
    }

    try group.await(io);
    const err_code = first_err.load(.acquire);
    if (err_code != 0)
        return @errorFromInt(err_code);
}

pub const narinfo = struct {
    fn fetchRemote(
        gpa: std.mem.Allocator,
        io: std.Io,
        client: *std.http.Client,
        hash: NarInfo.PackageHash,
        max_attempts: u8,
    ) !NarInfo {
        return for (0..max_attempts) |i|
            break NarInfo.fetch(
                gpa,
                client,
                hash,
            ) catch |err| {
                if (switch (err) {
                    error.Canceled,
                    error.OutOfMemory,
                    error.InvalidHash,
                    error.InvalidLength,
                    error.InvalidCharacter,
                    error.MissingPackageHashSeperator,
                    error.InvalidStorePath,
                    error.InvalidNarUrl,
                    error.InvalidNarSize,
                    error.InvalidFileSize,
                    error.MissingFileHash,
                    error.UnsupportedHash,
                    error.InvalidB64HashLength,
                    error.NixHashOverflow,
                    => true,
                    else => i + 1 >= max_attempts,
                })
                    return err;
                log.warn("narinfo fetch failed for {f}: {s}", .{
                    hash,
                    @errorName(err),
                });
                try std.Io.sleep(io, .fromSeconds(5), .awake);
                continue;
            }
        else
            error.NarinfoFetchFailed;
    }

    pub fn readCached(gpa: std.mem.Allocator, io: std.Io, hash: NarInfo.PackageHash) !?NarInfo {
        const filename = try gpa.print("{f}.narinfo", .{hash});
        defer gpa.free(filename);

        const narinfo_dir = std.Io.Dir.cwd().openDir(
            io,
            paths.weft_nix_narinfo,
            .{},
        ) catch |err|
            return if (err != error.FileNotFound)
                err
            else
                null;
        defer narinfo_dir.close(io);

        const content = narinfo_dir.readFileAlloc(
            io,
            filename,
            gpa,
            .limited(NarInfo.max_size),
        ) catch |err|
            return if (err == error.FileNotFound)
                null
            else
                err;

        return NarInfo.parse(
            content,
        ) catch |err| {
            gpa.free(content);
            log.warn("cached narinfo for {f} is invalid ({s}), deleting...", .{ hash, @errorName(err) });
            narinfo_dir.deleteFile(
                io,
                filename,
            ) catch |del_err|
                if (del_err != error.FileNotFound)
                    return del_err;
            return null;
        };
    }

    pub fn fetch(gpa: std.mem.Allocator, io: std.Io, client: *std.http.Client, hash: NarInfo.PackageHash) !NarInfo {
        if (try readCached(gpa, io, hash)) |info|
            return info;
        var info = try fetchRemote(gpa, io, client, hash, max_http_attempts);
        errdefer info.deinit(gpa);
        try cache(gpa, io, info, false);
        return info;
    }

    pub fn cache(gpa: std.mem.Allocator, io: std.Io, info: NarInfo, force: bool) !void {
        try NarInfo.validateStorePath(info.store_path);
        const narinfo_dir = try std.Io.Dir.cwd().openDir(io, paths.weft_nix_narinfo, .{});
        defer narinfo_dir.close(io);

        const filename = try gpa.print("{s}.narinfo", .{std.fs.path.basename(info.store_path)[0..32]});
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
            atomic.link(
                io,
            ) catch |err|
                if (err != error.PathAlreadyExists)
                    return err;
    }
};

fn verifyNarFile(io: std.Io, file: std.Io.File, info: NarInfo) !bool {
    const is_uncompressed = info.compression.len == 0 or std.mem.eql(u8, info.compression, "none");
    const expected_size = if (info.file_size > 0)
        info.file_size
    else if (is_uncompressed)
        info.nar_size
    else
        0;
    if (expected_size > 0 and (try file.stat(io)).size != expected_size)
        return false;

    const expected = if (info.file_hash) |h|
        NarInfo.parseNixSha256(h) catch return false
    else if (is_uncompressed)
        NarInfo.parseNixSha256(info.nar_hash) catch return false
    else
        return false;

    var buf: [16 << 10]u8 = undefined;
    var reader = file.reader(io, &buf);
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});

    while (true) {
        const slice = reader.interface.peekGreedy(
            1,
        ) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        hasher.update(slice);
        reader.interface.toss(slice.len);
    }

    var actual: [32]u8 = undefined;
    hasher.final(&actual);
    return std.mem.eql(u8, &actual, &expected);
}

pub fn downloadNar(gpa: std.mem.Allocator, io: std.Io, client: *std.http.Client, info: NarInfo, force: bool) !void {
    try NarInfo.validateStorePath(info.store_path);
    try NarInfo.validateNarUrl(info.url);
    if (info.file_size > max_nar_file_size)
        return error.DownloadTooLarge;

    const pkg_id = std.fs.path.basename(info.store_path);
    const locks_dir = try std.Io.Dir.cwd().createDirPathOpen(io, download_locks_dir, .{});
    defer locks_dir.close(io);
    const dl_lock = try locks_dir.createFile(io, pkg_id[0..32], .{
        .lock = .exclusive,
        .lock_nonblocking = false,
        .truncate = false,
    });
    defer dl_lock.close(io);

    const nar_dir = try std.Io.Dir.cwd().openDir(io, paths.weft_nix_nar, .{});
    defer nar_dir.close(io);

    const url = try gpa.print("https://cache.nixos.org/{s}", .{info.url});
    defer gpa.free(url);
    const nar_name = std.fs.path.basename(info.url);

    if (!force)
        if (nar_dir.openFile(io, nar_name, .{ .mode = .read_only })) |cached_file| {
            defer cached_file.close(io);
            if (try verifyNarFile(io, cached_file, info))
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
    const size_str = sizes.formatBytes(&size_buf, info.file_size) catch "...";
    const initial_size = (try part_file.stat(io)).size;
    if (info.file_size > 0 and initial_size > info.file_size) {
        log.warn("partial file {s} exceeds expected size ({d} > {d}), restarting...", .{
            part_name,
            initial_size,
            info.file_size,
        });
        try part_file.setLength(io, 0);
    } else if (initial_size > 0) {
        var off_buf: [32]u8 = undefined;
        log.warn("resuming {s} for {s} ({s} / {s})...", .{
            nar_name,
            pkg_id,
            sizes.formatBytes(&off_buf, initial_size) catch "...",
            size_str,
        });
    } else log.warn("downloading {s} for {s} ({s})...", .{ nar_name, pkg_id, size_str });

    const redirect_buf = try gpa.alloc(u8, 8 << 10);
    defer gpa.free(redirect_buf);
    const transfer_buf = try gpa.alloc(u8, 4 << 10);
    defer gpa.free(transfer_buf);

    const max_bytes = if (info.file_size > 0) info.file_size else max_nar_file_size;

    for (0..max_http_attempts) |attempt| {
        const offset = (try part_file.stat(io)).size;
        if (info.file_size == 0 or offset != info.file_size)
            downloadAttempt(
                io,
                client,
                url,
                part_file,
                offset,
                max_bytes,
                redirect_buf,
                transfer_buf,
            ) catch |err| {
                if (err == error.Canceled or attempt + 1 >= max_http_attempts)
                    return err;
                log.warn("download failed for {s} ({s}), retrying ({d}/{d})...", .{
                    nar_name,
                    @errorName(err),
                    attempt + 1,
                    max_http_attempts - 1,
                });
                try std.Io.sleep(io, .fromSeconds(5), .awake);
                continue;
            };

        if (try verifyNarFile(io, part_file, info)) {
            try nar_dir.rename(part_name, nar_dir, nar_name, io);
            return;
        }
        log.warn("verification failed for {s}, restarting download...", .{nar_name});
        try part_file.setLength(io, 0);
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
    const extra_headers: []const std.http.Header = if (initial_offset > 0) headers: {
        headers_buf[0] = .{
            .name = "Range",
            .value = try std.fmt.bufPrint(&range_buf, "bytes={d}-", .{initial_offset}),
        };
        break :headers &headers_buf;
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
        .ok => if (initial_offset > 0) {
            try part_file.setLength(io, 0);
            write_offset = 0;
        },
        .partial_content => if (initial_offset > 0) {
            const prefix = std.fmt.bufPrint(&range_buf, "bytes {d}-", .{initial_offset}) catch "";
            var it = resp.head.iterateHeaders();
            const valid = while (it.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "content-range"))
                    break std.mem.startsWith(u8, header.value, prefix);
            } else false;
            if (!valid) {
                try part_file.setLength(io, 0);
                return error.InvalidContentRange;
            }
        },
        .range_not_satisfiable => {
            try part_file.setLength(io, 0);
            return error.RangeNotSatisfiable;
        },
        .too_many_requests,
        .internal_server_error,
        .bad_gateway,
        .service_unavailable,
        .gateway_timeout,
        => return error.TransientHttpError,
        else => return error.InvalidHttpResponse,
    }

    const http_reader = resp.reader(transfer_buf);
    var buf: [16 << 10]u8 = undefined;
    var writer = part_file.writer(io, &buf);
    try writer.seekTo(write_offset);
    errdefer writer.interface.flush() catch {};

    var chunk: [16 << 10]u8 = undefined;
    while (true) {
        const n = try http_reader.readSliceShort(&chunk);
        if (n == 0)
            break;
        write_offset += n;
        if (write_offset > max_bytes) {
            writer.interface.flush() catch {};
            try part_file.setLength(io, 0);
            return error.DownloadTooLarge;
        }
        try writer.interface.writeAll(chunk[0..n]);
    }
    try writer.interface.flush();
}

fn verifyAndUnpack(
    gpa: std.mem.Allocator,
    io: std.Io,
    tmp_path: []const u8,
    inner: *std.Io.Reader,
    info: NarInfo,
    expected_nar_hash: [32]u8,
) !void {
    var hash_buf: [16 << 10]u8 = undefined;
    var hashing: HashingReader = .init(inner, info.nar_size, &hash_buf);

    NarUnpacker.unpack(
        gpa,
        io,
        tmp_path,
        &hashing.interface,
    ) catch |err|
        return if (hashing.overflow)
            error.NarSizeMismatch
        else
            err;

    var tail_buf: [1]u8 = undefined;
    if (hashing.overflow or
        hashing.interface.bufferedLen() != 0 or
        (try hashing.inner.readSliceShort(&tail_buf)) > 0 or
        hashing.bytes_read != info.nar_size)
        return error.NarSizeMismatch;

    var actual: [32]u8 = undefined;
    hashing.hasher.final(&actual);
    if (!std.mem.eql(u8, &actual, &expected_nar_hash))
        return error.NarHashMismatch;
}

pub fn installNar(gpa: std.mem.Allocator, io: std.Io, info: NarInfo, keep_nar: bool) !void {
    try NarInfo.validateStorePath(info.store_path);
    try NarInfo.validateNarUrl(info.url);
    if (info.nar_size == 0)
        return error.NarSizeMismatch;
    const expected_nar_hash = try NarInfo.parseNixSha256(info.nar_hash);

    const nar_name = std.fs.path.basename(info.url);
    const pkg_id = std.fs.path.basename(info.store_path);
    const pkg_store_path = try std.fs.path.join(gpa, &.{ paths.weft_nix_store, pkg_id });
    defer gpa.free(pkg_store_path);

    const lock = try std.Io.Dir.cwd().createFile(io, install_lock_path, .{
        .lock = .exclusive,
        .lock_nonblocking = false,
    });
    defer lock.close(io);

    const nar_dir = try std.Io.Dir.cwd().openDir(io, paths.weft_nix_nar, .{});
    defer nar_dir.close(io);

    if (std.Io.Dir.cwd().access(io, pkg_store_path, .{})) |_| {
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
    const tmp_path = try gpa.print("{s}.tmp-{s}", .{ pkg_store_path, &std.fmt.bytesToHex(rand_bytes, .lower) });
    defer gpa.free(tmp_path);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_path) catch {};

    if (std.mem.eql(u8, info.compression, "zstd")) {
        const zstd_buf = try gpa.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
        defer gpa.free(zstd_buf);
        var decompress: std.compress.zstd.Decompress = .init(&file_reader.interface, zstd_buf, .{});
        try verifyAndUnpack(gpa, io, tmp_path, &decompress.reader, info, expected_nar_hash);
    } else if (std.mem.eql(u8, info.compression, "xz")) {
        const xz_buf = try gpa.alloc(u8, 8 << 20);
        defer gpa.free(xz_buf);
        var decompress: std.compress.xz.Decompress = try .init(&file_reader.interface, gpa, xz_buf);
        defer decompress.deinit();
        try verifyAndUnpack(gpa, io, tmp_path, &decompress.reader, info, expected_nar_hash);
    } else if (std.mem.eql(u8, info.compression, "none") or info.compression.len == 0)
        try verifyAndUnpack(gpa, io, tmp_path, &file_reader.interface, info, expected_nar_hash)
    else {
        log.err("unsupported compression '{s}' for {s}", .{ info.compression, pkg_id });
        return error.UnsupportedCompression;
    }

    try std.Io.Dir.renameAbsolute(tmp_path, pkg_store_path, io);
    if (!keep_nar)
        _ = try errs.ignore(nar_dir.deleteFile(io, nar_name), error{FileNotFound});
    log.debug("installed {s}", .{pkg_id});
}
