const std = @import("std");
const term = @import("term");
const c = @import("ghostty");
const win32 = term.win32;

test "Phase 7 protocol inspector core tests" {
    var inspector: term.protocol.Inspector = .{};
    inspector.observe(17, .pty_output, 10, "\x1b]52;c;c2VjcmV0\x07");
    try std.testing.expectEqual(term.protocol.Operation.clipboard, inspector.at(0).?.operation);
    try std.testing.expectEqual(@as(u8, 0), inspector.streams[0].prefix_len);
    var cap = term.capture.Capture.init(std.testing.allocator, 17, 10_000_000, 0, 40, 8);
    defer cap.deinit();
    cap.append(1, "fixture");
    cap.appendResize(2, 20, 10);
    cap.append(3, "x");
    const bytes = try cap.serialize(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    const view = try term.capture.parse(bytes);
    var replay = try term.capture.OfflineReplay.init(view);
    defer replay.deinit();
    try std.testing.expect(replay.step());
    try std.testing.expect(replay.step());
    try std.testing.expect(replay.step());
    try std.testing.expectEqual(@as(u16, 8), replay.cursor().x);
    try std.testing.expect(!replay.step());
    try replay.restart();
    try std.testing.expectEqual(@as(u16, 0), replay.cursor().x);
}

test "Phase 7 protocol malformed, C1, and sensitive payload boundaries" {
    var inspector: term.protocol.Inspector = .{};
    inspector.observe(4, .pty_output, 1, "\x1b[9999999999m");
    try std.testing.expectEqual(term.protocol.Outcome.malformed, inspector.at(0).?.outcome);
    try std.testing.expectEqual(@as(u64, 0), inspector.truncated);
    inspector.observe(4, .pty_output, 2, "\x9b31m");
    try std.testing.expectEqual(term.protocol.Family.csi, inspector.at(1).?.family);
    inspector.observe(4, .pty_output, 3, "\xc2\x9b");
    try std.testing.expectEqual(@as(usize, 2), inspector.len);
    inspector.observe(4, .pty_output, 4, "\x1b]133;C;private command\x07");
    try std.testing.expectEqual(term.protocol.Operation.prompt, inspector.at(2).?.operation);
    try std.testing.expectEqual(@as(u8, 0), inspector.streams[0].prefix_len);
    for (inspector.streams[0].prefix) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    const large = try std.testing.allocator.alloc(u8, 1_048_577);
    defer std.testing.allocator.free(large);
    @memset(large, 'x');
    inspector.observe(4, .pty_output, 5, "\x1b]52;");
    inspector.observe(4, .pty_output, 6, large);
    inspector.observe(4, .pty_output, 7, "\x07");
    try std.testing.expectEqual(term.protocol.Outcome.truncated, inspector.at(3).?.outcome);
    try std.testing.expectEqual(@as(u32, 1_048_576), inspector.at(3).?.payload_bytes);
}

test "Phase 7 semantic prompt engine callback is separate from observation" {
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const sess = try term.session.Session.initWithId(std.testing.allocator, 9018, cfg, 40, 8, 9, 18, "synthetic", null);
    defer sess.deinit();
    try sess.setProtocolInspection(true);
    sess.processVtBytes("\x1b]133;A\x07");
    const inspector = sess.protocol_inspector.?;
    var observed = false;
    var callback = false;
    for (0..inspector.len) |i| {
        const event = inspector.at(i).?;
        if (event.operation != .prompt) continue;
        if (event.outcome == .observed) observed = true;
        if (event.outcome == .engine_callback) callback = true;
    }
    try std.testing.expect(observed and callback);
}

test "Phase 7 rolling metrics are opt-in and bounded" {
    var metrics: term.metrics.Metrics = .{ .allocator = std.testing.allocator, .qpc_hz = 1_000_000 };
    defer metrics.deinit();
    try std.testing.expect(metrics.rolling == null);
    try metrics.enableRolling();
    for (0..300) |i| {
        const start: i64 = @intCast(i * 1000 + 1);
        metrics.recordPresent(0, start, start + 10, start + 11, start + 21);
    }
    const stats = metrics.rollingStats();
    try std.testing.expectEqual(@as(usize, 256), stats.prep.count);
    try std.testing.expectEqual(@as(f64, 10), stats.prep.median_us);
    try std.testing.expectEqual(@as(f64, 10), stats.prep.p95_us);
    metrics.disableRolling();
    try std.testing.expect(metrics.rolling == null);
}

test "Phase 7 mixed-script selection preserves logical Unicode text" {
    const sess = try term.session.Session.initWithId(std.testing.allocator, 9017, term.schema.Config.initDefault(), 80, 8, 9, 18, "synthetic", null);
    defer sess.deinit();
    const line = "Café e\u{0301} Ω مرحبا ✈\u{fe0f} 👩\u{200d}💻";
    sess.processVtBytes(line);
    term.selection.setSelectionSpan(sess, 0, 0, 79, 0);
    const selected = term.selection.activeSelectionText(sess) orelse return error.MissingUnicodeSelection;
    defer sess.allocator.free(selected);
    try std.testing.expect(std.mem.indexOf(u8, selected, "Café") != null);
    try std.testing.expect(std.mem.indexOf(u8, selected, "e\u{0301}") != null);
    try std.testing.expect(std.mem.indexOf(u8, selected, "Ω مرحبا") != null);
    try std.testing.expect(std.mem.indexOf(u8, selected, "✈\u{fe0f}") != null);
    try std.testing.expect(std.mem.indexOf(u8, selected, "👩\u{200d}💻") != null);
}

test "Phase 7 capture limits, validation, and replay graphics policy" {
    var cap = term.capture.Capture.init(std.testing.allocator, 19, 10_000_000, 0, 80, 20);
    defer cap.deinit();
    for (0..term.capture.MaxEvents) |i| cap.append(@intCast(i), "x");
    cap.append(5000, "overflow");
    try std.testing.expect(cap.truncated);
    try std.testing.expect(!cap.recording);
    try std.testing.expectEqual(term.capture.MaxEvents, cap.events);
    const file = try cap.serialize(std.testing.allocator);
    defer std.testing.allocator.free(file);
    const view = try term.capture.parse(file);
    try std.testing.expect(view.truncated);
    try std.testing.expectEqual(term.capture.MaxEvents, view.count);
    const malformed = try std.testing.allocator.dupe(u8, file);
    defer std.testing.allocator.free(malformed);
    malformed[8] = 2;
    try std.testing.expectError(error.UnsupportedVersion, term.capture.parse(malformed));
    malformed[8] = 1;
    malformed[32] = 0xff;
    try std.testing.expectError(error.InvalidHeader, term.capture.parse(malformed));
    const oversized = try std.testing.allocator.alloc(u8, term.capture.MaxFileBytes + 1);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 0);
    @memcpy(oversized[0..8], term.capture.Magic);
    try std.testing.expectError(error.TooLarge, term.capture.parse(oversized));
    var single = term.capture.Capture.init(std.testing.allocator, 20, 10_000_000, 0, 80, 20);
    defer single.deinit();
    single.append(0, "\x1b]52;c;secret\x07\x1b_Gabc\x1b\\");
    const hostile = try single.serialize(std.testing.allocator);
    defer std.testing.allocator.free(hostile);
    var replay = try term.capture.OfflineReplay.init(try term.capture.parse(hostile));
    defer replay.deinit();
    var storage: usize = 1;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(replay.terminal, c.GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_STORAGE_LIMIT, &storage));
    try std.testing.expectEqual(@as(usize, 0), storage);
    try std.testing.expect(replay.step());
    try std.testing.expect(!replay.step());
}

test "Phase 7 protocol instrumentation matched CPU microbenchmark" {
    const allocator = std.testing.allocator;
    const cfg = term.schema.Config.initDefault();
    const sess = try term.session.Session.initWithId(allocator, 977, cfg, 80, 20, 9, 18, "synthetic", null);
    defer sess.stopAndDestroy();
    const bytes = "\rFrame: \x1b[31m1234567890\x1b[0m  data";
    for (0..100) |_| sess.processVtBytes(bytes);
    var disabled: [10]u64 = undefined;
    var enabled: [10]u64 = undefined;
    for (0..10) |trial| {
        const first_enabled = trial % 2 != 0;
        for (0..2) |phase| {
            const active = (phase == 0) == first_enabled;
            try sess.setProtocolInspection(active);
            var start: i64 = 0;
            var finish: i64 = 0;
            _ = win32.QueryPerformanceCounter(&start);
            for (0..2000) |_| sess.processVtBytes(bytes);
            _ = win32.QueryPerformanceCounter(&finish);
            const elapsed: u64 = @intCast(@max(0, finish - start));
            if (active) enabled[trial] = elapsed else disabled[trial] = elapsed;
        }
    }
    try sess.setProtocolInspection(false);
    var hz: i64 = 0;
    _ = win32.QueryPerformanceFrequency(&hz);
    try std.testing.expect(hz > 0);
    var disabled_sorted = disabled;
    var enabled_sorted = enabled;
    std.mem.sort(u64, &disabled_sorted, {}, std.sort.asc(u64));
    std.mem.sort(u64, &enabled_sorted, {}, std.sort.asc(u64));
    const disabled_median_us = (@as(f64, @floatFromInt(disabled_sorted[4] + disabled_sorted[5])) * 500_000.0) / @as(f64, @floatFromInt(hz));
    const enabled_median_us = (@as(f64, @floatFromInt(enabled_sorted[4] + enabled_sorted[5])) * 500_000.0) / @as(f64, @floatFromInt(hz));
    std.debug.print("FANO_PHASE7_INSPECTOR_BENCH mode={s} bytes_per_call={d} calls_per_trial=2000 trials=10 disabled_median_us={d:.2} enabled_median_us={d:.2} CPU-only\n", .{ @tagName(@import("builtin").mode), bytes.len, disabled_median_us, enabled_median_us });
}

test "Phase 7 bounded capture and offline replay CPU microbenchmark" {
    var chunk: [4096]u8 = @splat('x');
    chunk[4094] = '\r';
    chunk[4095] = '\n';
    var record_ticks: [10]u64 = undefined;
    var replay_ticks: [10]u64 = undefined;
    var hz: i64 = 0;
    _ = win32.QueryPerformanceFrequency(&hz);
    try std.testing.expect(hz > 0);
    for (0..10) |trial| {
        var cap = term.capture.Capture.init(std.testing.allocator, 21, @intCast(hz), 0, 80, 24);
        defer cap.deinit();
        var start: i64 = 0;
        var middle: i64 = 0;
        var finish: i64 = 0;
        _ = win32.QueryPerformanceCounter(&start);
        for (0..100) |i| cap.append(@intCast(i), &chunk);
        cap.stop();
        const file = try cap.serialize(std.testing.allocator);
        defer std.testing.allocator.free(file);
        const view = try term.capture.parse(file);
        _ = win32.QueryPerformanceCounter(&middle);
        var replay = try term.capture.OfflineReplay.init(view);
        defer replay.deinit();
        while (replay.step()) {}
        _ = win32.QueryPerformanceCounter(&finish);
        try std.testing.expectEqual(@as(u32, 100), replay.view.index);
        record_ticks[trial] = @intCast(@max(0, middle - start));
        replay_ticks[trial] = @intCast(@max(0, finish - middle));
    }
    std.mem.sort(u64, &record_ticks, {}, std.sort.asc(u64));
    std.mem.sort(u64, &replay_ticks, {}, std.sort.asc(u64));
    const record_us = @as(f64, @floatFromInt(record_ticks[4] + record_ticks[5])) * 500_000.0 / @as(f64, @floatFromInt(hz));
    const replay_us = @as(f64, @floatFromInt(replay_ticks[4] + replay_ticks[5])) * 500_000.0 / @as(f64, @floatFromInt(hz));
    std.debug.print("FANO_PHASE7_CAPTURE_REPLAY_BENCH mode={s} bytes=409600 chunks=100 trials=10 capture_serialize_validate_median_us={d:.2} isolated_replay_median_us={d:.2} CPU-only\n", .{ @tagName(@import("builtin").mode), record_us, replay_us });
}

const TestClipboardCapture = struct {
    called: bool = false,
    bytes: [256]u8 = undefined,
    len: usize = 0,
};

fn captureTestClipboard(context: ?*anyopaque, text: []const u8) bool {
    const capture: *TestClipboardCapture = @ptrCast(@alignCast(context orelse return false));
    if (text.len > capture.bytes.len) return false;
    @memcpy(capture.bytes[0..text.len], text);
    capture.len = text.len;
    capture.called = true;
    return true;
}

fn sendSemanticAt(history: *term.commands.History, terminal: c.GhosttyTerminal, session_id: u64, kind: anytype, timestamp_qpc: ?i64, has_exit_code: bool, exit_code: i32) void {
    var event: c.GhosttyTerminalSemanticPrompt = std.mem.zeroes(c.GhosttyTerminalSemanticPrompt);
    event.kind = @intCast(kind);
    event.has_exit_code = has_exit_code;
    event.exit_code = exit_code;
    history.onEventAt(terminal, session_id, &event, "C:/synthetic", timestamp_qpc);
}

fn newSemanticTestTerminal() !c.GhosttyTerminal {
    var terminal: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &terminal, 40, 8));
    return terminal;
}

fn sendAppText(app: *term.app.App, allocator: std.mem.Allocator, text: []const u8, mods: c.GhosttyMods) !void {
    const units = try std.unicode.utf8ToUtf16LeAlloc(allocator, text);
    defer allocator.free(units);
    app.dispatchKeyDown(win32.VK_PACKET, 0, false, false, units, mods);
}

const WorkspaceUiHooks = struct {
    confirmed: bool = true,
    confirm_calls: usize = 0,
    launched: bool = false,
    launch_path: [512]u8 = @splat(0),
    launch_path_len: usize = 0,
};

fn workspaceUiConfirm(context: ?*anyopaque, _: []const u8) bool {
    const hooks: *WorkspaceUiHooks = @ptrCast(@alignCast(context orelse return false));
    hooks.confirm_calls += 1;
    return hooks.confirmed;
}

fn workspaceUiSpawn(context: ?*anyopaque, path: []const u8, window_index: ?u8) bool {
    const hooks: *WorkspaceUiHooks = @ptrCast(@alignCast(context orelse return false));
    if (window_index != null or path.len > hooks.launch_path.len) return false;
    @memcpy(hooks.launch_path[0..path.len], path);
    hooks.launch_path_len = path.len;
    hooks.launched = true;
    return true;
}

test "TOML default configuration parses cleanly with zero diagnostics" {
    var cfg = term.schema.Config.initDefault();
    var diag: term.schema.DiagnosticReport = .{};
    const sample = @embedFile("default_toml_fixture");
    term.toml_loader.parseTomlIntoConfig("default.toml", sample, &cfg, &diag);

    try std.testing.expect(diag.syntax_ok);
    try std.testing.expectEqual(@as(u32, 0), diag.validation_errors);
    try std.testing.expectEqualStrings("pwsh", cfg.defaultProfile());
    try std.testing.expectEqualStrings("Cascadia Code", cfg.fontFamily());
    try std.testing.expectEqual(term.schema.BackdropMode.acrylic, cfg.backdrop_mode);
    try std.testing.expectEqual(term.schema.TitleMode.concise, cfg.title_mode);
    try std.testing.expect(cfg.findProfile("pwsh") != null);
    try std.testing.expect(cfg.findProfile("cmd") != null);
    try std.testing.expect(cfg.findProfile("git-bash") != null);
    try std.testing.expect(cfg.findProfile("msys2-bash") != null);
    try std.testing.expect(cfg.findProfile("msys2-fish") != null);
    try std.testing.expect(cfg.findProfile("wsl-bash") != null);
    try std.testing.expect(cfg.findProfile("wsl-fish") != null);
}

test "shell integration is opt-in and TOML configuration is validated" {
    var cfg = term.schema.Config.initDefault();
    try std.testing.expect(!cfg.shell_integration_enabled);
    try std.testing.expect(!cfg.shell_integration_indicators);
    try std.testing.expect(!cfg.shell_integration_command_text);
    var diag: term.schema.DiagnosticReport = .{};
    term.toml_loader.parseTomlIntoConfig("shell-integration.toml", "[shell_integration]\nenabled = true\nindicators = true\ncommand_text = true\n", &cfg, &diag);
    try std.testing.expect(!diag.hasErrors());
    try std.testing.expect(cfg.shell_integration_enabled);
    try std.testing.expect(cfg.shell_integration_indicators);
    try std.testing.expect(cfg.shell_integration_command_text);
    var bad: term.schema.DiagnosticReport = .{};
    term.toml_loader.parseTomlIntoConfig("shell-integration-bad.toml", "[shell_integration]\nenabled = \"yes\"\n", &cfg, &bad);
    try std.testing.expect(bad.hasErrors());
    var bad_indicator: term.schema.DiagnosticReport = .{};
    term.toml_loader.parseTomlIntoConfig("shell-integration-indicator-bad.toml", "[shell_integration]\nindicators = 1\n", &cfg, &bad_indicator);
    try std.testing.expect(bad_indicator.hasErrors());
}

test "command navigation actions parse and use nonconflicting defaults" {
    const actions = term.actions;
    try std.testing.expectEqual(actions.ActionId.command_previous, actions.ActionId.fromString("command_previous").?);
    try std.testing.expectEqual(actions.ActionId.command_next, actions.ActionId.fromString("command_next").?);
    try std.testing.expectEqual(actions.ActionId.command_latest, actions.ActionId.fromString("command_latest").?);
    try std.testing.expectEqual(actions.ActionId.select_command_output, actions.ActionId.fromString("select_command_output").?);
    try std.testing.expectEqual(actions.ActionId.copy_command_output, actions.ActionId.fromString("copy_command_output").?);
    try std.testing.expectEqual(actions.ActionId.copy_command_text, actions.ActionId.fromString("copy_command_text").?);
    try std.testing.expectEqual(actions.ActionId.select_command_block, actions.ActionId.fromString("select_command_block").?);
    try std.testing.expectEqual(actions.ActionId.copy_command_output, actions.ActionId.fromString(actions.ActionId.copy_command_output.toString()).?);
    for (actions.default_bindings) |binding| {
        try std.testing.expect(actions.parseChord(binding.chord) != null);
    }
    var cfg = term.schema.Config.initDefault();
    try std.testing.expectEqual(actions.ActionId.copy_command_output, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SHIFT, 'O').?);
    try std.testing.expectEqual(actions.ActionId.copy_command_text, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SHIFT, 'C').?);
    try std.testing.expectEqual(actions.ActionId.select_command_block, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SHIFT, 'B').?);
    try std.testing.expectEqual(actions.ActionId.bookmark_current_view, actions.ActionId.fromString("bookmark_current_view").?);
    try std.testing.expectEqual(actions.ActionId.bookmark_previous, actions.ActionId.fromString("bookmark_previous").?);
    try std.testing.expectEqual(actions.ActionId.open_workspace_manager, actions.ActionId.fromString("open_workspace_manager").?);
    try std.testing.expectEqual(actions.ActionId.open_workspace_manager, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SHIFT, 'Q').?);
    try std.testing.expectEqual(actions.ActionId.export_command_output, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SHIFT, 'E').?);
    try std.testing.expectEqual(actions.ActionId.export_command_block, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SHIFT, 'L').?);
    try std.testing.expectEqual(actions.ActionId.compare_command_outputs, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SHIFT, 'D').?);
    try std.testing.expectEqual(actions.ActionId.inspect_history_selection, actions.ActionId.fromString("inspect_history_selection").?);
    try std.testing.expectEqual(actions.ActionId.toggle_history_bookmarks, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SHIFT, 'J').?);
    try std.testing.expectEqual(actions.ActionId.toggle_history_output_preview, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SHIFT, 'P').?);
    try std.testing.expectEqual(actions.ActionId.mark_history_compare_anchor, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SHIFT, 'A').?);
    try std.testing.expectEqual(actions.ActionId.edit_history_bookmark_label, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SHIFT, 'N').?);
}

test "session bookmarks are bounded, deduplicate locations, navigate, label, isolate and reset" {
    const allocator = std.testing.allocator;
    var cfg = term.schema.Config.initDefault();
    cfg.scrollback_lines = 2;
    const first = try term.session.Session.initWithId(allocator, 401, cfg, 40, 8, 9, 18, "cmd", null);
    defer first.stopAndDestroy();
    const second = try term.session.Session.initWithId(allocator, 402, cfg, 40, 8, 9, 18, "cmd", null);
    defer second.stopAndDestroy();

    var newest_id: u64 = 0;
    const overlong: [term.bookmarks.LabelCapacity + 1]u8 = @splat('x');
    {
        first.mutex.lock();
        defer first.mutex.unlock();
        var last_id: ?u64 = null;
        const capacity = term.bookmarks.Capacity;
        for (0..capacity) |x| {
            last_id = first.addBookmarkAtScreenPointLocked(.{ .x = @intCast(x), .y = 0 }, null, "mark");
            try std.testing.expect(last_id != null);
        }
        const duplicate = first.addBookmarkAtScreenPointLocked(.{ .x = @intCast(capacity - 1), .y = 0 }, 77, "renamed");
        try std.testing.expectEqual(last_id, duplicate);
        try std.testing.expectEqual(capacity, first.bookmarks.len);
        try std.testing.expectEqual(@as(u64, 1), first.bookmarks.items[0].id);
        newest_id = first.bookmarks.items[first.bookmarks.len - 1].id;
        try std.testing.expectEqual(@as(?u64, 77), first.bookmarks.items[first.bookmarks.len - 1].command_id);
        const invalid_utf8 = [_]u8{0xff};
        try std.testing.expect(first.addBookmarkAtScreenPointLocked(.{ .x = 0, .y = 1 }, null, &invalid_utf8) == null);
        try std.testing.expect(first.addBookmarkAtScreenPointLocked(.{ .x = 0, .y = 1 }, null, &overlong) == null);
        try std.testing.expect(first.addBookmarkAtScreenPointLocked(.{ .x = 32, .y = 0 }, null, "evict") != null);
        try std.testing.expectEqual(capacity, first.bookmarks.len);
        try std.testing.expectEqual(@as(u64, 2), first.bookmarks.items[0].id);
    }

    try std.testing.expect(first.setBookmarkLabel(newest_id, "latest build"));
    try std.testing.expect(!first.setBookmarkLabel(newest_id, &overlong));
    try std.testing.expectEqual(@as(usize, 0), second.bookmarkCount());
    try std.testing.expect(first.navigateBookmark(.previous));
    try std.testing.expectEqual(@as(?usize, 30), first.bookmarks.cursor);
    try std.testing.expect(first.navigateBookmark(.next));
    try std.testing.expectEqual(@as(?usize, 31), first.bookmarks.cursor);
    try std.testing.expect(first.removeCurrentBookmark());
    try std.testing.expectEqual(@as(usize, 31), first.bookmarkCount());

    const before_reset_id = first.createBookmarkAtViewport("before reset") orelse return error.BookmarkCreationFailed;
    first.processVtBytes("\x1bc");
    try std.testing.expectEqual(@as(usize, 0), first.bookmarkCount());
    const after_reset_id = first.createBookmarkAtViewport("after reset") orelse return error.BookmarkCreationFailed;
    try std.testing.expect(after_reset_id > before_reset_id);

    second.mutex.lock();
    {
        defer second.mutex.unlock();
        _ = second.addBookmarkAtScreenPointLocked(.{ .x = 7, .y = 1 }, null, "later");
        _ = second.addBookmarkAtScreenPointLocked(.{ .x = 2, .y = 0 }, null, "earlier");
        try std.testing.expect(second.bookmarks.len == 2);
        var first_point: c.GhosttyPointCoordinate = undefined;
        try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(second.bookmarks.items[0].location, c.GHOSTTY_POINT_TAG_SCREEN, &first_point));
        try std.testing.expectEqual(@as(u32, 0), first_point.y);
        try std.testing.expectEqual(@as(u16, 2), first_point.x);
    }
    second.resizeTerminal(80, 8, 9, 18);
    try std.testing.expect(c.ghostty_tracked_grid_ref_has_value(second.bookmarks.items[0].location));
    second.processVtBytes("\x1bc");
    try std.testing.expectEqual(@as(usize, 0), second.bookmarkCount());

    const eviction = try term.session.Session.initWithId(allocator, 403, cfg, 40, 4, 9, 18, "cmd", null);
    defer eviction.stopAndDestroy();
    eviction.processVtBytes("line one\r\nline two\r\nline three\r\nline four\r\nline five\r\nline six\r\n");
    eviction.mutex.lock();
    var cursor_y: u16 = 0;
    _ = c.ghostty_terminal_get(eviction.term, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y, &cursor_y);
    _ = eviction.addBookmarkAtScreenPointLocked(.{ .x = 0, .y = cursor_y }, null, "old");
    const old_ref = eviction.bookmarks.items[0].location;
    eviction.mutex.unlock();
    for (0..4096) |_| eviction.processVtBytes("forced bookmark scrollback eviction\r\n");
    const old_location_valid = c.ghostty_tracked_grid_ref_has_value(old_ref);
    try std.testing.expect(!old_location_valid);
    eviction.mutex.lock();
    eviction.bookmarks.cursor = null;
    eviction.mutex.unlock();
    const navigated = eviction.navigateBookmark(.previous);
    try std.testing.expect(!navigated);
    try std.testing.expectEqual(@as(usize, 0), eviction.bookmarkCount());
    eviction.processVtBytes("\x1b[?1049h");
    try std.testing.expect(eviction.createBookmarkAtViewport("alternate") == null);
}

test "command history keyboard filters records and selects the explicit command output" {
    const allocator = std.testing.allocator;
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const sess = try term.session.Session.initWithId(allocator, 990, cfg, 32, 8, 9, 18, "cmd", null);
    var tabs = term.manager.TabManager.init(allocator);
    defer tabs.deinit();
    _ = try tabs.registerInitialSession(sess);
    var renderer = try term.renderer.Renderer.init(allocator);
    defer renderer.deinit();
    var app: term.app.App = .{ .allocator = allocator, .io = undefined, .cfg = cfg, .renderer = renderer, .tabs = tabs, .launch_info = undefined, .metrics = undefined };

    sess.processVtBytes("\x1b]133;A\x07p$ \x1b]133;B\x07\x1b]133;C\x07first output unique\r\n\x1b]133;D;0\x07");
    sess.processVtBytes("\x1b]133;A\x07p$ \x1b]133;B\x07\x1b]133;C\x07second output unique\r\n\x1b]133;D;5\x07");
    sess.mutex.lock();
    const first_id = sess.commands.?.records[0].id;
    const second_id = sess.commands.?.records[1].id;
    @memcpy(sess.commands.?.records[0].text[0..5], "first");
    sess.commands.?.records[0].text_len = 5;
    @memcpy(sess.commands.?.records[1].text[0..6], "second");
    sess.commands.?.records[1].text_len = 6;
    sess.mutex.unlock();

    app.handleAction(.open_command_history);
    try std.testing.expectEqual(term.app.ModalKind.command_history, app.modal_kind);
    try std.testing.expectEqual(sess.id, app.history_session_id);
    const filter = [_]u16{ 's', 'e', 'c', 'o', 'n', 'd' };
    app.dispatchKeyDown('S', 0, false, false, &filter, 0);
    try std.testing.expectEqual(@as(?u64, second_id), app.history_selected_id);
    app.dispatchKeyDown('I', 0, false, false, &.{}, c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SHIFT);
    var modal_rows: [16]term.renderer.ModalItemDraw = undefined;
    var modal_text: [16][128]u8 = undefined;
    var modal_badges: [16][48]u8 = undefined;
    var modal_title: [96]u8 = undefined;
    var modal_subtitle: [160]u8 = undefined;
    var modal_footer: [128]u8 = undefined;
    const inspection = app.buildModalOverlayParams(&modal_rows, &modal_text, &modal_badges, &modal_title, &modal_subtitle, &modal_footer).?;
    try std.testing.expectEqual(@as(usize, 7), inspection.items.len);
    try std.testing.expect(std.mem.indexOf(u8, inspection.items[3].text_utf8, "Reported status") != null);
    try std.testing.expect(std.mem.indexOf(u8, inspection.items[3].text_utf8, "PowerShell uses 0/1") != null);
    try std.testing.expect(std.mem.indexOf(u8, inspection.items[0].text_utf8, "second") != null);
    try std.testing.expect(std.mem.indexOf(u8, inspection.items[3].text_utf8, "5") != null);
    try std.testing.expect(std.mem.indexOf(u8, inspection.items[5].text_utf8, "available") != null);
    app.dispatchKeyDown(term.win32.VK_BACK, 0, false, false, &.{}, 0);
    app.dispatchKeyDown('O', 0, false, false, &.{}, c.GHOSTTY_MODS_CTRL);
    const selected = term.selection.activeSelectionText(sess) orelse return error.MissingHistorySelection;
    defer allocator.free(selected);
    try std.testing.expect(std.mem.indexOf(u8, selected, "second output unique") != null);
    try std.testing.expect(std.mem.indexOf(u8, selected, "first output unique") == null);

    try std.testing.expect(term.selection.selectCommandOutputById(sess, first_id));
    const first_selected = term.selection.activeSelectionText(sess) orelse return error.MissingFirstHistorySelection;
    defer allocator.free(first_selected);
    try std.testing.expect(std.mem.indexOf(u8, first_selected, "first output unique") != null);
    app.history_session_id = 123456;
    app.history_selected_id = second_id;
    app.dispatchKeyDown('O', 0, false, false, &.{}, c.GHOSTTY_MODS_CTRL);
    const after_invalid_session = term.selection.activeSelectionText(sess) orelse return error.MissingSelectionAfterInvalidSession;
    defer allocator.free(after_invalid_session);
    try std.testing.expectEqualStrings(first_selected, after_invalid_session);
    app.dispatchKeyDown(term.win32.VK_ESCAPE, 0, false, false, &.{}, 0);
    try std.testing.expectEqual(term.app.ModalKind.none, app.modal_kind);
}

