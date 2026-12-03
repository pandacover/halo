//! Trimmed build for Halo: Linux (GTK 4) only, no zigimg.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // GTK bindings are generated from the system headers at build time.
    const gtk_c = b.addTranslateC(.{
        .root_source_file = b.path("src/backends/gtk/gtk.h"),
        .target = target,
        .optimize = optimize,
    });
    gtk_c.linkSystemLibrary("gtk4", .{});

    const module = b.addModule("capy", .{
        .root_source_file = b.path("src/capy.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "gtk_c", .module = gtk_c.createModule() }},
    });
    module.linkSystemLibrary("gtk4", .{});
}
