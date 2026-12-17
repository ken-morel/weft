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

    const options = b.addOptions();
    options.addOption([]const u8, "version_str", @import("build.zig.zon").version);
    options.addOption([]const u8, "app_id", "cm.engon.weft");

    const build_fast_but_big = optimize == .debug and !llvm;

    const root = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "build", .module = options.createModule() },
        },
    });

    const weft = b.addExecutable(.{
        .name = "weft",
        .use_lld = !build_fast_but_big,
        .use_llvm = !build_fast_but_big,
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{
                .{ .name = "build", .module = options.createModule() },
            },
        }),
    });

    const port = b.addExecutable(.{
        .name = "port",
        .use_lld = !build_fast_but_big,
        .use_llvm = !build_fast_but_big,
        .linkage = .static,
        .root_module = b.addModule("port", .{
            .root_source_file = b.path("plugin/port/main.zig"),
            .optimize = optimize,
            .target = target,
            .imports = &.{
                .{ .name = "weft", .module = root },
            },
        }),
    });

    b.installArtifact(weft);
    b.installArtifact(port);
}
