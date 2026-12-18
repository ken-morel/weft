const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});

    const optimize = b.standardOptimizeOption(.{});

    const weft = b.dependency("weft", .{
        .target = target,
        .optimize = optimize,
    });

    const plugin = b.addModule("port", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "weft", .module = weft.module("weft") },
        },
    });

    const exe = b.addExecutable(.{
        .name = "port",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),

            .target = target,
            .optimize = optimize,

            .imports = &.{
                .{ .name = "port", .module = plugin },
                .{ .name = "weft", .module = weft.module("weft") },
            },
        }),
    });

    b.installArtifact(exe);

    const mod_tests = b.addTest(.{
        .root_module = plugin,
    });

    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
}
