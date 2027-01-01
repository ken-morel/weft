const std = @import("std");
const builtin = @import("builtin");

const sizes = @import("sizes");

const domain = @import("../domain/domain.zig");
const paths = @import("../domain/paths.zig");
const proto = @import("../domain/proto.zig");
const Scope = @import("../domain/Scope.zig");
const Task = @import("../domain/Task.zig");
const Workspace = @import("../domain/Workspace.zig");
const plugin = @import("../plugin.zig");

const log = std.log.scoped(.plugin_cache);

pub const name = "builtin.cache";

pub const Argz = union(enum) {
    pub const doc = "Shared ID-mapped and per-workspace compilation and package download caches";
    pub const doc_run = "Run the plugin process over stdin/stdout (invoked by the daemon)";
    pub const doc_install = "Install the plugin launcher under /var/lib/weft/plugin/ (requires root)";
    pub const doc_stats = "Show file count and disk usage for each cache pool and bucket";
    pub const doc_clear = "Delete all caches or a specific pool/bucket";

    run: struct {
        pub const doc = doc_run;
    },
    install: struct {
        pub const doc = doc_install;
    },
    stats: struct {
        pub const doc = doc_stats;
    },
    clear: struct {
        pub const doc = doc_clear;
        pub const doc_target = "Optional pool or pool/bucket to clear (e.g. 'shared' or 'shared/cargo')";

        target: ?[]const u8 = null,
    },
};

pub const Config = struct {
    ports: u16 = 4,
    queue_size: u8 = 2,
    allow: []const []const u8 = &.{"*"},

    pub fn dupe(self: *const @This(), gpa: std.mem.Allocator) !@This() {
        const allow = try gpa.alloc([]const u8, self.allow.len);
        var filled: usize = 0;
        errdefer {
            for (allow[0..filled]) |a|
                gpa.free(a);
            gpa.free(allow);
        }
        for (self.allow, 0..) |a, i| {
            allow[i] = try gpa.dupe(u8, a);
            filled = i + 1;
        }

        return .{
            .ports = self.ports,
            .queue_size = self.queue_size,
            .allow = allow,
        };
    }

    pub fn free(self: *@This(), gpa: std.mem.Allocator) void {
        for (self.allow) |a|
            gpa.free(a);
        gpa.free(self.allow);
        self.* = undefined;
    }
};

const state_dir_path = std.fmt.comptimePrint(paths.plugin_state, .{name});

const Preset = struct {
    fn selectPkg(comptime opts: struct {
        x86_64_linux: []const []const u8,
        aarch64_linux: []const []const u8,
        aarch64_darwin: []const []const u8,
    }) []const []const u8 {
        const arch = builtin.target.cpu.arch;
        const os = builtin.target.os.tag;
        return if (arch == .aarch64 and os == .linux)
            opts.aarch64_linux
        else if (arch == .aarch64 and os == .macos)
            opts.aarch64_darwin
        else if (arch == .x86_64 and os == .linux)
            opts.x86_64_linux
        else
            null;
    }
    key: []const u8,
    mount_target: []const u8,
    vars: []const struct { []const u8, []const u8 } = &.{},
    paths: []const []const u8 = &.{},
    pkgs: ?[]const []const u8 = &.{},
};

