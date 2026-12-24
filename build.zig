const std = @import("std");
const wstk_build = @import("wstk");

/// Libraries the viewer links (pkg-config) beyond wstk's: gdk-pixbuf
/// reads the formats wstk does not (GIF, BMP, ICO, TGA, JPEG XL and the
/// rest of its loaders) and writes edited pictures; libdbus asks the
/// desktop portal for a file to open.
const system_libs = [_][]const u8{
    "gdk-pixbuf-2.0",
    "dbus-1",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const wstk = b.dependency("wstk", .{ .target = target, .optimize = optimize, .jpeg = true, .tiff = true, .webp = true, .svg = true });
    const datadir = b.option([]const u8, "datadir", "Data directory, relative to the prefix (default: share)") orelse "share";

    // One "c" module for the viewer and the toolkit, so both see the same
    // C types.
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    wstk_build.addIncludes(wstk, tc);
    tc.addIncludePath(b.path("src"));
    for (system_libs) |lib| tc.linkSystemLibrary(lib, .{});
    const c_mod = tc.createModule();

    const opts = b.addOptions();
    opts.addOption([]const u8, "version", zon.version);
    const build_options_mod = opts.createModule();

    const toolkit = wstk.module("wstk");
    toolkit.addImport("c", c_mod);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = c_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "toolkit", .module = toolkit },
        },
    });
    for (system_libs) |lib| mod.linkSystemLibrary(lib, .{});
    mod.addCSourceFile(.{ .file = b.path("src/pixbuf.c") });
    const exe = b.addExecutable(.{ .name = "waystep-image-viewer", .root_module = mod });
    b.installArtifact(exe);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("data/waystep-image-viewer.desktop"), .{ .custom = datadir }, "applications/waystep-image-viewer.desktop").step);
    b.getInstallStep().dependOn(&b.addInstallDirectory(.{ .source_dir = b.path("data/icons"), .install_dir = .{ .custom = datadir }, .install_subdir = "icons" }).step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    b.step("run", "Run the image viewer").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}

const zon = @import("build.zig.zon");
