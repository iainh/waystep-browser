const std = @import("std");

/// Libraries the browser links (pkg-config).
const system_libs = [_][]const u8{
    // WPE WebKit's 2.0 API; pulls in wpe-platform-2.0, GLib and libsoup.
    "wpe-webkit-2.0",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    for (system_libs) |lib| tc.linkSystemLibrary(lib, .{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = tc.createModule() }},
    });
    for (system_libs) |lib| mod.linkSystemLibrary(lib, .{});
    const exe = b.addExecutable(.{ .name = "waystep-browser", .root_module = mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    b.step("run", "Run the browser").dependOn(&run_cmd.step);
}