const presets = [_]Preset{
    .{
        .key = "cargo",
        .mount_target = "cache/cargo",
        .vars = &.{.{ "CARGO_HOME", "/cache/cargo" }},
        .paths = &.{"/cache/cargo/bin"},
    },
    .{
        .key = "sccache",
        .mount_target = "cache/sccache",
        .vars = &.{
            .{ "RUSTC_WRAPPER", "sccache" },
            .{ "SCCACHE_DIR", "/cache/sccache" },
            .{ "SCCACHE_IDLE_TIMEOUT", "0" },
        },
        .pkgs = Preset.selectPkg(.{
            .x86_64_linux = &.{"qphsbpif7qkasx30jp7bppvwpnqf44hy-sccache-0.18.0"},
            .aarch64_linux = &.{"dwdwi3n9166sicq93568277nfnckbvxn-sccache-0.18.0"},
            .aarch64_darwin = &.{"6arpfyaz91y62wxqm9xa69h0p93ysdby-sccache-0.18.0"},
        }),
    },
    .{
        .key = "rustup",
        .mount_target = "cache/rustup",
        .vars = &.{.{ "RUSTUP_HOME", "/cache/rustup" }},
    },
    .{
        .key = "bun",
        .mount_target = "cache/bun",
        .vars = &.{.{ "BUN_INSTALL_CACHE_DIR", "/cache/bun" }},
    },
    .{
        .key = "npm",
        .mount_target = "cache/npm",
        .vars = &.{.{ "NPM_CONFIG_CACHE", "/cache/npm" }},
    },
    .{
        .key = "pub",
        .mount_target = "cache/pub",
        .vars = &.{.{ "PUB_CACHE", "/cache/pub" }},
    },
    .{
        .key = "gradle",
        .mount_target = "cache/gradle",
        .vars = &.{.{ "GRADLE_USER_HOME", "/cache/gradle" }},
    },
    .{
        .key = "android",
        .mount_target = "cache/android",
        .vars = &.{
            .{ "ANDROID_HOME", "/cache/android" },
            .{ "ANDROID_SDK_ROOT", "/cache/android" },
            .{ "ANDROID_USER_HOME", "/cache/android/.android" },
        },
        .paths = &.{
            "/cache/android/cmdline-tools/latest/bin",
            "/cache/android/platform-tools",
        },
    },
    .{
        .key = "zig",
        .mount_target = "cache/zig",
        .vars = &.{.{ "ZIG_GLOBAL_CACHE_DIR", "/cache/zig" }},
    },
    .{
        .key = "go",
        .mount_target = "cache/go",
        .vars = &.{
            .{ "GOMODCACHE", "/cache/go/mod" },
            .{ "GOCACHE", "/cache/go/build" },
        },
    },
    .{
        .key = "uv",
        .mount_target = "cache/uv",
        .vars = &.{.{ "UV_CACHE_DIR", "/cache/uv" }},
    },
    .{
        .key = "pip",
        .mount_target = "cache/pip",
        .vars = &.{.{ "PIP_CACHE_DIR", "/cache/pip" }},
    },
};

gpa: std.mem.Allocator,
io: std.Io,
config_lock: std.Io.RwLock,
config: Config,

pub fn getManifest(self: *@This()) plugin.Manifest {
    self.config_lock.lockSharedUncancelable(self.io);
    defer self.config_lock.unlockShared(self.io);
    return .{
        .ports = self.config.ports,
        .queue_size = self.config.queue_size,
    };
}

pub fn init(gpa: std.mem.Allocator, io: std.Io, config: Config) !@This() {
    var owned_cfg = try config.dupe(gpa);
    errdefer owned_cfg.free(gpa);
    try std.Io.Dir.cwd().createDirPath(io, state_dir_path);
    return .{
        .gpa = gpa,
        .io = io,
        .config_lock = .init,
        .config = owned_cfg,
    };
}

pub fn deinit(self: *@This()) void {
    self.config.free(self.gpa);
    self.* = undefined;
}

pub fn reload(self: *@This(), _: *plugin.Context, config: Config) !proto.Rm(proto.plugin.reload.Res) {
    var owned_cfg = try config.dupe(self.gpa);
    errdefer owned_cfg.free(self.gpa);

    try self.config_lock.lock(self.io);
    defer self.config_lock.unlock(self.io);
    self.config.free(self.gpa);
    self.config = owned_cfg;
    return .{ .ok = .{} };
}

pub fn taskSpawn(_: *@This(), _: *plugin.Context, _: Task.Spec) !void {}

fn isWorkspaceAllowed(allow: []const []const u8, ws: []const u8) bool {
    return for (allow) |pat| {
        if (std.mem.eql(u8, pat, "*") or Workspace.patternMatches(ws, pat))
            break true;
    } else false;
}

