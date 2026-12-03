const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zigai = b.dependency("zigai", .{ .target = target, .optimize = optimize });

    // GTK 4 bindings, generated from the system headers at build time.
    const gtk = b.addTranslateC(.{
        .root_source_file = b.path("src/gtk.h"),
        .target = target,
        .optimize = optimize,
    });
    gtk.linkSystemLibrary("gtk4", .{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zigai", .module = zigai.module("zigai") },
            .{ .name = "gtk", .module = gtk.createModule() },
        },
    });
    mod.linkSystemLibrary("gtk4", .{});

    const exe = b.addExecutable(.{ .name = "halo", .root_module = mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run Halo").dependOn(&run.step);
}