test "workspace TOML parses validates and round trips nested Unicode layouts" {
    const ws_mod = term.workspace;
    const source =
        "[workspace]\nversion=1\nname=\"研究\"\n" ++
        "[[windows]]\nwidth=1080\nheight=660\nmaximized=false\n" ++
        "[[tabs]]\nwindow=0\nroot=0\nfocused_pane=1\nlabel=\"build 東京\"\n" ++
        "[[panes]]\ntab=0\nprofile=\"pwsh\"\ncwd=\"C:\\\\src\\\\one\"\n" ++
        "[[panes]]\ntab=0\nprofile=\"wsl-fish\"\ncwd=\"/home/東京\"\n" ++
        "[[nodes]]\ntab=0\nkind=\"split\"\naxis=\"vertical\"\nratio=0.4\nfirst=1\nsecond=2\n" ++
        "[[nodes]]\ntab=0\nkind=\"leaf\"\npane=0\n" ++
        "[[nodes]]\ntab=0\nkind=\"leaf\"\npane=1\n" ++
        "[selection]\nwindow=0\ntab=0\n";
    var parsed = try ws_mod.parse(std.testing.allocator, source);
    try std.testing.expectEqualStrings("研究", parsed.nameSlice());
    try std.testing.expectEqual(@as(usize, 2), parsed.pane_count);
    try std.testing.expectEqualStrings("/home/東京", parsed.panes[1].cwdSlice());
    const encoded = try ws_mod.serialize(std.testing.allocator, &parsed);
    defer std.testing.allocator.free(encoded);
    const reparsed = try ws_mod.parse(std.testing.allocator, encoded);
    try std.testing.expectEqualStrings(parsed.nameSlice(), reparsed.nameSlice());
    try std.testing.expectEqual(parsed.nodes[0].ratio, reparsed.nodes[0].ratio);

    parsed.nodes[0].first = 0;
    try std.testing.expectError(error.InvalidWorkspace, parsed.validate());
    var relative_path = try ws_mod.parse(std.testing.allocator, source);
    @memcpy(relative_path.panes[0].cwd[0..8], "relative");
    relative_path.panes[0].cwd_len = 8;
    try relative_path.validate();
    try std.testing.expect(!ws_mod.validWorkspaceName("../escape"));
    try std.testing.expect(!ws_mod.validWorkspaceName("CON"));
}

test "workspace window projection keeps the selected window topology and identities declarative" {
    const source =
        "[workspace]\nversion=1\nname=\"Multi\"\n" ++
        "[[windows]]\nwidth=1200\nheight=800\nmaximized=false\n" ++
        "[[windows]]\nwidth=1440\nheight=900\nmaximized=true\n" ++
        "[[tabs]]\nwindow=0\nroot=0\nfocused_pane=1\nlabel=\"build\"\n" ++
        "[[tabs]]\nwindow=1\nroot=3\nfocused_pane=2\nlabel=\"research\"\n" ++
        "[[panes]]\ntab=0\nprofile=\"pwsh\"\ncwd=\"C:\\\\work\"\n" ++
        "[[panes]]\ntab=0\nprofile=\"cmd\"\n" ++
        "[[panes]]\ntab=1\nprofile=\"wsl-fish\"\ncwd=\"/home/research\"\n" ++
        "[[nodes]]\ntab=0\nkind=\"split\"\naxis=\"vertical\"\nratio=0.35\nfirst=1\nsecond=2\n" ++
        "[[nodes]]\ntab=0\nkind=\"leaf\"\npane=0\n" ++
        "[[nodes]]\ntab=0\nkind=\"leaf\"\npane=1\n" ++
        "[[nodes]]\ntab=1\nkind=\"leaf\"\npane=2\n" ++
        "[selection]\nwindow=1\ntab=1\n";
    const full = try term.workspace.parse(std.testing.allocator, source);
    const first = try full.projectWindow(0);
    try std.testing.expectEqual(@as(u8, 1), first.window_count);
    try std.testing.expectEqual(@as(u8, 1), first.tab_count);
    try std.testing.expectEqual(@as(u8, 2), first.pane_count);
    try std.testing.expectEqual(@as(u8, 1), first.tabs[0].focused_pane);
    try std.testing.expectEqualStrings("build", first.tabs[0].labelSlice());
    try std.testing.expectEqual(@as(u16, 1200), first.windows[0].width);
    try std.testing.expectEqual(@as(f32, 0.35), first.nodes[0].ratio);
    const second = try full.projectWindow(1);
    try std.testing.expectEqual(@as(u8, 1), second.window_count);
    try std.testing.expectEqual(@as(u8, 1), second.pane_count);
    try std.testing.expectEqual(@as(u16, 1440), second.windows[0].width);
    try std.testing.expect(second.windows[0].maximized);
    try std.testing.expectEqualStrings("wsl-fish", second.panes[0].profileSlice());
    try std.testing.expectEqualStrings("research", second.tabs[0].labelSlice());
    try std.testing.expectError(error.InvalidWorkspace, full.projectWindow(2));
    var replacement = second;
    replacement.windows[0].width = 1600;
    const replaced = try full.replaceWindow(1, &replacement);
    try std.testing.expectEqual(@as(u8, 2), replaced.window_count);
    try std.testing.expectEqual(@as(u16, 1200), replaced.windows[0].width);
    try std.testing.expectEqual(@as(u16, 1600), replaced.windows[1].width);
    try std.testing.expectEqual(@as(u8, 3), replaced.pane_count);
    try std.testing.expectEqualStrings("research", replaced.tabs[1].labelSlice());
}

test "workspace path forms support relative bases and explicit WSL and MSYS mappings" {
    try std.testing.expect(term.workspace.isRelativeWorkspacePath("../src/project"));
    try std.testing.expect(!term.workspace.isRelativeWorkspacePath("C:relative"));
    try std.testing.expect(!term.workspace.isRelativeWorkspacePath("/home/user"));
    try std.testing.expect(term.workspace.validWorkspacePath("./project"));
    const msys = term.env_paths.toWindowsPath("/c/Users/TestUser/project", .{ .kind = .msys2 });
    try std.testing.expect(msys.ok);
    try std.testing.expectEqualStrings("C:\\Users\\TestUser\\project", msys.path());
    const wsl = term.env_paths.toWslPath("D:\\research\\data", .{ .kind = .wsl });
    try std.testing.expect(wsl.ok);
    try std.testing.expectEqualStrings("/mnt/d/research/data", wsl.path());
    const ambiguous = term.env_paths.toWindowsPath("/usr/local", .{ .kind = .msys2 });
    try std.testing.expect(!ambiguous.ok);
}

test "workspace capture stores layout, profile names, focus and labels without runtime IDs" {
    const allocator = std.testing.allocator;
    const cfg = term.schema.Config.initDefault();
    var manager = term.manager.TabManager.init(allocator);
    defer manager.deinit();
    const first_id = manager.allocSessionId();
    const first = try term.session.Session.initWithId(allocator, first_id, cfg, 40, 10, 9, 18, "pwsh", null);
    _ = try manager.registerInitialSession(first);
    const second_id = manager.allocSessionId();
    const second = try term.session.Session.initWithId(allocator, second_id, cfg, 40, 10, 9, 18, "cmd", null);
    _ = try manager.splitFocusedPane(&cfg, .vertical, second);
    manager.tabs.items[0].setCustomName("Research 🧪");
    const captured = try term.workspace.capture(allocator, &manager, "Workspace λ", 1440, 900, false);
    try std.testing.expectEqual(@as(usize, 2), captured.pane_count);
    try std.testing.expectEqual(@as(u8, 1), captured.tabs[0].focused_pane);
    try std.testing.expectEqualStrings("Research 🧪", captured.tabs[0].labelSlice());
    try std.testing.expectEqualStrings("cmd", captured.panes[1].profileSlice());
    try std.testing.expectEqual(captured.nodes[0].first, 1);
    try std.testing.expectEqual(captured.nodes[0].second, 2);
}

test "workspace rejects unsupported versions and executable content" {
    const ws_mod = term.workspace;
    const unsupported = "[workspace]\nversion=2\nname=\"x\"\n";
    try std.testing.expectError(error.UnsupportedVersion, ws_mod.parse(std.testing.allocator, unsupported));
    const startup =
        "startup_commands=[]\n[workspace]\nversion=1\nname=\"x\"\n" ++
        "[[windows]]\nwidth=1080\nheight=660\nmaximized=false\n" ++
        "[[tabs]]\nwindow=0\nroot=0\nfocused_pane=0\n" ++
        "[[panes]]\ntab=0\nprofile=\"pwsh\"\n" ++
        "[[nodes]]\ntab=0\nkind=\"leaf\"\npane=0\n" ++
        "[selection]\nwindow=0\ntab=0\n";
    try std.testing.expectError(error.CommandsNotSupported, ws_mod.parse(std.testing.allocator, startup));
    const nested_environment =
        "[workspace]\nversion=1\nname=\"x\"\n" ++
        "[[windows]]\nwidth=1080\nheight=660\nmaximized=false\n" ++
        "[[tabs]]\nwindow=0\nroot=0\nfocused_pane=0\n" ++
        "[[panes]]\ntab=0\nprofile=\"pwsh\"\nenvironment={TOKEN=\"secret\"}\n" ++
        "[[nodes]]\ntab=0\nkind=\"leaf\"\npane=0\n" ++
        "[selection]\nwindow=0\ntab=0\n";
    try std.testing.expectError(error.CommandsNotSupported, ws_mod.parse(std.testing.allocator, nested_environment));
    const window_environment =
        "[workspace]\nversion=1\nname=\"x\"\n" ++
        "[[windows]]\nwidth=1080\nheight=660\nmaximized=false\nenvironment={TOKEN=\"secret\"}\n" ++
        "[[tabs]]\nwindow=0\nroot=0\nfocused_pane=0\n" ++
        "[[panes]]\ntab=0\nprofile=\"pwsh\"\n" ++
        "[[nodes]]\ntab=0\nkind=\"leaf\"\npane=0\n" ++
        "[selection]\nwindow=0\ntab=0\n";
    try std.testing.expectError(error.CommandsNotSupported, ws_mod.parse(std.testing.allocator, window_environment));
}

test "named workspace store is bounded, case insensitive and isolated" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/named-workspaces", .{temporary.sub_path});
    defer allocator.free(root);
    var store = try term.workspace_store.Store.init(allocator, std.testing.io, root, true);
    defer store.deinit();

    const source =
        "[workspace]\nversion=1\nname=\"Research\"\n" ++
        "[[windows]]\nwidth=1080\nheight=660\nmaximized=false\n" ++
        "[[tabs]]\nwindow=0\nroot=0\nfocused_pane=0\n" ++
        "[[panes]]\ntab=0\nprofile=\"pwsh\"\n" ++
        "[[nodes]]\ntab=0\nkind=\"leaf\"\npane=0\n" ++
        "[selection]\nwindow=0\ntab=0\n";
    const initial = try term.workspace.parse(allocator, source);
    try store.saveNew("研究", &initial);
    try std.testing.expectError(error.NameAlreadyExists, store.saveNew("研究", &initial));
    try store.saveNew("Project", &initial);
    try std.testing.expectError(error.NameAlreadyExists, store.saveNew("project", &initial));
    try store.saveNew("Suffix 0", &initial);
    try store.saveNew("Suffix 1", &initial);
    try std.testing.expectError(error.InvalidName, store.saveNew("../escape", &initial));
    try std.testing.expectError(error.InvalidName, store.saveNew("CON", &initial));

    var loaded = try store.open("研究");
    try std.testing.expectEqualStrings("研究", loaded.nameSlice());
    try store.duplicate("研究", "Research copy");
    try store.rename("Research copy", "Renamed");
    try std.testing.expectError(error.NameAlreadyExists, store.rename("Renamed", "PROJECT"));

    var updated = initial;
    updated.windows[0].width = 1440;
    try store.update("研究", &updated);
    loaded = try store.open("研究");
    try std.testing.expectEqual(@as(u16, 1440), loaded.windows[0].width);
    const project_snapshot = try store.openSnapshot("Project");
    var concurrent_value = initial;
    concurrent_value.windows[0].height = 920;
    try concurrent_value.setName("Project");
    const external_bytes = try term.workspace.serialize(allocator, &concurrent_value);
    defer allocator.free(external_bytes);
    const external_path = try store.pathForName("Project");
    defer allocator.free(external_path);
    // Nonparticipating writer bypasses the Fano mutex between snapshot and use.
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = external_path, .data = external_bytes });
    try std.testing.expectError(error.ConcurrentChange, store.updateIfUnchanged("Project", &initial, project_snapshot.fingerprint));
    try std.testing.expectError(error.ConcurrentChange, store.deleteIfUnchanged("Project", project_snapshot.fingerprint));
    try std.testing.expectError(error.ConcurrentChange, store.renameIfUnchanged("Project", "Raced rename", project_snapshot.fingerprint));
    try std.testing.expectError(error.ConcurrentChange, store.duplicateIfUnchanged("Project", "Raced copy", project_snapshot.fingerprint));

    const malformed_path = try std.fmt.allocPrint(allocator, "{s}/Broken.toml", .{root});
    defer allocator.free(malformed_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = malformed_path, .data = "not = [valid" });
    const entries = try store.list();
    defer store.freeList(entries);
    var saw_unicode = false;
    var saw_malformed = false;
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.name, "研究")) saw_unicode = !entry.malformed;
        if (std.mem.eql(u8, entry.name, "Broken")) saw_malformed = entry.malformed;
    }
    try std.testing.expect(saw_unicode);
    try std.testing.expect(saw_malformed);

    try store.delete("研究");
    try store.delete("Project");
    try store.delete("Suffix 0");
    try store.delete("Suffix 1");
    try store.delete("Renamed");
    try std.testing.expectError(error.NotFound, store.open("研究"));
}

test "named workspace store refuses creation beyond its configured entry limit" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/workspace-capacity", .{temporary.sub_path});
    defer allocator.free(root);
    var store = try term.workspace_store.Store.init(allocator, std.testing.io, root, true);
    defer store.deinit();

    const source =
        "[workspace]\nversion=1\nname=\"Base\"\n" ++
        "[[windows]]\nwidth=1080\nheight=660\nmaximized=false\n" ++
        "[[tabs]]\nwindow=0\nroot=0\nfocused_pane=0\n" ++
        "[[panes]]\ntab=0\nprofile=\"cmd\"\n" ++
        "[[nodes]]\ntab=0\nkind=\"leaf\"\npane=0\n" ++
        "[selection]\nwindow=0\ntab=0\n";
    const ws = try term.workspace.parse(allocator, source);
    for (0..term.workspace_store.MaxWorkspaces) |index| {
        const name = try std.fmt.allocPrint(allocator, "Workspace {d}", .{index});
        defer allocator.free(name);
        store.saveNew(name, &ws) catch |err| {
            std.debug.print("workspace capacity test failed at index {d} ({s}): {s}\n", .{ index, name, @errorName(err) });
            return err;
        };
    }
    try std.testing.expectError(error.TooManyWorkspaces, store.saveNew("Overflow", &ws));
    const entries = try store.list();
    defer store.freeList(entries);
    try std.testing.expectEqual(term.workspace_store.MaxWorkspaces, entries.len);
}

test "workspace manager filters, saves, duplicates, renames, updates, deletes and opens by stable name" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/workspace-ui", .{temporary.sub_path});
    defer allocator.free(root);

    const cfg = term.schema.Config.initDefault();
    const session_id = 998;
    const session = try term.session.Session.initWithId(allocator, session_id, cfg, 40, 10, 9, 18, "cmd", null);
    var tabs = term.manager.TabManager.init(allocator);
    defer tabs.deinit();
    _ = try tabs.registerInitialSession(session);
    var renderer = try term.renderer.Renderer.init(allocator);
    defer renderer.deinit();
    var app: term.app.App = .{ .allocator = allocator, .io = std.testing.io, .cfg = cfg, .renderer = renderer, .tabs = tabs, .launch_info = undefined, .metrics = .{ .allocator = allocator } };
    var hooks: WorkspaceUiHooks = .{};
    app.setWorkspaceConfirmHandlerForTesting(&hooks, workspaceUiConfirm);
    app.setWorkspaceSpawnHandlerForTesting(&hooks, workspaceUiSpawn);

    try app.openWorkspaceManagerAt(root);
    try std.testing.expectEqual(term.app.ModalKind.workspace_manager, app.modal_kind);
    var rows: [16]term.renderer.ModalItemDraw = undefined;
    var text: [16][128]u8 = undefined;
    var badges: [16][48]u8 = undefined;
    var title: [96]u8 = undefined;
    var subtitle: [160]u8 = undefined;
    var footer: [128]u8 = undefined;
    const empty = app.buildModalOverlayParams(&rows, &text, &badges, &title, &subtitle, &footer).?;
    try std.testing.expectEqual(@as(usize, 0), empty.items.len);

    app.dispatchKeyDown('N', 0, false, false, &.{}, c.GHOSTTY_MODS_CTRL);
    try sendAppText(&app, allocator, "Project", 0);
    app.dispatchKeyDown(win32.VK_RETURN, 0, false, false, &.{}, 0);
    try std.testing.expectEqualStrings("Project", app.selectedWorkspaceName().?);
    app.dispatchKeyDown('N', 0, false, false, &.{}, c.GHOSTTY_MODS_CTRL);
    try sendAppText(&app, allocator, "Research λ", 0);
    app.dispatchKeyDown(win32.VK_RETURN, 0, false, false, &.{}, 0);
    try std.testing.expectEqualStrings("Research λ", app.selectedWorkspaceName().?);

    app.dispatchKeyDown(win32.VK_ESCAPE, 0, false, false, &.{}, 0);
    try app.openWorkspaceManagerAt(root);
    try sendAppText(&app, allocator, "Research", 0);
    const filtered = app.buildModalOverlayParams(&rows, &text, &badges, &title, &subtitle, &footer).?;
    try std.testing.expectEqual(@as(usize, 1), filtered.items.len);
    try std.testing.expectEqualStrings("Research λ", filtered.items[0].text_utf8);
    app.dispatchKeyDown(win32.VK_BACK, 0, false, false, &.{}, c.GHOSTTY_MODS_CTRL);
    app.dispatchKeyDown(win32.VK_DOWN, 0, false, false, &.{}, 0);
    try std.testing.expectEqualStrings("Research λ", app.selectedWorkspaceName().?);

    app.dispatchKeyDown('D', 0, false, false, &.{}, c.GHOSTTY_MODS_CTRL);
    app.dispatchKeyDown(win32.VK_RETURN, 0, false, false, &.{}, 0);
    try std.testing.expectEqualStrings("Research λ copy", app.selectedWorkspaceName().?);
    app.dispatchKeyDown('R', 0, false, false, &.{}, c.GHOSTTY_MODS_CTRL);
    app.dispatchKeyDown(win32.VK_BACK, 0, false, false, &.{}, c.GHOSTTY_MODS_CTRL);
    try sendAppText(&app, allocator, "Renamed", 0);
    app.dispatchKeyDown(win32.VK_RETURN, 0, false, false, &.{}, 0);
    try std.testing.expectEqualStrings("Renamed", app.selectedWorkspaceName().?);

    app.dispatchKeyDown(win32.VK_DELETE, 0, false, false, &.{}, 0);
    try std.testing.expectEqual(@as(usize, 1), hooks.confirm_calls);
    try std.testing.expectEqualStrings("Project", app.selectedWorkspaceName().?);
    app.dispatchKeyDown('U', 0, false, false, &.{}, c.GHOSTTY_MODS_CTRL);
    try std.testing.expectEqual(@as(usize, 2), hooks.confirm_calls);
    const opened_before = hooks.launched;
    app.dispatchKeyDown(win32.VK_RETURN, 0, false, false, &.{}, 0);
    try std.testing.expect(!opened_before and hooks.launched);
    try std.testing.expectEqualStrings("Project", hooks.launch_path[0..hooks.launch_path_len]);

    app.dispatchKeyDown(win32.VK_ESCAPE, 0, false, false, &.{}, 0);
    try std.testing.expectEqual(term.app.ModalKind.none, app.modal_kind);
}

test "workspace deterministic preparation workload reports bounded CPU costs" {
    const allocator = std.testing.allocator;
    const source =
        "[workspace]\nversion=1\nname=\"Synthetic\"\n" ++
        "[[windows]]\nwidth=1080\nheight=660\nmaximized=false\n" ++
        "[[tabs]]\nwindow=0\nroot=0\nfocused_pane=1\nlabel=\"work\"\n" ++
        "[[panes]]\ntab=0\nprofile=\"pwsh\"\ncwd=\"C:\\\\work\"\n" ++
        "[[panes]]\ntab=0\nprofile=\"wsl-fish\"\ncwd=\"/home/research\"\n" ++
        "[[nodes]]\ntab=0\nkind=\"split\"\naxis=\"vertical\"\nratio=0.5\nfirst=1\nsecond=2\n" ++
        "[[nodes]]\ntab=0\nkind=\"leaf\"\npane=0\n" ++
        "[[nodes]]\ntab=0\nkind=\"leaf\"\npane=1\n" ++
        "[selection]\nwindow=0\ntab=0\n";
    const parsed = try term.workspace.parse(allocator, source);
    var frequency: i64 = 0;
    var begin: i64 = 0;
    var finish: i64 = 0;
    if (win32.QueryPerformanceFrequency(&frequency) == 0 or frequency <= 0 or win32.QueryPerformanceCounter(&begin) == 0) return;
    for (0..100) |_| _ = try term.workspace.parse(allocator, source);
    _ = win32.QueryPerformanceCounter(&finish);
    const parse_us = (@as(f64, @floatFromInt(finish - begin)) * 1_000_000.0) / @as(f64, @floatFromInt(frequency)) / 100.0;
    _ = win32.QueryPerformanceCounter(&begin);
    for (0..100) |_| {
        const serialized = try term.workspace.serialize(allocator, &parsed);
        allocator.free(serialized);
    }
    _ = win32.QueryPerformanceCounter(&finish);
    const serialize_us = (@as(f64, @floatFromInt(finish - begin)) * 1_000_000.0) / @as(f64, @floatFromInt(frequency)) / 100.0;
    _ = win32.QueryPerformanceCounter(&begin);
    for (0..10_000) |_| try parsed.validate();
    _ = win32.QueryPerformanceCounter(&finish);
    const validate_us = (@as(f64, @floatFromInt(finish - begin)) * 1_000_000.0) / @as(f64, @floatFromInt(frequency)) / 10_000.0;
    std.debug.print("FANO_WORKSPACE_PREP bytes={d} tabs={d} panes={d} parse_us={d} serialize_us={d} validate_us={d} model_bytes={d} CPU-only\n", .{
        source.len,
        parsed.tab_count,
        parsed.pane_count,
        parse_us,
        serialize_us,
        validate_us,
        @sizeOf(term.workspace.Workspace),
    });

    var four = parsed;
    four.window_count = 4;
    four.tab_count = 4;
    four.pane_count = 5;
    four.node_count = 6;
    for (1..4) |window_index| {
        four.tabs[window_index] = .{
            .window_index = @intCast(window_index),
            .root_node = @intCast(window_index + 2),
            .focused_pane = @intCast(window_index + 1),
        };
        four.panes[window_index + 1] = .{
            .tab_index = @intCast(window_index),
            .profile_len = 3,
        };
        @memcpy(four.panes[window_index + 1].profile[0..3], "cmd");
        four.nodes[window_index + 2] = .{
            .kind = .leaf,
            .tab_index = @intCast(window_index),
            .pane_index = @intCast(window_index + 1),
        };
    }
    try four.validate();
    const four_source = try term.workspace.serialize(allocator, &four);
    defer allocator.free(four_source);
    _ = try term.workspace.parse(allocator, four_source);

    _ = win32.QueryPerformanceCounter(&begin);
    for (0..100) |_| _ = try term.workspace.parse(allocator, four_source);
    _ = win32.QueryPerformanceCounter(&finish);
    const four_parse_us = (@as(f64, @floatFromInt(finish - begin)) * 1_000_000.0) / @as(f64, @floatFromInt(frequency)) / 100.0;
    _ = win32.QueryPerformanceCounter(&begin);
    for (0..100) |_| {
        const serialized = try term.workspace.serialize(allocator, &four);
        allocator.free(serialized);
    }
    _ = win32.QueryPerformanceCounter(&finish);
    const four_serialize_us = (@as(f64, @floatFromInt(finish - begin)) * 1_000_000.0) / @as(f64, @floatFromInt(frequency)) / 100.0;
    _ = win32.QueryPerformanceCounter(&begin);
    for (0..10_000) |_| try four.validate();
    _ = win32.QueryPerformanceCounter(&finish);
    const four_validate_us = (@as(f64, @floatFromInt(finish - begin)) * 1_000_000.0) / @as(f64, @floatFromInt(frequency)) / 10_000.0;
    var projection_checksum: usize = 0;
    _ = win32.QueryPerformanceCounter(&begin);
    for (0..1_000) |_| {
        for (0..four.window_count) |window_index| {
            const projected = try four.projectWindow(@intCast(window_index));
            projection_checksum +%= projected.pane_count + projected.tab_count + projected.node_count;
        }
    }
    _ = win32.QueryPerformanceCounter(&finish);
    const project_four_windows_us = (@as(f64, @floatFromInt(finish - begin)) * 1_000_000.0) / @as(f64, @floatFromInt(frequency)) / 1_000.0;
    std.debug.print("FANO_WORKSPACE_MULTI_PREP bytes={d} windows={d} tabs={d} panes={d} parse_us={d} serialize_us={d} validate_us={d} four_window_projection_us={d} iterations=1000 projection_checksum={d} model_bytes={d} CPU-only\n", .{
        four_source.len,
        four.window_count,
        four.tab_count,
        four.pane_count,
        four_parse_us,
        four_serialize_us,
        four_validate_us,
        project_four_windows_us,
        projection_checksum,
        @sizeOf(term.workspace.Workspace),
    });
}

test "observed command duration formatting handles missing zero and bounded QPC values" {
    var out: [48]u8 = undefined;
    try std.testing.expectEqualStrings("unavailable", term.app.formatObservedDuration(null, 10_000_000, &out));
    try std.testing.expectEqualStrings("unavailable", term.app.formatObservedDuration(100, 0, &out));
    try std.testing.expectEqualStrings("0 ms", term.app.formatObservedDuration(0, 10_000_000, &out));
    try std.testing.expectEqualStrings("100 ms", term.app.formatObservedDuration(1_000_000, 10_000_000, &out));
    try std.testing.expectEqualStrings("1s 250ms", term.app.formatObservedDuration(12_500_000, 10_000_000, &out));
    try std.testing.expectEqualStrings("unavailable", term.app.formatObservedDuration(@as(u64, std.math.maxInt(i64)) - 1, std.math.maxInt(i64), &out));
}

test "TOML valid overrides, BOM stripping, named profiles, and env table" {
    var cfg = term.schema.Config.initDefault();
    var diag: term.schema.DiagnosticReport = .{};
    const doc =
        "\xEF\xBB\xBF" ++
        \\default_profile = "cmd"
        \\working_directory = "C:\\Temp\\Café"
        \\
        \\[terminal]
        \\conpty_backend = "preview"
        \\scrollback_lines = 25000
        \\
        \\[font]
        \\family = "JetBrainsMono Nerd Font"
        \\fallback = "Segoe UI Symbol"
        \\size = 12.5
        \\weight = "semibold"
        \\ligatures = false
        \\
        \\[cursor]
        \\color = "#FFAA00"
        \\
        \\[colors]
        \\foreground = "#E1E2E3"
        \\background = "#101216"
        \\selection_background = "#224466"
        \\selection_foreground = "#FFFFFF"
        \\
        \\[window]
        \\backdrop = "mica"
        \\background_opacity = 0.85
        \\padding_x = 12
        \\padding_y = 10
        \\title_bar_height = 30
        \\control_style = "square"
        \\title_mode = "shell_cwd"
        \\
        \\[env]
        \\CUSTOM_ONE = "value_one"
        \\
        \\[profiles.custom-bash]
        \\shell = "git-bash"
        \\args = ["--noprofile", "--norc"]
        \\working_directory = "C:\\Projects"
        \\
        \\[profiles.custom-bash.env]
        \\PROFILE_ENV = "42"
        \\
        ;
    term.toml_loader.parseTomlIntoConfig("valid.toml", doc, &cfg, &diag);

    try std.testing.expect(diag.syntax_ok);
    try std.testing.expectEqual(@as(u32, 0), diag.validation_errors);
    try std.testing.expectEqualStrings("cmd", cfg.defaultProfile());
    try std.testing.expectEqualStrings("C:\\Temp\\Café", cfg.workingDirectory());
    try std.testing.expectEqual(term.schema.ConptyBackend.preview, cfg.conpty_backend);
    try std.testing.expectEqual(@as(usize, 25000), cfg.scrollback_lines);
    try std.testing.expectEqualStrings("JetBrainsMono Nerd Font", cfg.fontFamily());
    try std.testing.expectEqualStrings("Segoe UI Symbol", cfg.fontFallback().?);
    try std.testing.expectEqual(@as(f32, 12.5), cfg.font_size);
    try std.testing.expectEqual(@as(u32, 600), cfg.font_weight);
    try std.testing.expect(!cfg.enable_ligatures);
    try std.testing.expectEqual(@as(u8, 0xE1), cfg.foreground_color.r);
    try std.testing.expectEqual(@as(u8, 0x10), cfg.background_color.r);
    try std.testing.expectEqual(@as(u8, 0x22), cfg.selection_background.r);
    try std.testing.expectEqual(@as(u8, 0xFF), cfg.selection_foreground.?.r);
    try std.testing.expectEqual(term.schema.BackdropMode.mica, cfg.backdrop_mode);
    try std.testing.expectEqual(term.schema.ControlStyle.square, cfg.window_control_style);
    try std.testing.expectEqual(term.schema.TitleMode.shell_cwd, cfg.title_mode);

    const prof = cfg.findProfile("custom-bash").?;
    try std.testing.expectEqual(@as(usize, 2), prof.args_count);
    try std.testing.expectEqualStrings("--noprofile", prof.args_bufs[0][0..prof.args_lens[0]]);
    try std.testing.expectEqualStrings("--norc", prof.args_bufs[1][0..prof.args_lens[1]]);
    try std.testing.expectEqualStrings("C:\\Projects", prof.cwd());
    try std.testing.expectEqual(@as(usize, 1), prof.env_count);
    try std.testing.expectEqualStrings("42", prof.env[0].value());
}

test "TOML syntax errors and invalid field values recover safely without clobbering valid defaults" {
    var cfg = term.schema.Config.initDefault();
    var diag_bad_syn: term.schema.DiagnosticReport = .{};
    term.toml_loader.parseTomlIntoConfig("bad_syntax.toml", "default_profile = \"unterminated\n", &cfg, &diag_bad_syn);
    try std.testing.expect(!diag_bad_syn.syntax_ok);
    try std.testing.expect(diag_bad_syn.hasErrors());
    try std.testing.expectEqualStrings("pwsh", cfg.defaultProfile());
    try std.testing.expectEqual(term.schema.BackdropMode.acrylic, cfg.backdrop_mode);

    var diag_bad_vals: term.schema.DiagnosticReport = .{};
    const invalid_doc =
        \\default_profile = "pwsh"
        \\unknown_top_key = 123
        \\
        \\[font]
        \\size = "not-a-number"
        \\weight = "ultra-invalid"
        \\
        \\[colors]
        \\foreground = "not-a-color"
        \\
        \\[window]
        \\background_opacity = "bad-opacity"
        \\backdrop = "glass-magic"
        \\
    ;
    term.toml_loader.parseTomlIntoConfig("invalid_vals.toml", invalid_doc, &cfg, &diag_bad_vals);
    try std.testing.expect(diag_bad_vals.syntax_ok);
    try std.testing.expect(diag_bad_vals.validation_errors >= 5);
    try std.testing.expect(diag_bad_vals.warnings >= 1);
    // Built-in defaults stay intact for rejected invalid settings
    try std.testing.expectEqual(@as(f32, 11.0), cfg.font_size);
    try std.testing.expectEqual(@as(u32, 400), cfg.font_weight);
    try std.testing.expectEqual(@as(f32, 0.78), cfg.background_opacity);
    try std.testing.expectEqual(term.schema.BackdropMode.acrylic, cfg.backdrop_mode);
}

