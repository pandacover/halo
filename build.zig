const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const capy = b.dependency("capy", .{ .target = target, .optimize = optimize });
    const zigai = b.dependency("zigai", .{ .target = target, .optimize = optimize });

    const exe = b.addExecutable(.{
        .name = "halo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "capy", .module = capy.module("capy") },
                .{ .name = "zigai", .module = zigai.module("zigai") },
            },
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run Halo").dependOn(&run.step);
}
