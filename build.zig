const std = @import("std");

/// Libraries the browser and WayStep's toolkit link (pkg-config).
const system_libs = [_][]const u8{
    // WPE WebKit's 2.0 API; pulls in wpe-platform-2.0, GLib and libsoup.
    "wpe-webkit-2.0",
    "wayland-client",
    "xkbcommon",
    "freetype2",
    "fontconfig",
    "libpng",
    "libjpeg",
    "libdrm",
    // WayStep's image decoders (src/render/raster/codec.c).
    "libtiff-4",
    "libwebp",
    "librsvg-2.0",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const waystep = b.dependency("waystep", .{ .target = target, .optimize = optimize });

    // Client protocol headers and glue code.
    const protocols_dir = b.run(&.{ "pkg-config", "--variable=pkgdatadir", "wayland-protocols" });
    const wp = std.mem.trimEnd(u8, protocols_dir, "\n");
    const proto_dir = b.addWriteFiles();
    const protocols = [_]struct { []const u8, []const u8 }{
        .{ "stable/xdg-shell/xdg-shell.xml", "xdg-shell" },
        .{ "unstable/xdg-decoration/xdg-decoration-unstable-v1.xml", "xdg-decoration-unstable-v1" },
        .{ "stable/viewporter/viewporter.xml", "viewporter" },
        .{ "staging/fractional-scale/fractional-scale-v1.xml", "fractional-scale-v1" },
        .{ "staging/cursor-shape/cursor-shape-v1.xml", "cursor-shape-v1" },
        .{ "staging/xdg-activation/xdg-activation-v1.xml", "xdg-activation-v1" },
        // cursor-shape's glue code refers to the tablet tool interface.
        .{ "stable/tablet/tablet-v2.xml", "tablet-v2" },
        // Pages rendered on the GPU go to the compositor as dmabufs.
        .{ "stable/linux-dmabuf/linux-dmabuf-v1.xml", "linux-dmabuf-v1" },
    };
    var glue: [protocols.len]std.Build.LazyPath = undefined;
    for (protocols, 0..) |p, i| {
        const xml: std.Build.LazyPath = .{ .cwd_relative = b.pathJoin(&.{ wp, p[0] }) };
        const header = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
        header.addFileArg(xml);
        const h = b.fmt("{s}-client-protocol.h", .{p[1]});
        _ = proto_dir.addCopyFile(header.addOutputFileArg(h), h);
        const code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
        code.addFileArg(xml);
        glue[i] = code.addOutputFileArg(b.fmt("{s}-protocol.c", .{p[1]}));
    }

    // One "c" module for the browser and the toolkit, so both see the
    // same C types.
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    tc.addIncludePath(proto_dir.getDirectory());
    tc.addIncludePath(waystep.path("src"));
    tc.addIncludePath(b.path("src"));
    for (system_libs) |lib| tc.linkSystemLibrary(lib, .{});
    const c_mod = tc.createModule();

    const opts = b.addOptions();
    // WayStep's toolkit reads this; the browser never checks for leaks.
    opts.addOption(bool, "leak_check", false);
    const build_options_mod = opts.createModule();

    const toolkit = b.createModule(.{
        .root_source_file = waystep.path("src/toolkit.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = c_mod },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });
    for (system_libs) |lib| toolkit.linkSystemLibrary(lib, .{});
    toolkit.addCSourceFile(.{ .file = waystep.path("src/render/raster/codec.c") });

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
    for (glue) |g| mod.addCSourceFile(.{ .file = g });
    // WebKit's platform classes (GObject subclasses).
    mod.addCSourceFile(.{ .file = b.path("src/wpe_platform.c"), .flags = &.{ "-Wall", "-Wextra" } });
    const exe = b.addExecutable(.{ .name = "waystep-browser", .root_module = mod });
    b.installArtifact(exe);
    // The desktop file, so menus list the browser and it can be made the
    // default for web pages.
    const datadir = b.option([]const u8, "datadir", "Data directory, relative to the prefix (default: share)") orelse "share";
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("data/waystep-browser.desktop"), .{ .custom = datadir }, "applications/waystep-browser.desktop").step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    b.step("run", "Run the browser").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
