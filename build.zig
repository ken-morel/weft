const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{
            .cpu_model = .baseline,
        },
    });
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug symbols from the binary");
    const llvm = b.option(bool, "llvm", "Use llvm to build") orelse false;

    const git_commit: []const u8 = commit: {
        const jj_res = b.runFallible(&.{
            "jj",  "--no-pager",
            "log", "-r",
            "@",   "--no-graph",
            "-T",  "if(empty, parents.map(|p| p.commit_id().short(8)).join(\",\"), commit_id.short(8) ++ \"*\")",
        }, .{});
        if (jj_res == .success) {
            const trimmed = std.mem.trim(u8, jj_res.success, " \t\r\n");
            if (trimmed.len > 0)
                break :commit trimmed;
        }
        const git_res = b.runFallible(&.{ "git", "rev-parse", "--short=8", "HEAD" }, .{});
        if (git_res == .success) {
            const trimmed = std.mem.trim(u8, git_res.success, " \t\r\n");
            if (trimmed.len > 0)
                break :commit trimmed;
        }
        break :commit "unknown";
    };

    const now_sec: u64 = @intCast(@max(0, std.Io.Clock.now(.real, b.graph.io).toSeconds()));
    const es: std.time.epoch.EpochSeconds = .{ .secs = now_sec };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    const build_time = b.fmt("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} UTC", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
    });

    const options = b.addOptions();
    options.addOption([]const u8, "version_str", @import("build.zig.zon").version);
    options.addOption([]const u8, "git_commit", git_commit);
    options.addOption([]const u8, "build_time", build_time);
    options.addOption([]const u8, "app_id", "cm.engon.weft");

    const build_fast_but_big = optimize == .debug and !llvm;

    const argz = b.addModule("argz", .{
        .root_source_file = b.path("util/argz.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{},
    });

    const CGroup2 = b.addModule("CGroup2", .{
        .root_source_file = b.path("util/CGroup2.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{},
    });

    const compermit = b.addModule("compermit", .{
        .root_source_file = b.path("util/compermit.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{},
    });

    const crockford32 = b.addModule("crockford32", .{
        .root_source_file = b.path("util/crockford32.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{},
    });

    const EventFd = b.addModule("EventFd", .{
        .root_source_file = b.path("util/EventFd.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{},
    });

    const Glob = b.addModule("Glob", .{
        .root_source_file = b.path("util/Glob.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{},
    });

    const sizes = b.addModule("sizes", .{
        .root_source_file = b.path("util/sizes.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{},
    });

    const UUIDv7 = b.addModule("UUIDv7", .{
        .root_source_file = b.path("util/UUIDv7.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{},
    });
    _ = UUIDv7;

    const Walker = b.addModule("Walker", .{
        .root_source_file = b.path("util/Walker.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "Glob", .module = Glob },
        },
    });

    const Warp = b.addModule("Warp", .{
        .root_source_file = b.path("util/Warp.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{},
    });

    const wgraph = b.addModule("wgraph", .{
        .root_source_file = b.path("util/wgraph.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "sizes", .module = sizes },
        },
    });

    const zoto = b.addModule("zoto", .{
        .root_source_file = b.path("util/zoto.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{},
    });

    const zoton = b.addModule("zoton", .{
        .root_source_file = b.path("util/zoton.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zoto", .module = zoto },
        },
    });

    const errs = b.addModule("errs", .{
        .root_source_file = b.path("util/errs.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{},
    });

    const race = b.addModule("race", .{
        .root_source_file = b.path("util/race.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });

    const weft = b.addModule("weft", .{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "build", .module = options.createModule() },
            .{ .name = "argz", .module = argz },
            .{ .name = "CGroup2", .module = CGroup2 },
            .{ .name = "compermit", .module = compermit },
            .{ .name = "crockford32", .module = crockford32 },
            .{ .name = "errs", .module = errs },
            .{ .name = "EventFd", .module = EventFd },
            .{ .name = "Glob", .module = Glob },
            .{ .name = "sizes", .module = sizes },
            .{ .name = "Walker", .module = Walker },
            .{ .name = "Warp", .module = Warp },
            .{ .name = "wgraph", .module = wgraph },
            .{ .name = "zoto", .module = zoto },
            .{ .name = "zoton", .module = zoton },
            .{ .name = "race", .module = race },
        },
    });

    const exe = b.addExecutable(.{
        .name = "weft",
        .use_lld = !build_fast_but_big,
        .use_llvm = !build_fast_but_big,
        .linkage = .static,
        .root_module = weft,
    });

    b.installArtifact(exe);
}