test "Win32 CommandLineToArgvW argument quoting rules" {
    const allocator = std.testing.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);

    try term.profiles.appendWin32QuotedArg(allocator, &out, "plain");
    try out.append(allocator, ' ');
    try term.profiles.appendWin32QuotedArg(allocator, &out, "arg with spaces");
    try out.append(allocator, ' ');
    try term.profiles.appendWin32QuotedArg(allocator, &out, "a\"b\\c\\");
    try out.append(allocator, ' ');
    try term.profiles.appendWin32QuotedArg(allocator, &out, "");

    try std.testing.expectEqualStrings("plain \"arg with spaces\" \"a\\\"b\\c\\\\\" \"\"", out.items);
}

test "Profile resolution and ConPTY environment isolation" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var cfg = term.schema.Config.initDefault();
    _ = cfg.setEnvKv("PHASE2_TEST_ENV=isolated_val");

    // cmd.exe is always available on Windows and resolves through profile 'cmd'
    var launch = try term.profiles.resolveLaunch(allocator, io, &cfg, "cmd");
    defer launch.deinit();
    try std.testing.expect(std.mem.endsWith(u8, launch.exe_path, "cmd.exe"));
    try std.testing.expect(std.mem.indexOf(u8, launch.cmdline_utf8, "/d") != null);

    // Non-existent profile falls through to shell lookup and returns ExecutableNotFound rather than panicking
    try std.testing.expectError(
        error.ExecutableNotFound,
        term.profiles.resolveLaunch(allocator, io, &cfg, "nonexistent-profile"),
    );

    const env_block_opt = try term.conpty.buildChildEnvironment(allocator, &launch);
    try std.testing.expect(env_block_opt != null);
    const env_block = env_block_opt.?;
    defer allocator.free(env_block);

    // Scan UTF-16LE environment block for Fano product identity and inherited var, and confirm forbidden vars stripped
    var saw_term_program = false;
    var saw_custom = false;
    var idx: usize = 0;
    while (idx < env_block.len and env_block[idx] != 0) {
        const start = idx;
        while (env_block[idx] != 0) : (idx += 1) {}
        const entry_utf8 = try std.unicode.utf16LeToUtf8Alloc(allocator, env_block[start..idx]);
        defer allocator.free(entry_utf8);
        idx += 1;

        if (std.mem.eql(u8, entry_utf8, "TERM_PROGRAM=fano")) saw_term_program = true;
        if (std.mem.eql(u8, entry_utf8, "PHASE2_TEST_ENV=isolated_val")) saw_custom = true;
        try std.testing.expect(!std.ascii.startsWithIgnoreCase(entry_utf8, "WEZTERM_"));
        try std.testing.expect(!std.ascii.startsWithIgnoreCase(entry_utf8, "WT_SESSION="));
        try std.testing.expect(!std.ascii.startsWithIgnoreCase(entry_utf8, "KITTY_"));
    }
    try std.testing.expect(saw_term_program);
    try std.testing.expect(saw_custom);
}

test "Session lifecycle, title modes, scrollback, alternate screen, and graphics-disabled enforcement" {
    const allocator = std.testing.allocator;
    var cfg = term.schema.Config.initDefault();
    cfg.title_mode = .concise;

    const sess = try term.session.Session.init(allocator, cfg, 80, 24, 9, 18, "pwsh");
    defer sess.deinit();
    sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07\x1b]133;D;0\x07");
    try std.testing.expect(sess.commands == null);
    cfg.shell_integration_enabled = true;
    sess.applyRuntimeConfig(cfg);
    sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07\x1b]133;D;0\x07");
    try std.testing.expectEqual(@as(usize, 1), sess.commands.?.len);
    cfg.shell_integration_enabled = false;
    sess.applyRuntimeConfig(cfg);
    try std.testing.expectEqual(@as(usize, 0), sess.commands.?.len);
    sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07\x1b]133;D;0\x07");
    try std.testing.expectEqual(@as(usize, 0), sess.commands.?.len);

    // Verify full path title normalization under concise mode
    sess.applyExternalTitleUtf8("C:\\Program Files\\PowerShell\\7\\pwsh.exe");
    try std.testing.expectEqualStrings("pwsh", sess.session_title_utf8[0..sess.session_title_len]);

    // Verify legitimate app title passes through
    sess.applyExternalTitleUtf8("nvim - README.md");
    try std.testing.expectEqualStrings("nvim - README.md", sess.session_title_utf8[0..sess.session_title_len]);

    // Graphics disabled check even after hostile Kitty APC sequence
    sess.processVtBytes("\x1b_Ga=T,t=d,f=32,s=1,v=1,i=31;/wAA/w==\x1b\\LINE_01\r\n");
    var storage_cap: u64 = 999;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_STORAGE_LIMIT, &storage_cap));
    try std.testing.expectEqual(@as(u64, 0), storage_cap);
    try std.testing.expect(sess.containsViewportText("LINE_01"));

    // Alternate screen isolation & restoration
    sess.processVtBytes("\x1b[?1049hALT_CONTENT");
    try std.testing.expect(sess.isAlternateScreen());
    try std.testing.expect(sess.containsViewportText("ALT_CONTENT"));
    sess.processVtBytes("\x1b[?1049l");
    try std.testing.expect(!sess.isAlternateScreen());
    try std.testing.expect(sess.containsViewportText("LINE_01"));

    // Resize updates dimensions
    sess.resizeTerminal(110, 35, 9, 18);
    try std.testing.expectEqual(@as(u16, 110), sess.cols);
    try std.testing.expectEqual(@as(u16, 35), sess.rows);
}

test "opt-in shell markers create session-local tracked command records" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const sess = try term.session.Session.initWithId(allocator, 902, cfg, 40, 8, 9, 18, "synthetic", null);
    defer sess.deinit();
    const markers = "\x1b]133;A\x07\x1b]133;A\x07$ \x1b]133;B\x07echo hi\x1b]133;C\x07hi\r\n\x1b]133;D;7\x07";
    for (markers) |byte| sess.processVtBytes(&.{byte});
    const history = sess.commands.?;
    try std.testing.expectEqual(@as(usize, 1), history.len);
    const record = history.records[0];
    try std.testing.expectEqual(@as(u64, 902), record.session_id);
    try std.testing.expectEqual(term.commands.State.complete, record.state);
    try std.testing.expect(record.has_exit_status);
    try std.testing.expectEqual(@as(i32, 7), record.exit_status);
    try std.testing.expect(record.prompt != null);
    try std.testing.expect(record.output_start != null);
    try std.testing.expect(record.output_end != null);
    try std.testing.expect(term.selection.selectCurrentCommandOutput(sess));
    const copied_output = term.selection.currentCommandOutputText(sess).?;
    try std.testing.expectEqualStrings("hi", copied_output);
    var clipboard_capture: TestClipboardCapture = .{};
    const active_selection_before_copy = term.selection.activeSelectionText(sess).?;
    try std.testing.expect(term.selection.copyCurrentCommandOutputWithSink(sess, .{ .context = &clipboard_capture, .write = &captureTestClipboard }));
    try std.testing.expect(clipboard_capture.called);
    try std.testing.expectEqualStrings("hi", clipboard_capture.bytes[0..clipboard_capture.len]);
    const active_selection_after_copy = term.selection.activeSelectionText(sess).?;
    try std.testing.expectEqualStrings(active_selection_before_copy, active_selection_after_copy);
    @memcpy(history.records[0].text[0.."echo hi".len], "echo hi");
    history.records[0].text_len = "echo hi".len;
    const copied_command = term.selection.currentCommandText(sess).?;
    try std.testing.expectEqualStrings("echo hi", copied_command);
    var command_capture: TestClipboardCapture = .{};
    try std.testing.expect(term.selection.copyCurrentCommandTextWithSink(sess, .{ .context = &command_capture, .write = &captureTestClipboard }));
    try std.testing.expectEqualStrings("echo hi", command_capture.bytes[0..command_capture.len]);
    const block_selected = term.selection.selectCurrentCommandBlock(sess);
    try std.testing.expect(block_selected);
    try std.testing.expect(term.selection.hasActiveSelection(sess));
    const block_text_opt = term.selection.activeSelectionText(sess);
    try std.testing.expect(block_text_opt != null);
    const block_text = block_text_opt.?;
    try std.testing.expect(std.mem.indexOf(u8, block_text, "echo hi") != null);
    try std.testing.expect(std.mem.indexOf(u8, block_text, "hi") != null);
    sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07partial\x1b]133;C\x07partial output\x1b]133;A\x07\x1b]133;B\x07");
    try std.testing.expectEqual(term.commands.State.interrupted, history.records[1].state);
    try std.testing.expect(history.records[1].output_end != null);
    try std.testing.expect(!term.selection.selectCurrentCommandOutput(sess));
    try std.testing.expect(term.selection.currentCommandOutputText(sess) == null);
    try std.testing.expect(sess.scrollToCommand(-1));
}

test "command completion without output start preserves status and has no selectable range" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const sess = try term.session.Session.initWithId(allocator, 905, cfg, 40, 8, 9, 18, "synthetic", null);
    defer sess.deinit();

    sess.processVtBytes("keep this selection");
    term.selection.setSelectionSpan(sess, 0, 0, 3, 0);
    const original_selection = term.selection.activeSelectionText(sess).?;

    // Bash intentionally reports no output-start marker.
    sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07printf hi\x1b]133;D;23\x07");
    const history = sess.commands.?;
    try std.testing.expectEqual(@as(usize, 1), history.len);
    const record = &history.records[0];
    try std.testing.expectEqual(term.commands.State.complete, record.state);
    try std.testing.expect(record.has_exit_status);
    try std.testing.expectEqual(@as(i32, 23), record.exit_status);
    try std.testing.expect(record.output_start == null);
    try std.testing.expect(record.output_end == null);
    try std.testing.expect(!term.selection.selectCurrentCommandOutput(sess));
    try std.testing.expect(term.selection.currentCommandOutputText(sess) == null);
    try std.testing.expect(term.selection.currentCommandText(sess) == null);
    var clipboard_capture: TestClipboardCapture = .{};
    const sink: term.selection.ClipboardSink = .{ .context = &clipboard_capture, .write = &captureTestClipboard };
    try std.testing.expect(!term.selection.copyCurrentCommandOutputWithSink(sess, sink));
    try std.testing.expect(!term.selection.copyCurrentCommandTextWithSink(sess, sink));
    try std.testing.expect(!clipboard_capture.called);
    const after_failed_selection = term.selection.activeSelectionText(sess).?;
    try std.testing.expectEqualStrings(original_selection, after_failed_selection);
    // Prompt navigation remains available independently of output selection.
    // A repeated completion does not invent references or alter first status.
    sess.processVtBytes("\x1b]133;D;0\x07");
    try std.testing.expectEqual(term.commands.State.complete, record.state);
    try std.testing.expectEqual(@as(i32, 23), record.exit_status);
    try std.testing.expect(record.output_end == null);
    try std.testing.expect(!term.selection.selectCurrentCommandOutput(sess));
    try std.testing.expect(sess.scrollToCommand(-1));

    // A running command can have a start boundary but cannot be copied until
    // completion establishes its end. Do not fall back to an older record.
    sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07running output");
    try std.testing.expectEqual(term.commands.State.running, history.records[1].state);
    try std.testing.expect(history.records[1].output_start != null);
    try std.testing.expect(history.records[1].output_end == null);
    var running_capture: TestClipboardCapture = .{};
    try std.testing.expect(!term.selection.copyCurrentCommandOutputWithSink(sess, .{ .context = &running_capture, .write = &captureTestClipboard }));
    try std.testing.expect(!running_capture.called);
}

test "empty output cannot select prompt cells and repeated completion retains owned references" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const sess = try term.session.Session.initWithId(allocator, 906, cfg, 40, 8, 9, 18, "synthetic", null);
    defer sess.deinit();

    sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07\x1b]133;D;0\x07");
    const history = sess.commands.?;
    try std.testing.expectEqual(@as(usize, 1), history.len);
    const record = &history.records[0];
    const original_id = record.id;
    try std.testing.expectEqual(term.commands.State.complete, record.state);
    try std.testing.expect(record.output_start != null);
    try std.testing.expect(record.output_end != null);
    var empty_snapshot = term.selection.commandTextSnapshotById(sess, record.id, .output, term.output_export.MaxBytes);
    defer empty_snapshot.deinit(sess.allocator);
    try std.testing.expectEqual(term.selection.CommandTextStatus.empty, empty_snapshot.status);
    if (term.selection.currentCommandOutputText(sess)) |empty_output| {
        try std.testing.expectEqual(@as(usize, 0), empty_output.len);
    }
    var empty_capture: TestClipboardCapture = .{};
    try std.testing.expect(!term.selection.copyCurrentCommandOutputWithSink(sess, .{ .context = &empty_capture, .write = &captureTestClipboard }));
    try std.testing.expect(!empty_capture.called);
    try std.testing.expect(!term.selection.selectCurrentCommandOutput(sess));
    try std.testing.expect(!term.selection.selectCurrentCommandBlock(sess));
    const start_ref = record.output_start;
    const end_ref = record.output_end;

    sess.processVtBytes("\x1b]133;D;7\x07");
    try std.testing.expectEqual(start_ref, record.output_start);
    try std.testing.expectEqual(end_ref, record.output_end);
    try std.testing.expectEqual(@as(i32, 0), record.exit_status);

    // RIS exercises tracked-reference cleanup; subsequent history remains usable.
    sess.processVtBytes("\x1bc");
    try std.testing.expectEqual(@as(usize, 0), history.len);
    sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07\x1b]133;D;4\x07");
    try std.testing.expectEqual(@as(usize, 1), history.len);
    try std.testing.expect(history.records[0].id > original_id);
    try std.testing.expect(!term.selection.selectCurrentCommandOutput(sess));
}

test "command actions resolve the focused session's latest command after a new prompt" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const first = try term.session.Session.initWithId(allocator, 907, cfg, 40, 8, 9, 18, "first", null);
    defer first.deinit();
    const second = try term.session.Session.initWithId(allocator, 908, cfg, 40, 8, 9, 18, "second", null);
    defer second.deinit();

    first.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07first-session-output\r\n\x1b]133;D;0\x07\x1b]133;A\x07");
    second.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07second-session-output\r\n\x1b]133;D;0\x07");

    const first_output = term.selection.currentCommandOutputText(first).?;
    const second_output = term.selection.currentCommandOutputText(second).?;
    try std.testing.expect(std.mem.indexOf(u8, first_output, "first-session-output") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_output, "second-session-output") == null);
    try std.testing.expect(std.mem.indexOf(u8, second_output, "second-session-output") != null);
    try std.testing.expect(std.mem.indexOf(u8, second_output, "first-session-output") == null);
    try std.testing.expect(term.selection.selectCurrentCommandOutput(first));
    const selected = term.selection.activeSelectionText(first).?;
    try std.testing.expect(std.mem.indexOf(u8, selected, "first-session-output") != null);
}

test "command actions follow command navigation within the focused session viewport" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const sess = try term.session.Session.initWithId(allocator, 910, cfg, 36, 6, 9, 18, "synthetic", null);
    defer sess.deinit();

    sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07command-one\r\n");
    for (0..14) |_| sess.processVtBytes("one-output-line\r\n");
    sess.processVtBytes("\x1b]133;D;0\x07\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07command-two\r\n");
    for (0..14) |_| sess.processVtBytes("two-output-line\r\n");
    sess.processVtBytes("\x1b]133;D;0\x07\x1b]133;A\x07");

    const latest = term.selection.currentCommandOutputText(sess).?;
    try std.testing.expect(std.mem.indexOf(u8, latest, "two-output-line") != null);
    try std.testing.expect(std.mem.indexOf(u8, latest, "one-output-line") == null);
    var previous_prompt: c.GhosttyPointCoordinate = undefined;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_tracked_grid_ref_point(sess.commands.?.records[0].prompt, c.GHOSTTY_POINT_TAG_SCREEN, &previous_prompt));
    var viewport: c.GhosttyTerminalScrollViewport = std.mem.zeroes(c.GhosttyTerminalScrollViewport);
    viewport.tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW;
    viewport.value.row = previous_prompt.y;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_scroll_viewport(sess.term, viewport));
    const navigated = term.selection.currentCommandOutputText(sess).?;
    try std.testing.expect(std.mem.indexOf(u8, navigated, "one-output-line") != null);
    try std.testing.expect(std.mem.indexOf(u8, navigated, "two-output-line") == null);
}

test "command actions safely reject evicted output references" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    cfg.scrollback_lines = 8;
    cfg.scrollback_max_bytes = 128 * 1024;
    const sess = try term.session.Session.initWithId(allocator, 911, cfg, 40, 8, 9, 18, "synthetic", null);
    defer sess.deinit();

    sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07");
    for (0..4096) |_| sess.processVtBytes("eviction-line\r\n");
    sess.processVtBytes("\x1b]133;D;0\x07");
    const record = &sess.commands.?.records[0];
    try std.testing.expect(record.output_start != null);
    try std.testing.expect(record.output_end != null);
    try std.testing.expect(!c.ghostty_tracked_grid_ref_has_value(record.output_start));
    try std.testing.expect(term.selection.currentCommandOutputText(sess) == null);
    try std.testing.expect(!term.selection.selectCurrentCommandOutput(sess));
    try std.testing.expect(!term.selection.selectCurrentCommandBlock(sess));
}

test "partially evicted command output search rejects literal and regex matches outside retained bounds" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    cfg.scrollback_lines = 8;
    cfg.scrollback_max_bytes = 128 * 1024;
    const sess = try term.session.Session.initWithId(arena.allocator(), 912, cfg, 40, 8, 9, 18, "synthetic", null);
    defer sess.deinit();

    sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07oldneedle\r\n");
    for (0..4096) |_| sess.processVtBytes("retained-row\r\n");
    sess.processVtBytes("newneedle\r\n\x1b]133;D;0\x07");
    const record = &sess.commands.?.records[0];
    try std.testing.expect(record.output_start != null and record.output_end != null);
    try std.testing.expect(!c.ghostty_tracked_grid_ref_has_value(record.output_start));
    try std.testing.expect(c.ghostty_tracked_grid_ref_has_value(record.output_end));
    var unavailable_export = term.selection.commandTextSnapshotById(sess, record.id, .output, term.output_export.MaxBytes);
    defer unavailable_export.deinit(sess.allocator);
    try std.testing.expectEqual(term.selection.CommandTextStatus.unavailable, unavailable_export.status);

    const literal_old = term.selection.runCurrentCommandSearchQuery(sess, "oldneedle", false, false, false);
    try std.testing.expectEqual(@as(usize, 0), literal_old.total);
    const regex_old = term.selection.runCurrentCommandSearchQuery(sess, "oldneedle", false, true, false);
    try std.testing.expectEqual(@as(usize, 0), regex_old.total);
    const literal_new = term.selection.runCurrentCommandSearchQuery(sess, "newneedle", false, false, false);
    try std.testing.expectEqual(@as(usize, 0), literal_new.total);
    const regex_new = term.selection.runCurrentCommandSearchQuery(sess, "newneedle", false, true, false);
    try std.testing.expectEqual(@as(usize, 0), regex_new.total);
}

test "command actions reject alternate screen and retain metadata across wrapped output reflow" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const sess = try term.session.Session.initWithId(allocator, 909, cfg, 12, 6, 9, 18, "synthetic", null);
    defer sess.deinit();

    sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07abcdefghijklmno\r\nsecond-hard-line\r\n\x1b]133;D;0\x07");
    const before = term.selection.currentCommandOutputText(sess).?;
    try std.testing.expect(std.mem.indexOf(u8, before, "abcdefghijklmno") != null);
    try std.testing.expect(std.mem.indexOf(u8, before, "second-hard-line") != null);
    try std.testing.expect(term.selection.selectCurrentCommandBlock(sess));
    try std.testing.expect(term.selection.hasActiveSelection(sess));
    const old_selection = term.selection.activeSelectionText(sess).?;
    try std.testing.expect(std.mem.indexOf(u8, old_selection, "second-hard-line") != null);

    sess.processVtBytes("\x1b[?1049halternate preserved");
    term.selection.setSelectionSpan(sess, 0, 0, 7, 0);
    try std.testing.expect(term.selection.hasActiveSelection(sess));
    try std.testing.expect(term.selection.currentCommandOutputText(sess) == null);
    try std.testing.expect(!term.selection.selectCurrentCommandBlock(sess));
    try std.testing.expect(term.selection.hasActiveSelection(sess));
    sess.processVtBytes("\x1b[?1049l");

    sess.resizeTerminal(20, 6, 9, 18);
    const after = term.selection.currentCommandOutputText(sess).?;
    try std.testing.expect(std.mem.indexOf(u8, after, "abcdefghijklmno") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "second-hard-line") != null);
}

test "shell integration isolates sessions, ignores alternate-screen markers, and resets records" {
    const allocator = std.testing.allocator;
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const first = try term.session.Session.initWithId(allocator, 903, cfg, 40, 8, 9, 18, "synthetic", null);
    defer first.deinit();
    const second = try term.session.Session.initWithId(allocator, 904, cfg, 40, 8, 9, 18, "synthetic", null);
    defer second.deinit();
    second.processVtBytes("\x1b[?1049h\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07\x1b]133;D;0\x07");
    try std.testing.expectEqual(@as(usize, 0), second.commands.?.len);
    second.processVtBytes("\x1b[?1049l\x1b[?47h\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07\x1b]133;D;0\x07");
    try std.testing.expect(second.isAlternateScreen());
    try std.testing.expectEqual(@as(usize, 0), second.commands.?.len);
    second.processVtBytes("\x1b[?47l\x1b[?1047h\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07\x1b]133;D;0\x07");
    try std.testing.expect(second.isAlternateScreen());
    try std.testing.expectEqual(@as(usize, 0), second.commands.?.len);
    first.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07output\x1b]133;D;2\x07");
    try std.testing.expectEqual(@as(usize, 1), first.commands.?.len);
    try std.testing.expectEqual(@as(usize, 0), second.commands.?.len);
    try std.testing.expect(first.commands.?.records[0].duration_qpc_ticks != null);
    first.processVtBytes("\x1bc");
    try std.testing.expectEqual(@as(usize, 0), first.commands.?.len);
    first.processVtBytes("\x1b]133;unsupported;oversized metadata is ignored\x07");
    try std.testing.expectEqual(@as(usize, 0), first.commands.?.len);
}

test "command durations use monotonic marker samples and preserve first accepted markers" {
    var history: term.commands.History = .{};
    defer history.deinit();
    const terminal = try newSemanticTestTerminal();
    defer c.ghostty_terminal_free(terminal);

    sendSemanticAt(&history, terminal, 920, c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START, 100, false, 0);
    sendSemanticAt(&history, terminal, 920, c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START, 150, false, 0);
    sendSemanticAt(&history, terminal, 920, c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START, 200, false, 0);
    sendSemanticAt(&history, terminal, 920, c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START, 300, false, 0);
    sendSemanticAt(&history, terminal, 920, c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END, 450, true, 0);

    const successful = &history.records[0];
    try std.testing.expectEqual(term.commands.State.complete, successful.state);
    try std.testing.expectEqual(@as(?i64, 200), successful.execution_start_qpc);
    try std.testing.expectEqual(@as(?u64, 250), successful.duration_qpc_ticks);
    try std.testing.expectEqual(@as(i32, 0), successful.exit_status);
    const original_duration = successful.duration_qpc_ticks;
    sendSemanticAt(&history, terminal, 920, c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END, 900, true, 12);
    try std.testing.expectEqual(original_duration, successful.duration_qpc_ticks);
    try std.testing.expectEqual(@as(i32, 0), successful.exit_status);

    sendSemanticAt(&history, terminal, 920, c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START, 1000, false, 0);
    sendSemanticAt(&history, terminal, 920, c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START, 1010, false, 0);
    sendSemanticAt(&history, terminal, 920, c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START, 1100, false, 0);
    sendSemanticAt(&history, terminal, 920, c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END, 1400, true, 7);
    try std.testing.expectEqual(term.commands.State.complete, history.records[1].state);
    try std.testing.expectEqual(@as(i32, 7), history.records[1].exit_status);
    try std.testing.expectEqual(@as(?u64, 300), history.records[1].duration_qpc_ticks);
}

test "repeated running and interrupted markers do not rewrite command boundaries or status" {
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const session = try term.session.Session.initWithId(std.testing.allocator, 946, cfg, 32, 8, 9, 18, "test", null);
    defer session.deinit();

    session.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07first output\r\n");
    session.processVtBytes("\x1b]133;C\x07second output\r\n\x1b]133;D;0\x07");
    const output = term.selection.currentCommandOutputText(session) orelse return error.MissingCommandOutput;
    defer session.allocator.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, "first output") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "second output") != null);

    session.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07partial");
    session.processVtBytes("\x1b]133;A\x07"); // The next prompt abandons the running command.
    try std.testing.expectEqual(term.commands.State.interrupted, session.commands.?.records[1].state);
    session.processVtBytes("\x1b]133;D;23\x07");
    try std.testing.expectEqual(term.commands.State.interrupted, session.commands.?.records[1].state);
    try std.testing.expect(!session.commands.?.records[1].has_exit_status);
    try std.testing.expect(session.commands.?.records[1].duration_qpc_ticks == null);
}

test "out-of-order command completion does not create a phantom history record" {
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const session = try term.session.Session.initWithId(std.testing.allocator, 952, cfg, 32, 8, 9, 18, "marker-order", null);
    defer session.deinit();

    session.processVtBytes("\x1b]133;D;23\x07");
    try std.testing.expect(session.commands != null);
    try std.testing.expectEqual(@as(usize, 0), session.commands.?.len);

    session.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07valid output\x1b]133;D;0\x07");
    try std.testing.expectEqual(@as(usize, 1), session.commands.?.len);
    try std.testing.expectEqual(term.commands.State.complete, session.commands.?.records[0].state);
    try std.testing.expectEqual(@as(i32, 0), session.commands.?.records[0].exit_status);

    session.processVtBytes("\x1b]133;D;9\x07");
    try std.testing.expectEqual(@as(usize, 1), session.commands.?.len);
    try std.testing.expectEqual(@as(i32, 0), session.commands.?.records[0].exit_status);
}

test "concurrent synthetic PTY writers keep independent session histories isolated" {
    const allocator = std.testing.allocator;
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const first = try term.session.Session.initWithId(allocator, 953, cfg, 40, 8, 9, 18, "writer-one", null);
    defer first.deinit();
    const second = try term.session.Session.initWithId(allocator, 954, cfg, 40, 8, 9, 18, "writer-two", null);
    defer second.deinit();

    const Writer = struct {
        session: *term.session.Session,
        marker: []const u8,
        count: usize,

        fn run(self: *@This()) void {
            var output: [64]u8 = undefined;
            for (0..self.count) |index| {
                self.session.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07");
                self.session.processVtBytes("\x1b]133;C\x07");
                const bytes = std.fmt.bufPrint(&output, "{s}_{d}\r\n", .{ self.marker, index }) catch unreachable;
                self.session.processVtBytes(bytes);
                self.session.processVtBytes("\x1b]133;D;0\x07");
            }
        }
    };
    var writer_one: Writer = .{ .session = first, .marker = "SESSION_ONE", .count = 16 };
    var writer_two: Writer = .{ .session = second, .marker = "SESSION_TWO", .count = 16 };
    const thread_one = try std.Thread.spawn(.{}, Writer.run, .{&writer_one});
    const thread_two = try std.Thread.spawn(.{}, Writer.run, .{&writer_two});
    thread_one.join();
    thread_two.join();

    try std.testing.expectEqual(writer_one.count, first.commands.?.len);
    try std.testing.expectEqual(writer_two.count, second.commands.?.len);
    for (first.commands.?.records[0..first.commands.?.len], 0..) |record, index| {
        try std.testing.expectEqual(@as(u64, 953), record.session_id);
        var snapshot = term.selection.commandTextSnapshotById(first, record.id, .output, 1024);
        defer snapshot.deinit(allocator);
        try std.testing.expectEqual(term.selection.CommandTextStatus.complete, snapshot.status);
        const expected_text = try std.fmt.allocPrint(allocator, "SESSION_ONE_{d}", .{index});
        defer allocator.free(expected_text);
        try std.testing.expect(std.mem.indexOf(u8, snapshot.bytes.?, expected_text) != null);
    }
    for (second.commands.?.records[0..second.commands.?.len], 0..) |record, index| {
        try std.testing.expectEqual(@as(u64, 954), record.session_id);
        var snapshot = term.selection.commandTextSnapshotById(second, record.id, .output, 1024);
        defer snapshot.deinit(allocator);
        try std.testing.expectEqual(term.selection.CommandTextStatus.complete, snapshot.status);
        const expected_text = try std.fmt.allocPrint(allocator, "SESSION_TWO_{d}", .{index});
        defer allocator.free(expected_text);
        try std.testing.expect(std.mem.indexOf(u8, snapshot.bytes.?, expected_text) != null);
    }
}

test "command text reporting is explicitly enabled, decoded, and bounded" {
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    cfg.shell_integration_command_text = true;
    const allowed = try term.session.Session.initWithId(std.testing.allocator, 947, cfg, 32, 8, 9, 18, "allowed", null);
    defer allowed.deinit();
    allowed.processVtBytes("\x1b]133;A\x07$ \x1b]133;B\x07\x1b]133;C;cmdline_url=printf%20%27a%3Bb%0A%C3%A9%27\x07result\x1b]133;D;0\x07");
    const expected = "printf 'a;b\n\xc3\xa9'";
    try std.testing.expectEqual(expected.len, allowed.commands.?.records[0].text_len);
    try std.testing.expectEqualStrings(expected, allowed.commands.?.records[0].text[0..allowed.commands.?.records[0].text_len]);

    cfg.shell_integration_command_text = false;
    const denied = try term.session.Session.initWithId(std.testing.allocator, 948, cfg, 32, 8, 9, 18, "disabled", null);
    defer denied.deinit();
    denied.processVtBytes("\x1b]133;A\x07$ \x1b]133;B\x07\x1b]133;C;cmdline_url=echo%20secret\x07x\x1b]133;D;0\x07");
    try std.testing.expectEqual(@as(u16, 0), denied.commands.?.records[0].text_len);
    try std.testing.expect(term.selection.currentCommandText(denied) == null);

    // Runtime opt-out prevents new admission without rewriting old records.
    allowed.applyRuntimeConfig(cfg);
    allowed.processVtBytes("\x1b]133;A\x07$ \x1b]133;B\x07\x1b]133;C;cmdline_url=after%20optout\x07\x1b]133;D;0\x07");
    try std.testing.expectEqual(@as(u16, 0), allowed.commands.?.records[1].text_len);
    try std.testing.expectEqualStrings(expected, allowed.commands.?.records[0].text[0..allowed.commands.?.records[0].text_len]);
    cfg.shell_integration_command_text = true;
    allowed.applyRuntimeConfig(cfg);
    allowed.processVtBytes("\x1b]133;A\x07$ \x1b]133;B\x07\x1b]133;C;cmdline_url=after%20reload\x07\x1b]133;D;0\x07");
    try std.testing.expectEqualStrings("after reload", allowed.commands.?.records[2].text[0..allowed.commands.?.records[2].text_len]);
}

