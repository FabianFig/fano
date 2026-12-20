const std = @import("std");
const win32 = @import("platform/win32.zig");
const schema = @import("config/schema.zig");
const toml_loader = @import("config/toml_loader.zig");
const kitty_import = @import("config/kitty_import.zig");
const profiles = @import("terminal/profiles.zig");
const env_discovery = @import("env/discovery.zig");
const app_mod = @import("app.zig");
const workspace_mod = @import("workspace.zig");
const workspace_store_mod = @import("workspace_store.zig");
const env_paths = @import("env/paths.zig");
const build_options = @import("build_options");
const capture_mod = @import("diagnostics/capture.zig");

const APP_VERSION = build_options.version;

fn ensureConsoleAttached() void {
    const out_h = win32.GetStdHandle(win32.STD_OUTPUT_HANDLE);
    const err_h = win32.GetStdHandle(win32.STD_ERROR_HANDLE);
    const inv: win32.HANDLE = @ptrFromInt(std.math.maxInt(usize));
    if ((out_h == null or out_h == inv) and (err_h == null or err_h == inv)) {
        _ = win32.AttachConsole(win32.ATTACH_PARENT_PROCESS);
    }
}

fn writeOut(msg: []const u8) void {
    ensureConsoleAttached();
    win32.writeConsoleUtf8(false, msg);
}

fn writeErr(msg: []const u8) void {
    ensureConsoleAttached();
    win32.writeConsoleUtf8(true, msg);
}

fn printUsage() void {
    const help =
        \\Fano - native Windows terminal emulator
        \\
        \\Usage:
        \\  fano.exe [options]
        \\
        \\Configuration & discovery:
        \\  --config <path>            Load explicit TOML configuration file
        \\  --no-config                Ignore distributed/user config files (use built-in defaults)
        \\  --check-config             Validate configuration and exit (0 = clean, 1 = syntax/validation error)
        \\  --import-kitty <path>      Import static subset of kitty.conf (read-only migration)
        \\  --output <path>            Destination TOML path for --import-kitty
        \\  --dry-run                  Preview --import-kitty compatibility report & TOML without writing
        \\  --force                    Allow overwriting an existing file at --output
        \\  --list-profiles            Detect and print available shell profiles
        \\  --list-keybindings         Print effective shortcuts, including overrides and unbound keys
        \\  --view-capture <path>      Open an isolated read-only recording viewer
        \\  --replay-capture <path>    Validate and replay a raw capture in isolated headless state
        \\  --replay-steps <count>     Apply at most this many records during headless replay
        \\  --list-workspaces          List named workspaces from the Fano configuration directory
        \\  --validate-workspace <path> Validate a workspace TOML file without launching a shell
        \\  --workspace <name-or-path>  Start fresh sessions from a named workspace or TOML file
        \\  --help                     Show this message
        \\  --version                  Show version string
        \\
        \\Session & appearance overrides:
        \\  --profile <name>           Select shell profile (e.g. pwsh, cmd, git-bash, msys2-bash, wsl-fish)
        \\  --theme <name>             Select named theme from [themes.<name>]
        \\  --decorations <mode>       minimal | none
        \\  --focus-mode               Start in focus mode (hide title bar & tab bar)
        \\  --fullscreen               Start in monitor-bounds fullscreen
        \\  --tab-visibility <mode>    auto | always | never
        \\  --tab-placement <mode>     titlebar | top | bottom
        \\  --shell <spec_or_path>     Override shell executable
        \\  --shell-args <args>        Override raw shell arguments string
        \\  --cwd <dir>                Override initial working directory
        \\  --env <KEY=VALUE>          Set/override child environment variable (repeatable)
        \\  --conpty <inbox|preview>   Select ConPTY transport backend
        \\  --backdrop <mode>          acrylic | mica | tabbed | none | opaque
        \\  --opaque-fallback          Force opaque rendering
        \\  --title-mode <mode>        concise | shell_cwd | raw | static
        \\  --title <text>             Set fixed window title
        \\  --font-family <name>       Primary font family
        \\  --font-fallback <name>     Fallback / Nerd Font family
        \\  --font-size <pt>           Font size in points (e.g. 11.0)
        \\  --font-weight <weight>     Font weight (100..900 or regular/medium/bold)
        \\  --bg <#rrggbb>             Background color
        \\  --fg <#rrggbb>             Foreground color
        \\  --opacity <0.1..1.0>       Background opacity
        \\  --padding-x <dip>          Horizontal grid padding
        \\  --padding-y <dip>          Vertical grid padding
        \\  --title-bar-height <dip>   Title bar height
        \\  --window-control-size <dp> Window control indicator size
        \\  --window-control-style <s> circle | square
        \\  --cursor-style <style>     block | beam | underline
        \\  --cursor-blink             Enable cursor blinking
        \\  --no-cursor-blink          Disable cursor blinking
        \\  --no-ligatures             Disable font ligatures
        \\  --stay-open                Keep window open after shell exit
        \\  --maximize                 Start window maximized
        \\  --width <dip>              Initial window width
        \\  --height <dip>             Initial window height
        \\  --x <px>                   Initial window X position
        \\  --y <px>                   Initial window Y position
        \\  --diag-out <path>          Write JSON diagnostics/performance record on exit
        \\  --test-script <path>       Execute bounded automation test script (non-production)
        \\
    ;
    writeOut(help);
}

