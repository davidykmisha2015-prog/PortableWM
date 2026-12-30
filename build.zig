const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const leak_check = b.option(bool, "leak-check", "Use Zig DebugAllocator and report leaks on exit") orelse false;

    const build_opts = b.addOptions();
    build_opts.addOption(bool, "leak_check", leak_check);

    // Generate protocol headers required by wlroots-0.20
    const xdg_scanner = b.addSystemCommand(&.{
        "wayland-scanner",
        "server-header",
        "/usr/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml",
    });
    const xdg_shell_h = xdg_scanner.addOutputFileArg("xdg-shell-protocol.h");

    const cursor_shape_scanner = b.addSystemCommand(&.{
        "wayland-scanner",
        "enum-header",
        "/usr/share/wayland-protocols/staging/cursor-shape/cursor-shape-v1.xml",
    });
    const cursor_shape_h = cursor_shape_scanner.addOutputFileArg("cursor-shape-v1-enum.h");

    const ext_ws_scanner = b.addSystemCommand(&.{
        "wayland-scanner",
        "enum-header",
        "/usr/share/wayland-protocols/staging/ext-workspace/ext-workspace-v1.xml",
    });
    const ext_ws_h = ext_ws_scanner.addOutputFileArg("ext-workspace-v1-enum.h");

    const tearing_scanner = b.addSystemCommand(&.{
        "wayland-scanner",
        "enum-header",
        "/usr/share/wayland-protocols/staging/tearing-control/tearing-control-v1.xml",
    });
    const tearing_h = tearing_scanner.addOutputFileArg("tearing-control-v1-enum.h");

    const ptr_constraints_scanner = b.addSystemCommand(&.{
        "wayland-scanner",
        "enum-header",
        "/usr/share/wayland-protocols/unstable/pointer-constraints/pointer-constraints-unstable-v1.xml",
    });
    const ptr_constraints_h = ptr_constraints_scanner.addOutputFileArg("pointer-constraints-unstable-v1-enum.h");

    const proto_headers = b.addWriteFiles();
    _ = proto_headers.addCopyFile(xdg_shell_h, "xdg-shell-protocol.h");
    _ = proto_headers.addCopyFile(cursor_shape_h, "wayland-protocols/cursor-shape-v1-enum.h");
    _ = proto_headers.addCopyFile(ext_ws_h, "wayland-protocols/ext-workspace-v1-enum.h");
    _ = proto_headers.addCopyFile(tearing_h, "wayland-protocols/tearing-control-v1-enum.h");
    _ = proto_headers.addCopyFile(ptr_constraints_h, "wayland-protocols/pointer-constraints-unstable-v1-enum.h");

    // Translate C headers into a Zig module (replaces @cImport in Zig 0.17)
    const c_headers = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_headers.defineCMacro("WLR_USE_UNSTABLE", null);
    c_headers.addIncludePath(b.path("src"));
    c_headers.addIncludePath(proto_headers.getDirectory());
    c_headers.addSystemIncludePath(.{ .cwd_relative = "/usr/include/scenefx-0.5" });
    c_headers.addSystemIncludePath(.{ .cwd_relative = "/usr/include/wlroots-0.20" });
    c_headers.addSystemIncludePath(.{ .cwd_relative = "/usr/include/pixman-1" });
    c_headers.addSystemIncludePath(.{ .cwd_relative = "/usr/include/libdrm" });

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = c_headers.createModule() },
            .{ .name = "build_options", .module = build_opts.createModule() },
        },
    });
    root_mod.addCSourceFile(.{
        .file = b.path("src/wallpaper.c"),
        .flags = &.{"-O2"},
    });
    root_mod.addCSourceFile(.{
        .file = b.path("src/lock.c"),
        .flags = &.{"-O2"},
    });
    root_mod.addCSourceFile(.{
        .file = b.path("src/dmabuf_sync.c"),
        .flags = &.{"-O2"},
    });
    root_mod.addCSourceFile(.{
        .file = b.path("src/canvas_shader.c"),
        .flags = &.{
            "-O2",
            "-DWLR_USE_UNSTABLE",
            "-I/usr/include/scenefx-0.5",
            "-I/usr/include/wlroots-0.20",
            "-I/usr/include/pixman-1",
            "-I/usr/include/libdrm",
        },
    });
    root_mod.linkSystemLibrary("GLESv2", .{});
    root_mod.linkSystemLibrary("xcb", .{});
    root_mod.linkSystemLibrary("scenefx-0.5", .{});
    root_mod.linkSystemLibrary("wlroots-0.20", .{});
    root_mod.linkSystemLibrary("wayland-server", .{});
    root_mod.linkSystemLibrary("xkbcommon", .{});
    root_mod.linkSystemLibrary("pixman-1", .{});
    root_mod.linkSystemLibrary("libpng", .{});
    root_mod.linkSystemLibrary("libjpeg", .{});
    root_mod.linkSystemLibrary("libwebp", .{});
    root_mod.linkSystemLibrary("pam", .{});

    const exe = b.addExecutable(.{
        .name = "portablewm",
        .root_module = root_mod,
    });

    b.installArtifact(exe);

    // Also copy the built binary into ./bin/portablewm so ./run.sh picks it up directly
    const update_bin = b.addUpdateSourceFiles();
    update_bin.addCopyFileToSource(exe.getEmittedBin(), "bin/portablewm");
    b.getInstallStep().dependOn(&update_bin.step);
}