test "reported command text truncates on UTF-8 boundaries and rejects malformed prefixes" {
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    cfg.shell_integration_command_text = true;
    const session = try term.session.Session.initWithId(std.testing.allocator, 949, cfg, 32, 8, 9, 18, "text-boundary", null);
    defer session.deinit();
    var source: [258]u8 = @splat('a');
    source[255] = 0xE6;
    source[256] = 0x9D;
    source[257] = 0xB1;
    var event: c.GhosttyTerminalSemanticPrompt = std.mem.zeroes(c.GhosttyTerminalSemanticPrompt);
    event.kind = c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START;
    event.command.ptr = &source;
    event.command.len = source.len;
    session.commands.?.onEvent(session.term, session.id, &event, "");
    try std.testing.expectEqual(@as(u16, 255), session.commands.?.records[0].text_len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(session.commands.?.records[0].text[0..session.commands.?.records[0].text_len]));

    const invalid = [_]u8{0xff};
    event.command.ptr = &invalid;
    event.command.len = invalid.len;
    event.kind = c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START;
    session.commands.?.onEvent(session.term, session.id, &event, "");
    event.kind = c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START;
    session.commands.?.onEvent(session.term, session.id, &event, "");
    try std.testing.expectEqual(@as(u16, 0), session.commands.?.records[1].text_len);
}

test "command durations represent unavailable, interrupted, and empty-output cases" {
    var history: term.commands.History = .{};
    defer history.deinit();
    const terminal = try newSemanticTestTerminal();
    defer c.ghostty_terminal_free(terminal);

    // Completion without an execution-start marker remains complete but untimed.
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START, 100, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START, 110, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END, 200, true, 4);
    try std.testing.expectEqual(term.commands.State.complete, history.records[0].state);
    try std.testing.expectEqual(@as(i32, 4), history.records[0].exit_status);
    try std.testing.expect(history.records[0].execution_start_qpc == null);
    try std.testing.expect(history.records[0].duration_qpc_ticks == null);
    try std.testing.expect(history.records[0].output_start == null);
    try std.testing.expect(history.records[0].output_end == null);

    // Output range availability is independent of an unavailable start sample.
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START, 300, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START, 310, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START, null, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END, 500, true, 0);
    try std.testing.expect(history.records[1].output_start != null);
    try std.testing.expect(history.records[1].output_end != null);
    try std.testing.expect(history.records[1].duration_qpc_ticks == null);

    // A new prompt abandons the running command; no duration is fabricated.
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START, 600, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START, 610, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START, 700, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START, 800, false, 0);
    try std.testing.expectEqual(term.commands.State.interrupted, history.records[2].state);
    try std.testing.expect(history.records[2].execution_start_qpc != null);
    try std.testing.expect(history.records[2].duration_qpc_ticks == null);

    // A legitimately empty command still has a known zero-tick duration.
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START, 900, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START, 1000, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END, 1000, true, 0);
    try std.testing.expectEqual(term.commands.State.complete, history.records[3].state);
    try std.testing.expectEqual(@as(?u64, 0), history.records[3].duration_qpc_ticks);

    // A backwards counter sample is rejected without unsigned wraparound.
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START, 1100, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START, 1110, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START, 1200, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END, 1199, true, 0);
    try std.testing.expect(history.records[4].duration_qpc_ticks == null);

    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START, 1300, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START, 1310, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START, -1, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END, 1400, true, 0);
    try std.testing.expect(history.records[5].execution_start_qpc == null);
    try std.testing.expect(history.records[5].duration_qpc_ticks == null);

    // The largest ordered signed counter interval remains representable.
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START, 1500, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START, 1510, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START, 0, false, 0);
    sendSemanticAt(&history, terminal, 921, c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END, std.math.maxInt(i64), true, 0);
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(i64)), history.records[6].duration_qpc_ticks);
}

test "command duration metadata is session-local and cleared by reset and history reuse" {
    var first_history: term.commands.History = .{};
    var second_history: term.commands.History = .{};
    defer first_history.deinit();
    defer second_history.deinit();
    const first_terminal = try newSemanticTestTerminal();
    defer c.ghostty_terminal_free(first_terminal);
    const second_terminal = try newSemanticTestTerminal();
    defer c.ghostty_terminal_free(second_terminal);

    sendSemanticAt(&first_history, first_terminal, 922, c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START, 500, false, 0);
    sendSemanticAt(&first_history, first_terminal, 922, c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START, 510, false, 0);
    sendSemanticAt(&first_history, first_terminal, 922, c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START, 700, false, 0);
    sendSemanticAt(&first_history, first_terminal, 922, c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END, 650, true, 0);
    try std.testing.expect(first_history.records[0].duration_qpc_ticks == null);

    sendSemanticAt(&second_history, second_terminal, 923, c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START, 10, false, 0);
    sendSemanticAt(&second_history, second_terminal, 923, c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START, 11, false, 0);
    sendSemanticAt(&second_history, second_terminal, 923, c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START, 20, false, 0);
    sendSemanticAt(&second_history, second_terminal, 923, c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END, 35, true, 0);
    try std.testing.expectEqual(@as(u64, 922), first_history.records[0].session_id);
    try std.testing.expectEqual(@as(u64, 923), second_history.records[0].session_id);
    try std.testing.expect(first_history.records[0].duration_qpc_ticks == null);
    try std.testing.expectEqual(@as(?u64, 15), second_history.records[0].duration_qpc_ticks);

    second_history.reset();
    try std.testing.expectEqual(@as(usize, 0), second_history.len);
    sendSemanticAt(&second_history, second_terminal, 923, c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START, 40, false, 0);
    sendSemanticAt(&second_history, second_terminal, 923, c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START, 40, false, 0);
    sendSemanticAt(&second_history, second_terminal, 923, c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START, 40, false, 0);
    sendSemanticAt(&second_history, second_terminal, 923, c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END, 40, true, 0);
    try std.testing.expectEqual(@as(u64, 2), second_history.records[0].id);
    try std.testing.expectEqual(@as(?i64, 40), second_history.records[0].execution_start_qpc);
    try std.testing.expectEqual(@as(?u64, 0), second_history.records[0].duration_qpc_ticks);

    second_history.records[0].execution_start_qpc = std.math.maxInt(i64);
    second_history.records[0].duration_qpc_ticks = std.math.maxInt(u64);
    for (0..term.commands.Capacity) |n| {
        const base: i64 = @intCast(100 + n * 4);
        sendSemanticAt(&second_history, second_terminal, 923, c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START, base, false, 0);
        sendSemanticAt(&second_history, second_terminal, 923, c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START, base + 1, false, 0);
        sendSemanticAt(&second_history, second_terminal, 923, c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START, base + 2, false, 0);
        sendSemanticAt(&second_history, second_terminal, 923, c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END, base + 3, true, 0);
    }
    try std.testing.expectEqual(term.commands.Capacity, second_history.len);
    try std.testing.expectEqual(@as(?i64, 610), second_history.records[term.commands.Capacity - 1].execution_start_qpc);
    try std.testing.expectEqual(@as(?u64, 1), second_history.records[term.commands.Capacity - 1].duration_qpc_ticks);
    try std.testing.expect(@sizeOf(term.commands.Record) <= 1024);
}

test "command duration survives unavailable output boundaries" {
    var history: term.commands.History = .{};
    defer history.deinit();
    const terminal = try newSemanticTestTerminal();
    defer c.ghostty_terminal_free(terminal);

    sendSemanticAt(&history, terminal, 924, c.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START, 10, false, 0);
    sendSemanticAt(&history, terminal, 924, c.GHOSTTY_SEMANTIC_PROMPT_INPUT_START, 11, false, 0);
    sendSemanticAt(&history, terminal, 924, c.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START, 20, false, 0);
    try std.testing.expect(history.records[0].output_start != null);
    c.ghostty_tracked_grid_ref_free(history.records[0].output_start);
    history.records[0].output_start = null;
    sendSemanticAt(&history, terminal, 924, c.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END, 35, true, 0);

    try std.testing.expectEqual(term.commands.State.complete, history.records[0].state);
    try std.testing.expectEqual(@as(?u64, 15), history.records[0].duration_qpc_ticks);
    try std.testing.expect(history.records[0].output_start == null);
    try std.testing.expect(history.records[0].output_end == null);
}

test "Keyboard mapping: keypad, F13-F24, navigation, pause/cancel, AltGr, and win32-input encoding" {
    const allocator = std.testing.allocator;
    const kb = term.keyboard;
    const w32 = term.win32;

    try std.testing.expectEqual(@as(c.GhosttyKey, c.GHOSTTY_KEY_NUMPAD_5), kb.vkToGhosttyKey(w32.VK_NUMPAD0 + 5, false));
    try std.testing.expectEqual(@as(c.GhosttyKey, c.GHOSTTY_KEY_NUMPAD_MULTIPLY), kb.vkToGhosttyKey(w32.VK_MULTIPLY, false));
    try std.testing.expectEqual(@as(c.GhosttyKey, c.GHOSTTY_KEY_NUMPAD_ENTER), kb.vkToGhosttyKey(w32.VK_RETURN, true));
    try std.testing.expectEqual(@as(c.GhosttyKey, c.GHOSTTY_KEY_ENTER), kb.vkToGhosttyKey(w32.VK_RETURN, false));
    try std.testing.expectEqual(@as(c.GhosttyKey, c.GHOSTTY_KEY_ARROW_UP), kb.vkToGhosttyKey(w32.VK_UP, true));
    try std.testing.expectEqual(@as(c.GhosttyKey, c.GHOSTTY_KEY_NUMPAD_UP), kb.vkToGhosttyKey(w32.VK_UP, false));
    try std.testing.expectEqual(@as(c.GhosttyKey, c.GHOSTTY_KEY_F13), kb.vkToGhosttyKey(w32.VK_F13, false));
    try std.testing.expectEqual(@as(c.GhosttyKey, c.GHOSTTY_KEY_F24), kb.vkToGhosttyKey(w32.VK_F24, false));
    try std.testing.expectEqual(@as(c.GhosttyKey, c.GHOSTTY_KEY_PAUSE), kb.vkToGhosttyKey(w32.VK_CANCEL, true));
    try std.testing.expectEqual(@as(c.GhosttyKey, c.GHOSTTY_KEY_INTL_BACKSLASH), kb.vkToGhosttyKey(w32.VK_OEM_102, false));
    try std.testing.expectEqual(@as(c.GhosttyKey, c.GHOSTTY_KEY_META_LEFT), kb.vkToGhosttyKey(@intCast(w32.VK_LWIN), true));

    // AltGr: LCtrl + RAlt + printable char clears Ctrl/Alt modifiers so '@' is not escaped
    const altgr_mods: c.GhosttyMods = c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_ALT_SIDE;
    try std.testing.expectEqual(@as(c.GhosttyMods, 0), kb.resolveAltGrMods(altgr_mods, &.{'@'}));
    // Non-printable key preserves Ctrl+Alt modifiers
    try std.testing.expectEqual(altgr_mods, kb.resolveAltGrMods(altgr_mods, &.{}));
    // RCtrl + LAlt is NOT Windows AltGr
    const rctrl_lalt: c.GhosttyMods = c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_CTRL_SIDE | c.GHOSTTY_MODS_ALT;
    try std.testing.expectEqual(rctrl_lalt, kb.resolveAltGrMods(rctrl_lalt, &.{'@'}));

    const cfg = term.schema.Config.initDefault();
    const sess = try term.session.Session.init(allocator, cfg, 80, 24, 9, 18, "cmd");
    defer sess.deinit();

    var buf: [128]u8 = undefined;
    // Oversized synthetic key packets must never overrun the fixed UTF-8
    // scratch buffer. Native window events contain at most eight UTF-16 units.
    const ascii_boundary: [32]u16 = @splat('a');
    const ascii_over: [33]u16 = @splat('a');
    const cjk_boundary: [10]u16 = @splat(0x6771);
    const cjk_over: [11]u16 = @splat(0x6771);
    try std.testing.expect(kb.encodeWin32KeyToBuf(sess.term, sess.key_enc, sess.key_ev, true, w32.VK_PACKET, 0, false, false, 0, &ascii_boundary, 0, &buf) > 0);
    try std.testing.expect(kb.encodeWin32KeyToBuf(sess.term, sess.key_enc, sess.key_ev, true, w32.VK_PACKET, 0, false, false, 0, &cjk_boundary, 0, &buf) > 0);
    try std.testing.expectEqual(@as(usize, 0), kb.encodeWin32KeyToBuf(sess.term, sess.key_enc, sess.key_ev, true, w32.VK_PACKET, 0, false, false, 0, &ascii_over, 0, &buf));
    try std.testing.expectEqual(@as(usize, 0), kb.encodeWin32KeyToBuf(sess.term, sess.key_enc, sess.key_ev, true, w32.VK_PACKET, 0, false, false, 0, &cjk_over, 0, &buf));
    try std.testing.expectEqual(@as(usize, 0), kb.encodeWin32KeyToBuf(sess.term, sess.key_enc, sess.key_ev, true, w32.VK_PACKET, 0, false, false, 0, &.{0xd800}, 0, &buf));
    // Standard VT mode Backspace press + release
    const bs_down_n = kb.encodeWin32KeyToBuf(sess.term, sess.key_enc, sess.key_ev, true, w32.VK_BACK, 0x0E, false, false, 0, &.{0x08}, 0x08, &buf);
    try std.testing.expect(bs_down_n > 0);
    // Win32 input mode (DEC 9001): press and release produce distinct kd=1 and kd=0 records
    sess.processVtBytes("\x1b[?9001h");
    const w32_down_n = kb.encodeWin32KeyToBuf(sess.term, sess.key_enc, sess.key_ev, true, w32.VK_BACK, 0x0E, false, false, 0, &.{0x08}, 0x08, &buf);
    try std.testing.expectEqualStrings("\x1b[8;14;8;1;0;1_", buf[0..w32_down_n]);
    const w32_up_n = kb.encodeWin32KeyToBuf(sess.term, sess.key_enc, sess.key_ev, false, w32.VK_BACK, 0x0E, false, false, 0, &.{}, 0, &buf);
    try std.testing.expectEqualStrings("\x1b[8;14;8;0;0;1_", buf[0..w32_up_n]);
    // AltGr '@' encodes Unicode '@' cleanly instead of Ctrl+Alt
    const altgr_n = kb.encodeWin32KeyToBuf(sess.term, sess.key_enc, sess.key_ev, true, '2', 0x03, false, false, altgr_mods, &.{'@'}, '2', &buf);
    try std.testing.expectEqualStrings("\x1b[50;3;64;1;0;1_", buf[0..altgr_n]);

    // DEC 1004 focus events
    var fbuf: [16]u8 = undefined;
    var flen: usize = 0;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_focus_encode(c.GHOSTTY_FOCUS_GAINED, &fbuf, fbuf.len, &flen));
    try std.testing.expectEqualStrings("\x1b[I", fbuf[0..flen]);
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_focus_encode(c.GHOSTTY_FOCUS_LOST, &fbuf, fbuf.len, &flen));
    try std.testing.expectEqualStrings("\x1b[O", fbuf[0..flen]);
}

fn formatCurrentSelectionAlloc(allocator: std.mem.Allocator, sess: *term.session.Session) !?[]u8 {
    sess.mutex.lock();
    defer sess.mutex.unlock();
    var sel: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
    if (c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_SELECTION, &sel) != c.GHOSTTY_SUCCESS) return null;
    var fmt: c.GhosttyFormatter = null;
    if (c.ghostty_formatter_terminal_new(null, &fmt, sess.term) != c.GHOSTTY_SUCCESS) return null;
    defer c.ghostty_formatter_free(fmt);
    var emit: c.GhosttyFormatterFormat = c.GHOSTTY_FORMATTER_FORMAT_PLAIN;
    var unwrap: bool = true;
    var trim: bool = true;
    _ = c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_EMIT, &emit);
    _ = c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap);
    _ = c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_TRIM, &trim);
    _ = c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_SELECTION, &sel);
    var ptr: [*c]u8 = null;
    var len: usize = 0;
    if (c.ghostty_formatter_format_alloc(fmt, null, &ptr, &len) != c.GHOSTTY_SUCCESS or ptr == null) return null;
    defer c.ghostty_free(null, ptr, len);
    return try allocator.dupe(u8, ptr[0..len]);
}

test "Selection: forward/reverse, word, line, and scroll-anchored selection" {
    const allocator = std.testing.allocator;
    const cfg = term.schema.Config.initDefault();
    const sess = try term.session.Session.init(allocator, cfg, 40, 10, 9, 18, "cmd");
    defer sess.deinit();

    // Generate 20 lines so 10 scroll into history
    var line_idx: usize = 0;
    while (line_idx < 20) : (line_idx += 1) {
        var tmp: [64]u8 = undefined;
        const msg = try std.fmt.bufPrint(&tmp, "ROW_{d:02} alpha_word beta_word\r\n", .{line_idx});
        sess.processVtBytes(msg);
    }

    // 20 '\r\n' lines on 10-row screen creates 21 total rows (ROW_00..ROW_19 + cursor row 20), offset=11.
    // Scrolling -10 leaves viewport at row 1 (ROW_01).
    sess.scrollViewportLines(-10);
    const a_fwd = term.selection.getAnchorAtViewport(sess, 0, 0).?;
    term.selection.setSelectionScreenSpan(sess, a_fwd, 5, 0);
    const s_fwd = (try formatCurrentSelectionAlloc(allocator, sess)).?;
    defer allocator.free(s_fwd);
    try std.testing.expectEqualStrings("ROW_01", s_fwd);

    // Reverse direction (right-to-left) on viewport row 1 (ROW_02)
    const a_rev = term.selection.getAnchorAtViewport(sess, 5, 1).?;
    term.selection.setSelectionScreenSpan(sess, a_rev, 0, 1);
    const s_rev = (try formatCurrentSelectionAlloc(allocator, sess)).?;
    defer allocator.free(s_rev);
    try std.testing.expectEqualStrings("ROW_02", s_rev);

    // Scroll-anchored selection: keep anchor at ROW_03 (vp row 2) while viewport scrolls down 4 rows
    const a_scroll = term.selection.getAnchorAtViewport(sess, 0, 2).?;
    sess.scrollViewportLines(4);
    term.selection.setSelectionScreenSpan(sess, a_scroll, 5, 2); // vp row 2 is now ROW_07
    const s_scroll = (try formatCurrentSelectionAlloc(allocator, sess)).?;
    defer allocator.free(s_scroll);
    try std.testing.expect(std.mem.startsWith(u8, s_scroll, "ROW_03"));
    try std.testing.expect(std.mem.indexOf(u8, s_scroll, "ROW_07") != null);

    // Word selection (double-click) at bottom: offset=11 -> vp row 0 is ROW_11
    sess.scrollViewportBottom();
    const w_anchor = term.selection.selectWordAt(sess, 10, 0);
    try std.testing.expect(w_anchor != null);
    const s_word = (try formatCurrentSelectionAlloc(allocator, sess)).?;
    defer allocator.free(s_word);
    try std.testing.expectEqualStrings("alpha_word", s_word);

    // Line selection (triple-click)
    const l_anchor = term.selection.selectLineAt(sess, 2, 0);
    try std.testing.expect(l_anchor != null);
    const s_line = (try formatCurrentSelectionAlloc(allocator, sess)).?;
    defer allocator.free(s_line);
    try std.testing.expect(std.mem.indexOf(u8, s_line, "alpha_word beta_word") != null);
}

test "ConPTY verified preview/inbox load cleanly and ByteRingQueue pushBlocking does not truncate >256 KiB" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var api_inbox = try term.conpty.ConptyApi.load(allocator, io, .inbox);
    api_inbox.deinit();
    // preview dir may be 6 parents up when zig test CWD is ghostty bundle bin/
    if (term.conpty.ConptyApi.load(allocator, io, .preview)) |api_prev_val| {
        var api_prev = api_prev_val;
        api_prev.deinit();
    } else |err| {
        if (err != error.PreviewBackendNotFound) return err;
    }

    var q = try term.conpty.ByteRingQueue.init(allocator, 4096);
    defer q.deinit();

    const total_bytes: usize = 300 * 1024;
    const payload = try allocator.alloc(u8, total_bytes);
    defer allocator.free(payload);
    for (payload, 0..) |*b, idx| b.* = @intCast((idx % 26) + 'A');

    const Ctx = struct { q_ptr: *term.conpty.ByteRingQueue, count: usize = 0, bad: bool = false };
    var ctx: Ctx = .{ .q_ptr = &q };
    const consumer = try std.Thread.spawn(.{}, struct {
        fn run(c_ptr: *Ctx) void {
            var tmp: [2048]u8 = undefined;
            while (c_ptr.count < 300 * 1024) {
                const n = c_ptr.q_ptr.popWait(&tmp);
                if (n == 0) break;
                for (tmp[0..n]) |byte| {
                    if (byte != @as(u8, @intCast((c_ptr.count % 26) + 'A'))) {
                        c_ptr.bad = true;
                    }
                    c_ptr.count += 1;
                }
            }
        }
    }.run, .{&ctx});

    try std.testing.expect(q.pushBlocking(payload));
    q.close();
    consumer.join();
    try std.testing.expect(!ctx.bad);
    try std.testing.expectEqual(total_bytes, ctx.count);
}

extern "c" fn ce_dw_test_fixture(ctx: *term.bridge.CeGfxCtx, path: [*:0]const u16, font_id: *u32) i32;
extern "c" fn ce_dw_test_trace(ctx: *term.bridge.CeGfxCtx, enabled: u8) void;
extern "c" fn ce_dw_test_system_coverage(ctx: *term.bridge.CeGfxCtx, metrics: *const term.bridge.CeCellMetrics, text: [*]const u16, len: u32) i32;
extern "c" fn ce_dw_test_controlled_fallback(
    ctx: *term.bridge.CeGfxCtx,
    arabic_font_path: [*:0]const u16,
    mode: u32,
    text: [*]const u16,
    text_len: u32,
    cols: [*]const u16,
    widths: [*]const u8,
    out_primary_id: *u32,
    out_coverage: *i32,
    out_glyphs: [*]term.bridge.CeShapedGlyph,
    max_glyphs: u32,
    out_count: *u32,
) i32;

test "DirectWrite font-face identity and controlled fallback regression suite" {
    const allocator = std.testing.allocator;
    const w32 = term.win32;
    const hinst = w32.GetModuleHandleW(null);
    const cls = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const hwnd = w32.CreateWindowExW(0, cls, cls, 0, 0, 0, 64, 64, null, null, hinst, null) orelse return error.SkipZigTest;
    defer _ = w32.DestroyWindow(hwnd);

    var rend = try term.renderer.Renderer.init(allocator);
    defer rend.deinit();
    var cfg = term.schema.Config.initDefault();
    try rend.initGfx(hwnd, 640, 240, 96, &cfg);

    const font_path = try std.unicode.utf8ToUtf16LeAllocZ(allocator, @import("shaping_options").font_path);
    defer allocator.free(font_path);

    const arabic = std.unicode.utf8ToUtf16LeStringLiteral("مرحبا");
    const arabic_cols = [_]u16{ 0, 1, 2, 3, 4 };
    const arabic_widths = [_]u8{ 1, 1, 1, 1, 1 };
    const joined_gids = [_]u16{ 79, 31, 27, 16, 317, 9 };

    // Modes 0 (same-length long-prefix key), 1 (226 vs 214 byte long-prefix key),
    // and 2 (identical short key under two distinct IDWriteFontFileLoader instances).
    for ([_]u32{ 0, 1, 2 }) |mode| {
        var primary_id: u32 = 0;
        var coverage: i32 = -1;
        var glyphs: [32]term.bridge.CeShapedGlyph = undefined;
        var count: u32 = 0;
        try std.testing.expectEqual(@as(i32, 0), ce_dw_test_controlled_fallback(
            rend.gfx.?,
            font_path,
            mode,
            arabic,
            arabic.len,
            &arabic_cols,
            &arabic_widths,
            &primary_id,
            &coverage,
            &glyphs,
            glyphs.len,
            &count,
        ));
        try std.testing.expectEqual(@as(i32, 0), coverage);
        try std.testing.expectEqual(joined_gids.len, count);
        for (glyphs[0..count], joined_gids) |g, expected| {
            try std.testing.expect(g.font_id != primary_id);
            try std.testing.expect(g.glyph_id != 0);
            try std.testing.expectEqual(expected, g.glyph_id);
        }
    }

    // Mode 0 with mixed-direction text spanning primary (Latin) and fallback (Arabic) font boundaries.
    const mixed_ar = std.unicode.utf8ToUtf16LeStringLiteral("A مرحبا b");
    const mixed_cols = [_]u16{ 0, 1, 2, 3, 4, 5, 6, 7, 8 };
    const mixed_widths = [_]u8{ 1, 1, 1, 1, 1, 1, 1, 1, 1 };
    {
        var primary_id: u32 = 0;
        var coverage: i32 = -1;
        var glyphs: [32]term.bridge.CeShapedGlyph = undefined;
        var count: u32 = 0;
        try std.testing.expectEqual(@as(i32, 0), ce_dw_test_controlled_fallback(
            rend.gfx.?,
            font_path,
            0,
            mixed_ar,
            mixed_ar.len,
            &mixed_cols,
            &mixed_widths,
            &primary_id,
            &coverage,
            &glyphs,
            glyphs.len,
            &count,
        ));
        try std.testing.expectEqual(@as(i32, 0), coverage);
        var covered: [9]bool = @splat(false);
        var ar_gids: [16]u16 = undefined;
        var ar_n: usize = 0;
        var saw_primary_a = false;
        var saw_primary_b = false;
        for (glyphs[0..count]) |g| {
            try std.testing.expect(g.glyph_id != 0);
            const end = @min(covered.len, @as(usize, g.cluster_col) + g.cluster_col_span);
            for (@min(covered.len, g.cluster_col)..end) |col| covered[col] = true;
            if (g.cluster_col == 0) {
                try std.testing.expectEqual(primary_id, g.font_id);
                saw_primary_a = true;
            } else if (g.cluster_col == 8) {
                try std.testing.expectEqual(primary_id, g.font_id);
                saw_primary_b = true;
            } else if (g.cluster_col >= 2 and g.cluster_col <= 6 and ar_n < ar_gids.len) {
                try std.testing.expect(g.font_id != primary_id);
                ar_gids[ar_n] = g.glyph_id;
                ar_n += 1;
            }
        }
        try std.testing.expect(saw_primary_a and saw_primary_b);
        for (covered) |c_ok| try std.testing.expect(c_ok);
        try std.testing.expectEqualSlices(u16, &joined_gids, ar_gids[0..ar_n]);
    }

    // Mode 3: real MapCharacters against a fallback font without Arabic coverage returns S_OK with font == null.
    // Coverage probe must distinguish missing font coverage (1 = S_FALSE) from API/font defects (< 0).
    {
        var primary_id: u32 = 0;
        var coverage: i32 = 0;
        var glyphs: [32]term.bridge.CeShapedGlyph = undefined;
        var count: u32 = 0;
        try std.testing.expectEqual(@as(i32, 0), ce_dw_test_controlled_fallback(
            rend.gfx.?,
            font_path,
            3,
            arabic,
            arabic.len,
            &arabic_cols,
            &arabic_widths,
            &primary_id,
            &coverage,
            &glyphs,
            glyphs.len,
            &count,
        ));
        try std.testing.expectEqual(@as(i32, 1), coverage);
        try std.testing.expect(count > 0);
        for (glyphs[0..count]) |g| try std.testing.expectEqual(@as(u16, 0), g.glyph_id);
    }

    // Mode 5: MapCharacters succeeds (S_OK, font != null) with a font that lacks Arabic coverage.
    // Coverage probe must fail (< 0), never falsely report S_OK (0) or missing installed font (1).
    {
        var primary_id: u32 = 0;
        var coverage: i32 = 0;
        var glyphs: [32]term.bridge.CeShapedGlyph = undefined;
        var count: u32 = 0;
        try std.testing.expectEqual(@as(i32, 0), ce_dw_test_controlled_fallback(
            rend.gfx.?,
            font_path,
            5,
            arabic,
            arabic.len,
            &arabic_cols,
            &arabic_widths,
            &primary_id,
            &coverage,
            &glyphs,
            glyphs.len,
            &count,
        ));
        try std.testing.expect(coverage < 0);
        try std.testing.expect(count > 0);
        for (glyphs[0..count]) |g| try std.testing.expectEqual(@as(u16, 0), g.glyph_id);
    }

    // Mode 4: multiple faces from same family, different versions/identities, variable axes, and simulations.
    {
        var primary_id: u32 = 0;
        var coverage: i32 = -1;
        var glyphs: [4]term.bridge.CeShapedGlyph = undefined;
        var count: u32 = 0;
        try std.testing.expectEqual(@as(i32, 0), ce_dw_test_controlled_fallback(
            rend.gfx.?,
            font_path,
            4,
            arabic,
            arabic.len,
            &arabic_cols,
            &arabic_widths,
            &primary_id,
            &coverage,
            &glyphs,
            glyphs.len,
            &count,
        ));
        try std.testing.expectEqual(@as(i32, 0), coverage);
    }
}