fn listKeybindings(cfg: *const schema.Config) void {
    writeOut("Effective keybindings (user overrides included):\n");
    for (cfg.key_bindings[0..cfg.key_binding_count]) |binding| {
        var chord_buf: [64]u8 = undefined;
        const chord = schema.actions.formatChord(binding.chord, &chord_buf);
        var line_buf: [160]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "{s} = {s}{s}\n", .{ chord, binding.action.toString(), if (binding.is_user) " [user]" else "" }) catch continue;
        writeOut(line);
    }
    writeOut("'none' means the binding passes to the terminal. Overlay text and navigation take precedence.\n");
}

fn printDiagnostics(diag: *const schema.DiagnosticReport, cfg_path: []const u8) void {
    var line_buf: [512]u8 = undefined;
    if (cfg_path.len > 0) {
        const hdr = std.fmt.bufPrint(&line_buf, "Config path: {s}\n", .{cfg_path}) catch "";
        if (hdr.len > 0) writeOut(hdr);
    } else {
        writeOut("Config path: (built-in defaults)\n");
    }

    for (diag.items[0..diag.count]) |item| {
        const sev_txt: []const u8 = if (item.severity == .err) "error" else "warning";
        const msg = std.fmt.bufPrint(&line_buf, "  [{s}] {d}:{d}: {s}\n", .{
            sev_txt,
            item.line,
            item.col,
            item.message(),
        }) catch continue;
        if (item.severity == .err) writeErr(msg) else writeOut(msg);
    }
}

fn runListProfiles(allocator: std.mem.Allocator, io: std.Io, cfg: *const schema.Config) !void {
    var buf: [1024]u8 = undefined;
    const hdr = std.fmt.bufPrint(&buf, "Default profile: {s}\nConfigured Profiles:\n", .{cfg.defaultProfile()}) catch "";
    writeOut(hdr);

    for (cfg.profiles[0..cfg.profile_count]) |*prof| {
        var st = profiles.probeProfileStatus(allocator, io, prof);
        defer st.deinit(allocator);
        const path_txt: []const u8 = st.resolved_path orelse "(not found)";
        const line = std.fmt.bufPrint(&buf, "  - {s}: available={any} shell='{s}' path='{s}' {s}\n", .{
            st.name,
            st.available,
            st.shell_spec,
            path_txt,
            st.note,
        }) catch continue;
        writeOut(line);
    }

    const cat = env_discovery.discoverAvailableCatalog(allocator, io, cfg);
    const dhdr = std.fmt.bufPrint(&buf, "Discovered Catalog ({d} entries, wsl_distros={d}, {d:.1}us):\n", .{
        cat.count,
        cat.wsl_distro_count,
        cat.discover_duration_us,
    }) catch "";
    writeOut(dhdr);
    for (cat.slice()) |*de| {
        const line = std.fmt.bufPrint(&buf, "  - {s}: env={s} label='{s}' src={s}\n", .{
            de.id(),
            de.kind.toString(),
            de.label(),
            de.source(),
        }) catch continue;
        writeOut(line);
    }
}

fn runValidateWorkspace(allocator: std.mem.Allocator, io: std.Io, path: []const u8) void {
    const source = workspace_mod.readWorkspaceFileAlloc(allocator, io, path) catch |err| {
        if (err == error.TooLarge) {
            writeErr("Workspace invalid: file exceeds the 128 KiB limit.\n");
        } else {
            writeErr("Workspace invalid: could not read the file.\n");
        }
        std.process.exit(1);
    };
    defer allocator.free(source);
    const ws = workspace_mod.parse(allocator, source) catch |err| {
        var buf: [192]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Workspace invalid: {s}\n", .{@errorName(err)}) catch "Workspace invalid.\n";
        writeErr(msg);
        std.process.exit(1);
    };
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "Workspace valid: '{s}', schema {d}, {d} window(s), {d} tab(s), {d} pane(s).\n", .{
        ws.nameSlice(),
        ws.version,
        ws.window_count,
        ws.tab_count,
        ws.pane_count,
    }) catch "Workspace valid.\n";
    writeOut(msg);
}

fn runListWorkspaces(allocator: std.mem.Allocator, io: std.Io) void {
    const root = workspace_store_mod.appDataRoot(allocator) orelse {
        writeErr("Workspace storage directory is unavailable.\n");
        return;
    };
    defer allocator.free(root);
    if (std.Io.Dir.cwd().access(io, root, .{})) |_| {} else |_| {
        writeOut("No named workspaces.\n");
        return;
    }
    var store = workspace_store_mod.Store.init(allocator, io, root, false) catch {
        writeErr("Workspace storage could not be opened.\n");
        return;
    };
    defer store.deinit();
    const entries = store.list() catch {
        writeErr("Workspace list could not be read.\n");
        return;
    };
    defer store.freeList(entries);
    if (entries.len == 0) {
        writeOut("No named workspaces.\n");
        return;
    }
    var line: [256]u8 = undefined;
    for (entries) |entry| {
        const rendered = std.fmt.bufPrint(&line, "{s}{s}\n", .{ entry.name, if (entry.malformed) "  [invalid workspace]" else "" }) catch continue;
        writeOut(rendered);
    }
}

fn workspaceAbsolutePath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
    defer allocator.free(wide);
    var full: [32768]u16 = undefined;
    const len = win32.GetFullPathNameW(wide.ptr, @intCast(full.len), &full, null);
    if (len == 0 or len >= full.len) return error.InvalidWorkspacePath;
    return std.unicode.utf16LeToUtf8Alloc(allocator, full[0..len]);
}