fn ensureOwnedDir(io: std.Io, path: []const u8, owner_uid: u32) !void {
    const cwd: std.Io.Dir = .cwd();
    try cwd.createDirPath(io, path);
    const path_z = try std.posix.toPosixPath(path);
    if (std.os.linux.errno(std.os.linux.fchmodat(std.os.linux.AT.FDCWD, &path_z, 0o700)) != .SUCCESS)
        return error.ChmodFailed;
    try domain.chown(cwd, &path_z, owner_uid, owner_uid);
}

pub fn call(
    self: *@This(),
    ctx: *plugin.Context,
    req: proto.plugin.call.Req,
) !proto.Rm(proto.plugin.call.Res) {
    if (!domain.isValidName(req.task.workspace, true))
        return .{ .err = .take("InvalidArgument", try ctx.ara.print("invalid workspace name '{s}'", .{req.task.workspace})) };

    const cfg = cfg: {
        try self.config_lock.lockShared(self.io);
        defer self.config_lock.unlockShared(self.io);
        break :cfg try self.config.dupe(ctx.ara);
    };

    const items_spec, const pool = if (std.mem.indexOfScalar(u8, req.spec, '@')) |at|
        .{ req.spec[0..at], req.spec[at + 1 ..] }
    else
        .{ req.spec, "shared" };

    if (items_spec.len == 0)
        return .{ .err = .take("InvalidArgument", "expected at least one cache name (e.g. 'cargo,sccache' or 'dir:custom')") };
    if (!domain.isValidName(pool, false))
        return .{ .err = .take("InvalidArgument", try ctx.ara.print("invalid cache pool '{s}'", .{pool})) };

    const is_private = std.mem.eql(u8, pool, "private");
    if (!is_private and !isWorkspaceAllowed(cfg.allow, req.task.workspace))
        return .{ .err = .take("Unauthorized", try ctx.ara.print("workspace '{s}' is not allowed to use shared cache pool '{s}'", .{ req.task.workspace, pool })) };

    const owner_uid: u32 = if (is_private)
        try (Workspace{ .name = req.task.workspace }).uid(self.gpa, self.io)
    else
        0;

    const mount_mode: @FieldType(Scope.Mount, "1") = if (is_private) .read_write else .shared;

    var namespace: Scope.Namespace = .empty;
    var mounts: std.ArrayList(Scope.Mount) = .empty;
    var extra_paths: std.ArrayList([]const u8) = .empty;

    var iter = std.mem.splitScalar(u8, items_spec, ',');
    while (iter.next()) |raw_item| {
        const custom_name = std.mem.cutPrefix(u8, raw_item, "dir:");
        const bucket = custom_name orelse raw_item;
        if (!domain.isValidName(bucket, false))
            return .{ .err = .take("InvalidArgument", try ctx.ara.print("invalid cache name '{s}'", .{raw_item})) };

        const host_dir = if (is_private)
            try ctx.ara.print("{s}private/{s}/{s}", .{ state_dir_path, req.task.workspace, bucket })
        else
            try ctx.ara.print("{s}{s}/{s}", .{ state_dir_path, pool, bucket });
        try ensureOwnedDir(self.io, host_dir, owner_uid);

        if (custom_name) |cname| {
            const target = try ctx.ara.print("cache/{s}", .{cname});
            try mounts.append(ctx.ara, .{ target, mount_mode, host_dir });
            try namespace.vars.set(ctx.ara, "CACHE_DIR", try ctx.ara.print("/{s}", .{target}));
            continue;
        }

        const preset = for (presets) |p| {
            if (std.mem.eql(u8, p.key, raw_item))
                break p;
        } else return .{ .err = .take("InvalidArgument", try ctx.ara.print("unknown cache preset '{s}'", .{raw_item})) };

        try mounts.append(ctx.ara, .{ preset.mount_target, mount_mode, host_dir });
        for (preset.vars) |kv|
            try namespace.vars.set(ctx.ara, kv.@"0", kv.@"1");
        if (std.mem.eql(u8, preset.key, "sccache"))
            try namespace.vars.set(ctx.ara, "SCCACHE_SERVER_UDS", try ctx.ara.print("/tmp/sccache-{f}.sock", .{req.task.deployment}));
        for (preset.paths) |p|
            try extra_paths.append(ctx.ara, p);

        namespace.pkgs = preset.pkgs orelse return .{ .err = .take(
            "UnsuportedPlatform",
            try ctx.ara.print(
                "Could not provide nix support sccache packages for platform {any}-{any}",
                .{ builtin.target.cpu.arch, builtin.target.os.tag },
            ),
        ) };
    }

    namespace.mounts = try mounts.toOwnedSlice(ctx.ara);
    namespace.paths = try extra_paths.toOwnedSlice(ctx.ara);
    return .{ .ok = .{ .namespace = namespace } };
}