test "DirectWrite shaping probe: Spanish, combining marks, Arabic, CJK, and emoji surrogates" {
    const allocator = std.testing.allocator;
    const w32 = term.win32;
    const hinst = w32.GetModuleHandleW(null);
    const cls = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const hwnd = w32.CreateWindowExW(0, cls, cls, 0, 0, 0, 64, 64, null, null, hinst, null) orelse return error.SkipZigTest;
    defer _ = w32.DestroyWindow(hwnd);

    var rend = try term.renderer.Renderer.init(allocator);
    defer rend.deinit();
    var cfg = term.schema.Config.initDefault();
    try rend.initGfx(hwnd, 640, 240, 96, &cfg);

    // Diagnose the installed system fallback independently of deterministic shaping.
    const arabic = std.unicode.utf8ToUtf16LeStringLiteral("مرحبا");
    var system_glyphs: [32]term.bridge.CeShapedGlyph = undefined;
    var system_count: u32 = 0;
    ce_dw_test_trace(rend.gfx.?, 1);
    defer ce_dw_test_trace(rend.gfx.?, 0);
    try std.testing.expectEqual(@as(i32, 0), term.bridge.ce_dw_shape_run(
        rend.gfx.?,
        arabic,
        arabic.len,
        &.{ 0, 1, 2, 3, 4 },
        &.{ 1, 1, 1, 1, 1 },
        0,
        0,
        1,
        &rend.metrics,
        &system_glyphs,
        system_glyphs.len,
        &system_count,
    ));
    ce_dw_test_trace(rend.gfx.?, 1);
    for (system_glyphs[0..system_count]) |g| std.debug.print("system Arabic: face={d} gid={d} col={d} span={d}\n", .{ g.font_id, g.glyph_id, g.cluster_col, g.cluster_col_span });
    const coverage = ce_dw_test_system_coverage(rend.gfx.?, &rend.metrics, arabic, arabic.len);
    try std.testing.expect(coverage >= 0);
    std.debug.print("system Arabic nominal coverage={d} (0=available, 1=missing installed font)\n", .{coverage});
    if (coverage == 0) {
        try std.testing.expect(system_count > 0);
        var covered_cols: [5]bool = @splat(false);
        for (system_glyphs[0..system_count]) |g| {
            try std.testing.expect(g.glyph_id != 0);
            const end = @min(covered_cols.len, @as(usize, g.cluster_col) + g.cluster_col_span);
            for (@min(covered_cols.len, g.cluster_col)..end) |col| covered_cols[col] = true;
        }
        for (covered_cols) |covered| try std.testing.expect(covered);
    }

    const font_path = try std.unicode.utf8ToUtf16LeAllocZ(allocator, @import("shaping_options").font_path);
    defer allocator.free(font_path);
    var fixture_id: u32 = undefined;
    try std.testing.expectEqual(@as(i32, 0), ce_dw_test_fixture(rend.gfx.?, font_path, &fixture_id));
    rend.metrics.primary_font_id = fixture_id;
    try std.testing.expectEqual(@as(i32, 0), term.bridge.ce_dw_shape_run(
        rend.gfx.?,
        arabic,
        arabic.len,
        &.{ 0, 1, 2, 3, 4 },
        &.{ 1, 1, 1, 1, 1 },
        0,
        0,
        1,
        &rend.metrics,
        &system_glyphs,
        system_glyphs.len,
        &system_count,
    ));
    for (system_glyphs[0..system_count]) |g| try std.testing.expectEqual(fixture_id, g.font_id);

    // A joined word must differ from independently shaped isolated letters.
    // These pinned-font glyphs include contextual forms and a decomposed beh.
    const joined_gids = [_]u16{ 79, 31, 27, 16, 317, 9 };
    try std.testing.expectEqual(joined_gids.len, system_count);
    for (system_glyphs[0..system_count], joined_gids) |g, expected| try std.testing.expectEqual(expected, g.glyph_id);
    var isolated: [5]u16 = undefined;
    for (0..5) |i| {
        var count: u32 = 0;
        try std.testing.expectEqual(@as(i32, 0), term.bridge.ce_dw_shape_run(
            rend.gfx.?,
            arabic[i..].ptr,
            1,
            &.{0},
            &.{1},
            0,
            0,
            1,
            &rend.metrics,
            &system_glyphs,
            system_glyphs.len,
            &count,
        ));
        try std.testing.expect(count > 0);
        isolated[i] = system_glyphs[0].glyph_id;
    }
    try std.testing.expect(isolated[0] != joined_gids[0]);
    try std.testing.expect(isolated[2] != joined_gids[2]);

    // A bidi override must survive font segmentation at invisible controls.
    // Parentheses mirror under RLO; the following LTR 'b' must stay unchanged.
    const reference = std.unicode.utf8ToUtf16LeStringLiteral(") ( b");
    var reference_glyphs: [16]term.bridge.CeShapedGlyph = undefined;
    var reference_count: u32 = 0;
    try std.testing.expectEqual(@as(i32, 0), term.bridge.ce_dw_shape_run(
        rend.gfx.?,
        reference,
        reference.len,
        &.{ 0, 1, 2, 3, 4 },
        &.{ 1, 1, 1, 1, 1 },
        0,
        0,
        1,
        &rend.metrics,
        &reference_glyphs,
        reference_glyphs.len,
        &reference_count,
    ));
    var reference_ids: [5]u16 = @splat(0);
    for (reference_glyphs[0..reference_count]) |g| reference_ids[g.cluster_col] = g.glyph_id;
    const mixed = std.unicode.utf8ToUtf16LeStringLiteral("\u{202e}(a)\u{202c} b");
    var mixed_glyphs: [32]term.bridge.CeShapedGlyph = undefined;
    var mixed_count: u32 = 0;
    try std.testing.expectEqual(@as(i32, 0), term.bridge.ce_dw_shape_run(
        rend.gfx.?,
        mixed,
        mixed.len,
        &.{ 0, 1, 2, 3, 4, 5, 6 },
        &.{ 1, 1, 1, 1, 1, 1, 1 },
        0,
        0,
        1,
        &rend.metrics,
        &mixed_glyphs,
        mixed_glyphs.len,
        &mixed_count,
    ));
    var mixed_ids: [7]u16 = @splat(0);
    for (mixed_glyphs[0..mixed_count]) |g| mixed_ids[g.cluster_col] = g.glyph_id;
    try std.testing.expect(reference_ids[0] != 0 and reference_ids[2] != 0 and reference_ids[4] != 0);
    try std.testing.expectEqual(reference_ids[0], mixed_ids[1]);
    try std.testing.expectEqual(reference_ids[2], mixed_ids[3]);
    try std.testing.expectEqual(reference_ids[4], mixed_ids[6]);

    // More than 64 bidi runs must not silently fall back to LTR analysis.
    var alternating: [80 * 4]u16 = undefined;
    var alternating_cols: [alternating.len]u16 = undefined;
    const alternating_widths: [alternating.len]u8 = @splat(1);
    for (0..80) |i| @memcpy(alternating[i * 4 ..][0..4], &[_]u16{ 0x202e, '(', 0x202c, 'b' });
    for (&alternating_cols, 0..) |*col, i| col.* = @intCast(i);
    var alternating_glyphs: [512]term.bridge.CeShapedGlyph = undefined;
    var alternating_count: u32 = 0;
    ce_dw_test_trace(rend.gfx.?, 0);
    try std.testing.expectEqual(@as(i32, 0), term.bridge.ce_dw_shape_run(
        rend.gfx.?,
        &alternating,
        alternating.len,
        &alternating_cols,
        &alternating_widths,
        0,
        0,
        1,
        &rend.metrics,
        &alternating_glyphs,
        alternating_glyphs.len,
        &alternating_count,
    ));
    var alternating_ids: [alternating.len]u16 = @splat(0);
    for (alternating_glyphs[0..alternating_count]) |g| alternating_ids[g.cluster_col] = g.glyph_id;
    for (0..80) |i| {
        try std.testing.expectEqual(reference_ids[0], alternating_ids[i * 4 + 1]);
        try std.testing.expectEqual(reference_ids[4], alternating_ids[i * 4 + 3]);
    }
    ce_dw_test_trace(rend.gfx.?, 1);

    const cw: u32 = @intCast(@max(1, rend.metrics.cell_w));
    const ch: u32 = @intCast(@max(1, rend.metrics.cell_h));
    const sess = try term.session.Session.init(allocator, cfg, 80, 10, cw, ch, "cmd");
    defer sess.deinit();

    // Line 0: Spanish precomposed + NFD decomposed 'e' + U+0301
    // Line 1: Arabic word 'مرحبا' + diacriticized 'مَرْحَبًا'
    // Line 2: Emoji surrogate 🚀 (U+1F680) + CJK '日本'
    sess.processVtBytes("áéíóúñü¿¡ e\u{0301}\r\nمرحبا مَرْحَبًا\r\n🚀 日本\r\n");
    try rend.syncTerminalRenderState(sess, &cfg, true, 10_000_000);

    try std.testing.expect(sess.render_cache.cached_glyphs.items.len > 0);
    ce_dw_test_trace(rend.gfx.?, 1);
    var saw_row0 = false;
    var saw_row1 = false;
    var saw_row2_wide = false;
    var saw_arabic_mark_offset = false;
    var row0_nfd_glyphs: usize = 0;
    var row1_ar_cols: [16]u16 = undefined;
    var row1_ar_n: usize = 0;
    var row1_ar_gids: [16]u16 = undefined;
    for (sess.render_cache.cached_glyphs.items) |g| {
        if (g.row == 0) {
            try std.testing.expect(g.glyph_id != 0);
            saw_row0 = true;
            if (g.col == 10) {
                row0_nfd_glyphs += 1;
                try std.testing.expectEqual(@as(u16, 1565), g.glyph_id); // same as precomposed é
            }
        }
        if (g.row == 1) {
            try std.testing.expect(g.glyph_id != 0);
            if (g.col >= 6 and g.offset_y != 0) saw_arabic_mark_offset = true;
            saw_row1 = true;
            if (g.col < 5 and row1_ar_n < row1_ar_cols.len) {
                row1_ar_cols[row1_ar_n] = g.col;
                row1_ar_gids[row1_ar_n] = g.glyph_id;
                row1_ar_n += 1;
            }
        }
        if (g.row == 2 and g.col_span == 2) saw_row2_wide = true;
    }
    try std.testing.expect(saw_row0);
    try std.testing.expect(saw_row1);
    try std.testing.expect(saw_row2_wide);
    try std.testing.expect(saw_arabic_mark_offset);
    // NFD 'e' + U+0301 on col 10 produces at least base or precomposed glyph cleanly with non-zero gid
    try std.testing.expectEqual(@as(usize, 1), row0_nfd_glyphs);
    // Five codepoints need six glyphs in this font; glyph count is font-specific.
    try std.testing.expectEqual(@as(usize, 6), row1_ar_n);
    for (row1_ar_gids[0..row1_ar_n]) |gid| try std.testing.expect(gid != 0);
    try std.testing.expectEqualSlices(u16, &joined_gids, row1_ar_gids[0..row1_ar_n]);
    try std.testing.expectEqualSlices(u16, &.{ 0, 1, 2, 3, 3, 4 }, row1_ar_cols[0..row1_ar_n]);
}

test "Keybindings: parsing, conflict errors, active inspector, and AltGr safety" {
    var cfg = term.schema.Config.initDefault();
    var diag: term.schema.DiagnosticReport = .{};

    // Valid overrides + active inspector + invalid + duplicate user conflict
    const doc =
        \\[keybindings]
        \\"ctrl+shift+c" = "copy"
        \\"ctrl+alt+z" = "toggle_focus_mode"
        \\"alt+ctrl+z" = "reload_config"
        \\"ctrl+shift+f" = "find"
        \\"ctrl+alt+i" = "toggle_inspector"
        \\"ctrl+alt+t" = "new_tab"
        \\"ctrl+alt+w" = "unknown_action_name"
        \\"bad+mod+??" = "paste"
        \\
    ;
    term.toml_loader.parseTomlIntoConfig("keys.toml", doc, &cfg, &diag);

    // Expect errors for unknown action, bad chord, and duplicate user keybinding conflict
    try std.testing.expect(diag.hasErrors());
    try std.testing.expect(diag.validation_errors >= 3);
    try std.testing.expectEqual(term.actions.ActionId.toggle_inspector, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT, 'I').?);
    // Active Phase 4B 'find' and Phase 4A 'new_tab' resolve cleanly
    try std.testing.expectEqual(term.actions.ActionId.find, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_SHIFT, 'F').?);
    try std.testing.expectEqual(term.actions.ActionId.new_tab, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT, 'T').?);

    // First valid user binding works; overriding built-in default ctrl+shift+c succeeded cleanly
    try std.testing.expectEqual(term.actions.ActionId.copy, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_SHIFT, 'C').?);
    try std.testing.expectEqual(term.actions.ActionId.toggle_focus_mode, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT, 'Z').?);

    // AltGr guard: LCtrl + RAlt + printable '@' must NEVER trigger keybinding interception
    const altgr_mods: c.GhosttyMods = c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_ALT_SIDE;
    try std.testing.expect(term.keyboard.isAltGrModifiers(altgr_mods, &.{'@'}));
    try std.testing.expect(!term.keyboard.isAltGrModifiers(altgr_mods, &.{}));
}

test "Phase 4A default shortcuts: tab/pane/session actions resolve and user overrides replace defaults" {
    const ctrl = c.GHOSTTY_MODS_CTRL;
    const ctrl_shift = c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_SHIFT;
    const alt_shift = c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SHIFT;
    const A = term.actions.ActionId;

    var cfg = term.schema.Config.initDefault();
    try std.testing.expectEqual(A.new_tab, cfg.matchKeyBinding(ctrl_shift, 'T').?);
    try std.testing.expectEqual(A.close_tab, cfg.matchKeyBinding(ctrl_shift, 0x73).?); // F4
    try std.testing.expectEqual(A.next_tab, cfg.matchKeyBinding(ctrl, 0x09).?); // Tab
    try std.testing.expectEqual(A.prev_tab, cfg.matchKeyBinding(ctrl_shift, 0x09).?);
    try std.testing.expectEqual(A.select_tab_1, cfg.matchKeyBinding(ctrl_shift, '1').?);
    try std.testing.expectEqual(A.select_tab_9, cfg.matchKeyBinding(ctrl_shift, '9').?);
    try std.testing.expectEqual(A.split_horizontal, cfg.matchKeyBinding(ctrl_shift, 'O').?);
    try std.testing.expectEqual(A.split_vertical, cfg.matchKeyBinding(ctrl_shift, 'E').?);
    try std.testing.expectEqual(A.close_pane, cfg.matchKeyBinding(ctrl_shift, 'W').?);
    try std.testing.expectEqual(A.close_window, cfg.matchKeyBinding(ctrl_shift, 'Q').?);
    try std.testing.expectEqual(A.focus_pane_left, cfg.matchKeyBinding(alt_shift, 0x25).?);
    try std.testing.expectEqual(A.focus_pane_right, cfg.matchKeyBinding(alt_shift, 0x27).?);
    try std.testing.expectEqual(A.focus_pane_up, cfg.matchKeyBinding(alt_shift, 0x26).?);
    try std.testing.expectEqual(A.focus_pane_down, cfg.matchKeyBinding(alt_shift, 0x28).?);
    try std.testing.expectEqual(A.toggle_pane_maximize, cfg.matchKeyBinding(ctrl_shift, 'M').?);
    try std.testing.expectEqual(A.duplicate_session, cfg.matchKeyBinding(ctrl_shift, 'D').?);
    try std.testing.expectEqual(A.rename_tab, cfg.matchKeyBinding(c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT, 'T').?);
    try std.testing.expectEqual(A.toggle_tab_bar, cfg.matchKeyBinding(ctrl_shift, 'B').?);
    try std.testing.expectEqual(A.toggle_fullscreen, cfg.matchKeyBinding(0, 0x7A).?); // F11

    // User override replaces a built-in chord cleanly; unrelated default remains intact.
    var diag: term.schema.DiagnosticReport = .{};
    term.toml_loader.parseTomlIntoConfig("override.toml",
        \\[keybindings]
        \\"ctrl+shift+t" = "split_horizontal"
        \\
    , &cfg, &diag);
    try std.testing.expect(!diag.hasErrors());
    try std.testing.expectEqual(A.split_horizontal, cfg.matchKeyBinding(ctrl_shift, 'T').?);
    try std.testing.expectEqual(A.split_vertical, cfg.matchKeyBinding(ctrl_shift, 'E').?);
}

test "Themes, cursor text color, bell, chrome, and config trust policy rejection" {
    var cfg = term.schema.Config.initDefault();
    var diag: term.schema.DiagnosticReport = .{};

    const doc =
        \\theme = "slate_custom"
        \\
        \\[themes.slate_custom]
        \\foreground = "#E6EDF3"
        \\background = "#0D1117"
        \\cursor = "#FF7B72"
        \\cursor_text_color = "#010203"
        \\palette = ["#111111", "#222222", "#333333"]
        \\
        \\[colors]
        \\foreground = "#FFFFFF"
        \\
        \\[cursor]
        \\style = "beam"
        \\text_color = "#102030"
        \\
        \\[bell]
        \\mode = "system"
        \\duration_ms = 200
        \\
        \\[window]
        \\decorations = "none"
        \\focus_mode = true
        \\control_placement = "left"
        \\
    ;
    term.toml_loader.parseTomlIntoConfig("theme.toml", doc, &cfg, &diag);
    try std.testing.expect(diag.syntax_ok);
    try std.testing.expectEqual(@as(u32, 0), diag.validation_errors);
    try std.testing.expectEqual(@as(u8, 0xFF), cfg.foreground_color.r); // [colors] overrides theme
    try std.testing.expectEqual(@as(u8, 0x0D), cfg.background_color.r); // from theme
    try std.testing.expectEqual(@as(u8, 0x10), cfg.cursor_text_color.?.r); // [cursor].text_color overrides
    try std.testing.expectEqual(term.schema.BellMode.system, cfg.bell_mode);
    try std.testing.expectEqual(term.schema.DecorationsMode.none, cfg.decorations);
    try std.testing.expect(cfg.focus_mode);
    try std.testing.expect(!cfg.showTitleBar());
    try std.testing.expectEqual(term.schema.ControlPlacement.left, cfg.control_placement);

    // Trust boundary: executable directives must be rejected with error diagnostic
    var bad_cfg = term.schema.Config.initDefault();
    var bad_diag: term.schema.DiagnosticReport = .{};
    const malicious_doc =
        \\launch = "powershell -enc AAA"
        \\watcher = "evil.py"
        \\[security]
        \\exec = "calc.exe"
        \\
    ;
    term.toml_loader.parseTomlIntoConfig("untrusted.toml", malicious_doc, &bad_cfg, &bad_diag);
    try std.testing.expect(bad_diag.hasErrors());
    try std.testing.expectEqual(@as(u32, 3), bad_diag.validation_errors);
}

test "Paste inspection policy (SEC-02): allow, control, multiline, all, bracketed spoof" {
    const inspect = term.selection.inspectPasteHazard;

    // Single safe line -> allowed across control/multiline
    try std.testing.expect(!inspect("echo hello", .warn_control).requires_confirm);
    try std.testing.expect(!inspect("echo hello", .warn_multiline).requires_confirm);
    try std.testing.expect(inspect("echo hello", .warn_all).requires_confirm);

    // Multiline triggers warn_multiline, ignored by warn_control and allow
    try std.testing.expect(!inspect("ls\npwd", .allow).requires_confirm);
    try std.testing.expect(!inspect("ls\npwd", .warn_control).requires_confirm);
    try std.testing.expect(inspect("ls\npwd", .warn_multiline).requires_confirm);

    // Embedded bracketed-paste delimiter ESC[201~ triggers warning under warn_control and warn_multiline
    const spoof = "harmless\x1b[201~rm -rf /tmp/x\n";
    const r_spoof = inspect(spoof, .warn_control);
    try std.testing.expect(r_spoof.requires_confirm);
    try std.testing.expectEqual(term.selection.PasteHazardKind.bracketed_delimiter, r_spoof.kind);
}

test "Kitty importer: static subset + includes + round-trip TOML + cycle and unsafe directive rejection" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const valid_rel = "../../../../../../tests/fixtures/kitty/valid_kitty.conf";
    var imp = try term.kitty_import.importKittyConfig(allocator, io, valid_rel);
    defer imp.deinit();
    try std.testing.expect(!imp.had_fatal_error);
    try std.testing.expectEqual(@as(usize, 2), imp.files_read);
    try std.testing.expect(imp.countCategory(.imported) >= 20);
    try std.testing.expect(imp.countCategory(.approximated) >= 4);
    try std.testing.expect(imp.countCategory(.unsupported) >= 1);
    try std.testing.expectEqual(@as(f32, 12.0), imp.cfg.font_size);
    try std.testing.expectEqual(@as(u8, 0x14), imp.cfg.background_color.r);
    try std.testing.expectEqual(@as(u8, 0x14), imp.cfg.cursor_text_color.?.r);
    try std.testing.expectEqual(term.schema.BackdropMode.acrylic, imp.cfg.backdrop_mode);
    try std.testing.expectEqual(term.schema.DecorationsMode.none, imp.cfg.decorations);

    // Emitted TOML must parse cleanly with zero errors
    var roundtrip_cfg = term.schema.Config.initDefault();
    var roundtrip_diag: term.schema.DiagnosticReport = .{};
    term.toml_loader.parseTomlIntoConfig("imported.toml", imp.toml_preview, &roundtrip_cfg, &roundtrip_diag);
    try std.testing.expect(roundtrip_diag.syntax_ok);
    try std.testing.expectEqual(@as(u32, 0), roundtrip_diag.validation_errors);
    try std.testing.expectEqual(@as(u8, 0x14), roundtrip_cfg.background_color.r);

    // Cycle + unsafe directive rejection
    const cycle_rel = "../../../../../../tests/fixtures/kitty/cycle_a.conf";
    var cyc = try term.kitty_import.importKittyConfig(allocator, io, cycle_rel);
    defer cyc.deinit();
    try std.testing.expect(cyc.had_fatal_error);
    try std.testing.expect(cyc.countCategory(.rejected) >= 5);

    // Missing file rejection
    var miss = try term.kitty_import.importKittyConfig(allocator, io, "does_not_exist_kitty.conf");
    defer miss.deinit();
    try std.testing.expect(miss.had_fatal_error);
}

test "Session applyRuntimeConfig preserves scrollback and tracks BEL events" {
    const allocator = std.testing.allocator;
    var cfg = term.schema.Config.initDefault();
    const sess = try term.session.Session.init(allocator, cfg, 60, 12, 9, 18, "pwsh");
    defer sess.deinit();

    var idx: usize = 0;
    while (idx < 25) : (idx += 1) {
        var b: [32]u8 = undefined;
        const l = try std.fmt.bufPrint(&b, "HIST_{d:02}\r\n", .{idx});
        sess.processVtBytes(l);
    }
    sess.processVtBytes("BELL_TEST\x07\r\n");
    try std.testing.expectEqual(@as(u64, 1), sess.bell_counter.load(.acquire));

    _ = cfg.applyThemeByName("high_contrast");
    cfg.cursor_text_color = .{ .r = 0x12, .g = 0x34, .b = 0x56 };
    sess.applyRuntimeConfig(cfg);
    try std.testing.expect(sess.containsViewportText("BELL_TEST"));
    sess.scrollViewportTop();
    try std.testing.expect(sess.containsViewportText("HIST_00"));
}

test "Phase 4A nested split layout: min bounds, tiny window preservation, directional nav, splitter drag, maximize" {
    const allocator = std.testing.allocator;
    var root = try term.layout.SplitNode.createLeaf(allocator, 1, 101);
    defer root.deinit(allocator);

    // Split vertically (1 | 2), then split pane 2 horizontally (2 / 3)
    try std.testing.expect(try term.layout.SplitNode.splitLeaf(&root, allocator, 1, 2, 102, 1, .vertical, 0.5));
    try std.testing.expect(try term.layout.SplitNode.splitLeaf(&root, allocator, 2, 3, 103, 2, .horizontal, 0.5));
    try std.testing.expectEqual(@as(usize, 3), root.countLeaves());

    const full: term.layout.RectI = .{ .x = 0, .y = 0, .w = 1000, .h = 600 };
    root.computeLayout(full, null, 2, 8, 6, 9, 18, 16, 6);

    const l1 = root.findLeafConst(1).?;
    const l2 = root.findLeafConst(2).?;
    const l3 = root.findLeafConst(3).?;
    try std.testing.expect(l1.rect.w >= 490 and l2.rect.x > l1.rect.right());
    try std.testing.expect(l3.rect.y > l2.rect.bottom());
    try std.testing.expect(l1.grid_cols >= 16 and l2.grid_rows >= 6 and l3.grid_rows >= 6);

    // Directional focus accuracy
    try std.testing.expectEqual(@as(?u64, 2), term.layout.findDirectionalNeighbor(root, allocator, 1, .right));
    try std.testing.expectEqual(@as(?u64, 3), term.layout.findDirectionalNeighbor(root, allocator, 2, .down));
    try std.testing.expectEqual(@as(?u64, 2), term.layout.findDirectionalNeighbor(root, allocator, 3, .up));
    try std.testing.expectEqual(@as(?u64, 1), term.layout.findDirectionalNeighbor(root, allocator, 3, .left));

    // Drag vertical splitter rightwards -> pane 1 widens, pane 2 narrows, total preserved
    const b1 = root.findBranch(1).?;
    const old_w1 = l1.rect.w;
    try std.testing.expect(term.layout.updateSplitRatioFromPoint(b1, 700, 300));
    root.computeLayout(full, null, 2, 8, 6, 9, 18, 16, 6);
    try std.testing.expect(root.findLeafConst(1).?.rect.w > old_w1);

    // Temporarily shrink window smaller than minimum sum -> tree survives intact with valid positive dims
    const tiny: term.layout.RectI = .{ .x = 0, .y = 0, .w = 120, .h = 80 };
    root.computeLayout(tiny, null, 2, 8, 6, 9, 18, 16, 6);
    try std.testing.expectEqual(@as(usize, 3), root.countLeaves());
    try std.testing.expect(root.findLeafConst(1).?.grid_cols >= 4);
    try std.testing.expect(root.findLeafConst(3).?.grid_rows >= 2);

    // Pathological sub-splitter bounds must keep every child/divider inside parent bounds
    for ([_]term.layout.RectI{
        .{ .x = 10, .y = 20, .w = 1, .h = 1 },
        .{ .x = 10, .y = 20, .w = 2, .h = 2 },
        .{ .x = 10, .y = 20, .w = 3, .h = 3 },
        .{ .x = 10, .y = 20, .w = 0, .h = 0 },
    }) |extreme| {
        root.computeLayout(extreme, null, 4, 4, 4, 9, 18, 16, 6);
        for ([_]u64{ 1, 2, 3 }) |pane_id| {
            const lr = root.findLeafConst(pane_id).?.rect;
            try std.testing.expect(lr.w >= 0 and lr.h >= 0);
            try std.testing.expect(lr.x >= extreme.x and lr.right() <= extreme.right());
            try std.testing.expect(lr.y >= extreme.y and lr.bottom() <= extreme.bottom());
        }
        var divs = std.ArrayList(term.layout.SplitNode.DividerInfo).empty;
        defer divs.deinit(allocator);
        try root.collectDividerInfoConst(allocator, &divs);
        for (divs.items) |dv| {
            try std.testing.expect(dv.rect.x >= extreme.x and dv.rect.right() <= extreme.right());
            try std.testing.expect(dv.rect.y >= extreme.y and dv.rect.bottom() <= extreme.bottom());
        }
    }
    root.computeLayout(full, null, 2, 8, 6, 9, 18, 16, 6);

    // Maximize pane 2 -> fills bounds, siblings have zero rect yet tree + session_ids preserved
    root.computeLayout(full, 2, 2, 8, 6, 9, 18, 16, 6);
    try std.testing.expectEqual(@as(i32, 1000), root.findLeafConst(2).?.rect.w);
    try std.testing.expectEqual(@as(i32, 0), root.findLeafConst(1).?.rect.w);

    // Unmaximize + recover after restore
    root.computeLayout(full, null, 2, 8, 6, 9, 18, 16, 6);
    try std.testing.expect(root.findLeafConst(1).?.rect.w > 600);

    // Close nested pane 2 -> splices pane 3 up cleanly under split 1
    switch (term.layout.SplitNode.closeLeaf(&root, allocator, 2)) {
        .removed => |r| try std.testing.expectEqual(@as(u64, 102), r.closed_session_id),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 2), root.countLeaves());
}

test "Phase 4A TabManager, TOML tabs/panes/sessions config, and OSC local CWD safety" {
    const allocator = std.testing.allocator;
    var cfg = term.schema.Config.initDefault();
    var diag: term.schema.DiagnosticReport = .{};

    const doc =
        \\[tabs]
        \\visibility = "always"
        \\placement = "bottom"
        \\strip_height = 24
        \\show_activity_indicators = false
        \\[panes]
        \\min_cols = 14
        \\min_rows = 5
        \\splitter_width = 4
        \\inactive_dim = 0.25
        \\active_border_color = "#7AA2F7"
        \\[sessions]
        \\max_sessions = 12
        \\max_tabs = 8
        \\confirm_close_busy = false
        \\
    ;
    term.toml_loader.parseTomlIntoConfig("p4a.toml", doc, &cfg, &diag);
    try std.testing.expect(diag.syntax_ok);
    try std.testing.expectEqual(@as(u32, 0), diag.validation_errors);
    try std.testing.expectEqual(term.schema.TabVisibility.always, cfg.tab_visibility);
    try std.testing.expectEqual(term.schema.TabPlacement.bottom, cfg.tab_placement);
    try std.testing.expectEqual(@as(i32, 24), cfg.tab_strip_height);
    try std.testing.expect(!cfg.show_activity_indicators);
    try std.testing.expectEqual(@as(u16, 14), cfg.pane_min_cols);
    try std.testing.expectEqual(@as(u32, 12), cfg.max_sessions);
    try std.testing.expect(!cfg.confirm_close_busy);

    // TabManager independent sessions, unread clearing, reorder, teardown
    var tm = term.manager.TabManager.init(allocator);
    defer tm.deinit();

    const s1 = try term.session.Session.initWithId(allocator, tm.allocSessionId(), cfg, 60, 12, 9, 18, "cmd", null);
    const t1 = try tm.registerInitialSession(s1);
    const s2 = try term.session.Session.initWithId(allocator, tm.allocSessionId(), cfg, 60, 12, 9, 18, "pwsh", null);
    const t2 = try tm.addTabWithSession(&cfg, s2);
    try std.testing.expect(s1.id != s2.id and t1 != t2);
    s1.has_unread = true;
    try std.testing.expect(tm.selectTabIndex(0));
    try std.testing.expect(!s1.has_unread);
    try std.testing.expect(tm.moveTab(0, 1));
    try std.testing.expectEqual(t2, tm.tabs.items[0].id);

    // OSC local CWD decoding rejects remote/UNC/malicious URIs while accepting local dirs
    var cwd_buf: [512]u8 = undefined;
    try std.testing.expect(term.session.Session.parseLocalDirectoryFromOsc("file:///C:/Windows/System32", &cwd_buf) != null);
    try std.testing.expect(term.session.Session.parseLocalDirectoryFromOsc("file://remote-host/C$/Windows", &cwd_buf) == null);
    try std.testing.expect(term.session.Session.parseLocalDirectoryFromOsc("/home/user", &cwd_buf) == null);
    try std.testing.expect(term.session.Session.parseLocalDirectoryFromOsc("C:\\Windows\n;calc", &cwd_buf) == null);
}

