const std = @import("std");

fn parseWindowsVersion(version: []const u8) [4]u16 {
    const dash = std.mem.indexOfScalar(u8, version, '-') orelse version.len;
    var result = [4]u16{ 0, 0, 0, 0 };
    var core = std.mem.splitScalar(u8, version[0..dash], '.');
    for (0..3) |i| {
        const part = core.next() orelse @panic("VERSION must have three numeric components");
        result[i] = std.fmt.parseInt(u16, part, 10) catch @panic("invalid numeric VERSION component");
    }
    if (dash < version.len) {
        const prerelease = version[dash + 1 ..];
        const final_dot = std.mem.lastIndexOfScalar(u8, prerelease, '.');
        const revision_text = if (final_dot) |dot| prerelease[dot + 1 ..] else prerelease;
        result[3] = std.fmt.parseInt(u16, revision_text, 10) catch 0;
    }
    return result;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{
            .cpu_arch = .x86_64,
            .os_tag = .windows,
            .abi = .gnu,
        },
    });
    const optimize = b.standardOptimizeOption(.{});
    const graphics = b.option(bool, "graphics", "Build the isolated experimental graphics executable") orelse false;
    const release_build = b.option(bool, "release", "Mark a release candidate (publication is a separate owner action)") orelse false;
    const version_bytes = std.Io.Dir.cwd().readFileAlloc(b.graph.io, "VERSION", b.allocator, .limited(64)) catch @panic("unable to read VERSION");
    const version = std.mem.trim(u8, version_bytes, "\r\n");
    const file_version = parseWindowsVersion(version);
    // Content identity is supplied by source staging, never inferred from HEAD:
    // a dirty development tree must not impersonate a clean release tag.
    const source_id = b.option([]const u8, "source-id", "SHA-256 identity from SOURCE_MANIFEST.json") orelse "unrecorded";
    if (source_id.len == 0 or source_id.len > 64) @panic("invalid source-id length");
    for (source_id) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-') @panic("invalid source-id character");
    }
    const display_version = std.fmt.allocPrint(b.allocator, "{s}+{s}.source.{s}", .{
        version, if (release_build) "rc.1" else "dev", source_id[0..@min(16, source_id.len)],
    }) catch @panic("unable to generate build identity");

    const options = b.addOptions();
    options.addOption(bool, "enable_graphics", graphics);
    options.addOption(bool, "release_build", release_build);
    options.addOption([]const u8, "version", display_version);

    const ghostty_bundle = "experiments/A0/vendor/1.1.0/ghostty-vt-1.1.0-x86_64-windows-gnu";
    const ghostty_inc = b.path(ghostty_bundle ++ "/include");
    const ghostty_lib = b.path(ghostty_bundle ++ "/lib/ghostty-vt.lib");
    const ghostty_dll = b.path(ghostty_bundle ++ "/bin/ghostty-vt.dll");

    // 1. Native host shader compiler tool (uses inbox Windows d3dcompiler_47 at build time only)
    const shader_tool_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = .fast,
        .link_libc = true,
        .link_libcpp = true,
    });
    shader_tool_mod.addCSourceFile(.{
        .file = b.path("tools/compile_shaders.cpp"),
        .flags = &.{ "-std=c++17", "-fno-exceptions", "-fno-rtti" },
    });
    shader_tool_mod.linkSystemLibrary("d3dcompiler_47", .{});
    const shader_tool = b.addExecutable(.{
        .name = "compile_shaders",
        .root_module = shader_tool_mod,
    });

    const run_shaders = b.addRunArtifact(shader_tool);
    run_shaders.addFileArg(b.path("shaders/quad.hlsl"));
    const vs_cso = run_shaders.addOutputFileArg("quad_vs.cso");
    const ps_cso = run_shaders.addOutputFileArg("quad_ps.cso");

    const shader_files = b.addWriteFiles();
    _ = shader_files.addCopyFile(vs_cso, "quad_vs.cso");
    _ = shader_files.addCopyFile(ps_cso, "quad_ps.cso");
    const shaders_zig = shader_files.add("shaders.zig",
        \\pub const vs_dxbc = @embedFile("quad_vs.cso");
        \\pub const ps_dxbc = @embedFile("quad_ps.cso");
        \\
    );
    const shaders_mod = b.createModule(.{
        .root_source_file = shaders_zig,
        .target = target,
        .optimize = optimize,
    });

    // 2. Translate Ghostty VT C ABI header and vendored tomlc17 header
    const abi_wf = b.addWriteFiles();
    const ghostty_header_wrap = abi_wf.add("ghostty_abi.h", "#include <ghostty/vt.h>\n");
    const ghostty_tc = b.addTranslateC(.{
        .root_source_file = ghostty_header_wrap,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ghostty_tc.addIncludePath(ghostty_inc);
    const ghostty_mod = ghostty_tc.createModule();

    const toml_tc = b.addTranslateC(.{
        .root_source_file = b.path("vendor/tomlc17/tomlc17.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    toml_tc.addIncludePath(b.path("vendor/tomlc17"));
    const toml_mod = toml_tc.createModule();

    // 3. Main production-foundation executable (GUI subsystem, standalone portable layout)
    const app_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize == .fast,
        .link_libc = true,
        .link_libcpp = true,
    });
    app_mod.addImport("ghostty", ghostty_mod);
    app_mod.addImport("tomlc17", toml_mod);
    app_mod.addImport("shaders", shaders_mod);
    app_mod.addOptions("build_options", options);

    app_mod.addIncludePath(b.path("src/render"));
    app_mod.addIncludePath(b.path("vendor/tomlc17"));

    const cpp_opt_flag: []const u8 = if (optimize == .debug) "-O0" else "-O2";
    app_mod.addCSourceFile(.{
        .file = b.path("src/render/gfx_bridge.cpp"),
        .flags = &.{ cpp_opt_flag, "-std=c++17", "-fno-exceptions", "-fno-rtti", "-Wall", "-Wextra", if (graphics) "-DTERMINAL_GRAPHICS_CANDIDATE=1" else "-DTERMINAL_GRAPHICS_CANDIDATE=0" },
    });
    app_mod.addCSourceFile(.{
        .file = b.path("vendor/tomlc17/tomlc17.c"),
        .flags = &.{ cpp_opt_flag, "-std=c17", "-Wall" },
    });
    app_mod.addObjectFile(ghostty_lib);

    const win_libs = [_][]const u8{
        "kernel32",
        "user32",
        "advapi32",
        "ole32",
        "imm32",
        "d3d11",
        "dxgi",
        "dwrite",
        "dcomp",
        "dwmapi",
        "gdi32",
        "shell32",
        "comdlg32",
    };
    for (win_libs) |lib_name| {
        app_mod.linkSystemLibrary(lib_name, .{});
    }

    const exe = b.addExecutable(.{
        .name = if (graphics) "fano-gfx" else "fano",
        .root_module = app_mod,
    });
    const resource_description = if (graphics) "Fano experimental graphics" else "Fano";
    const internal_name = if (graphics) "fano-gfx" else "fano";
    const resource_text = std.fmt.allocPrint(b.allocator,
        \\#define IDI_FANO 101
        \\IDI_FANO ICON "assets/windows/fano.ico"
        \\
        \\1 VERSIONINFO
        \\ FILEVERSION {d},{d},{d},{d}
        \\ PRODUCTVERSION {d},{d},{d},{d}
        \\ FILEFLAGSMASK 0x3fL
        \\ FILEFLAGS 0x2L
        \\ FILEOS 0x00040004L
        \\ FILETYPE 1
        \\ FILESUBTYPE 0
        \\BEGIN
        \\  BLOCK "StringFileInfo"
        \\  BEGIN
        \\    BLOCK "040904B0"
        \\    BEGIN
        \\      VALUE "FileDescription", "{s}\0"
        \\      VALUE "FileVersion", "{s}\0"
        \\      VALUE "InternalName", "{s}\0"
        \\      VALUE "OriginalFilename", "{s}.exe\0"
        \\      VALUE "ProductName", "Fano\0"
        \\      VALUE "ProductVersion", "{s}\0"
        \\      VALUE "LegalCopyright", "Copyright (c) 2026 Fabian Figueroa\0"
        \\    END
        \\  END
        \\  BLOCK "VarFileInfo"
        \\  BEGIN
        \\    VALUE "Translation", 0x0409, 1200
        \\  END
        \\END
    , .{
        file_version[0],      file_version[1], file_version[2], file_version[3],
        file_version[0],      file_version[1], file_version[2], file_version[3],
        resource_description, display_version, internal_name,   internal_name,
        display_version,
    }) catch @panic("unable to generate Windows resource script");
    const resource_files = b.addWriteFiles();
    const resource_rc = resource_files.add("fano.rc", resource_text);
    app_mod.addWin32ResourceFile(.{ .file = resource_rc, .include_paths = &.{b.path(".")} });
    exe.subsystem = .windows;
    b.installArtifact(exe);

    // 4. Graphics-disabled verification utility
    const gfx_check_mod = b.createModule(.{
        .root_source_file = b.path("tests/verify_gfx_disabled.zig"),
        .target = target,
        .optimize = .safe,
        .link_libc = true,
    });
    gfx_check_mod.addImport("ghostty", ghostty_mod);
    gfx_check_mod.addObjectFile(ghostty_lib);
    const gfx_check_exe = b.addExecutable(.{
        .name = "verify_gfx_disabled",
        .root_module = gfx_check_mod,
    });
    b.installArtifact(gfx_check_exe);

    // Portable runtime payload alongside executables in bin/
    const inst_dll = b.addInstallBinFile(ghostty_dll, "ghostty-vt.dll");
    const inst_toml = b.addInstallBinFile(b.path("config/default.toml"), "default.toml");
    b.getInstallStep().dependOn(&inst_dll.step);
    b.getInstallStep().dependOn(&inst_toml.step);

    // 4b. Instrumented deterministic ConPTY input receiver probe (test tool only)
    const probe_mod = b.createModule(.{
        .root_source_file = b.path("tests/input_probe.zig"),
        .target = target,
        .optimize = .safe,
        .link_libc = false,
    });
    const probe_exe = b.addExecutable(.{
        .name = "input_probe",
        .root_module = probe_mod,
    });
    b.installArtifact(probe_exe);

    // 5. Production unit & engine test suite
    const term_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .safe,
        .link_libc = true,
    });
    term_mod.addImport("ghostty", ghostty_mod);
    term_mod.addImport("tomlc17", toml_mod);
    term_mod.addImport("shaders", shaders_mod);
    term_mod.addOptions("build_options", options);
    term_mod.addIncludePath(b.path("src/render"));
    term_mod.addIncludePath(b.path("vendor/tomlc17"));

    const test_mod = b.createModule(.{
        .root_source_file = b.path("tests/unit_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    test_mod.addImport("term", term_mod);
    test_mod.addImport("ghostty", ghostty_mod);
    test_mod.addImport("tomlc17", toml_mod);
    test_mod.addAnonymousImport("default_toml_fixture", .{
        .root_source_file = b.path("config/default.toml"),
    });
    test_mod.addIncludePath(b.path("src/render"));
    test_mod.addIncludePath(b.path("vendor/tomlc17"));
    test_mod.addCSourceFile(.{
        .file = b.path("src/render/gfx_bridge.cpp"),
        .flags = &.{ "-O2", "-std=c++17", "-fno-exceptions", "-fno-rtti", "-Wall", "-Wextra", "-DTERMINAL_SHAPING_TESTS=1" },
    });
    test_mod.addCSourceFile(.{
        .file = b.path("vendor/tomlc17/tomlc17.c"),
        .flags = &.{ "-O2", "-std=c17" },
    });
    test_mod.addObjectFile(ghostty_lib);
    for (win_libs) |lib_name| {
        test_mod.linkSystemLibrary(lib_name, .{});
    }

    const unit_tests = b.addTest(.{
        .root_module = test_mod,
        .filters = if (b.option([]const u8, "test-filter", "Run matching ordinary tests")) |filter| &.{filter} else &.{},
    });

    const shaping_options = b.addOptions();
    b.dependOnFileContents(b.path("tests/fixtures/fonts/NotoSansArabic.ttf"));
    const fixture_bytes = std.Io.Dir.cwd().readFileAlloc(b.graph.io, "tests/fixtures/fonts/NotoSansArabic.ttf", b.allocator, .limited(2 * 1024 * 1024)) catch @panic("missing shaping font fixture");
    var fixture_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(fixture_bytes, &fixture_digest, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(fixture_digest, .lower), "63111b5b2e074dd48cc67692e0a2726d86ee94c1c37fe8598257b7b4e87e869e")) @panic("shaping font fixture SHA-256 mismatch");
    shaping_options.addOption([]const u8, "font_path", std.Io.Dir.cwd().realPathFileAlloc(b.graph.io, "tests/fixtures/fonts/NotoSansArabic.ttf", b.allocator) catch @panic("unable to resolve shaping font fixture"));
    test_mod.addOptions("shaping_options", shaping_options);

    const run_unit_tests = b.addRunArtifact(unit_tests);
    run_unit_tests.step.dependOn(&inst_dll.step);
    run_unit_tests.setCwd(b.path(ghostty_bundle ++ "/bin"));

    const test_step = b.step("test", "Run unit and graphics-disabled engine tests");
    test_step.dependOn(&run_unit_tests.step);

    const graphics_test_mod = b.createModule(.{
        .root_source_file = b.path("src/graphics_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    const graphics_test_options = b.addOptions();
    graphics_test_options.addOption(bool, "enable_graphics", true);
    graphics_test_options.addOption(bool, "release_build", false);
    graphics_test_options.addOption([]const u8, "version", display_version);
    graphics_test_mod.addOptions("build_options", graphics_test_options);
    graphics_test_mod.addImport("ghostty", ghostty_mod);
    graphics_test_mod.addImport("shaders", shaders_mod);
    graphics_test_mod.addImport("tomlc17", toml_mod);
    graphics_test_mod.addIncludePath(b.path("vendor/tomlc17"));
    graphics_test_mod.addCSourceFile(.{
        .file = b.path("src/render/gfx_bridge.cpp"),
        .flags = &.{ cpp_opt_flag, "-std=c++17", "-fno-exceptions", "-fno-rtti", "-Wall", "-Wextra", "-DTERMINAL_GRAPHICS_CANDIDATE=1" },
    });
    graphics_test_mod.addCSourceFile(.{
        .file = b.path("vendor/tomlc17/tomlc17.c"),
        .flags = &.{ cpp_opt_flag, "-std=c17" },
    });
    graphics_test_mod.addObjectFile(ghostty_lib);
    for (win_libs) |lib_name| {
        graphics_test_mod.linkSystemLibrary(lib_name, .{});
    }
    const run_graphics_tests = b.addRunArtifact(b.addTest(.{ .root_module = graphics_test_mod }));
    run_graphics_tests.setCwd(b.path(ghostty_bundle ++ "/bin"));
    b.step("test-graphics", "Run isolated graphics core tests").dependOn(&run_graphics_tests.step);
}