fn preflightWorkspace(allocator: std.mem.Allocator, io: std.Io, cfg: *const schema.Config, ws: *workspace_mod.Workspace, source_path: []const u8) !void {
    try ws.validate();
    if (ws.pane_count > cfg.max_sessions) return error.WorkspaceExceedsSessionLimit;
    for (0..ws.window_count) |window_index| {
        var tabs_in_window: usize = 0;
        for (ws.tabs[0..ws.tab_count]) |tab| if (tab.window_index == window_index) {
            tabs_in_window += 1;
        };
        if (tabs_in_window > cfg.max_tabs) return error.WorkspaceExceedsTabLimit;
    }
    for (ws.tabs[0..ws.tab_count], 0..) |_, tab_index| {
        var panes_in_tab: usize = 0;
        for (ws.panes[0..ws.pane_count]) |pane| if (pane.tab_index == tab_index) {
            panes_in_tab += 1;
        };
        if (panes_in_tab > cfg.max_panes_per_tab) return error.WorkspaceExceedsPaneLimit;
    }
    const absolute_source = try workspaceAbsolutePath(allocator, source_path);
    defer allocator.free(absolute_source);
    const source_dir = std.fs.path.dirname(absolute_source) orelse return error.InvalidWorkspacePath;
    for (ws.panes[0..ws.pane_count]) |*pane| {
        if (cfg.findProfile(pane.profileSlice()) == null) return error.WorkspaceProfileUnavailable;
        var pane_cfg = cfg.*;
        schema.setSlice(&pane_cfg.working_directory_buf, &pane_cfg.working_directory_len, pane.cwdSlice());
        var launch = try profiles.resolveLaunch(allocator, io, &pane_cfg, pane.profileSlice());
        defer launch.deinit();
        if (pane.cwd_len == 0) continue;
        const uses_wsl = std.ascii.eqlIgnoreCase(std.fs.path.basename(launch.exe_path), "wsl.exe");
        if (workspace_mod.isRelativeWorkspacePath(pane.cwdSlice())) {
            const joined = try std.fs.path.join(allocator, &.{ source_dir, pane.cwdSlice() });
            defer allocator.free(joined);
            const absolute = try workspaceAbsolutePath(allocator, joined);
            defer allocator.free(absolute);
            try app_mod.validateWorkspaceWindowsDirectory(allocator, absolute);
            if (uses_wsl) {
                const translated = env_paths.toWslPath(absolute, .{ .kind = .wsl });
                if (!translated.ok) return error.WorkspacePathAmbiguous;
                try setWorkspacePaneCwd(pane, translated.path());
            } else {
                try setWorkspacePaneCwd(pane, absolute);
            }
        }
        const cwd = pane.cwdSlice();
        if (cwd[0] == '/') {
            if (uses_wsl) continue;
            const form = env_paths.classifyPath(cwd);
            if (form != .msys_drive or (!std.ascii.startsWithIgnoreCase(pane.profileSlice(), "msys2-") and !std.ascii.eqlIgnoreCase(pane.profileSlice(), "git-bash"))) return error.WorkspacePathEnvironmentMismatch;
            const translated = env_paths.toWindowsPath(cwd, .{ .kind = if (std.ascii.startsWithIgnoreCase(pane.profileSlice(), "msys2-")) .msys2 else .git_bash });
            if (!translated.ok) return error.WorkspacePathAmbiguous;
            setWorkspacePaneCwd(pane, translated.path()) catch return error.WorkspacePathTooLong;
            try app_mod.validateWorkspaceWindowsDirectory(allocator, translated.path());
        } else if (uses_wsl) {
            const form = env_paths.classifyPath(cwd);
            if (form != .windows_drive and form != .wsl_mount) return error.WorkspacePathAmbiguous;
            try app_mod.validateWorkspaceWindowsDirectory(allocator, cwd);
            const translated = env_paths.toWslPath(cwd, .{ .kind = .wsl });
            if (!translated.ok) return error.WorkspacePathAmbiguous;
            setWorkspacePaneCwd(pane, translated.path()) catch return error.WorkspacePathTooLong;
        } else {
            try app_mod.validateWorkspaceWindowsDirectory(allocator, cwd);
        }
    }
    try ws.validate();
}

fn setWorkspacePaneCwd(pane: *workspace_mod.Pane, value: []const u8) error{TooLong}!void {
    if (value.len > pane.cwd.len) return error.TooLong;
    @memset(&pane.cwd, 0);
    @memcpy(pane.cwd[0..value.len], value);
    pane.cwd_len = @intCast(value.len);
}