test "Phase 4A pane focus/activity, split rollback, and allocation-free tab close" {
    const allocator = std.testing.allocator;
    var cfg = term.schema.Config.initDefault();
    var tm = term.manager.TabManager.init(allocator);
    defer tm.deinit();

    const s1 = try term.session.Session.initWithId(allocator, tm.allocSessionId(), cfg, 60, 12, 9, 18, "cmd", null);
    const t1 = try tm.registerInitialSession(s1);
    const s2 = try term.session.Session.initWithId(allocator, tm.allocSessionId(), cfg, 60, 12, 9, 18, "cmd", null);
    _ = try tm.splitFocusedPane(&cfg, .vertical, s2);

    // Directional and cycle focus clear both unread flag and unread activity state
    const tab = tm.activeTab().?;
    tab.root.computeLayout(.{ .x = 0, .y = 0, .w = 800, .h = 500 }, null, 2, 4, 4, 9, 18, 8, 4);
    tab.active_pane_id = tab.root.findLeafBySession(s2.id).?.pane_id;
    s1.has_unread = true;
    s1.activity_state = .unread_output;
    try std.testing.expect(tm.focusDirectional(.left));
    try std.testing.expectEqual(s1.id, tm.activeSession().?.id);
    try std.testing.expect(!s1.has_unread);
    try std.testing.expectEqual(term.session.ActivityState.running_idle, s1.activity_state);

    s2.has_unread = true;
    s2.activity_state = .unread_output;
    try std.testing.expect(tm.cyclePane(-1));
    try std.testing.expectEqual(s2.id, tm.activeSession().?.id);
    try std.testing.expect(!s2.has_unread);
    try std.testing.expectEqual(term.session.ActivityState.running_idle, s2.activity_state);

    // Failed split must not clear maximize state or leave the candidate registered
    try std.testing.expect(tm.toggleMaximizeActivePane());
    try std.testing.expectEqual(tm.activeTab().?.active_pane_id, tm.activeTab().?.maximized_pane_id.?);
    const s3 = try term.session.Session.initWithId(allocator, tm.allocSessionId(), cfg, 60, 12, 9, 18, "cmd", null);
    tm.activeTab().?.active_pane_id = 999_999;
    try std.testing.expectError(error.ActivePaneMissing, tm.splitFocusedPane(&cfg, .horizontal, s3));
    try std.testing.expect(tm.activeTab().?.maximized_pane_id != null);
    try std.testing.expectEqual(@as(usize, 2), tm.sessions.items.len);
    tm.activeTab().?.active_pane_id = tm.activeTab().?.maximized_pane_id.?;
    s3.stopAndDestroy();

    // closeTab tears down sessions without allocating and keeps remaining tabs consistent
    _ = t1;
    const s4 = try term.session.Session.initWithId(allocator, tm.allocSessionId(), cfg, 60, 12, 9, 18, "cmd", null);
    const t4 = try tm.addTabWithSession(&cfg, s4);
    try std.testing.expectEqual(term.manager.CloseOutcome.closed_tab, tm.closeTab(t4));
    try std.testing.expectEqual(@as(usize, 1), tm.tabs.items.len);
    try std.testing.expectEqual(@as(usize, 2), tm.sessions.items.len);
}

test "Phase 3B Kitty importer corrections: font variants, opacity, disabled bell, paste no-op" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const tmp_rel = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/kitty.conf", .{temporary.sub_path});
    defer allocator.free(tmp_rel);
    const fixture = try std.Io.Dir.cwd().createFile(io, tmp_rel, .{});
    try fixture.writeStreamingAll(io,
        \\font_family Cascadia Code
        \\bold_font auto
        \\italic_font auto
        \\bold_italic_font auto
        \\dynamic_background_opacity yes
        \\enable_audio_bell no
        \\paste_actions no-op
        \\
    );
    fixture.close(io);
    defer std.Io.Dir.cwd().deleteFile(io, tmp_rel) catch {};

    var imp = try term.kitty_import.importKittyConfig(allocator, io, tmp_rel);
    defer imp.deinit();
    try std.testing.expect(!imp.had_fatal_error);
    try std.testing.expectEqual(term.schema.BellMode.none, imp.cfg.bell_mode);
    try std.testing.expectEqual(term.schema.PastePolicy.allow, imp.cfg.paste_policy);
    try std.testing.expect(!imp.cfg.confirm_unsafe_paste);
    try std.testing.expectEqual(@as(usize, 0), imp.countCategory(.unsupported));
    try std.testing.expect(std.mem.indexOf(u8, imp.toml_preview, "mode = \"none\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, imp.toml_preview, "confirm_unsafe_paste = false") != null);
}

test "Phase 4A tiny pane clipping, render cache reset, and maximized nav guard" {
    const allocator = std.testing.allocator;
    var cfg = term.schema.Config.initDefault();
    var tm = term.manager.TabManager.init(allocator);
    defer tm.deinit();

    const s1 = try term.session.Session.initWithId(allocator, tm.allocSessionId(), cfg, 40, 10, 9, 18, "cmd", null);
    _ = try tm.registerInitialSession(s1);
    const s2 = try term.session.Session.initWithId(allocator, tm.allocSessionId(), cfg, 40, 10, 9, 18, "cmd", null);
    const p2 = try tm.splitFocusedPane(&cfg, .vertical, s2);

    // Focusing into maximized layout is blocked; invalid session ID returns null after close
    try std.testing.expect(tm.toggleMaximizeActivePane());
    try std.testing.expect(!tm.focusDirectional(.left));
    try std.testing.expect(!tm.cyclePane(1));
    const s2_id = s2.id;
    try std.testing.expectEqual(term.manager.CloseOutcome.closed_pane, tm.closePane(p2));
    try std.testing.expect(tm.findSessionById(s2_id) == null);

    // Tiny pane bounds clip safely inside renderer without crashes or division-by-zero
    const w32 = term.win32;
    const hinst = w32.GetModuleHandleW(null);
    const cls = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const hwnd = w32.CreateWindowExW(0, cls, cls, 0, 0, 0, 64, 64, null, null, hinst, null) orelse return error.SkipZigTest;
    defer _ = w32.DestroyWindow(hwnd);

    var rend = try term.renderer.Renderer.init(allocator);
    defer rend.deinit();
    try rend.initGfx(hwnd, 200, 120, 96, &cfg);

    s1.processVtBytes("CLIP_CHECK_ROW_1234567890\r\n");
    try rend.syncTerminalRenderState(s1, &cfg, true, 10_000_000);
    try std.testing.expect(s1.render_cache.has_synced);
    try std.testing.expect(!s1.grid_dirty.load(.acquire));

    const tiny_leaf: term.layout.Leaf = .{
        .pane_id = 1,
        .session_id = s1.id,
        .rect = .{ .x = 0, .y = 28, .w = 12, .h = 10 },
        .grid_x = 2,
        .grid_y = 30,
        .grid_cols = 4,
        .grid_rows = 2,
    };
    const vpanes = [_]term.renderer.VisiblePane{.{ .sess = s1, .leaf = tiny_leaf, .is_focused = true }};
    try rend.buildFrameInstances(.{
        .cfg = &cfg,
        .client_w = 200,
        .client_h = 120,
        .dpi = 96,
        .title_bar_px = 28,
        .btn_width_px = 34,
        .btn_right_margin_px = 6,
        .ctrl_size_px = 10,
        .is_active = true,
        .hovered_btn = .none,
        .visible_panes = &vpanes,
        .active_leaf = tiny_leaf,
        .dividers = &.{},
        .hovered_split_id = null,
        .tab_strip_rect = .{ .x = 6, .y = 0, .w = 60, .h = 28 },
        .tabs = &.{.{
            .tab_id = 1,
            .rect = .{ .x = 6, .y = 3, .w = 16, .h = 22 },
            .close_rect = .{},
            .title_utf8 = "VeryLongTabNameThatCannotFit",
            .is_active = true,
            .is_hovered = false,
            .close_hovered = false,
            .activity = .running_idle,
        }},
        .show_activity_dots = true,
        .show_unread_dots = true,
        .rename_prompt_utf8 = null,
    });
    for (rend.instances.items) |inst| {
        try std.testing.expect(inst.w >= 0 and inst.h >= 0);
    }
}

test "Phase 4B bounded NFA regex: syntax, classes, groups, validation errors, and linear ReDoS resistance" {
    const rx = term.search_regex;
    var spans: [32]rx.MatchSpan = undefined;

    // 1. Anchors, alternation, quantifiers, groups
    const r1 = try rx.CompiledRegex.compile("^(ERR|WARN)-[0-9]{2,4}:\\s+(\\w+)$", true);
    try std.testing.expectEqual(@as(usize, 1), r1.findAllLineMatches("ERR-404:  timeout", &spans));
    try std.testing.expectEqual(@as(usize, 0), spans[0].start_byte);
    try std.testing.expectEqual(@as(usize, 17), spans[0].end_byte);
    try std.testing.expectEqual(@as(usize, 0), r1.findAllLineMatches("err-404: timeout", &spans));

    // 2. ASCII case-insensitive toggle
    const r2 = try rx.CompiledRegex.compile("(warn|error)_\\d+", false);
    try std.testing.expectEqual(@as(usize, 2), r2.findAllLineMatches("Warn_1 ERROR_22", &spans));

    // 3. Invalid pattern error handling
    try std.testing.expectError(error.UnbalancedParen, rx.CompiledRegex.compile("(abc", true));
    try std.testing.expectError(error.UnterminatedClass, rx.CompiledRegex.compile("[a-z", true));
    try std.testing.expectError(error.DanglingQuantifier, rx.CompiledRegex.compile("*abc", true));
    try std.testing.expectError(error.InvalidRepeatRange, rx.CompiledRegex.compile("a{5,2}", true));
    try std.testing.expectError(error.InvalidEscape, rx.CompiledRegex.compile("abc\\", true));

    // 4. Catastrophic backtracking stress pattern runs in O(N * ops) linear time without exponential blowup
    const redos = try rx.CompiledRegex.compile("^(a+)+b$", true);
    var adv: [512]u8 = undefined;
    @memset(&adv, 'a');
    var freq: i64 = 1;
    var t0: i64 = 0;
    var t1: i64 = 0;
    _ = term.win32.QueryPerformanceFrequency(&freq);
    _ = term.win32.QueryPerformanceCounter(&t0);
    const hits = redos.findAllLineMatches(&adv, &spans);
    _ = term.win32.QueryPerformanceCounter(&t1);
    try std.testing.expectEqual(@as(usize, 0), hits);
    const ms = (@as(f64, @floatFromInt(t1 - t0)) * 1000.0) / @as(f64, @floatFromInt(freq));
    try std.testing.expect(ms < 50.0);
}

test "Phase 4B SessionSearch: literal CI/CS, wrapped logical lines, Unicode, regex, scrollback navigation & eviction" {
    const allocator = std.testing.allocator;
    var cfg = term.schema.Config.initDefault();
    var diag: term.schema.DiagnosticReport = .{};
    const doc =
        \\[search]
        \\case_sensitive = true
        \\regex = false
        \\wrap = false
        \\scope = "tab"
        \\highlight_color = "#112233"
        \\active_highlight_color = "#445566"
        \\
    ;
    term.toml_loader.parseTomlIntoConfig("search.toml", doc, &cfg, &diag);
    try std.testing.expect(!diag.hasErrors());
    try std.testing.expect(cfg.search_case_sensitive);
    try std.testing.expect(!cfg.search_wrap);
    try std.testing.expectEqual(term.search_engine.SearchScope.tab, cfg.search_scope);
    try std.testing.expectEqual(term.search_engine.SearchScope.command, term.search_engine.SearchScope.fromString("command").?);
    try std.testing.expectEqual(term.search_engine.SearchScope.pane, term.search_engine.SearchScope.command.next());

    // 20 cols x 5 rows to verify soft-wrapping + scrollback eviction + navigation
    const sess = try term.session.Session.initWithId(allocator, 10, cfg, 20, 5, 9, 18, "cmd", null);
    defer sess.stopAndDestroy();

    // Push scrollback history including wrapped line, international UTF-8, and mixed case
    sess.processVtBytes("alpha_scrollback_match\r\n");
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        var b: [64]u8 = undefined;
        const ln = try std.fmt.bufPrint(&b, "filler row {d}\r\n", .{i});
        sess.processVtBytes(ln);
    }
    sess.processVtBytes("Token Match Alpha\r\n");
    sess.processVtBytes("Café مرحبا 東京 match\r\n");

    // 1. Empty query produces 0 matches safely
    var sum = sess.runSearchQuery("", false, false, true);
    try std.testing.expectEqual(@as(usize, 0), sum.total);
    try std.testing.expect(sum.selected == null);

    // 2. Case-insensitive literal across visible + scrollback + soft wrapped "alpha_scrollback_mat|ch"
    sum = sess.runSearchQuery("match", false, false, true);
    try std.testing.expectEqual(@as(usize, 3), sum.total);
    try std.testing.expectEqual(@as(?usize, 0), sum.selected);

    // 3. No-wrap boundary checks + navigation scrolling off-screen oldest match into viewport
    try std.testing.expect(sess.stepSearch(true, false));
    try std.testing.expectEqual(@as(?usize, 1), sess.getSearchSummary().selected);
    try std.testing.expect(sess.stepSearch(true, false));
    try std.testing.expectEqual(@as(?usize, 2), sess.getSearchSummary().selected);
    try std.testing.expect(!sess.stepSearch(true, false)); // at end when wrap=false
    try std.testing.expect(sess.stepSearch(true, true)); // wraps to 0 when wrap=true
    try std.testing.expectEqual(@as(?usize, 0), sess.getSearchSummary().selected);

    // 4. Exact case-sensitive literal matches only uppercase "Match" (1 hit vs 3 CI hits)
    sum = sess.runSearchQuery("Match", true, false, true);
    try std.testing.expectEqual(@as(usize, 1), sum.total);

    // 5. Unicode & soft-wrapped logical regex across wrapped boundary ("alpha_scrollback_match")
    sum = sess.runSearchQuery("alpha_.*_match", true, true, true);
    try std.testing.expectEqual(@as(usize, 1), sum.total);

    sum = sess.runSearchQuery("Café مرحبا 東京", true, true, true);
    try std.testing.expectEqual(@as(usize, 1), sum.total);

    // 6. Viewport highlight spans collection on Unicode wide/combining line
    var spans = std.ArrayListUnmanaged(term.search_engine.ViewportMatchRect).empty;
    defer spans.deinit(allocator);
    sess.mutex.lock();
    sess.search.?.collectViewportHighlightSpans(sess.cols, sess.rows, true, &spans);
    sess.mutex.unlock();
    try std.testing.expect(spans.items.len >= 1);

    // 7. Invalid regex sets error cleanly without crash
    sum = sess.runSearchQuery("[unclosed", true, true, true);
    try std.testing.expect(sum.has_error);
    try std.testing.expect(sum.errSlice().len > 0);
}

test "command scoped search bounds identical adjacent outputs and preserves wrapped match locations" {
    const allocator = std.testing.allocator;
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const sess = try term.session.Session.initWithId(allocator, 301, cfg, 4, 6, 9, 18, "cmd", null);
    defer sess.stopAndDestroy();
    sess.processVtBytes("needle\r\nneedle\r\na+b\r\n");

    const first: term.search_engine.CommandSearchBounds = .{ .start = .{ .x = 0, .y = 0 }, .end = .{ .x = 1, .y = 1 } };
    var sum = sess.runCommandSearchQuery("needle", false, false, true, first);
    try std.testing.expectEqual(@as(usize, 1), sum.total);
    var spans = std.ArrayListUnmanaged(term.search_engine.ViewportMatchRect).empty;
    defer spans.deinit(allocator);
    sess.mutex.lock();
    sess.search.?.collectViewportHighlightSpans(sess.cols, sess.rows, true, &spans);
    sess.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 2), spans.items.len);
    try std.testing.expectEqual(@as(u16, 0), spans.items[0].row);
    try std.testing.expectEqual(@as(u16, 0), spans.items[0].start_col);
    try std.testing.expectEqual(@as(u16, 1), spans.items[1].row);
    try std.testing.expectEqual(@as(u16, 0), spans.items[1].start_col);

    const second: term.search_engine.CommandSearchBounds = .{ .start = .{ .x = 0, .y = 2 }, .end = .{ .x = 1, .y = 3 } };
    sum = sess.runCommandSearchQuery("NEEDLE", false, false, true, second);
    try std.testing.expectEqual(@as(usize, 1), sum.total);
    sum = sess.runCommandSearchQuery("NEEDLE", true, false, false, second);
    try std.testing.expectEqual(@as(usize, 0), sum.total);
    sum = sess.runCommandSearchQuery("NEEDLE", false, false, true, second);
    try std.testing.expectEqual(@as(usize, 1), sum.total);
    spans.clearRetainingCapacity();
    sess.mutex.lock();
    sess.search.?.collectViewportHighlightSpans(sess.cols, sess.rows, true, &spans);
    sess.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 2), spans.items.len);
    try std.testing.expectEqual(@as(u16, 2), spans.items[0].row);

    const third: term.search_engine.CommandSearchBounds = .{ .start = .{ .x = 0, .y = 4 }, .end = .{ .x = 2, .y = 4 } };
    sum = sess.runCommandSearchQuery("a+b", true, false, false, third);
    try std.testing.expectEqual(@as(usize, 1), sum.total);
    sum = sess.runCommandSearchQuery("^a\\+b$", true, true, false, third);
    try std.testing.expectEqual(@as(usize, 1), sum.total);
    const empty_output: term.search_engine.CommandSearchBounds = .{ .start = .{ .x = 0, .y = 5 }, .end = .{ .x = 0, .y = 5 } };
    sum = sess.runCommandSearchQuery("needle", false, false, false, empty_output);
    try std.testing.expectEqual(@as(usize, 0), sum.total);
    sum = sess.runSearchQuery("needle", false, false, false);
    try std.testing.expectEqual(@as(usize, 2), sum.total);
    sum = sess.runCommandSearchQuery("needle", false, false, false, null);
    try std.testing.expectEqual(@as(usize, 0), sum.total);
}

test "focused command search resolves semantic boundaries and suppresses unavailable or alternate-screen ranges" {
    const allocator = std.testing.allocator;
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const sess = try term.session.Session.initWithId(allocator, 302, cfg, 40, 8, 9, 18, "cmd", null);
    defer sess.stopAndDestroy();
    sess.processVtBytes("\x1b]133;A\x07p$ \x1b]133;B\x07first\x1b]133;C\x07needle\r\n\x1b]133;D;0\x07");
    sess.processVtBytes("\x1b]133;A\x07p$ \x1b]133;B\x07second\x1b]133;C\x07needle\r\n\x1b]133;D;0\x07");
    sess.processVtBytes("\x1b]133;A\x07p$ \x1b]133;B\x07bounded-range\x1b]133;C\x07");
    for (0..128) |_| sess.processVtBytes("filler output row\r\n");
    sess.processVtBytes("needle\r\n\x1b]133;D;0\x07");

    var sum = term.selection.runCurrentCommandSearchQuery(sess, "needle", false, false, true);
    try std.testing.expectEqual(@as(usize, 1), sum.total);

    sess.resizeTerminal(12, 8, 9, 18);
    try std.testing.expectEqual(@as(usize, 1), sess.getSearchSummary().total);
    sum = term.selection.runCurrentCommandSearchQuery(sess, "needle", false, true, true);
    try std.testing.expectEqual(@as(usize, 1), sum.total);

    const search_frames = 100;
    var frequency: i64 = 0;
    var started: i64 = 0;
    var ended: i64 = 0;
    if (term.win32.QueryPerformanceFrequency(&frequency) != 0 and frequency > 0 and term.win32.QueryPerformanceCounter(&started) != 0) {
        for (0..search_frames) |_| _ = term.selection.runCurrentCommandSearchQuery(sess, "needle", false, false, false);
        _ = term.win32.QueryPerformanceCounter(&ended);
        const us = (@as(f64, @floatFromInt(ended - started)) * 1_000_000.0) / @as(f64, @floatFromInt(frequency)) / search_frames;
        std.debug.print("FANO_COMMAND_SEARCH_LITERAL rows=129 iterations={d} us_per_query={d} CPU-search-only\n", .{ search_frames, us });
    }
    if (term.win32.QueryPerformanceFrequency(&frequency) != 0 and frequency > 0 and term.win32.QueryPerformanceCounter(&started) != 0) {
        for (0..search_frames) |_| _ = term.selection.runCurrentCommandSearchQuery(sess, "^needle$", false, true, false);
        _ = term.win32.QueryPerformanceCounter(&ended);
        const us = (@as(f64, @floatFromInt(ended - started)) * 1_000_000.0) / @as(f64, @floatFromInt(frequency)) / search_frames;
        std.debug.print("FANO_COMMAND_SEARCH_REGEX rows=129 iterations={d} us_per_query={d} CPU-search-only\n", .{ search_frames, us });
    }

    sess.processVtBytes("\x1b[?1049h");
    sum = term.selection.runCurrentCommandSearchQuery(sess, "needle", false, false, false);
    try std.testing.expectEqual(@as(usize, 0), sum.total);
    sess.processVtBytes("\x1b[?1049l");

    sess.processVtBytes("\x1b]133;A\x07p$ \x1b]133;B\x07no_output_boundary\x1b]133;D;0\x07");
    sum = term.selection.runCurrentCommandSearchQuery(sess, "needle", false, false, false);
    try std.testing.expectEqual(@as(usize, 0), sum.total);

    sess.processVtBytes("\x1b]133;A\x07p$ \x1b]133;B\x07empty_output\x1b]133;C\x07\x1b]133;D;0\x07");
    sum = term.selection.runCurrentCommandSearchQuery(sess, "needle", false, false, false);
    try std.testing.expectEqual(@as(usize, 0), sum.total);

    _ = term.selection.runCurrentCommandSearchQuery(sess, "needle", false, false, false);
    sess.processVtBytes("\x1bc");
    try std.testing.expectEqual(@as(usize, 0), sess.getSearchSummary().total);
}

test "Phase 4B Workstream B: environment classification, path translation, shell quoting, discovery, and OSC 7" {
    const allocator = std.testing.allocator;
    const cl = term.env_classify;
    const pt = term.env_paths;
    const qt = term.env_quoting;
    const disc = term.env_discovery;

    // 1. Environment classification
    const pwsh_env = cl.classifyProfileAndExecutable("pwsh", "C:\\Program Files\\PowerShell\\7\\pwsh.exe", "\"C:\\...\\pwsh.exe\" -NoLogo", &.{});
    try std.testing.expectEqual(cl.EnvironmentKind.windows_native, pwsh_env.kind);
    try std.testing.expectEqualStrings("pwsh", pwsh_env.shellName());

    const wsl_env = cl.classifyProfileAndExecutable("wsl", "C:\\Windows\\System32\\wsl.exe", "wsl.exe -d Ubuntu-22.04 --exec fish -l", &.{});
    try std.testing.expectEqual(cl.EnvironmentKind.wsl, wsl_env.kind);
    try std.testing.expectEqualStrings("Ubuntu-22.04", wsl_env.distroName().?);
    try std.testing.expectEqualStrings("fish", wsl_env.shellName());

    const gb_env = cl.classifyProfileAndExecutable("git-bash", "C:\\Program Files\\Git\\bin\\bash.exe", "", &.{});
    try std.testing.expectEqual(cl.EnvironmentKind.git_bash, gb_env.kind);
    try std.testing.expectEqualStrings("C:\\Program Files\\Git", gb_env.msysRoot().?);

    var msys_entries: [1]term.schema.EnvEntry = .{.{}};
    var msys_n: usize = 0;
    _ = term.schema.upsertEnv(&msys_entries, &msys_n, "MSYSTEM", "UCRT64");
    const msys_env = cl.classifyProfileAndExecutable("msys2-fish", "C:\\msys64\\usr\\bin\\fish.exe", "", msys_entries[0..msys_n]);
    try std.testing.expectEqual(cl.EnvironmentKind.msys2, msys_env.kind);
    try std.testing.expectEqualStrings("UCRT64", msys_env.msysFlavor().?);

    // 2. Cross-environment path translation
    var res = pt.toWslPath("C:\\Projects\\My App\\file.txt", .{ .kind = .wsl });
    try std.testing.expect(res.ok);
    try std.testing.expectEqualStrings("/mnt/c/Projects/My App/file.txt", res.path());

    res = pt.toWindowsPath("/mnt/d/work/repo/", .{ .kind = .wsl });
    try std.testing.expect(res.ok);
    try std.testing.expectEqualStrings("D:\\work\\repo", res.path());

    res = pt.toMsysPosixPath("C:\\Users\\dev\\docs", false);
    try std.testing.expect(res.ok);
    try std.testing.expectEqualStrings("/c/Users/dev/docs", res.path());

    res = pt.toWindowsPath("/c/Users/dev/docs", .{ .kind = .git_bash });
    try std.testing.expect(res.ok);
    try std.testing.expectEqualStrings("C:\\Users\\dev\\docs", res.path());

    // WSL native Linux root <-> \\wsl.localhost\<distro>\...
    res = pt.toWindowsPath("/home/user/project", .{ .kind = .wsl, .distro_name = "Ubuntu-22.04" });
    try std.testing.expect(res.ok);
    try std.testing.expectEqualStrings("\\\\wsl.localhost\\Ubuntu-22.04\\home\\user\\project", res.path());

    res = pt.toWslPath("\\\\wsl.localhost\\Ubuntu-22.04\\home\\user\\project", .{ .kind = .wsl, .distro_name = "Ubuntu-22.04" });
    try std.testing.expect(res.ok);
    try std.testing.expectEqualStrings("/home/user/project", res.path());

    // Reject ambiguous WSL distro mismatch and generic non-WSL UNC -> POSIX
    try std.testing.expect(!pt.toWslPath("\\\\wsl.localhost\\Debian\\etc", .{ .kind = .wsl, .distro_name = "Ubuntu-22.04" }).ok);
    try std.testing.expect(!pt.toWslPath("\\\\fileserver\\share\\doc.txt", .{ .kind = .wsl }).ok);
    try std.testing.expect(!pt.toWindowsPath("/home/user/project", .{ .kind = .windows_native }).ok);
    try std.testing.expect(!pt.toWslPath("C:\\bad\npath", .{ .kind = .wsl }).ok);

    // 3. Shell-aware path quoting (zero newlines, safe escaping)
    const q_posix = try qt.quoteSinglePath(allocator, "/mnt/c/My Docs/it's.txt", .posix_sh);
    defer allocator.free(q_posix);
    try std.testing.expectEqualStrings("'/mnt/c/My Docs/it'\\''s.txt'", q_posix);

    const q_ps = try qt.quoteSinglePath(allocator, "C:\\My Docs\\it's.txt", .powershell);
    defer allocator.free(q_ps);
    try std.testing.expectEqualStrings("'C:\\My Docs\\it''s.txt'", q_ps);

    const q_cmd = try qt.quoteSinglePath(allocator, "C:\\Program Files\\app.exe", .cmd);
    defer allocator.free(q_cmd);
    try std.testing.expectEqualStrings("\"C:\\Program Files\\app.exe\"", q_cmd);
    try std.testing.expectError(error.UnsafeControlCharacter, qt.quoteSinglePath(allocator, "C:\\bad\narg", .powershell));

    // 4. UTF-16LE wsl --list --quiet parsing + passive discovery
    const u16_sample = "\xFF\xFEU\x00b\x00u\x00n\x00t\x00u\x00\r\x00\n\x00D\x00e\x00b\x00i\x00a\x00n\x00\r\x00\n\x00";
    var wsl_out: [8]disc.WslDistroInfo = undefined;
    const nw = disc.parseWslQuietOutput(u16_sample, &wsl_out);
    try std.testing.expectEqual(@as(usize, 2), nw);
    try std.testing.expectEqualStrings("Ubuntu", wsl_out[0].name());
    try std.testing.expectEqualStrings("Debian", wsl_out[1].name());

    // 5. OSC 7 environment-aware CWD parsing
    var osc_buf: [512]u8 = undefined;
    const wsl_osc = term.session.Session.parseOscDirectoryForEnv("file://localhost/mnt/c/Projects/test%20dir", .wsl, &osc_buf);
    try std.testing.expect(wsl_osc != null);
    try std.testing.expectEqualStrings("/mnt/c/Projects/test dir", wsl_osc.?.path);
    try std.testing.expectEqual(term.session.CwdKind.wsl_mount, wsl_osc.?.kind);

    try std.testing.expect(term.session.Session.parseOscDirectoryForEnv("file://evil-host/etc/passwd", .wsl, &osc_buf) == null);
}

test "Phase 4B Workstream C: desktop hyperlink policy & interop/desktop TOML settings" {
    const dk = term.env_desktop;
    try std.testing.expect(dk.validateHyperlinkUri("https://example.com/docs?a=1").allowed);
    try std.testing.expect(dk.validateHyperlinkUri("http://localhost:8080/health").allowed);
    try std.testing.expect(dk.validateHyperlinkUri("mailto:dev@example.com").allowed);

    // Unsafe schemes and control characters blocked strictly
    try std.testing.expect(!dk.validateHyperlinkUri("file:///C:/Windows/System32/cmd.exe").allowed);
    try std.testing.expect(!dk.validateHyperlinkUri("javascript:alert(1)").allowed);
    try std.testing.expect(!dk.validateHyperlinkUri("ms-msdt:id").allowed);
    try std.testing.expect(!dk.validateHyperlinkUri("\\\\evil\\share\\payload.exe").allowed);
    try std.testing.expect(!dk.validateHyperlinkUri("https://example.com/foo\nbar").allowed);

    var cfg = term.schema.Config.initDefault();
    var diag: term.schema.DiagnosticReport = .{};
    const doc =
        \\[interoperability]
        \\enabled = true
        \\discover_shells = false
        \\discover_wsl = true
        \\wsl_translation_timeout_ms = 250
        \\[desktop]
        \\file_drop = false
        \\path_quoting = "posix"
        \\confirm_external_links = false
        \\
    ;
    term.toml_loader.parseTomlIntoConfig("interop.toml", doc, &cfg, &diag);
    try std.testing.expect(!diag.hasErrors());
    try std.testing.expect(cfg.interop_enabled);
    try std.testing.expect(!cfg.interop_discover_shells);
    try std.testing.expectEqual(@as(u32, 250), cfg.interop_wsl_translation_timeout_ms);
    try std.testing.expect(!cfg.desktop_file_drop);
    try std.testing.expectEqual(term.schema.PathQuotingStyle.posix, cfg.desktop_path_quoting);
    try std.testing.expect(!cfg.desktop_confirm_external_links);
}

