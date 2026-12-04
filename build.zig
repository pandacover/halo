const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    switch (target.result.os.tag) {
        .windows, .macos => {},
        else => std.debug.panic("Halo supports Windows and macOS only for now", .{}),
    }

    const windows_renderer = b.option(
        enum { vulkan, dx11 },
        "windows-renderer",
        "Windows renderer: vulkan (default) or dx11",
    ) orelse .vulkan;

    const gooey = b.dependency("gooey", .{
        .target = target,
        .optimize = optimize,
        .@"windows-renderer" = @tagName(windows_renderer),
    });
    const zigai = b.dependency("zigai", .{ .target = target, .optimize = optimize });

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gooey", .module = gooey.module("gooey") },
            .{ .name = "gooey-components", .module = gooey.module("gooey-components") },
            .{ .name = "zigai", .module = zigai.module("zigai") },
        },
    });

    const exe = b.addExecutable(.{ .name = "halo", .root_module = root_module });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run Halo").dependOn(&run.step);

    // A small tool that checks the HTTP client can reach OpenAI.
    const netcheck = b.addExecutable(.{ .name = "halo-netcheck", .root_module = b.createModule(.{
        .root_source_file = b.path("src/netcheck.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigai", .module = zigai.module("zigai") }},
    }) });
    const run_netcheck = b.addRunArtifact(netcheck);
    b.step("netcheck", "Check that Halo can reach OpenAI").dependOn(&run_netcheck.step);
}
