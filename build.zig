const std = @import("std");
const wstk_build = @import("wstk");

/// Libraries the browser links (pkg-config) beyond wstk's.
const system_libs = [_][]const u8{
    // WPE WebKit's 2.0 API; pulls in wpe-platform-2.0, GLib and libsoup.
    "wpe-webkit-2.0",
    "libdrm",
    // To check for the audio sink WebKit's media needs.
    "gstreamer-1.0",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const wstk = b.dependency("wstk", .{ .target = target, .optimize = optimize, .svg = true });

    // One "c" module for the browser and the toolkit, so both see the
    // same C types.
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    wstk_build.addIncludes(wstk, tc);
    tc.addIncludePath(b.path("src"));
    for (system_libs) |lib| tc.linkSystemLibrary(lib, .{});
    const c_mod = tc.createModule();

    const toolkit = wstk.module("wstk");
    toolkit.addImport("c", c_mod);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = c_mod },
            .{ .name = "toolkit", .module = toolkit },
        },
    });
    for (system_libs) |lib| mod.linkSystemLibrary(lib, .{});
    // WebKit's platform classes (GObject subclasses).
    mod.addCSourceFile(.{ .file = b.path("src/wpe_platform.c"), .flags = &.{ "-Wall", "-Wextra" } });
    const exe = b.addExecutable(.{ .name = "waystep-browser", .root_module = mod });
    b.installArtifact(exe);
    // The web process extension (src/web_extension.c), where the browser
    // looks for it: lib/waystep-browser/web-extensions beside bin.
    const ext_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    ext_mod.addCSourceFile(.{ .file = b.path("src/web_extension.c"), .flags = &.{ "-Wall", "-Wextra" } });
    ext_mod.linkSystemLibrary("wpe-web-process-extension-2.0", .{});
    const ext = b.addLibrary(.{ .name = "waystep-web-extension", .linkage = .dynamic, .root_module = ext_mod });
    b.getInstallStep().dependOn(&b.addInstallArtifact(ext, .{ .dest_dir = .{ .override = .{ .custom = "lib/waystep-browser/web-extensions" } } }).step);
    // The desktop file, so menus list the browser and it can be made the
    // default for web pages.
    const datadir = b.option([]const u8, "datadir", "Data directory, relative to the prefix (default: share)") orelse "share";
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("data/waystep-browser.desktop"), .{ .custom = datadir }, "applications/waystep-browser.desktop").step);
    b.getInstallStep().dependOn(&b.addInstallDirectory(.{ .source_dir = b.path("data/icons"), .install_dir = .{ .custom = datadir }, .install_subdir = "icons" }).step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    b.step("run", "Run the browser").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