test "reversed shell output boundaries are unavailable rather than normalized" {
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const sess = try term.session.Session.initWithId(std.testing.allocator, 1906, cfg, 40, 8, 9, 18, "synthetic", null);
    defer sess.deinit();
    sess.processVtBytes("\x1b[4;1H\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07output\x1b[1;1H\x1b]133;D;0\x07");
    const id = sess.commands.?.records[0].id;
    try std.testing.expect(!term.selection.commandOutputAvailableById(sess, id));
    try std.testing.expect(!term.selection.selectCommandOutputById(sess, id));
    var snapshot = term.selection.commandTextSnapshotById(sess, id, .output, term.output_export.MaxBytes);
    defer snapshot.deinit(sess.allocator);
    try std.testing.expectEqual(term.selection.CommandTextStatus.unavailable, snapshot.status);
}

test "search reports per-line capacity and adversarial work exhaustion as incomplete" {
    const sess = try term.session.Session.initWithId(std.testing.allocator, 1910, term.schema.Config.initDefault(), 80, 8, 9, 18, "synthetic", null);
    defer sess.deinit();
    const repeated: [600]u8 = @splat('a');
    sess.processVtBytes(&repeated);
    const summary = sess.runSearchQuery("a", true, true, true);
    try std.testing.expectEqual(@as(usize, 256), summary.total);
    try std.testing.expect(summary.truncated);
    const complete = sess.runSearchQuery("a", false, false, true);
    try std.testing.expectEqual(@as(usize, 600), complete.total);
    try std.testing.expect(!complete.truncated);
    var highlights = std.ArrayListUnmanaged(term.search_engine.ViewportMatchRect).empty;
    defer highlights.deinit(std.testing.allocator);
    sess.search.?.collectViewportHighlightSpans(sess.cols, sess.rows, true, &highlights);
    try std.testing.expectEqual(@as(usize, 1), highlights.items.len);
    sess.processVtBytes("\x1bc");
    const long_line = try std.testing.allocator.alloc(u8, 66000);
    defer std.testing.allocator.free(long_line);
    @memset(long_line, 'a');
    sess.processVtBytes(long_line);
    const prefix = sess.runSearchQuery("a$", true, true, true);
    try std.testing.expect(prefix.truncated);
    try std.testing.expectEqual(@as(usize, 0), prefix.total);
    sess.processVtBytes("\x1bc");
    for (0..3000) |_| sess.processVtBytes("token\r\n");
    const capped = sess.runSearchQuery("token", true, false, true);
    try std.testing.expect(capped.truncated);
    try std.testing.expect(capped.total <= term.search_engine.MAX_TRACKED_MATCHES);
    const regex_mod = term.search_regex;
    const pattern = try regex_mod.CompiledRegex.compile("a*b", true);
    const worst: [65536]u8 = @splat('a');
    var hits: [256]regex_mod.MatchSpan = undefined;
    var budget: regex_mod.WorkBudget = .{};
    var frequency: i64 = 0;
    var start: i64 = 0;
    var end: i64 = 0;
    _ = win32.QueryPerformanceFrequency(&frequency);
    _ = win32.QueryPerformanceCounter(&start);
    try std.testing.expectEqual(@as(usize, 0), pattern.findAllLineMatchesBounded(&worst, &hits, &budget));
    _ = win32.QueryPerformanceCounter(&end);
    try std.testing.expect(budget.exhausted);
    std.debug.print("FANO_SEARCH_BOUND bytes=65536 work_limit={d} elapsed_us={d}\n", .{ regex_mod.MAX_WORK, @as(f64, @floatFromInt(end - start)) * 1_000_000 / @as(f64, @floatFromInt(frequency)) });
}

test "workspace shell startup failures reap suspended children and unwind worker handles" {
    const allocator = std.testing.allocator;
    var cfg = term.schema.Config.initDefault();
    cfg.conpty_backend = .inbox;
    var launch = try term.profiles.resolveLaunch(allocator, std.testing.io, &cfg, "cmd");
    defer launch.deinit();
    allocator.free(launch.cmdline_utf8);
    launch.cmdline_utf8 = try std.fmt.allocPrint(allocator, "\"{s}\" /d /q /c exit", .{launch.exe_path});
    defer term.conpty.test_failure = .none;
    const stages = [_]term.conpty.TestFailure{ .job_create, .job_configure, .process_create, .job_assign, .process_resume, .reader_worker, .writer_worker, .waiter_worker };
    var baseline: u32 = 0;
    for (0..3) |round| {
        for (stages) |stage| {
            const sess = try term.session.Session.initWithId(allocator, 1920, cfg, 40, 8, 9, 18, "cmd", null);
            term.conpty.test_failure = stage;
            term.conpty.test_failed_child_reaped = false;
            if (sess.startPty(std.testing.io, &launch, null)) |_| {
                sess.stopAndDestroy();
                return error.ExpectedInjectedFailure;
            } else |_| {}
            try std.testing.expect(sess.pty == null);
            try std.testing.expect(sess.init_failed);
            if (stage == .job_assign or stage == .process_resume) try std.testing.expect(term.conpty.test_failed_child_reaped);
            sess.stopAndDestroy();
        }
        var handles: u32 = 0;
        try std.testing.expect(win32.GetProcessHandleCount(win32.GetCurrentProcess(), &handles) != 0);
        if (round == 0) baseline = handles else try std.testing.expect(handles <= baseline);
    }
}

test "overwrite confirmation stamps detect replacement and failed writes preserve the target" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/target.txt", .{temporary.sub_path});
    defer allocator.free(path);
    try std.testing.expectEqual(term.output_export.WriteStatus.written, term.output_export.writeAtomicUtf8(allocator, path, "original", false));
    const before = term.output_export.fileStamp(allocator, path).?;
    try std.testing.expectEqual(term.output_export.WriteStatus.written, term.output_export.writeAtomicUtf8(allocator, path, "external replacement", true));
    const after = term.output_export.fileStamp(allocator, path).?;
    try std.testing.expect(!before.same(after));
    try std.testing.expectEqual(term.output_export.WriteStatus.already_exists, term.output_export.writeAtomicUtf8(allocator, path, "unapproved", false));
    try std.testing.expect(after.same(term.output_export.fileStamp(allocator, path).?));
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
    defer allocator.free(wide);
    const locked = win32.CreateFileW(wide.ptr, win32.GENERIC_READ, win32.FILE_SHARE_READ, null, win32.OPEN_EXISTING, win32.FILE_ATTRIBUTE_NORMAL, null);
    try std.testing.expect(locked != null and locked != @as(win32.HANDLE, @ptrFromInt(std.math.maxInt(usize))));
    defer _ = win32.CloseHandle(locked);
    try std.testing.expectEqual(term.output_export.WriteStatus.io_error, term.output_export.writeAtomicUtf8(allocator, path, "must survive failure", true));
    try std.testing.expect(after.same(term.output_export.fileStamp(allocator, path).?));
}

test "workspace listing allocation failures release partially constructed entries" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});
    defer allocator.free(root);
    const path = try std.fmt.allocPrint(allocator, "{s}/Broken.toml", .{root});
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "broken=[" });
    for (0..24) |index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = index });
        var store = term.workspace_store.Store.init(failing.allocator(), std.testing.io, root, false) catch continue;
        defer store.deinit();
        const entries = store.list() catch continue;
        store.freeList(entries);
    }
}

test "bookmark editing cancels on eviction and native modal actions cannot retarget sessions" {
    const allocator = std.testing.allocator;
    const cfg = term.schema.Config.initDefault();
    const sess = try term.session.Session.initWithId(allocator, 1930, cfg, 40, 8, 9, 18, "cmd", null);
    var tabs = term.manager.TabManager.init(allocator);
    defer tabs.deinit();
    _ = try tabs.registerInitialSession(sess);
    var renderer = try term.renderer.Renderer.init(allocator);
    defer renderer.deinit();
    var app: term.app.App = .{ .allocator = allocator, .io = std.testing.io, .cfg = cfg, .renderer = renderer, .tabs = tabs, .launch_info = undefined, .metrics = .{ .allocator = allocator } };
    sess.processVtBytes("first\r\nsecond");
    sess.mutex.lock();
    const first = sess.addBookmarkAtScreenPointLocked(.{ .x = 0, .y = 0 }, null, "first").?;
    const second = sess.addBookmarkAtScreenPointLocked(.{ .x = 0, .y = 1 }, null, "second").?;
    sess.mutex.unlock();
    app.modal_kind = .command_history;
    app.history_session_id = sess.id;
    app.history_show_bookmarks = true;
    app.history_bookmark_selected_id = first;
    app.history_bookmark_label_editing = true;
    @memcpy(app.history_bookmark_label_buf[0..5], "wrong");
    app.history_bookmark_label_len = 5;
    try std.testing.expect(sess.removeBookmarkById(first));
    var rows: [16]term.renderer.ModalItemDraw = undefined;
    var text: [16][128]u8 = undefined;
    var badges: [16][48]u8 = undefined;
    var title: [96]u8 = undefined;
    var subtitle: [160]u8 = undefined;
    var footer: [128]u8 = undefined;
    _ = app.buildModalOverlayParams(&rows, &text, &badges, &title, &subtitle, &footer);
    try std.testing.expect(!app.history_bookmark_label_editing);
    try std.testing.expectEqual(@as(?u64, second), app.history_bookmark_selected_id);
    try std.testing.expectEqualStrings("second", sess.bookmarks.items[0].label[0..sess.bookmarks.items[0].label_len]);
    app.native_modal_active = true;
    app.handleAction(.close_pane);
    app.dispatchKeyDown(win32.VK_ESCAPE, 0, false, false, &.{}, 0);
    try std.testing.expectEqual(@as(usize, 1), app.tabs.sessions.items.len);
    try std.testing.expectEqual(term.app.ModalKind.command_history, app.modal_kind);
}

test "handled shortcut releases stay out of PTY and held toggles do not repeat" {
    const allocator = std.testing.allocator;
    const cfg = term.schema.Config.initDefault();
    const sess = try term.session.Session.initWithId(allocator, 1970, cfg, 40, 8, 9, 18, "cmd", null);
    var tabs = term.manager.TabManager.init(allocator);
    defer tabs.deinit();
    _ = try tabs.registerInitialSession(sess);
    var renderer = try term.renderer.Renderer.init(allocator);
    defer renderer.deinit();
    var app: term.app.App = .{ .allocator = allocator, .io = std.testing.io, .cfg = cfg, .renderer = renderer, .tabs = tabs, .launch_info = undefined, .metrics = .{ .allocator = allocator } };
    const mods = c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_SHIFT;
    app.dispatchKeyDown('Z', 0, false, true, &.{}, mods);
    try std.testing.expect(!app.cfg.focus_mode);
    try std.testing.expect(app.suppressed_keyups['Z']);
    app.onKeyUp('Z', 0, false);
    try std.testing.expect(!app.suppressed_keyups['Z']);
    app.dispatchKeyDown('Z', 0, false, false, &.{}, mods);
    try std.testing.expect(app.cfg.focus_mode);
    app.dispatchKeyDown('Z', 0, false, true, &.{}, mods);
    try std.testing.expect(app.cfg.focus_mode);
    app.onKeyUp('Z', 0, false);
    app.modal_kind = .workspace_manager;
    const altgr = c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_ALT_SIDE | c.GHOSTTY_MODS_SHIFT;
    app.dispatchKeyDown('Q', 0, false, false, &.{'@'}, altgr);
    try std.testing.expectEqual(term.app.ModalKind.workspace_manager, app.modal_kind);
    try std.testing.expectEqualStrings("@", app.workspace_filter_buf[0..app.workspace_filter_len]);
    try std.testing.expect(app.suppressed_keyups['Q']);
    app.onKeyUp('Q', 0, false);
    try std.testing.expect(!app.suppressed_keyups['Q']);
}

test "explicit unbinding is distinguishable from an absent binding" {
    var cfg = term.schema.Config.initDefault();
    const chord = term.actions.parseChord("ctrl+v").?;
    const mods = c.GHOSTTY_MODS_CTRL;
    try std.testing.expect(!cfg.isExplicitlyUnbound(mods, 'V'));
    _ = cfg.upsertKeyBinding(chord, .none, true);
    try std.testing.expect(cfg.isExplicitlyUnbound(mods, 'V'));
    try std.testing.expect(cfg.matchKeyBinding(mods, 'V') == null);
}

test "workspace confirmation rejects replacement and shutdown before deletion" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});
    defer allocator.free(root);
    const cfg = term.schema.Config.initDefault();
    const sess = try term.session.Session.initWithId(allocator, 1940, cfg, 40, 8, 9, 18, "cmd", null);
    var tabs = term.manager.TabManager.init(allocator);
    defer tabs.deinit();
    _ = try tabs.registerInitialSession(sess);
    var renderer = try term.renderer.Renderer.init(allocator);
    defer renderer.deinit();
    var app: term.app.App = .{ .allocator = allocator, .io = std.testing.io, .cfg = cfg, .renderer = renderer, .tabs = tabs, .launch_info = undefined, .metrics = .{ .allocator = allocator } };
    var ws = try term.workspace.capture(allocator, &app.tabs, "Target", 800, 600, false);
    var store = try term.workspace_store.Store.init(allocator, std.testing.io, root, false);
    defer store.deinit();
    try store.saveNew("Target", &ws);
    const Probe = struct {
        app: *term.app.App,
        store: *term.workspace_store.Store,
        ws: *term.workspace.Workspace,
        shutdown: bool = false,
        fn confirm(context: ?*anyopaque, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.shutdown) self.app.exit_requested.store(true, .release) else {
                self.ws.windows[0].width = 1200;
                self.store.update("Target", self.ws) catch return false;
            }
            return true;
        }
    };
    var probe: Probe = .{ .app = &app, .store = &store, .ws = &ws };
    app.setWorkspaceConfirmHandlerForTesting(&probe, Probe.confirm);
    try app.openWorkspaceManagerAt(root);
    app.dispatchKeyDown(win32.VK_DELETE, 0, false, false, &.{}, 0);
    try std.testing.expectEqual(@as(u16, 1200), (try store.open("Target")).windows[0].width);
    probe.shutdown = true;
    app.dispatchKeyDown(win32.VK_DELETE, 0, false, false, &.{}, 0);
    _ = try store.open("Target");
    app.exit_requested.store(false, .release);
    app.dispatchKeyDown(win32.VK_ESCAPE, 0, false, false, &.{}, 0);
}

test "workspace tree construction failure preserves the original session and layout" {
    const allocator = std.testing.allocator;
    var ws = try term.workspace.parse(allocator, "[workspace]\nversion=1\nname=\"Build\"\n[[windows]]\nwidth=800\nheight=600\nmaximized=false\n" ++
        "[[tabs]]\nwindow=0\nroot=0\nfocused_pane=0\n" ++
        "[[panes]]\ntab=0\nprofile=\"cmd\"\n[[panes]]\ntab=0\nprofile=\"cmd\"\n" ++
        "[[nodes]]\ntab=0\nkind=\"split\"\naxis=\"vertical\"\nratio=0.5\nfirst=1\nsecond=2\n" ++
        "[[nodes]]\ntab=0\nkind=\"leaf\"\npane=0\n[[nodes]]\ntab=0\nkind=\"leaf\"\npane=1\n" ++
        "[selection]\nwindow=0\ntab=0\n");
    var success_seen = false;
    for (0..48) |failure_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = failure_index });
        const cfg = term.schema.Config.initDefault();
        const sess = try term.session.Session.initWithId(allocator, 1, cfg, 40, 8, 9, 18, "cmd", null);
        var tabs = term.manager.TabManager.init(allocator);
        _ = try tabs.registerInitialSession(sess);
        var renderer = try term.renderer.Renderer.init(allocator);
        defer renderer.deinit();
        var app: term.app.App = .{ .allocator = failing.allocator(), .io = std.testing.io, .cfg = cfg, .renderer = renderer, .tabs = tabs, .launch_info = undefined, .metrics = .{ .allocator = allocator } };
        defer app.tabs.deinit();
        const original_root = app.tabs.tabs.items[0].root;
        if (app.installStartupWorkspace(&ws)) |_| {
            success_seen = true;
            try std.testing.expectEqual(@as(usize, 2), app.tabs.sessions.items.len);
        } else |_| {
            try std.testing.expectEqual(@as(usize, 1), app.tabs.sessions.items.len);
            try std.testing.expectEqual(original_root, app.tabs.tabs.items[0].root);
            try std.testing.expectEqual(sess, app.tabs.findSessionById(sess.id).?);
            try std.testing.expect(sess.pty == null);
        }
    }
    try std.testing.expect(success_seen);
}

test "large scrollback distinguishes complete native search from bounded incomplete regex" {
    const allocator = std.testing.allocator;
    var cfg = term.schema.Config.initDefault();
    cfg.scrollback_lines = 100_000;
    cfg.scrollback_max_bytes = 128 * 1024 * 1024;
    const sess = try term.session.Session.initWithId(allocator, 1950, cfg, 16, 8, 9, 18, "synthetic", null);
    defer sess.deinit();
    const text = try allocator.alloc(u8, 100_000 * 10);
    defer allocator.free(text);
    for (0..100_000) |i| @memcpy(text[i * 10 ..][0..10], "aaaaaaaa\r\n");
    sess.processVtBytes(text);
    var scrollbar: c.GhosttyTerminalScrollbar = .{ .total = 0, .offset = 0, .len = 0 };
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &scrollbar));
    try std.testing.expect(scrollbar.total >= 99_000);
    var hz: i64 = 0;
    var start: i64 = 0;
    var middle: i64 = 0;
    var end: i64 = 0;
    _ = win32.QueryPerformanceFrequency(&hz);
    _ = win32.QueryPerformanceCounter(&start);
    const native = sess.runSearchQuery("absent", false, false, false);
    _ = win32.QueryPerformanceCounter(&middle);
    const bounded = sess.runSearchQuery("z", true, true, false);
    _ = win32.QueryPerformanceCounter(&end);
    try std.testing.expectEqual(@as(usize, 0), native.total);
    try std.testing.expect(!native.truncated);
    try std.testing.expect(bounded.truncated);
    try std.testing.expectEqual(@as(usize, 0), bounded.total);
    std.debug.print("FANO_LARGE_SEARCH retained_rows={d} cols=16 native_us={d} bounded_regex_us={d} sample_count=1\n", .{ scrollbar.total, @as(f64, @floatFromInt(middle - start)) * 1_000_000 / @as(f64, @floatFromInt(hz)), @as(f64, @floatFromInt(end - middle)) * 1_000_000 / @as(f64, @floatFromInt(hz)) });
}

test "Phase 7 independent audit directional framing and adversarial fragmentation" {
    const fixture = "\xe2X\x9b31m\x1b]52;c;secret\x18\x1b[2J\x1bPdata\x07more\x9c\x1b_Gprivate\x1a\x1b]2;\xc2\x9cstill title\x07";
    var whole: term.protocol.Inspector = .{};
    whole.observe(1, .pty_output, 1, fixture);
    try std.testing.expectEqual(@as(usize, 6), whole.len);
    try std.testing.expectEqual(term.protocol.Outcome.malformed, whole.at(1).?.outcome);
    try std.testing.expectEqual(term.protocol.Family.dcs, whole.at(3).?.family);
    for (0..fixture.len + 1) |split| {
        var fragmented: term.protocol.Inspector = .{};
        fragmented.observe(1, .pty_output, 1, fixture[0..split]);
        fragmented.observe(1, .terminal_response, 2, "\x1b[0n");
        fragmented.observe(1, .pty_output, 1, fixture[split..]);
        var output_index: usize = 0;
        for (0..fragmented.len) |i| {
            var event = fragmented.at(i).?;
            if (event.direction == .terminal_response) {
                try std.testing.expectEqual(term.protocol.Family.csi, event.family);
                continue;
            }
            event.sequence = whole.at(output_index).?.sequence; // Direction interleaving has its own insertion ordinal.
            try std.testing.expectEqualDeep(whole.at(output_index).?, event);
            output_index += 1;
        }
        try std.testing.expectEqual(whole.len, output_index);
    }
    var single: term.protocol.Inspector = .{};
    for (fixture) |byte| single.observe(1, .pty_output, 1, &.{byte});
    for (0..whole.len) |i| try std.testing.expectEqualDeep(whole.at(i).?, single.at(i).?);
}

test "Phase 7 independent audit replay allocation and exact capture boundaries" {
    var cap = term.capture.Capture.init(std.testing.allocator, 1, 1, 0, 80, 24);
    defer cap.deinit();
    cap.appendResize(60, 4096, 64);
    const valid = try cap.serialize(std.testing.allocator);
    defer std.testing.allocator.free(valid);
    _ = try term.capture.parse(valid);
    valid[36] = 255;
    valid[37] = 255;
    try std.testing.expectError(error.InvalidHeader, term.capture.parse(valid));
    valid[36] = 80;
    valid[37] = 0;
    // Same small file, hostile resize area.
    valid[54] = 65;
    try std.testing.expectError(error.InvalidRecord, term.capture.parse(valid));
    var exact = term.capture.Capture.init(std.testing.allocator, 1, 1, 0, 80, 24);
    defer exact.deinit();
    const payload = try std.testing.allocator.alloc(u8, term.capture.MaxChunkBytes);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'x');
    for (0..15) |_| exact.append(60, payload);
    exact.append(60, payload[0 .. term.capture.MaxChunkBytes - 192]);
    try std.testing.expectEqual(term.capture.MaxDataBytes, exact.data.items.len);
    try std.testing.expect(!exact.truncated);
    exact.append(60, "x");
    try std.testing.expect(exact.truncated);
    var duration = term.capture.Capture.init(std.testing.allocator, 1, 1, 0, 80, 24);
    defer duration.deinit();
    duration.append(60, "x");
    try std.testing.expectEqual(@as(u32, 1), duration.events);
    duration.append(61, "x");
    try std.testing.expect(duration.truncated);
    var overflow = term.capture.Capture.init(std.testing.allocator, 1, 1, std.math.minInt(i64), 80, 24);
    defer overflow.deinit();
    overflow.append(std.math.maxInt(i64), "x");
    try std.testing.expect(overflow.truncated);
}

test "Phase 7 independent audit FANOCAP hostile header and truncation matrix" {
    var cap = term.capture.Capture.init(std.testing.allocator, 1, 10, 0, 80, 24);
    defer cap.deinit();
    cap.append(0, "x");
    cap.appendResize(600, 80, 24);
    const file = try cap.serialize(std.testing.allocator);
    defer std.testing.allocator.free(file);
    for (0..file.len) |end| {
        if (term.capture.parse(file[0..end])) |_| return error.AcceptedTruncation else |_| {}
    }
    const mutations = [_]struct { offset: usize, value: u8 }{
        .{ .offset = 0, .value = 0 }, // magic
        .{ .offset = 8, .value = 2 }, // version
        .{ .offset = 10, .value = 2 }, // reserved flags
        .{ .offset = 12, .value = 0 }, // session identity
        .{ .offset = 20, .value = 0 }, // frequency
        .{ .offset = 28, .value = 3 }, // count
        .{ .offset = 32, .value = 0 }, // data size
        .{ .offset = 36, .value = 0 }, // dimensions
        .{ .offset = 48, .value = 0 }, // empty output record
        .{ .offset = 51, .value = 0x40 }, // unknown length/type bits
        .{ .offset = 53, .value = 89 }, // duration 601 ticks
        .{ .offset = 61, .value = 5 }, // resize length
        .{ .offset = 63, .value = 1 }, // huge resize length
    };
    const changed = try std.testing.allocator.dupe(u8, file);
    defer std.testing.allocator.free(changed);
    for (mutations) |mutation| {
        @memcpy(changed, file);
        changed[mutation.offset] = mutation.value;
        if (term.capture.parse(changed)) |_| return error.AcceptedMalformedCapture else |_| {}
    }
    const trailing = try std.testing.allocator.alloc(u8, file.len + 1);
    defer std.testing.allocator.free(trailing);
    @memcpy(trailing[0..file.len], file);
    trailing[file.len] = 0;
    try std.testing.expectError(error.InvalidHeader, term.capture.parse(trailing));
}

test "Phase 7 independent audit observer leaves pinned engine text and cursor unchanged" {
    const fixture = "start\r\n\x1b[31mCafé Ω\x1b[0m\x1b]52;c;secret\x07\x1b[6n\r\nend";
    for (1..9) |width| {
        const cfg = term.schema.Config.initDefault();
        const observed = try term.session.Session.initWithId(std.testing.allocator, 9021, cfg, 40, 8, 9, 18, "synthetic", null);
        defer observed.deinit();
        const control = try term.session.Session.initWithId(std.testing.allocator, 9022, cfg, 40, 8, 9, 18, "synthetic", null);
        defer control.deinit();
        try observed.setProtocolInspection(true);
        var offset: usize = 0;
        while (offset < fixture.len) {
            const end = @min(fixture.len, offset + width);
            observed.processVtBytes(fixture[offset..end]);
            control.processVtBytes(fixture[offset..end]);
            offset = end;
        }
        for ([_]c.GhosttyTerminalData{ c.GHOSTTY_TERMINAL_DATA_CURSOR_X, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y }) |field| {
            var left: u16 = 0;
            var right: u16 = 0;
            try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(observed.term, field, &left));
            try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(control.term, field, &right));
            try std.testing.expectEqual(left, right);
        }
        term.selection.setSelectionSpan(observed, 0, 0, 39, 7);
        term.selection.setSelectionSpan(control, 0, 0, 39, 7);
        const left = term.selection.activeSelectionText(observed) orelse return error.MissingObservedText;
        defer std.testing.allocator.free(left);
        const right = term.selection.activeSelectionText(control) orelse return error.MissingControlText;
        defer std.testing.allocator.free(right);
        try std.testing.expectEqualStrings(right, left);
        try std.testing.expect(observed.pty == null and control.pty == null);
    }
}

test "Phase 7 audit ESC intermediate C0 and cancellation preserve framing at every split" {
    const fixture = "\x1b(\x0fB\x1b[1;\x09;2m\x1b]2;secret\x1b[2J\x1b[9\x18\x1bc";
    var whole: term.protocol.Inspector = .{};
    whole.observe(1, .pty_output, 1, fixture);
    try std.testing.expectEqual(@as(usize, 8), whole.len);
    try std.testing.expectEqual(term.protocol.Family.c0, whole.at(0).?.family);
    try std.testing.expectEqual(@as(u8, 'B'), whole.at(1).?.final_byte);
    try std.testing.expectEqualSlices(u16, &.{ 1, 0, 2 }, whole.at(3).?.params[0..3]);
    for (0..fixture.len + 1) |split| {
        var actual: term.protocol.Inspector = .{};
        actual.observe(1, .pty_output, 1, fixture[0..split]);
        actual.observe(1, .pty_output, 1, fixture[split..]);
        try std.testing.expectEqual(whole.len, actual.len);
        for (0..whole.len) |i| try std.testing.expectEqualDeep(whole.at(i).?, actual.at(i).?);
    }
}

test "Phase 7 audit silent capture expiry is bounded without output or allocation" {
    var capture = term.capture.Capture.init(std.testing.allocator, 1, 10, 0, 80, 24);
    defer capture.deinit();
    try std.testing.expect(!capture.expire(600));
    try std.testing.expect(capture.expire(601));
    try std.testing.expect(!capture.recording and capture.truncated);
    try std.testing.expectEqual(@as(usize, 0), capture.data.capacity);
    capture.append(602, "rejected");
    try std.testing.expectEqual(@as(u32, 0), capture.events);
    try std.testing.expect(!capture.expire(603));
}

test "Phase 7 reserved workers retain stack headroom across repeated joins" {
    const Probe = struct {
        done: bool = false,
        noinline fn run(self: *@This()) void {
            var buffer: [2 * 1024 * 1024]u8 = undefined;
            @memset(&buffer, 37);
            std.mem.doNotOptimizeAway(&buffer);
            self.done = buffer[0] == 37 and buffer[buffer.len - 1] == 37;
        }
    };
    var before: u32 = 0;
    var after: u32 = 0;
    _ = win32.GetProcessHandleCount(win32.GetCurrentProcess(), &before);
    for (0..100) |_| {
        var probe: Probe = .{};
        const thread = try term.worker_thread.Thread.spawn(Probe.run, &probe);
        thread.join();
        try std.testing.expect(probe.done);
    }
    _ = win32.GetProcessHandleCount(win32.GetCurrentProcess(), &after);
    try std.testing.expectEqual(before, after);
}

test "Phase 7 inspector equal-clock events retain deterministic newest-first order" {
    var inspector: term.protocol.Inspector = .{};
    inspector.observe(1, .pty_output, 1, "\x1b[31m\x1b[2J");
    inspector.observe(1, .terminal_response, 1, "\x1b[0n");
    try std.testing.expect(term.protocol.newer(inspector.at(2).?, inspector.at(1).?));
    try std.testing.expect(term.protocol.newer(inspector.at(1).?, inspector.at(0).?));
    try std.testing.expect(!term.protocol.newer(inspector.at(0).?, inspector.at(2).?));
}

test "Phase 7 playback deterministic rational clock pause resize seek and restart" {
    var cap = term.capture.Capture.init(std.testing.allocator, 1, 2, 0, 80, 24);
    defer cap.deinit();
    cap.append(1, "a");
    cap.appendResize(2, 40, 8);
    cap.append(2, "b");
    const file = try cap.serialize(std.testing.allocator);
    defer std.testing.allocator.free(file);
    var player = try term.replay.Playback.init(std.testing.allocator, file, 3, 0);
    defer player.deinit();
    try player.toggle(0);
    try std.testing.expectEqual(@as(u32, 0), try player.tick(1, 32));
    try std.testing.expectEqual(@as(u32, 1), try player.tick(2, 32));
    try std.testing.expectEqual(@as(u64, 1), player.playhead);
    try std.testing.expectEqual(@as(u32, 2), try player.tick(3, 32));
    try std.testing.expectEqual(@as(u16, 40), player.cols);
    try std.testing.expectEqual(@as(u16, 8), player.rows);
    try std.testing.expect(!player.playing);
    try player.restart(4);
    try std.testing.expectEqual(@as(u32, 0), player.index());
    try std.testing.expectEqual(@as(u16, 80), player.cols);
    try player.seek(2, 4);
    _ = try player.tick(4, 32);
    try std.testing.expectEqual(@as(u32, 2), player.index());
    try player.seek(1, 4);
    _ = try player.tick(4, 32);
    try std.testing.expectEqual(@as(u16, 80), player.cols);
    try std.testing.expectEqual(@as(u16, 1), player.engine.replay.cursor().x);
    player.cancel(5);
    _ = try player.tick(100, 32);
    try std.testing.expectEqual(@as(u32, 1), player.index());
    try player.setSpeed(4, 100);
    try std.testing.expectEqual(@as(usize, 4), player.speed);
}