fn dirUsage(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) !struct { files: u64, bytes: u64 } {
    var total_files: u64 = 0;
    var total_bytes: u64 = 0;
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err|
        if (err == error.FileNotFound)
            return .{ .files = 0, .bytes = 0 }
        else
            return err;
    defer dir.close(io);

    var walker = try dir.walk(gpa);
    defer walker.deinit(io);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file)
            continue;
        const st = entry.dir.statFile(io, entry.basename, .{}) catch |err|
            if (err == error.FileNotFound)
                continue
            else if (err == error.Canceled)
                return error.Canceled
            else
                continue;
        total_files += 1;
        total_bytes += st.size;
    }
    return .{ .files = total_files, .bytes = total_bytes };
}

pub fn handleCmd(gpa: std.mem.Allocator, io: std.Io, cmd: anytype) !void {
    var stdout: std.Io.File = .stdout();
    var write_buf: [4 << 10]u8 = undefined;
    var writer = stdout.writer(io, &write_buf);

    switch (@TypeOf(cmd)) {
        @FieldType(Argz, "stats") => {
            var size_buf: [32]u8 = undefined;
            var root = std.Io.Dir.cwd().openDir(io, state_dir_path, .{ .iterate = true }) catch |err|
                if (err == error.FileNotFound)
                    return
                else
                    return err;
            defer root.close(io);

            var pool_iter = root.iterate();
            while (try pool_iter.next(io)) |pool_entry| {
                if (pool_entry.kind != .directory)
                    continue;
                var pool_dir = root.openDir(io, pool_entry.name, .{ .iterate = true }) catch |err|
                    if (err == error.FileNotFound)
                        continue
                    else
                        return err;
                defer pool_dir.close(io);

                var bucket_iter = pool_dir.iterate();
                while (try bucket_iter.next(io)) |bucket_entry| {
                    if (bucket_entry.kind != .directory)
                        continue;
                    const bucket_path = try gpa.print("{s}{s}/{s}", .{ state_dir_path, pool_entry.name, bucket_entry.name });
                    defer gpa.free(bucket_path);
                    const usage = try dirUsage(gpa, io, bucket_path);
                    try writer.interface.print("{s}/{s}: {d} files, {s}\n", .{
                        pool_entry.name,
                        bucket_entry.name,
                        usage.files,
                        try sizes.formatBytes(&size_buf, usage.bytes),
                    });
                }
            }
            try writer.interface.flush();
        },
        @FieldType(Argz, "clear") => {
            const cwd: std.Io.Dir = .cwd();
            if (cmd.target) |target| {
                if (!domain.isSafeRelPath(target))
                    return error.InvalidPath;
                const full = try gpa.print("{s}{s}", .{ state_dir_path, target });
                defer gpa.free(full);
                try cwd.deleteTree(io, full);
                log.info("cleared cache '{s}'", .{target});
            } else {
                try cwd.deleteTree(io, state_dir_path);
                try cwd.createDirPath(io, state_dir_path);
                log.info("cleared all caches", .{});
            }
        },
        else => unreachable,
    }
}