pub fn main(init_info: std.process.Init.Minimal) !void {
    var t_entry: i64 = 0;
    _ = win32.QueryPerformanceCounter(&t_entry);

    _ = win32.SetProcessDpiAwarenessContext(win32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    _ = win32.SetDefaultDllDirectories(win32.LOAD_LIBRARY_SEARCH_SYSTEM32);
    _ = win32.CoInitializeEx(null, 2); // COINIT_APARTMENTTHREADED
    defer win32.CoUninitialize();

    const allocator = std.heap.page_allocator;
    var threaded_io = std.Io.Threaded.init(allocator, .{ .environ = init_info.environ });
    defer threaded_io.deinit();
    const io = threaded_io.io();

    var arg_list = std.ArrayList([]const u8).empty;
    defer arg_list.deinit(allocator);
    var arg_it = try init_info.args.iterateAllocator(allocator);
    defer arg_it.deinit();
    while (arg_it.next()) |a| {
        try arg_list.append(allocator, a);
    }
    const args = arg_list.items;

    var explicit_cfg: ?[]const u8 = null;
    var skip_user_config = false;
    var cmd_help = false;
    var cmd_version = false;
    var cmd_check_config = false;
    var cmd_list_profiles = false;
    var cmd_list_keybindings = false;
    var cmd_list_workspaces = false;
    var viewer_path: ?[]const u8 = null;
    var viewer_seen = false;
    var viewer_hidden = false;
    var viewer_test = false;
    var replay_capture_path: ?[]const u8 = null;
    var replay_option_seen = false;
    var replay_steps: ?u32 = null;
    var replay_steps_option_seen = false;
    var import_kitty_path: ?[]const u8 = null;
    var import_output_path: ?[]const u8 = null;
    var import_dry_run = false;
    var import_force = false;
    var cmd_validate_workspace = false;
    var workspace_validate_path: ?[]const u8 = null;
    var workspace_open_path: ?[]const u8 = null;
    var workspace_option_seen = false;
    var workspace_window_index: ?u8 = null;
    var workspace_window_option_seen = false;
    var workspace_startup_name: ?[]const u8 = null;
    var test_hidden_window = false;
    var test_startup_failure: ?[]const u8 = null;
    var test_failure_window: ?u8 = null;
    var test_confirm_workspace_mutations = false;
    var explicit_cli_cwd = false;
    var cli_profile: ?[]const u8 = null;
    var test_script_path: ?[]const u8 = null;

    for (args[1..], 0..) |a, idx_rel| {
        const idx = idx_rel + 1;
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            cmd_help = true;
        } else if (std.mem.eql(u8, a, "--version")) {
            cmd_version = true;
        } else if (std.mem.eql(u8, a, "--check-config")) {
            cmd_check_config = true;
        } else if (std.mem.eql(u8, a, "--list-profiles")) {
            cmd_list_profiles = true;
        } else if (std.mem.eql(u8, a, "--list-keybindings")) {
            cmd_list_keybindings = true;
        } else if (std.mem.eql(u8, a, "--list-workspaces")) {
            cmd_list_workspaces = true;
        } else if (std.mem.eql(u8, a, "--view-capture")) {
            viewer_seen = true;
            if (idx + 1 < args.len) viewer_path = args[idx + 1];
        } else if (std.mem.eql(u8, a, "--test-hidden")) {
            viewer_hidden = true;
            test_hidden_window = true;
        } else if (std.mem.eql(u8, a, "--replay-view-test")) {
            viewer_test = true;
        } else if (std.mem.eql(u8, a, "--replay-capture")) {
            replay_option_seen = true;
            if (idx + 1 < args.len) replay_capture_path = args[idx + 1];
        } else if (std.mem.eql(u8, a, "--replay-steps")) {
            replay_steps_option_seen = true;
            if (idx + 1 < args.len) replay_steps = std.fmt.parseInt(u32, args[idx + 1], 10) catch null;
        } else if (std.mem.eql(u8, a, "--validate-workspace")) {
            cmd_validate_workspace = true;
            if (idx + 1 < args.len) workspace_validate_path = args[idx + 1];
        } else if (std.mem.eql(u8, a, "--workspace")) {
            workspace_option_seen = true;
            if (idx + 1 < args.len) workspace_open_path = args[idx + 1];
        } else if (std.mem.eql(u8, a, "--workspace-window")) {
            workspace_window_option_seen = true;
            if (idx + 1 < args.len) workspace_window_index = std.fmt.parseInt(u8, args[idx + 1], 10) catch null;
        } else if (std.mem.eql(u8, a, "--workspace-startup")) {
            if (idx + 1 < args.len) workspace_startup_name = args[idx + 1];
        } else if (std.mem.eql(u8, a, "--no-config")) {
            skip_user_config = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            import_dry_run = true;
        } else if (std.mem.eql(u8, a, "--force")) {
            import_force = true;
        } else if (std.mem.eql(u8, a, "--import-kitty") and idx + 1 < args.len) {
            import_kitty_path = args[idx + 1];
        } else if (std.mem.eql(u8, a, "--output") and idx + 1 < args.len) {
            import_output_path = args[idx + 1];
        } else if (std.mem.eql(u8, a, "--config") and idx + 1 < args.len) {
            explicit_cfg = args[idx + 1];
        } else if (std.mem.eql(u8, a, "--test-script") and idx + 1 < args.len) {
            test_script_path = args[idx + 1];
        } else if (std.mem.eql(u8, a, "--test-hidden")) {
            test_hidden_window = true;
        } else if (std.mem.eql(u8, a, "--test-startup-failure")) {
            if (idx + 1 < args.len) test_startup_failure = args[idx + 1];
        } else if (std.mem.eql(u8, a, "--test-failure-window")) {
            if (idx + 1 < args.len) test_failure_window = std.fmt.parseInt(u8, args[idx + 1], 10) catch return error.InvalidTestWindow;
        } else if (std.mem.eql(u8, a, "--test-confirm-workspaces")) {
            test_confirm_workspace_mutations = true;
        }
    }

    if (cmd_help) {
        printUsage();
        return;
    }
    if (cmd_version) {
        var vbuf: [128]u8 = undefined;
        const kind = if (build_options.enable_graphics) " (experimental graphics build)" else "";
        const msg = std.fmt.bufPrint(&vbuf, "Fano {s}{s}\n", .{ APP_VERSION, kind }) catch "Fano\n";
        writeOut(msg);
        return;
    }

    if (viewer_seen) {
        const path = viewer_path orelse {
            writeErr("--view-capture requires a local recording path.\n");
            return error.InvalidReplayArgument;
        };
        if (std.mem.startsWith(u8, path, "--") or replay_option_seen or replay_steps_option_seen) return error.InvalidReplayArgument;
        if (viewer_test and !viewer_hidden) return error.HiddenTestRequired;
        const frames = @import("diagnostics/replay_viewer.zig").run(allocator, io, path, viewer_hidden, viewer_test) catch |err| {
            var buffer: [160]u8 = undefined;
            writeErr(std.fmt.bufPrint(&buffer, "Replay viewer failed: {s}\n", .{@errorName(err)}) catch "Replay viewer failed\n");
            return err;
        };
        if (viewer_test) {
            var buffer: [128]u8 = undefined;
            writeOut(std.fmt.bufPrint(&buffer, "REPLAY_VIEW_TEST PASS frames={d}; no shell, PTY or external effects\n", .{frames}) catch "Replay viewer test passed\n");
        }
        return;
    }
    if (viewer_test) return error.ReplayViewerRequired;
    if (replay_option_seen) {
        if (replay_steps_option_seen and replay_steps == null) {
            writeErr("--replay-steps requires a nonnegative integer.\n");
            std.process.exit(1);
        }
        const path = replay_capture_path orelse {
            writeErr("--replay-capture requires a path.\n");
            std.process.exit(1);
        };
        if (std.mem.startsWith(u8, path, "--")) {
            writeErr("--replay-capture requires a path.\n");
            std.process.exit(1);
        }
        const file = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(capture_mod.MaxFileBytes + 1)) catch {
            writeErr("Capture could not be read or exceeds the file limit.\n");
            std.process.exit(1);
        };
        defer {
            @memset(file, 0);
            allocator.free(file);
        }
        const view = capture_mod.parse(file) catch |err| {
            var ebuf: [128]u8 = undefined;
            writeErr(std.fmt.bufPrint(&ebuf, "Capture invalid: {s}.\n", .{@errorName(err)}) catch "Capture invalid.\n");
            std.process.exit(1);
        };
        var replay = capture_mod.OfflineReplay.init(view) catch {
            writeErr("Isolated replay terminal could not be initialized.\n");
            std.process.exit(1);
        };
        defer replay.deinit();
        const limit = @min(view.count, replay_steps orelse view.count);
        for (0..limit) |_| _ = replay.step();
        const cursor = replay.cursor();
        var summary: [256]u8 = undefined;
        writeOut(std.fmt.bufPrint(&summary, "Replay isolated: session={d} records={d}/{d} cursor={d},{d} truncated={any}; no shell or responses.\n", .{
            view.session_id, limit, view.count, cursor.x, cursor.y, view.truncated,
        }) catch "Replay completed.\n");
        return;
    }
    if (replay_steps_option_seen) {
        writeErr("--replay-steps requires --replay-capture.\n");
        std.process.exit(1);
    }

    if (cmd_validate_workspace) {
        if (workspace_validate_path) |workspace_path| {
            runValidateWorkspace(allocator, io, workspace_path);
        } else {
            writeErr("--validate-workspace requires a path.\n");
            std.process.exit(1);
        }
        return;
    }
    if (cmd_list_workspaces) {
        runListWorkspaces(allocator, io);
        return;
    }
    if (workspace_option_seen and workspace_open_path == null) {
        writeErr("--workspace requires a path.\n");
        std.process.exit(1);
    }
    if (workspace_window_option_seen and (workspace_window_index == null or workspace_open_path == null)) {
        writeErr("--workspace-window requires a number and --workspace.\n");
        std.process.exit(1);
    }

    if (import_kitty_path) |kitty_src| {
        var imp = try kitty_import.importKittyConfig(allocator, io, kitty_src);
        defer imp.deinit();
        const report = try imp.formatReportAlloc(allocator);
        defer allocator.free(report);
        writeOut(report);

        if (imp.had_fatal_error) {
            writeErr("Import encountered missing files or include/cycle errors (exit 1).\n");
            std.process.exit(1);
        }

        if (import_dry_run or import_output_path == null) {
            writeOut("\n--- TOML Preview ---\n");
            writeOut(imp.toml_preview);
            if (!import_dry_run and import_output_path == null) {
                writeErr("No --output path specified; previewed only (nothing written to disk).\n");
                std.process.exit(1);
            }
            return;
        }

        const out_p = import_output_path.?;
        if (!import_force) {
            if (std.Io.Dir.cwd().access(io, out_p, .{})) |_| {
                writeErr("Refusing to overwrite existing output file without --force.\n");
                std.process.exit(1);
            } else |_| {}
        }

        if (std.fs.path.dirname(out_p)) |parent| {
            std.Io.Dir.cwd().createDirPath(io, parent) catch {};
        }
        const f = try std.Io.Dir.cwd().createFile(io, out_p, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, imp.toml_preview);

        var obuf: [512]u8 = undefined;
        const omsg = std.fmt.bufPrint(&obuf, "Wrote imported TOML configuration to: {s}\n", .{out_p}) catch "Wrote imported TOML configuration.\n";
        writeOut(omsg);
        return;
    }

    var cfg = schema.Config.initDefault();
    var diag: schema.DiagnosticReport = .{};
    var cfg_path_buf: [512]u8 = undefined;
    var cfg_path_len: usize = 0;

    toml_loader.loadStartupConfig(
        allocator,
        io,
        explicit_cfg,
        skip_user_config,
        &cfg,
        &diag,
        &cfg_path_buf,
        &cfg_path_len,
    );

    // Apply CLI overrides after TOML load
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--opaque-fallback")) {
            cfg.opaque_fallback = true;
            cfg.backdrop_mode = .opaque_mode;
        } else if (std.mem.eql(u8, a, "--maximize")) {
            cfg.start_maximized = true;
        } else if (std.mem.eql(u8, a, "--cursor-blink")) {
            cfg.cursor_blink = true;
        } else if (std.mem.eql(u8, a, "--no-cursor-blink")) {
            cfg.cursor_blink = false;
        } else if (std.mem.eql(u8, a, "--no-ligatures")) {
            cfg.enable_ligatures = false;
        } else if (std.mem.eql(u8, a, "--stay-open")) {
            cfg.exit_on_child_exit = false;
        } else if (std.mem.eql(u8, a, "--focus-mode")) {
            cfg.focus_mode = true;
        } else if (std.mem.eql(u8, a, "--fullscreen")) {
            cfg.fullscreen_start = true;
        } else if (std.mem.eql(u8, a, "--no-config") or std.mem.eql(u8, a, "--check-config") or std.mem.eql(u8, a, "--list-profiles") or std.mem.eql(u8, a, "--list-keybindings") or std.mem.eql(u8, a, "--list-workspaces") or std.mem.eql(u8, a, "--dry-run") or std.mem.eql(u8, a, "--force")) {
            continue;
        } else if (i + 1 < args.len) {
            const v = args[i + 1];
            if (std.mem.eql(u8, a, "--config") or std.mem.eql(u8, a, "--test-script") or std.mem.eql(u8, a, "--import-kitty") or std.mem.eql(u8, a, "--output") or std.mem.eql(u8, a, "--workspace") or std.mem.eql(u8, a, "--workspace-window") or std.mem.eql(u8, a, "--workspace-startup") or std.mem.eql(u8, a, "--test-startup-failure") or std.mem.eql(u8, a, "--test-failure-window")) {
                i += 1;
            } else if (std.mem.eql(u8, a, "--profile")) {
                cli_profile = v;
                i += 1;
            } else if (std.mem.eql(u8, a, "--theme")) {
                _ = cfg.applyThemeByName(v);
                i += 1;
            } else if (std.mem.eql(u8, a, "--decorations")) {
                if (schema.DecorationsMode.fromString(v)) |dm| cfg.decorations = dm;
                i += 1;
            } else if (std.mem.eql(u8, a, "--tab-visibility")) {
                if (schema.TabVisibility.fromString(v)) |tv| cfg.tab_visibility = tv;
                i += 1;
            } else if (std.mem.eql(u8, a, "--tab-placement")) {
                if (schema.TabPlacement.fromString(v)) |tp| cfg.tab_placement = tp;
                i += 1;
            } else if (std.mem.eql(u8, a, "--shell")) {
                schema.setSlice(&cfg.shell_override_buf, &cfg.shell_override_len, v);
                i += 1;
            } else if (std.mem.eql(u8, a, "--shell-args")) {
                schema.setSlice(&cfg.shell_args_override_buf, &cfg.shell_args_override_len, v);
                cfg.has_shell_args_override = true;
                i += 1;
            } else if (std.mem.eql(u8, a, "--cwd")) {
                schema.setSlice(&cfg.working_directory_buf, &cfg.working_directory_len, v);
                explicit_cli_cwd = true;
                i += 1;
            } else if (std.mem.eql(u8, a, "--env")) {
                _ = cfg.setEnvKv(v);
                i += 1;
            } else if (std.mem.eql(u8, a, "--conpty")) {
                if (schema.ConptyBackend.fromString(v)) |b| cfg.conpty_backend = b;
                i += 1;
            } else if (std.mem.eql(u8, a, "--backdrop")) {
                if (schema.BackdropMode.fromString(v)) |b| {
                    cfg.backdrop_mode = b;
                    cfg.opaque_fallback = (b == .opaque_mode);
                }
                i += 1;
            } else if (std.mem.eql(u8, a, "--title-mode")) {
                if (schema.TitleMode.fromString(v)) |tm| cfg.title_mode = tm;
                i += 1;
            } else if (std.mem.eql(u8, a, "--title")) {
                schema.setSlice(&cfg.window_title_buf, &cfg.window_title_len, v);
                i += 1;
            } else if (std.mem.eql(u8, a, "--font-family")) {
                schema.setSlice(&cfg.font_family_buf, &cfg.font_family_len, v);
                i += 1;
            } else if (std.mem.eql(u8, a, "--font-fallback")) {
                schema.setSlice(&cfg.font_fallback_buf, &cfg.font_fallback_len, v);
                i += 1;
            } else if (std.mem.eql(u8, a, "--font-size")) {
                const fs = std.fmt.parseFloat(f32, v) catch cfg.font_size;
                if (fs >= 6.0 and fs <= 48.0) cfg.font_size = fs;
                i += 1;
            } else if (std.mem.eql(u8, a, "--font-weight")) {
                if (schema.parseFontWeight(v)) |w| cfg.font_weight = w;
                i += 1;
            } else if (std.mem.eql(u8, a, "--bg")) {
                if (schema.parseHexColor(v)) |col| cfg.background_color = col;
                i += 1;
            } else if (std.mem.eql(u8, a, "--fg")) {
                if (schema.parseHexColor(v)) |col| cfg.foreground_color = col;
                i += 1;
            } else if (std.mem.eql(u8, a, "--opacity")) {
                const op = std.fmt.parseFloat(f32, v) catch cfg.background_opacity;
                if (op >= 0.1 and op <= 1.0) cfg.background_opacity = op;
                i += 1;
            } else if (std.mem.eql(u8, a, "--padding-x")) {
                cfg.padding_x = std.math.clamp(std.fmt.parseInt(i32, v, 10) catch cfg.padding_x, 0, 64);
                i += 1;
            } else if (std.mem.eql(u8, a, "--padding-y")) {
                cfg.padding_y = std.math.clamp(std.fmt.parseInt(i32, v, 10) catch cfg.padding_y, 0, 64);
                i += 1;
            } else if (std.mem.eql(u8, a, "--title-bar-height")) {
                cfg.title_bar_height = std.math.clamp(std.fmt.parseInt(i32, v, 10) catch cfg.title_bar_height, 18, 64);
                i += 1;
            } else if (std.mem.eql(u8, a, "--window-control-size")) {
                cfg.window_control_size = std.math.clamp(std.fmt.parseInt(i32, v, 10) catch cfg.window_control_size, 6, 20);
                i += 1;
            } else if (std.mem.eql(u8, a, "--window-control-style")) {
                if (schema.ControlStyle.fromString(v)) |cs| cfg.window_control_style = cs;
                i += 1;
            } else if (std.mem.eql(u8, a, "--cursor-style")) {
                if (schema.CursorStyle.fromString(v)) |cs| cfg.cursor_style = cs;
                i += 1;
            } else if (std.mem.eql(u8, a, "--width")) {
                cfg.width_dip = std.math.clamp(std.fmt.parseInt(i32, v, 10) catch cfg.width_dip, 320, 4096);
                i += 1;
            } else if (std.mem.eql(u8, a, "--height")) {
                cfg.height_dip = std.math.clamp(std.fmt.parseInt(i32, v, 10) catch cfg.height_dip, 200, 4096);
                i += 1;
            } else if (std.mem.eql(u8, a, "--x")) {
                cfg.pos_x = std.fmt.parseInt(i32, v, 10) catch cfg.pos_x;
                i += 1;
            } else if (std.mem.eql(u8, a, "--y")) {
                cfg.pos_y = std.fmt.parseInt(i32, v, 10) catch cfg.pos_y;
                i += 1;
            } else if (std.mem.eql(u8, a, "--diag-out")) {
                schema.setSlice(&cfg.diag_out_buf, &cfg.diag_out_len, v);
                i += 1;
            }
        }
    }

    if (cmd_check_config) {
        printDiagnostics(&diag, cfg_path_buf[0..cfg_path_len]);
        var sbuf: [512]u8 = undefined;
        const summary = std.fmt.bufPrint(&sbuf, "Effective config: profile='{s}' font='{s}' {d:.1}pt backdrop='{s}' conpty='{s}' scrollback={d}\n", .{
            cfg.defaultProfile(),
            cfg.fontFamily(),
            cfg.font_size,
            cfg.backdrop_mode.toString(),
            cfg.conpty_backend.toString(),
            cfg.scrollback_lines,
        }) catch "";
        if (summary.len > 0) writeOut(summary);
        if (diag.hasErrors()) {
            writeOut("Recovery policy active: invalid entries skipped; valid entries or built-in defaults preserved.\n");
            std.process.exit(1);
        }
        writeOut("Configuration OK.\n");
        return;
    }

    if (cmd_list_profiles) {
        try runListProfiles(allocator, io, &cfg);
        return;
    }
    if (cmd_list_keybindings) {
        printDiagnostics(&diag, cfg_path_buf[0..cfg_path_len]);
        listKeybindings(&cfg);
        if (diag.hasErrors()) std.process.exit(1);
        return;
    }

    if (diag.hasErrors() or diag.warnings > 0) {
        // Report non-fatal config diagnostics clearly while launching with recovered defaults
        printDiagnostics(&diag, cfg_path_buf[0..cfg_path_len]);
    }
    if (diag.hasErrors()) cfg.graphics_enabled = false;

    var startup_workspace: ?workspace_mod.Workspace = null;
    var workspace_source_path: ?[]u8 = null;
    defer if (workspace_source_path) |path| allocator.free(path);
    var workspace_named_name: ?[]u8 = null;
    defer if (workspace_named_name) |name| allocator.free(name);
    var workspace_total_windows: u8 = 0;
    var workspace_current_window: u8 = 0;
    var workspace_initial_profile: ?[]const u8 = null;
    if (workspace_open_path) |workspace_path| {
        startup_workspace = blk: {
            var parsed: workspace_mod.Workspace = undefined;
            const explicit_file = file_check: {
                std.Io.Dir.cwd().access(io, workspace_path, .{}) catch break :file_check false;
                break :file_check true;
            };
            if (!explicit_file and workspace_mod.validWorkspaceName(workspace_path)) {
                if (workspace_store_mod.appDataRoot(allocator)) |root| {
                    defer allocator.free(root);
                    var store = workspace_store_mod.Store.init(allocator, io, root, false) catch {
                        writeErr("Workspace storage could not be opened.\n");
                        std.process.exit(1);
                    };
                    defer store.deinit();
                    parsed = store.open(workspace_path) catch |err| {
                        if (err != error.NotFound) {
                            var ebuf: [192]u8 = undefined;
                            const msg = std.fmt.bufPrint(&ebuf, "Named workspace is invalid ({s}).\n", .{@errorName(err)}) catch "Named workspace is invalid.\n";
                            writeErr(msg);
                            std.process.exit(1);
                        }
                        const source = workspace_mod.readWorkspaceFileAlloc(allocator, io, workspace_path) catch {
                            writeErr("Workspace name or TOML file could not be found.\n");
                            std.process.exit(1);
                        };
                        defer allocator.free(source);
                        parsed = workspace_mod.parse(allocator, source) catch |parse_err| {
                            var ebuf: [192]u8 = undefined;
                            const msg = std.fmt.bufPrint(&ebuf, "Invalid workspace ({s}).\n", .{@errorName(parse_err)}) catch "Invalid workspace.\n";
                            writeErr(msg);
                            std.process.exit(1);
                        };
                        workspace_source_path = allocator.dupe(u8, workspace_path) catch return error.OutOfMemory;
                        break :blk parsed;
                    };
                    workspace_named_name = allocator.dupe(u8, parsed.nameSlice()) catch return error.OutOfMemory;
                    workspace_source_path = store.pathForName(workspace_path) catch return error.OutOfMemory;
                    break :blk parsed;
                }
            }
            const source = workspace_mod.readWorkspaceFileAlloc(allocator, io, workspace_path) catch {
                writeErr("Failed to read workspace file (128 KiB limit).\n");
                std.process.exit(1);
            };
            defer allocator.free(source);
            workspace_source_path = allocator.dupe(u8, workspace_path) catch return error.OutOfMemory;
            break :blk workspace_mod.parse(allocator, source) catch |err| {
                var ebuf: [192]u8 = undefined;
                const msg = std.fmt.bufPrint(&ebuf, "Invalid workspace ({s}).\n", .{@errorName(err)}) catch "Invalid workspace.\n";
                writeErr(msg);
                std.process.exit(1);
            };
        };
        preflightWorkspace(allocator, io, &cfg, &startup_workspace.?, workspace_source_path orelse return error.WorkspacePathMissing) catch |err| {
            var ebuf: [192]u8 = undefined;
            const msg = std.fmt.bufPrint(&ebuf, "Workspace launch validation failed ({s}); no shell was started.\n", .{@errorName(err)}) catch "Workspace launch validation failed; no shell was started.\n";
            writeErr(msg);
            std.process.exit(1);
        };
        workspace_total_windows = startup_workspace.?.window_count;
        workspace_current_window = workspace_window_index orelse startup_workspace.?.selected_window;
        if (workspace_current_window >= workspace_total_windows) {
            writeErr("--workspace-window is outside the workspace window range.\n");
            std.process.exit(1);
        }
        if (workspace_window_option_seen and workspace_total_windows == 1) {
            writeErr("--workspace-window is only valid for a multi-window workspace.\n");
            std.process.exit(1);
        }
        startup_workspace = startup_workspace.?.projectWindow(workspace_current_window) catch {
            writeErr("Selected workspace window has invalid layout.\n");
            std.process.exit(1);
        };
        const first_pane = startup_workspace.?.firstPaneForTab(0) catch {
            writeErr("Workspace has no valid initial pane.\n");
            std.process.exit(1);
        };
        if (cli_profile != null) {
            writeErr("--profile cannot override profiles stored in --workspace.\n");
            std.process.exit(1);
        }
        workspace_initial_profile = startup_workspace.?.panes[first_pane].profileSlice();
        if (!explicit_cli_cwd) {
            schema.setSlice(&cfg.working_directory_buf, &cfg.working_directory_len, startup_workspace.?.panes[first_pane].cwdSlice());
        }
    }

    const launch_profile = workspace_initial_profile orelse cli_profile;
    const launch_info = profiles.resolveLaunch(allocator, io, &cfg, launch_profile) catch |err| {
        var ebuf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&ebuf, "Failed to resolve shell launch ({s}). Use --list-profiles or --shell <path>.\n", .{@errorName(err)}) catch "Failed to resolve shell launch.\n";
        writeErr(msg);
        return err;
    };

    const app = try app_mod.App.init(
        allocator,
        io,
        cfg,
        launch_info,
        test_script_path,
        cfg_path_buf[0..cfg_path_len],
        explicit_cfg != null,
        skip_user_config,
        t_entry,
    );
    defer app.deinit();
    app.hide_window_for_testing = test_hidden_window;
    app.workspace_startup_name = workspace_startup_name;
    if (test_hidden_window) {
        app.workspace_test_failure = test_startup_failure;
        app.workspace_test_failure_window = test_failure_window;
    }
    if (test_hidden_window and (test_failure_window == null or test_failure_window.? == workspace_current_window)) {
        if (test_startup_failure) |stage| {
            if (std.mem.eql(u8, stage, "before_window")) app.native_failure_for_testing = .before_window else if (std.mem.eql(u8, stage, "after_window")) app.native_failure_for_testing = .after_window else {
                const pty = @import("pty/conpty.zig");
                pty.test_failure = std.meta.stringToEnum(pty.TestFailure, stage) orelse return error.InvalidTestFailureStage;
                pty.hidden_test_failures_enabled = true;
            }
        }
    }
    app.confirm_workspace_mutations_for_testing = test_confirm_workspace_mutations;
    if (startup_workspace) |*workspace| {
        try app.configureWorkspaceContext(
            workspace_open_path orelse return error.WorkspacePathMissing,
            workspace_current_window,
            workspace_total_windows,
            workspace_named_name,
            !workspace_window_option_seen and workspace_total_windows > 1,
        );
        app.installStartupWorkspace(workspace) catch |err| {
            var ebuf: [192]u8 = undefined;
            const msg = std.fmt.bufPrint(&ebuf, "Workspace could not be restored safely ({s}); no shell was started.\n", .{@errorName(err)}) catch "Workspace restore failed; no shell was started.\n";
            writeErr(msg);
            std.process.exit(1);
        };
    }
    app.run() catch |err| {
        if (err == error.TestScriptWaitTimedOut) {
            writeErr("[fano] automated test script wait timed out\n");
            std.process.exit(2);
        }
        return err;
    };
}