test "Phase 7 playback maximum records bounded reconstruction and cancellation" {
    var cap = term.capture.Capture.init(std.testing.allocator, 1, 10000, 0, 80, 24);
    defer cap.deinit();
    for (0..term.capture.MaxEvents) |i| cap.append(@intCast(i), "x");
    const file = try cap.serialize(std.testing.allocator);
    defer std.testing.allocator.free(file);
    var player = try term.replay.Playback.init(std.testing.allocator, file, 10000, 0);
    defer player.deinit();
    try player.seek(player.count(), 0);
    try std.testing.expectEqual(@as(u32, 32), try player.tick(0, std.math.maxInt(u32)));
    player.cancel(0);
    try std.testing.expect(player.seeking == null);
    try std.testing.expectEqual(@as(u32, 32), player.index());
    try player.seek(player.count(), 0);
    try player.toggle(0); // Play interrupts an unfinished seek at its applied position.
    try std.testing.expect(player.playing);
    try std.testing.expectEqual(@as(u32, 64), player.index());
    try std.testing.expectEqual(@as(u64, 63), player.positionTime());
    try std.testing.expectEqual(player.applied_time, player.playhead);
    player.cancel(0);
    try player.seek(17, 0);
    _ = try player.tick(0, 32);
    var oracle = try term.capture.OfflineReplay.init(try term.capture.parse(file));
    defer oracle.deinit();
    for (0..17) |_| _ = oracle.step();
    try std.testing.expectEqualDeep(oracle.cursor(), player.engine.replay.cursor());
    try player.seek(player.count(), 0);
    while (player.seeking != null) _ = try player.tick(0, 32);
    try std.testing.expectEqual(term.capture.MaxEvents, player.index());
    try player.restart(0);
    try std.testing.expectEqual(@as(u32, 0), player.index());
}

test "Phase 7 playback owned bytes admission OOM and maximum dimensions" {
    var cap = term.capture.Capture.init(std.testing.allocator, 1, 1, 0, 4096, 64);
    defer cap.deinit();
    cap.append(0, "\x1b[6n\x1b]52;c;secret\x07\x1b_Ga=t,t=f;untrusted\x1b\\");
    const file = try cap.serialize(std.testing.allocator);
    defer std.testing.allocator.free(file);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, term.replay.Playback.init(failing.allocator(), file, 1, 0));
    try std.testing.expectError(error.InvalidClock, term.replay.Playback.init(std.testing.allocator, file, 0, 0));
    var player = try term.replay.Playback.init(std.testing.allocator, file, 1, 0);
    defer player.deinit();
    try std.testing.expect(player.bytes.ptr != file.ptr);
    try std.testing.expectEqual(@as(u16, 4096), player.cols);
    try std.testing.expect(try player.step(0));
    var storage: usize = 1;
    _ = c.ghostty_terminal_get(player.engine.replay.terminal, c.GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_STORAGE_LIMIT, &storage);
    try std.testing.expectEqual(@as(usize, 0), storage);
    file[8] = 2;
    try std.testing.expectError(error.UnsupportedVersion, term.replay.Playback.init(std.testing.allocator, file, 1, 0));
}

test "Phase 7 playback extreme monotonic arithmetic does not overflow" {
    var cap = term.capture.Capture.init(std.testing.allocator, 1, 1, 0, 80, 24);
    defer cap.deinit();
    cap.append(1, "x");
    const file = try cap.serialize(std.testing.allocator);
    defer std.testing.allocator.free(file);
    @memset(file[20..28], 255);
    @memset(file[40..48], 255);
    var player = try term.replay.Playback.init(std.testing.allocator, file, std.math.maxInt(u64), std.math.minInt(i64));
    defer player.deinit();
    player.speed = 4;
    try player.toggle(std.math.minInt(i64));
    _ = try player.tick(std.math.maxInt(i64), 32);
    try std.testing.expectEqual(std.math.maxInt(u64), player.playhead);
    try std.testing.expectEqual(@as(u32, 1), player.index());
    const before = player.playhead;
    _ = try player.tick(0, 32);
    try std.testing.expectEqual(before, player.playhead);
}

test "Phase 7 maximum capture saturation replay restart seek raw timing samples" {
    var cap = term.capture.Capture.init(std.testing.allocator, 1, 10000, 0, 80, 24);
    defer cap.deinit();
    const payload: [116]u8 = @splat('x');
    for (0..term.capture.MaxEvents) |i| cap.append(@intCast(i), &payload);
    try std.testing.expectEqual(term.capture.MaxDataBytes, cap.data.items.len);
    cap.append(5000, "rejected");
    try std.testing.expect(cap.truncated);
    const file = try cap.serialize(std.testing.allocator);
    defer std.testing.allocator.free(file);
    try std.testing.expectEqual(term.capture.MaxFileBytes, file.len);
    var hz: i64 = 0;
    _ = win32.QueryPerformanceFrequency(&hz);
    var samples: [100]u64 = undefined;
    var restarts: [100]u64 = undefined;
    var player = try term.replay.Playback.init(std.testing.allocator, file, @intCast(hz), 0);
    defer player.deinit();
    for (0..100) |trial| {
        var a: i64 = 0;
        var b: i64 = 0;
        var d: i64 = 0;
        _ = win32.QueryPerformanceCounter(&a);
        try player.seek(player.count(), 0);
        while (player.seeking != null) _ = try player.tick(0, 32);
        _ = win32.QueryPerformanceCounter(&b);
        try player.restart(0);
        _ = win32.QueryPerformanceCounter(&d);
        samples[trial] = @intCast(b - a);
        restarts[trial] = @intCast(d - b);
    }
    std.debug.print("PHASE7_MAX_CAPTURE_REPLAY mode={s} samples=100 data_bytes={d} file_bytes={d} records={d} qpc_hz={d} seek_ticks={any} restart_ticks={any} CPU-only excludes viewer/rendering\\n", .{ @tagName(@import("builtin").mode), term.capture.MaxDataBytes, file.len, cap.events, hz, samples, restarts });
}

test "Phase 7 playback timeline advances and preserves pause position between records" {
    var cap = term.capture.Capture.init(std.testing.allocator, 1, 1000, 0, 80, 24);
    defer cap.deinit();
    cap.append(0, "a");
    cap.append(1000, "b");
    const file = try cap.serialize(std.testing.allocator);
    defer std.testing.allocator.free(file);
    var player = try term.replay.Playback.init(std.testing.allocator, file, 1000, 0);
    defer player.deinit();
    try player.toggle(0);
    _ = try player.tick(500, 32);
    try std.testing.expectEqual(@as(u64, 0), player.applied_time);
    try std.testing.expectEqual(@as(u64, 500), player.positionTime());
    try player.toggle(600);
    try std.testing.expect(!player.playing);
    try std.testing.expectEqual(@as(u64, 600), player.positionTime());
    _ = try player.tick(10000, 32);
    try std.testing.expectEqual(@as(u64, 600), player.positionTime());
    try player.toggle(10000);
    _ = try player.tick(10400, 32);
    try std.testing.expectEqual(@as(u32, 2), player.index());
}

test "PowerShell command output attribution survives OSC text and read fragmentation" {
    const prefix = "\x1b]133;A\x07\x1b]133;B\x07PS> command\r\n";
    const tail = "VALUE\r\n\x1b]133;D;0\x07\x1b]133;A\x07\x1b]133;B\x07NEXT> ";
    const markers = [_][]const u8{ "\x1b]133;C\x07", "\x1b]133;C;cmdline_url=command\x07" };
    for (markers) |marker| {
        for ([_]bool{ false, true }) |bytewise| {
            var cfg = term.schema.Config.initDefault();
            cfg.shell_integration_enabled = true;
            cfg.shell_integration_command_text = true;
            const session = try term.session.Session.initWithId(std.testing.allocator, 9988, cfg, 80, 24, 9, 20, "synthetic", null);
            defer session.deinit();
            session.processVtBytes(prefix);
            const bytes = try std.mem.concat(std.testing.allocator, u8, &.{ marker, tail });
            defer std.testing.allocator.free(bytes);
            if (bytewise) {
                for (bytes) |byte| session.processVtBytes(&.{byte});
            } else session.processVtBytes(bytes);
            const record = &session.commands.?.records[0];
            var first: c.GhosttyPointCoordinate = undefined;
            var last: c.GhosttyPointCoordinate = undefined;
            _ = c.ghostty_tracked_grid_ref_point(record.output_start, c.GHOSTTY_POINT_TAG_SCREEN, &first);
            _ = c.ghostty_tracked_grid_ref_point(record.output_end, c.GHOSTTY_POINT_TAG_SCREEN, &last);
            var output = term.selection.commandTextSnapshotById(session, record.id, .output, 1024);
            defer output.deinit(std.testing.allocator);
            std.debug.print("FANO_PWSH_RANGE bytewise={} url={} start={d},{d} end={d},{d} status={s} output={s}\n", .{ bytewise, marker.len > 10, first.x, first.y, last.x, last.y, @tagName(output.status), output.bytes orelse "(none)" });
            try std.testing.expectEqual(term.selection.CommandTextStatus.complete, output.status);
            try std.testing.expectEqualStrings("VALUE", std.mem.trimEnd(u8, output.bytes.?, " \r\n"));
        }
    }
}

test "command output edges handle pending wrap empty output and same-line prompt exclusion" {
    const cases = [_]struct { before: []const u8, output: []const u8, expected: []const u8 }{
        .{ .before = "", .output = "VALUE  ", .expected = "VALUE  " },
        .{ .before = "", .output = "12345678", .expected = "12345678" },
        .{ .before = "12345678", .output = "X", .expected = "X" },
        .{ .before = "12345678", .output = "", .expected = "" },
        .{ .before = "", .output = "", .expected = "" },
    };
    for (cases) |case| {
        var cfg = term.schema.Config.initDefault();
        cfg.shell_integration_enabled = true;
        const sess = try term.session.Session.initWithId(std.testing.allocator, 9989, cfg, 8, 8, 9, 20, "synthetic", null);
        defer sess.deinit();
        sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07");
        sess.processVtBytes(case.before);
        sess.processVtBytes("\x1b]133;C\x07");
        sess.processVtBytes(case.output);
        sess.processVtBytes("\x1b]133;D;0\x07\x1b]133;A\x07\x1b]133;B\x07NEXT>");
        var result = term.selection.commandTextSnapshotById(sess, sess.commands.?.records[0].id, .output, 1024);
        defer result.deinit(std.testing.allocator);
        if (case.expected.len == 0) {
            try std.testing.expectEqual(term.selection.CommandTextStatus.empty, result.status);
            try std.testing.expect(!term.selection.selectCommandOutputById(sess, sess.commands.?.records[0].id));
        } else {
            try std.testing.expectEqual(term.selection.CommandTextStatus.complete, result.status);
            try std.testing.expectEqualStrings(case.expected, result.bytes.?);
        }
        try std.testing.expectEqual(@as(usize, 0), term.selection.runCurrentCommandSearchQuery(sess, "NEXT", true, false, false).total);
    }
}

test "resize invalidation retains metadata and wholly historical command locations" {
    var cfg = term.schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    cfg.shell_integration_command_text = true;
    const sess = try term.session.Session.initWithId(std.testing.allocator, 9990, cfg, 40, 4, 9, 20, "synthetic", null);
    defer sess.deinit();
    sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C;cmdline_url=old\x07OLD\r\n\x1b]133;D;7\x07");
    for (0..10) |_| sess.processVtBytes("filler\r\n");
    sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C;cmdline_url=new\x07NEW\r\n\x1b]133;D;0\x07");
    const history = sess.commands.?;
    const old_ref = history.records[0].output_start;
    const id = history.records[1].id;
    history.invalidateActiveLocations();
    try std.testing.expectEqual(old_ref, history.records[0].output_start);
    try std.testing.expect(term.selection.commandOutputAvailableById(sess, history.records[0].id));
    try std.testing.expect(history.records[1].output_start == null);
    try std.testing.expectEqual(id, history.records[1].id);
    try std.testing.expectEqualStrings("new", history.records[1].text[0..history.records[1].text_len]);
    try std.testing.expect(history.records[1].has_exit_status);
    try std.testing.expect(!term.selection.commandOutputAvailableById(sess, id));
    // An engine-only reflow has no ConPTY repaint and keeps historical pins.
    sess.resizeTerminal(30, 5, 9, 20);
    try std.testing.expect(term.selection.commandOutputAvailableById(sess, history.records[0].id));
}

test "multiline paste configuration is transactional and profile overrides inherit on reload" {
    var cfg = term.schema.Config.initDefault();
    try std.testing.expectEqual(term.schema.PasteMode.auto, cfg.pasteModeForProfile("pwsh"));
    var diag: term.schema.DiagnosticReport = .{};
    term.toml_loader.parseTomlIntoConfig("paste.toml", "[input]\npaste_mode='review'\n[profiles.pwsh]\npaste_mode='direct'\n[profiles.git-bash]\npaste_mode='auto'\n", &cfg, &diag);
    try std.testing.expect(!diag.hasErrors());
    try std.testing.expectEqual(term.schema.PasteMode.direct, cfg.pasteModeForProfile("pwsh"));
    try std.testing.expectEqual(term.schema.PasteMode.auto, cfg.pasteModeForProfile("git-bash"));
    try std.testing.expectEqual(term.schema.PasteMode.review, cfg.pasteModeForProfile("wsl-fish"));
    var bad: term.schema.DiagnosticReport = .{};
    var candidate = cfg;
    term.toml_loader.parseTomlIntoConfig("paste-bad.toml", "[input]\npaste_mode='direct'\n[profiles.pwsh]\npaste_mode=1\n", &candidate, &bad);
    if (!bad.hasErrors()) cfg = candidate;
    try std.testing.expect(bad.hasErrors());
    try std.testing.expectEqual(term.schema.PasteMode.review, cfg.paste_mode);
    var unknown: term.schema.DiagnosticReport = .{};
    term.toml_loader.parseTomlIntoConfig("paste-bad-mode.toml", "[input]\npaste_mode='execute'\n", &cfg, &unknown);
    try std.testing.expect(unknown.hasErrors());
}

test "paste review normalization preserves blank trailing lines and sanitizes delimiters and C0 C1" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "a\r\nb\r\n", .expected = "a\nb\n" },
        .{ .input = "a\nb\n\n", .expected = "a\nb\n\n" },
        .{ .input = "a\r\rb", .expected = "a\n\nb" },
        .{ .input = "single café λ 😀", .expected = "single café λ 😀" },
        .{ .input = "\x00\x03\x1b[201~\x1b[200~\x7f\xc2\x9b\t\n", .expected = "   [201~ [200~  \t\n" },
    };
    for (cases) |case| {
        var buffer = try term.paste.Buffer.init(std.testing.allocator, case.input, 44, false);
        defer buffer.deinit();
        try std.testing.expectEqualStrings(case.expected, buffer.text());
        try std.testing.expect(std.unicode.utf8ValidateSlice(buffer.text()));
    }
    var invalid = [_]u8{0xff};
    try std.testing.expectError(error.InvalidUtf8, term.paste.Buffer.init(std.testing.allocator, &invalid, 44, false));
}

test "synthetic clipboard UTF16 conversion enforces byte limits without accessing system clipboard" {
    const utf16 = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, "café λ 😀\r\n");
    defer std.testing.allocator.free(utf16);
    const decoded = term.selection.decodeClipboardUtf16(std.testing.allocator, utf16, 64).?;
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("café λ 😀\r\n", decoded);
    try std.testing.expect(term.selection.decodeClipboardUtf16(std.testing.allocator, utf16, 4) == null);
    try std.testing.expect(term.selection.decodeClipboardUtf16(std.testing.allocator, &.{0xd800}, 64) == null);
    try std.testing.expect(term.selection.decodeClipboardUtf16(std.testing.allocator, &.{ 0x03bb, 0x03bb }, 3) == null);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expect(term.selection.decodeClipboardUtf16(failing.allocator(), utf16, 64) == null);
}

test "paste review Unicode editing limits allocation failures and clearing" {
    var buffer = try term.paste.Buffer.init(std.testing.allocator, "one\ncafé λ 😀", 45, false);
    defer buffer.deinit();
    buffer.left();
    buffer.erase(false);
    try std.testing.expectEqualStrings("one\ncafé λ ", buffer.text());
    buffer.erase(true);
    buffer.erase(true);
    try std.testing.expectEqualStrings("one\ncafé ", buffer.text());
    buffer.home(false);
    try buffer.insert("new ");
    buffer.vertical(false);
    try std.testing.expect(buffer.cursor <= 3);
    buffer.end(true);
    buffer.select_all = true;
    try buffer.insert("replacement\n");
    try std.testing.expectEqualStrings("replacement\n", buffer.text());
    const large = try std.testing.allocator.alloc(u8, term.paste.MaxBytes);
    defer std.testing.allocator.free(large);
    @memset(large, 'x');
    buffer.select_all = true;
    try buffer.insert(large);
    try std.testing.expectError(error.PasteTooLarge, buffer.insert("x"));
    try std.testing.expectEqual(@as(usize, term.paste.MaxBytes), buffer.len);
    buffer.select_all = true;
    buffer.erase(false);
    try std.testing.expectEqual(@as(usize, 0), buffer.len);
    try std.testing.expect(std.mem.allEqual(u8, buffer.bytes, 0));
    try buffer.insert("keep");
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const saved_allocator = buffer.allocator;
    buffer.allocator = failing.allocator();
    buffer.select_all = true;
    try std.testing.expectError(error.OutOfMemory, buffer.insert("replace"));
    buffer.allocator = saved_allocator;
    try std.testing.expectEqualStrings("keep", buffer.text());
    try std.testing.expect(buffer.select_all);
}

test "atomic paste preserves negotiation sanitization and all-or-nothing backpressure" {
    const cfg = term.schema.Config.initDefault();
    const sess = try term.session.Session.initWithId(std.testing.allocator, 9951, cfg, 40, 8, 9, 18, "pwsh", null);
    defer sess.deinit();
    var pty: term.conpty.PtySession = undefined;
    pty.in_queue = try term.conpty.ByteRingQueue.init(std.testing.allocator, 64);
    defer pty.in_queue.deinit();
    pty.stopping = .init(false);
    pty.child_exited = .init(false);
    sess.pty = &pty;
    defer sess.pty = null;
    var received: [128]u8 = undefined;
    try std.testing.expectEqual(term.selection.PasteResult.accepted, term.selection.pasteAtomic(sess, "a\r\nb\n", false, false));
    const n = pty.in_queue.popWait(&received);
    try std.testing.expectEqualStrings("a\rb\r", received[0..n]);
    sess.processVtBytes("\x1b[?2004h");
    try std.testing.expectEqual(term.selection.PasteResult.mode_changed, term.selection.pasteAtomic(sess, "a\nb", false, false));
    try std.testing.expectEqual(@as(usize, 0), pty.in_queue.len);
    try std.testing.expectEqual(term.selection.PasteResult.accepted, term.selection.pasteAtomic(sess, "a\nb\x1b[201~", true, false));
    const m = pty.in_queue.popWait(&received);
    try std.testing.expect(std.mem.startsWith(u8, received[0..m], "\x1b[200~"));
    try std.testing.expect(std.mem.endsWith(u8, received[0..m], "\x1b[201~"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, received[0..m], "\x1b[201~"));
    var fill: [63]u8 = @splat('x');
    try std.testing.expectEqual(term.conpty.ByteRingQueue.ReplyAdmission.accepted, pty.in_queue.tryPushPaste(&fill));
    const before = pty.in_queue.telemetry();
    try std.testing.expectEqual(term.selection.PasteResult.full, term.selection.pasteAtomic(sess, "more\n", true, false));
    const after = pty.in_queue.telemetry();
    try std.testing.expectEqual(before.total_bytes, after.total_bytes);
    try std.testing.expectEqual(before.occupancy, after.occupancy);
    try std.testing.expectEqual(before.dropped_bytes, after.dropped_bytes);
    pty.in_queue.close();
    try std.testing.expectEqual(term.selection.PasteResult.closed, term.selection.pasteAtomic(sess, "a", true, false));
}

test "application review buffers isolate input target focus modes and explicit overrides" {
    const allocator = std.testing.allocator;
    var cfg = term.schema.Config.initDefault();
    cfg.paste_mode = .review;
    cfg.confirm_unsafe_paste = false;
    cfg.shell_integration_enabled = true;
    const sess = try term.session.Session.initWithId(allocator, 9952, cfg, 40, 8, 9, 18, "pwsh", null);
    var tabs = term.manager.TabManager.init(allocator);
    defer tabs.deinit();
    _ = try tabs.registerInitialSession(sess);
    var renderer = try term.renderer.Renderer.init(allocator);
    defer renderer.deinit();
    var app: term.app.App = .{ .allocator = allocator, .io = std.testing.io, .cfg = cfg, .renderer = renderer, .tabs = tabs, .launch_info = undefined, .metrics = .{ .allocator = allocator }, .client_w = 420, .client_h = 660 };
    var pty: term.conpty.PtySession = undefined;
    pty.in_queue = try term.conpty.ByteRingQueue.init(allocator, 256 * 1024);
    defer pty.in_queue.deinit();
    pty.stopping = .init(false);
    pty.child_exited = .init(false);
    sess.pty = &pty;
    defer sess.pty = null;
    sess.active_down_mods = c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_SHIFT;
    app.pasteUtf8Checked(sess.id, "first\r\nsecond");
    try std.testing.expectEqual(@as(c.GhosttyMods, 0), sess.active_down_mods);
    try std.testing.expectEqual(term.app.ModalKind.paste_review, app.modal_kind);
    try std.testing.expectEqual(@as(usize, 0), pty.in_queue.len);
    app.dispatchKeyDown('Q', 0, false, false, &.{'@'}, c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_ALT_SIDE);
    try std.testing.expectEqualStrings("first\nsecond@", app.paste_review.?.text());
    app.dispatchKeyDown(term.win32.VK_RETURN, 0, false, true, &.{}, 0);
    try std.testing.expectEqual(@as(usize, 0), pty.in_queue.len);
    app.dispatchKeyDown(term.win32.VK_RETURN, 0, false, false, &.{}, c.GHOSTTY_MODS_SHIFT);
    try std.testing.expectEqualStrings("first\nsecond@\n", app.paste_review.?.text());
    app.dispatchKeyDown(term.win32.VK_RETURN, 0, false, false, &.{}, 0);
    try std.testing.expectEqual(term.app.ModalKind.none, app.modal_kind);
    const submitted_bytes = pty.in_queue.len;
    app.dispatchKeyDown(term.win32.VK_RETURN, 0, false, true, &.{}, 0);
    try std.testing.expectEqual(submitted_bytes, pty.in_queue.len);
    app.onKeyUp(term.win32.VK_RETURN, 0, false);
    var received: [128]u8 = undefined;
    const n = pty.in_queue.popWait(&received);
    try std.testing.expectEqualStrings("first\rsecond@\r", received[0..n]);
    app.pasteUtf8Checked(sess.id, "cancel\nme");
    app.onRButtonDown(0, 0);
    app.onRButtonUp(0, 0, 0);
    app.onMButtonDown(0, 0);
    app.onMButtonUp(0, 0, 0);
    app.onMouseMove(0, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), pty.in_queue.len);
    app.onActivate(null, false);
    try std.testing.expect(app.paste_review == null);
    try std.testing.expectEqual(@as(usize, 0), pty.in_queue.len);
    app.pasteUtf8Checked(sess.id, "wrong\nscreen");
    sess.processVtBytes("\x1b[?1049h");
    app.dispatchKeyDown(term.win32.VK_RETURN, 0, false, false, &.{}, 0);
    try std.testing.expect(app.paste_review == null);
    try std.testing.expectEqual(@as(usize, 0), pty.in_queue.len);
    app.pasteUtf8Checked(sess.id, "editor\ntext");
    app.dispatchKeyDown(term.win32.VK_RETURN, 0, false, false, &.{}, 0);
    const m = pty.in_queue.popWait(&received);
    try std.testing.expectEqualStrings("editor\rtext", received[0..m]);
    sess.processVtBytes("\x1b[?1049l\x1b[?2004h");
    app.pasteUtf8Checked(sess.id, "native\nedit\n");
    try std.testing.expectEqual(term.app.ModalKind.none, app.modal_kind);
    const native = pty.in_queue.popWait(&received);
    try std.testing.expectEqualStrings("\x1b[200~native\nedit\n\x1b[201~", received[0..native]);
    try std.testing.expect(!term.selection.inspectPasteHazard("a\nb", .warn_control).requires_confirm);
    try std.testing.expect(term.selection.inspectPasteHazard("a\nb", .warn_multiline).requires_confirm);
    try std.testing.expect(term.selection.inspectPasteHazard("\x1b[201~", .warn_control).requires_confirm);
    var bindings: term.schema.DiagnosticReport = .{};
    term.toml_loader.parseTomlIntoConfig("bindings.toml", "[keybindings]\n'ctrl+v'='none'\n", &app.cfg, &bindings);
    try std.testing.expect(!bindings.hasErrors());
    app.dispatchKeyDown('V', 0, false, false, &.{}, c.GHOSTTY_MODS_CTRL);
    try std.testing.expect(app.paste_review == null);
    try std.testing.expectEqual(@as(usize, 1), pty.in_queue.len);
    const unbound = pty.in_queue.popWait(&received);
    try std.testing.expectEqualStrings("\x16", received[0..unbound]);

    sess.processVtBytes("\x1b[?2004l");
    app.pasteUtf8Checked(sess.id, "retry\nblock");
    const fill = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(fill);
    @memset(fill, 'x');
    try std.testing.expectEqual(term.conpty.ByteRingQueue.ReplyAdmission.accepted, pty.in_queue.tryPushPaste(fill));
    app.dispatchKeyDown(term.win32.VK_RETURN, 0, false, false, &.{}, 0);
    try std.testing.expect(app.paste_review != null);
    try std.testing.expectEqualStrings("retry\nblock", app.paste_review.?.text());
    try std.testing.expectEqual(fill.len, pty.in_queue.len);
    _ = pty.in_queue.popWait(fill);
    app.dispatchKeyDown(term.win32.VK_ESCAPE, 0, false, false, &.{}, 0);
    try std.testing.expect(app.paste_review == null);
    try std.testing.expectEqual(@as(usize, 0), pty.in_queue.len);
    app.pasteUtf8Checked(sess.id, "mode\nchange");
    sess.processVtBytes("\x1b[?2004h");
    app.dispatchKeyDown(term.win32.VK_RETURN, 0, false, false, &.{}, 0);
    try std.testing.expect(app.paste_review == null);
    try std.testing.expectEqual(@as(usize, 0), pty.in_queue.len);
    sess.processVtBytes("\x1b[?2004l");

    // A different active pane/session cannot receive the retained block.
    app.pasteUtf8Checked(sess.id, "wrong\ntarget");
    const second = try term.session.Session.initWithId(allocator, 9953, cfg, 40, 8, 9, 18, "pwsh", null);
    _ = try app.tabs.addTabWithSession(&cfg, second);
    app.dispatchKeyDown(term.win32.VK_RETURN, 0, false, false, &.{}, 0);
    try std.testing.expect(app.paste_review == null);
    try std.testing.expectEqual(@as(usize, 0), pty.in_queue.len);
    app.pasteUtf8Checked(second.id, "closed\ntarget");
    _ = app.tabs.closeTab(app.tabs.active_tab_id);
    app.dispatchKeyDown(term.win32.VK_RETURN, 0, false, false, &.{}, 0);
    try std.testing.expect(app.paste_review == null);
    try std.testing.expectEqual(@as(usize, 0), pty.in_queue.len);

    // Recorded directory view owns the complete captured path, independently
    // of the ordinary inspection's bounded row label or current shell cwd.
    sess.processVtBytes("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07result\x1b]133;D;0\x07");
    const record = &sess.commands.?.records[0];
    var path: [500]u8 = @splat('p');
    @memcpy(path[0..3], "C:\\");
    @memcpy(path[490..500], "end-marker");
    @memcpy(record.cwd[0..path.len], &path);
    record.cwd_len = path.len;
    app.handleAction(.open_command_history);
    app.handleAction(.inspect_history_selection);
    app.dispatchKeyDown('W', 0, false, false, &.{}, c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SHIFT);
    try std.testing.expect(app.paste_review.?.read_only);
    try std.testing.expectEqualStrings(&path, app.paste_review.?.text());
    app.dispatchKeyDown('A', 0, false, false, &.{'X'}, 0);
    try std.testing.expectEqualStrings(&path, app.paste_review.?.text());
    app.dispatchKeyDown(term.win32.VK_RETURN, 0, false, false, &.{}, 0);
    try std.testing.expectEqual(@as(usize, 0), pty.in_queue.len);
    app.dispatchKeyDown(term.win32.VK_ESCAPE, 0, false, false, &.{}, 0);

    // Rendering work is an explicit bounded excerpt, not a full-block layout.
    const large = try allocator.alloc(u8, term.paste.MaxBytes + 1);
    defer allocator.free(large);
    @memset(large, 'x');
    large[1] = '\n';
    app.pasteUtf8Checked(sess.id, large);
    try std.testing.expect(app.paste_review == null);
    app.pasteUtf8Checked(sess.id, large[0..term.paste.MaxBytes]);
    try std.testing.expectEqual(term.paste.MaxBytes, app.paste_review.?.len);
    var rows: [16]term.renderer.ModalItemDraw = undefined;
    var text_rows: [16][128]u8 = undefined;
    var badge_rows: [16][48]u8 = undefined;
    var title: [96]u8 = undefined;
    var subtitle: [160]u8 = undefined;
    var footer: [128]u8 = undefined;
    const large_view = app.buildModalOverlayParams(&rows, &text_rows, &badge_rows, &title, &subtitle, &footer).?;
    try std.testing.expect(large_view.items.len <= 16);
    try std.testing.expect(std.mem.indexOf(u8, large_view.subtitle_utf8, "65536/65536") != null);
    try std.testing.expect(std.mem.indexOf(u8, large_view.subtitle_utf8, "[65024..65536]") != null);
    app.dispatchKeyDown(term.win32.VK_HOME, 0, false, false, &.{}, c.GHOSTTY_MODS_CTRL);
    try std.testing.expectEqual(@as(usize, 0), app.paste_review.?.cursor);
    app.dispatchKeyDown(term.win32.VK_ESCAPE, 0, false, false, &.{}, 0);
    var reloaded = cfg;
    reloaded.paste_mode = .auto;
    sess.applyRuntimeConfig(reloaded);
    app.pasteUtf8Checked(sess.id, "reloaded\nmode");
    try std.testing.expect(app.paste_review == null);
    const changed = pty.in_queue.popWait(&received);
    try std.testing.expectEqualStrings("reloaded\rmode", received[0..changed]);
    reloaded.getOrCreateProfile("pwsh").?.paste_mode = .review;
    sess.applyRuntimeConfig(reloaded);
    app.pasteUtf8Checked(sess.id, "profile\nreview");
    try std.testing.expect(app.paste_review != null);
    app.dispatchKeyDown(term.win32.VK_ESCAPE, 0, false, false, &.{}, 0);
}
