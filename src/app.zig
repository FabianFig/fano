const std = @import("std");
const c = @import("ghostty");
const win32 = @import("platform/win32.zig");
const window = @import("platform/window.zig");
const schema = @import("config/schema.zig");
const toml_loader = @import("config/toml_loader.zig");
const profiles = @import("terminal/profiles.zig");
const Session = @import("../src/terminal/session.zig").Session;
const layout = @import("session/layout.zig");
const manager = @import("session/manager.zig");
const conpty = @import("pty/conpty.zig");
const keyboard = @import("input/keyboard.zig");
const selection = @import("input/selection.zig");
const paste_mod = @import("input/paste.zig");
const output_export = @import("terminal/output_export.zig");
const command_diff = @import("terminal/command_diff.zig");
const renderer_mod = @import("render/renderer.zig");
const bridge = @import("render/bridge.zig");
const metrics_mod = @import("diagnostics/metrics.zig");
const protocol_mod = @import("diagnostics/protocol.zig");
const capture_mod = @import("diagnostics/capture.zig");
const env_classify = @import("env/classify.zig");
const env_paths = @import("env/paths.zig");
const env_quoting = @import("env/quoting.zig");
const env_discovery = @import("env/discovery.zig");
const env_desktop = @import("env/desktop.zig");
const workspace_mod = @import("workspace.zig");
const workspace_store_mod = @import("workspace_store.zig");

const HistoryOutputPreviewMaxBytes: usize = 64 * 1024;

const VISUAL_BELL_TIMER_ID: usize = 2;
const ACTIVITY_TIMER_ID: usize = 3;
const STATUS_BANNER_TIMER_ID: usize = 4;
const GRAPHICS_EXPIRY_TIMER_ID: usize = 5;
const RECOVERY_TIMER_ID: usize = 6;
const WORKSPACE_STARTUP_TIMER_ID: usize = 7;
const CAPTURE_TIMER_ID: usize = 8;
const workspace_startup = @import("workspace_startup.zig");

test "Kitty acknowledgement drain delivers outstanding replies after runtime disablement" {
    const graphics = @import("graphics/store.zig");
    if (!graphics.available) return error.SkipZigTest;

    var term: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &term, 40, 10));
    defer c.ghostty_terminal_free(term);
    const store = (try graphics.Store.create(std.testing.allocator, term, .{ .graphics_enabled = true }, .preview, 8, 16)).?;
    defer store.destroy();
    const transmission: @FieldType(@import("graphics/parser.zig").VtGraphicsScanner.Event, "kitty_complete") = .{
        .terminated = true,
        .reason = .none,
        .meta = .{ .action = 't', .image_id = 17, .width = 1, .height = 1 },
        .payload = "/4AAQA==",
    };
    try std.testing.expectEqualStrings("OK", store.kitty(transmission, 1).?.result);
    try std.testing.expect(store.kitty(transmission, 2) == null);
    store.failPending(); // Leave an already settled failure queued.
    try std.testing.expect(store.kitty(transmission, 3) == null);

    // Model the graphics-store transition performed by applyRuntimeConfig.
    var pty: conpty.PtySession = undefined;
    pty.stopping = .init(false);
    pty.in_queue = try conpty.ByteRingQueue.init(std.testing.allocator, 40);
    defer pty.in_queue.deinit();
    const ordinary = "user input waiting in the queue......";
    try std.testing.expect(pty.writeInput(ordinary));
    var session: Session = undefined;
    session.mutex = .{};
    session.graphics_reply_space = .{};
    session.graphics_store = store;
    session.pty = &pty;
    session.protocol_inspector = null;
    var sessions: [1]*Session = undefined;
    var app: App = undefined;
    app.cfg = .{ .graphics_enabled = false };
    app.renderer.gfx = null;
    app.tabs.sessions = .initBuffer(&sessions);
    app.tabs.sessions.appendAssumeCapacity(&session);

    store.clear();
    for (0..2) |_| app.settleGraphicsReplies();
    store.scanner.disable();
    for (0..2) |_| app.settleGraphicsReplies();
    try std.testing.expectEqual(ordinary.len, pty.in_queue.len);
    try std.testing.expectEqual(ordinary.len, pty.in_queue.total_pushed);
    try std.testing.expectEqual(@as(usize, 2), store.reply_len);
    try std.testing.expectEqual(@as(u8, 1), store.replies_this_window);

    var buffer: [128]u8 = undefined;
    var wake = false;
    const first = pty.in_queue.popWaitNotify(buffer[0..1], &wake);
    try std.testing.expectEqualStrings(ordinary[0..1], buffer[0..first]);
    try std.testing.expect(!wake);
    const rest = pty.in_queue.popWaitNotify(&buffer, &wake);
    try std.testing.expectEqualStrings(ordinary[1..], buffer[0..rest]);
    try std.testing.expect(wake);
    app.settleGraphicsReplies();
    app.settleGraphicsReplies();
    const expected = "\x1b_Gi=17;ENOSPC\x1b\\\x1b_Gi=17;OK\x1b\\";
    try std.testing.expectEqual(@as(usize, expected.len), pty.in_queue.len);
    const len = pty.in_queue.popWait(&buffer);
    try std.testing.expectEqualStrings(expected, buffer[0..len]);
    try std.testing.expect(store.popReady() == null);
    try std.testing.expectEqual(@as(u8, 2), store.replies_this_window);
}

pub const ModalKind = enum {
    none,
    paste_review,
    profile_chooser,
    env_inspector,
    command_history,
    workspace_manager,
    protocol_inspector,
    action_palette,
    metrics_inspector,
};

const WorkspaceEditMode = enum { none, new, rename, duplicate };

pub fn formatObservedDuration(ticks_opt: ?u64, frequency: i64, out: []u8) []const u8 {
    const ticks = ticks_opt orelse return "unavailable";
    if (frequency <= 0) return "unavailable";
    const hz: u64 = @intCast(frequency);
    const seconds = ticks / hz;
    const remainder = ticks % hz;
    const fraction = @mulWithOverflow(remainder, 1000);
    if (fraction[1] != 0) return "unavailable";
    const fraction_product = fraction[0];
    const milliseconds = fraction_product / hz;
    if (seconds == 0) return std.fmt.bufPrint(out, "{d} ms", .{milliseconds}) catch "unavailable";
    return std.fmt.bufPrint(out, "{d}s {d}ms", .{ seconds, milliseconds }) catch "unavailable";
}

fn trackedLocationAvailable(reference: c.GhosttyTrackedGridRef) bool {
    if (reference == null or !c.ghostty_tracked_grid_ref_has_value(reference)) return false;
    var point: c.GhosttyPointCoordinate = undefined;
    return c.ghostty_tracked_grid_ref_point(reference, c.GHOSTTY_POINT_TAG_SCREEN, &point) == c.GHOSTTY_SUCCESS;
}

test "Phase 7 palette and protocol overlays keep keyboard input out of the terminal" {
    const allocator = std.testing.allocator;
    const cfg = schema.Config.initDefault();
    const sess = try Session.initWithId(allocator, 970, cfg, 32, 8, 9, 18, "synthetic", null);
    var tabs = manager.TabManager.init(allocator);
    defer tabs.deinit();
    _ = try tabs.registerInitialSession(sess);
    var renderer = try renderer_mod.Renderer.init(allocator);
    defer renderer.deinit();
    var app: App = .{ .allocator = allocator, .io = undefined, .cfg = cfg, .renderer = renderer, .tabs = tabs, .launch_info = undefined, .metrics = .{ .allocator = allocator } };
    defer app.metrics.deinit();

    app.openActionPalette();
    try std.testing.expectEqual(ModalKind.action_palette, app.modal_kind);
    const altgr: c.GhosttyMods = c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_ALT_SIDE;
    app.dispatchKeyDown(win32.VK_PACKET, 0, false, false, &.{0x00fc}, altgr);
    try std.testing.expect(std.unicode.utf8ValidateSlice(app.palette_query[0..app.palette_query_len]));
    try std.testing.expectEqualStrings("ü", app.palette_query[0..app.palette_query_len]);
    app.dispatchKeyDown(win32.VK_ESCAPE, 0, false, false, &.{}, 0);
    try std.testing.expectEqual(ModalKind.none, app.modal_kind);

    app.openActionPalette();
    app.appendPaletteUtf16(&.{ 'n', 'e', 'w', ' ', 't', 'a', 'b' });
    try std.testing.expect(app.paletteMatches(.new_tab));
    try std.testing.expect(app.paletteUnavailable(.copy) != null);
    var palette_ticks: [10]u64 = undefined;
    var palette_hz: i64 = 0;
    _ = win32.QueryPerformanceFrequency(&palette_hz);
    try std.testing.expect(palette_hz > 0);
    for (0..10) |trial| {
        var started: i64 = 0;
        var finished: i64 = 0;
        _ = win32.QueryPerformanceCounter(&started);
        for (0..1000) |_| std.mem.doNotOptimizeAway(app.paletteCount());
        _ = win32.QueryPerformanceCounter(&finished);
        palette_ticks[trial] = @intCast(@max(0, finished - started));
    }
    std.mem.sort(u64, &palette_ticks, {}, std.sort.asc(u64));
    const palette_us = @as(f64, @floatFromInt(palette_ticks[4] + palette_ticks[5])) * 500_000.0 / @as(f64, @floatFromInt(palette_hz));
    std.debug.print("FANO_PHASE7_PALETTE_FILTER mode={s} actions={d} sweeps_per_trial=1000 trials=10 median_us_per_sweep={d:.3} CPU-only\n", .{ @tagName(@import("builtin").mode), std.meta.tags(schema.actions.ActionId).len, palette_us / 1000.0 });
    app.dispatchKeyDown(win32.VK_ESCAPE, 0, false, false, &.{}, 0);

    app.toggleProtocolInspector();
    try std.testing.expectEqual(ModalKind.protocol_inspector, app.modal_kind);
    try std.testing.expectEqual(@as(usize, 0), app.collectProtocolView().len);
    sess.processVtBytes("\x1b[31m\x1b]52;c;secret\x07");
    const view = app.collectProtocolView();
    try std.testing.expectEqual(@as(usize, 2), view.len);
    try std.testing.expect(view.events[0].operation == .clipboard or view.events[1].operation == .clipboard);
    const protocol_report = try app.protocolReportAlloc();
    defer allocator.free(protocol_report);
    try std.testing.expect(std.mem.indexOf(u8, protocol_report, "metadata_only") != null);
    try std.testing.expect(std.mem.indexOf(u8, protocol_report, "secret") == null);
    app.dispatchKeyDown(win32.VK_ESCAPE, 0, false, false, &.{}, 0);
    try std.testing.expect(sess.protocol_inspector == null);
    sess.mutex.lock();
    schema.setSlice(&sess.tracked_cwd_buf, &sess.tracked_cwd_len, "C:\\Users\\private-name\\secret-project");
    sess.tracked_cwd_kind = .windows_local;
    sess.mutex.unlock();
    const report = try app.diagnosticReportAlloc(sess.id);
    defer allocator.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "privacy_mode\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "private-name") == null);
    try std.testing.expect(std.mem.indexOf(u8, report, "secret-project") == null);
}

test "application command actions use the active session and isolated clipboard sink" {
    const ClipboardCapture = struct {
        bytes: [512]u8 = undefined,
        len: usize = 0,
        called: bool = false,

        fn write(context: ?*anyopaque, text: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context orelse return false));
            if (text.len > self.bytes.len) return false;
            @memcpy(self.bytes[0..text.len], text);
            self.len = text.len;
            self.called = true;
            return true;
        }
    };
    const allocator = std.testing.allocator;
    var cfg = schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const first = try Session.initWithId(allocator, 950, cfg, 32, 8, 9, 18, "first", null);
    const second = try Session.initWithId(allocator, 951, cfg, 32, 8, 9, 18, "second", null);
    var tabs = manager.TabManager.init(allocator);
    defer tabs.deinit();
    _ = try tabs.registerInitialSession(first);
    _ = try tabs.addTabWithSession(&cfg, second);
    var renderer = try renderer_mod.Renderer.init(allocator);
    defer renderer.deinit();
    var app: App = .{
        .allocator = allocator,
        .io = undefined,
        .cfg = cfg,
        .renderer = renderer,
        .tabs = tabs,
        .launch_info = undefined,
        .metrics = undefined,
    };

    first.processVtBytes("\x1b]133;A\x07first$ \x1b]133;B\x07\x1b]133;C\x07first session output\r\n\x1b]133;D;0\x07");
    second.processVtBytes("\x1b]133;A\x07second$ \x1b]133;B\x07\x1b]133;C\x07line one\r\nline two\r\n\x1b]133;D;0\x07");

    app.handleAction(.select_command_output);
    try std.testing.expectEqual(second.id, app.sel_session_id);
    const selected_output = selection.activeSelectionText(second) orelse return error.MissingSelection;
    defer allocator.free(selected_output);
    try std.testing.expect(std.mem.indexOf(u8, selected_output, "line one") != null);
    try std.testing.expect(std.mem.indexOf(u8, selected_output, "line two") != null);
    try std.testing.expect(!selection.hasActiveSelection(first));

    var capture: ClipboardCapture = .{};
    const sink: selection.ClipboardSink = .{ .context = &capture, .write = &ClipboardCapture.write };
    try std.testing.expect(app.handleCommandAction(second, .copy_command_output, sink));
    try std.testing.expect(capture.called);
    try std.testing.expect(std.mem.indexOf(u8, capture.bytes[0..capture.len], "line one") != null);

    second.mutex.lock();
    const command_text = "Get-Process -Name 'x'";
    @memcpy(second.commands.?.records[0].text[0..command_text.len], command_text);
    second.commands.?.records[0].text_len = @intCast(command_text.len);
    second.mutex.unlock();
    capture = .{};
    try std.testing.expect(app.handleCommandAction(second, .copy_command_text, sink));
    try std.testing.expect(capture.called);
    try std.testing.expectEqualStrings("Get-Process -Name 'x'", capture.bytes[0..capture.len]);

    app.handleAction(.select_command_block);
    const selected_block = selection.activeSelectionText(second) orelse return error.MissingBlockSelection;
    defer allocator.free(selected_block);
    try std.testing.expect(std.mem.indexOf(u8, selected_block, "second$ ") != null);
    try std.testing.expect(std.mem.indexOf(u8, selected_block, "line two") != null);

    second.mutex.lock();
    inline for (.{ &second.commands.?.records[0].output_start, &second.commands.?.records[0].output_end }) |slot| {
        if (slot.*) |reference| c.ghostty_tracked_grid_ref_free(reference);
        slot.* = null;
    }
    second.mutex.unlock();
    const before = selection.activeSelectionText(second).?;
    defer allocator.free(before);
    app.handleAction(.select_command_output);
    const after = selection.activeSelectionText(second).?;
    defer allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
    capture = .{};
    try std.testing.expect(app.handleCommandAction(second, .copy_command_output, sink));
    try std.testing.expect(!capture.called);
    second.mutex.lock();
    second.commands.?.records[0].text_len = 0;
    second.mutex.unlock();
    try std.testing.expect(app.handleCommandAction(second, .copy_command_text, sink));
    try std.testing.expect(!capture.called);
}

test "command search scope clears stale results across focus and session closure" {
    const allocator = std.testing.allocator;
    var cfg = schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const first = try Session.initWithId(allocator, 952, cfg, 32, 8, 9, 18, "first", null);
    const second = try Session.initWithId(allocator, 953, cfg, 32, 8, 9, 18, "second", null);
    var tabs = manager.TabManager.init(allocator);
    // App owns the mutable manager copy; destroy that copy after focus and
    // close operations instead of freeing this original shallow copy.
    _ = try tabs.registerInitialSession(first);
    _ = try tabs.addTabWithSession(&cfg, second);
    var renderer = try renderer_mod.Renderer.init(allocator);
    defer renderer.deinit();
    var app: App = .{ .allocator = allocator, .io = undefined, .cfg = cfg, .renderer = renderer, .tabs = tabs, .launch_info = undefined, .metrics = .{ .allocator = allocator } };
    defer app.tabs.deinit();

    first.processVtBytes("\x1b]133;A\x07one$ \x1b]133;B\x07\x1b]133;C\x07needle first\r\n\x1b]133;D;0\x07");
    second.processVtBytes("\x1b]133;A\x07two$ \x1b]133;B\x07\x1b]133;C\x07needle second\r\n\x1b]133;D;0\x07");
    app.search_open = true;
    app.search_scope = .command;
    @memcpy(app.search_query_buf[0..6], "needle");
    app.search_query_len = 6;
    app.executeSearchAcrossScope(false);
    try std.testing.expectEqual(@as(usize, 1), second.getSearchSummary().total);
    try std.testing.expectEqual(@as(usize, 0), first.getSearchSummary().total);

    try std.testing.expect(app.tabs.selectTabIndex(0));
    app.recomputeSearchOnFocusChange();
    try std.testing.expectEqual(@as(usize, 1), first.getSearchSummary().total);
    try std.testing.expectEqual(@as(usize, 0), second.getSearchSummary().total);

    const old_command_id = first.commands.?.records[0].id;
    first.processVtBytes("\x1bc");
    try std.testing.expectEqual(@as(usize, 0), first.getSearchSummary().total);
    first.processVtBytes("\x1b]133;A\x07fresh$ \x1b]133;B\x07\x1b]133;C\x07needle after reset\r\n\x1b]133;D;0\x07");
    try std.testing.expect(first.commands.?.records[0].id > old_command_id);
    try std.testing.expectEqual(@as(usize, 0), first.getSearchSummary().total);
    app.recomputeSearchOnFocusChange();
    try std.testing.expectEqual(@as(usize, 1), first.getSearchSummary().total);

    const first_session_id = first.id;
    const first_tab_id = app.tabs.tabs.items[0].id;
    _ = app.tabs.closeTab(first_tab_id);
    try std.testing.expect(app.tabs.findSessionById(first_session_id) == null);
    app.recomputeSearchOnFocusChange();
    try std.testing.expectEqual(@as(usize, 1), second.getSearchSummary().total);
    app.closeSearchOverlay();
    try std.testing.expectEqual(@as(usize, 0), second.getSearchSummary().total);
}

test "command history overlay filters and dispatches actions to the selected retained record" {
    const Capture = struct {
        bytes: [512]u8 = undefined,
        len: usize = 0,
        fn write(context: ?*anyopaque, text: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context orelse return false));
            if (text.len > self.bytes.len) return false;
            @memcpy(self.bytes[0..text.len], text);
            self.len = text.len;
            return true;
        }
    };
    const allocator = std.testing.allocator;
    var cfg = schema.Config.initDefault();
    cfg.shell_integration_enabled = true;
    const first = try Session.initWithId(allocator, 960, cfg, 32, 8, 9, 18, "first", null);
    const second = try Session.initWithId(allocator, 961, cfg, 32, 8, 9, 18, "second", null);
    var tabs = manager.TabManager.init(allocator);
    defer tabs.deinit();
    _ = try tabs.registerInitialSession(first);
    _ = try tabs.addTabWithSession(&cfg, second);
    var renderer = try renderer_mod.Renderer.init(allocator);
    defer renderer.deinit();
    var app: App = .{ .allocator = allocator, .io = undefined, .cfg = cfg, .renderer = renderer, .tabs = tabs, .launch_info = undefined, .metrics = .{ .allocator = allocator } };

    const overlay_mods = c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SHIFT;
    app.openCommandHistory();
    try std.testing.expectEqual(ModalKind.command_history, app.modal_kind);
    try std.testing.expectEqual(second.id, app.history_session_id);
    var row_buf: [16]renderer_mod.ModalItemDraw = undefined;
    var text_buf: [16][128]u8 = undefined;
    var badge_buf: [16][48]u8 = undefined;
    var title: [96]u8 = undefined;
    var subtitle: [160]u8 = undefined;
    var footer: [128]u8 = undefined;
    const empty = app.buildModalOverlayParams(&row_buf, &text_buf, &badge_buf, &title, &subtitle, &footer).?;
    try std.testing.expectEqual(@as(usize, 0), empty.items.len);
    var disabled_cfg = cfg;
    disabled_cfg.shell_integration_enabled = false;
    second.applyRuntimeConfig(disabled_cfg);
    const disabled = app.buildModalOverlayParams(&row_buf, &text_buf, &badge_buf, &title, &subtitle, &footer).?;
    try std.testing.expectEqualStrings("Shell integration is disabled", disabled.subtitle_utf8);
    try std.testing.expectEqual(@as(usize, 6), disabled.items.len);
    try std.testing.expect(std.mem.indexOf(u8, disabled.items[4].text_utf8, "command_text = true") != null);
    second.applyRuntimeConfig(cfg);
    app.closeModalOverlay();

    second.processVtBytes("\x1b]133;A\x07p$ \x1b]133;B\x07\x1b]133;C\x07first unique output 東京  \r\nsecond line\r\n\x1b]133;D;0\x07");
    second.processVtBytes("\x1b]133;A\x07p$ \x1b]133;B\x07\x1b]133;C\x07second unique output\r\nchanged line\r\n\x1b]133;D;7\x07");
    second.mutex.lock();
    const first_id = second.commands.?.records[0].id;
    const second_id = second.commands.?.records[1].id;
    @memcpy(second.commands.?.records[0].text[0..13], "build first 1");
    second.commands.?.records[0].text_len = 13;
    @memcpy(second.commands.?.records[1].text[0..14], "build second 2");
    second.commands.?.records[1].text_len = 14;
    second.mutex.unlock();

    const export_path = "fano_app_command_export_test.txt";
    const block_path = "fano_app_block_export_test.txt";
    const export_path_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, export_path);
    defer allocator.free(export_path_w);
    const block_path_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, block_path);
    defer allocator.free(block_path_w);
    defer _ = win32.DeleteFileW(export_path_w);
    defer _ = win32.DeleteFileW(block_path_w);
    _ = win32.DeleteFileW(export_path_w);
    _ = win32.DeleteFileW(block_path_w);
    app.history_session_id = second.id;
    try std.testing.expectEqual(App.ExportOutcome.canceled, app.exportCommandToPath(second.id, first_id, .output, null, null));
    try std.testing.expectEqual(App.ExportOutcome.written, app.exportCommandToPath(second.id, first_id, .output, export_path, false));
    try std.testing.expectEqual(App.ExportOutcome.overwrite_declined, app.exportCommandToPath(second.id, first_id, .output, export_path, false));
    try std.testing.expectEqual(App.ExportOutcome.written, app.exportCommandToPath(second.id, first_id, .output, export_path, true));
    try std.testing.expectEqual(App.ExportOutcome.written, app.exportCommandToPath(second.id, first_id, .block, block_path, false));
    try std.testing.expectEqual(App.ExportOutcome.unavailable, app.exportCommandToPath(first.id, first_id, .output, export_path, false));
    try std.testing.expectEqual(App.ExportOutcome.unavailable, app.exportCommandToPath(second.id, 999999, .output, export_path, false));
    var output_snapshot = selection.commandTextSnapshotById(second, first_id, .output, output_export.MaxBytes);
    defer output_snapshot.deinit(second.allocator);
    try std.testing.expectEqual(selection.CommandTextStatus.complete, output_snapshot.status);
    try std.testing.expect(std.mem.indexOf(u8, output_snapshot.bytes.?, "東京") != null);
    try std.testing.expect(std.mem.indexOf(u8, output_snapshot.bytes.?, "second line") != null);
    var prep_frequency: i64 = 0;
    var prep_begin: i64 = 0;
    var prep_end: i64 = 0;
    if (win32.QueryPerformanceFrequency(&prep_frequency) != 0 and prep_frequency > 0 and win32.QueryPerformanceCounter(&prep_begin) != 0) {
        for (0..20) |_| {
            var snapshot = selection.commandTextSnapshotById(second, first_id, .output, output_export.MaxBytes);
            snapshot.deinit(second.allocator);
        }
        _ = win32.QueryPerformanceCounter(&prep_end);
        const extract_us = (@as(f64, @floatFromInt(prep_end - prep_begin)) * 1_000_000.0) / @as(f64, @floatFromInt(prep_frequency)) / 20.0;
        std.debug.print("FANO_COMMAND_EXPORT_PREP bytes={d} iterations=20 us_per_snapshot={d} CPU-formatter-only; excludes dialog and file I/O\n", .{ output_snapshot.bytes.?.len, extract_us });
    }

    app.openCommandHistory();
    app.history_selected_id = first_id;
    app.dispatchKeyDown('A', 0, false, false, &.{}, overlay_mods);
    app.history_selected_id = second_id;
    app.dispatchKeyDown('D', 0, false, false, &.{}, overlay_mods);
    if (win32.QueryPerformanceFrequency(&prep_frequency) != 0 and prep_frequency > 0 and win32.QueryPerformanceCounter(&prep_begin) != 0) {
        for (0..10) |_| app.compareHistorySelection();
        _ = win32.QueryPerformanceCounter(&prep_end);
        const compare_us = (@as(f64, @floatFromInt(prep_end - prep_begin)) * 1_000_000.0) / @as(f64, @floatFromInt(prep_frequency)) / 10.0;
        std.debug.print("FANO_COMMAND_COMPARE_PREP iterations=10 left_id={d} right_id={d} us_per_compare={d} CPU-snapshot+diff; excludes drawing\n", .{ first_id, second_id, compare_us });
    }
    try std.testing.expect(app.history_comparison_open);
    const comparison = app.buildModalOverlayParams(&row_buf, &text_buf, &badge_buf, &title, &subtitle, &footer).?;
    try std.testing.expect(std.mem.indexOf(u8, comparison.title_utf8, "Comparison") != null);
    var saw_removed = false;
    var saw_added = false;
    for (comparison.items) |item| {
        saw_removed = saw_removed or std.mem.eql(u8, item.badge_utf8, "removed");
        saw_added = saw_added or std.mem.eql(u8, item.badge_utf8, "added");
    }
    try std.testing.expect(saw_removed and saw_added);
    if (win32.QueryPerformanceFrequency(&prep_frequency) != 0 and prep_frequency > 0 and win32.QueryPerformanceCounter(&prep_begin) != 0) {
        for (0..200) |_| _ = app.buildModalOverlayParams(&row_buf, &text_buf, &badge_buf, &title, &subtitle, &footer);
        _ = win32.QueryPerformanceCounter(&prep_end);
        const frame_us = (@as(f64, @floatFromInt(prep_end - prep_begin)) * 1_000_000.0) / @as(f64, @floatFromInt(prep_frequency)) / 200.0;
        std.debug.print("FANO_COMPARISON_VIEW_PREP rows={d} frames=200 us_per_frame={d} CPU-only; excludes rendering/presentation\n", .{ comparison.items.len, frame_us });
    }
    app.dispatchKeyDown(win32.VK_ESCAPE, 0, false, false, &.{}, 0);
    try std.testing.expect(!app.history_comparison_open);

    try std.testing.expect(app.handleCommandAction(second, .bookmark_current_view, null));
    try std.testing.expectEqual(@as(usize, 1), second.bookmarkCount());
    try std.testing.expect(app.handleCommandAction(second, .bookmark_current_command, null));
    try std.testing.expectEqual(@as(usize, 2), second.bookmarkCount());
    const bookmark_cursor = second.bookmarks.cursor;
    try std.testing.expect(app.handleCommandAction(second, .bookmark_previous, null));
    try std.testing.expect(second.bookmarks.cursor != bookmark_cursor);
    try std.testing.expect(app.handleCommandAction(second, .remove_bookmark, null));
    try std.testing.expectEqual(@as(usize, 1), second.bookmarkCount());

    app.history_selected_id = first_id;
    var capture: Capture = .{};
    const sink: selection.ClipboardSink = .{ .context = &capture, .write = &Capture.write };
    try std.testing.expect(app.activateHistorySelection(.copy_output, sink));
    try std.testing.expect(std.mem.indexOf(u8, capture.bytes[0..capture.len], "first unique output") != null);
    try std.testing.expect(std.mem.indexOf(u8, capture.bytes[0..capture.len], "second unique output") == null);

    app.dispatchKeyDown('J', 0, false, false, &.{}, overlay_mods);
    const bookmark_list = app.buildModalOverlayParams(&row_buf, &text_buf, &badge_buf, &title, &subtitle, &footer).?;
    try std.testing.expectEqual(@as(usize, 1), bookmark_list.items.len);
    try std.testing.expect(bookmark_list.items[0].badge_utf8.len > 0);
    app.dispatchKeyDown('N', 0, false, false, &.{}, overlay_mods);
    const label_utf16 = [_]u16{ 'b', 'u', 'i', 'l', 'd', ' ', 0x6771, 0x4eac };
    app.dispatchKeyDown(win32.VK_PACKET, 0, false, false, &label_utf16, 0);
    const editing = app.buildModalOverlayParams(&row_buf, &text_buf, &badge_buf, &title, &subtitle, &footer).?;
    try std.testing.expect(std.mem.indexOf(u8, editing.subtitle_utf8, "build 東京") != null);
    app.dispatchKeyDown(win32.VK_RETURN, 0, false, false, &.{}, 0);
    try std.testing.expectEqualStrings("build 東京", second.bookmarks.items[0].label[0..second.bookmarks.items[0].label_len]);
    app.dispatchKeyDown('N', 0, false, false, &.{}, overlay_mods);
    const canceled_label = [_]u16{ 'd', 'i', 's', 'c', 'a', 'r', 'd' };
    app.dispatchKeyDown(win32.VK_PACKET, 0, false, false, &canceled_label, 0);
    app.dispatchKeyDown(win32.VK_ESCAPE, 0, false, false, &.{}, 0);
    try std.testing.expectEqualStrings("build 東京", second.bookmarks.items[0].label[0..second.bookmarks.items[0].label_len]);
    app.dispatchKeyDown(win32.VK_RETURN, 0, false, false, &.{}, 0);
    try std.testing.expectEqual(ModalKind.none, app.modal_kind);
    app.openCommandHistory();

    const filter_units = [_]u16{ 'b', 'u', 'i', 'l', 'd', ' ', 's', 'e', 'c', 'o', 'n', 'd' };
    app.dispatchKeyDown(win32.VK_PACKET, 0, false, false, &filter_units, 0);
    try std.testing.expectEqual(@as(?u64, second_id), app.history_selected_id);
    const filtered = app.buildModalOverlayParams(&row_buf, &text_buf, &badge_buf, &title, &subtitle, &footer).?;
    try std.testing.expectEqual(@as(usize, 1), filtered.items.len);
    try std.testing.expect(filtered.items[0].selected);
    app.dispatchKeyDown('I', 0, false, false, &.{}, overlay_mods);
    const detail = app.buildModalOverlayParams(&row_buf, &text_buf, &badge_buf, &title, &subtitle, &footer).?;
    try std.testing.expectEqual(@as(usize, 7), detail.items.len);
    try std.testing.expect(std.mem.indexOf(u8, detail.items[3].text_utf8, "Reported status") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.items[3].text_utf8, "PowerShell uses 0/1") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.items[1].text_utf8, "not captured") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.items[2].text_utf8, "complete") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.items[3].text_utf8, "7") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.items[5].text_utf8, "available") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.items[6].text_utf8, "available") != null);
    app.dispatchKeyDown('P', 0, false, false, &.{}, overlay_mods);
    const expanded_detail = app.buildModalOverlayParams(&row_buf, &text_buf, &badge_buf, &title, &subtitle, &footer).?;
    var saw_preview = false;
    var saw_preview_line = false;
    for (expanded_detail.items) |item| {
        saw_preview = saw_preview or std.mem.indexOf(u8, item.text_utf8, "Output (expanded)") != null;
        saw_preview_line = saw_preview_line or std.mem.indexOf(u8, item.text_utf8, "changed line") != null;
    }
    try std.testing.expect(saw_preview and saw_preview_line);
    if (win32.QueryPerformanceFrequency(&prep_frequency) != 0 and prep_frequency > 0 and win32.QueryPerformanceCounter(&prep_begin) != 0) {
        for (0..200) |_| _ = app.buildModalOverlayParams(&row_buf, &text_buf, &badge_buf, &title, &subtitle, &footer);
        _ = win32.QueryPerformanceCounter(&prep_end);
        const frame_us = (@as(f64, @floatFromInt(prep_end - prep_begin)) * 1_000_000.0) / @as(f64, @floatFromInt(prep_frequency)) / 200.0;
        std.debug.print("FANO_COLLAPSIBLE_INSPECTION_PREP output_bytes={d} frames=200 us_per_frame={d} CPU-only; excludes rendering/presentation\n", .{ if (app.history_inspection_output) |bytes| bytes.len else 0, frame_us });
    }
    app.dispatchKeyDown('P', 0, false, false, &.{}, overlay_mods);
    app.history_inspecting = false;
    app.dispatchKeyDown(win32.VK_BACK, 0, false, false, &.{}, c.GHOSTTY_MODS_CTRL);
    app.dispatchKeyDown(win32.VK_DOWN, 0, false, false, &.{}, 0);
    app.dispatchKeyDown(win32.VK_UP, 0, false, false, &.{}, 0);
    try std.testing.expectEqual(@as(?u64, first_id), app.history_selected_id);
    app.history_selected_id = 999999;
    try std.testing.expect(!app.activateHistorySelection(.copy_text, sink));
    app.history_session_id = 123456;
    try std.testing.expect(!app.activateHistorySelection(.jump, sink));
    second.mutex.lock();
    second.commands.?.reset();
    for (0..@import("terminal/commands.zig").Capacity) |index| {
        var record: @import("terminal/commands.zig").Record = .{ .id = @intCast(index + 1), .session_id = second.id, .state = .complete, .has_exit_status = true, .exit_status = 0 };
        const command = std.fmt.bufPrint(&record.text, "build task {d}", .{index}) catch unreachable;
        record.text_len = @intCast(command.len);
        second.commands.?.records[index] = record;
    }
    second.commands.?.len = @import("terminal/commands.zig").Capacity;
    second.mutex.unlock();
    app.history_session_id = second.id;
    app.history_selected_id = 9;
    app.history_filter_len = 0;
    const full_history = app.buildModalOverlayParams(&row_buf, &text_buf, &badge_buf, &title, &subtitle, &footer).?;
    try std.testing.expect(full_history.items.len == row_buf.len);
    try std.testing.expect(std.mem.indexOf(u8, full_history.subtitle_utf8, "128 retained") != null);
    const prep_frames = 200;
    var frequency: i64 = 0;
    var history_prep_start: i64 = 0;
    var history_prep_end: i64 = 0;
    if (win32.QueryPerformanceFrequency(&frequency) != 0 and frequency > 0 and win32.QueryPerformanceCounter(&history_prep_start) != 0) {
        for (0..prep_frames) |_| _ = app.buildModalOverlayParams(&row_buf, &text_buf, &badge_buf, &title, &subtitle, &footer);
        _ = win32.QueryPerformanceCounter(&history_prep_end);
        const us_per_frame = (@as(f64, @floatFromInt(history_prep_end - history_prep_start)) * 1_000_000.0) / @as(f64, @floatFromInt(frequency)) / prep_frames;
        std.debug.print("FANO_HISTORY_LIST_PREP records=128 frames={d} us_per_frame={d} CPU-preparation-only\n", .{ prep_frames, us_per_frame });
    }
    app.history_inspecting = true;
    if (win32.QueryPerformanceFrequency(&frequency) != 0 and frequency > 0 and win32.QueryPerformanceCounter(&history_prep_start) != 0) {
        for (0..prep_frames) |_| _ = app.buildModalOverlayParams(&row_buf, &text_buf, &badge_buf, &title, &subtitle, &footer);
        _ = win32.QueryPerformanceCounter(&history_prep_end);
        const us_per_frame = (@as(f64, @floatFromInt(history_prep_end - history_prep_start)) * 1_000_000.0) / @as(f64, @floatFromInt(frequency)) / prep_frames;
        std.debug.print("FANO_HISTORY_INSPECTION_PREP frames={d} us_per_frame={d} CPU-preparation-only\n", .{ prep_frames, us_per_frame });
    }
    app.history_inspecting = false;
    app.dispatchKeyDown(win32.VK_ESCAPE, 0, false, false, &.{}, 0);
    try std.testing.expectEqual(ModalKind.none, app.modal_kind);
}

test "search scope allocation failure is reported as incomplete" {
    const allocator = std.testing.allocator;
    const cfg = schema.Config.initDefault();
    const sess = try Session.initWithId(allocator, 1960, cfg, 40, 8, 9, 18, "cmd", null);
    var tabs = manager.TabManager.init(allocator);
    defer tabs.deinit();
    _ = try tabs.registerInitialSession(sess);
    var renderer = try renderer_mod.Renderer.init(allocator);
    defer renderer.deinit();
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var app: App = .{ .allocator = failing.allocator(), .io = std.testing.io, .cfg = cfg, .renderer = renderer, .tabs = tabs, .launch_info = undefined, .metrics = .{ .allocator = allocator } };
    var targets: std.ArrayList(App.SearchTarget) = .empty;
    defer targets.deinit(failing.allocator());
    for ([_]schema.search_engine.SearchScope{ .pane, .tab, .window, .command }) |scope| {
        app.search_scope = scope;
        app.collectScopeTargets(&targets);
        app.updateSearchAggregateSummary(targets.items);
        try std.testing.expect(app.search_results_truncated);
    }
    @memset(&app.search_query_buf, 'a');
    app.search_query_len = app.search_query_buf.len - 1;
    app.appendSearchQueryUtf8("東京");
    try std.testing.expectEqual(app.search_query_buf.len - 1, app.search_query_len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(app.search_query_buf[0..app.search_query_len]));
}

pub const ChooserTarget = enum {
    new_tab,
    split_v,
    split_h,
    new_window,
    equivalent_dir,

    pub fn label(self: ChooserTarget) []const u8 {
        return switch (self) {
            .new_tab => "New Tab",
            .split_v => "Vertical Split",
            .split_h => "Horizontal Split",
            .new_window => "New Window",
            .equivalent_dir => "Open Equivalent Directory",
        };
    }

    pub fn next(self: ChooserTarget) ChooserTarget {
        return switch (self) {
            .new_tab => .split_v,
            .split_v => .split_h,
            .split_h => .new_window,
            .new_window => .equivalent_dir,
            .equivalent_dir => .new_tab,
        };
    }
};

pub const SelectionMode = enum {
    char,
    word,
    line,
};

const ScriptReqKind = enum {
    none,
    exec_action,
    new_tab_profile,
    split_h_profile,
    split_v_profile,
    rename_tab,
    rename_session,
    snapshot,
    snapshot_layout,
    snapshot_resources,
    protocol_collection,
    drag_splitter,
    click_tab,
    click_pane,
    poll_text,
    send_hotkey,
    search_open,
    search_type,
    search_clear,
    search_next,
    search_prev,
    search_close,
    snapshot_search,
    open_profile_chooser,
    inspect_env,
    modal_close,
    modal_select,
    switch_profile_cwd,
    simulate_drop,
    copy_dir,
    copy_path_wsl,
    copy_path_windows,
    copy_path_posix,
    open_hyperlink,
    open_explorer_check,
    snapshot_interop,
    capture_frame,
    test_image_rollback,
    test_kitty_batch,
    test_kitty_release,
    test_kitty_flood,
    test_recovery,
    snapshot_modal,
    snapshot_capture,
    paste_file,
    ui_text,
    workspace_manager_at,
};

const ScriptRequest = struct {
    active: bool = false,
    kind: ScriptReqKind = .none,
    arg_buf: [512]u8 = undefined,
    arg_len: usize = 0,
    dx: i32 = 0,
    dy: i32 = 0,
    index: usize = 0,
    result: bool = false,
};

pub const App = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: schema.Config,
    base_focus_mode: bool = false,
    renderer: renderer_mod.Renderer,
    tabs: manager.TabManager,
    launch_info: profiles.ResolvedLaunch,
    initial_launch_session_id: u64 = 0,
    metrics: metrics_mod.Metrics,

    hwnd: win32.HWND = null,
    dpi: u32 = 96,
    client_w: u32 = 1080,
    client_h: u32 = 660,
    is_active: bool = true,
    is_minimized: bool = false,
    is_occluded: bool = false,
    in_size_move: bool = false,
    pending_resize: bool = false,
    last_resize_qpc: i64 = 0,
    needs_render: bool = true,
    runtime_tab_bar_hidden: bool = false,
    is_fullscreen: bool = false,
    saved_placement: win32.WINDOWPLACEMENT = .{},
    saved_style: isize = 0,

    hovered_btn: renderer_mod.WindowBtn = .none,
    pressed_btn: renderer_mod.WindowBtn = .none,
    hovered_tab_id: u64 = 0,
    hovered_close_tab_id: u64 = 0,
    dragging_tab_id: u64 = 0,
    dragging_tab_moved: bool = false,
    tab_drag_start_x: i32 = 0,
    hovered_split_id: ?u64 = null,
    dragging_split_id: ?u64 = null,
    last_split_resize_qpc: i64 = 0,
    last_tab_strip_rect: ?layout.RectI = null,

    renaming_tab: bool = false,
    rename_buf: [128]u8 = undefined,
    rename_len: usize = 0,

    // Phase 4B: Search bar state
    search_open: bool = false,
    search_focused: bool = false,
    // A key handled by Fano must not send an unmatched release to the PTY.
    suppressed_keyups: [256]bool = @splat(false),
    search_query_buf: [256]u8 = undefined,
    search_query_len: usize = 0,
    search_case_sensitive: bool = false,
    search_regex: bool = false,
    search_scope: schema.search_engine.SearchScope = .pane,
    search_total_matches: usize = 0,
    search_results_truncated: bool = false,
    search_targets_incomplete: bool = false,
    search_current_one_based: usize = 0,
    search_has_error: bool = false,
    search_error_buf: [96]u8 = undefined,
    search_error_len: usize = 0,
    search_last_refresh_qpc: i64 = 0,

    // Phase 4B: Environment interop & desktop integration state
    discovered_catalog: env_discovery.DiscoveredCatalog = .{},
    catalog_loaded: bool = false,
    modal_kind: ModalKind = .none,
    protocol_session_id: u64 = 0,
    protocol_all_sessions: bool = false,
    protocol_family: ?protocol_mod.Family = null,
    protocol_direction: ?protocol_mod.Direction = null,
    protocol_outcome: ?protocol_mod.Outcome = null,
    protocol_selected: usize = 0,
    palette_target_session_id: u64 = 0,
    palette_query: [128]u8 = @splat(0),
    palette_query_len: usize = 0,
    palette_selected: usize = 0,
    env_page: u8 = 0,
    env_session_id: u64 = 0,
    native_modal_active: bool = false,
    paste_review: ?paste_mod.Buffer = null,
    paste_mouse_buttons: u8 = 0,
    paste_submit_key_down: bool = false,
    chooser_target: ChooserTarget = .new_tab,
    chooser_selected: usize = 0,
    history_session_id: u64 = 0,
    history_selected_id: ?u64 = null,
    history_filter_buf: [128]u8 = @splat(0),
    history_filter_len: usize = 0,
    history_first_row: usize = 0,
    history_inspecting: bool = false,
    history_show_bookmarks: bool = false,
    history_bookmark_selected_id: ?u64 = null,
    history_bookmark_label_editing: bool = false,
    history_bookmark_label_buf: [@import("terminal/bookmarks.zig").LabelCapacity]u8 = @splat(0),
    history_bookmark_label_len: usize = 0,
    history_compare_anchor_id: ?u64 = null,
    history_comparison_open: bool = false,
    history_comparison_session_id: u64 = 0,
    history_comparison_left_id: u64 = 0,
    history_comparison_right_id: u64 = 0,
    history_comparison_left_text: ?[]u8 = null,
    history_comparison_right_text: ?[]u8 = null,
    history_comparison_lines: ?[]command_diff.Line = null,
    history_comparison_first_line: usize = 0,
    history_inspection_output_expanded: bool = false,
    history_inspection_output_status: selection.CommandTextStatus = .unavailable,
    history_inspection_output_session_id: u64 = 0,
    history_inspection_output_command_id: u64 = 0,
    history_inspection_output_first_line: usize = 0,
    history_inspection_output: ?[]u8 = null,
    status_banner_buf: [192]u8 = undefined,
    status_banner_len: usize = 0,
    status_banner_until_qpc: i64 = 0,
    last_drop_summary_buf: [256]u8 = undefined,
    last_drop_summary_len: usize = 0,
    last_action_status_buf: [192]u8 = undefined,
    last_action_status_len: usize = 0,

    selecting: bool = false,
    sel_pane_id: u64 = 0,
    sel_session_id: u64 = 0,
    drag_moved: bool = false,
    sel_mode: SelectionMode = .char,
    sel_anchor_col: u16 = 0,
    sel_anchor_row: u16 = 0,
    sel_anchor: ?selection.AnchorPoint = null,
    last_drag_col: u16 = 0,
    last_drag_row: u16 = 0,
    click_count: u8 = 0,
    last_click_tick: u32 = 0,
    last_click_col: u16 = 0,
    last_click_row: u16 = 0,

    pending_high_surrogate: ?u16 = null,
    ime_comp_utf16: [256]u16 = undefined,
    ime_comp_len: usize = 0,
    ime_cursor_pos: u32 = 0,
    last_input_qpc: i64 = 0,
    pending_tab_switch_qpc: i64 = 0,
    record_all_samples: bool = false,
    last_cols_snap: u16 = 100,
    last_rows_snap: u16 = 30,

    exit_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    script_failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    pending_device_loss: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    recovery_pending: bool = false,
    recovery_delay_ms: u32 = 100,
    recovery_attempts: u32 = 0,
    recovery_completed_ms: u64 = 0,
    recovery_test_stage: u32 = 0,
    recovery_test_failures: u32 = 0,
    recovery_test_started: u64 = 0,
    recovery_test_base: u32 = 0,
    recovery_test_hash: u64 = 0,
    recovery_loop_turns: u64 = 0,
    recovery_test_loop_base: u64 = 0,
    recovery_test_expected_attempts: u32 = 4,
    recovery_test_min_ms: u64 = 600,
    recovery_test_cpu_bytes: usize = 0,
    recovery_test_frames: u64 = 0,
    script_req: ScriptRequest = .{},
    script_mutex: win32.WinMutex = .{},
    script_cond: win32.WinCondition = .{},
    script_thread: ?std.Thread = null,
    test_script_path: ?[]const u8 = null,
    hide_window_for_testing: bool = false,
    native_failure_for_testing: enum { none, before_window, after_window } = .none,
    workspace_test_failure: ?[]const u8 = null,
    workspace_test_failure_window: ?u8 = null,
    confirm_workspace_mutations_for_testing: bool = false,
    workspace_child_path: ?[]u8 = null,
    workspace_child_indices: [workspace_mod.MaxWindows]u8 = @splat(0),
    workspace_child_count: u8 = 0,
    workspace_startup_name: ?[]const u8 = null,
    workspace_startups: [4]?workspace_startup.Ticket = @splat(null),
    workspace_startup_ready: usize = 0,
    workspace_startup_failed: usize = 0,
    workspace_startup_unknown: usize = 0,
    workspace_window_index: u8 = 0,
    workspace_context_name: ?[]u8 = null,
    workspace_manager_root: ?[]u8 = null,
    workspace_manager_entries: ?[]workspace_store_mod.Entry = null,
    workspace_filter_buf: [128]u8 = @splat(0),
    workspace_filter_len: usize = 0,
    workspace_selected_name: [workspace_mod.MaxNameBytes]u8 = @splat(0),
    workspace_selected_name_len: usize = 0,
    workspace_first_row: usize = 0,
    workspace_edit_mode: WorkspaceEditMode = .none,
    workspace_edit_buf: [workspace_mod.MaxNameBytes]u8 = @splat(0),
    workspace_edit_len: usize = 0,
    workspace_edit_source: [workspace_mod.MaxNameBytes]u8 = @splat(0),
    workspace_edit_source_len: usize = 0,
    workspace_edit_fingerprint: ?workspace_store_mod.Fingerprint = null,
    workspace_confirm_context: ?*anyopaque = null,
    workspace_confirm_handler: ?*const fn (?*anyopaque, []const u8) bool = null,
    workspace_spawn_context: ?*anyopaque = null,
    workspace_spawn_handler: ?*const fn (?*anyopaque, []const u8, ?u8) bool = null,
    config_path_buf: [512]u8 = undefined,
    config_path_len: usize = 0,
    has_explicit_cfg: bool = false,
    skip_user_config: bool = false,
    activity_timer_armed: bool = false,
    reload_success_count: u32 = 0,
    reload_error_count: u32 = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        cfg: schema.Config,
        launch_info: profiles.ResolvedLaunch,
        test_script_path: ?[]const u8,
        cfg_path: []const u8,
        has_explicit_cfg: bool,
        skip_user_config: bool,
        t_entry_qpc: i64,
    ) !*App {
        const self = try allocator.create(App);
        errdefer allocator.destroy(self);
        if (comptime @import("graphics/store.zig").available)
            @import("graphics/store.zig").configure(cfg);

        var rend = try renderer_mod.Renderer.init(allocator);
        errdefer rend.deinit();

        var tm = manager.TabManager.init(allocator);
        errdefer tm.deinit();

        const sid = tm.allocSessionId();
        const sess = try Session.initWithId(
            allocator,
            sid,
            cfg,
            100,
            30,
            9,
            18,
            launch_info.profile_name,
            launch_info.cwd_utf8,
        );
        var sess_owned = true;
        errdefer if (sess_owned) sess.deinit();
        _ = try tm.registerInitialSession(sess);
        sess_owned = false;

        self.* = .{
            .allocator = allocator,
            .io = io,
            .cfg = cfg,
            .base_focus_mode = cfg.focus_mode,
            .search_case_sensitive = cfg.search_case_sensitive,
            .search_regex = cfg.search_regex,
            .search_scope = cfg.search_scope,
            .renderer = rend,
            .tabs = tm,
            .launch_info = launch_info,
            .initial_launch_session_id = sid,
            .metrics = metrics_mod.Metrics.init(allocator, t_entry_qpc),
            .test_script_path = test_script_path,
            .has_explicit_cfg = has_explicit_cfg,
            .skip_user_config = skip_user_config,
        };
        schema.setSlice(&self.config_path_buf, &self.config_path_len, cfg_path);
        return self;
    }

    pub fn deinit(self: *App) void {
        self.clearPasteReview();
        self.exit_requested.store(true, .release);
        for (&self.workspace_startups) |*slot| if (slot.*) |*ticket| ticket.deinit();
        if (self.hwnd != null) _ = win32.KillTimer(self.hwnd, RECOVERY_TIMER_ID);
        if (self.hwnd != null) _ = win32.KillTimer(self.hwnd, CAPTURE_TIMER_ID);
        self.recovery_pending = false;

        {
            self.script_mutex.lock();
            self.script_req.active = false;
            self.script_cond.broadcast();
            self.script_mutex.unlock();
        }
        if (self.script_thread) |t| {
            t.join();
            self.script_thread = null;
        }

        if (self.hwnd != null) {
            _ = win32.DestroyWindow(self.hwnd);
            self.hwnd = null;
        }
        self.tabs.deinit();
        if (self.workspace_child_path) |path| self.allocator.free(path);
        if (self.workspace_context_name) |name| self.allocator.free(name);
        self.clearWorkspaceManagerState();
        self.renderer.deinit();
        self.metrics.deinit();
        self.launch_info.deinit();
        self.allocator.destroy(self);
    }

    /// Queue sibling processes for the other described workspace windows.
    /// Each process restores one independent native window from the same file.
    pub fn configureWorkspaceChildren(self: *App, path: []const u8, current_window: u8, total_windows: u8) !void {
        if (total_windows > workspace_mod.MaxWindows or current_window >= total_windows) return error.InvalidWorkspace;
        self.workspace_child_path = try self.allocator.dupe(u8, path);
        for (0..total_windows) |i| {
            if (i == current_window) continue;
            self.workspace_child_indices[self.workspace_child_count] = @intCast(i);
            self.workspace_child_count += 1;
        }
    }

    pub fn configureWorkspaceContext(self: *App, argument: []const u8, current_window: u8, total_windows: u8, named_name: ?[]const u8, spawn_siblings: bool) !void {
        if (total_windows == 0 or current_window >= total_windows) return error.InvalidWorkspace;
        self.workspace_window_index = current_window;
        if (named_name) |name| self.workspace_context_name = try self.allocator.dupe(u8, name);
        if (spawn_siblings and total_windows > 1) try self.configureWorkspaceChildren(argument, current_window, total_windows);
    }

    /// Install a parsed workspace into a newly initialized App. Existing live
    /// application sessions are never replaced by this operation.
    pub fn installStartupWorkspace(self: *App, ws: *const workspace_mod.Workspace) !void {
        try ws.validate();
        if (ws.window_count != 1) return error.MultipleWorkspaceWindowsUnsupported;
        if (self.tabs.tabs.items.len != 1 or self.tabs.sessions.items.len != 1) return error.WorkspaceRequiresFreshApp;
        if (ws.tab_count > self.cfg.max_tabs or ws.pane_count > self.cfg.max_sessions) return error.WorkspaceExceedsSessionLimits;
        for (ws.tabs[0..ws.tab_count], 0..) |_, tab_index| {
            var pane_count: usize = 0;
            for (ws.panes[0..ws.pane_count]) |saved_pane| {
                if (saved_pane.tab_index == tab_index) pane_count += 1;
            }
            if (pane_count > self.cfg.max_panes_per_tab) return error.WorkspaceExceedsPaneLimit;
        }
        const initial_session = self.tabs.sessions.items[0];
        const initial_tab = self.tabs.tabs.items[0];
        const initial_pane = try ws.firstPaneForTab(0);
        const initial_profile_pane = ws.panes[initial_pane];
        if (self.cfg.shell_override_len == 0 and !std.mem.eql(u8, initial_session.profileName(), initial_profile_pane.profileSlice())) {
            return error.InitialProfileMismatch;
        }
        var initial_cfg = self.cfg;
        schema.setSlice(&initial_cfg.working_directory_buf, &initial_cfg.working_directory_len, initial_profile_pane.cwdSlice());
        var initial_launch = try profiles.resolveLaunch(self.allocator, self.io, &initial_cfg, initial_profile_pane.profileSlice());
        defer initial_launch.deinit();
        if (initial_profile_pane.cwd_len > 0 and initial_profile_pane.cwdSlice()[0] == '/') {
            if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(initial_launch.exe_path), "wsl.exe")) return error.UnsupportedWorkspacePath;
        } else if (initial_launch.cwd_utf8) |cwd| {
            try validateWorkspaceWindowsDirectory(self.allocator, cwd);
        }

        var new_sessions: std.ArrayList(*Session) = .empty;
        defer new_sessions.deinit(self.allocator);
        var runtime_tabs: std.ArrayList(manager.Tab) = .empty;
        defer runtime_tabs.deinit(self.allocator);
        var pane_ids: [workspace_mod.MaxPanes]u64 = @splat(0);
        var owned_roots = true;
        errdefer {
            if (owned_roots) {
                for (runtime_tabs.items) |*tab| tab.root.deinit(self.allocator);
            }
            for (new_sessions.items) |sess| sess.stopAndDestroy();
        }

        for (ws.tabs[0..ws.tab_count], 0..) |saved_tab, tab_i| {
            const root = try self.buildWorkspaceNode(
                ws,
                saved_tab.root_node,
                initial_pane,
                initial_session,
                initial_tab.root.firstLeaf().pane_id,
                &new_sessions,
                &pane_ids,
                1,
            );
            const tab_id = if (tab_i == 0) initial_tab.id else self.tabs.next_tab_id;
            if (tab_i != 0) self.tabs.next_tab_id +%= 1;
            var new_tab = manager.Tab{
                .id = tab_id,
                .root = root,
                .active_pane_id = pane_ids[saved_tab.focused_pane],
            };
            const label = saved_tab.labelSlice();
            if (label.len > 0) new_tab.setCustomName(label);
            runtime_tabs.append(self.allocator, new_tab) catch |err| {
                root.deinit(self.allocator);
                return err;
            };
            if (tab_i == 0) runtime_tabs.items[0].root = root;
        }

        try self.tabs.tabs.ensureUnusedCapacity(self.allocator, runtime_tabs.items.len - 1);
        try self.tabs.sessions.ensureUnusedCapacity(self.allocator, new_sessions.items.len);

        // All parsing, profile resolution, tree allocation and list capacity
        // reservation is complete. Commit the replacement tree only now.
        initial_tab.root.deinit(self.allocator);
        self.tabs.tabs.items[0] = runtime_tabs.items[0];
        for (runtime_tabs.items[1..]) |tab| self.tabs.tabs.appendAssumeCapacity(tab);
        for (new_sessions.items) |sess| self.tabs.sessions.appendAssumeCapacity(sess);
        self.tabs.active_tab_id = self.tabs.tabs.items[ws.selected_tab].id;
        runtime_tabs.clearRetainingCapacity();
        new_sessions.clearRetainingCapacity();
        owned_roots = false;
        self.cfg.width_dip = @intCast(ws.windows[0].width);
        self.cfg.height_dip = @intCast(ws.windows[0].height);
        self.cfg.start_maximized = ws.windows[0].maximized;
    }

    fn buildWorkspaceNode(
        self: *App,
        ws: *const workspace_mod.Workspace,
        node_index: u8,
        initial_pane_index: u8,
        initial_session: *Session,
        initial_pane_id: u64,
        new_sessions: *std.ArrayList(*Session),
        pane_ids: *[workspace_mod.MaxPanes]u64,
        depth: usize,
    ) anyerror!*layout.SplitNode {
        if (depth > workspace_mod.MaxDepth or node_index >= ws.node_count) return error.InvalidWorkspace;
        const node = ws.nodes[node_index];
        switch (node.kind) {
            .leaf => {
                const pane_index = node.pane_index;
                const saved = ws.panes[pane_index];
                var sess = initial_session;
                var pane_id = initial_pane_id;
                if (pane_index != initial_pane_index) {
                    var pane_cfg = self.cfg;
                    schema.setSlice(&pane_cfg.working_directory_buf, &pane_cfg.working_directory_len, saved.cwdSlice());
                    var resolved = try profiles.resolveLaunch(self.allocator, self.io, &pane_cfg, saved.profileSlice());
                    defer resolved.deinit();
                    if (saved.cwd_len > 0 and saved.cwdSlice()[0] == '/') {
                        if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(resolved.exe_path), "wsl.exe")) return error.UnsupportedWorkspacePath;
                    } else if (resolved.cwd_utf8) |cwd| {
                        try validateWorkspaceWindowsDirectory(self.allocator, cwd);
                    }
                    const sid = self.tabs.allocSessionId();
                    sess = try Session.initWithId(
                        self.allocator,
                        sid,
                        pane_cfg,
                        100,
                        30,
                        @intCast(@max(1, self.renderer.metrics.cell_w)),
                        @intCast(@max(1, self.renderer.metrics.cell_h)),
                        saved.profileSlice(),
                        if (saved.cwd_len > 0) saved.cwdSlice() else null,
                    );
                    errdefer sess.stopAndDestroy();
                    try new_sessions.append(self.allocator, sess);
                    pane_id = self.tabs.next_pane_id;
                    self.tabs.next_pane_id +%= 1;
                }
                pane_ids[pane_index] = pane_id;
                return layout.SplitNode.createLeaf(self.allocator, pane_id, sess.id);
            },
            .split => {
                const first = try self.buildWorkspaceNode(ws, node.first, initial_pane_index, initial_session, initial_pane_id, new_sessions, pane_ids, depth + 1);
                errdefer first.deinit(self.allocator);
                const second = try self.buildWorkspaceNode(ws, node.second, initial_pane_index, initial_session, initial_pane_id, new_sessions, pane_ids, depth + 1);
                errdefer second.deinit(self.allocator);
                const branch_node = try self.allocator.create(layout.SplitNode);
                branch_node.* = .{ .split = .{
                    .split_id = self.tabs.next_split_id,
                    .axis = if (node.axis == .horizontal) .horizontal else .vertical,
                    .ratio = node.ratio,
                    .first = first,
                    .second = second,
                } };
                self.tabs.next_split_id +%= 1;
                return branch_node;
            },
        }
    }

    pub fn run(self: *App) !void {
        if (self.hide_window_for_testing and self.native_failure_for_testing == .before_window) return error.InjectedNativeWindowFailure;
        var title_copy: [256]u8 = undefined;
        const init_sess = self.tabs.activeSession() orelse return error.NoInitialSession;
        const init_title = init_sess.copyDisplayTitleUtf8(&title_copy);

        const win_info = try window.registerAndCreateWindow(App, self, &self.cfg, init_title);
        self.hwnd = win_info.hwnd;
        self.dpi = win_info.dpi;
        self.client_w = win_info.client_w;
        self.client_h = win_info.client_h;
        init_sess.hwnd = self.hwnd;

        try self.renderer.initGfx(self.hwnd, self.client_w, self.client_h, self.dpi, &self.cfg);
        if (self.hide_window_for_testing and self.native_failure_for_testing == .after_window) return error.InjectedNativeWindowFailure;
        if (comptime @import("graphics/store.zig").available) {
            if (self.cfg.graphics_enabled) _ = win32.SetTimer(self.hwnd, GRAPHICS_EXPIRY_TIMER_ID, 5000, null);
        }
        self.recomputeAllTabLayouts(true);

        _ = win32.QueryPerformanceCounter(&self.metrics.t_window_created_qpc);

        if (self.cfg.cursor_blink) {
            _ = win32.SetTimer(self.hwnd, window.CURSOR_TIMER_ID, 530, null);
        }

        if (!self.hide_window_for_testing) {
            _ = win32.ShowWindow(self.hwnd, if (self.cfg.start_maximized) win32.SW_SHOWMAXIMIZED else win32.SW_SHOW);
            _ = win32.UpdateWindow(self.hwnd);
        }

        if (self.cfg.fullscreen_start) {
            self.toggleFullscreen();
        }

        self.is_active = (win32.GetForegroundWindow() == self.hwnd);
        self.record_all_samples = (self.cfg.diagOut() != null);

        self.renderFrame(true, false, true);

        var initial_process_started = false;
        var local_startup_failed = false;
        for (self.tabs.sessions.items) |sess| {
            sess.hwnd = self.hwnd;
            if (sess.id == self.initial_launch_session_id) {
                sess.startPty(self.io, &self.launch_info, self.hwnd) catch |err| {
                    local_startup_failed = true;
                    self.failSessionStartup(sess, err);
                    continue;
                };
                initial_process_started = true;
            } else {
                var launch = profiles.resolveLaunch(self.allocator, self.io, &sess.cfg, sess.profileName()) catch |err| {
                    local_startup_failed = true;
                    self.failSessionStartup(sess, err);
                    continue;
                };
                defer launch.deinit();
                sess.startPty(self.io, &launch, self.hwnd) catch |err| {
                    local_startup_failed = true;
                    self.failSessionStartup(sess, err);
                    continue;
                };
            }
        }
        if (self.workspace_startup_name) |name| workspace_startup.signal(name, local_startup_failed);
        if (self.workspace_child_count > 0) {
            if (initial_process_started) {
                self.launchWorkspaceChildren();
            } else {
                self.setStatusBanner("Other workspace windows were not opened because the initial shell failed");
            }
        }
        if (self.test_script_path) |sp| {
            self.script_thread = try std.Thread.spawn(.{}, testScriptWorker, .{ self, sp });
        }

        var msg: win32.MSG = undefined;
        while (!self.exit_requested.load(.acquire)) {
            if (comptime @import("graphics/store.zig").available) self.recovery_loop_turns +|= 1;
            while (win32.PeekMessageW(&msg, null, 0, 0, win32.PM_REMOVE) != 0) {
                if (msg.message == 0x0012) {
                    self.exit_requested.store(true, .release);
                    break;
                }
                _ = win32.TranslateMessage(&msg);
                _ = win32.DispatchMessageW(&msg);
            }
            if (self.exit_requested.load(.acquire)) break;

            self.processPendingScriptRequest();

            if (self.pending_device_loss.swap(false, .acquire)) {
                self.handleDeviceLoss();
            }

            if (comptime @import("graphics/store.zig").available) self.settleGraphicsReplies();

            if (self.renderer.gfx != null and (self.needs_render or self.pending_resize) and !self.is_minimized and !self.is_occluded) {
                self.renderFrame(true, false, false);
                continue;
            }

            const gm = win32.GetMessageW(&msg, null, 0, 0);
            if (gm <= 0) break;
            _ = win32.TranslateMessage(&msg);
            _ = win32.DispatchMessageW(&msg);
        }

        if (self.cfg.cursor_blink and self.hwnd != null) {
            _ = win32.KillTimer(self.hwnd, window.CURSOR_TIMER_ID);
        }
        if (self.activity_timer_armed and self.hwnd != null) {
            _ = win32.KillTimer(self.hwnd, ACTIVITY_TIMER_ID);
        }
        const diag_sess = self.tabs.activeSession();
        const diag_pty = if (diag_sess) |ds| ds.pty else null;
        const active_panes = if (self.tabs.activeTabConst()) |at| at.paneCount() else 0;
        var total_session_out_bytes: usize = 0;
        var total_session_in_bytes: usize = 0;
        for (self.tabs.sessions.items) |s| {
            if (s.pty) |p| {
                total_session_out_bytes += p.out_queue.total_pushed;
                total_session_in_bytes += p.in_queue.total_pushed;
            }
        }
        self.metrics.writeDiagReport(
            self.io,
            &self.cfg,
            &self.renderer,
            diag_sess,
            diag_pty,
            self.client_w,
            self.client_h,
            self.dpi,
            self.cfg.conpty_backend,
            self.launch_info.profile_name,
            self.tabs.tabs.items.len,
            self.tabs.sessions.items.len,
            active_panes,
            total_session_out_bytes,
            total_session_in_bytes,
            self.is_fullscreen,
        );
        if (!self.exit_requested.load(.acquire) and self.hwnd != null) {
            _ = win32.DestroyWindow(self.hwnd);
        }
        {
            self.script_mutex.lock();
            self.script_req.active = false;
            self.script_cond.broadcast();
            self.script_mutex.unlock();
        }
        if (self.script_failed.load(.acquire)) return error.TestScriptWaitTimedOut;
    }

    fn launchWorkspaceChildren(self: *App) void {
        const path = self.workspace_child_path orelse return;
        var failed: usize = 0;
        for (self.workspace_child_indices[0..self.workspace_child_count]) |index| {
            if (!self.spawnWorkspaceProcess(path, index)) failed += 1;
        }
        if (failed > 0) self.setStatusBanner("Workspace restored partially: one or more windows could not be started");
    }

    fn spawnWorkspaceProcess(self: *App, path: []const u8, window_index: ?u8) bool {
        if (self.workspace_spawn_handler) |handler| return handler(self.workspace_spawn_context, path, window_index);
        if (self.exit_requested.load(.acquire)) return false;
        var free_slot: ?usize = null;
        for (self.workspace_startups, 0..) |slot, i| if (slot == null) {
            free_slot = i;
            break;
        };
        const slot_index = free_slot orelse return false;
        var ticket = workspace_startup.Ticket.init() catch return false;
        var ticket_owned = true;
        defer if (ticket_owned) ticket.deinit();
        var exe_w: [512]u16 = undefined;
        const n = win32.GetModuleFileNameW(null, &exe_w, @intCast(exe_w.len));
        if (n == 0 or n >= exe_w.len) return false;
        const exe_utf8 = std.unicode.utf16LeToUtf8Alloc(self.allocator, exe_w[0..n]) catch return false;
        defer self.allocator.free(exe_utf8);
        var cmd = std.ArrayList(u8).empty;
        defer cmd.deinit(self.allocator);
        profiles.appendWin32QuotedArg(self.allocator, &cmd, exe_utf8) catch return false;
        if (self.has_explicit_cfg and self.config_path_len > 0) {
            cmd.appendSlice(self.allocator, " --config ") catch return false;
            profiles.appendWin32QuotedArg(self.allocator, &cmd, self.config_path_buf[0..self.config_path_len]) catch return false;
        } else if (self.skip_user_config) {
            cmd.appendSlice(self.allocator, " --no-config") catch return false;
        }
        cmd.appendSlice(self.allocator, " --workspace ") catch return false;
        profiles.appendWin32QuotedArg(self.allocator, &cmd, path) catch return false;
        if (window_index) |index| {
            cmd.appendSlice(self.allocator, " --workspace-window ") catch return false;
            var index_buf: [4]u8 = undefined;
            const index_text = std.fmt.bufPrint(&index_buf, "{d}", .{index}) catch return false;
            cmd.appendSlice(self.allocator, index_text) catch return false;
        }
        if (self.hide_window_for_testing) cmd.appendSlice(self.allocator, " --test-hidden") catch return false;
        if (self.hide_window_for_testing) {
            if (self.workspace_test_failure) |stage| {
                cmd.appendSlice(self.allocator, " --test-startup-failure ") catch return false;
                profiles.appendWin32QuotedArg(self.allocator, &cmd, stage) catch return false;
                if (self.workspace_test_failure_window) |index| {
                    var buf: [48]u8 = undefined;
                    const option = std.fmt.bufPrint(&buf, " --test-failure-window {d}", .{index}) catch return false;
                    cmd.appendSlice(self.allocator, option) catch return false;
                }
            }
        }
        cmd.appendSlice(self.allocator, " --workspace-startup ") catch return false;
        profiles.appendWin32QuotedArg(self.allocator, &cmd, ticket.name[0..ticket.name_len]) catch return false;
        if (self.confirm_workspace_mutations_for_testing) cmd.appendSlice(self.allocator, " --test-confirm-workspaces") catch return false;
        const cmd_w = std.unicode.utf8ToUtf16LeAllocZ(self.allocator, cmd.items) catch return false;
        defer self.allocator.free(cmd_w);
        var startup: win32.STARTUPINFOEXW = .{ .StartupInfo = .{ .cb = @sizeOf(win32.STARTUPINFOW) }, .lpAttributeList = null };
        var process: win32.PROCESS_INFORMATION = std.mem.zeroes(win32.PROCESS_INFORMATION);
        if (win32.CreateProcessW(null, cmd_w.ptr, null, null, 0, 0, null, null, &startup, &process) == 0) return false;
        _ = win32.CloseHandle(process.hThread);
        ticket.process = process.hProcess;
        self.workspace_startups[slot_index] = ticket;
        ticket_owned = false;
        if (win32.SetTimer(self.hwnd, WORKSPACE_STARTUP_TIMER_ID, 100, null) == 0) {
            self.workspace_startups[slot_index].?.deinit();
            self.workspace_startups[slot_index] = null;
            self.setStatusBanner("Window process created; startup status unavailable");
        }
        return true;
    }

    pub fn pollWorkspaceStartups(self: *App) void {
        var pending: usize = 0;
        var changed = false;
        for (&self.workspace_startups) |*slot| {
            if (slot.*) |*ticket| {
                switch (ticket.poll(win32.GetTickCount64())) {
                    .waiting => {
                        pending += 1;
                        continue;
                    },
                    .started => self.workspace_startup_ready += 1,
                    .partial, .failed => self.workspace_startup_failed += 1,
                    .unknown => self.workspace_startup_unknown += 1,
                }
                ticket.deinit();
                slot.* = null;
                changed = true;
            }
        }
        if (pending == 0 and self.hwnd != null) _ = win32.KillTimer(self.hwnd, WORKSPACE_STARTUP_TIMER_ID);
        if (changed) {
            var buf: [192]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "Window startup: {d} started, {d} partial/failed, {d} unknown, {d} pending; shell readiness not checked", .{ self.workspace_startup_ready, self.workspace_startup_failed, self.workspace_startup_unknown, pending }) catch "Window startup status unavailable";
            self.setStatusBanner(text);
        }
    }

    fn failSessionStartup(self: *App, sess: *Session, err: anyerror) void {
        sess.init_failed = true;
        sess.activity_state = .failed;
        var buf: [192]u8 = undefined;
        const message = std.fmt.bufPrint(&buf, "Failed to start profile '{s}': {s}\r\n", .{ sess.profileName(), @errorName(err) }) catch "Failed to start workspace shell.\r\n";
        schema.setSlice(&sess.fail_reason_buf, &sess.fail_reason_len, message);
        sess.processVtBytes(message);
        self.setStatusBanner("Workspace opened with one or more failed sessions");
        self.needs_render = true;
        if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    fn recomputeAllTabLayouts(self: *App, resize_sessions: bool) void {
        const cw: i32 = @max(1, self.renderer.metrics.cell_w);
        const ch: i32 = @max(1, self.renderer.metrics.cell_h);
        const pad_x = window.dipToPx(self.dpi, self.cfg.padding_x);
        const pad_y = window.dipToPx(self.dpi, self.cfg.padding_y);
        const splitter_px = window.dipToPx(self.dpi, self.cfg.pane_splitter_width);

        self.last_tab_strip_rect = window.computeTabBarLayout(
            self.dpi,
            self.client_w,
            self.client_h,
            &self.cfg,
            self.tabs.tabs.items,
            self.tabs.active_tab_id,
            self.runtime_tab_bar_hidden,
        );
        const content_r = window.contentRectPx(
            self.dpi,
            self.client_w,
            self.client_h,
            &self.cfg,
            self.tabs.tabs.items.len,
            self.runtime_tab_bar_hidden,
        );

        var leaves = std.ArrayList(*layout.Leaf).empty;
        defer leaves.deinit(self.allocator);

        for (self.tabs.tabs.items) |*t| {
            t.root.computeLayout(
                content_r,
                t.maximized_pane_id,
                splitter_px,
                pad_x,
                pad_y,
                cw,
                ch,
                self.cfg.pane_min_cols,
                self.cfg.pane_min_rows,
            );
            if (resize_sessions) {
                leaves.clearRetainingCapacity();
                t.root.collectLeaves(self.allocator, &leaves) catch continue;
                for (leaves.items) |l| {
                    if (t.maximized_pane_id != null and t.maximized_pane_id.? != l.pane_id) continue;
                    if (self.tabs.findSessionById(l.session_id)) |s| {
                        s.resizeTerminal(l.grid_cols, l.grid_rows, @intCast(cw), @intCast(ch));
                        if (self.tabs.activeSession()) |as| {
                            if (as.id == s.id) {
                                self.last_cols_snap = l.grid_cols;
                                self.last_rows_snap = l.grid_rows;
                            }
                        }
                    }
                }
            }
        }
    }

    fn applyPendingResizeIfDue(self: *App, force_resize: bool) void {
        if (!self.pending_resize or self.is_minimized) return;
        const g = self.renderer.gfx orelse return;

        var now: i64 = 0;
        _ = win32.QueryPerformanceCounter(&now);
        if (!force_resize and self.in_size_move and self.last_resize_qpc != 0) {
            const elapsed_us = self.metrics.qpcToUs(now - self.last_resize_qpc);
            if (elapsed_us < 12_000.0) {
                self.metrics.resize_coalesced_skips += 1;
                return;
            }
        }

        var t0: i64 = 0;
        var t1: i64 = 0;
        _ = win32.QueryPerformanceCounter(&t0);

        const hr = bridge.ce_gfx_resize(g, self.client_w, self.client_h);
        if (hr < 0) {
            if (hr == win32.DXGI_ERROR_DEVICE_REMOVED or hr == win32.DXGI_ERROR_DEVICE_RESET) {
                self.handleDeviceLoss();
            }
            return;
        }

        self.recomputeAllTabLayouts(true);
        self.pending_resize = false;
        self.last_resize_qpc = now;
        self.metrics.resize_ops_executed += 1;

        _ = win32.QueryPerformanceCounter(&t1);
        self.metrics.recordResize(self.client_w, self.client_h, t1 - t0);
    }

    // Commits deferred graphics replacements and delivers the Kitty replies
    // they carry. Runs on the UI thread, which owns the graphics device, so
    // replies do not wait for a paint while the window is minimized or
    // occluded. Session locks serialize with VT processing.
    fn settleGraphicsReplies(self: *App) void {
        if (comptime @import("graphics/store.zig").available) {
            const gfx = self.renderer.gfx;
            for (self.tabs.sessions.items) |s| {
                s.settleGraphicsReplies(gfx);
            }
        }
    }

    fn testKittyBatch(self: *App, stage: usize) bool {
        const gfx = self.renderer.gfx orelse return false;
        const session = self.tabs.activeSession() orelse return false;
        const store = session.graphics_store orelse return false;
        const pty = session.pty orelse return false;
        const before = blk: {
            session.mutex.lock();
            defer session.mutex.unlock();
            const old = store.images[0] orelse return false;
            if (old.key != 7 or store.reply_len != 0 or old.texture(gfx) == null) return false;
            break :blk @import("graphics/store.zig").diagnostics(store);
        };
        const pushed = pty.in_queue.holdTestReplies();
        const replacement = "\x1b_Ga=T,i=7,p=4,s=2,v=1,C=1;/4AAQP+AAEA=\x1b\\";
        session.processVtBytes(replacement ++ "\x1b[2;3H\x1b_Ga=p,i=7,p=4,w=1,c=2,r=1,z=-3,C=1\x1b\\" ++ replacement);
        if (stage == 1 or stage == 2) bridge.ce_gfx_fail_next_test_image(gfx, @intCast(stage));
        self.settleGraphicsReplies();
        {
            session.mutex.lock();
            defer session.mutex.unlock();
            const image = store.images[0] orelse return false;
            const placement = store.placements[0] orelse return false;
            const success = stage == 0 or stage == 3;
            if (image.pixels.width != (if (success) @as(u32, 2) else 1) or image.previous != null or
                placement.key != 4 or placement.meta.z_index != -3 or placement.meta.cols != 2 or
                store.reply_len != 3 or store.replies[0].wire_len == 0) return false;
            const after = @import("graphics/store.zig").diagnostics(store);
            const delta: usize = if (success) 4 else 0;
            if (after.process_cpu_bytes != before.process_cpu_bytes + delta or
                after.process_gpu_bytes != before.process_gpu_bytes + delta or
                after.total_images != before.total_images or after.total_placements != before.total_placements) return false;
        }
        if (stage == 3) {
            // The child replaces only its synthetic config before the ready
            // marker. Reload while the second transaction is still pending.
            session.processVtBytes("\x1b_Ga=T,i=7,p=9,s=1,v=1,C=1;/4AAQA==\x1b\\");
            {
                session.mutex.lock();
                defer session.mutex.unlock();
                if (store.images[0].?.previous == null or store.reply_len != 4) return false;
            }
            self.reloadConfigAtomic();
            self.settleGraphicsReplies();
            session.mutex.lock();
            defer session.mutex.unlock();
            if (store.scanner.limits.enabled or store.images[0] != null or store.reply_len != 4) return false;
        }
        pty.in_queue.mutex.lock();
        defer pty.in_queue.mutex.unlock();
        return pty.in_queue.total_pushed == pushed and pty.in_queue.reply_wake_at != 0;
    }

    fn handleDeviceLoss(self: *App) void {
        // A pending attempt owns the window timer; additional loss notices
        // must not bypass its backoff or enqueue a second retry.
        if (self.recovery_pending) return;
        self.attemptDeviceRecovery();
    }

    fn scheduleDeviceRecovery(self: *App) void {
        if (self.recovery_test_failures != 0) self.recovery_test_failures -= 1;
        self.recovery_pending = true;
        // 100, 200, 400, 800, then 1000 ms. Timers yield to the
        // message loop even when the window is minimized or not painting.
        _ = win32.SetTimer(self.hwnd, RECOVERY_TIMER_ID, self.recovery_delay_ms, null);
        self.recovery_delay_ms = @min(1000, self.recovery_delay_ms * 2);
    }

    fn recoveryFingerprint(self: *App) u64 {
        var hash = std.hash.Wyhash.init(0);
        for (self.tabs.sessions.items) |session| {
            session.mutex.lock();
            defer session.mutex.unlock();
            hash.update(std.mem.asBytes(&session.id));
            const store = session.graphics_store orelse continue;
            for (store.images) |slot| if (slot) |image| {
                hash.update(std.mem.asBytes(&image.key));
                hash.update(image.pixels.premul_rgba);
            };
            for (store.placements) |slot| if (slot) |placement| {
                hash.update(std.mem.asBytes(&placement.key));
                hash.update(std.mem.asBytes(&placement.anchor));
                hash.update(std.mem.asBytes(&placement.screen));
                hash.update(std.mem.asBytes(&placement.meta.z_index));
            };
        }
        return hash.final();
    }

    fn attemptDeviceRecovery(self: *App) void {
        self.recovery_attempts +|= 1;
        if (comptime @import("graphics/store.zig").available) {
            self.renderer.releaseFrameImages();
            for (self.tabs.sessions.items) |s| {
                s.mutex.lock();
                if (s.graphics_store) |store| store.dropTextures();
                s.mutex.unlock();
            }
        }
        if (self.renderer.gfx) |g| {
            bridge.ce_gfx_destroy(g);
            self.renderer.gfx = null;
        }
        self.renderer.glyph_atlas.clear(false);
        if (self.hwnd != null) {
            if (comptime @import("graphics/store.zig").available) {
                if (self.recovery_test_failures != 0 and self.recovery_test_stage < 4)
                    bridge.ce_gfx_test_fail_create(self.recovery_test_stage);
                if (self.recovery_test_failures != 0 and self.recovery_test_stage == 8)
                    self.renderer.test_fail_initialization = true;
            }
            self.renderer.initGfx(self.hwnd, self.client_w, self.client_h, self.dpi, &self.cfg) catch {
                self.scheduleDeviceRecovery();
                return;
            };
            if (comptime @import("graphics/store.zig").available) {
                if (self.recovery_test_failures != 0 and self.recovery_test_stage == 4) {
                    bridge.ce_gfx_destroy(self.renderer.gfx.?);
                    self.renderer.gfx = null;
                    self.scheduleDeviceRecovery();
                    return;
                }
            }
            self.recovery_pending = false;
            self.recovery_delay_ms = 100;
            self.recovery_completed_ms = win32.GetTickCount64();
            // Occlusion belonged to the destroyed swap chain. Let the new
            // chain present once and establish its own visibility status.
            self.is_occluded = false;
            if (comptime @import("graphics/store.zig").available) {
                if (self.cfg.graphics_enabled) @import("graphics/store.zig").noteDeviceRecovery();
            }
            for (self.tabs.sessions.items) |s| {
                s.render_cache.has_synced = false;
                s.grid_dirty.store(true, .release);
            }
            self.recomputeAllTabLayouts(true);
            self.needs_render = true;
            _ = win32.InvalidateRect(self.hwnd, null, 0);
        }
    }

    fn renderFrame(self: *App, sync_wait: bool, record_sample: bool, force_resize: bool) void {
        if (self.is_minimized or self.is_occluded) return;

        self.applyPendingResizeIfDue(force_resize);
        const g = self.renderer.gfx orelse return;
        defer self.renderer.releaseFrameImages();

        var wait_us: f64 = 0;
        if (sync_wait) {
            var w0: i64 = 0;
            var w1: i64 = 0;
            _ = win32.QueryPerformanceCounter(&w0);
            _ = bridge.ce_gfx_wait_frame(g, 32);
            _ = win32.QueryPerformanceCounter(&w1);
            wait_us = self.metrics.qpcToUs(w1 - w0);
        }

        var t0: i64 = 0;
        _ = win32.QueryPerformanceCounter(&t0);

        const atab = self.tabs.activeTab();
        var visible_list = std.ArrayList(renderer_mod.VisiblePane).empty;
        defer visible_list.deinit(self.allocator);
        var div_list = std.ArrayList(layout.SplitNode.DividerInfo).empty;
        defer div_list.deinit(self.allocator);
        var active_leaf_copy: ?layout.Leaf = null;

        if (atab) |t| {
            var leaves = std.ArrayList(*layout.Leaf).empty;
            defer leaves.deinit(self.allocator);
            t.root.collectLeaves(self.allocator, &leaves) catch {};

            for (leaves.items) |l| {
                if (t.maximized_pane_id != null and t.maximized_pane_id.? != l.pane_id) continue;
                if (self.tabs.findSessionById(l.session_id)) |s| {
                    const is_foc = (l.pane_id == t.active_pane_id);
                    const pane_active = self.is_active and is_foc;
                    self.renderer.syncTerminalRenderState(s, &self.cfg, pane_active, self.metrics.qpc_hz) catch {};
                    visible_list.append(self.allocator, .{
                        .sess = s,
                        .leaf = l.*,
                        .is_focused = is_foc,
                    }) catch {};
                    if (is_foc) active_leaf_copy = l.*;
                }
            }

            if (t.maximized_pane_id == null) {
                t.root.collectDividerInfoConst(self.allocator, &div_list) catch {};
            }
        }

        var div_draw = std.ArrayList(renderer_mod.DividerDrawItem).empty;
        defer div_draw.deinit(self.allocator);
        for (div_list.items) |di| {
            div_draw.append(self.allocator, .{ .split_id = di.split_id, .rect = di.rect }) catch {};
        }

        var win_title_buf: [256]u8 = undefined;
        const win_title = if (self.cfg.windowTitle()) |custom|
            custom
        else if (atab) |t|
            self.tabs.tabDisplayTitle(t, &win_title_buf)
        else
            "terminal";
        const modal_label: ?[]const u8 = switch (self.modal_kind) {
            .action_palette => "Action Palette",
            .protocol_inspector => "Protocol Inspector",
            .metrics_inspector => "Performance and Resources",
            .env_inspector => "Environment Inspector",
            else => null,
        };
        var modal_win_title_buf: [64]u8 = undefined;
        const accessible_title = if (modal_label) |label|
            std.fmt.bufPrint(&modal_win_title_buf, "{s} - Fano", .{label}) catch win_title
        else
            win_title;
        self.renderer.updateWindowTitle(self.hwnd, accessible_title);

        self.renderer.setImePreedit(self.ime_comp_utf16[0..self.ime_comp_len], self.ime_cursor_pos);

        var tab_items = std.ArrayList(renderer_mod.TabDrawItem).empty;
        defer tab_items.deinit(self.allocator);
        var tab_titles_buf: [32][128]u8 = undefined;
        if (self.last_tab_strip_rect != null) {
            for (self.tabs.tabs.items, 0..) |t, ti| {
                const max_s = @min(ti, tab_titles_buf.len - 1);
                const tlabel = self.tabs.tabDisplayTitle(&t, &tab_titles_buf[max_s]);
                const p_cnt = t.paneCount();
                var full_lbl = tlabel;
                if (p_cnt > 1 and tlabel.len + 6 < tab_titles_buf[max_s].len) {
                    var tmp: [128]u8 = undefined;
                    @memcpy(tmp[0..tlabel.len], tlabel);
                    full_lbl = std.fmt.bufPrint(&tab_titles_buf[max_s], "{s} [{d}]", .{ tmp[0..tlabel.len], p_cnt }) catch tlabel;
                }
                tab_items.append(self.allocator, .{
                    .tab_id = t.id,
                    .rect = t.tab_rect,
                    .close_rect = t.close_rect,
                    .title_utf8 = full_lbl,
                    .is_active = (t.id == self.tabs.active_tab_id),
                    .is_hovered = (t.id == self.hovered_tab_id),
                    .close_hovered = (t.id == self.hovered_close_tab_id),
                    .activity = self.tabs.tabActivityState(&t, &self.cfg, t0, self.metrics.qpc_hz),
                }) catch {};
            }
        }

        var rename_prompt_buf: [192]u8 = undefined;
        const rename_prompt: ?[]const u8 = if (self.renaming_tab)
            (std.fmt.bufPrint(&rename_prompt_buf, "Rename tab: {s}_", .{self.rename_buf[0..self.rename_len]}) catch "Rename tab:")
        else
            null;

        if (self.search_open) {
            self.refreshDirtySearchIfNeeded(t0);
        }

        const search_overlay: ?renderer_mod.SearchOverlayParams = if (self.search_open) .{
            .visible = true,
            .query_utf8 = self.search_query_buf[0..self.search_query_len],
            .case_sensitive = self.search_case_sensitive,
            .use_regex = self.search_regex,
            .scope = self.search_scope,
            .current_one_based = self.search_current_one_based,
            .total_matches = self.search_total_matches,
            .truncated = self.search_results_truncated,
            .has_error = self.search_has_error,
            .error_utf8 = self.search_error_buf[0..self.search_error_len],
        } else null;

        var modal_rows_buf: [16]renderer_mod.ModalItemDraw = undefined;
        var modal_text_storage: [16][128]u8 = undefined;
        var modal_badge_storage: [16][48]u8 = undefined;
        var modal_title_buf: [96]u8 = undefined;
        var modal_sub_buf: [160]u8 = undefined;
        var modal_footer_buf: [128]u8 = undefined;
        const modal_overlay: ?renderer_mod.ModalOverlayParams = self.buildModalOverlayParams(
            &modal_rows_buf,
            &modal_text_storage,
            &modal_badge_storage,
            &modal_title_buf,
            &modal_sub_buf,
            &modal_footer_buf,
        );

        const capture_indicator: ?[]const u8 = blk: {
            const active = self.tabs.activeSession() orelse break :blk null;
            active.mutex.lock();
            defer active.mutex.unlock();
            if (active.raw_capture) |capture| {
                break :blk if (capture.recording) "RAW CAPTURE ON - output may contain secrets" else if (capture.truncated) "RAW CAPTURE TRUNCATED - save or discard" else "RAW CAPTURE HELD - save or discard";
            }
            break :blk null;
        };
        const active_banner: ?[]const u8 = blk: {
            if (self.status_banner_len == 0 or self.status_banner_until_qpc == 0) break :blk null;
            if (t0 < self.status_banner_until_qpc) {
                break :blk self.status_banner_buf[0..self.status_banner_len];
            }
            self.status_banner_len = 0;
            self.status_banner_until_qpc = 0;
            break :blk null;
        } orelse capture_indicator;

        self.renderer.buildFrameInstances(.{
            .cfg = &self.cfg,
            .client_w = self.client_w,
            .client_h = self.client_h,
            .dpi = self.dpi,
            .title_bar_px = window.titleBarPx(self.dpi, &self.cfg),
            .btn_width_px = window.btnWidthPx(self.dpi),
            .btn_right_margin_px = window.btnRightMarginPx(self.dpi),
            .ctrl_size_px = @max(6, window.dipToPx(self.dpi, self.cfg.window_control_size)),
            .is_active = self.is_active,
            .hovered_btn = self.hovered_btn,
            .visible_panes = visible_list.items,
            .active_leaf = active_leaf_copy,
            .dividers = div_draw.items,
            .hovered_split_id = self.dragging_split_id orelse self.hovered_split_id,
            .tab_strip_rect = self.last_tab_strip_rect,
            .tabs = tab_items.items,
            .show_activity_dots = self.cfg.show_activity_indicators and !self.cfg.focus_mode,
            .show_unread_dots = self.cfg.show_unread_indicator,
            .rename_prompt_utf8 = rename_prompt,
            .search_overlay = search_overlay,
            .modal_overlay = modal_overlay,
            .status_banner_utf8 = active_banner,
        }) catch return;

        var prep_done: i64 = 0;
        var pres_enter: i64 = 0;
        var pres_exit: i64 = 0;
        const hr = if (comptime @import("graphics/store.zig").available)
            bridge.ce_gfx_render_with_images(
                g,
                self.renderer.instances.items.ptr,
                @intCast(self.renderer.instances.items.len),
                self.client_w,
                self.client_h,
                1,
                &prep_done,
                &pres_enter,
                &pres_exit,
                self.renderer.image_draws.items.ptr,
                self.renderer.image_draws.items.len,
            )
        else
            bridge.ce_gfx_render_and_present(
                g,
                self.renderer.instances.items.ptr,
                @intCast(self.renderer.instances.items.len),
                self.client_w,
                self.client_h,
                1,
                &prep_done,
                &pres_enter,
                &pres_exit,
            );

        if (hr == win32.DXGI_ERROR_DEVICE_REMOVED or hr == win32.DXGI_ERROR_DEVICE_RESET) {
            self.handleDeviceLoss();
            return;
        }
        if (hr == win32.DXGI_STATUS_OCCLUDED) {
            self.is_occluded = true;
            self.pending_tab_switch_qpc = 0;
            return;
        }

        const should_record = self.metrics.t_first_present_qpc == 0 or
            record_sample or
            self.metrics.rolling != null or
            (self.record_all_samples and self.metrics.perf_samples.items.len < 1024);
        if (should_record) {
            self.metrics.recordPresent(wait_us, t0, prep_done, pres_enter, pres_exit);
        } else {
            self.metrics.frames_presented += 1;
        }
        if (comptime @import("graphics/store.zig").available) {
            if (self.metrics.first_image_frame_qpc == 0 and self.renderer.image_draws.items.len != 0)
                self.metrics.first_image_frame_qpc = pres_exit;
        }
        if (self.last_input_qpc != 0) {
            self.metrics.recordInputToPresent(pres_exit - self.last_input_qpc);
            self.last_input_qpc = 0;
        }
        if (self.pending_tab_switch_qpc != 0) {
            self.metrics.recordTabSwitch(pres_exit - self.pending_tab_switch_qpc);
            self.pending_tab_switch_qpc = 0;
        }

        var any_dirty = self.pending_resize;
        for (visible_list.items) |vp| {
            if (vp.sess.grid_dirty.load(.acquire)) {
                any_dirty = true;
                break;
            }
        }
        self.needs_render = any_dirty;
    }

    // ---- Session spawning, focus handoff & closing ----

    fn activePaneGridDims(self: *const App) struct { cols: u16, rows: u16 } {
        if (self.tabs.activeTabConst()) |t| {
            if (t.root.findLeafConst(t.active_pane_id)) |l| {
                return .{ .cols = l.grid_cols, .rows = l.grid_rows };
            }
        }
        return .{ .cols = 100, .rows = 30 };
    }

    fn clearTransientPaneState(self: *App) void {
        if (self.sel_session_id != 0) {
            if (self.tabs.findSessionById(self.sel_session_id)) |sel_s| {
                selection.clearSelection(sel_s);
            }
        }
        if (self.selecting or self.dragging_tab_id != 0 or self.dragging_split_id != null) {
            _ = win32.ReleaseCapture();
        }
        self.selecting = false;
        self.sel_session_id = 0;
        self.sel_pane_id = 0;
        self.sel_anchor = null;
        self.dragging_tab_id = 0;
        self.dragging_split_id = null;
        self.hovered_split_id = null;
        self.renaming_tab = false;
    }

    fn cancelImeComposition(self: *App) void {
        if (self.hwnd == null) return;
        const himc = win32.ImmGetContext(self.hwnd) orelse return;
        defer _ = win32.ImmReleaseContext(self.hwnd, himc);
        _ = win32.ImmNotifyIME(himc, win32.NI_COMPOSITIONSTR, win32.CPS_CANCEL, 0);
        self.updateImePosition(self.hwnd);
    }

    fn pruneTransientPaneState(self: *App) void {
        var release_mouse = false;
        if (self.selecting or self.sel_session_id != 0) {
            const sess_alive = self.tabs.findSessionById(self.sel_session_id) != null;
            const pane_alive = blk: {
                if (self.tabs.activeTabConst()) |at| {
                    if (at.root.findLeafConst(self.sel_pane_id)) |leaf| {
                        break :blk leaf.session_id == self.sel_session_id;
                    }
                }
                break :blk false;
            };
            if (!sess_alive or !pane_alive) {
                release_mouse = true;
                self.selecting = false;
                self.sel_session_id = 0;
                self.sel_pane_id = 0;
                self.sel_anchor = null;
            }
        }
        if (self.dragging_tab_id != 0 and self.tabs.findTabIndexById(self.dragging_tab_id) == null) {
            self.dragging_tab_id = 0;
            self.dragging_tab_moved = false;
            release_mouse = true;
        }
        if (self.dragging_split_id) |sid| {
            var found = false;
            for (self.tabs.tabs.items) |*t| {
                if (@constCast(t.root).findBranch(sid) != null) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                self.dragging_split_id = null;
                self.hovered_split_id = null;
                release_mouse = true;
            }
        }
        if (self.hovered_split_id) |sid| {
            var found = false;
            for (self.tabs.tabs.items) |*t| {
                if (@constCast(t.root).findBranch(sid) != null) {
                    found = true;
                    break;
                }
            }
            if (!found) self.hovered_split_id = null;
        }
        if (self.hovered_tab_id != 0 and self.tabs.findTabIndexById(self.hovered_tab_id) == null) {
            self.hovered_tab_id = 0;
        }
        if (self.hovered_close_tab_id != 0 and self.tabs.findTabIndexById(self.hovered_close_tab_id) == null) {
            self.hovered_close_tab_id = 0;
        }
        if (release_mouse) _ = win32.ReleaseCapture();
    }

    fn switchFocusTransition(self: *App, old_sess: ?*Session, new_sess: ?*Session) void {
        const focus_changed = blk: {
            if (old_sess == null and new_sess == null) break :blk false;
            if (old_sess == null or new_sess == null) break :blk true;
            break :blk old_sess.?.id != new_sess.?.id;
        };
        if (!focus_changed) return;
        if (self.selecting) {
            self.selecting = false;
            _ = win32.ReleaseCapture();
        }
        if (self.ime_comp_len > 0 or self.ime_cursor_pos > 0) {
            self.cancelImeComposition();
        }
        self.ime_comp_len = 0;
        self.ime_cursor_pos = 0;
        self.pending_high_surrogate = null;

        if (old_sess) |os| {
            if (selection.hasActiveSelection(os)) selection.clearSelection(os);
            keyboard.releaseHeldModifiers(os);
            keyboard.encodeAndSendFocusEvent(os, false);
            os.grid_dirty.store(true, .release);
        }
        self.selecting = false;
        self.sel_session_id = 0;
        self.sel_pane_id = 0;
        self.sel_anchor = null;
        if (new_sess) |ns| {
            keyboard.encodeAndSendFocusEvent(ns, true);
            ns.has_unread = false;
            if (ns.activity_state == .unread_output) ns.activity_state = .running_idle;
            ns.grid_dirty.store(true, .release);
        }
        self.pruneTransientPaneState();
        if (self.search_open and self.search_query_len > 0) {
            self.recomputeSearchOnFocusChange();
        }
        self.needs_render = true;
        if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    fn createAndAttachSession(
        self: *App,
        profile_override: ?[]const u8,
        cwd_override: ?[]const u8,
        target_mode: enum { new_tab, split_h, split_v },
    ) void {
        if (self.tabs.sessions.items.len >= self.cfg.max_sessions) return;
        if (target_mode == .new_tab and self.tabs.tabs.items.len >= self.cfg.max_tabs) return;
        if (target_mode != .new_tab) {
            const at = self.tabs.activeTabConst() orelse return;
            if (at.paneCount() >= self.cfg.max_panes_per_tab) return;
        }

        const old_sess = self.tabs.activeSession();
        var eff_cfg = self.cfg;
        if (cwd_override) |cwd| {
            schema.setSlice(&eff_cfg.working_directory_buf, &eff_cfg.working_directory_len, cwd);
        }

        var prof_buf: [64]u8 = undefined;
        var prof_slice = profile_override orelse self.cfg.defaultProfile();
        if (profile_override == null) {
            if (old_sess) |os| {
                const src_prof = os.profileName();
                if (src_prof.len > 0 and self.cfg.findProfile(src_prof) != null) {
                    const n = @min(src_prof.len, prof_buf.len);
                    @memcpy(prof_buf[0..n], src_prof[0..n]);
                    prof_slice = prof_buf[0..n];
                }
            }
        }

        const cw: u32 = @intCast(@max(1, self.renderer.metrics.cell_w));
        const ch: u32 = @intCast(@max(1, self.renderer.metrics.cell_h));
        const dims = self.activePaneGridDims();
        const sid = self.tabs.allocSessionId();
        var req_qpc: i64 = 0;
        _ = win32.QueryPerformanceCounter(&req_qpc);
        const sess = Session.initWithId(
            self.allocator,
            sid,
            eff_cfg,
            dims.cols,
            dims.rows,
            cw,
            ch,
            prof_slice,
            cwd_override,
        ) catch return;

        switch (target_mode) {
            .new_tab => {
                _ = self.tabs.addTabWithSession(&self.cfg, sess) catch {
                    sess.stopAndDestroy();
                    return;
                };
            },
            .split_h => {
                _ = self.tabs.splitFocusedPane(&self.cfg, .horizontal, sess) catch {
                    sess.stopAndDestroy();
                    return;
                };
            },
            .split_v => {
                _ = self.tabs.splitFocusedPane(&self.cfg, .vertical, sess) catch {
                    sess.stopAndDestroy();
                    return;
                };
            },
        }

        self.recomputeAllTabLayouts(true);

        var launch_res = profiles.resolveLaunch(self.allocator, self.io, &eff_cfg, prof_slice) catch |err| {
            sess.init_failed = true;
            sess.activity_state = .failed;
            var ebuf: [192]u8 = undefined;
            const emsg = std.fmt.bufPrint(&ebuf, "Unavailable shell profile '{s}': {s}\r\n", .{ prof_slice, @errorName(err) }) catch "Unavailable shell profile\r\n";
            schema.setSlice(&sess.fail_reason_buf, &sess.fail_reason_len, emsg);
            sess.processVtBytes(emsg);
            self.switchFocusTransition(old_sess, sess);
            return;
        };
        defer launch_res.deinit();

        if (sess.startPty(self.io, &launch_res, self.hwnd)) |_| {
            var attached_qpc: i64 = 0;
            _ = win32.QueryPerformanceCounter(&attached_qpc);
            self.metrics.recordNewSession(attached_qpc - req_qpc);
        } else |_| {}
        self.switchFocusTransition(old_sess, sess);
    }

    pub fn openNewTab(self: *App, profile_opt: ?[]const u8) void {
        self.createAndAttachSession(profile_opt, null, .new_tab);
    }

    pub fn splitPane(self: *App, axis: layout.SplitAxis, profile_opt: ?[]const u8) void {
        self.createAndAttachSession(profile_opt, null, if (axis == .horizontal) .split_h else .split_v);
    }

    pub fn duplicateActiveSession(self: *App) void {
        const src = self.tabs.activeSession() orelse return;
        var cwd_buf: [512]u8 = undefined;
        const cwd_opt = src.copyDuplicateCwd(&cwd_buf);
        const prof = src.profileName();
        const prof_opt: ?[]const u8 = if (prof.len > 0 and self.cfg.findProfile(prof) != null) prof else null;
        self.createAndAttachSession(prof_opt, cwd_opt, .new_tab);
    }

    fn closeTabInteractive(self: *App, tab_id: u64, allow_confirm: bool) void {
        const t_idx = self.tabs.findTabIndexById(tab_id) orelse return;
        const tab = &self.tabs.tabs.items[t_idx];
        if (allow_confirm and self.cfg.confirm_close_busy and self.test_script_path == null and self.hwnd != null) {
            const multi_busy = tab.paneCount() > 1 and self.tabs.tabHasActiveOrBusySession(tab);
            if (multi_busy) {
                var mbuf: [192]u8 = undefined;
                const txt = std.fmt.bufPrint(&mbuf, "Close tab and terminate all {d} active panes?", .{tab.paneCount()}) catch "Close tab with active panes?";
                var wmsg: [200:0]u16 = undefined;
                const wn = std.unicode.utf8ToUtf16Le(&wmsg, txt) catch 0;
                wmsg[wn] = 0;
                const cap_w = std.unicode.utf8ToUtf16LeStringLiteral("Confirm Close Tab");
                if (win32.MessageBoxW(self.hwnd, @ptrCast(&wmsg), cap_w, win32.MB_YESNO | win32.MB_ICONWARNING | win32.MB_DEFBUTTON2) != win32.IDYES) {
                    return;
                }
            }
        }
        const old_sid: ?u64 = if (self.tabs.activeSession()) |os| os.id else null;
        if (self.tabs.active_tab_id == tab_id) {
            if (self.tabs.activeSession()) |os| self.metrics.snapshotSessionTelemetry(os);
        }
        const outcome = self.tabs.closeTab(tab_id);
        if (outcome == .not_found) return;
        self.hovered_tab_id = 0;
        self.hovered_close_tab_id = 0;
        self.pruneTransientPaneState();
        if (outcome == .closed_last_tab) {
            self.clearTransientPaneState();
            self.exit_requested.store(true, .release);
            if (self.hwnd != null) _ = win32.DestroyWindow(self.hwnd);
            return;
        }
        self.recomputeAllTabLayouts(true);
        const surviving_old = if (old_sid) |oid| self.tabs.findSessionById(oid) else null;
        self.switchFocusTransition(surviving_old, self.tabs.activeSession());
    }

    fn closeFocusedPaneInteractive(self: *App, allow_confirm: bool) void {
        const at = self.tabs.activeTab() orelse return;
        const pane_id = at.active_pane_id;
        if (at.paneCount() == 1) {
            self.closeTabInteractive(at.id, allow_confirm);
            return;
        }
        const old_sid: ?u64 = if (self.tabs.activeSession()) |os| os.id else null;
        if (allow_confirm and self.cfg.confirm_close_busy and self.test_script_path == null and self.hwnd != null) {
            if (self.tabs.findSessionById(old_sid orelse 0)) |os| {
                if (!os.child_exited and !os.init_failed and !self.cfg.exit_on_child_exit) {
                    const cap_w = std.unicode.utf8ToUtf16LeStringLiteral("Confirm Close Pane");
                    const msg_w = std.unicode.utf8ToUtf16LeStringLiteral("Close active pane and terminate its running process?");
                    if (win32.MessageBoxW(self.hwnd, msg_w, cap_w, win32.MB_YESNO | win32.MB_ICONWARNING | win32.MB_DEFBUTTON2) != win32.IDYES) {
                        return;
                    }
                }
            }
        }
        if (self.tabs.activeSession()) |os| self.metrics.snapshotSessionTelemetry(os);
        const outcome = self.tabs.closePane(pane_id);
        if (outcome == .not_found) return;
        self.pruneTransientPaneState();
        if (outcome == .closed_last_tab) {
            self.clearTransientPaneState();
            self.exit_requested.store(true, .release);
            if (self.hwnd != null) _ = win32.DestroyWindow(self.hwnd);
            return;
        }
        self.recomputeAllTabLayouts(true);
        const surviving_old = if (old_sid) |oid| self.tabs.findSessionById(oid) else null;
        self.switchFocusTransition(surviving_old, self.tabs.activeSession());
    }

    pub fn confirmWindowClose(self: *App, hwnd: win32.HWND) bool {
        if (self.test_script_path != null or !self.cfg.confirm_close_busy or hwnd == null) return true;
        if (self.tabs.tabs.items.len <= 1 and (if (self.tabs.activeTabConst()) |at| at.paneCount() <= 1 else true)) {
            return true;
        }
        var active_children: usize = 0;
        for (self.tabs.sessions.items) |s| {
            if (!s.child_exited and !s.init_failed) active_children += 1;
        }
        if (active_children <= 1) return true;

        var mbuf: [192]u8 = undefined;
        const txt = std.fmt.bufPrint(&mbuf, "Close window and terminate {d} running terminal sessions across {d} tabs?", .{ active_children, self.tabs.tabs.items.len }) catch "Close all terminal sessions?";
        var wmsg: [200:0]u16 = undefined;
        const wn = std.unicode.utf8ToUtf16Le(&wmsg, txt) catch 0;
        wmsg[wn] = 0;
        const cap_w = std.unicode.utf8ToUtf16LeStringLiteral("Confirm Window Close");
        return win32.MessageBoxW(hwnd, @ptrCast(&wmsg), cap_w, win32.MB_YESNO | win32.MB_ICONWARNING | win32.MB_DEFBUTTON2) == win32.IDYES;
    }

    pub fn isPointInTitlebarTabs(self: *const App, px: i32, py: i32) bool {
        if (self.last_tab_strip_rect == null) return false;
        if (self.cfg.effectiveTabPlacement() != .titlebar or !self.cfg.showTitleBar()) return false;
        for (self.tabs.tabs.items) |t| {
            if (t.tab_rect.contains(px, py)) return true;
        }
        return false;
    }

    pub fn onSetCursor(self: *const App, hwnd: win32.HWND) bool {
        if (self.dragging_split_id != null or self.hovered_split_id != null) {
            const sid = self.dragging_split_id orelse self.hovered_split_id.?;
            if (self.tabs.activeTabConst()) |at| {
                if (@constCast(at.root).findBranch(sid)) |b| {
                    const cid = if (b.axis == .vertical) win32.IDC_SIZEWE else win32.IDC_SIZENS;
                    _ = win32.SetCursor(win32.LoadCursorW(null, cid));
                    _ = hwnd;
                    return true;
                }
            }
        }
        return false;
    }

    // ---- Window message callbacks ----

    pub fn onNcMouseMove(self: *App, hwnd: win32.HWND, sx: i32, sy: i32) void {
        self.metrics.diag_ncmousemove_count += 1;
        var pt: win32.POINT = .{ .x = sx, .y = sy };
        _ = win32.ScreenToClient(hwnd, &pt);
        const btn = window.hitTestButton(self.dpi, self.client_w, &self.cfg, pt.x, pt.y);
        if (btn != self.hovered_btn) {
            self.hovered_btn = btn;
            self.metrics.diag_hover_renders += 1;
            self.needs_render = true;
            _ = win32.InvalidateRect(hwnd, null, 0);
        }
        if (btn != .none) {
            var tme: win32.TRACKMOUSEEVENT = .{
                .dwFlags = win32.TME_NONCLIENT | win32.TME_LEAVE,
                .hwndTrack = hwnd,
            };
            _ = win32.TrackMouseEvent(&tme);
        }
    }

    pub fn onNcMouseLeave(self: *App, hwnd: win32.HWND) void {
        if (self.hovered_btn != .none or self.pressed_btn != .none) {
            self.hovered_btn = .none;
            self.pressed_btn = .none;
            self.needs_render = true;
            _ = win32.InvalidateRect(hwnd, null, 0);
        }
    }

    pub fn onNcButtonDown(self: *App, btn: renderer_mod.WindowBtn) void {
        self.pressed_btn = btn;
        self.needs_render = true;
    }

    pub fn onNcButtonUp(self: *App, hwnd: win32.HWND, btn: renderer_mod.WindowBtn) bool {
        if (self.pressed_btn == .none) return false;
        const matched = (self.pressed_btn == btn);
        self.pressed_btn = .none;
        self.needs_render = true;
        if (matched) {
            switch (btn) {
                .min => _ = win32.PostMessageW(hwnd, win32.WM_SYSCOMMAND, win32.SC_MINIMIZE, 0),
                .max => _ = win32.PostMessageW(hwnd, win32.WM_SYSCOMMAND, if (win32.IsZoomed(hwnd) != 0) win32.SC_RESTORE else win32.SC_MAXIMIZE, 0),
                .close => _ = win32.PostMessageW(hwnd, win32.WM_CLOSE, 0, 0),
                .none => {},
            }
        }
        return true;
    }

    pub fn onExitSizeMove(self: *App) void {
        self.in_size_move = false;
        if (self.pending_resize) {
            self.needs_render = true;
            self.renderFrame(true, false, true);
        }
    }

    pub fn onSize(self: *App, hwnd: win32.HWND, minimized: bool, new_w: u32, new_h: u32) void {
        if (self.modal_kind == .paste_review) self.renderer.modal_rects.visible = false;
        if (minimized) {
            self.is_minimized = true;
            self.pending_tab_switch_qpc = 0;
            if (self.renderer.gfx) |g| bridge.ce_gfx_trim(g);
            return;
        }
        const was_min = self.is_minimized;
        self.is_minimized = false;
        self.client_w = new_w;
        self.client_h = new_h;
        self.pending_resize = true;
        self.needs_render = true;
        if (was_min) {
            for (self.tabs.sessions.items) |s| s.grid_dirty.store(true, .release);
        }
        _ = win32.InvalidateRect(hwnd, null, 0);
    }

    pub fn onDpiChanged(self: *App, hwnd: win32.HWND, new_dpi: u32, suggested: *const win32.RECT) void {
        if (self.modal_kind == .paste_review) self.renderer.modal_rects.visible = false;
        if (new_dpi >= 96 and new_dpi != self.dpi) {
            self.dpi = new_dpi;
            self.renderer.resolveFontsForDpi(new_dpi, &self.cfg) catch {};
            for (self.tabs.sessions.items) |s| s.grid_dirty.store(true, .release);
            self.recomputeAllTabLayouts(true);
            self.needs_render = true;
        }
        _ = win32.SetWindowPos(
            hwnd,
            null,
            suggested.left,
            suggested.top,
            suggested.right - suggested.left,
            suggested.bottom - suggested.top,
            win32.SWP_NOZORDER | win32.SWP_NOACTIVATE,
        );
    }

    pub fn onActivate(self: *App, hwnd: win32.HWND, now_active: bool) void {
        self.pending_high_surrogate = null;
        const as = self.tabs.activeSession();
        if (!now_active) {
            if (self.modal_kind == .paste_review) self.closeModalOverlay();
            @memset(&self.suppressed_keyups, false);
            if (self.modal_kind == .action_palette) self.closeModalOverlay();
            if (as) |s| keyboard.releaseHeldModifiers(s);
            if (self.selecting or self.dragging_split_id != null or self.dragging_tab_id != 0) {
                self.selecting = false;
                self.dragging_split_id = null;
                self.dragging_tab_id = 0;
                _ = win32.ReleaseCapture();
            }
            if (self.ime_comp_len != 0 or self.ime_cursor_pos != 0) {
                self.cancelImeComposition();
                self.ime_comp_len = 0;
                self.ime_cursor_pos = 0;
                if (as) |s| s.grid_dirty.store(true, .release);
            }
        }
        if (as) |s| keyboard.encodeAndSendFocusEvent(s, now_active);
        if (self.is_active != now_active) {
            self.is_active = now_active;
            if (as) |s| s.grid_dirty.store(true, .release);
            self.needs_render = true;
            _ = win32.InvalidateRect(hwnd, null, 0);
        }
    }

    pub fn onSettingChange(self: *App, hwnd: win32.HWND) void {
        self.renderer.updateEnvironmentAndBackdrop(hwnd, &self.cfg);
        for (self.tabs.sessions.items) |s| s.grid_dirty.store(true, .release);
        self.needs_render = true;
        _ = win32.InvalidateRect(hwnd, null, 0);
    }

    pub fn onOcclusion(self: *App, hwnd: win32.HWND) void {
        const g = self.renderer.gfx orelse return;
        const test_hr = bridge.ce_gfx_test_occlusion(g);
        const now_occluded = (test_hr == win32.DXGI_STATUS_OCCLUDED);
        if (self.is_occluded and !now_occluded) {
            self.is_occluded = false;
            self.needs_render = true;
            _ = win32.InvalidateRect(hwnd, null, 0);
        } else {
            self.is_occluded = now_occluded;
        }
    }

    pub fn onVtWake(self: *App, session_id: u64) void {
        if (session_id == 0) {
            self.processPendingScriptRequest();
            return;
        }
        const sess = self.tabs.findSessionById(session_id) orelse return;
        sess.wake_pending.store(false, .release);

        const bc = sess.bell_counter.load(.acquire);
        const is_vis = self.tabs.isSessionVisible(session_id);

        if (bc != sess.bell_seen) {
            sess.bell_seen = bc;
            if (is_vis) {
                switch (self.cfg.bell_mode) {
                    .none => {},
                    .system => _ = win32.MessageBeep(0),
                    .visual => {
                        var now: i64 = 0;
                        _ = win32.QueryPerformanceCounter(&now);
                        const dur_qpc = @divTrunc(self.metrics.qpc_hz * @as(i64, @intCast(self.cfg.bell_duration_ms)), 1000);
                        self.renderer.bell_flash_until_qpc = now + @max(1, dur_qpc);
                        if (self.hwnd != null) {
                            _ = win32.SetTimer(self.hwnd, VISUAL_BELL_TIMER_ID, self.cfg.bell_duration_ms + 15, null);
                        }
                        self.needs_render = true;
                    },
                }
            } else {
                sess.has_unread = true;
            }
        }

        if (is_vis) {
            if (sess.grid_dirty.load(.acquire) or (self.search_open and sess.search_dirty.load(.acquire))) {
                self.needs_render = true;
            }
            if (!sess.child_exited and !sess.init_failed) {
                sess.activity_state = .output_active;
            }
        } else {
            // Fair background handling: update activity/unread without rendering hidden tab frames on every burst
            const was_unread = sess.has_unread;
            const was_active = (sess.activity_state == .output_active);
            if (!sess.child_exited and !sess.init_failed) {
                sess.activity_state = .output_active;
            }
            if (sess.has_received_output.load(.acquire)) {
                sess.has_unread = true;
            }
            if (self.search_open and self.search_scope == .window and sess.search_dirty.load(.acquire)) {
                self.needs_render = true;
            } else if ((!was_unread or !was_active) and self.last_tab_strip_rect != null) {
                self.needs_render = true;
            }
        }
        if (self.cfg.show_activity_indicators and !self.activity_timer_armed and self.hwnd != null) {
            self.activity_timer_armed = true;
            _ = win32.SetTimer(self.hwnd, ACTIVITY_TIMER_ID, self.cfg.activity_cooldown_ms + 30, null);
        }
    }

    pub fn onChildExit(self: *App, hwnd: win32.HWND, session_id: u64, exit_code: u32) void {
        const sess = self.tabs.findSessionById(session_id) orelse return;
        sess.child_exited = true;
        sess.child_exit_code = exit_code;
        sess.activity_state = .exited;

        var msg_buf: [256]u8 = undefined;
        const txt = std.fmt.bufPrint(&msg_buf, "{s} [exited {d}]", .{ sess.profileName(), exit_code }) catch "terminal [exited]";
        sess.mutex.lock();
        sess.setSanitizedTitleUtf8(txt);
        sess.mutex.unlock();

        if (self.cfg.exit_on_child_exit) {
            self.metrics.snapshotSessionTelemetry(sess);
            const old_active_id: ?u64 = if (self.tabs.activeSession()) |os| os.id else null;
            var did_close = false;
            if (self.tabs.findTabContainingSession(session_id)) |ti| {
                const tab = &self.tabs.tabs.items[ti];
                if (tab.root.findLeafBySession(session_id)) |l| {
                    if (tab.paneCount() == 1) {
                        const res = self.tabs.closeTab(tab.id);
                        did_close = true;
                        if (res == .closed_last_tab) {
                            self.clearTransientPaneState();
                            self.exit_requested.store(true, .release);
                            if (hwnd != null) _ = win32.PostMessageW(hwnd, win32.WM_CLOSE, 0, 0);
                            return;
                        }
                    } else {
                        const was_active_tab = (tab.id == self.tabs.active_tab_id);
                        if (was_active_tab) {
                            _ = self.tabs.closePane(l.pane_id);
                        } else {
                            const saved = self.tabs.active_tab_id;
                            self.tabs.active_tab_id = tab.id;
                            _ = self.tabs.closePane(l.pane_id);
                            self.tabs.active_tab_id = saved;
                        }
                        did_close = true;
                    }
                    self.recomputeAllTabLayouts(true);
                }
            }
            if (did_close) {
                self.pruneTransientPaneState();
                const surviving_old = if (old_active_id) |oid| self.tabs.findSessionById(oid) else null;
                self.switchFocusTransition(surviving_old, self.tabs.activeSession());
            }
        }
        self.needs_render = true;
        if (hwnd != null) _ = win32.InvalidateRect(hwnd, null, 0);
    }

    pub fn onCursorTimer(self: *App, hwnd: win32.HWND, timer_id: usize) void {
        if (timer_id == CAPTURE_TIMER_ID) {
            var now: i64 = 0;
            _ = win32.QueryPerformanceCounter(&now);
            var recording = false;
            for (self.tabs.sessions.items) |session| {
                session.mutex.lock();
                if (session.raw_capture) |capture| {
                    if (capture.expire(now)) self.needs_render = true;
                    recording = recording or capture.recording;
                }
                session.mutex.unlock();
            }
            if (!recording) _ = win32.KillTimer(hwnd, CAPTURE_TIMER_ID);
            return;
        }
        if (timer_id == WORKSPACE_STARTUP_TIMER_ID) {
            self.pollWorkspaceStartups();
            return;
        }
        if (timer_id == RECOVERY_TIMER_ID) {
            _ = win32.KillTimer(hwnd, RECOVERY_TIMER_ID);
            if (!self.recovery_pending or self.exit_requested.load(.acquire)) return;
            self.recovery_pending = false;
            self.attemptDeviceRecovery();
            return;
        }
        if (comptime @import("graphics/store.zig").available) {
            if (timer_id == GRAPHICS_EXPIRY_TIMER_ID) {
                const now = win32.GetTickCount64();
                for (self.tabs.sessions.items) |s| {
                    s.mutex.lock();
                    if (s.graphics_store) |store| store.expire(now);
                    s.mutex.unlock();
                }
                return;
            }
        }
        if (timer_id == VISUAL_BELL_TIMER_ID) {
            self.renderer.bell_flash_until_qpc = 0;
            _ = win32.KillTimer(hwnd, VISUAL_BELL_TIMER_ID);
            self.needs_render = true;
            _ = win32.InvalidateRect(hwnd, null, 0);
            return;
        }
        if (timer_id == ACTIVITY_TIMER_ID) {
            var now: i64 = 0;
            _ = win32.QueryPerformanceCounter(&now);
            const cooldown_qpc = @divTrunc(self.metrics.qpc_hz * @as(i64, @intCast(self.cfg.activity_cooldown_ms)), 1000);
            var any_still_hot = false;
            for (self.tabs.sessions.items) |s| {
                const last_qpc = s.last_output_qpc.load(.acquire);
                if (last_qpc != 0 and (now - last_qpc) <= cooldown_qpc) {
                    any_still_hot = true;
                } else if (s.activity_state == .output_active) {
                    s.activity_state = if (s.has_unread) .unread_output else .running_idle;
                }
            }
            if (!any_still_hot) {
                self.activity_timer_armed = false;
                _ = win32.KillTimer(hwnd, ACTIVITY_TIMER_ID);
            }
            self.needs_render = true;
            _ = win32.InvalidateRect(hwnd, null, 0);
            return;
        }
        if (timer_id == STATUS_BANNER_TIMER_ID) {
            self.status_banner_len = 0;
            self.status_banner_until_qpc = 0;
            _ = win32.KillTimer(hwnd, STATUS_BANNER_TIMER_ID);
            self.needs_render = true;
            _ = win32.InvalidateRect(hwnd, null, 0);
            return;
        }
        if (self.cfg.cursor_blink and self.is_active and !self.is_minimized) {
            self.renderer.cursor_blink_on = !self.renderer.cursor_blink_on;
            if (self.tabs.activeSession()) |s| s.grid_dirty.store(true, .release);
            self.needs_render = true;
            _ = win32.InvalidateRect(hwnd, null, 0);
        }
    }

    fn adjustFontZoom(self: *App, delta_pt: ?f32) void {
        const next_sz = if (delta_pt) |d|
            std.math.clamp(self.cfg.font_size + d, 6.0, 48.0)
        else
            self.cfg.base_font_size;
        if (@abs(next_sz - self.cfg.font_size) < 0.01) return;
        self.cfg.font_size = next_sz;
        self.renderer.resolveFontsForDpi(self.dpi, &self.cfg) catch return;
        for (self.tabs.sessions.items) |s| s.grid_dirty.store(true, .release);
        self.recomputeAllTabLayouts(true);
        self.needs_render = true;
        if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    fn adjustOpacity(self: *App, delta: ?f32) void {
        const next_op = if (delta) |d|
            std.math.clamp(self.cfg.background_opacity + d, 0.10, 1.0)
        else
            self.cfg.base_background_opacity;
        if (@abs(next_op - self.cfg.background_opacity) < 0.005) return;
        const was_opaque = self.renderer.effectiveOpaque(&self.cfg);
        self.cfg.background_opacity = next_op;
        if (was_opaque != self.renderer.effectiveOpaque(&self.cfg)) {
            for (self.tabs.sessions.items) |s| s.grid_dirty.store(true, .release);
        }
        self.needs_render = true;
        if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    fn toggleFullscreen(self: *App) void {
        if (self.hwnd == null) return;
        if (!self.is_fullscreen) {
            self.saved_placement = .{ .length = @sizeOf(win32.WINDOWPLACEMENT) };
            _ = win32.GetWindowPlacement(self.hwnd, &self.saved_placement);
            self.saved_style = win32.GetWindowLongPtrW(self.hwnd, win32.GWL_STYLE);

            const mon = win32.MonitorFromWindow(self.hwnd, win32.MONITOR_DEFAULTTONEAREST);
            var mi: win32.MONITORINFO = .{};
            if (win32.GetMonitorInfoW(mon, &mi) != 0) {
                const new_style = (self.saved_style & ~@as(isize, @intCast(win32.WS_OVERLAPPEDWINDOW))) | @as(isize, @intCast(win32.WS_POPUP | win32.WS_VISIBLE));
                _ = win32.SetWindowLongPtrW(self.hwnd, win32.GWL_STYLE, new_style);
                _ = win32.SetWindowPos(
                    self.hwnd,
                    null,
                    mi.rcMonitor.left,
                    mi.rcMonitor.top,
                    mi.rcMonitor.right - mi.rcMonitor.left,
                    mi.rcMonitor.bottom - mi.rcMonitor.top,
                    win32.SWP_NOZORDER | win32.SWP_FRAMECHANGED | win32.SWP_NOOWNERZORDER,
                );
                self.is_fullscreen = true;
            }
        } else {
            const restored_style = if (self.saved_style != 0) self.saved_style else @as(isize, @intCast(win32.WS_OVERLAPPEDWINDOW | win32.WS_VISIBLE));
            _ = win32.SetWindowLongPtrW(self.hwnd, win32.GWL_STYLE, restored_style);
            _ = win32.SetWindowPlacement(self.hwnd, &self.saved_placement);
            _ = win32.SetWindowPos(
                self.hwnd,
                null,
                0,
                0,
                0,
                0,
                win32.SWP_NOMOVE | win32.SWP_NOSIZE | win32.SWP_NOZORDER | win32.SWP_NOOWNERZORDER | win32.SWP_FRAMECHANGED,
            );
            self.is_fullscreen = false;
        }
        self.pending_resize = true;
        self.needs_render = true;
        _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    fn spawnNewWindow(self: *App) void {
        self.spawnNewWindowWithOptions(null, null);
    }

    fn spawnNewWindowWithOptions(self: *App, profile_opt: ?[]const u8, cwd_opt: ?[]const u8) void {
        var exe_w: [512]u16 = undefined;
        const n = win32.GetModuleFileNameW(null, &exe_w, @intCast(exe_w.len));
        if (n == 0 or n >= exe_w.len) return;
        const exe_utf8 = std.unicode.utf16LeToUtf8Alloc(self.allocator, exe_w[0..n]) catch return;
        defer self.allocator.free(exe_utf8);

        var cmd_list = std.ArrayList(u8).empty;
        defer cmd_list.deinit(self.allocator);
        profiles.appendWin32QuotedArg(self.allocator, &cmd_list, exe_utf8) catch return;
        if (self.has_explicit_cfg and self.config_path_len > 0) {
            cmd_list.appendSlice(self.allocator, " --config ") catch return;
            profiles.appendWin32QuotedArg(self.allocator, &cmd_list, self.config_path_buf[0..self.config_path_len]) catch return;
        } else if (self.skip_user_config) {
            cmd_list.appendSlice(self.allocator, " --no-config") catch return;
        }
        if (profile_opt) |prof| {
            if (prof.len > 0) {
                cmd_list.appendSlice(self.allocator, " --profile ") catch return;
                profiles.appendWin32QuotedArg(self.allocator, &cmd_list, prof) catch return;
            }
        }
        if (cwd_opt) |dir| {
            if (dir.len > 0) {
                cmd_list.appendSlice(self.allocator, " --cwd ") catch return;
                profiles.appendWin32QuotedArg(self.allocator, &cmd_list, dir) catch return;
            }
        }
        const cmd_w = std.unicode.utf8ToUtf16LeAllocZ(self.allocator, cmd_list.items) catch return;
        defer self.allocator.free(cmd_w);

        var si_ex: win32.STARTUPINFOEXW = .{
            .StartupInfo = .{ .cb = @sizeOf(win32.STARTUPINFOW) },
            .lpAttributeList = null,
        };
        var pi: win32.PROCESS_INFORMATION = std.mem.zeroes(win32.PROCESS_INFORMATION);
        if (win32.CreateProcessW(null, cmd_w.ptr, null, null, 0, 0, null, null, &si_ex, &pi) != 0) {
            _ = win32.CloseHandle(pi.hThread);
            _ = win32.CloseHandle(pi.hProcess);
        }
    }

    pub fn reloadConfigAtomic(self: *App) void {
        if (self.modal_kind == .paste_review) self.closeModalOverlay();
        var cand = schema.Config.initDefault();
        var diag: schema.DiagnosticReport = .{};
        var pbuf: [512]u8 = undefined;
        var plen: usize = 0;

        const explicit_opt: ?[]const u8 = if (self.has_explicit_cfg and self.config_path_len > 0)
            self.config_path_buf[0..self.config_path_len]
        else
            null;

        toml_loader.loadStartupConfig(
            self.allocator,
            self.io,
            explicit_opt,
            self.skip_user_config,
            &cand,
            &diag,
            &pbuf,
            &plen,
        );

        if (diag.hasErrors()) {
            self.reload_error_count += 1;
            win32.writeConsoleUtf8(true, "[reload_config] error in updated config; preserved active configuration.\n");
            return;
        }

        const prev = self.cfg;
        var needs_restart = false;
        if (!std.mem.eql(u8, prev.defaultProfile(), cand.defaultProfile()) or
            prev.conpty_backend != cand.conpty_backend or
            prev.scrollback_lines != cand.scrollback_lines)
        {
            needs_restart = true;
        }

        // Preserve temporary runtime zoom / opacity / focus overrides if disk base value did not change
        if (@abs(prev.font_size - prev.base_font_size) > 0.01 and @abs(cand.font_size - prev.base_font_size) < 0.01) {
            cand.font_size = prev.font_size;
        }
        if (@abs(prev.background_opacity - prev.base_background_opacity) > 0.005 and @abs(cand.background_opacity - prev.base_background_opacity) < 0.005) {
            cand.background_opacity = prev.background_opacity;
        }
        if (prev.focus_mode != self.base_focus_mode and cand.focus_mode == self.base_focus_mode) {
            cand.focus_mode = prev.focus_mode;
        } else {
            self.base_focus_mode = cand.focus_mode;
        }

        const font_changed = !std.mem.eql(u8, prev.fontFamily(), cand.fontFamily()) or
            prev.font_weight != cand.font_weight or
            prev.cell_spacing_x != cand.cell_spacing_x or
            prev.cell_spacing_y != cand.cell_spacing_y or
            @abs(prev.font_size - cand.font_size) > 0.01 or
            ((prev.fontFallback() == null) != (cand.fontFallback() == null)) or
            (prev.fontFallback() != null and cand.fontFallback() != null and !std.mem.eql(u8, prev.fontFallback().?, cand.fontFallback().?));

        const chrome_changed = (prev.showTitleBar() != cand.showTitleBar()) or
            (prev.padding_x != cand.padding_x) or
            (prev.padding_y != cand.padding_y) or
            (prev.title_bar_height != cand.title_bar_height) or
            (prev.tab_visibility != cand.tab_visibility) or
            (prev.tab_placement != cand.tab_placement) or
            (prev.tab_strip_height != cand.tab_strip_height) or
            (prev.tab_max_width != cand.tab_max_width) or
            (prev.pane_splitter_width != cand.pane_splitter_width) or
            (prev.pane_min_cols != cand.pane_min_cols) or
            (prev.pane_min_rows != cand.pane_min_rows);

        const backdrop_changed = (prev.backdrop_mode != cand.backdrop_mode) or
            (prev.opaque_fallback != cand.opaque_fallback);

        const blink_changed = (prev.cursor_blink != cand.cursor_blink);

        schema.setSlice(&cand.diag_out_buf, &cand.diag_out_len, prev.diagOut() orelse "");
        cand.exit_on_child_exit = prev.exit_on_child_exit;
        cand.graphics_enabled = cand.graphics_enabled and prev.graphics_enabled;
        cand.graphics_kitty = cand.graphics_kitty and prev.graphics_kitty;
        cand.graphics_iterm2 = cand.graphics_iterm2 and prev.graphics_iterm2;
        cand.graphics_session_cpu_mib = prev.graphics_session_cpu_mib;
        cand.graphics_session_gpu_mib = prev.graphics_session_gpu_mib;
        cand.graphics_process_cpu_mib = prev.graphics_process_cpu_mib;
        cand.graphics_process_gpu_mib = prev.graphics_process_gpu_mib;

        self.cfg = cand;
        for (self.tabs.sessions.items) |s| {
            s.applyRuntimeConfig(self.cfg);
        }

        if (font_changed) {
            self.renderer.resolveFontsForDpi(self.dpi, &self.cfg) catch {};
        }
        if (backdrop_changed) {
            self.renderer.updateEnvironmentAndBackdrop(self.hwnd, &self.cfg);
        }
        if (blink_changed and self.hwnd != null) {
            if (self.cfg.cursor_blink) {
                _ = win32.SetTimer(self.hwnd, window.CURSOR_TIMER_ID, 530, null);
            } else {
                _ = win32.KillTimer(self.hwnd, window.CURSOR_TIMER_ID);
                self.renderer.cursor_blink_on = true;
            }
        }
        if (font_changed or chrome_changed) {
            self.recomputeAllTabLayouts(true);
        }
        if (self.hwnd != null and prev.desktop_file_drop != self.cfg.desktop_file_drop) {
            win32.DragAcceptFiles(self.hwnd, if (self.cfg.desktop_file_drop) 1 else 0);
        }
        self.needs_render = true;
        if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);

        self.reload_success_count += 1;
        if (needs_restart) {
            win32.writeConsoleUtf8(false, "[reload_config] applied runtime changes across active sessions; profile/conpty/scrollback apply to new sessions.\n");
        }
    }

    fn handleCommandAction(self: *App, sess: *Session, act: schema.actions.ActionId, test_clipboard_sink: ?selection.ClipboardSink) bool {
        switch (act) {
            .command_previous => {
                _ = sess.scrollToCommand(-1);
                self.needs_render = true;
            },
            .command_next => {
                _ = sess.scrollToCommand(1);
                self.needs_render = true;
            },
            .command_latest => {
                _ = sess.scrollToCommand(std.math.maxInt(isize));
                self.needs_render = true;
            },
            .select_command_output, .select_command_block => {
                const selected = if (act == .select_command_output)
                    selection.selectCurrentCommandOutput(sess)
                else
                    selection.selectCurrentCommandBlock(sess);
                if (selected) {
                    self.needs_render = true;
                    self.selecting = false;
                    self.sel_session_id = sess.id;
                    self.sel_pane_id = if (self.tabs.activeTab()) |tab| tab.active_pane_id else 0;
                    self.sel_anchor = null;
                }
            },
            .copy_command_output => {
                if (test_clipboard_sink) |sink| {
                    _ = selection.copyCurrentCommandOutputWithSink(sess, sink);
                } else {
                    _ = selection.copyCurrentCommandOutputToClipboard(sess, self.hwnd);
                }
            },
            .copy_command_text => {
                if (test_clipboard_sink) |sink| {
                    _ = selection.copyCurrentCommandTextWithSink(sess, sink);
                } else {
                    _ = selection.copyCurrentCommandTextToClipboard(sess, self.hwnd);
                }
            },
            .export_command_output, .export_command_block => {
                const command_id = selection.currentCommandId(sess) orelse {
                    self.setStatusBanner("Command output is unavailable");
                    return true;
                };
                self.exportCommandToDialog(sess.id, command_id, if (act == .export_command_block) .block else .output);
            },
            .compare_command_outputs => {
                if (self.modal_kind == .command_history) {
                    self.compareHistorySelection();
                } else {
                    self.openCommandHistory();
                    self.setStatusBanner("Select a command, mark it with Ctrl+Alt+Shift+A, then select a second and compare");
                }
            },
            .inspect_history_selection, .toggle_history_bookmarks, .toggle_history_output_preview, .mark_history_compare_anchor, .edit_history_bookmark_label => self.handleHistoryAction(act),
            .bookmark_current_view => {
                if (sess.createBookmarkAtViewport("")) |id| {
                    _ = id;
                    self.setStatusBanner("Bookmark added");
                }
            },
            .bookmark_current_command => {
                if (selection.createBookmarkAtCurrentCommand(sess, "") != null) self.setStatusBanner("Command bookmarked");
            },
            .bookmark_previous => {
                if (sess.navigateBookmark(.previous)) self.needs_render = true;
            },
            .bookmark_next => {
                if (sess.navigateBookmark(.next)) self.needs_render = true;
            },
            .open_command_history => self.openCommandHistory(),
            .remove_bookmark => {
                if (sess.removeCurrentBookmark()) self.setStatusBanner("Bookmark removed");
            },
            else => return false,
        }
        return true;
    }

    pub fn handleAction(self: *App, act: schema.actions.ActionId) void {
        if (self.native_modal_active or self.exit_requested.load(.acquire)) return;
        if (self.modal_kind == .paste_review) switch (act) {
            .paste, .font_increase, .font_decrease, .font_reset, .reload_config => {},
            else => self.closeModalOverlay(),
        };
        const sess = self.tabs.activeSession();
        if (sess) |s| {
            if (self.handleCommandAction(s, act, null)) return;
        }
        switch (act) {
            .none, .command_previous, .command_next, .command_latest, .select_command_output, .copy_command_output, .copy_command_text, .select_command_block, .export_command_output, .export_command_block, .compare_command_outputs, .inspect_history_selection, .toggle_history_bookmarks, .toggle_history_output_preview, .mark_history_compare_anchor, .edit_history_bookmark_label, .bookmark_current_view, .bookmark_current_command, .bookmark_previous, .bookmark_next, .remove_bookmark, .open_command_history => {},
            .toggle_inspector => self.toggleProtocolInspector(),
            .open_action_palette => self.openActionPalette(),
            .toggle_metrics => self.toggleMetricsInspector(),
            .export_metrics => self.exportMetricsToDialog(),
            .copy_diagnostic_report => self.copyDiagnosticReport(),
            .start_capture => if (sess) |s| {
                s.startRawCapture(@intCast(@max(1, self.metrics.qpc_hz))) catch {
                    self.setStatusBanner("Capture already held or unavailable; save/discard first");
                    return;
                };
                if (self.hwnd != null and win32.SetTimer(self.hwnd, CAPTURE_TIMER_ID, 250, null) == 0) {
                    s.discardRawCapture();
                    self.setStatusBanner("Capture timer unavailable; capture cancelled");
                    return;
                }
                self.setStatusBanner("RAW OUTPUT CAPTURE ON: sensitive content, 512 KiB / 4096 events / 60 s limit");
            },
            .stop_capture => if (sess) |s| {
                s.stopRawCapture();
                self.setStatusBanner("Capture stopped; save or discard it explicitly");
            },
            .save_capture => if (sess) |s| self.saveRawCaptureToDialog(s.id),
            .discard_capture => if (sess) |s| {
                s.discardRawCapture();
                self.setStatusBanner("Raw capture discarded");
            },
            .save_workspace => self.saveWorkspaceToDialog(),
            .open_workspace_manager => self.openWorkspaceManager(),
            .choose_profile, .new_tab_with_profile => self.openProfileChooserModal(.new_tab),
            .split_with_profile => self.openProfileChooserModal(.split_v),
            .new_window_with_profile => self.openProfileChooserModal(.new_window),
            .open_equivalent_directory => self.openProfileChooserModal(.equivalent_dir),
            .inspect_environment => self.openEnvInspectorModal(),
            .refresh_discovered_profiles => self.refreshDiscoveredProfilesAction(),
            .copy_current_directory => self.copyActiveCwdOrSelection(.copy_raw_cwd),
            .copy_path_as_windows => self.copyActiveCwdOrSelection(.windows),
            .copy_path_as_wsl => self.copyActiveCwdOrSelection(.wsl),
            .copy_path_as_posix => self.copyActiveCwdOrSelection(.posix),
            .insert_path => self.insertPickedFileIntoActiveSession(),
            .open_current_directory_in_explorer => self.openActiveDirectoryInExplorer(),
            .open_selected_hyperlink => self.openSelectedHyperlinkSafe(),
            .find => self.openSearchOverlay(),
            .find_next => {
                if (!self.search_open) {
                    self.openSearchOverlay();
                } else {
                    self.stepSearchGlobal(true);
                }
            },
            .find_previous => {
                if (!self.search_open) {
                    self.openSearchOverlay();
                } else {
                    self.stepSearchGlobal(false);
                }
            },
            .close_search => self.closeSearchOverlay(),
            .toggle_search_case => {
                self.search_case_sensitive = !self.search_case_sensitive;
                if (self.search_open) self.executeSearchAcrossScope(true);
                self.needs_render = true;
            },
            .toggle_search_regex => {
                self.search_regex = !self.search_regex;
                if (self.search_open) self.executeSearchAcrossScope(true);
                self.needs_render = true;
            },
            .toggle_search_scope => {
                self.search_scope = self.search_scope.next();
                if (self.search_open) self.executeSearchAcrossScope(true);
                self.needs_render = true;
            },
            .copy => {
                if (sess) |s| {
                    if (selection.copySelectionToClipboard(s, self.hwnd)) {
                        selection.clearSelection(s);
                        self.selecting = false;
                        self.sel_session_id = 0;
                        self.sel_pane_id = 0;
                        self.sel_anchor = null;
                        self.needs_render = true;
                    }
                }
            },
            .paste => {
                if (sess) |s| self.pasteFromClipboardChecked(s.id);
            },
            .font_increase => self.adjustFontZoom(1.0),
            .font_decrease => self.adjustFontZoom(-1.0),
            .font_reset => self.adjustFontZoom(null),
            .opacity_increase => self.adjustOpacity(0.05),
            .opacity_decrease => self.adjustOpacity(-0.05),
            .opacity_reset => self.adjustOpacity(null),
            .reload_config => self.reloadConfigAtomic(),
            .toggle_focus_mode => {
                self.cfg.focus_mode = !self.cfg.focus_mode;
                self.recomputeAllTabLayouts(true);
                self.needs_render = true;
                if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
            },
            .toggle_fullscreen => self.toggleFullscreen(),
            .toggle_tab_bar => {
                self.runtime_tab_bar_hidden = !self.runtime_tab_bar_hidden;
                self.recomputeAllTabLayouts(true);
                self.needs_render = true;
                if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
            },
            .scroll_page_up => {
                if (sess) |s| {
                    const page_delta: isize = @max(1, @as(isize, s.rows) - 1);
                    s.scrollViewportLines(-page_delta);
                    self.needs_render = true;
                }
            },
            .scroll_page_down => {
                if (sess) |s| {
                    const page_delta: isize = @max(1, @as(isize, s.rows) - 1);
                    s.scrollViewportLines(page_delta);
                    self.needs_render = true;
                }
            },
            .scroll_top => {
                if (sess) |s| {
                    s.scrollViewportTop();
                    self.needs_render = true;
                }
            },
            .scroll_bottom => {
                if (sess) |s| {
                    s.scrollViewportBottom();
                    self.needs_render = true;
                }
            },
            .new_window => self.spawnNewWindow(),
            .close_window => {
                if (self.hwnd != null) _ = win32.PostMessageW(self.hwnd, win32.WM_CLOSE, 0, 0);
            },
            .new_tab => self.openNewTab(null),
            .close_tab => {
                if (self.tabs.activeTabConst()) |at| self.closeTabInteractive(at.id, true);
            },
            .next_tab => {
                var req_qpc: i64 = 0;
                _ = win32.QueryPerformanceCounter(&req_qpc);
                const old_s = self.tabs.activeSession();
                if (self.tabs.stepTab(1)) {
                    self.pending_tab_switch_qpc = req_qpc;
                    self.recomputeAllTabLayouts(true);
                    self.switchFocusTransition(old_s, self.tabs.activeSession());
                }
            },
            .prev_tab => {
                var req_qpc: i64 = 0;
                _ = win32.QueryPerformanceCounter(&req_qpc);
                const old_s = self.tabs.activeSession();
                if (self.tabs.stepTab(-1)) {
                    self.pending_tab_switch_qpc = req_qpc;
                    self.recomputeAllTabLayouts(true);
                    self.switchFocusTransition(old_s, self.tabs.activeSession());
                }
            },
            .select_tab_1, .select_tab_2, .select_tab_3, .select_tab_4, .select_tab_5, .select_tab_6, .select_tab_7, .select_tab_8, .select_tab_9 => {
                const idx: usize = @backingInt(act) - @backingInt(schema.actions.ActionId.select_tab_1);
                var req_qpc: i64 = 0;
                _ = win32.QueryPerformanceCounter(&req_qpc);
                const old_s = self.tabs.activeSession();
                if (self.tabs.selectTabIndex(idx)) {
                    self.pending_tab_switch_qpc = req_qpc;
                    self.recomputeAllTabLayouts(true);
                    self.switchFocusTransition(old_s, self.tabs.activeSession());
                }
            },
            .split_horizontal => self.splitPane(.horizontal, null),
            .split_vertical => self.splitPane(.vertical, null),
            .close_pane => self.closeFocusedPaneInteractive(true),
            .focus_pane_left => {
                const old_s = self.tabs.activeSession();
                if (self.tabs.focusDirectional(.left)) self.switchFocusTransition(old_s, self.tabs.activeSession());
            },
            .focus_pane_right => {
                const old_s = self.tabs.activeSession();
                if (self.tabs.focusDirectional(.right)) self.switchFocusTransition(old_s, self.tabs.activeSession());
            },
            .focus_pane_up => {
                const old_s = self.tabs.activeSession();
                if (self.tabs.focusDirectional(.up)) self.switchFocusTransition(old_s, self.tabs.activeSession());
            },
            .focus_pane_down => {
                const old_s = self.tabs.activeSession();
                if (self.tabs.focusDirectional(.down)) self.switchFocusTransition(old_s, self.tabs.activeSession());
            },
            .focus_next_pane => {
                const old_s = self.tabs.activeSession();
                if (self.tabs.cyclePane(1)) self.switchFocusTransition(old_s, self.tabs.activeSession());
            },
            .focus_prev_pane => {
                const old_s = self.tabs.activeSession();
                if (self.tabs.cyclePane(-1)) self.switchFocusTransition(old_s, self.tabs.activeSession());
            },
            .toggle_pane_maximize => {
                if (self.tabs.toggleMaximizeActivePane()) {
                    self.recomputeAllTabLayouts(true);
                    for (self.tabs.sessions.items) |s| s.grid_dirty.store(true, .release);
                    self.needs_render = true;
                    if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
                }
            },
            .duplicate_session => self.duplicateActiveSession(),
            .rename_tab => {
                self.renaming_tab = true;
                self.rename_len = 0;
                if (self.tabs.activeTabConst()) |at| {
                    var tbuf: [128]u8 = undefined;
                    const cur_t = self.tabs.tabDisplayTitle(at, &tbuf);
                    schema.setSlice(&self.rename_buf, &self.rename_len, cur_t);
                }
                self.needs_render = true;
                if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
            },
            .toggle_opaque_fallback => {
                self.cfg.opaque_fallback = !self.cfg.opaque_fallback;
                self.renderer.updateEnvironmentAndBackdrop(self.hwnd, &self.cfg);
                for (self.tabs.sessions.items) |s| s.grid_dirty.store(true, .release);
                self.needs_render = true;
            },
            .cycle_backdrop => {
                const next_idx = (@backingInt(self.cfg.backdrop_mode) + 1) % 5;
                self.cfg.backdrop_mode = @fromBackingInt(@intCast(next_idx));
                self.cfg.opaque_fallback = (self.cfg.backdrop_mode == .opaque_mode);
                self.renderer.updateEnvironmentAndBackdrop(self.hwnd, &self.cfg);
                for (self.tabs.sessions.items) |s| s.grid_dirty.store(true, .release);
                self.needs_render = true;
            },
            .simulate_device_loss => self.handleDeviceLoss(),
        }
    }

    fn pasteFromClipboardChecked(self: *App, target_session_id: u64) void {
        const utf8 = selection.readClipboardUtf8Limited(self.allocator, self.hwnd, paste_mod.MaxBytes) orelse {
            self.setStatusBanner("Clipboard text unavailable, invalid or exceeds 64 KiB; nothing inserted");
            return;
        };
        defer {
            @memset(utf8, 0);
            self.allocator.free(utf8);
        }
        self.pasteUtf8Checked(target_session_id, utf8);
    }

    pub fn pasteUtf8Checked(self: *App, target_session_id: u64, text: []const u8) void {
        const sess = self.tabs.findSessionById(target_session_id) orelse return;
        const focused_id = (self.tabs.activeSession() orelse return).id;
        if (text.len == 0) return;
        if (text.len > paste_mod.MaxBytes) {
            self.setStatusBanner("Paste exceeds 64 KiB; nothing was inserted");
            return;
        }
        if (self.native_modal_active) return;
        self.native_modal_active = true;
        const approved = selection.confirmUnsafePasteDialog(self.hwnd, sess.cfg.paste_policy, sess.cfg.confirm_unsafe_paste, text);
        self.native_modal_active = false;
        if (!approved) return;
        const live = self.tabs.findSessionById(target_session_id) orelse return;
        if ((self.tabs.activeSession() orelse return).id != focused_id) return;
        if (self.modal_kind == .paste_review) {
            if (self.paste_review) |*review| review.insert(text) catch self.setStatusBanner("Review buffer full or invalid text; paste unchanged");
            self.needs_render = true;
            return;
        }
        const multiline = std.mem.indexOfAny(u8, text, "\r\n") != null;
        live.mutex.lock();
        const bracketed = selection.bracketedPasteLocked(live);
        live.mutex.unlock();
        if (live.cfg.pasteModeForProfile(live.profileName()) == .review and multiline) {
            var buffer = paste_mod.Buffer.init(self.allocator, text, live.id, live.isAlternateScreen()) catch {
                self.setStatusBanner("Paste could not be prepared; nothing was inserted");
                return;
            };
            if (bracketed) {
                const result = selection.pasteAtomic(live, buffer.text(), true, false);
                if (result != .mode_changed) {
                    buffer.deinit();
                    self.reportPasteResult(result);
                    return;
                }
            }
            if ((self.tabs.activeSession() orelse return).id != target_session_id) {
                buffer.deinit();
                self.setStatusBanner("Focus the target pane before reviewing multiline paste");
                return;
            }
            if (self.modal_kind != .none) self.closeModalOverlay();
            // Modifier downs may already have reached a Win32-input receiver
            // before the paste shortcut transfers keyboard ownership to us.
            // Modal keyups are consumed, so release those forwarded modifiers.
            keyboard.releaseHeldModifiers(live);
            self.paste_review = buffer;
            self.renaming_tab = false;
            self.search_focused = false;
            self.modal_kind = .paste_review;
            self.needs_render = true;
            return;
        }
        self.reportPasteResult(selection.pasteAtomic(live, text, null, false));
    }

    fn reportPasteResult(self: *App, result: selection.PasteResult) void {
        self.setStatusBanner(switch (result) {
            .accepted => "Paste inserted; application controls execution",
            .full => "Input queue busy; nothing inserted. Retry paste",
            .closed => "Paste cancelled: session closed",
            .mode_changed => "Paste cancelled: application paste mode changed",
            .too_large => "Paste exceeds 64 KiB; nothing inserted",
            .failed => "Paste failed; nothing inserted",
        });
    }

    fn clearPasteReview(self: *App) void {
        if (self.paste_review) |*review| review.deinit();
        self.paste_review = null;
    }

    fn openHistoryDirectory(self: *App) void {
        const session = self.tabs.findSessionById(self.history_session_id) orelse return;
        const id = self.history_selected_id orelse return;
        session.mutex.lock();
        defer session.mutex.unlock();
        const history = session.commands orelse return;
        for (history.records[0..history.len]) |*record| {
            if (record.id != id or record.session_id != session.id) continue;
            const cwd = record.cwd[0..record.cwd_len];
            if (cwd.len == 0 or !std.unicode.utf8ValidateSlice(cwd)) {
                self.setStatusBanner("Recorded working directory unavailable");
                return;
            }
            var buffer = paste_mod.Buffer.init(self.allocator, "", session.id, false) catch return;
            @memcpy(buffer.bytes[0..cwd.len], cwd);
            buffer.len = cwd.len;
            buffer.cursor = 0;
            buffer.read_only = true;
            self.clearPasteReview();
            self.paste_review = buffer;
            self.modal_kind = .paste_review;
            self.needs_render = true;
            return;
        }
    }

    fn validatePasteReview(self: *App) ?*Session {
        const review = if (self.paste_review) |*r| r else return null;
        const active = self.tabs.activeSession();
        const session = self.tabs.findSessionById(review.session_id);
        if (active == null or session == null or active.?.id != review.session_id or (!review.read_only and session.?.isAlternateScreen() != review.alternate)) {
            self.closeModalOverlay();
            self.setStatusBanner("Review cancelled: target session or screen changed");
            return null;
        }
        return session;
    }

    fn handlePasteReviewKey(self: *App, vk: u16, repeat: bool, units: []const u16, mods: c.GhosttyMods, altgr: bool) void {
        const session = self.validatePasteReview() orelse return;
        const review = if (self.paste_review) |*r| r else return;
        const ctrl = (mods & c.GHOSTTY_MODS_CTRL) != 0 and !altgr;
        const alt = (mods & c.GHOSTTY_MODS_ALT) != 0 and !altgr;
        const shift = (mods & c.GHOSTTY_MODS_SHIFT) != 0;
        if (vk == win32.VK_ESCAPE) {
            self.closeModalOverlay();
            return;
        }
        if (!altgr and !repeat and !review.read_only) {
            if (self.cfg.matchKeyBinding(mods, vk)) |act| {
                switch (act) {
                    .paste => {
                        self.pasteFromClipboardChecked(session.id);
                        return;
                    },
                    .font_increase, .font_decrease, .font_reset, .reload_config => {
                        self.renderer.modal_rects.visible = false;
                        self.handleAction(act);
                        return;
                    },
                    else => {},
                }
            }
        }
        if (review.read_only and ctrl and !alt and vk == 'C') {
            if (selection.copyUtf8ToClipboard(self.allocator, self.hwnd, review.text())) self.setStatusBanner("Copied complete recorded working directory");
            return;
        }
        if (vk == win32.VK_RETURN) {
            if (repeat or review.read_only) return;
            if (shift) {
                review.insert("\n") catch self.setStatusBanner("Review buffer full");
            } else if (!ctrl and !alt) {
                if (self.renderer.gfx != null and (self.pasteReviewWidth() <= 0 or !self.renderer.modal_rects.visible or self.renderer.modal_rects.row_count == 0 or self.renderer.modal_rects.footer_condensed)) {
                    self.setStatusBanner("Resize to review the block and submission controls; nothing inserted");
                    return;
                }
                // Native confirmation retains the existing policy. Revalidate
                // target and mode after its nested message pump, before enqueue.
                self.native_modal_active = true;
                const approved = selection.confirmUnsafePasteDialog(self.hwnd, session.cfg.paste_policy, session.cfg.confirm_unsafe_paste, review.text());
                self.native_modal_active = false;
                if (!approved) return;
                const live = self.validatePasteReview() orelse return;
                const final_enter = !review.alternate and (review.len == 0 or review.bytes[review.len - 1] != '\n');
                const result = selection.pasteAtomic(live, review.text(), false, final_enter);
                if (result == .accepted) self.paste_submit_key_down = true;
                if (result != .full and result != .failed) self.closeModalOverlay();
                self.reportPasteResult(result);
            }
        } else if (vk == win32.VK_LEFT) {
            review.left();
        } else if (vk == win32.VK_RIGHT) {
            review.right();
        } else if (vk == win32.VK_HOME) {
            review.home(ctrl);
        } else if (vk == win32.VK_END) {
            review.end(ctrl);
        } else if (vk == win32.VK_UP or vk == win32.VK_DOWN) {
            review.vertical(vk == win32.VK_DOWN);
        } else if (vk == win32.VK_PRIOR or vk == win32.VK_NEXT) {
            review.page(vk == win32.VK_NEXT);
        } else if (vk == win32.VK_BACK or vk == win32.VK_DELETE) {
            review.erase(vk == win32.VK_BACK);
        } else if (ctrl and !alt and vk == 'A' and !review.read_only) {
            review.select_all = true;
        } else if (ctrl and !alt and vk == 'V' and !review.read_only) {
            if (self.cfg.matchKeyBinding(mods, vk) != null) return;
            if (!self.cfg.isExplicitlyUnbound(mods, vk)) self.pasteFromClipboardChecked(session.id);
        } else if (!ctrl and !alt and vk == win32.VK_TAB and !review.read_only) {
            review.insert("\t") catch self.setStatusBanner("Review buffer full");
        } else if (!ctrl and !alt and units.len != 0 and !review.read_only) {
            const input = std.unicode.utf16LeToUtf8Alloc(self.allocator, units) catch return;
            defer {
                @memset(input, 0);
                self.allocator.free(input);
            }
            review.insert(input) catch self.setStatusBanner("Review buffer full; input unchanged");
        }
        self.needs_render = true;
    }

    fn pasteReviewWidth(self: *const App) f32 {
        const cell: f32 = @floatFromInt(@max(1, self.renderer.metrics.cell_w));
        return @min(@as(f32, @floatFromInt(self.client_w)) - 32, 620) - @max(68, 5 * cell + 14) - 24 - 2 * cell - 8;
    }

    fn buildPasteReview(self: *App, rows: *[16]renderer_mod.ModalItemDraw, storage: *[16][128]u8, badges: *[16][48]u8, title: *[96]u8, subtitle: *[160]u8) ?renderer_mod.ModalOverlayParams {
        _ = self.validatePasteReview() orelse return null;
        const review = if (self.paste_review) |*r| r else return null;
        const width = self.pasteReviewWidth();
        if (width <= 0) return .{ .visible = true, .title_utf8 = "Retained text", .subtitle_utf8 = "Resize to read the retained text", .items = rows[0..0], .interactive_rows = false, .footer_utf8 = "Resize to review | Esc cancel" };
        // Shape at most 2 KiB around the cursor, independent of block size.
        // The source window is explicit in the subtitle; arrows/page navigation
        // exposes the complete retained block without giant per-frame layouts.
        var window_start = (review.cursor / 512) * 512;
        window_start -|= 512;
        while (window_start > 0 and (review.bytes[window_start] & 0xc0) == 0x80) window_start -= 1;
        const window_end = window_start + utf8Prefix(review.bytes[window_start..review.len], @min(2048, review.len - window_start)).len;
        var row: usize = 0;
        var offset: usize = window_start;
        var cursor_row: usize = 0;
        var first_row: usize = 0;
        while (true) {
            const next_lf = std.mem.indexOfScalarPos(u8, review.bytes[0..window_end], offset, '\n') orelse window_end;
            const line = review.bytes[offset..next_lf];
            var take = self.renderer.fitModalPrefix(utf8Prefix(line, 100), width);
            if (take == 0 and line.len > 0) take = std.unicode.utf8ByteSequenceLength(line[0]) catch 1;
            if (review.cursor >= offset and (review.cursor < offset + take or (review.cursor == offset + take and offset + take == next_lf))) cursor_row = row;
            if (row >= cursor_row + 7 and review.cursor <= offset + take) break;
            if (offset + take == window_end) break;
            offset += take;
            if (offset == next_lf) offset += 1;
            row += 1;
        }
        // Reconstruct only sixteen row fragments of the bounded source window.
        first_row = if (cursor_row > 7) cursor_row - 7 else 0;
        const last_row = @min(row, first_row + 15);
        offset = window_start;
        var index: usize = 0;
        var count: usize = 0;
        while (index <= last_row) : (index += 1) {
            const next_lf = std.mem.indexOfScalarPos(u8, review.bytes[0..window_end], offset, '\n') orelse window_end;
            const line = review.bytes[offset..next_lf];
            var take = self.renderer.fitModalPrefix(utf8Prefix(line, 100), width);
            if (take == 0 and line.len > 0) take = std.unicode.utf8ByteSequenceLength(line[0]) catch 1;
            if (index >= first_row) {
                var n: usize = 0;
                for (0..take + 1) |b| {
                    if (!review.read_only and review.cursor == offset + b and (b < take or offset + take == next_lf)) {
                        storage[count][n] = '|';
                        n += 1;
                    }
                    if (b < take) {
                        const byte = review.bytes[offset + b];
                        storage[count][n] = if (byte < 0x20 or byte == 0x7f) ' ' else byte;
                        n += 1;
                    }
                }
                rows[count] = .{ .text_utf8 = storage[count][0..n], .selected = index == cursor_row, .badge_utf8 = std.fmt.bufPrint(&badges[count], "{d}", .{offset + 1}) catch "" };
                count += 1;
            }
            offset += take;
            if (offset == next_lf and offset < review.len) offset += 1;
        }
        const heading = if (review.read_only) "Recorded Working Directory" else "Multiline Paste Review";
        // Keep position/range readable at large fonts. Submission semantics
        // live in the wrapped footer, where they cannot be silently clipped.
        const sub = std.fmt.bufPrint(subtitle, "{s}{d}/{d} B [{d}..{d}]", .{ if (review.select_all) "ALL " else "", review.cursor, review.len, window_start, window_end }) catch heading;
        return .{ .visible = true, .title_utf8 = std.fmt.bufPrint(title, "{s}", .{heading}) catch heading, .subtitle_utf8 = sub, .items = rows[0..count], .interactive_rows = false, .footer_utf8 = if (review.read_only) "Ctrl+C copy entire path | Arrows/Home/End/PgUp/PgDn browse | Esc close" else if (review.alternate) "Enter send (no extra Enter) | Shift+Enter newline | Arrows/PgUp/PgDn edit | Ctrl+A all | Esc cancel" else "Enter submit + final Enter | Shift+Enter newline | Arrows/PgUp/PgDn edit | Ctrl+A all | Esc cancel" };
    }

    pub fn onKeyDown(self: *App, vk: u16, scan: u16, extended: bool, repeat: bool, units: []const u16) void {
        self.dispatchKeyDown(vk, scan, extended, repeat, units, keyboard.readWin32Mods());
    }

    fn actionAllowsRepeat(act: schema.actions.ActionId) bool {
        return switch (act) {
            .font_increase, .font_decrease, .opacity_increase, .opacity_decrease, .scroll_page_up, .scroll_page_down, .scroll_top, .scroll_bottom, .find_next, .find_previous, .command_previous, .command_next, .bookmark_previous, .bookmark_next, .next_tab, .prev_tab, .focus_pane_left, .focus_pane_right, .focus_pane_up, .focus_pane_down, .focus_next_pane, .focus_prev_pane => true,
            else => false,
        };
    }

    pub fn dispatchKeyDown(self: *App, vk: u16, scan: u16, extended: bool, repeat: bool, units: []const u16, mods: c.GhosttyMods) void {
        var sent_to_pty = false;
        defer if (!sent_to_pty and vk < self.suppressed_keyups.len) {
            self.suppressed_keyups[vk] = true;
        };
        if (self.native_modal_active or self.exit_requested.load(.acquire)) return;
        if (vk == win32.VK_RETURN and repeat and self.paste_submit_key_down) return;
        _ = win32.QueryPerformanceCounter(&self.last_input_qpc);
        self.pending_high_surrogate = null;

        if (self.renaming_tab) {
            if (vk == win32.VK_RETURN) {
                if (self.tabs.activeTab()) |at| {
                    at.setCustomName(self.rename_buf[0..self.rename_len]);
                }
                self.renaming_tab = false;
                self.needs_render = true;
                return;
            }
            if (vk == win32.VK_ESCAPE) {
                self.renaming_tab = false;
                self.needs_render = true;
                return;
            }
            if (vk == win32.VK_BACK) {
                if (self.rename_len > 0) {
                    while (self.rename_len > 0) {
                        self.rename_len -= 1;
                        if ((self.rename_buf[self.rename_len] & 0xC0) != 0x80) break;
                    }
                    self.needs_render = true;
                }
                return;
            }
            if (units.len > 0) {
                self.appendRenameUtf16(units);
            }
            return;
        }

        const is_altgr = keyboard.isAltGrModifiers(mods, units);

        if (self.modal_kind == .paste_review) {
            self.handlePasteReviewKey(vk, repeat, units, mods, is_altgr);
            return;
        }

        if (self.modal_kind != .none) {
            const ctrl_held_m = (mods & c.GHOSTTY_MODS_CTRL) != 0 and !is_altgr;
            const shift_held_m = (mods & c.GHOSTTY_MODS_SHIFT) != 0;
            const alt_held_m = (mods & c.GHOSTTY_MODS_ALT) != 0 and !is_altgr;
            if (repeat and (vk == win32.VK_RETURN or vk == win32.VK_DELETE)) return;
            if (vk == win32.VK_ESCAPE) {
                if (self.modal_kind == .workspace_manager and self.workspace_edit_mode != .none) {
                    self.workspace_edit_mode = .none;
                    self.workspace_edit_len = 0;
                    self.needs_render = true;
                    return;
                }
                if (self.modal_kind == .command_history and self.history_bookmark_label_editing) {
                    self.history_bookmark_label_editing = false;
                    self.history_bookmark_label_len = 0;
                    self.needs_render = true;
                    return;
                }
                if (self.modal_kind == .command_history and self.history_comparison_open) {
                    self.clearCommandComparison();
                    self.needs_render = true;
                    return;
                }
                if (self.modal_kind == .command_history and self.history_inspection_output_expanded) {
                    self.clearInspectionOutput();
                    self.needs_render = true;
                    return;
                }
                self.closeModalOverlay();
                return;
            }
            if (self.modal_kind == .action_palette) {
                if (vk == win32.VK_UP or vk == win32.VK_DOWN) {
                    const count = self.paletteCount();
                    if (count > 0) self.palette_selected = if (vk == win32.VK_UP)
                        (self.palette_selected + count - 1) % count
                    else
                        (self.palette_selected + 1) % count;
                    self.needs_render = true;
                    return;
                }
                if (vk == win32.VK_RETURN) {
                    if (self.paletteActionAt(self.palette_selected)) |act| {
                        if (self.paletteUnavailable(act)) |why| {
                            self.setStatusBanner(why);
                        } else {
                            self.closeModalOverlay();
                            self.handleAction(act);
                        }
                    }
                    return;
                }
                if (vk == win32.VK_BACK) {
                    if (ctrl_held_m) self.palette_query_len = 0 else self.palette_query_len = popLastUtf8(self.palette_query[0..self.palette_query_len]);
                    self.palette_selected = 0;
                    self.needs_render = true;
                    return;
                }
                if (!ctrl_held_m and !alt_held_m and units.len > 0) self.appendPaletteUtf16(units);
                return;
            }
            if (self.modal_kind == .protocol_inspector) {
                if (vk == win32.VK_UP or vk == win32.VK_DOWN or vk == win32.VK_PRIOR or vk == win32.VK_NEXT) {
                    const count = self.collectProtocolView().len;
                    if (count > 0) {
                        const step: usize = if (vk == win32.VK_PRIOR or vk == win32.VK_NEXT) 8 else 1;
                        if (vk == win32.VK_UP or vk == win32.VK_PRIOR) {
                            self.protocol_selected = if (self.protocol_selected > step) self.protocol_selected - step else 0;
                        } else self.protocol_selected = @min(count - 1, self.protocol_selected + step);
                    }
                } else if (ctrl_held_m and vk == 'C') {
                    self.copySelectedProtocolEvent();
                } else if (!ctrl_held_m and !alt_held_m and vk == 'J') {
                    self.copyProtocolReport();
                } else if (!ctrl_held_m and !alt_held_m and vk == 'E') {
                    self.exportProtocolReportToDialog();
                } else if (!ctrl_held_m and !alt_held_m and vk == 'F') {
                    self.protocol_family = if (self.protocol_family) |family| switch (family) {
                        .c0 => .c1,
                        .c1 => .esc,
                        .esc => .csi,
                        .csi => .osc,
                        .osc => .dcs,
                        .dcs => .apc,
                        .apc => null,
                    } else .c0;
                    self.protocol_selected = 0;
                } else if (!ctrl_held_m and !alt_held_m and vk == 'D') {
                    self.protocol_direction = if (self.protocol_direction) |direction| switch (direction) {
                        .pty_output => .terminal_response,
                        .terminal_response => null,
                    } else .pty_output;
                    self.protocol_selected = 0;
                } else if (!ctrl_held_m and !alt_held_m and vk == 'O') {
                    self.protocol_outcome = if (self.protocol_outcome) |outcome| switch (outcome) {
                        .observed => .malformed,
                        .malformed => .truncated,
                        .truncated => .engine_callback,
                        .engine_callback => null,
                    } else .observed;
                    self.protocol_selected = 0;
                } else if (!ctrl_held_m and !alt_held_m and vk == 'S') {
                    self.protocol_all_sessions = !self.protocol_all_sessions;
                    self.protocol_selected = 0;
                }
                self.needs_render = true;
                return;
            }
            if (self.modal_kind == .metrics_inspector) {
                if (!ctrl_held_m and !alt_held_m and vk == 'E') self.exportMetricsToDialog();
                return;
            }
            if (self.modal_kind == .env_inspector) {
                if (vk == win32.VK_TAB or vk == win32.VK_LEFT or vk == win32.VK_RIGHT) {
                    self.env_page = 1 - self.env_page;
                    self.needs_render = true;
                } else if (!alt_held_m and vk == 'C') {
                    self.copyDiagnosticReport();
                }
                return;
            }
            if (self.modal_kind == .workspace_manager) {
                if (!is_altgr and self.ime_comp_len == 0 and self.cfg.matchKeyBinding(mods, vk) != null) {
                    const bound_action = self.cfg.matchKeyBinding(mods, vk).?;
                    if (repeat and !actionAllowsRepeat(bound_action)) return;
                    if (bound_action == .open_workspace_manager) {
                        self.closeModalOverlay();
                        return;
                    }
                    if (bound_action == .save_workspace) {
                        self.saveWorkspaceToDialog();
                        return;
                    }
                }
                if (self.workspace_edit_mode != .none) {
                    if (vk == win32.VK_RETURN) {
                        self.commitWorkspaceEdit();
                        return;
                    }
                    if (vk == win32.VK_BACK) {
                        if (ctrl_held_m) {
                            self.workspace_edit_len = 0;
                            self.needs_render = true;
                            return;
                        }
                        self.workspace_edit_len = popLastUtf8(self.workspace_edit_buf[0..self.workspace_edit_len]);
                        self.needs_render = true;
                        return;
                    }
                    if (!ctrl_held_m and !alt_held_m and units.len > 0) self.appendWorkspaceEditUtf16(units);
                    return;
                }
                if (ctrl_held_m and !alt_held_m and vk == 'N') {
                    self.beginWorkspaceEdit(.new);
                    return;
                }
                if (ctrl_held_m and !alt_held_m and vk == 'R') {
                    if (self.selectedWorkspaceName() != null) self.beginWorkspaceEdit(.rename);
                    return;
                }
                if (ctrl_held_m and !alt_held_m and vk == 'D') {
                    if (self.selectedWorkspaceName() != null) self.beginWorkspaceEdit(.duplicate);
                    return;
                }
                if (ctrl_held_m and !alt_held_m and vk == 'U') {
                    self.updateSelectedWorkspace();
                    return;
                }
                if (ctrl_held_m and !alt_held_m and vk == 'O') {
                    self.openExternalWorkspaceDialog();
                    return;
                }
                if (vk == win32.VK_UP or vk == win32.VK_DOWN) {
                    self.workspaceMoveSelection(if (vk == win32.VK_DOWN) 1 else -1);
                    self.needs_render = true;
                    return;
                }
                if (vk == win32.VK_PRIOR or vk == win32.VK_NEXT) {
                    for (0..8) |_| self.workspaceMoveSelection(if (vk == win32.VK_NEXT) 1 else -1);
                    self.needs_render = true;
                    return;
                }
                if (vk == win32.VK_RETURN) {
                    self.openSelectedWorkspace();
                    return;
                }
                if (vk == win32.VK_DELETE) {
                    self.removeSelectedWorkspace();
                    return;
                }
                if (vk == win32.VK_BACK) {
                    if (ctrl_held_m) {
                        self.workspace_filter_len = 0;
                    } else {
                        self.workspace_filter_len = popLastUtf8(self.workspace_filter_buf[0..self.workspace_filter_len]);
                    }
                    self.workspace_first_row = 0;
                    self.workspace_selected_name_len = 0;
                    self.ensureWorkspaceSelection();
                    self.needs_render = true;
                    return;
                }
                if (ctrl_held_m and !alt_held_m and vk == 'V') {
                    if (selection.readClipboardUtf8(self.allocator, self.hwnd)) |clip| {
                        defer self.allocator.free(clip);
                        self.appendWorkspaceFilterUtf8(clip);
                    }
                    return;
                }
                if (!ctrl_held_m and !alt_held_m and units.len > 0) {
                    self.appendWorkspaceFilterUtf16(units);
                    return;
                }
                return;
            }
            if (self.modal_kind == .command_history) {
                if (self.history_inspecting and ctrl_held_m and alt_held_m and shift_held_m and vk == 'W') {
                    self.openHistoryDirectory();
                    return;
                }
                if (!is_altgr and self.ime_comp_len == 0 and self.cfg.matchKeyBinding(mods, vk) != null) {
                    const bound_action = self.cfg.matchKeyBinding(mods, vk).?;
                    if (repeat and !actionAllowsRepeat(bound_action)) return;
                    switch (bound_action) {
                        .export_command_output => self.exportSelectedHistoryCommand(.output),
                        .export_command_block => self.exportSelectedHistoryCommand(.block),
                        .compare_command_outputs, .inspect_history_selection, .toggle_history_bookmarks, .toggle_history_output_preview, .mark_history_compare_anchor, .edit_history_bookmark_label => self.handleHistoryAction(bound_action),
                        else => {},
                    }
                    if (bound_action == .export_command_output or bound_action == .export_command_block or bound_action == .compare_command_outputs or bound_action == .inspect_history_selection or bound_action == .toggle_history_bookmarks or bound_action == .toggle_history_output_preview or bound_action == .mark_history_compare_anchor or bound_action == .edit_history_bookmark_label) return;
                }
                if (self.history_comparison_open) {
                    if (vk == win32.VK_BACK or vk == win32.VK_LEFT) {
                        self.clearCommandComparison();
                        self.needs_render = true;
                        return;
                    }
                    const delta: isize = if (vk == win32.VK_UP) -1 else if (vk == win32.VK_DOWN) 1 else if (vk == win32.VK_PRIOR) -8 else if (vk == win32.VK_NEXT) 8 else 0;
                    if (delta != 0) {
                        self.scrollComparison(delta);
                        self.needs_render = true;
                    }
                    return;
                }
                if (self.history_show_bookmarks) {
                    if (self.history_bookmark_label_editing) {
                        if (vk == win32.VK_ESCAPE) {
                            self.history_bookmark_label_editing = false;
                            self.history_bookmark_label_len = 0;
                            self.needs_render = true;
                            return;
                        }
                        if (vk == win32.VK_RETURN) {
                            const sess = self.tabs.findSessionById(self.history_session_id) orelse return;
                            const id = self.history_bookmark_selected_id orelse return;
                            if (sess.setBookmarkLabel(id, self.history_bookmark_label_buf[0..self.history_bookmark_label_len])) {
                                self.history_bookmark_label_editing = false;
                                self.needs_render = true;
                            }
                            return;
                        }
                        if (vk == win32.VK_BACK) {
                            if (self.history_bookmark_label_len > 0) {
                                self.history_bookmark_label_len -= 1;
                                while (self.history_bookmark_label_len > 0 and (self.history_bookmark_label_buf[self.history_bookmark_label_len] & 0xC0) == 0x80) self.history_bookmark_label_len -= 1;
                                self.needs_render = true;
                            }
                            return;
                        }
                        if (!ctrl_held_m and !alt_held_m and units.len > 0) {
                            self.appendBookmarkLabelUtf16(units);
                            return;
                        }
                        return;
                    }
                    if (vk == win32.VK_UP or vk == win32.VK_DOWN) {
                        self.moveHistoryBookmarkSelection(if (vk == win32.VK_DOWN) 1 else -1);
                        self.needs_render = true;
                        return;
                    }
                    if (vk == win32.VK_RETURN) {
                        const sess = self.tabs.findSessionById(self.history_session_id) orelse return;
                        const id = self.history_bookmark_selected_id orelse return;
                        if (sess.navigateBookmarkToId(id)) self.closeModalOverlay();
                        return;
                    }
                    if (vk == win32.VK_BACK or vk == win32.VK_DELETE) {
                        const sess = self.tabs.findSessionById(self.history_session_id) orelse return;
                        const id = self.history_bookmark_selected_id orelse return;
                        if (sess.removeBookmarkById(id)) {
                            self.history_bookmark_selected_id = null;
                            self.moveHistoryBookmarkSelection(-1);
                            self.needs_render = true;
                        }
                        return;
                    }
                    return;
                }
                if (self.history_inspecting and self.history_inspection_output_expanded) {
                    const delta: isize = if (vk == win32.VK_UP) -1 else if (vk == win32.VK_DOWN) 1 else if (vk == win32.VK_PRIOR) -8 else if (vk == win32.VK_NEXT) 8 else 0;
                    if (delta != 0) {
                        self.scrollInspectionOutput(delta);
                        self.needs_render = true;
                        return;
                    }
                }
                if (self.history_inspecting and (vk == win32.VK_BACK or vk == win32.VK_LEFT)) {
                    self.clearInspectionOutput();
                    self.history_inspecting = false;
                    self.needs_render = true;
                    return;
                }
                if (vk == win32.VK_UP or vk == win32.VK_DOWN) {
                    self.moveHistorySelection(if (vk == win32.VK_DOWN) 1 else -1);
                    self.needs_render = true;
                    return;
                }
                if (vk == win32.VK_RETURN) {
                    _ = self.activateHistorySelection(.jump, null);
                    return;
                }
                if (vk == win32.VK_BACK) {
                    if (ctrl_held_m) {
                        self.history_filter_len = 0;
                    } else if (self.history_filter_len > 0) {
                        self.history_filter_len -= 1;
                        while (self.history_filter_len > 0 and (self.history_filter_buf[self.history_filter_len] & 0xC0) == 0x80) self.history_filter_len -= 1;
                    }
                    self.history_selected_id = null;
                    self.history_first_row = 0;
                    self.moveHistorySelection(1);
                    self.needs_render = true;
                    return;
                }
                if (ctrl_held_m and !alt_held_m and vk == 'O') {
                    if (shift_held_m) {
                        _ = self.activateHistorySelection(.copy_output, null);
                    } else {
                        _ = self.activateHistorySelection(.select_output, null);
                    }
                    return;
                }
                if (ctrl_held_m and !alt_held_m and shift_held_m and vk == 'C') {
                    _ = self.activateHistorySelection(.copy_text, null);
                    return;
                }
                if (!ctrl_held_m and !alt_held_m and units.len > 0) {
                    self.appendHistoryFilterUtf16(units);
                    return;
                }
                return;
            }
            if (self.modal_kind == .profile_chooser) {
                const count = @min(self.discovered_catalog.count, 12);
                if (vk == win32.VK_UP and count > 0) {
                    self.chooser_selected = if (self.chooser_selected == 0) count - 1 else self.chooser_selected - 1;
                    self.needs_render = true;
                    return;
                }
                if (vk == win32.VK_DOWN and count > 0) {
                    self.chooser_selected = (self.chooser_selected + 1) % count;
                    self.needs_render = true;
                    return;
                }
                if (vk == win32.VK_TAB) {
                    self.chooser_target = self.chooser_target.next();
                    self.needs_render = true;
                    return;
                }
                if (vk == win32.VK_RETURN) {
                    self.launchChooserIndex(self.chooser_selected);
                    return;
                }
                if (!ctrl_held_m and !alt_held_m and vk >= '1' and vk <= '9') {
                    const quick_idx: usize = @intCast(vk - '1');
                    if (quick_idx < count) {
                        self.launchChooserIndex(quick_idx);
                    }
                    return;
                }
            }
            return;
        }

        if (self.search_open and self.search_focused) {
            if (!is_altgr and self.ime_comp_len == 0 and vk != win32.VK_PACKET) {
                if (self.cfg.matchKeyBinding(mods, vk)) |act| {
                    switch (act) {
                        .find, .find_next, .find_previous, .close_search, .toggle_search_case, .toggle_search_regex, .toggle_search_scope => {
                            if (!repeat or actionAllowsRepeat(act)) self.handleAction(act);
                            return;
                        },
                        else => {},
                    }
                }
            }
            const ctrl_held_s = (mods & c.GHOSTTY_MODS_CTRL) != 0 and !is_altgr;
            const shift_held_s = (mods & c.GHOSTTY_MODS_SHIFT) != 0;
            const alt_held_s = (mods & c.GHOSTTY_MODS_ALT) != 0 and !is_altgr;
            if (vk == win32.VK_ESCAPE) {
                self.closeSearchOverlay();
                return;
            }
            if (vk == win32.VK_RETURN) {
                self.stepSearchGlobal(!shift_held_s);
                return;
            }
            if (vk == win32.VK_BACK) {
                if (ctrl_held_s) {
                    self.search_query_len = 0;
                } else if (self.search_query_len > 0) {
                    while (self.search_query_len > 0) {
                        self.search_query_len -= 1;
                        if ((self.search_query_buf[self.search_query_len] & 0xC0) != 0x80) break;
                    }
                }
                self.executeSearchAcrossScope(true);
                return;
            }
            if (ctrl_held_s and !alt_held_s and vk == 'V') {
                if (selection.readClipboardUtf8(self.allocator, self.hwnd)) |clip| {
                    defer self.allocator.free(clip);
                    self.appendSearchQueryUtf8(clip);
                    self.executeSearchAcrossScope(true);
                }
                return;
            }
            if (ctrl_held_s and !alt_held_s and vk == 'A') {
                self.search_query_len = 0;
                self.executeSearchAcrossScope(false);
                return;
            }
            if (units.len > 0 and !ctrl_held_s and !alt_held_s) {
                self.appendSearchQueryUtf16(units);
                self.executeSearchAcrossScope(true);
            }
            return;
        }

        if (!is_altgr and self.ime_comp_len == 0 and vk != win32.VK_PACKET) {
            if (self.cfg.matchKeyBinding(mods, vk)) |act| {
                if (!repeat or actionAllowsRepeat(act)) self.handleAction(act);
                return;
            }
        }

        const sess = self.tabs.activeSession() orelse return;
        const ctrl_held = (mods & c.GHOSTTY_MODS_CTRL) != 0;
        const shift_held = (mods & c.GHOSTTY_MODS_SHIFT) != 0;
        const alt_held = (mods & c.GHOSTTY_MODS_ALT) != 0;

        if (ctrl_held and !shift_held and !alt_held and vk == 'C' and !self.cfg.isExplicitlyUnbound(mods, vk)) {
            if (selection.hasActiveSelection(sess)) {
                self.handleAction(.copy);
                return;
            }
        }

        if (ctrl_held and !shift_held and !alt_held and vk == 'V' and !sess.isAlternateScreen() and !self.cfg.isExplicitlyUnbound(mods, vk)) {
            self.handleAction(.paste);
            return;
        }

        keyboard.encodeAndSendWin32Key(sess, true, vk, scan, extended, repeat, mods, units);
        if (vk < self.suppressed_keyups.len) self.suppressed_keyups[vk] = false;
        sent_to_pty = true;
    }

    pub fn onKeyUp(self: *App, vk: u16, scan: u16, extended: bool) void {
        if (vk == win32.VK_RETURN) self.paste_submit_key_down = false;
        if (vk < self.suppressed_keyups.len and self.suppressed_keyups[vk]) {
            self.suppressed_keyups[vk] = false;
            return;
        }
        if (self.native_modal_active or self.modal_kind != .none or (self.search_open and self.search_focused)) return;
        if (self.renaming_tab) return;
        const sess = self.tabs.activeSession() orelse return;
        const mods = keyboard.readWin32Mods();
        keyboard.encodeAndSendWin32Key(sess, false, vk, scan, extended, false, mods, &.{});
    }

    fn appendRenameUtf16(self: *App, units: []const u16) void {
        const utf8 = std.unicode.utf16LeToUtf8Alloc(self.allocator, units) catch return;
        defer self.allocator.free(utf8);
        var offset: usize = 0;
        while (offset < utf8.len) {
            const width = std.unicode.utf8ByteSequenceLength(utf8[offset]) catch break;
            if (offset + width > utf8.len) break;
            if (utf8[offset] >= 0x20 and utf8[offset] != 0x7f) {
                if (width > self.rename_buf.len - self.rename_len) break;
                @memcpy(self.rename_buf[self.rename_len..][0..width], utf8[offset..][0..width]);
                self.rename_len += width;
            }
            offset += width;
        }
        self.needs_render = true;
    }

    fn sendUtf16SliceAsInput(self: *App, units: []const u16) void {
        if (units.len == 0) return;
        if (self.modal_kind == .paste_review) {
            _ = self.validatePasteReview() orelse return;
            if (self.paste_review) |*review| {
                const text = std.unicode.utf16LeToUtf8Alloc(self.allocator, units) catch return;
                defer {
                    @memset(text, 0);
                    self.allocator.free(text);
                }
                review.insert(text) catch self.setStatusBanner("Review buffer full; composition unchanged");
                self.needs_render = true;
            }
            return;
        }
        if (self.modal_kind == .action_palette) {
            self.appendPaletteUtf16(units);
            return;
        }
        if (self.modal_kind != .none) return;
        if (self.search_open and self.search_focused) {
            self.appendSearchQueryUtf16(units);
            self.executeSearchAcrossScope(true);
            return;
        }
        const sess = self.tabs.activeSession() orelse return;
        const utf8 = std.unicode.utf16LeToUtf8Alloc(self.allocator, units) catch return;
        defer self.allocator.free(utf8);
        if (utf8.len == 0) return;
        sess.scrollViewportBottom();
        if (sess.pty) |p| _ = p.writePaste(utf8);
    }

    pub fn onChar(self: *App, unit: u16) void {
        if (self.native_modal_active or self.exit_requested.load(.acquire)) return;
        if (self.modal_kind != .none) return;
        if (self.renaming_tab) {
            if (unit >= 0x20 and unit != 0x7F) self.appendRenameUtf16(&.{unit});
            return;
        }
        if (self.search_open and self.search_focused) {
            if (unit >= 0xD800 and unit <= 0xDBFF) {
                self.pending_high_surrogate = unit;
                return;
            }
            if (unit >= 0xDC00 and unit <= 0xDFFF) {
                if (self.pending_high_surrogate) |hi| {
                    self.pending_high_surrogate = null;
                    self.appendSearchQueryUtf16(&.{ hi, unit });
                    self.executeSearchAcrossScope(true);
                }
                return;
            }
            self.pending_high_surrogate = null;
            if (unit >= 0x20 and unit != 0x7F) {
                self.appendSearchQueryUtf16(&.{unit});
                self.executeSearchAcrossScope(true);
            }
            return;
        }
        const sess = self.tabs.activeSession() orelse return;
        if (unit >= 0xD800 and unit <= 0xDBFF) {
            self.pending_high_surrogate = unit;
            return;
        }
        if (unit >= 0xDC00 and unit <= 0xDFFF) {
            if (self.pending_high_surrogate) |hi| {
                self.pending_high_surrogate = null;
                var utf8: [4]u8 = undefined;
                const pair = [_]u16{ hi, unit };
                const n = std.unicode.utf16LeToUtf8(&utf8, &pair) catch 0;
                if (n > 0) {
                    sess.scrollViewportBottom();
                    if (sess.pty) |p| _ = p.writeInput(utf8[0..n]);
                }
            }
            return;
        }
        self.pending_high_surrogate = null;
        if (unit >= 0x20 and unit != 0x7F) {
            var utf8: [4]u8 = undefined;
            const u16_slice = [_]u16{unit};
            const n = std.unicode.utf16LeToUtf8(&utf8, &u16_slice) catch 0;
            if (n > 0) {
                sess.scrollViewportBottom();
                if (sess.pty) |p| _ = p.writeInput(utf8[0..n]);
            }
        }
    }

    fn cursorClientPos(self: *const App) win32.POINT {
        const cw = @max(1, self.renderer.metrics.cell_w);
        const ch = @max(1, self.renderer.metrics.cell_h);
        if (self.tabs.activeTabConst()) |at| {
            if (at.root.findLeafConst(at.active_pane_id)) |l| {
                if (self.tabs.findSessionById(l.session_id)) |s| {
                    return .{
                        .x = l.grid_x + @as(i32, @intCast(s.render_cache.cursor_x)) * cw,
                        .y = l.grid_y + @as(i32, @intCast(s.render_cache.cursor_y)) * ch,
                    };
                }
            }
        }
        return .{ .x = 0, .y = 0 };
    }

    fn updateImePosition(self: *App, hwnd: win32.HWND) void {
        const himc = win32.ImmGetContext(hwnd) orelse return;
        defer _ = win32.ImmReleaseContext(hwnd, himc);
        const pt = self.cursorClientPos();
        const ch = @max(1, self.renderer.metrics.cell_h);
        var cf: win32.COMPOSITIONFORM = .{
            .dwStyle = win32.CFS_POINT,
            .ptCurrentPos = pt,
        };
        _ = win32.ImmSetCompositionWindow(himc, &cf);
        var cand: win32.CANDIDATEFORM = .{
            .dwIndex = 0,
            .dwStyle = win32.CFS_CANDIDATEPOS,
            .ptCurrentPos = .{ .x = pt.x, .y = pt.y + ch },
        };
        _ = win32.ImmSetCandidateWindow(himc, &cand);
    }

    pub fn onImeStartComposition(self: *App, hwnd: win32.HWND) void {
        self.ime_comp_len = 0;
        self.ime_cursor_pos = 0;
        self.updateImePosition(hwnd);
    }

    pub fn onImeEndComposition(self: *App) void {
        if (self.ime_comp_len != 0) {
            self.ime_comp_len = 0;
            self.ime_cursor_pos = 0;
            self.needs_render = true;
        }
    }

    pub fn onImeComposition(self: *App, hwnd: win32.HWND, lparam: win32.LPARAM) void {
        if (lparam == 0) {
            self.onImeEndComposition();
            return;
        }
        const flags: win32.DWORD = @truncate(@as(usize, @bitCast(lparam)));
        const himc = win32.ImmGetContext(hwnd) orelse return;
        defer _ = win32.ImmReleaseContext(hwnd, himc);

        if ((flags & win32.GCS_RESULTSTR) != 0) {
            const bytes_needed = win32.ImmGetCompositionStringW(himc, win32.GCS_RESULTSTR, null, 0);
            if (bytes_needed > 0) {
                const u16_count: usize = @intCast(@divTrunc(bytes_needed, 2));
                if (self.allocator.alloc(u16, u16_count)) |buf| {
                    defer self.allocator.free(buf);
                    const read_bytes = win32.ImmGetCompositionStringW(himc, win32.GCS_RESULTSTR, buf.ptr, @intCast(u16_count * 2));
                    if (read_bytes > 0) {
                        const actual_u16: usize = @intCast(@divTrunc(read_bytes, 2));
                        self.sendUtf16SliceAsInput(buf[0..actual_u16]);
                    }
                } else |_| {}
            }
            self.ime_comp_len = 0;
            self.ime_cursor_pos = 0;
            self.needs_render = true;
        }

        if ((flags & win32.GCS_COMPSTR) != 0) {
            const bytes_needed = win32.ImmGetCompositionStringW(himc, win32.GCS_COMPSTR, null, 0);
            if (bytes_needed > 0) {
                const avail_u16 = @min(@as(usize, @intCast(@divTrunc(bytes_needed, 2))), self.ime_comp_utf16.len);
                const read_bytes = win32.ImmGetCompositionStringW(himc, win32.GCS_COMPSTR, &self.ime_comp_utf16, @intCast(avail_u16 * 2));
                self.ime_comp_len = if (read_bytes > 0) @min(avail_u16, @as(usize, @intCast(@divTrunc(read_bytes, 2)))) else 0;
                const cpos = win32.ImmGetCompositionStringW(himc, win32.GCS_CURSORPOS, null, 0);
                self.ime_cursor_pos = if (cpos >= 0) @intCast(cpos) else @intCast(self.ime_comp_len);
            } else {
                self.ime_comp_len = 0;
                self.ime_cursor_pos = 0;
            }
            self.needs_render = true;
        }
        self.updateImePosition(hwnd);
    }

    fn paneMouseCtx(self: *const App, leaf: *const layout.Leaf) keyboard.MouseSizeContext {
        const px: u32 = @intCast(@max(0, leaf.grid_x - leaf.rect.x));
        const py: u32 = @intCast(@max(0, leaf.grid_y - leaf.rect.y));
        return .{
            .client_w = @intCast(@max(1, leaf.rect.w)),
            .client_h = @intCast(@max(1, leaf.rect.h)),
            .cell_w = @intCast(@max(1, self.renderer.metrics.cell_w)),
            .cell_h = @intCast(@max(1, self.renderer.metrics.cell_h)),
            .pad_top = py,
            .pad_bottom = py,
            .pad_left = px,
            .pad_right = px,
        };
    }

    pub fn onCaptureChanged(self: *App) void {
        self.selecting = false;
        self.dragging_split_id = null;
        self.dragging_tab_id = 0;
    }

    fn applyActiveDragSelection(self: *App, col: u16, row: u16) void {
        const sess = self.tabs.findSessionById(self.sel_session_id) orelse return;
        const anchor: selection.AnchorPoint = self.sel_anchor orelse .{ .col = self.sel_anchor_col, .screen_row = self.sel_anchor_row };
        switch (self.sel_mode) {
            .char => selection.setSelectionScreenSpan(sess, anchor, col, row),
            .word => selection.extendWordSelection(sess, anchor, col, row),
            .line => selection.extendLineSelection(sess, anchor, row),
        }
        self.needs_render = true;
    }

    pub fn onLButtonDown(self: *App, hwnd: win32.HWND, sx: i32, sy: i32) void {
        if (self.modal_kind == .paste_review) {
            self.paste_mouse_buttons |= 1;
            if (!self.renderer.modal_rects.visible) {
                self.closeModalOverlay();
                return;
            }
        }
        // -1. Active modal overlay consumes clicks safely
        if (self.modal_kind != .none and self.renderer.modal_rects.visible) {
            const mr = self.renderer.modal_rects;
            if (!mr.box.contains(sx, sy) or mr.close_btn.contains(sx, sy)) {
                self.closeModalOverlay();
                return;
            }
            if (self.modal_kind == .profile_chooser) {
                for (0..mr.row_count) |ri| {
                    if (mr.row_rects[ri].contains(sx, sy)) {
                        self.launchChooserIndex(ri + mr.row_first);
                        return;
                    }
                }
            } else if (self.modal_kind == .workspace_manager) {
                for (0..mr.row_count) |ri| {
                    if (mr.row_rects[ri].contains(sx, sy)) {
                        self.workspaceSelectVisibleIndex(ri + mr.row_first);
                        self.needs_render = true;
                        return;
                    }
                }
            }
            return;
        }

        // 0. Search bar hit testing (clicks stay inside the search overlay)
        if (self.search_open and self.renderer.search_bar_rects.visible and self.renderer.search_bar_rects.box.contains(sx, sy)) {
            const sr_rects = self.renderer.search_bar_rects;
            if (sr_rects.close_btn.contains(sx, sy)) {
                self.closeSearchOverlay();
            } else if (sr_rects.next_btn.contains(sx, sy)) {
                self.stepSearchGlobal(true);
            } else if (sr_rects.prev_btn.contains(sx, sy)) {
                self.stepSearchGlobal(false);
            } else if (sr_rects.case_btn.contains(sx, sy)) {
                self.handleAction(.toggle_search_case);
            } else if (sr_rects.regex_btn.contains(sx, sy)) {
                self.handleAction(.toggle_search_regex);
            } else if (sr_rects.scope_btn.contains(sx, sy)) {
                self.handleAction(.toggle_search_scope);
            } else {
                self.search_focused = true;
                self.needs_render = true;
            }
            return;
        }
        if (self.search_focused) {
            self.search_focused = false;
            self.needs_render = true;
        }

        // 1. Tab strip click / close / reorder drag start
        if (self.last_tab_strip_rect) |sr| {
            if (sr.contains(sx, sy)) {
                for (self.tabs.tabs.items, 0..) |t, ti| {
                    if (t.close_rect.w > 0 and t.close_rect.contains(sx, sy)) {
                        self.closeTabInteractive(t.id, true);
                        return;
                    }
                    if (t.tab_rect.contains(sx, sy)) {
                        var req_qpc: i64 = 0;
                        _ = win32.QueryPerformanceCounter(&req_qpc);
                        const old_s = self.tabs.activeSession();
                        if (self.tabs.selectTabIndex(ti)) {
                            self.pending_tab_switch_qpc = req_qpc;
                            self.recomputeAllTabLayouts(true);
                            self.switchFocusTransition(old_s, self.tabs.activeSession());
                        }
                        self.dragging_tab_id = t.id;
                        self.dragging_tab_moved = false;
                        self.tab_drag_start_x = sx;
                        _ = win32.SetCapture(hwnd);
                        return;
                    }
                }
                return;
            }
        }

        // 2. Pane splitter drag start
        const at = self.tabs.activeTab() orelse return;
        if (at.root.findSplitterAtPoint(sx, sy, window.dipToPx(self.dpi, 5), at.maximized_pane_id)) |branch| {
            self.dragging_split_id = branch.split_id;
            self.hovered_split_id = branch.split_id;
            self.last_split_resize_qpc = 0;
            _ = win32.SetCapture(hwnd);
            self.needs_render = true;
            return;
        }

        // 3. Target leaf lookup & focus switch if clicking inactive pane
        const leaf = at.root.findLeafAtPoint(sx, sy, at.maximized_pane_id) orelse return;
        const target_sess = self.tabs.findSessionById(leaf.session_id) orelse return;
        if (leaf.pane_id != at.active_pane_id) {
            const old_s = self.tabs.activeSession();
            at.active_pane_id = leaf.pane_id;
            self.switchFocusTransition(old_s, target_sess);
        }

        const pos = window.leafPxToGrid(leaf, self.renderer.metrics.cell_w, self.renderer.metrics.cell_h, sx, sy);
        if (!pos.in_grid) return;

        const mods = keyboard.readWin32Mods();
        if (keyboard.tryForwardMouse(target_sess, self.paneMouseCtx(leaf), c.GHOSTTY_MOUSE_ACTION_PRESS, c.GHOSTTY_MOUSE_BUTTON_LEFT, sx - leaf.rect.x, sy - leaf.rect.y, mods, true)) {
            return;
        }

        const now_tick = win32.GetTickCount();
        const dbl_ms = win32.GetDoubleClickTime();
        const same_cell = (pos.col == self.last_click_col and pos.row == self.last_click_row and self.sel_pane_id == leaf.pane_id);
        if (same_cell and (now_tick -% self.last_click_tick) <= dbl_ms and self.click_count == 2) {
            self.click_count = 3;
            self.last_click_tick = now_tick;
            self.selecting = true;
            self.sel_pane_id = leaf.pane_id;
            self.sel_session_id = target_sess.id;
            self.drag_moved = true;
            self.sel_mode = .line;
            self.sel_anchor_col = pos.col;
            self.sel_anchor_row = pos.row;
            self.last_drag_col = pos.col;
            self.last_drag_row = pos.row;
            self.sel_anchor = selection.selectLineAt(target_sess, pos.col, pos.row);
            self.needs_render = true;
            _ = win32.SetCapture(hwnd);
            return;
        }

        self.click_count = 1;
        self.last_click_tick = now_tick;
        self.last_click_col = pos.col;
        self.last_click_row = pos.row;
        self.sel_mode = .char;
        self.selecting = true;
        self.sel_pane_id = leaf.pane_id;
        self.sel_session_id = target_sess.id;
        self.drag_moved = false;
        self.sel_anchor_col = pos.col;
        self.sel_anchor_row = pos.row;
        self.last_drag_col = pos.col;
        self.last_drag_row = pos.row;
        self.sel_anchor = selection.getAnchorAtViewport(target_sess, pos.col, pos.row);
        _ = win32.SetCapture(hwnd);
    }

    pub fn onLButtonDblClk(self: *App, hwnd: win32.HWND, sx: i32, sy: i32) void {
        if (self.modal_kind == .paste_review) {
            self.paste_mouse_buttons |= 1;
            return;
        }
        const at = self.tabs.activeTab() orelse return;
        const leaf = at.root.findLeafAtPoint(sx, sy, at.maximized_pane_id) orelse return;
        const target_sess = self.tabs.findSessionById(leaf.session_id) orelse return;
        const pos = window.leafPxToGrid(leaf, self.renderer.metrics.cell_w, self.renderer.metrics.cell_h, sx, sy);
        if (!pos.in_grid) return;

        const mods = keyboard.readWin32Mods();
        if (keyboard.tryForwardMouse(target_sess, self.paneMouseCtx(leaf), c.GHOSTTY_MOUSE_ACTION_PRESS, c.GHOSTTY_MOUSE_BUTTON_LEFT, sx - leaf.rect.x, sy - leaf.rect.y, mods, true)) {
            return;
        }

        self.click_count = 2;
        self.last_click_tick = win32.GetTickCount();
        self.last_click_col = pos.col;
        self.last_click_row = pos.row;
        self.sel_mode = .word;
        self.selecting = true;
        self.sel_pane_id = leaf.pane_id;
        self.sel_session_id = target_sess.id;
        self.drag_moved = true;
        self.sel_anchor_col = pos.col;
        self.sel_anchor_row = pos.row;
        self.last_drag_col = pos.col;
        self.last_drag_row = pos.row;
        self.sel_anchor = selection.selectWordAt(target_sess, pos.col, pos.row);
        self.needs_render = true;
        _ = win32.SetCapture(hwnd);
    }

    pub fn onMouseMove(self: *App, sx: i32, sy: i32, wparam: win32.WPARAM) void {
        if (self.modal_kind == .paste_review) return;
        self.metrics.diag_mousemove_count += 1;

        if (self.dragging_tab_id != 0) {
            if (@abs(sx - self.tab_drag_start_x) > 8) self.dragging_tab_moved = true;
            if (self.dragging_tab_moved) {
                if (self.tabs.findTabIndexById(self.dragging_tab_id)) |cur_idx| {
                    for (self.tabs.tabs.items, 0..) |t, target_idx| {
                        if (t.tab_rect.w > 0 and sx >= t.tab_rect.x and sx < t.tab_rect.right() and target_idx != cur_idx) {
                            if (self.tabs.moveTab(cur_idx, target_idx)) {
                                self.recomputeAllTabLayouts(false);
                                self.needs_render = true;
                                break;
                            }
                        }
                    }
                }
            }
            return;
        }

        if (self.dragging_split_id) |sid| {
            if (self.tabs.activeTab()) |at| {
                if (at.root.findBranch(sid)) |b| {
                    if (layout.updateSplitRatioFromPoint(b, sx, sy)) {
                        var now: i64 = 0;
                        _ = win32.QueryPerformanceCounter(&now);
                        const throttle_us = if (self.last_split_resize_qpc != 0) self.metrics.qpcToUs(now - self.last_split_resize_qpc) else 20_000.0;
                        const sync_pty = (throttle_us >= 12_000.0);
                        self.recomputeAllTabLayouts(sync_pty);
                        if (sync_pty) self.last_split_resize_qpc = now;
                        self.needs_render = true;
                    }
                }
            }
            return;
        }

        if (self.selecting) {
            const at = self.tabs.activeTabConst() orelse return;
            const leaf = @constCast(at.root).findLeaf(self.sel_pane_id) orelse return;
            const sess = self.tabs.findSessionById(self.sel_session_id) orelse return;
            const pos = window.leafPxToGrid(leaf, self.renderer.metrics.cell_w, self.renderer.metrics.cell_h, sx, sy);
            const cur_anchor = selection.getAnchorAtViewport(sess, pos.col, pos.row);
            const anchor_diff = if (self.sel_anchor != null and cur_anchor != null)
                (cur_anchor.?.col != self.sel_anchor.?.col or cur_anchor.?.screen_row != self.sel_anchor.?.screen_row)
            else
                (pos.col != self.sel_anchor_col or pos.row != self.sel_anchor_row);
            if (anchor_diff) self.drag_moved = true;
            self.last_drag_col = pos.col;
            self.last_drag_row = pos.row;
            if (self.drag_moved) self.applyActiveDragSelection(pos.col, pos.row);
            return;
        }

        // Track tab/splitter hover ONLY when inside their narrow strips/dividers (keep client pane hover zero-render)
        var new_hov_tab: u64 = 0;
        var new_hov_close: u64 = 0;
        if (self.last_tab_strip_rect) |sr| {
            if (sr.contains(sx, sy)) {
                for (self.tabs.tabs.items) |t| {
                    if (t.tab_rect.contains(sx, sy)) {
                        new_hov_tab = t.id;
                        if (t.close_rect.w > 0 and t.close_rect.contains(sx, sy)) {
                            new_hov_close = t.id;
                        }
                        break;
                    }
                }
            }
        }
        if (new_hov_tab != self.hovered_tab_id or new_hov_close != self.hovered_close_tab_id) {
            self.hovered_tab_id = new_hov_tab;
            self.hovered_close_tab_id = new_hov_close;
            self.needs_render = true;
        }

        if (self.tabs.activeTab()) |at| {
            const hov_b = at.root.findSplitterAtPoint(sx, sy, window.dipToPx(self.dpi, 5), at.maximized_pane_id);
            const next_sid: ?u64 = if (hov_b) |hb| hb.split_id else null;
            if ((next_sid == null) != (self.hovered_split_id == null) or (next_sid != null and next_sid.? != self.hovered_split_id.?)) {
                self.hovered_split_id = next_sid;
                self.needs_render = true;
            }
            if (at.root.findLeafAtPoint(sx, sy, at.maximized_pane_id)) |leaf| {
                if (self.tabs.findSessionById(leaf.session_id)) |sess| {
                    const btn: ?c.GhosttyMouseButton = if ((wparam & 0x0001) != 0)
                        c.GHOSTTY_MOUSE_BUTTON_LEFT
                    else if ((wparam & 0x0002) != 0)
                        c.GHOSTTY_MOUSE_BUTTON_RIGHT
                    else if ((wparam & 0x0010) != 0)
                        c.GHOSTTY_MOUSE_BUTTON_MIDDLE
                    else
                        null;
                    const mods = keyboard.readWin32Mods();
                    const prev_need = self.needs_render;
                    _ = keyboard.tryForwardMouse(sess, self.paneMouseCtx(leaf), c.GHOSTTY_MOUSE_ACTION_MOTION, btn, sx - leaf.rect.x, sy - leaf.rect.y, mods, (wparam & 0x0013) != 0);
                    if (!prev_need and self.needs_render) {
                        self.metrics.diag_client_mouse_renders += 1;
                    }
                }
            }
        }
    }

    pub fn onLButtonUp(self: *App, sx: i32, sy: i32, wparam: win32.WPARAM) void {
        if ((self.paste_mouse_buttons & 1) != 0) {
            self.paste_mouse_buttons &= ~@as(u8, 1);
            return;
        }
        if (self.modal_kind == .paste_review) return;
        if (self.dragging_tab_id != 0) {
            self.dragging_tab_id = 0;
            self.dragging_tab_moved = false;
            _ = win32.ReleaseCapture();
            self.needs_render = true;
            return;
        }
        if (self.dragging_split_id != null) {
            self.dragging_split_id = null;
            _ = win32.ReleaseCapture();
            self.recomputeAllTabLayouts(true);
            self.needs_render = true;
            return;
        }
        if (self.selecting) {
            self.selecting = false;
            _ = win32.ReleaseCapture();
            const at = self.tabs.activeTabConst() orelse return;
            const leaf = @constCast(at.root).findLeaf(self.sel_pane_id) orelse return;
            const sess = self.tabs.findSessionById(self.sel_session_id) orelse return;
            const pos = window.leafPxToGrid(leaf, self.renderer.metrics.cell_w, self.renderer.metrics.cell_h, sx, sy);
            if (self.drag_moved) {
                self.applyActiveDragSelection(pos.col, pos.row);
            } else {
                selection.clearSelection(sess);
                self.sel_session_id = 0;
                self.sel_pane_id = 0;
                self.sel_anchor = null;
                self.needs_render = true;
            }
            return;
        }
        if (self.tabs.activeTab()) |at| {
            if (at.root.findLeafAtPoint(sx, sy, at.maximized_pane_id)) |leaf| {
                if (self.tabs.findSessionById(leaf.session_id)) |sess| {
                    const mods = keyboard.readWin32Mods();
                    _ = keyboard.tryForwardMouse(sess, self.paneMouseCtx(leaf), c.GHOSTTY_MOUSE_ACTION_RELEASE, c.GHOSTTY_MOUSE_BUTTON_LEFT, sx - leaf.rect.x, sy - leaf.rect.y, mods, (wparam & 0x0012) != 0);
                }
            }
        }
    }

    pub fn onRButtonDown(self: *App, sx: i32, sy: i32) void {
        if (self.modal_kind == .paste_review) {
            self.paste_mouse_buttons |= 2;
            return;
        }
        const at = self.tabs.activeTab() orelse return;
        const leaf = at.root.findLeafAtPoint(sx, sy, at.maximized_pane_id) orelse return;
        const sess = self.tabs.findSessionById(leaf.session_id) orelse return;
        const mods = keyboard.readWin32Mods();
        _ = keyboard.tryForwardMouse(sess, self.paneMouseCtx(leaf), c.GHOSTTY_MOUSE_ACTION_PRESS, c.GHOSTTY_MOUSE_BUTTON_RIGHT, sx - leaf.rect.x, sy - leaf.rect.y, mods, true);
    }

    pub fn onRButtonUp(self: *App, sx: i32, sy: i32, wparam: win32.WPARAM) void {
        if ((self.paste_mouse_buttons & 2) != 0) {
            self.paste_mouse_buttons &= ~@as(u8, 2);
            return;
        }
        if (self.modal_kind == .paste_review) return;
        const at = self.tabs.activeTab() orelse return;
        const leaf = at.root.findLeafAtPoint(sx, sy, at.maximized_pane_id) orelse return;
        const sess = self.tabs.findSessionById(leaf.session_id) orelse return;
        const mods = keyboard.readWin32Mods();
        if (keyboard.tryForwardMouse(sess, self.paneMouseCtx(leaf), c.GHOSTTY_MOUSE_ACTION_RELEASE, c.GHOSTTY_MOUSE_BUTTON_RIGHT, sx - leaf.rect.x, sy - leaf.rect.y, mods, (wparam & 0x0011) != 0)) {
            return;
        }
        if (selection.hasActiveSelection(sess)) {
            if (selection.copySelectionToClipboard(sess, self.hwnd)) {
                selection.clearSelection(sess);
                self.selecting = false;
                self.sel_session_id = 0;
                self.sel_pane_id = 0;
                self.sel_anchor = null;
                self.needs_render = true;
            }
        } else {
            self.pasteFromClipboardChecked(sess.id);
        }
    }

    pub fn onMButtonDown(self: *App, sx: i32, sy: i32) void {
        if (self.modal_kind == .paste_review) {
            self.paste_mouse_buttons |= 4;
            return;
        }
        const at = self.tabs.activeTab() orelse return;
        const leaf = at.root.findLeafAtPoint(sx, sy, at.maximized_pane_id) orelse return;
        const sess = self.tabs.findSessionById(leaf.session_id) orelse return;
        const mods = keyboard.readWin32Mods();
        _ = keyboard.tryForwardMouse(sess, self.paneMouseCtx(leaf), c.GHOSTTY_MOUSE_ACTION_PRESS, c.GHOSTTY_MOUSE_BUTTON_MIDDLE, sx - leaf.rect.x, sy - leaf.rect.y, mods, true);
    }

    pub fn onMButtonUp(self: *App, sx: i32, sy: i32, wparam: win32.WPARAM) void {
        if ((self.paste_mouse_buttons & 4) != 0) {
            self.paste_mouse_buttons &= ~@as(u8, 4);
            return;
        }
        if (self.modal_kind == .paste_review) return;
        const at = self.tabs.activeTab() orelse return;
        const leaf = at.root.findLeafAtPoint(sx, sy, at.maximized_pane_id) orelse return;
        const sess = self.tabs.findSessionById(leaf.session_id) orelse return;
        const mods = keyboard.readWin32Mods();
        _ = keyboard.tryForwardMouse(sess, self.paneMouseCtx(leaf), c.GHOSTTY_MOUSE_ACTION_RELEASE, c.GHOSTTY_MOUSE_BUTTON_MIDDLE, sx - leaf.rect.x, sy - leaf.rect.y, mods, (wparam & 0x0003) != 0);
    }

    pub fn onMouseWheel(self: *App, px: i32, py: i32, delta_i16: i16, wparam: win32.WPARAM) void {
        if (self.modal_kind == .paste_review) {
            _ = self.validatePasteReview() orelse return;
            if (self.paste_review) |*review| for (0..3) |_| review.vertical(delta_i16 < 0);
            self.needs_render = true;
            return;
        }
        const at = self.tabs.activeTab() orelse return;
        const leaf = at.root.findLeafAtPoint(px, py, at.maximized_pane_id) orelse return;
        const sess = self.tabs.findSessionById(leaf.session_id) orelse return;
        const mods = keyboard.readWin32Mods();
        const wheel_btn: c.GhosttyMouseButton = if (delta_i16 > 0) c.GHOSTTY_MOUSE_BUTTON_FOUR else c.GHOSTTY_MOUSE_BUTTON_FIVE;
        if (!self.selecting and keyboard.tryForwardMouse(sess, self.paneMouseCtx(leaf), c.GHOSTTY_MOUSE_ACTION_PRESS, wheel_btn, px - leaf.rect.x, py - leaf.rect.y, mods, (wparam & 0x0013) != 0)) {
            return;
        }
        const lines_delta: isize = if (delta_i16 > 0) -3 else 3;
        sess.scrollViewportLines(lines_delta);
        if (self.selecting and self.sel_session_id == sess.id) {
            self.drag_moved = true;
            self.applyActiveDragSelection(self.last_drag_col, self.last_drag_row);
        } else {
            self.needs_render = true;
        }
    }

    pub fn onPaint(self: *App) void {
        self.metrics.diag_paint_count += 1;
        self.needs_render = true;
    }

    // ---- Test Script Dispatch (UI Thread Sync + Worker) ----

    fn processPendingScriptRequest(self: *App) void {
        var req: ScriptRequest = .{};
        {
            self.script_mutex.lock();
            if (!self.script_req.active) {
                self.script_mutex.unlock();
                return;
            }
            req = self.script_req;
            self.script_mutex.unlock();
        }

        var req_result = false;
        const arg = req.arg_buf[0..req.arg_len];
        switch (req.kind) {
            .poll_text => {
                if (req.index == std.math.maxInt(usize)) {
                    if (self.tabs.activeSession()) |s| req_result = s.containsViewportText(arg);
                } else {
                    req_result = self.tabHasViewportText(req.index, arg);
                }
            },
            .none => {},
            .exec_action => {
                if (schema.actions.ActionId.fromString(arg)) |act| {
                    self.handleAction(act);
                } else {
                    self.abortTestScript();
                }
            },
            .new_tab_profile => {
                self.openNewTab(if (arg.len > 0) arg else null);
            },
            .split_h_profile => {
                self.splitPane(.horizontal, if (arg.len > 0) arg else null);
            },
            .split_v_profile => {
                self.splitPane(.vertical, if (arg.len > 0) arg else null);
            },
            .rename_tab => {
                if (self.tabs.activeTab()) |at| {
                    at.setCustomName(arg);
                    self.needs_render = true;
                    if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
                }
            },
            .rename_session => {
                if (self.tabs.activeSession()) |s| {
                    s.setUserAssignedName(arg);
                    self.needs_render = true;
                    if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
                }
            },
            .snapshot => {
                if (self.tabs.activeSession()) |s| {
                    s.dumpSnapshotText(
                        self.io,
                        arg,
                        s.render_cache.cursor_x,
                        s.render_cache.cursor_y,
                        s.render_cache.cursor_visible,
                    );
                }
            },
            .snapshot_layout => self.dumpLayoutSnapshot(arg),
            .protocol_collection => {
                for (self.tabs.sessions.items) |session| session.setProtocolInspection(std.mem.eql(u8, arg, "on")) catch {
                    req_result = false;
                };
            },
            .snapshot_resources => {
                const bytes = self.resourceSnapshotAlloc() catch return;
                defer self.allocator.free(bytes);
                req_result = output_export.writeAtomicBinary(self.allocator, arg, bytes, false) == .written;
            },
            .drag_splitter => {
                if (self.tabs.activeTab()) |at| {
                    var divs = std.ArrayList(layout.SplitNode.DividerInfo).empty;
                    defer divs.deinit(self.allocator);
                    at.root.collectDividerInfoConst(self.allocator, &divs) catch {};
                    if (divs.items.len > 0) {
                        const di = divs.items[@min(req.index, divs.items.len - 1)];
                        if (at.root.findBranch(di.split_id)) |b| {
                            const target_x = di.rect.centerX() + req.dx;
                            const target_y = di.rect.centerY() + req.dy;
                            if (layout.updateSplitRatioFromPoint(b, target_x, target_y)) {
                                self.recomputeAllTabLayouts(true);
                                self.needs_render = true;
                                if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
                            }
                        }
                    }
                }
            },
            .click_tab => {
                if (req.index < self.tabs.tabs.items.len) {
                    const tr = self.tabs.tabs.items[req.index].tab_rect;
                    if (tr.w > 0) {
                        self.onLButtonDown(self.hwnd, tr.centerX(), tr.centerY());
                        self.onLButtonUp(tr.centerX(), tr.centerY(), 0);
                    }
                }
            },
            .click_pane => {
                if (self.tabs.activeTab()) |at| {
                    var leaves = std.ArrayList(*layout.Leaf).empty;
                    defer leaves.deinit(self.allocator);
                    at.root.collectLeaves(self.allocator, &leaves) catch {};
                    if (req.index < leaves.items.len) {
                        const lr = leaves.items[req.index].rect;
                        if (lr.w > 0) {
                            self.onLButtonDown(self.hwnd, lr.centerX(), lr.centerY());
                            self.onLButtonUp(lr.centerX(), lr.centerY(), 0);
                        }
                    }
                }
            },
            .send_hotkey => {
                const vk: u16 = @intCast(req.index & 0xFFFF);
                const mods: c.GhosttyMods = @intCast(@as(u32, @bitCast(req.dx)));
                self.dispatchKeyDown(vk, 0, false, false, &.{}, mods);
            },
            .ui_text => {
                const units = std.unicode.utf8ToUtf16LeAlloc(self.allocator, arg) catch null;
                if (units) |text| {
                    defer self.allocator.free(text);
                    if (self.modal_kind == .none and !self.renaming_tab and !(self.search_open and self.search_focused)) {
                        // Script text is many key events, not one arbitrarily
                        // large ToUnicodeEx packet. Keep UTF-16 pairs together.
                        var offset: usize = 0;
                        while (offset < text.len) {
                            const n: usize = if (text[offset] >= 0xd800 and text[offset] <= 0xdbff and offset + 1 < text.len) 2 else 1;
                            self.dispatchKeyDown(win32.VK_PACKET, 0, false, false, text[offset..][0..n], 0);
                            self.onKeyUp(win32.VK_PACKET, 0, false);
                            offset += n;
                        }
                    } else self.dispatchKeyDown(win32.VK_PACKET, 0, false, false, text, 0);
                }
            },
            .workspace_manager_at => self.openWorkspaceManagerAt(arg) catch self.abortTestScript(),
            .search_open => self.openSearchOverlay(),
            .search_clear => {
                self.search_query_len = 0;
                self.executeSearchAcrossScope(false);
            },
            .search_type => {
                if (!self.search_open) self.openSearchOverlay();
                self.appendSearchQueryUtf8(arg);
                self.executeSearchAcrossScope(true);
            },
            .search_next => self.stepSearchGlobal(true),
            .search_prev => self.stepSearchGlobal(false),
            .search_close => self.closeSearchOverlay(),
            .snapshot_search => self.dumpSearchSnapshot(arg),
            .open_profile_chooser => {
                const mode: ChooserTarget = if (std.mem.eql(u8, arg, "split_v"))
                    .split_v
                else if (std.mem.eql(u8, arg, "split_h"))
                    .split_h
                else if (std.mem.eql(u8, arg, "new_window"))
                    .new_window
                else if (std.mem.eql(u8, arg, "equivalent_dir"))
                    .equivalent_dir
                else
                    .new_tab;
                self.openProfileChooserModal(mode);
            },
            .inspect_env => self.openEnvInspectorModal(),
            .modal_close => self.closeModalOverlay(),
            .modal_select => {
                if (self.modal_kind == .profile_chooser) {
                    self.launchChooserIndex(req.index);
                    req_result = true;
                }
            },
            .switch_profile_cwd => {
                req_result = self.openEquivalentDirectoryForProfileId(arg);
            },
            .simulate_drop => {
                req_result = self.handleSimulatedDropScript(arg, req.dx, req.dy);
            },
            .copy_dir => self.copyActiveCwdOrSelection(.copy_raw_cwd),
            .copy_path_wsl => self.copyActiveCwdOrSelection(.wsl),
            .copy_path_windows => self.copyActiveCwdOrSelection(.windows),
            .copy_path_posix => self.copyActiveCwdOrSelection(.posix),
            .open_hyperlink => {
                req_result = self.openHyperlinkCandidate(arg, false);
            },
            .open_explorer_check => {
                if (self.tabs.activeSession()) |as| {
                    const ex = env_desktop.resolveSessionDirectoryForExplorer(as);
                    req_result = ex.ok;
                    if (ex.ok) {
                        var msg: [192]u8 = undefined;
                        self.setStatusBanner(std.fmt.bufPrint(&msg, "Explorer target: {s}", .{ex.resolvedPath()}) catch "Explorer ready");
                    } else {
                        self.setStatusBanner(ex.error_msg);
                    }
                }
            },
            .snapshot_interop => self.dumpInteropSnapshot(arg),
            .test_image_rollback => if (comptime @import("graphics/store.zig").available) {
                const verified = verified: {
                    const gfx = self.renderer.gfx orelse break :verified false;
                    const sess = self.tabs.activeSession() orelse break :verified false;
                    sess.mutex.lock();
                    defer sess.mutex.unlock();
                    const store = sess.graphics_store orelse break :verified false;
                    break :verified switch (req.index) {
                        3, 4 => store.testReplacementRollback(gfx, @intCast(req.index - 2)),
                        5, 6 => store.testRestorationRollback(gfx, @intCast(req.index - 4)),
                        else => store.testTextureRollback(gfx, @intCast(req.index)),
                    };
                };
                if (!verified) self.abortTestScript();
            },
            .test_kitty_batch => if (comptime @import("graphics/store.zig").available) {
                if (!self.testKittyBatch(req.index)) self.abortTestScript();
            },
            .test_recovery => if (comptime @import("graphics/store.zig").available) {
                if (req.index == 0 or req.index == 6) {
                    if (self.renderer.gfx == null or self.recovery_pending or self.recovery_test_failures != 0 or
                        bridge.ce_gfx_test_live_contexts() != 1 or
                        (req.index != 6 and self.recoveryFingerprint() != self.recovery_test_hash) or
                        (req.index != 6 and @import("graphics/store.zig").diagnostics(self.tabs.activeSession().?.graphics_store).process_cpu_bytes != self.recovery_test_cpu_bytes) or
                        (!self.is_minimized and self.metrics.frames_presented <= self.recovery_test_frames) or
                        self.recovery_loop_turns - self.recovery_test_loop_base > 1000 or
                        self.recovery_attempts != self.recovery_test_base + self.recovery_test_expected_attempts or
                        self.recovery_completed_ms -| self.recovery_test_started < self.recovery_test_min_ms)
                        self.abortTestScript();
                    for (self.tabs.sessions.items) |session| {
                        if (session.pty) |pty| if (!pty.in_queue.releaseTestReplies()) self.abortTestScript();
                    }
                    if (!self.hide_window_for_testing) _ = win32.ShowWindow(self.hwnd, win32.SW_RESTORE);
                } else {
                    self.recovery_test_stage = if (req.index == 5 or req.index == 7 or req.index == 9 or req.index == 10) 3 else @intCast(req.index);
                    if (req.index == 9) self.is_occluded = true;
                    self.recovery_test_failures = if (req.index == 7) 6 else 3;
                    self.recovery_test_expected_attempts = self.recovery_test_failures + 1;
                    self.recovery_test_min_ms = if (req.index == 7) 3400 else 600;
                    self.recovery_test_started = win32.GetTickCount64();
                    self.recovery_test_base = self.recovery_attempts;
                    self.recovery_test_loop_base = self.recovery_loop_turns;
                    self.recovery_test_hash = self.recoveryFingerprint();
                    self.recovery_test_cpu_bytes = @import("graphics/store.zig").diagnostics(self.tabs.activeSession().?.graphics_store).process_cpu_bytes;
                    self.recovery_test_frames = self.metrics.frames_presented;
                    for (self.tabs.sessions.items) |session| {
                        if (session.graphics_store == null) continue;
                        if (session.pty) |pty| _ = pty.in_queue.holdTestReplies();
                        {
                            session.mutex.lock();
                            defer session.mutex.unlock();
                            if (session.graphics_store.?.images[0]) |image| {
                                self.renderer.frame_images.append(self.allocator, image) catch {
                                    self.abortTestScript();
                                    return;
                                };
                                image.retain();
                            }
                        }
                        session.processVtBytes("\x1b_Ga=t,i=1,s=1,v=1;/4AAQA==\x1b\\\x1b_Ga=t,i=2,s=1,v=1;/4AAQA==\x1b\\");
                    }
                    self.handleDeviceLoss();
                    const attempts = self.recovery_attempts;
                    self.handleDeviceLoss(); // Duplicate notices cannot bypass backoff.
                    if (self.recovery_attempts != attempts) self.abortTestScript();
                    self.settleGraphicsReplies();
                    for (self.tabs.sessions.items) |session| {
                        session.mutex.lock();
                        defer session.mutex.unlock();
                        const store = session.graphics_store orelse continue;
                        if (store.reply_len != 2 or
                            !std.mem.eql(u8, store.replyBytes(0) orelse "", "\x1b_Gi=1;ENOSPC\x1b\\") or
                            !std.mem.eql(u8, store.replyBytes(1) orelse "", "\x1b_Gi=2;ENOSPC\x1b\\")) self.abortTestScript();
                        for (store.images) |slot| if (slot) |image| {
                            if (image.previous != null) self.abortTestScript();
                        };
                    }
                    if (self.renderer.gfx != null or !self.recovery_pending or
                        self.recovery_test_failures != self.recovery_test_expected_attempts - 2 or bridge.ce_gfx_test_live_contexts() != 0)
                        self.abortTestScript();
                    if (req.index == 5 and !self.hide_window_for_testing) _ = win32.ShowWindow(self.hwnd, win32.SW_MINIMIZE);
                    if (req.index == 10) {
                        self.cfg.graphics_enabled = false;
                        for (self.tabs.sessions.items) |session| session.applyRuntimeConfig(self.cfg);
                    }
                }
            },
            .test_kitty_release => if (comptime @import("graphics/store.zig").available) {
                const released = released: {
                    const session = self.tabs.activeSession() orelse break :released false;
                    const pty = session.pty orelse break :released false;
                    if (req.index != 0 and !self.hide_window_for_testing) _ = win32.ShowWindow(self.hwnd, win32.SW_MINIMIZE);
                    break :released pty.in_queue.releaseTestReplies();
                };
                if (!released) self.abortTestScript();
            },
            .test_kitty_flood => if (comptime @import("graphics/store.zig").available) {
                const verified = verified: {
                    const session = self.tabs.activeSession() orelse break :verified false;
                    const pty = session.pty orelse break :verified false;
                    if (req.index == 0) {
                        _ = pty.in_queue.holdTestReplies();
                        break :verified pty.tryWriteGraphicsReply("?") == .accepted;
                    }
                    self.settleGraphicsReplies();
                    session.mutex.lock();
                    defer session.mutex.unlock();
                    const store = session.graphics_store orelse break :verified false;
                    break :verified session.graphics_waiting_for_reply_space and !store.replyCapacityAvailable() and store.replies[0].wire_len != 0;
                };
                if (!verified) self.abortTestScript();
            },
            .capture_frame => if (comptime @import("graphics/store.zig").available) {
                if (self.renderer.gfx) |gfx| {
                    if (std.unicode.utf8ToUtf16LeAlloc(self.allocator, arg) catch null) |path| {
                        defer self.allocator.free(path);
                        bridge.ce_gfx_request_test_capture(gfx, path.ptr, path.len);
                        self.renderFrame(false, false, false);
                    }
                }
            },
            .snapshot_modal => {
                self.renderFrame(false, false, false);
                self.dumpModalSnapshot(arg);
            },
            .paste_file => {
                // readFileAlloc's limit is exclusive. Admit one excess byte
                // so the actual UI admission path can reject it in regressions.
                const text = std.Io.Dir.cwd().readFileAlloc(self.io, arg, self.allocator, .limited(paste_mod.MaxBytes + 2)) catch {
                    self.abortTestScript();
                    return;
                };
                defer {
                    @memset(text, 0);
                    self.allocator.free(text);
                }
                if (self.tabs.activeSession()) |sess| self.pasteUtf8Checked(sess.id, text);
            },
            .snapshot_capture => {
                const session = self.tabs.activeSession() orelse return self.abortTestScript();
                session.mutex.lock();
                const copied: ?[]u8 = if (session.raw_capture) |capture| (if (!capture.recording) capture.serialize(self.allocator) catch null else null) else null;
                session.mutex.unlock();
                const bytes = copied orelse return self.abortTestScript();
                defer {
                    @memset(bytes, 0);
                    self.allocator.free(bytes);
                }
                if (output_export.writeAtomicBinary(self.allocator, arg, bytes, false) != .written) self.abortTestScript();
            },
        }

        {
            self.script_mutex.lock();
            self.script_req.result = req_result;
            self.script_req.active = false;
            self.script_cond.broadcast();
            self.script_mutex.unlock();
        }
    }

    fn checkTextViewportOnUi(self: *App, tab_index: ?usize, needle: []const u8) bool {
        self.script_mutex.lock();
        defer self.script_mutex.unlock();
        while (self.script_req.active and !self.exit_requested.load(.acquire)) {
            self.script_cond.timedWait(&self.script_mutex, 200);
        }
        if (self.exit_requested.load(.acquire)) return false;
        self.script_req.kind = .poll_text;
        schema.setSlice(&self.script_req.arg_buf, &self.script_req.arg_len, needle);
        self.script_req.dx = 0;
        self.script_req.dy = 0;
        self.script_req.index = tab_index orelse std.math.maxInt(usize);
        self.script_req.result = false;
        self.script_req.active = true;
        if (self.hwnd != null) {
            _ = win32.PostMessageW(self.hwnd, win32.WM_USER_VT_WAKE, 0, 0);
        }
        while (self.script_req.active and !self.exit_requested.load(.acquire)) {
            self.script_cond.timedWait(&self.script_mutex, 500);
        }
        return !self.script_req.active and self.script_req.result;
    }

    const SearchTarget = struct {
        tab_id: u64,
        pane_id: u64,
        sess: *Session,
    };

    fn collectScopeTargets(self: *App, out: *std.ArrayList(SearchTarget)) void {
        self.search_targets_incomplete = false;
        out.clearRetainingCapacity();
        var leaves = std.ArrayList(*layout.Leaf).empty;
        defer leaves.deinit(self.allocator);
        switch (self.search_scope) {
            .pane, .command => {
                if (self.tabs.activeTabConst()) |at| {
                    if (at.root.findLeafConst(at.active_pane_id)) |al| {
                        if (self.tabs.findSessionById(al.session_id)) |s| {
                            out.append(self.allocator, .{ .tab_id = at.id, .pane_id = al.pane_id, .sess = s }) catch {
                                self.search_targets_incomplete = true;
                            };
                        }
                    }
                }
            },
            .tab => {
                if (self.tabs.activeTabConst()) |at| {
                    leaves.clearRetainingCapacity();
                    at.root.collectLeaves(self.allocator, &leaves) catch {
                        self.search_targets_incomplete = true;
                    };
                    for (leaves.items) |l| {
                        if (self.tabs.findSessionById(l.session_id)) |s| {
                            out.append(self.allocator, .{ .tab_id = at.id, .pane_id = l.pane_id, .sess = s }) catch {
                                self.search_targets_incomplete = true;
                            };
                        }
                    }
                }
            },
            .window => {
                for (self.tabs.tabs.items) |t| {
                    leaves.clearRetainingCapacity();
                    t.root.collectLeaves(self.allocator, &leaves) catch {
                        self.search_targets_incomplete = true;
                    };
                    for (leaves.items) |l| {
                        if (self.tabs.findSessionById(l.session_id)) |s| {
                            out.append(self.allocator, .{ .tab_id = t.id, .pane_id = l.pane_id, .sess = s }) catch {
                                self.search_targets_incomplete = true;
                            };
                        }
                    }
                }
            },
        }
    }

    fn sessionInTargets(targets: []const SearchTarget, sid: u64) bool {
        for (targets) |tg| {
            if (tg.sess.id == sid) return true;
        }
        return false;
    }

    fn updateSearchAggregateSummary(self: *App, targets: []const SearchTarget) void {
        const active_sid: u64 = if (self.tabs.activeSession()) |as| as.id else 0;
        var total: usize = 0;
        var global_cur: usize = 0;
        var err_found = false;
        var any_truncated = self.search_targets_incomplete;
        self.search_error_len = 0;

        for (targets) |tg| {
            const sum = tg.sess.getSearchSummary();
            if (sum.has_error and !err_found) {
                err_found = true;
                schema.setSlice(&self.search_error_buf, &self.search_error_len, sum.errSlice());
            }
            any_truncated = any_truncated or sum.truncated;
            if (tg.sess.id == active_sid) {
                if (sum.selected) |sel_i| {
                    global_cur = total + sel_i + 1;
                }
            }
            total += sum.total;
        }
        self.search_total_matches = total;
        self.search_results_truncated = any_truncated;
        self.search_current_one_based = if (total == 0) 0 else global_cur;
        self.search_has_error = err_found;
    }

    fn openSearchOverlay(self: *App) void {
        self.renaming_tab = false;
        self.search_open = true;
        self.search_focused = true;
        if (self.search_query_len > 0) {
            self.executeSearchAcrossScope(true);
        }
        self.needs_render = true;
        if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    fn closeSearchOverlay(self: *App) void {
        self.search_open = false;
        self.search_focused = false;
        self.search_total_matches = 0;
        self.search_results_truncated = false;
        self.search_current_one_based = 0;
        self.search_has_error = false;
        self.search_error_len = 0;
        for (self.tabs.sessions.items) |s| s.clearSearch();
        self.needs_render = true;
        if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    fn appendSearchQueryUtf16(self: *App, units: []const u16) void {
        const utf8 = std.unicode.utf16LeToUtf8Alloc(self.allocator, units) catch return;
        defer self.allocator.free(utf8);
        self.appendSearchQueryUtf8(utf8);
    }

    fn appendSearchQueryUtf8(self: *App, utf8: []const u8) void {
        if (!std.unicode.utf8ValidateSlice(utf8)) return;
        var i: usize = 0;
        while (i < utf8.len) {
            const width = std.unicode.utf8ByteSequenceLength(utf8[i]) catch return;
            defer i += width;
            if (utf8[i] < 0x20 or utf8[i] == 0x7F) continue;
            if (width > self.search_query_buf.len - self.search_query_len) break;
            @memcpy(self.search_query_buf[self.search_query_len..][0..width], utf8[i..][0..width]);
            self.search_query_len += width;
        }
    }

    fn executeSearchAcrossScope(self: *App, auto_select: bool) void {
        var targets = std.ArrayList(SearchTarget).empty;
        defer targets.deinit(self.allocator);
        self.collectScopeTargets(&targets);

        for (self.tabs.sessions.items) |s| {
            if (!sessionInTargets(targets.items, s.id)) {
                s.clearSearch();
            }
        }

        const q = self.search_query_buf[0..self.search_query_len];
        const active_sid: u64 = if (self.tabs.activeSession()) |as| as.id else 0;

        for (targets.items) |tg| {
            const select = auto_select and (tg.sess.id == active_sid);
            if (self.search_scope == .command) {
                _ = selection.runCurrentCommandSearchQuery(tg.sess, q, self.search_case_sensitive, self.search_regex, select);
            } else {
                _ = tg.sess.runSearchQuery(q, self.search_case_sensitive, self.search_regex, select);
            }
        }

        // In tab/window scope, if active pane has 0 matches, auto-jump to first matching pane
        if (auto_select and q.len > 0 and targets.items.len > 1) {
            const active_hits = if (self.tabs.activeSession()) |as| as.getSearchSummary().total else 0;
            if (active_hits == 0) {
                for (targets.items) |tg| {
                    if (tg.sess.getSearchSummary().total > 0) {
                        self.focusSearchTarget(tg);
                        _ = tg.sess.selectSearchEdge(false);
                        break;
                    }
                }
            }
        }

        self.updateSearchAggregateSummary(targets.items);
        self.needs_render = true;
        if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    fn recomputeSearchOnFocusChange(self: *App) void {
        var targets = std.ArrayList(SearchTarget).empty;
        defer targets.deinit(self.allocator);
        self.collectScopeTargets(&targets);
        for (self.tabs.sessions.items) |s| {
            if (!sessionInTargets(targets.items, s.id)) {
                s.clearSearch();
            }
        }
        const q = self.search_query_buf[0..self.search_query_len];
        for (targets.items) |tg| {
            const sum = tg.sess.getSearchSummary();
            if (sum.total == 0 and !sum.has_error) {
                if (self.search_scope == .command) {
                    _ = selection.runCurrentCommandSearchQuery(tg.sess, q, self.search_case_sensitive, self.search_regex, false);
                } else {
                    _ = tg.sess.runSearchQuery(q, self.search_case_sensitive, self.search_regex, false);
                }
            }
        }
        self.updateSearchAggregateSummary(targets.items);
    }

    fn focusSearchTarget(self: *App, tg: SearchTarget) void {
        const old_s = self.tabs.activeSession();
        const tab_changed = (tg.tab_id != self.tabs.active_tab_id);
        if (tab_changed) {
            if (self.tabs.findTabIndexById(tg.tab_id)) |ti| {
                _ = self.tabs.selectTabIndex(ti);
            }
        }
        if (self.tabs.activeTab()) |at| {
            at.active_pane_id = tg.pane_id;
            if (at.maximized_pane_id != null and at.maximized_pane_id.? != tg.pane_id) {
                at.maximized_pane_id = null;
            }
        }
        if (tab_changed) self.recomputeAllTabLayouts(true);
        const new_s = self.tabs.activeSession();
        if (old_s != new_s) {
            if (old_s) |os| {
                keyboard.releaseHeldModifiers(os);
                os.grid_dirty.store(true, .release);
            }
            if (new_s) |ns| {
                ns.has_unread = false;
                if (ns.activity_state == .unread_output) ns.activity_state = .running_idle;
                ns.grid_dirty.store(true, .release);
            }
        }
    }

    fn stepSearchGlobal(self: *App, forward_older: bool) void {
        if (!self.search_open or self.search_query_len == 0 or self.search_has_error) return;
        var targets = std.ArrayList(SearchTarget).empty;
        defer targets.deinit(self.allocator);
        self.collectScopeTargets(&targets);
        if (targets.items.len == 0) return;

        if (targets.items.len == 1) {
            _ = targets.items[0].sess.stepSearch(forward_older, self.cfg.search_wrap);
            self.updateSearchAggregateSummary(targets.items);
            self.needs_render = true;
            if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
            return;
        }

        const active_sid: u64 = if (self.tabs.activeSession()) |as| as.id else 0;
        var cur_t_idx: usize = 0;
        for (targets.items, 0..) |tg, i| {
            if (tg.sess.id == active_sid) {
                cur_t_idx = i;
                break;
            }
        }

        // First try stepping inside the current pane without wrapping
        if (targets.items[cur_t_idx].sess.stepSearch(forward_older, false)) {
            self.updateSearchAggregateSummary(targets.items);
            self.needs_render = true;
            if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
            return;
        }

        // Advance across matching panes in tab/window scope
        const n = targets.items.len;
        var step: usize = 1;
        while (step <= n) : (step += 1) {
            if (!self.cfg.search_wrap) {
                if (forward_older and cur_t_idx + step >= n) break;
                if (!forward_older and step > cur_t_idx) break;
            }
            const cand_idx = if (forward_older)
                (cur_t_idx + step) % n
            else
                (cur_t_idx + n - (step % n)) % n;
            const tg = targets.items[cand_idx];
            if (tg.sess.getSearchSummary().total > 0) {
                self.focusSearchTarget(tg);
                _ = tg.sess.selectSearchEdge(!forward_older);
                break;
            }
        }

        self.updateSearchAggregateSummary(targets.items);
        self.needs_render = true;
        if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    fn refreshDirtySearchIfNeeded(self: *App, now_qpc: i64) void {
        if (!self.search_open or self.search_query_len == 0) return;
        const interval_qpc = @divTrunc(self.metrics.qpc_hz, 60); // ~16ms bounded refresh throttle
        if (self.search_last_refresh_qpc != 0 and (now_qpc - self.search_last_refresh_qpc) < interval_qpc) {
            return;
        }
        var targets = std.ArrayList(SearchTarget).empty;
        defer targets.deinit(self.allocator);
        self.collectScopeTargets(&targets);
        var refreshed = false;
        for (targets.items) |tg| {
            if (tg.sess.search_dirty.load(.acquire)) {
                _ = tg.sess.refreshSearchIfDirty();
                refreshed = true;
            }
        }
        if (refreshed) {
            self.search_last_refresh_qpc = now_qpc;
            self.updateSearchAggregateSummary(targets.items);
        }
    }

    fn dumpSearchSnapshot(self: *App, path: []const u8) void {
        const f = std.Io.Dir.cwd().createFile(self.io, path, .{}) catch return;
        defer f.close(self.io);

        var targets = std.ArrayList(SearchTarget).empty;
        defer targets.deinit(self.allocator);
        self.collectScopeTargets(&targets);
        for (targets.items) |tg| {
            _ = tg.sess.refreshSearchIfDirty();
        }
        self.updateSearchAggregateSummary(targets.items);

        const active_sess = self.tabs.activeSession();
        const active_sid: u64 = if (active_sess) |as| as.id else 0;
        var span_count: usize = 0;
        if (active_sess) |as| {
            as.mutex.lock();
            defer as.mutex.unlock();
            if (as.search) |*srch| {
                srch.collectViewportHighlightSpans(as.cols, as.rows, true, &as.render_cache.cached_search);
            }
            span_count = as.render_cache.cached_search.items.len;
        }

        var line_buf: [512]u8 = undefined;
        const hdr = std.fmt.bufPrint(&line_buf, "OPEN={any} FOCUSED={any} QUERY={s} CASE={any} REGEX={any} SCOPE={s} TOTAL={d} CURRENT={d} ERR={s} ACTIVE_TAB_ID={d} ACTIVE_SID={d} VIEWPORT_SPANS={d}\n", .{
            self.search_open,
            self.search_focused,
            self.search_query_buf[0..self.search_query_len],
            self.search_case_sensitive,
            self.search_regex,
            self.search_scope.toString(),
            self.search_total_matches,
            self.search_current_one_based,
            self.search_error_buf[0..self.search_error_len],
            self.tabs.active_tab_id,
            active_sid,
            span_count,
        }) catch return;
        _ = f.writeStreamingAll(self.io, hdr) catch {};
    }

    // ---- Phase 4B: Environment Interoperability, Modals & Desktop Integration ----

    fn ensureCatalogLoaded(self: *App) void {
        if (!self.catalog_loaded) {
            self.discovered_catalog = env_discovery.discoverAvailableCatalog(self.allocator, self.io, &self.cfg);
            self.catalog_loaded = true;
        }
    }

    fn refreshDiscoveredProfilesAction(self: *App) void {
        self.discovered_catalog = env_discovery.discoverAvailableCatalog(self.allocator, self.io, &self.cfg);
        self.catalog_loaded = true;
        var buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Refreshed profiles: {d} found ({d} WSL)", .{
            self.discovered_catalog.count,
            self.discovered_catalog.wsl_distro_count,
        }) catch "Refreshed profiles";
        self.setStatusBanner(msg);
    }

    fn setStatusBanner(self: *App, msg: []const u8) void {
        schema.setSlice(&self.status_banner_buf, &self.status_banner_len, msg);
        schema.setSlice(&self.last_action_status_buf, &self.last_action_status_len, msg);
        var now: i64 = 0;
        _ = win32.QueryPerformanceCounter(&now);
        self.status_banner_until_qpc = now + @divTrunc(self.metrics.qpc_hz * 2200, 1000);
        if (self.hwnd != null) {
            _ = win32.SetTimer(self.hwnd, STATUS_BANNER_TIMER_ID, 2250, null);
            _ = win32.InvalidateRect(self.hwnd, null, 0);
        }
        self.needs_render = true;
    }

    fn openProfileChooserModal(self: *App, target: ChooserTarget) void {
        self.clearCommandComparison();
        self.clearInspectionOutput();
        self.history_compare_anchor_id = null;
        self.history_session_id = 0;
        self.history_selected_id = null;
        self.ensureCatalogLoaded();
        self.renaming_tab = false;
        self.search_focused = false;
        self.modal_kind = .profile_chooser;
        self.chooser_target = target;
        if (self.chooser_selected >= @max(1, self.discovered_catalog.count)) {
            self.chooser_selected = 0;
        }
        self.needs_render = true;
        if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    fn openEnvInspectorModal(self: *App) void {
        self.clearCommandComparison();
        self.clearInspectionOutput();
        self.history_compare_anchor_id = null;
        self.history_session_id = 0;
        self.history_selected_id = null;
        self.ensureCatalogLoaded();
        self.renaming_tab = false;
        self.search_focused = false;
        self.env_page = 0;
        self.env_session_id = if (self.tabs.activeSession()) |sess| sess.id else 0;
        self.modal_kind = .env_inspector;
        self.needs_render = true;
        if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    pub fn openWorkspaceManager(self: *App) void {
        const root = workspace_store_mod.appDataRoot(self.allocator) orelse {
            self.setStatusBanner("Workspace storage directory is unavailable");
            return;
        };
        self.openWorkspaceManagerAt(root) catch {
            self.setStatusBanner("Workspace storage could not be opened");
        };
        self.allocator.free(root);
    }

    /// The injected root keeps workspace-manager tests isolated from the
    /// user's configuration directory.
    pub fn openWorkspaceManagerAt(self: *App, root: []const u8) !void {
        if (self.modal_kind == .workspace_manager) {
            self.closeModalOverlay();
            return;
        }
        if (self.modal_kind != .none) self.closeModalOverlay();
        self.clearWorkspaceManagerState();
        self.workspace_manager_root = try self.allocator.dupe(u8, root);
        var store = try workspace_store_mod.Store.init(self.allocator, self.io, root, true);
        defer store.deinit();
        self.workspace_manager_entries = try store.list();
        self.sortWorkspaceEntries();
        self.workspace_filter_len = 0;
        self.workspace_first_row = 0;
        self.workspace_selected_name_len = 0;
        self.workspace_edit_mode = .none;
        self.renaming_tab = false;
        self.search_focused = false;
        self.ensureWorkspaceSelection();
        self.modal_kind = .workspace_manager;
        self.needs_render = true;
        if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    pub fn setWorkspaceConfirmHandlerForTesting(self: *App, context: ?*anyopaque, handler: *const fn (?*anyopaque, []const u8) bool) void {
        self.workspace_confirm_context = context;
        self.workspace_confirm_handler = handler;
    }

    pub fn setWorkspaceSpawnHandlerForTesting(self: *App, context: ?*anyopaque, handler: *const fn (?*anyopaque, []const u8, ?u8) bool) void {
        self.workspace_spawn_context = context;
        self.workspace_spawn_handler = handler;
    }

    fn clearWorkspaceManagerState(self: *App) void {
        if (self.workspace_manager_entries) |entries| {
            for (entries) |*entry| entry.deinit(self.allocator);
            self.allocator.free(entries);
        }
        self.workspace_manager_entries = null;
        if (self.workspace_manager_root) |root| self.allocator.free(root);
        self.workspace_manager_root = null;
        self.workspace_filter_len = 0;
        self.workspace_selected_name_len = 0;
        self.workspace_first_row = 0;
        self.workspace_edit_mode = .none;
        self.workspace_edit_len = 0;
    }

    fn sortWorkspaceEntries(self: *App) void {
        const entries = self.workspace_manager_entries orelse return;
        if (entries.len < 2) return;
        for (1..entries.len) |i| {
            var j = i;
            while (j > 0 and workspaceNameLess(entries[j].name, entries[j - 1].name)) : (j -= 1) {
                std.mem.swap(workspace_store_mod.Entry, &entries[j], &entries[j - 1]);
            }
        }
    }

    fn workspaceNameLess(a: []const u8, b: []const u8) bool {
        const common = @min(a.len, b.len);
        for (0..common) |i| {
            if (a[i] != b[i]) return a[i] < b[i];
        }
        return a.len < b.len;
    }

    fn workspaceEntryMatches(self: *const App, entry: workspace_store_mod.Entry) bool {
        return self.workspace_filter_len == 0 or containsAsciiIgnoreCase(entry.name, self.workspace_filter_buf[0..self.workspace_filter_len]);
    }

    fn ensureWorkspaceSelection(self: *App) void {
        const entries = self.workspace_manager_entries orelse return;
        for (entries) |entry| {
            if (self.workspaceEntryMatches(entry) and entry.name.len == self.workspace_selected_name_len and
                std.mem.eql(u8, entry.name, self.workspace_selected_name[0..self.workspace_selected_name_len])) return;
        }
        self.workspace_selected_name_len = 0;
        for (entries) |entry| {
            if (!self.workspaceEntryMatches(entry)) continue;
            @memcpy(self.workspace_selected_name[0..entry.name.len], entry.name);
            self.workspace_selected_name_len = entry.name.len;
            return;
        }
        self.workspace_first_row = 0;
    }

    fn workspaceMoveSelection(self: *App, delta: isize) void {
        const entries = self.workspace_manager_entries orelse return;
        var count: usize = 0;
        var current: ?usize = null;
        for (entries) |entry| {
            if (!self.workspaceEntryMatches(entry)) continue;
            if (entry.name.len == self.workspace_selected_name_len and std.mem.eql(u8, entry.name, self.workspace_selected_name[0..self.workspace_selected_name_len])) current = count;
            count += 1;
        }
        if (count == 0) {
            self.workspace_selected_name_len = 0;
            return;
        }
        const at = current orelse if (delta < 0) 0 else count - 1;
        const next = if (delta < 0) (if (at == 0) count - 1 else at - 1) else (at + 1) % count;
        var position: usize = 0;
        for (entries) |entry| {
            if (!self.workspaceEntryMatches(entry)) continue;
            if (position == next) {
                @memcpy(self.workspace_selected_name[0..entry.name.len], entry.name);
                self.workspace_selected_name_len = entry.name.len;
                break;
            }
            position += 1;
        }
        const selected_index = if (next > 7) next - 7 else 0;
        self.workspace_first_row = selected_index;
    }

    fn workspaceSelectVisibleIndex(self: *App, requested: usize) void {
        const entries = self.workspace_manager_entries orelse return;
        var visible: usize = 0;
        var matched: usize = 0;
        for (entries) |entry| {
            if (!self.workspaceEntryMatches(entry)) continue;
            if (matched < self.workspace_first_row) {
                matched += 1;
                continue;
            }
            if (visible == requested) {
                @memcpy(self.workspace_selected_name[0..entry.name.len], entry.name);
                self.workspace_selected_name_len = entry.name.len;
                return;
            }
            visible += 1;
            matched += 1;
        }
    }

    fn refreshWorkspaceEntries(self: *App) !void {
        if (self.workspace_manager_entries) |entries| {
            for (entries) |*entry| entry.deinit(self.allocator);
            self.allocator.free(entries);
        }
        self.workspace_manager_entries = null;
        const root = self.workspace_manager_root orelse return error.WorkspaceStorageUnavailable;
        var store = try workspace_store_mod.Store.init(self.allocator, self.io, root, true);
        defer store.deinit();
        self.workspace_manager_entries = try store.list();
        self.sortWorkspaceEntries();
        self.ensureWorkspaceSelection();
    }

    pub fn selectedWorkspaceName(self: *const App) ?[]const u8 {
        if (self.workspace_selected_name_len == 0 or self.workspace_selected_name_len > self.workspace_selected_name.len) return null;
        return self.workspace_selected_name[0..self.workspace_selected_name_len];
    }

    fn beginWorkspaceEdit(self: *App, mode: WorkspaceEditMode) void {
        self.workspace_edit_fingerprint = null;
        self.workspace_edit_source_len = 0;
        if (mode == .rename or mode == .duplicate) {
            const name = self.selectedWorkspaceName() orelse return;
            const root = self.workspace_manager_root orelse return;
            var store = workspace_store_mod.Store.init(self.allocator, self.io, root, false) catch return;
            defer store.deinit();
            self.workspace_edit_fingerprint = store.fingerprint(name) catch return;
            @memcpy(self.workspace_edit_source[0..name.len], name);
            self.workspace_edit_source_len = name.len;
        }
        self.workspace_edit_mode = mode;
        self.workspace_edit_len = 0;
        @memset(&self.workspace_edit_buf, 0);
        if (mode == .rename) {
            if (self.selectedWorkspaceName()) |name| {
                @memcpy(self.workspace_edit_buf[0..name.len], name);
                self.workspace_edit_len = name.len;
            }
        } else if (mode == .duplicate) {
            if (self.selectedWorkspaceName()) |name| {
                const suffix = " copy";
                const take = @min(name.len, self.workspace_edit_buf.len - suffix.len);
                @memcpy(self.workspace_edit_buf[0..take], name[0..take]);
                @memcpy(self.workspace_edit_buf[take .. take + suffix.len], suffix);
                self.workspace_edit_len = take + suffix.len;
            }
        }
        self.needs_render = true;
    }

    fn appendWorkspaceEditUtf16(self: *App, units: []const u16) void {
        const utf8 = std.unicode.utf16LeToUtf8Alloc(self.allocator, units) catch return;
        defer self.allocator.free(utf8);
        if (!std.unicode.utf8ValidateSlice(utf8) or utf8.len > self.workspace_edit_buf.len - self.workspace_edit_len) return;
        @memcpy(self.workspace_edit_buf[self.workspace_edit_len .. self.workspace_edit_len + utf8.len], utf8);
        self.workspace_edit_len += utf8.len;
        self.needs_render = true;
    }

    fn appendWorkspaceFilterUtf16(self: *App, units: []const u16) void {
        const utf8 = std.unicode.utf16LeToUtf8Alloc(self.allocator, units) catch return;
        defer self.allocator.free(utf8);
        self.appendWorkspaceFilterUtf8(utf8);
    }

    fn appendWorkspaceFilterUtf8(self: *App, utf8: []const u8) void {
        if (utf8.len > self.workspace_filter_buf.len - self.workspace_filter_len or !std.unicode.utf8ValidateSlice(utf8)) return;
        @memcpy(self.workspace_filter_buf[self.workspace_filter_len .. self.workspace_filter_len + utf8.len], utf8);
        self.workspace_filter_len += utf8.len;
        self.workspace_first_row = 0;
        self.workspace_selected_name_len = 0;
        self.ensureWorkspaceSelection();
        self.needs_render = true;
    }

    fn currentWorkspaceDimensions(self: *const App) workspace_mod.Window {
        const dpi: i64 = @intCast(@max(96, self.dpi));
        const width: u16 = @intCast(std.math.clamp(@divTrunc(@as(i64, self.client_w) * 96, dpi), 320, 4096));
        const height: u16 = @intCast(std.math.clamp(@divTrunc(@as(i64, self.client_h) * 96, dpi), 200, 4096));
        return .{ .width = width, .height = height, .maximized = self.hwnd != null and win32.IsZoomed(self.hwnd) != 0 };
    }

    fn saveNamedWorkspace(self: *App, name: []const u8) void {
        const dimensions = self.currentWorkspaceDimensions();
        const captured = workspace_mod.capture(self.allocator, &self.tabs, name, dimensions.width, dimensions.height, dimensions.maximized) catch {
            self.setStatusBanner("Current layout cannot be saved as a workspace");
            return;
        };
        const root = self.workspace_manager_root orelse return;
        var store = workspace_store_mod.Store.init(self.allocator, self.io, root, true) catch {
            self.setStatusBanner("Workspace storage could not be opened");
            return;
        };
        defer store.deinit();
        store.saveNew(name, &captured) catch |err| {
            self.setStatusBanner(if (err == error.NameAlreadyExists) "A workspace with that name already exists" else if (err == error.InvalidName) "Workspace name is invalid" else "Workspace could not be saved");
            return;
        };
        self.setStatusBanner("Named workspace saved");
        self.workspace_selected_name_len = @min(name.len, self.workspace_selected_name.len);
        @memcpy(self.workspace_selected_name[0..self.workspace_selected_name_len], name[0..self.workspace_selected_name_len]);
        self.refreshWorkspaceEntries() catch {};
        self.needs_render = true;
    }

    fn confirmWorkspaceAction(self: *App, message: []const u8) bool {
        if (self.native_modal_active or self.exit_requested.load(.acquire)) return false;
        self.native_modal_active = true;
        defer self.native_modal_active = false;
        if (self.hide_window_for_testing) return self.confirm_workspace_mutations_for_testing;
        if (self.workspace_confirm_handler) |handler| return handler(self.workspace_confirm_context, message);
        const wide = std.unicode.utf8ToUtf16LeAllocZ(self.allocator, message) catch return false;
        defer self.allocator.free(wide);
        return win32.MessageBoxW(self.hwnd, wide.ptr, std.unicode.utf8ToUtf16LeStringLiteral("Fano Workspace"), win32.MB_YESNO | win32.MB_ICONWARNING | win32.MB_DEFBUTTON2) == win32.IDYES;
    }

    fn updateSelectedWorkspace(self: *App) void {
        const selected = self.selectedWorkspaceName() orelse return;
        const name = self.allocator.dupe(u8, selected) catch return;
        defer self.allocator.free(name);
        const root = self.workspace_manager_root orelse return;
        var store = workspace_store_mod.Store.init(self.allocator, self.io, root, true) catch return;
        defer store.deinit();
        const snapshot = store.openSnapshot(name) catch {
            self.setStatusBanner("Selected workspace changed or is invalid");
            self.refreshWorkspaceEntries() catch {};
            return;
        };
        const existing = snapshot.workspace;
        if (!self.confirmWorkspaceAction("Update the selected workspace with this window's current layout?")) return;
        if (self.exit_requested.load(.acquire) or self.modal_kind != .workspace_manager or self.selectedWorkspaceName() == null or !std.mem.eql(u8, self.selectedWorkspaceName().?, name)) return;
        const dimensions = self.currentWorkspaceDimensions();
        const captured = workspace_mod.capture(self.allocator, &self.tabs, name, dimensions.width, dimensions.height, dimensions.maximized) catch return;
        var updated = captured;
        if (existing.window_count > 1) {
            const context_name = self.workspace_context_name orelse {
                self.setStatusBanner("Open this named workspace before updating one of its windows");
                return;
            };
            if (!std.mem.eql(u8, context_name, name) or self.workspace_window_index >= existing.window_count) {
                self.setStatusBanner("Open the selected workspace window before updating it");
                return;
            }
            updated = existing.replaceWindow(self.workspace_window_index, &captured) catch {
                self.setStatusBanner("Selected workspace window could not be updated safely");
                return;
            };
        }
        store.updateIfUnchanged(name, &updated, snapshot.fingerprint) catch {
            self.setStatusBanner("Workspace changed during update; reopen it and try again");
            self.refreshWorkspaceEntries() catch {};
            return;
        };
        self.setStatusBanner("Workspace updated");
        self.refreshWorkspaceEntries() catch {};
        self.needs_render = true;
    }

    fn commitWorkspaceEdit(self: *App) void {
        const value = self.workspace_edit_buf[0..self.workspace_edit_len];
        if (!workspace_mod.validWorkspaceName(value)) {
            self.setStatusBanner("Workspace name is invalid");
            self.workspace_edit_mode = .none;
            self.needs_render = true;
            return;
        }
        const mode = self.workspace_edit_mode;
        const selected = if (mode == .new) null else self.selectedWorkspaceName();
        if (mode == .rename or mode == .duplicate) {
            if (selected == null or self.workspace_edit_fingerprint == null or
                !std.mem.eql(u8, selected.?, self.workspace_edit_source[0..self.workspace_edit_source_len]))
            {
                self.workspace_edit_mode = .none;
                self.setStatusBanner("Workspace selection changed; edit canceled");
                return;
            }
        }
        const old_name = if (selected) |name| self.allocator.dupe(u8, name) catch return else null;
        defer if (old_name) |name| self.allocator.free(name);
        const root = self.workspace_manager_root orelse return;
        var store = workspace_store_mod.Store.init(self.allocator, self.io, root, true) catch return;
        defer store.deinit();
        switch (mode) {
            .new => self.saveNamedWorkspace(value),
            .rename => {
                if (old_name) |old| {
                    store.renameIfUnchanged(old, value, self.workspace_edit_fingerprint.?) catch {
                        self.setStatusBanner("Workspace could not be renamed; the selection may have changed");
                        self.refreshWorkspaceEntries() catch {};
                        self.workspace_edit_mode = .none;
                        return;
                    };
                    self.setStatusBanner("Workspace renamed");
                    @memcpy(self.workspace_selected_name[0..value.len], value);
                    self.workspace_selected_name_len = value.len;
                    self.refreshWorkspaceEntries() catch {};
                }
            },
            .duplicate => {
                if (old_name) |old| {
                    store.duplicateIfUnchanged(old, value, self.workspace_edit_fingerprint.?) catch {
                        self.setStatusBanner("Workspace could not be duplicated");
                        self.refreshWorkspaceEntries() catch {};
                        self.workspace_edit_mode = .none;
                        return;
                    };
                    self.setStatusBanner("Workspace duplicated");
                    @memcpy(self.workspace_selected_name[0..value.len], value);
                    self.workspace_selected_name_len = value.len;
                    self.refreshWorkspaceEntries() catch {};
                }
            },
            .none => {},
        }
        self.workspace_edit_mode = .none;
        self.workspace_edit_len = 0;
        self.ensureWorkspaceSelection();
        self.needs_render = true;
    }

    fn removeSelectedWorkspace(self: *App) void {
        const selected = self.selectedWorkspaceName() orelse return;
        const name = self.allocator.dupe(u8, selected) catch return;
        defer self.allocator.free(name);
        const root = self.workspace_manager_root orelse return;
        var store = workspace_store_mod.Store.init(self.allocator, self.io, root, true) catch return;
        defer store.deinit();
        const expected = store.fingerprint(name) catch {
            self.setStatusBanner("Selected workspace changed before deletion");
            self.refreshWorkspaceEntries() catch {};
            return;
        };
        var msg: [192]u8 = undefined;
        const prompt = std.fmt.bufPrint(&msg, "Delete the named workspace '{s}'? This removes only its TOML definition.", .{name}) catch return;
        if (!self.confirmWorkspaceAction(prompt)) return;
        if (self.exit_requested.load(.acquire) or self.modal_kind != .workspace_manager or self.selectedWorkspaceName() == null or !std.mem.eql(u8, self.selectedWorkspaceName().?, name)) return;
        store.deleteIfUnchanged(name, expected) catch {
            self.setStatusBanner("Workspace changed before deletion");
            self.refreshWorkspaceEntries() catch {};
            return;
        };
        self.workspace_selected_name_len = 0;
        self.refreshWorkspaceEntries() catch {};
        self.setStatusBanner("Workspace definition deleted");
        self.needs_render = true;
    }

    fn launchWorkspaceFile(self: *App, path: []const u8, selected_name: ?[]const u8) void {
        const source = workspace_mod.readWorkspaceFileAlloc(self.allocator, self.io, path) catch {
            self.setStatusBanner("Workspace file could not be read");
            return;
        };
        defer self.allocator.free(source);
        const parsed = workspace_mod.parse(self.allocator, source) catch {
            self.setStatusBanner("Workspace file is invalid");
            return;
        };
        self.launchWorkspaceSnapshot(&parsed, path, selected_name);
    }

    fn launchWorkspaceSnapshot(self: *App, parsed: *const workspace_mod.Workspace, argument: []const u8, selected_name: ?[]const u8) void {
        for (parsed.panes[0..parsed.pane_count]) |pane| {
            if (self.cfg.findProfile(pane.profileSlice()) == null) {
                self.setStatusBanner("Workspace refers to a shell profile that is unavailable");
                return;
            }
            var cfg = self.cfg;
            schema.setSlice(&cfg.working_directory_buf, &cfg.working_directory_len, pane.cwdSlice());
            var resolved = profiles.resolveLaunch(self.allocator, self.io, &cfg, pane.profileSlice()) catch {
                self.setStatusBanner("A workspace shell could not be resolved");
                return;
            };
            resolved.deinit();
        }
        if (selected_name) |name| {
            if (self.workspace_selected_name_len != name.len or !std.mem.eql(u8, self.workspace_selected_name[0..self.workspace_selected_name_len], name)) return;
        }
        if (self.spawnWorkspaceProcess(argument, null)) {
            self.setStatusBanner("Workspace opening in a new Fano window");
        } else {
            self.setStatusBanner("Workspace process could not be started");
        }
    }

    fn openSelectedWorkspace(self: *App) void {
        const selected = self.selectedWorkspaceName() orelse {
            self.setStatusBanner("Select a workspace first");
            return;
        };
        const name = self.allocator.dupe(u8, selected) catch return;
        defer self.allocator.free(name);
        const root = self.workspace_manager_root orelse return;
        var store = workspace_store_mod.Store.init(self.allocator, self.io, root, false) catch return;
        defer store.deinit();
        const workspace = store.open(name) catch {
            self.setStatusBanner("Selected workspace is invalid or was removed");
            self.refreshWorkspaceEntries() catch {};
            return;
        };
        self.launchWorkspaceSnapshot(&workspace, name, name);
    }

    fn openExternalWorkspaceDialog(self: *App) void {
        if (self.native_modal_active or self.exit_requested.load(.acquire)) return;
        self.native_modal_active = true;
        defer self.native_modal_active = false;
        var path_buf: [32768]u16 = @splat(0);
        const filter = [_:0]u16{ 'F', 'a', 'n', 'o', ' ', 'w', 'o', 'r', 'k', 's', 'p', 'a', 'c', 'e', 's', 0, '*', '.', 't', 'o', 'm', 'l', 0, 0 };
        var ofn: win32.OPENFILENAMEW = .{
            .hwndOwner = self.hwnd,
            .lpstrFilter = @ptrCast(&filter),
            .nFilterIndex = 1,
            .lpstrFile = &path_buf,
            .nMaxFile = @intCast(path_buf.len),
            .lpstrTitle = std.unicode.utf8ToUtf16LeStringLiteral("Open Fano workspace"),
            .Flags = win32.OFN_FILEMUSTEXIST | win32.OFN_PATHMUSTEXIST | win32.OFN_NOCHANGEDIR | win32.OFN_EXPLORER,
        };
        if (win32.GetOpenFileNameW(&ofn) == 0) {
            if (win32.CommDlgExtendedError() != 0) self.setStatusBanner("Workspace open dialog failed");
            return;
        }
        const len = std.mem.indexOfScalar(u16, &path_buf, 0) orelse return;
        const path = std.unicode.utf16LeToUtf8Alloc(self.allocator, path_buf[0..len]) catch {
            self.setStatusBanner("Workspace path could not be encoded as UTF-8");
            return;
        };
        defer self.allocator.free(path);
        if (self.exit_requested.load(.acquire) or self.modal_kind != .workspace_manager) return;
        self.launchWorkspaceFile(path, null);
    }

    fn closeModalOverlay(self: *App) void {
        if (self.modal_kind == .none) return;
        self.clearPasteReview();
        if (self.modal_kind == .protocol_inspector) {
            for (self.tabs.sessions.items) |sess| sess.setProtocolInspection(false) catch {};
        }
        if (self.modal_kind == .metrics_inspector) {
            self.metrics.disableRolling();
            for (self.tabs.sessions.items) |sess| sess.parser_instrumented.store(false, .release);
        }
        if (self.modal_kind == .workspace_manager) self.clearWorkspaceManagerState();
        self.clearCommandComparison();
        self.clearInspectionOutput();
        self.history_compare_anchor_id = null;
        self.modal_kind = .none;
        self.history_session_id = 0;
        self.history_selected_id = null;
        self.history_inspecting = false;
        self.history_show_bookmarks = false;
        self.history_bookmark_selected_id = null;
        self.history_bookmark_label_editing = false;
        self.history_bookmark_label_len = 0;
        self.needs_render = true;
        if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    fn openActionPalette(self: *App) void {
        if (self.modal_kind == .action_palette) {
            self.closeModalOverlay();
            return;
        }
        if (self.modal_kind != .none) self.closeModalOverlay();
        self.renaming_tab = false;
        self.search_focused = false;
        self.palette_target_session_id = if (self.tabs.activeSession()) |sess| sess.id else 0;
        self.palette_query_len = 0;
        self.palette_selected = 0;
        self.modal_kind = .action_palette;
        self.needs_render = true;
    }

    fn saveRawCaptureToDialog(self: *App, session_id: u64) void {
        if (self.native_modal_active or self.exit_requested.load(.acquire)) return;
        const sess = self.tabs.findSessionById(session_id) orelse return;
        sess.mutex.lock();
        const captured_bytes: ?[]u8 = if (sess.raw_capture) |capture| blk: {
            capture.stop();
            break :blk capture.serialize(self.allocator) catch null;
        } else null;
        sess.mutex.unlock();
        const bytes = captured_bytes orelse {
            self.setStatusBanner("No raw capture available to save");
            return;
        };
        defer {
            @memset(bytes, 0);
            self.allocator.free(bytes);
        }
        self.native_modal_active = true;
        defer self.native_modal_active = false;
        var path_buf: [32768]u16 = @splat(0);
        const default_name = "fano-output.fanocap";
        for (default_name, 0..) |ch, i| path_buf[i] = ch;
        const filter = [_:0]u16{ 'F', 'a', 'n', 'o', ' ', 'c', 'a', 'p', 't', 'u', 'r', 'e', 's', 0, '*', '.', 'f', 'a', 'n', 'o', 'c', 'a', 'p', 0, 0 };
        var ofn: win32.OPENFILENAMEW = .{
            .hwndOwner = self.hwnd,
            .lpstrFilter = @ptrCast(&filter),
            .nFilterIndex = 1,
            .lpstrFile = &path_buf,
            .nMaxFile = @intCast(path_buf.len),
            .lpstrTitle = std.unicode.utf8ToUtf16LeStringLiteral("Save sensitive raw terminal output capture"),
            .Flags = win32.OFN_PATHMUSTEXIST | win32.OFN_NOCHANGEDIR | win32.OFN_EXPLORER,
            .lpstrDefExt = std.unicode.utf8ToUtf16LeStringLiteral("fanocap"),
        };
        if (win32.GetSaveFileNameW(&ofn) == 0) return;
        if (self.exit_requested.load(.acquire)) return;
        const path_len = std.mem.indexOfScalar(u16, &path_buf, 0) orelse return;
        const path = std.unicode.utf16LeToUtf8Alloc(self.allocator, path_buf[0..path_len]) catch return;
        defer self.allocator.free(path);
        var status = output_export.writeAtomicBinary(self.allocator, path, bytes, false);
        if (status == .already_exists) {
            const before = output_export.fileStamp(self.allocator, path) orelse return;
            const approved = win32.MessageBoxW(self.hwnd, std.unicode.utf8ToUtf16LeStringLiteral("Replace this file with sensitive raw terminal output?"), std.unicode.utf8ToUtf16LeStringLiteral("Confirm capture overwrite"), win32.MB_YESNO | win32.MB_ICONWARNING | win32.MB_DEFBUTTON2) == win32.IDYES;
            if (!approved or self.exit_requested.load(.acquire)) return;
            const after = output_export.fileStamp(self.allocator, path) orelse return;
            if (!before.same(after)) {
                self.setStatusBanner("Capture destination changed; save again");
                return;
            }
            status = output_export.writeAtomicBinary(self.allocator, path, bytes, true);
        }
        if (status == .written) {
            if (self.tabs.findSessionById(session_id)) |live| live.discardRawCapture();
            self.setStatusBanner("Raw output capture saved and cleared from memory");
        } else self.setStatusBanner("Raw capture could not be saved; retained in memory");
    }

    /// Test-harness accounting: capacity-based lower bound, never allocator or engine telemetry.
    pub fn resourceSnapshotAlloc(self: *App) ![]u8 {
        var known: usize = 0;
        var caches: usize = 0;
        var captures: usize = 0;
        var recording: usize = 0;
        var inspector_count: usize = 0;
        var inspector_events: usize = 0;
        var queues: usize = 0;
        for (self.tabs.sessions.items) |session| {
            session.mutex.lock();
            defer session.mutex.unlock();
            known += @sizeOf(Session);
            if (session.commands != null) known += @sizeOf(@import("terminal/commands.zig").History);
            if (session.protocol_inspector) |inspector| {
                known += @sizeOf(protocol_mod.Inspector);
                inspector_count += 1;
                inspector_events += inspector.len;
            }
            if (session.raw_capture) |capture| {
                captures += @sizeOf(capture_mod.Capture) + capture.data.capacity;
                if (capture.recording) recording += 1;
            }
            const rc = &session.render_cache;
            inline for (.{ "cached_bgs", "cached_decs", "cached_glyphs", "cached_search" }) |field| {
                const list = @field(rc, field);
                caches += list.capacity * @sizeOf(@TypeOf(list.items[0]));
            }
            if (session.pty) |pty| {
                known += @sizeOf(@TypeOf(pty.*));
                queues += pty.in_queue.buf.len + pty.out_queue.buf.len;
            }
        }
        var mem: win32.PROCESS_MEMORY_COUNTERS_EX = .{};
        _ = win32.K32GetProcessMemoryInfo(win32.GetCurrentProcess(), &mem, @sizeOf(@TypeOf(mem)));
        var handles: u32 = 0;
        _ = win32.GetProcessHandleCount(win32.GetCurrentProcess(), &handles);
        return std.json.Stringify.valueAlloc(self.allocator, .{
            .sessions = self.tabs.sessions.items.len,
            .private_bytes_os = mem.PrivateUsage,
            .working_set_bytes_os = mem.WorkingSetSize,
            .handles_os = handles,
            .session_struct_bytes = known,
            .pane_cache_capacity_bytes = caches,
            .capture_capacity_bytes = captures,
            .captures_recording = recording,
            .inspector_count = inspector_count,
            .inspector_retained_events = inspector_events,
            .pty_queue_bytes = queues,
            .known_session_application_bytes = known + caches + captures + queues,
            .fixed_app_struct_bytes = @sizeOf(App),
            .renderer_instance_capacity_bytes = self.renderer.instances.capacity * @sizeOf(bridge.CeQuadInstance),
            .glyph_scratch_bytes = self.renderer.glyph_atlas.scratch.len,
            .excludes = "Ghostty/FFI allocations, threads/stacks, driver/DirectWrite, hash maps, search, allocator overhead; not GPU residency",
        }, .{});
    }

    pub fn metricsReportAlloc(self: *App) ![]u8 {
        var memory: win32.PROCESS_MEMORY_COUNTERS_EX = .{};
        _ = win32.K32GetProcessMemoryInfo(win32.GetCurrentProcess(), &memory, memory.cb);
        const stats = self.metrics.rollingStats();
        var session_id: u64 = 0;
        var pty_out: u64 = 0;
        var pty_in: u64 = 0;
        var parser_calls: u64 = 0;
        var parser_total_qpc: u64 = 0;
        var parser_max_qpc: u64 = 0;
        var scrollback_rows: usize = 0;
        var command_count: usize = 0;
        var bookmark_count: usize = 0;
        var search_total: usize = 0;
        var search_truncated = false;
        var gfx = @import("graphics/store.zig").diagnostics(null);
        if (self.tabs.activeSession()) |sess| {
            session_id = sess.id;
            parser_calls = sess.vt_processing_calls.load(.acquire);
            parser_total_qpc = sess.vt_processing_total_qpc.load(.acquire);
            parser_max_qpc = sess.vt_processing_max_qpc.load(.acquire);
            if (sess.pty) |pty| {
                pty_out = pty.out_queue.telemetry().total_bytes;
                pty_in = pty.in_queue.telemetry().total_bytes;
            }
            sess.mutex.lock();
            gfx = @import("graphics/store.zig").diagnostics(if (comptime @import("graphics/store.zig").available) sess.graphics_store else null);
            if (sess.term != null) _ = c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &scrollback_rows);
            command_count = if (sess.commands) |history| history.len else 0;
            bookmark_count = sess.bookmarks.len;
            sess.mutex.unlock();
            const search_summary = sess.getSearchSummary();
            search_total = search_summary.total;
            search_truncated = search_summary.truncated;
        }
        const report = .{
            .format_version = @as(u32, 1),
            .build_version = @import("build_options").version,
            .optimization = @tagName(@import("builtin").mode),
            .graphics_candidate = @import("build_options").enable_graphics,
            .session_id = session_id,
            .frames_submitted = self.metrics.frames_presented,
            .frame_prep_cpu_us = stats.prep,
            .present_call_cpu_us = stats.submit,
            .frame_interval_us = stats.interval,
            .process_working_set_bytes_os = memory.WorkingSetSize,
            .process_private_bytes_os = memory.PrivateUsage,
            .pty_output_bytes = pty_out,
            .pty_input_bytes = pty_in,
            .vt_processing_calls = parser_calls,
            .vt_processing_total_qpc = parser_total_qpc,
            .vt_processing_max_qpc = parser_max_qpc,
            .scrollback_rows_engine = scrollback_rows,
            .command_history_records = command_count,
            .bookmark_records = bookmark_count,
            .search_results = search_total,
            .search_truncated = search_truncated,
            .graphics_cpu_reserved_bytes = gfx.process_cpu_bytes,
            .graphics_gpu_reserved_bytes = gfx.process_gpu_bytes,
            .graphics_images = gfx.total_images,
            .graphics_placements = gfx.total_placements,
            .graphics_pending = gfx.total_pending,
        };
        return std.json.Stringify.valueAlloc(self.allocator, report, .{});
    }

    pub fn diagnosticReportAlloc(self: *App, session_id: u64) ![]u8 {
        const sess = self.tabs.findSessionById(session_id) orelse return error.SessionClosed;
        const environment = sess.getEnvironmentSnapshot();
        var cwd_buf: [512]u8 = undefined;
        const cwd = sess.getBestCwd(&cwd_buf);
        const backend = if (sess.pty) |pty| pty.api.backend.toString() else self.cfg.conpty_backend.toString();
        var scrollback_rows: usize = 0;
        sess.mutex.lock();
        if (sess.term != null) _ = c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &scrollback_rows);
        sess.mutex.unlock();
        const report = .{
            .format_version = @as(u32, 1),
            .privacy_mode = true,
            .fano_version = @import("build_options").version,
            .optimization = @tagName(@import("builtin").mode),
            .terminal_engine = "libghostty-vt 1.1.0",
            .session_id = session_id,
            .environment_class = environment.kind.toString(),
            .environment_confidence = environment.confidence,
            .cwd_kind = if (cwd) |best| best.kind.toString() else "unknown",
            .cwd_source = if (cwd) |best| best.source else "unavailable",
            .cwd_path = "omitted",
            .conpty_backend = backend,
            .conpty_version = if (std.mem.eql(u8, backend, "preview")) "1.26.261109003 (pinned)" else "Windows inbox; exact version unavailable",
            .graphics_compiled = @import("build_options").enable_graphics,
            .graphics_runtime_enabled = self.cfg.graphics_enabled,
            .renderer_state = if (self.renderer.gfx != null) "D3D11 active" else "unavailable",
            .window_dpi = self.dpi,
            .font_family = self.cfg.fontFamily(),
            .font_fallback = self.cfg.fontFallback() orelse "none",
            .configuration_source = if (self.has_explicit_cfg) "explicit path omitted" else "distributed/user or built-in; path omitted",
            .grid_cols = sess.cols,
            .grid_rows = sess.rows,
            .scrollback_rows = scrollback_rows,
            .scrollback_line_cap = self.cfg.scrollback_lines,
            .osc52_clipboard_callbacks = "disabled",
            .warning = if (std.mem.eql(u8, backend, "inbox")) "graphics sequences may be filtered by inbox ConPTY" else "preview ConPTY transport is experimental and not distributed",
        };
        return std.json.Stringify.valueAlloc(self.allocator, report, .{});
    }

    fn copyDiagnosticReport(self: *App) void {
        const id = if (self.modal_kind == .env_inspector) self.env_session_id else if (self.tabs.activeSession()) |sess| sess.id else @as(u64, 0);
        if (id == 0) return;
        const report = self.diagnosticReportAlloc(id) catch {
            self.setStatusBanner("Diagnostic report unavailable; session may have closed");
            return;
        };
        defer self.allocator.free(report);
        if (selection.copyUtf8ToClipboard(self.allocator, self.hwnd, report)) self.setStatusBanner("Privacy-conscious diagnostic report copied");
    }

    fn exportMetricsToDialog(self: *App) void {
        if (self.native_modal_active or self.exit_requested.load(.acquire)) return;
        const report = self.metricsReportAlloc() catch {
            self.setStatusBanner("Metrics report could not be prepared");
            return;
        };
        defer self.allocator.free(report);
        self.native_modal_active = true;
        defer self.native_modal_active = false;
        var path_buf: [32768]u16 = @splat(0);
        const default_name = "fano-metrics.json";
        for (default_name, 0..) |ch, i| path_buf[i] = ch;
        const filter = [_:0]u16{ 'J', 'S', 'O', 'N', ' ', 'f', 'i', 'l', 'e', 's', 0, '*', '.', 'j', 's', 'o', 'n', 0, 0 };
        var ofn: win32.OPENFILENAMEW = .{
            .hwndOwner = self.hwnd,
            .lpstrFilter = @ptrCast(&filter),
            .nFilterIndex = 1,
            .lpstrFile = &path_buf,
            .nMaxFile = @intCast(path_buf.len),
            .lpstrTitle = std.unicode.utf8ToUtf16LeStringLiteral("Export Fano metrics (local JSON)"),
            .Flags = win32.OFN_PATHMUSTEXIST | win32.OFN_NOCHANGEDIR | win32.OFN_EXPLORER,
            .lpstrDefExt = std.unicode.utf8ToUtf16LeStringLiteral("json"),
        };
        if (win32.GetSaveFileNameW(&ofn) == 0) return;
        if (self.exit_requested.load(.acquire)) return;
        const path_len = std.mem.indexOfScalar(u16, &path_buf, 0) orelse return;
        const path = std.unicode.utf16LeToUtf8Alloc(self.allocator, path_buf[0..path_len]) catch return;
        defer self.allocator.free(path);
        var status = output_export.writeAtomicUtf8(self.allocator, path, report, false);
        if (status == .already_exists) {
            const before = output_export.fileStamp(self.allocator, path) orelse return;
            const approved = win32.MessageBoxW(self.hwnd, std.unicode.utf8ToUtf16LeStringLiteral("Replace this metrics report?"), std.unicode.utf8ToUtf16LeStringLiteral("Confirm metrics overwrite"), win32.MB_YESNO | win32.MB_ICONWARNING | win32.MB_DEFBUTTON2) == win32.IDYES;
            if (!approved or self.exit_requested.load(.acquire)) return;
            const after = output_export.fileStamp(self.allocator, path) orelse return;
            if (!before.same(after)) return;
            status = output_export.writeAtomicUtf8(self.allocator, path, report, true);
        }
        self.setStatusBanner(if (status == .written) "Metrics report exported locally" else "Metrics report could not be exported");
    }

    fn paletteContains(haystack: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        if (needle.len > haystack.len) return false;
        for (0..haystack.len - needle.len + 1) |i| {
            var matched = true;
            for (needle, 0..) |byte, offset| {
                const a = if (haystack[i + offset] == '_') @as(u8, ' ') else std.ascii.toLower(haystack[i + offset]);
                const b = if (byte == '_') @as(u8, ' ') else std.ascii.toLower(byte);
                if (a != b) {
                    matched = false;
                    break;
                }
            }
            if (matched) return true;
        }
        return false;
    }

    fn paletteDescription(act: schema.actions.ActionId) []const u8 {
        return switch (act) {
            .toggle_inspector => "protocol sequences control codes vt",
            .start_capture, .stop_capture, .save_capture, .discard_capture => "raw output record replay debugging sensitive",
            .toggle_metrics => "performance timings resources memory",
            .export_metrics => "performance metrics json export",
            .copy_diagnostic_report => "environment compatibility privacy report",
            .inspect_environment => "environment compatibility shell backend",
            .open_command_history => "history commands output",
            .open_workspace_manager => "workspace saved layouts",
            .find => "search scrollback text",
            .choose_profile => "shell profile launcher",
            .open_action_palette => "actions shortcuts commands",
            else => "",
        };
    }

    fn paletteMatches(self: *const App, act: schema.actions.ActionId) bool {
        if (act == .none or act.isReservedFuture()) return false;
        const q = self.palette_query[0..self.palette_query_len];
        return paletteContains(act.toString(), q) or paletteContains(paletteDescription(act), q);
    }

    fn paletteActionAt(self: *const App, index: usize) ?schema.actions.ActionId {
        var matched: usize = 0;
        for (std.meta.tags(schema.actions.ActionId)) |act| {
            if (!self.paletteMatches(act)) continue;
            if (matched == index) return act;
            matched += 1;
        }
        return null;
    }

    fn paletteCount(self: *const App) usize {
        var count: usize = 0;
        for (std.meta.tags(schema.actions.ActionId)) |act| {
            if (self.paletteMatches(act)) count += 1;
        }
        return count;
    }

    fn paletteUnavailable(self: *App, act: schema.actions.ActionId) ?[]const u8 {
        const current_id = if (self.tabs.activeSession()) |current| current.id else 0;
        if (current_id != self.palette_target_session_id) return "target session changed";
        if (self.tabs.activeSession() == null) switch (act) {
            .new_window, .new_tab, .choose_profile, .new_tab_with_profile, .new_window_with_profile, .open_workspace_manager, .open_action_palette, .reload_config => {},
            else => return "no active session",
        };
        if (self.tabs.activeSession()) |sess| {
            switch (act) {
                .copy => if (!selection.hasActiveSelection(sess)) return "no selection to copy",
                .stop_capture, .save_capture, .discard_capture => {
                    sess.mutex.lock();
                    const has_capture = sess.raw_capture != null;
                    sess.mutex.unlock();
                    if (!has_capture) return "no capture held";
                },
                .start_capture => {
                    sess.mutex.lock();
                    const has_capture = sess.raw_capture != null;
                    sess.mutex.unlock();
                    if (has_capture) return "save or discard held capture first";
                },
                .command_previous, .command_next, .command_latest, .select_command_output, .copy_command_output, .copy_command_text, .select_command_block, .export_command_output, .export_command_block, .compare_command_outputs, .inspect_history_selection, .open_command_history => {
                    sess.mutex.lock();
                    const has_history = if (sess.commands) |history| history.len > 0 else false;
                    sess.mutex.unlock();
                    if (!has_history) return "no tracked commands";
                },
                else => {},
            }
        }
        return null;
    }

    fn appendPaletteUtf16(self: *App, units: []const u16) void {
        const utf8 = std.unicode.utf16LeToUtf8Alloc(self.allocator, units) catch return;
        defer self.allocator.free(utf8);
        var offset: usize = 0;
        while (offset < utf8.len) {
            const width = std.unicode.utf8ByteSequenceLength(utf8[offset]) catch break;
            if (offset + width > utf8.len) break;
            if (utf8[offset] >= 0x20 and utf8[offset] != 0x7f) {
                if (width > self.palette_query.len - self.palette_query_len) break;
                @memcpy(self.palette_query[self.palette_query_len..][0..width], utf8[offset..][0..width]);
                self.palette_query_len += width;
            }
            offset += width;
        }
        self.palette_selected = 0;
        self.needs_render = true;
    }

    fn toggleProtocolInspector(self: *App) void {
        if (self.modal_kind == .protocol_inspector) {
            self.closeModalOverlay();
            return;
        }
        if (self.modal_kind != .none) self.closeModalOverlay();
        const current = self.tabs.activeSession() orelse return;
        for (self.tabs.sessions.items) |sess| {
            sess.setProtocolInspection(true) catch {
                for (self.tabs.sessions.items) |rollback| rollback.setProtocolInspection(false) catch {};
                self.setStatusBanner("Protocol inspector memory unavailable");
                return;
            };
        }
        self.protocol_session_id = current.id;
        self.protocol_all_sessions = false;
        self.protocol_family = null;
        self.protocol_direction = null;
        self.protocol_outcome = null;
        self.protocol_selected = 0;
        self.modal_kind = .protocol_inspector;
        self.needs_render = true;
    }

    fn toggleMetricsInspector(self: *App) void {
        if (self.modal_kind == .metrics_inspector) {
            self.closeModalOverlay();
            return;
        }
        if (self.modal_kind != .none) self.closeModalOverlay();
        self.metrics.enableRolling() catch {
            self.setStatusBanner("Metrics memory unavailable");
            return;
        };
        for (self.tabs.sessions.items) |sess| sess.parser_instrumented.store(true, .release);
        self.modal_kind = .metrics_inspector;
        self.needs_render = true;
    }

    const ProtocolView = struct {
        events: [protocol_mod.Capacity]protocol_mod.Event = undefined,
        len: usize = 0,
        overwritten: u64 = 0,
        truncated: u64 = 0,
    };

    fn collectProtocolView(self: *App) ProtocolView {
        var view: ProtocolView = .{};
        for (self.tabs.sessions.items) |sess| {
            if (sess.protocol_inspector == null) sess.setProtocolInspection(true) catch {};
            sess.mutex.lock();
            if (sess.protocol_inspector) |inspector| {
                view.overwritten +|= inspector.overwritten;
                view.truncated +|= inspector.truncated;
                for (0..inspector.len) |i| {
                    const event = inspector.at(i).?;
                    if (!self.protocol_all_sessions and event.session_id != self.protocol_session_id) continue;
                    if (self.protocol_family) |family| if (event.family != family) continue;
                    if (self.protocol_direction) |direction| if (event.direction != direction) continue;
                    if (self.protocol_outcome) |outcome| if (event.outcome != outcome) continue;
                    if (view.len < view.events.len) {
                        view.events[view.len] = event;
                        view.len += 1;
                    } else {
                        view.overwritten +|= 1;
                        var oldest: usize = 0;
                        for (view.events[1..], 1..) |kept, k| {
                            if (protocol_mod.newer(view.events[oldest], kept)) oldest = k;
                        }
                        if (protocol_mod.newer(event, view.events[oldest])) view.events[oldest] = event;
                    }
                }
            }
            sess.mutex.unlock();
        }
        // Newest first. Sorting is bounded by the fixed 256-event view.
        std.mem.sort(protocol_mod.Event, view.events[0..view.len], {}, struct {
            fn lessThan(_: void, lhs: protocol_mod.Event, rhs: protocol_mod.Event) bool {
                return protocol_mod.newer(lhs, rhs);
            }
        }.lessThan);
        return view;
    }

    fn copySelectedProtocolEvent(self: *App) void {
        const view = self.collectProtocolView();
        if (self.protocol_selected >= view.len) return;
        const event = view.events[self.protocol_selected];
        var buf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "sid={d} qpc={d} direction={s} family={s} operation={s} outcome={s} final={d} payload_bytes={d} params={d},{d},{d},{d}", .{
            event.session_id, event.timestamp_qpc, @tagName(event.direction), @tagName(event.family), @tagName(event.operation), @tagName(event.outcome), event.final_byte, event.payload_bytes,
            event.params[0],  event.params[1],     event.params[2],           event.params[3],
        }) catch return;
        if (selection.copyUtf8ToClipboard(self.allocator, self.hwnd, line)) self.setStatusBanner("Protocol event metadata copied");
    }

    pub fn protocolReportAlloc(self: *App) ![]u8 {
        const view = self.collectProtocolView();
        const report = .{
            .format_version = @as(u32, 1),
            .kind = "structured_protocol_observations",
            .payload_policy = "metadata_only",
            .engine_acceptance = "unknown",
            .overwritten_events = view.overwritten,
            .truncated_events = view.truncated,
            .events = view.events[0..view.len],
        };
        return std.json.Stringify.valueAlloc(self.allocator, report, .{});
    }

    fn copyProtocolReport(self: *App) void {
        const report = self.protocolReportAlloc() catch return;
        defer self.allocator.free(report);
        if (selection.copyUtf8ToClipboard(self.allocator, self.hwnd, report)) self.setStatusBanner("Structured protocol metadata copied");
    }

    fn exportProtocolReportToDialog(self: *App) void {
        if (self.native_modal_active or self.exit_requested.load(.acquire)) return;
        const report = self.protocolReportAlloc() catch return;
        defer self.allocator.free(report);
        self.native_modal_active = true;
        defer self.native_modal_active = false;
        var path_buf: [32768]u16 = @splat(0);
        const default_name = "fano-protocol-events.json";
        for (default_name, 0..) |ch, i| path_buf[i] = ch;
        const filter = [_:0]u16{ 'J', 'S', 'O', 'N', ' ', 'f', 'i', 'l', 'e', 's', 0, '*', '.', 'j', 's', 'o', 'n', 0, 0 };
        var ofn: win32.OPENFILENAMEW = .{
            .hwndOwner = self.hwnd,
            .lpstrFilter = @ptrCast(&filter),
            .nFilterIndex = 1,
            .lpstrFile = &path_buf,
            .nMaxFile = @intCast(path_buf.len),
            .lpstrTitle = std.unicode.utf8ToUtf16LeStringLiteral("Export metadata-only protocol events"),
            .Flags = win32.OFN_PATHMUSTEXIST | win32.OFN_NOCHANGEDIR | win32.OFN_EXPLORER,
            .lpstrDefExt = std.unicode.utf8ToUtf16LeStringLiteral("json"),
        };
        if (win32.GetSaveFileNameW(&ofn) == 0 or self.exit_requested.load(.acquire)) return;
        const path_len = std.mem.indexOfScalar(u16, &path_buf, 0) orelse return;
        const path = std.unicode.utf16LeToUtf8Alloc(self.allocator, path_buf[0..path_len]) catch return;
        defer self.allocator.free(path);
        var status = output_export.writeAtomicUtf8(self.allocator, path, report, false);
        if (status == .already_exists) {
            const before = output_export.fileStamp(self.allocator, path) orelse return;
            const approved = win32.MessageBoxW(self.hwnd, std.unicode.utf8ToUtf16LeStringLiteral("Replace this protocol metadata report?"), std.unicode.utf8ToUtf16LeStringLiteral("Confirm report overwrite"), win32.MB_YESNO | win32.MB_ICONWARNING | win32.MB_DEFBUTTON2) == win32.IDYES;
            if (!approved or self.exit_requested.load(.acquire)) return;
            const after = output_export.fileStamp(self.allocator, path) orelse return;
            if (!before.same(after)) return;
            status = output_export.writeAtomicUtf8(self.allocator, path, report, true);
        }
        self.setStatusBanner(if (status == .written) "Protocol metadata exported locally" else "Protocol export failed");
    }

    fn openCommandHistory(self: *App) void {
        if (self.modal_kind == .command_history) {
            self.closeModalOverlay();
            return;
        }
        const sess = self.tabs.activeSession() orelse return;
        self.clearCommandComparison();
        self.clearInspectionOutput();
        self.history_compare_anchor_id = null;
        self.renaming_tab = false;
        self.search_focused = false;
        self.history_session_id = sess.id;
        self.history_selected_id = null;
        self.history_filter_len = 0;
        self.history_first_row = 0;
        self.history_inspecting = false;
        self.history_show_bookmarks = false;
        self.history_bookmark_selected_id = null;
        sess.mutex.lock();
        if (sess.commands) |history| {
            if (history.len > 0) self.history_selected_id = history.records[history.len - 1].id;
        }
        sess.mutex.unlock();
        self.modal_kind = .command_history;
        self.needs_render = true;
        if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    fn historyRecordMatches(record: *const @import("terminal/commands.zig").Record, filter: []const u8) bool {
        if (filter.len == 0) return true;
        var exit_buf: [32]u8 = undefined;
        const exit_text = if (record.has_exit_status) std.fmt.bufPrint(&exit_buf, "{d}", .{record.exit_status}) catch "" else "";
        const has_output = record.output_start != null and record.output_end != null and
            c.ghostty_tracked_grid_ref_has_value(record.output_start) and c.ghostty_tracked_grid_ref_has_value(record.output_end);
        const haystacks = [_][]const u8{
            record.text[0..@min(record.text_len, record.text.len)],
            record.cwd[0..@min(record.cwd_len, record.cwd.len)],
            @tagName(record.state),
            if (record.has_exit_status) "exit status" else "exit status unavailable",
            exit_text,
            if (has_output) "output available" else "output unavailable",
        };
        for (haystacks) |haystack| if (containsAsciiIgnoreCase(haystack, filter)) return true;
        return false;
    }

    fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
        if (needle.len > haystack.len) return false;
        for (0..haystack.len - needle.len + 1) |i| {
            if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
        }
        return false;
    }

    fn utf8Prefix(text: []const u8, max_bytes: usize) []const u8 {
        var end = @min(text.len, max_bytes);
        while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
        return text[0..end];
    }

    fn popLastUtf8(text: []u8) usize {
        if (text.len == 0) return 0;
        var end = text.len - 1;
        while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
        return end;
    }

    fn moveHistorySelection(self: *App, delta: isize) void {
        self.clearInspectionOutput();
        const sess = self.tabs.findSessionById(self.history_session_id) orelse {
            self.history_selected_id = null;
            return;
        };
        sess.mutex.lock();
        defer sess.mutex.unlock();
        const history = sess.commands orelse {
            self.history_selected_id = null;
            return;
        };
        var selected: ?usize = null;
        for (history.records[0..history.len], 0..) |*record, i| {
            if (historyRecordMatches(record, self.history_filter_buf[0..self.history_filter_len])) {
                if (self.history_selected_id == record.id) selected = i;
            }
        }
        if (delta > 0) {
            var found = selected == null;
            for (history.records[0..history.len], 0..) |*record, i| {
                if (!historyRecordMatches(record, self.history_filter_buf[0..self.history_filter_len])) continue;
                if (found) {
                    self.history_selected_id = record.id;
                    self.history_first_row = i;
                    break;
                }
                if (selected == i) found = true;
            }
        } else {
            var found = selected == null;
            var i = history.len;
            while (i > 0) {
                i -= 1;
                const record = &history.records[i];
                if (!historyRecordMatches(record, self.history_filter_buf[0..self.history_filter_len])) continue;
                if (found) {
                    self.history_selected_id = record.id;
                    self.history_first_row = i;
                    break;
                }
                if (selected == i) found = true;
            }
        }
    }

    fn moveHistoryBookmarkSelection(self: *App, delta: isize) void {
        const sess = self.tabs.findSessionById(self.history_session_id) orelse return;
        sess.mutex.lock();
        defer sess.mutex.unlock();
        const history = &sess.bookmarks;
        if (history.len == 0) {
            self.history_bookmark_selected_id = null;
            return;
        }
        var index: usize = if (self.history_bookmark_selected_id) |id| blk: {
            for (history.items[0..history.len], 0..) |item, i| if (item.id == id) break :blk i;
            break :blk history.len - 1;
        } else if (delta < 0) history.len - 1 else 0;
        if (delta > 0) index = @min(index + 1, history.len - 1) else if (delta < 0 and index > 0) index -= 1;
        self.history_bookmark_selected_id = history.items[index].id;
    }

    fn toggleHistoryBookmarks(self: *App) void {
        self.clearCommandComparison();
        self.clearInspectionOutput();
        self.history_compare_anchor_id = null;
        self.history_show_bookmarks = !self.history_show_bookmarks;
        self.history_inspecting = false;
        self.history_bookmark_label_editing = false;
        self.history_bookmark_label_len = 0;
        self.history_filter_len = 0;
        self.history_bookmark_selected_id = null;
        if (self.history_show_bookmarks) {
            if (self.tabs.findSessionById(self.history_session_id)) |sess| {
                sess.mutex.lock();
                if (sess.bookmarks.len > 0) self.history_bookmark_selected_id = sess.bookmarks.items[sess.bookmarks.len - 1].id;
                sess.mutex.unlock();
            }
        }
        self.needs_render = true;
    }

    fn beginHistoryBookmarkLabelEdit(self: *App) void {
        const sess = self.tabs.findSessionById(self.history_session_id) orelse return;
        const id = self.history_bookmark_selected_id orelse return;
        sess.mutex.lock();
        defer sess.mutex.unlock();
        for (sess.bookmarks.items[0..sess.bookmarks.len]) |bookmark| {
            if (bookmark.id != id) continue;
            self.history_bookmark_label_buf = @splat(0);
            self.history_bookmark_label_len = @min(bookmark.label_len, bookmark.label.len);
            if (self.history_bookmark_label_len > 0) @memcpy(self.history_bookmark_label_buf[0..self.history_bookmark_label_len], bookmark.label[0..self.history_bookmark_label_len]);
            self.history_bookmark_label_editing = true;
            self.needs_render = true;
            return;
        }
        self.history_bookmark_selected_id = null;
    }

    fn appendBookmarkLabelUtf16(self: *App, units: []const u16) void {
        const utf8 = std.unicode.utf16LeToUtf8Alloc(self.allocator, units) catch return;
        defer self.allocator.free(utf8);
        var i: usize = 0;
        while (i < utf8.len) {
            const first = utf8[i];
            const width: usize = if (first < 0x80) 1 else if (first < 0xE0) 2 else if (first < 0xF0) 3 else 4;
            if (first < 0x20 or first == 0x7F) {
                i += width;
                continue;
            }
            if (self.history_bookmark_label_len + width > self.history_bookmark_label_buf.len) break;
            @memcpy(self.history_bookmark_label_buf[self.history_bookmark_label_len..][0..width], utf8[i .. i + width]);
            self.history_bookmark_label_len += width;
            i += width;
        }
        self.needs_render = true;
    }

    fn activateHistorySelection(self: *App, action: enum { jump, select_output, copy_output, copy_text }, sink: ?selection.ClipboardSink) bool {
        const session_id = self.history_session_id;
        const command_id = self.history_selected_id orelse return false;
        const sess = self.tabs.findSessionById(session_id) orelse return false;
        const ok = switch (action) {
            .jump => sess.scrollToCommandId(command_id),
            .select_output => selection.selectCommandOutputById(sess, command_id),
            .copy_output => if (sink) |s| selection.copyCommandOutputByIdWithSink(sess, command_id, s) else selection.copyCommandOutputByIdToClipboard(sess, command_id, self.hwnd),
            .copy_text => if (sink) |s| selection.copyCommandTextByIdWithSink(sess, command_id, s) else selection.copyCommandTextByIdToClipboard(sess, command_id, self.hwnd),
        };
        if (ok) {
            if (action == .jump) self.closeModalOverlay();
            if (action == .select_output) {
                self.sel_session_id = sess.id;
                self.sel_pane_id = if (self.tabs.activeTab()) |tab| tab.active_pane_id else 0;
            }
            self.needs_render = true;
        }
        return ok;
    }

    fn saveWorkspaceToDialog(self: *App) void {
        if (self.native_modal_active or self.exit_requested.load(.acquire)) return;
        self.native_modal_active = true;
        defer self.native_modal_active = false;
        var path_buf: [32768]u16 = @splat(0);
        const title = std.unicode.utf8ToUtf16LeStringLiteral("Save Fano workspace");
        const filter = [_:0]u16{ 'F', 'a', 'n', 'o', ' ', 'w', 'o', 'r', 'k', 's', 'p', 'a', 'c', 'e', 's', 0, '*', '.', 't', 'o', 'm', 'l', 0, 0 };
        const default_name = "workspace.toml";
        for (default_name, 0..) |ch, i| path_buf[i] = ch;
        var ofn: win32.OPENFILENAMEW = .{
            .hwndOwner = self.hwnd,
            .lpstrFilter = @ptrCast(&filter),
            .nFilterIndex = 1,
            .lpstrFile = &path_buf,
            .nMaxFile = @intCast(path_buf.len),
            .lpstrTitle = title,
            .Flags = win32.OFN_PATHMUSTEXIST | win32.OFN_NOCHANGEDIR | win32.OFN_EXPLORER,
            .lpstrDefExt = std.unicode.utf8ToUtf16LeStringLiteral("toml"),
        };
        if (win32.GetSaveFileNameW(&ofn) == 0) {
            if (win32.CommDlgExtendedError() != 0) self.setStatusBanner("Workspace save dialog failed");
            return;
        }
        if (self.exit_requested.load(.acquire)) return;
        const path_len = std.mem.indexOfScalar(u16, &path_buf, 0) orelse return;
        const path = std.unicode.utf16LeToUtf8Alloc(self.allocator, path_buf[0..path_len]) catch {
            self.setStatusBanner("Workspace path could not be encoded as UTF-8");
            return;
        };
        defer self.allocator.free(path);
        var name = std.fs.path.basename(path);
        if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| name = name[0..dot];
        const dpi: i64 = @intCast(@max(96, self.dpi));
        const width_dip: u16 = @intCast(std.math.clamp(@divTrunc(@as(i64, self.client_w) * 96, dpi), 320, 4096));
        const height_dip: u16 = @intCast(std.math.clamp(@divTrunc(@as(i64, self.client_h) * 96, dpi), 200, 4096));
        const maximized = self.hwnd != null and win32.IsZoomed(self.hwnd) != 0;
        var ws = workspace_mod.capture(self.allocator, &self.tabs, name, width_dip, height_dip, maximized) catch {
            self.setStatusBanner("Current layout cannot be saved as a workspace");
            return;
        };
        const bytes = workspace_mod.serialize(self.allocator, &ws) catch {
            self.setStatusBanner("Workspace could not be serialized");
            return;
        };
        defer self.allocator.free(bytes);
        var write_status = output_export.writeAtomicUtf8(self.allocator, path, bytes, false);
        if (write_status == .already_exists) {
            const before = output_export.fileStamp(self.allocator, path) orelse return;
            const approved = win32.MessageBoxW(self.hwnd, std.unicode.utf8ToUtf16LeStringLiteral("This workspace file exists. Replace it with the captured layout?"), std.unicode.utf8ToUtf16LeStringLiteral("Confirm workspace overwrite"), win32.MB_YESNO | win32.MB_ICONWARNING | win32.MB_DEFBUTTON2) == win32.IDYES;
            if (!approved or self.exit_requested.load(.acquire)) return;
            const after = output_export.fileStamp(self.allocator, path) orelse return;
            if (!before.same(after)) {
                self.setStatusBanner("Workspace destination changed during confirmation; save again");
                return;
            }
            write_status = output_export.writeAtomicUtf8(self.allocator, path, bytes, true);
        }
        switch (write_status) {
            .written => self.setStatusBanner("Workspace saved; it stores layout and launch settings only"),
            .invalid_path, .invalid_utf8 => self.setStatusBanner("Workspace path is invalid"),
            .too_large => self.setStatusBanner("Workspace exceeds the 128 KiB limit"),
            .already_exists => self.setStatusBanner("Workspace file appeared during save; it was not replaced"),
            .io_error => self.setStatusBanner("Workspace could not be written"),
        }
    }

    const ExportOutcome = enum { written, canceled, unavailable, too_large, format_failed, memory_failed, overwrite_declined, already_exists, io_failed, invalid_path };

    fn exportCommandToDialog(self: *App, session_id: u64, command_id: u64, kind: selection.CommandTextKind) void {
        if (self.native_modal_active or self.exit_requested.load(.acquire)) return;
        self.native_modal_active = true;
        defer self.native_modal_active = false;
        var path_buf: [32768]u16 = @splat(0);
        const title = if (kind == .block) std.unicode.utf8ToUtf16LeStringLiteral("Export command block") else std.unicode.utf8ToUtf16LeStringLiteral("Export command output");
        const filter = [_:0]u16{ 'T', 'e', 'x', 't', ' ', 'f', 'i', 'l', 'e', 's', 0, '*', '.', 't', 'x', 't', 0, 0 };
        const default_name = "command-output.txt";
        for (default_name, 0..) |ch, i| path_buf[i] = ch;
        var ofn: win32.OPENFILENAMEW = .{
            .hwndOwner = self.hwnd,
            .lpstrFilter = @ptrCast(&filter),
            .nFilterIndex = 1,
            .lpstrFile = &path_buf,
            .nMaxFile = @intCast(path_buf.len),
            .lpstrTitle = title,
            .Flags = win32.OFN_PATHMUSTEXIST | win32.OFN_NOCHANGEDIR | win32.OFN_EXPLORER,
            .lpstrDefExt = std.unicode.utf8ToUtf16LeStringLiteral("txt"),
        };
        if (win32.GetSaveFileNameW(&ofn) == 0) {
            if (win32.CommDlgExtendedError() != 0) self.setStatusBanner("Save dialog failed");
            return;
        }
        const path_len = std.mem.indexOfScalar(u16, &path_buf, 0) orelse return;
        const path = std.unicode.utf16LeToUtf8Alloc(self.allocator, path_buf[0..path_len]) catch {
            self.setStatusBanner("The selected path could not be encoded as UTF-8");
            return;
        };
        defer self.allocator.free(path);
        switch (self.exportCommandToPath(session_id, command_id, kind, path, null)) {
            .written => self.setStatusBanner("Command text exported as UTF-8"),
            .canceled, .overwrite_declined => {},
            .unavailable => self.setStatusBanner("Command output or block is unavailable or evicted"),
            .too_large => self.setStatusBanner("Export exceeds the 1 MiB limit"),
            .format_failed => self.setStatusBanner("Command text could not be formatted"),
            .memory_failed => self.setStatusBanner("Not enough memory to prepare this export"),
            .already_exists => self.setStatusBanner("Destination appeared during export; no file was replaced"),
            .io_failed => self.setStatusBanner("Could not write the export file"),
            .invalid_path => self.setStatusBanner("The selected path is invalid"),
        }
    }

    fn exportCommandToPath(
        self: *App,
        session_id: u64,
        command_id: u64,
        kind: selection.CommandTextKind,
        path: ?[]const u8,
        test_overwrite_choice: ?bool,
    ) ExportOutcome {
        const selected_path = path orelse return .canceled;
        if (self.exit_requested.load(.acquire)) return .canceled;
        if (selected_path.len == 0) return .invalid_path;
        const preflight_session = self.tabs.findSessionById(session_id) orelse return .unavailable;
        var preflight = selection.commandTextSnapshotById(preflight_session, command_id, kind, output_export.MaxBytes);
        const preflight_status = preflight.status;
        preflight.deinit(preflight_session.allocator);
        switch (preflight_status) {
            .complete, .empty => {},
            .unavailable => return .unavailable,
            .too_large => return .too_large,
            .formatting_failed => return .format_failed,
            .out_of_memory => return .memory_failed,
        }
        const path_w = std.unicode.utf8ToUtf16LeAllocZ(self.allocator, selected_path) catch return .invalid_path;
        defer self.allocator.free(path_w);
        const attrs = win32.GetFileAttributesW(path_w);
        if (attrs != win32.INVALID_FILE_ATTRIBUTES and (attrs & win32.FILE_ATTRIBUTE_DIRECTORY) != 0) return .invalid_path;
        var overwrite_confirmed = false;
        if (attrs != win32.INVALID_FILE_ATTRIBUTES) {
            const before = output_export.fileStamp(self.allocator, selected_path) orelse return .io_failed;
            const approved = if (test_overwrite_choice) |choice| choice else blk: {
                const message = std.unicode.utf8ToUtf16LeStringLiteral("This file already exists. Replace it with the selected command text?");
                const caption = std.unicode.utf8ToUtf16LeStringLiteral("Confirm export overwrite");
                break :blk win32.MessageBoxW(self.hwnd, message, caption, win32.MB_YESNO | win32.MB_ICONWARNING | win32.MB_DEFBUTTON2) == win32.IDYES;
            };
            if (!approved or self.exit_requested.load(.acquire)) return .overwrite_declined;
            const after = output_export.fileStamp(self.allocator, selected_path) orelse return .io_failed;
            if (!before.same(after)) return .already_exists;
            overwrite_confirmed = true;
        }
        // The overwrite prompt is modal. Resolve the same session and command
        // again after it returns, and only then prepare a bounded snapshot.
        const sess = self.tabs.findSessionById(session_id) orelse return .unavailable;
        var snapshot = selection.commandTextSnapshotById(sess, command_id, kind, output_export.MaxBytes);
        defer snapshot.deinit(sess.allocator);
        switch (snapshot.status) {
            .complete, .empty => {},
            .unavailable => return .unavailable,
            .too_large => return .too_large,
            .formatting_failed => return .format_failed,
            .out_of_memory => return .memory_failed,
        }
        const bytes = snapshot.bytes orelse "";
        return switch (output_export.writeAtomicUtf8(self.allocator, selected_path, bytes, overwrite_confirmed)) {
            .written => .written,
            .invalid_path, .invalid_utf8 => .invalid_path,
            .too_large => .too_large,
            .already_exists => .already_exists,
            .io_error => .io_failed,
        };
    }

    fn clearCommandComparison(self: *App) void {
        if (self.history_comparison_lines) |lines| self.allocator.free(lines);
        if (self.history_comparison_left_text) |text| self.allocator.free(text);
        if (self.history_comparison_right_text) |text| self.allocator.free(text);
        self.history_comparison_lines = null;
        self.history_comparison_left_text = null;
        self.history_comparison_right_text = null;
        self.history_comparison_open = false;
        self.history_comparison_session_id = 0;
        self.history_comparison_left_id = 0;
        self.history_comparison_right_id = 0;
        self.history_comparison_first_line = 0;
    }

    fn clearInspectionOutput(self: *App) void {
        if (self.history_inspection_output) |text| self.allocator.free(text);
        self.history_inspection_output = null;
        self.history_inspection_output_expanded = false;
        self.history_inspection_output_status = .unavailable;
        self.history_inspection_output_session_id = 0;
        self.history_inspection_output_command_id = 0;
        self.history_inspection_output_first_line = 0;
    }

    fn scrollComparison(self: *App, delta: isize) void {
        const lines = self.history_comparison_lines orelse return;
        if (delta < 0) {
            self.history_comparison_first_line -|= @intCast(-delta);
        } else {
            self.history_comparison_first_line = @min(lines.len, self.history_comparison_first_line + @as(usize, @intCast(delta)));
        }
        self.needs_render = true;
    }

    fn scrollInspectionOutput(self: *App, delta: isize) void {
        const bytes = self.history_inspection_output orelse return;
        var count: usize = if (bytes.len == 0) 0 else 1;
        for (bytes) |ch| if (ch == '\n') {
            count += 1;
        };
        const max_first = count -| 1;
        if (delta < 0) {
            self.history_inspection_output_first_line -|= @intCast(-delta);
        } else {
            self.history_inspection_output_first_line = @min(max_first, self.history_inspection_output_first_line + @as(usize, @intCast(delta)));
        }
        self.needs_render = true;
    }

    fn handleHistoryAction(self: *App, action: schema.actions.ActionId) void {
        if (self.modal_kind != .command_history) self.openCommandHistory();
        if (self.modal_kind != .command_history) return;
        switch (action) {
            .inspect_history_selection => {
                self.history_show_bookmarks = false;
                self.clearInspectionOutput();
                self.history_inspecting = true;
            },
            .toggle_history_bookmarks => self.toggleHistoryBookmarks(),
            .toggle_history_output_preview => {
                if (self.history_show_bookmarks) return;
                self.history_inspecting = true;
                self.toggleInspectionOutput();
            },
            .mark_history_compare_anchor => {
                if (self.history_show_bookmarks) return;
                self.markHistoryComparisonAnchor();
            },
            .edit_history_bookmark_label => {
                if (!self.history_show_bookmarks) self.toggleHistoryBookmarks();
                self.beginHistoryBookmarkLabelEdit();
            },
            else => return,
        }
        self.needs_render = true;
        if (self.hwnd != null) _ = win32.InvalidateRect(self.hwnd, null, 0);
    }

    fn markHistoryComparisonAnchor(self: *App) void {
        const session_id = self.history_session_id;
        const command_id = self.history_selected_id orelse return;
        const sess = self.tabs.findSessionById(session_id) orelse return;
        if (!selection.commandOutputAvailableById(sess, command_id)) {
            self.setStatusBanner("This command output is unavailable or evicted");
            return;
        }
        self.history_compare_anchor_id = command_id;
        self.setStatusBanner("Comparison first command selected");
        self.needs_render = true;
    }

    fn compareHistorySelection(self: *App) void {
        const session_id = self.history_session_id;
        const left_id = self.history_compare_anchor_id orelse {
            self.setStatusBanner("Select a command and press M before comparing");
            return;
        };
        const right_id = self.history_selected_id orelse return;
        const sess = self.tabs.findSessionById(session_id) orelse return;
        var left = selection.commandTextSnapshotById(sess, left_id, .output, command_diff.MaxInputBytes);
        defer left.deinit(sess.allocator);
        var right = selection.commandTextSnapshotById(sess, right_id, .output, command_diff.MaxInputBytes);
        defer right.deinit(sess.allocator);
        const statuses = [_]selection.CommandTextStatus{ left.status, right.status };
        for (statuses) |status| switch (status) {
            .complete, .empty => {},
            .unavailable => {
                self.setStatusBanner("Comparison stopped: an output is unavailable or evicted");
                return;
            },
            .too_large => {
                self.setStatusBanner("Comparison stopped: each output is limited to 64 KiB");
                return;
            },
            .formatting_failed => {
                self.setStatusBanner("Comparison could not format terminal output");
                return;
            },
            .out_of_memory => {
                self.setStatusBanner("Not enough memory to prepare comparison");
                return;
            },
        };
        const left_bytes = left.bytes orelse "";
        const right_bytes = right.bytes orelse "";
        var result = command_diff.compare(self.allocator, left_bytes, right_bytes) catch |err| {
            self.setStatusBanner(switch (err) {
                error.InputTooLarge => "Comparison input exceeds 64 KiB",
                error.TooManyLines => "Comparison supports at most 512 lines per output",
                error.OperationLimitExceeded => "Comparison exceeds its bounded work limit",
                error.InvalidUtf8 => "Comparison input is not valid UTF-8",
                error.OutOfMemory => "Not enough memory to prepare comparison",
            });
            return;
        };
        self.clearCommandComparison();
        self.history_comparison_session_id = session_id;
        self.history_comparison_left_id = left_id;
        self.history_comparison_right_id = right_id;
        self.history_comparison_left_text = left.bytes;
        self.history_comparison_right_text = right.bytes;
        left.bytes = null;
        right.bytes = null;
        self.history_comparison_lines = result.lines;
        result.lines = &.{};
        self.history_comparison_open = true;
        self.history_comparison_first_line = 0;
        self.needs_render = true;
    }

    fn toggleInspectionOutput(self: *App) void {
        if (self.history_inspection_output_expanded) {
            self.clearInspectionOutput();
            self.needs_render = true;
            return;
        }
        const session_id = self.history_session_id;
        const command_id = self.history_selected_id orelse return;
        const sess = self.tabs.findSessionById(session_id) orelse return;
        var snapshot = selection.commandTextSnapshotById(sess, command_id, .output, HistoryOutputPreviewMaxBytes);
        self.clearInspectionOutput();
        self.history_inspection_output_session_id = session_id;
        self.history_inspection_output_command_id = command_id;
        self.history_inspection_output_expanded = true;
        self.history_inspection_output_status = snapshot.status;
        if (snapshot.status == .complete) {
            self.history_inspection_output = snapshot.bytes;
            snapshot.bytes = null;
        }
        snapshot.deinit(sess.allocator);
        self.needs_render = true;
    }

    fn exportSelectedHistoryCommand(self: *App, kind: selection.CommandTextKind) void {
        const command_id = self.history_selected_id orelse return;
        self.exportCommandToDialog(self.history_session_id, command_id, kind);
    }

    fn appendHistoryFilterUtf16(self: *App, units: []const u16) void {
        const utf8 = std.unicode.utf16LeToUtf8Alloc(self.allocator, units) catch return;
        defer self.allocator.free(utf8);
        var offset: usize = 0;
        while (offset < utf8.len) {
            const width = std.unicode.utf8ByteSequenceLength(utf8[offset]) catch break;
            if (offset + width > utf8.len) break;
            if (utf8[offset] >= 0x20 and utf8[offset] != 0x7f) {
                if (width > self.history_filter_buf.len - self.history_filter_len) break;
                @memcpy(self.history_filter_buf[self.history_filter_len..][0..width], utf8[offset..][0..width]);
                self.history_filter_len += width;
            }
            offset += width;
        }
        self.history_selected_id = null;
        self.history_first_row = 0;
        self.moveHistorySelection(1);
        self.needs_render = true;
    }

    pub fn buildModalOverlayParams(
        self: *App,
        rows_out: *[16]renderer_mod.ModalItemDraw,
        text_storage: *[16][128]u8,
        badge_storage: *[16][48]u8,
        title_buf: *[96]u8,
        sub_buf: *[160]u8,
        footer_buf: *[128]u8,
    ) ?renderer_mod.ModalOverlayParams {
        if (self.modal_kind == .none) return null;

        if (self.modal_kind == .paste_review) return self.buildPasteReview(rows_out, text_storage, badge_storage, title_buf, sub_buf);

        if (self.modal_kind == .protocol_inspector) {
            const view = self.collectProtocolView();
            if (self.protocol_selected >= view.len) self.protocol_selected = if (view.len > 0) view.len - 1 else 0;
            const start = if (self.protocol_selected > 7) self.protocol_selected - 7 else 0;
            var row_count: usize = 0;
            for (start..@min(view.len, start + rows_out.len)) |index| {
                const event = view.events[index];
                const relative_us = self.metrics.qpcToUs(@max(0, event.timestamp_qpc - self.metrics.t_entry_qpc));
                const line = std.fmt.bufPrint(&text_storage[row_count], "{d:.1}ms  sid {d}  {s}  {s}  {d} bytes", .{
                    relative_us / 1000.0, event.session_id, @tagName(event.family), @tagName(event.operation), event.payload_bytes,
                }) catch "Protocol observation";
                const badge = std.fmt.bufPrint(&badge_storage[row_count], "{s}/{s}", .{ @tagName(event.direction), @tagName(event.outcome) }) catch "";
                rows_out[row_count] = .{ .text_utf8 = line, .badge_utf8 = badge, .selected = index == self.protocol_selected };
                row_count += 1;
            }
            const title = std.fmt.bufPrint(title_buf, "Protocol Inspector", .{}) catch "Protocol Inspector";
            const subtitle = std.fmt.bufPrint(sub_buf, "{d} events  overwritten {d}  truncated {d}  family {s}  direction {s}  outcome {s}  session {s}", .{
                view.len,                                             view.overwritten,                                        view.truncated,
                if (self.protocol_family) |f| @tagName(f) else "all", if (self.protocol_direction) |d| @tagName(d) else "all", if (self.protocol_outcome) |o| @tagName(o) else "all",
                if (self.protocol_all_sessions) "all" else "active",
            }) catch "Observed transport sequences only";
            const footer = std.fmt.bufPrint(footer_buf, "F/D/O/S filters  Up/Down browse  Ctrl+C event  J copy JSON  E save JSON  Esc close", .{}) catch "Esc: Close";
            return .{ .visible = true, .title_utf8 = title, .subtitle_utf8 = subtitle, .footer_utf8 = footer, .items = rows_out[0..row_count], .interactive_rows = false };
        }

        if (self.modal_kind == .metrics_inspector) {
            for (self.tabs.sessions.items) |sess| sess.parser_instrumented.store(true, .release);
            const stats = self.metrics.rollingStats();
            var memory: win32.PROCESS_MEMORY_COUNTERS_EX = .{};
            _ = win32.K32GetProcessMemoryInfo(win32.GetCurrentProcess(), &memory, memory.cb);
            var row: usize = 0;
            const Row = struct {
                fn add(rows: *[16]renderer_mod.ModalItemDraw, storage: *[16][128]u8, idx: *usize, comptime fmt: []const u8, args: anytype) void {
                    if (idx.* >= rows.len) return;
                    const line = std.fmt.bufPrint(&storage[idx.*], fmt, args) catch "unavailable";
                    rows[idx.*] = .{ .text_utf8 = line };
                    idx.* += 1;
                }
            }.add;
            Row(rows_out, text_storage, &row, "Process working set {d} MiB; private {d} MiB (OS)", .{ memory.WorkingSetSize / (1024 * 1024), memory.PrivateUsage / (1024 * 1024) });
            Row(rows_out, text_storage, &row, "Frames submitted {d}; resize {d}; coalesced {d}", .{ self.metrics.frames_presented, self.metrics.resize_ops_executed, self.metrics.resize_coalesced_skips });
            Row(rows_out, text_storage, &row, "CPU frame prep n={d} median {d:.1}us p95 {d:.1}us max {d:.1}us", .{ stats.prep.count, stats.prep.median_us, stats.prep.p95_us, stats.prep.max_us });
            Row(rows_out, text_storage, &row, "Present call n={d} median {d:.1}us p95 {d:.1}us max {d:.1}us", .{ stats.submit.count, stats.submit.median_us, stats.submit.p95_us, stats.submit.max_us });
            Row(rows_out, text_storage, &row, "Frame interval n={d} median {d:.1}us p95 {d:.1}us", .{ stats.interval.count, stats.interval.median_us, stats.interval.p95_us });
            Row(rows_out, text_storage, &row, "Glyph atlas {d} entries; evictions {d}", .{ self.renderer.glyph_atlas.map.count(), self.renderer.glyph_atlas.evictions });
            Row(rows_out, text_storage, &row, "Tabs {d}; sessions {d}; active panes {d}", .{ self.tabs.tabs.items.len, self.tabs.sessions.items.len, if (self.tabs.activeTabConst()) |tab| tab.paneCount() else @as(usize, 0) });
            if (self.tabs.activeSession()) |sess| {
                const calls = sess.vt_processing_calls.load(.acquire);
                const total = sess.vt_processing_total_qpc.load(.acquire);
                const max_ticks = sess.vt_processing_max_qpc.load(.acquire);
                Row(rows_out, text_storage, &row, "Session {d}: VT processing n={d} avg {d:.1}us max {d:.1}us", .{
                    sess.id, calls, if (calls > 0) self.metrics.qpcToUs(@intCast(total / calls)) else @as(f64, 0), self.metrics.qpcToUs(@intCast(max_ticks)),
                });
                if (sess.pty) |pty| {
                    const output = pty.out_queue.telemetry();
                    const input = pty.in_queue.telemetry();
                    Row(rows_out, text_storage, &row, "PTY out {d} bytes; queue {d}/{d}; high {d}", .{ output.total_bytes, output.occupancy, output.capacity, output.high_water });
                    Row(rows_out, text_storage, &row, "PTY in {d} bytes; queue {d}/{d}; high {d}", .{ input.total_bytes, input.occupancy, input.capacity, input.high_water });
                    Row(rows_out, text_storage, &row, "Backpressure out {d} in {d}; dropped input {d}", .{ output.backpressure_waits, input.backpressure_waits, input.dropped_bytes });
                }
                sess.mutex.lock();
                const gfx = @import("graphics/store.zig").diagnostics(if (comptime @import("graphics/store.zig").available) sess.graphics_store else null);
                var scrollback_rows: usize = 0;
                if (sess.term != null) _ = c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &scrollback_rows);
                const command_count = if (sess.commands) |history| history.len else @as(usize, 0);
                const bookmark_count = sess.bookmarks.len;
                sess.mutex.unlock();
                Row(rows_out, text_storage, &row, "Graphics reserved CPU {d} GPU {d}; images {d} placements {d}", .{ gfx.process_cpu_bytes, gfx.process_gpu_bytes, gfx.total_images, gfx.total_placements });
                Row(rows_out, text_storage, &row, "Graphics pending {d}; device recoveries {d}", .{ gfx.total_pending, gfx.devloss_recoveries });
                Row(rows_out, text_storage, &row, "Scrollback {d} rows; commands {d}; bookmarks {d}", .{ scrollback_rows, command_count, bookmark_count });
                const search_summary = sess.getSearchSummary();
                Row(rows_out, text_storage, &row, "Search {d} results; {s}", .{ search_summary.total, if (search_summary.truncated) "partial" else "complete/idle" });
            }
            const title = std.fmt.bufPrint(title_buf, "Performance and Resources", .{}) catch "Metrics";
            const subtitle = std.fmt.bufPrint(sub_buf, "CPU timings and app accounting; GPU bytes are reservations, not VRAM residency", .{}) catch "CPU timings";
            const footer = std.fmt.bufPrint(footer_buf, "E: Export JSON  Esc: Close  |  No display or input-to-photon latency measured", .{}) catch "E: Export  Esc: Close";
            return .{ .visible = true, .title_utf8 = title, .subtitle_utf8 = subtitle, .footer_utf8 = footer, .items = rows_out[0..row], .interactive_rows = false };
        }

        if (self.modal_kind == .action_palette) {
            const count = self.paletteCount();
            if (self.palette_selected >= count) self.palette_selected = 0;
            const start = if (self.palette_selected > 7) self.palette_selected - 7 else 0;
            var row_count: usize = 0;
            for (start..@min(count, start + rows_out.len)) |index| {
                const act = self.paletteActionAt(index) orelse continue;
                const label = std.fmt.bufPrint(&text_storage[row_count], "{s}", .{act.toString()}) catch act.toString();
                var badge_len: usize = 0;
                for (self.cfg.key_bindings[0..self.cfg.key_binding_count]) |binding| {
                    if (binding.action != act) continue;
                    if (badge_len > 0 and badge_len + 2 < badge_storage[row_count].len) {
                        badge_storage[row_count][badge_len] = ',';
                        badge_storage[row_count][badge_len + 1] = ' ';
                        badge_len += 2;
                    }
                    badge_len += schema.actions.formatChord(binding.chord, badge_storage[row_count][badge_len..]).len;
                }
                rows_out[row_count] = .{ .text_utf8 = label, .badge_utf8 = badge_storage[row_count][0..badge_len], .selected = index == self.palette_selected };
                row_count += 1;
            }
            const act = self.paletteActionAt(self.palette_selected);
            const reason = if (act) |a| self.paletteUnavailable(a) else null;
            const subtitle = std.fmt.bufPrint(sub_buf, "Filter: {s}  |  {d} actions  |  {s}", .{
                self.palette_query[0..self.palette_query_len],       count,
                if (reason) |r| r else "Enter runs selected action",
            }) catch "Action search";
            const title = std.fmt.bufPrint(title_buf, "Action Palette", .{}) catch "Actions";
            const footer = std.fmt.bufPrint(footer_buf, "Up/Down: Browse  Enter: Run  Esc: Close", .{}) catch "Enter: Run  Esc: Close";
            return .{ .visible = true, .title_utf8 = title, .subtitle_utf8 = subtitle, .footer_utf8 = footer, .items = rows_out[0..row_count], .interactive_rows = false };
        }

        if (self.modal_kind == .profile_chooser) {
            const cat = self.discovered_catalog.slice();
            const n = @min(cat.len, 12);
            for (cat[0..n], 0..) |*de, i| {
                const line = std.fmt.bufPrint(&text_storage[i], "{d}. {s}", .{ i + 1, de.label() }) catch de.label();
                const badge = std.fmt.bufPrint(&badge_storage[i], "{s}", .{de.source()}) catch de.source();
                rows_out[i] = .{
                    .text_utf8 = line,
                    .badge_utf8 = badge,
                    .selected = (i == self.chooser_selected),
                };
            }
            const title = std.fmt.bufPrint(title_buf, "Shell Profile Chooser - {s}", .{self.chooser_target.label()}) catch "Profile Chooser";
            var sub_slice: []const u8 = "";
            if (self.chooser_target == .equivalent_dir) {
                if (self.tabs.activeSession()) |as| {
                    var cb: [512]u8 = undefined;
                    if (as.getBestCwd(&cb)) |best| {
                        const tail = if (best.path.len > 64) best.path[best.path.len - 64 ..] else best.path;
                        sub_slice = std.fmt.bufPrint(sub_buf, "From {s}: {s}", .{ best.source, tail }) catch "";
                    } else {
                        sub_slice = "No active CWD tracked (opens profile default CWD)";
                    }
                }
            } else {
                sub_slice = std.fmt.bufPrint(sub_buf, "{d} shells available ({d} WSL distros)", .{
                    self.discovered_catalog.count,
                    self.discovered_catalog.wsl_distro_count,
                }) catch "";
            }
            const ftr = std.fmt.bufPrint(footer_buf, "Enter/Click: Open  |  Tab: Mode ({s})  |  Esc: Close", .{self.chooser_target.next().label()}) catch "";
            return .{
                .visible = true,
                .title_utf8 = title,
                .subtitle_utf8 = sub_slice,
                .footer_utf8 = ftr,
                .items = rows_out[0..n],
                .interactive_rows = true,
            };
        }

        if (self.modal_kind == .workspace_manager) {
            self.ensureWorkspaceSelection();
            const entries = self.workspace_manager_entries orelse &.{};
            var matching_count: usize = 0;
            for (entries) |entry| if (self.workspaceEntryMatches(entry)) {
                matching_count += 1;
            };
            const title = std.fmt.bufPrint(title_buf, "Workspaces", .{}) catch "Workspaces";
            const subtitle: []const u8 = if (self.workspace_edit_mode != .none)
                (std.fmt.bufPrint(sub_buf, "{s}: {s}", .{ switch (self.workspace_edit_mode) {
                    .new => "New name",
                    .rename => "Rename",
                    .duplicate => "Duplicate as",
                    .none => "Name",
                }, self.workspace_edit_buf[0..self.workspace_edit_len] }) catch "Enter workspace name")
            else if (self.workspace_filter_len > 0)
                (std.fmt.bufPrint(sub_buf, "Filter: {s}", .{self.workspace_filter_buf[0..self.workspace_filter_len]}) catch "Workspace filter")
            else
                (std.fmt.bufPrint(sub_buf, "{d} named workspace(s)", .{matching_count}) catch "Named workspaces");
            var row_count: usize = 0;
            var matched_index: usize = 0;
            for (entries) |entry| {
                if (!self.workspaceEntryMatches(entry)) continue;
                if (matched_index < self.workspace_first_row) {
                    matched_index += 1;
                    continue;
                }
                if (row_count >= rows_out.len) break;
                const selected = entry.name.len == self.workspace_selected_name_len and std.mem.eql(u8, entry.name, self.workspace_selected_name[0..self.workspace_selected_name_len]);
                rows_out[row_count] = .{ .text_utf8 = entry.name, .badge_utf8 = if (entry.malformed) "invalid" else "", .selected = selected };
                row_count += 1;
                matched_index += 1;
            }
            const footer = if (self.workspace_edit_mode != .none)
                (std.fmt.bufPrint(footer_buf, "Enter: Save  Esc: Cancel  Backspace: Edit", .{}) catch "Enter: Save  Esc: Cancel")
            else
                (std.fmt.bufPrint(footer_buf, "Up/Down browse | Enter open | Ctrl: N save, U update, R rename, D duplicate, O file | Delete remove | Esc close", .{}) catch "Enter open | Esc close");
            return .{ .visible = true, .title_utf8 = title, .subtitle_utf8 = subtitle, .footer_utf8 = footer, .items = rows_out[0..row_count], .interactive_rows = true };
        }

        if (self.modal_kind == .command_history) {
            const sess = self.tabs.findSessionById(self.history_session_id) orelse {
                self.clearCommandComparison();
                self.clearInspectionOutput();
                self.history_compare_anchor_id = null;
                self.history_selected_id = null;
                const title = std.fmt.bufPrint(title_buf, "Command History", .{}) catch "Command History";
                return .{ .visible = true, .title_utf8 = title, .subtitle_utf8 = "Owning session is closed", .footer_utf8 = "Esc: Close", .items = &.{} };
            };
            if (self.history_show_bookmarks) {
                sess.mutex.lock();
                defer sess.mutex.unlock();
                const bookmarks = &sess.bookmarks;
                var selected_pos: ?usize = null;
                for (bookmarks.items[0..bookmarks.len], 0..) |bookmark, i| {
                    if (self.history_bookmark_selected_id == bookmark.id) selected_pos = i;
                }
                if (selected_pos == null) self.history_bookmark_label_editing = false;
                if (selected_pos == null and bookmarks.len > 0) {
                    // An evicted edit target must not silently become the next
                    // bookmark selected by the list's fallback behavior.
                    self.history_bookmark_label_editing = false;
                    selected_pos = bookmarks.len - 1;
                    self.history_bookmark_selected_id = bookmarks.items[bookmarks.len - 1].id;
                }
                const selected = selected_pos orelse 0;
                const start = if (selected > 7) selected - 7 else 0;
                const end = @min(bookmarks.len, start + rows_out.len);
                var row_count: usize = 0;
                for (bookmarks.items[start..end], start..) |*bookmark, pos| {
                    var point: c.GhosttyPointCoordinate = undefined;
                    const located = c.ghostty_tracked_grid_ref_has_value(bookmark.location) and
                        c.ghostty_tracked_grid_ref_point(bookmark.location, c.GHOSTTY_POINT_TAG_SCREEN, &point) == c.GHOSTTY_SUCCESS;
                    const label = if (bookmark.label_len > 0 and bookmark.label_len <= bookmark.label.len)
                        bookmark.label[0..bookmark.label_len]
                    else
                        "Bookmark";
                    const row = if (located)
                        std.fmt.bufPrint(&text_storage[row_count], "{s}  ({d}, {d})", .{ label, point.x, point.y }) catch label
                    else
                        std.fmt.bufPrint(&text_storage[row_count], "{s}  (location unavailable)", .{label}) catch label;
                    const badge = if (bookmark.command_id) |command_id|
                        (std.fmt.bufPrint(&badge_storage[row_count], "command {d}", .{command_id}) catch "command")
                    else
                        "";
                    rows_out[row_count] = .{ .text_utf8 = row, .badge_utf8 = badge, .selected = pos == selected };
                    row_count += 1;
                }
                const title = std.fmt.bufPrint(title_buf, "Output Bookmarks", .{}) catch "Output Bookmarks";
                const sub = if (self.history_bookmark_label_editing)
                    (std.fmt.bufPrint(sub_buf, "Label: {s}", .{self.history_bookmark_label_buf[0..self.history_bookmark_label_len]}) catch "Edit bookmark label")
                else
                    (std.fmt.bufPrint(sub_buf, "Session {d}  |  {d} saved locations", .{ sess.id, bookmarks.len }) catch "Session bookmarks");
                const footer = if (self.history_bookmark_label_editing)
                    (std.fmt.bufPrint(footer_buf, "Enter Save  Esc Cancel  Backspace Edit", .{}) catch "Enter Save  Esc Cancel")
                else
                    (std.fmt.bufPrint(footer_buf, "Ctrl+Alt+Shift+J History  Ctrl+Alt+Shift+N Label  Enter Jump  Backspace/Delete Remove  Esc Close", .{}) catch "Enter Jump  Backspace Remove  Esc Close");
                return .{ .visible = true, .title_utf8 = title, .subtitle_utf8 = sub, .footer_utf8 = footer, .items = rows_out[0..row_count] };
            }
            sess.mutex.lock();
            defer sess.mutex.unlock();
            const history = (if (sess.cfg.shell_integration_enabled) sess.commands else null) orelse {
                const title = std.fmt.bufPrint(title_buf, "Command History", .{}) catch "Command History";
                const help = [_][]const u8{
                    "Set [shell_integration] enabled = true.",
                    "Reload Fano configuration.",
                    "Load the integration hook in your shell.",
                    "Command text needs two separate opt-ins:",
                    "Fano: command_text = true (same table).",
                    "PowerShell: -ReportCommandText when enabling.",
                };
                for (help, 0..) |line, i| rows_out[i] = .{ .text_utf8 = line };
                return .{ .visible = true, .title_utf8 = title, .subtitle_utf8 = "Shell integration is disabled", .footer_utf8 = "Esc: Close", .items = rows_out[0..help.len], .interactive_rows = false };
            };
            if (self.history_comparison_open) {
                var left_record: ?*@import("terminal/commands.zig").Record = null;
                var right_record: ?*@import("terminal/commands.zig").Record = null;
                if (self.history_comparison_session_id == sess.id) {
                    for (history.records[0..history.len]) |*record| {
                        if (record.id == self.history_comparison_left_id) left_record = record;
                        if (record.id == self.history_comparison_right_id) right_record = record;
                    }
                }
                const valid = left_record != null and right_record != null and
                    selection.commandOutputAvailableLocked(sess, self.history_comparison_left_id) and
                    selection.commandOutputAvailableLocked(sess, self.history_comparison_right_id);
                if (!valid) {
                    self.clearCommandComparison();
                    self.setStatusBanner("Comparison cleared because a command or output was evicted");
                } else {
                    const left_rec = left_record.?;
                    const right_rec = right_record.?;
                    const left_name = if (left_rec.text_len > 0 and left_rec.text_len <= left_rec.text.len) left_rec.text[0..left_rec.text_len] else "(command text unavailable)";
                    const right_name = if (right_rec.text_len > 0 and right_rec.text_len <= right_rec.text.len) right_rec.text[0..right_rec.text_len] else "(command text unavailable)";
                    const title = std.fmt.bufPrint(title_buf, "Command Output Comparison", .{}) catch "Command Comparison";
                    const sub = std.fmt.bufPrint(sub_buf, "A: {s}  |  B: {s}", .{ utf8Prefix(left_name, 46), utf8Prefix(right_name, 46) }) catch "Selected command outputs";
                    const lines = self.history_comparison_lines orelse &.{};
                    const start = @min(self.history_comparison_first_line, lines.len);
                    const end = @min(lines.len, start + rows_out.len);
                    for (lines[start..end], 0..) |line, row| {
                        const marker: []const u8 = switch (line.kind) {
                            .unchanged => "= ",
                            .removed => "- ",
                            .added => "+ ",
                        };
                        const text = std.fmt.bufPrint(&text_storage[row], "{s}{s}", .{ marker, utf8Prefix(line.text, 126) }) catch marker;
                        const badge: []const u8 = switch (line.kind) {
                            .unchanged => if (line.has_line_break) "same" else "same; no final LF",
                            .removed => if (line.has_line_break) "removed" else "removed; no final LF",
                            .added => if (line.has_line_break) "added" else "added; no final LF",
                        };
                        rows_out[row] = .{ .text_utf8 = text, .badge_utf8 = badge, .selected = false };
                    }
                    const footer = std.fmt.bufPrint(footer_buf, "↑/↓ Scroll  Backspace: History  Esc: Close", .{}) catch "Backspace: History  Esc: Close";
                    return .{ .visible = true, .title_utf8 = title, .subtitle_utf8 = sub, .footer_utf8 = footer, .items = rows_out[0 .. end - start] };
                }
            }
            if (self.history_inspecting) {
                var selected_record: ?*@import("terminal/commands.zig").Record = null;
                if (self.history_selected_id) |selected_id| {
                    for (history.records[0..history.len]) |*record| {
                        if (record.session_id == sess.id and record.id == selected_id) {
                            selected_record = record;
                            break;
                        }
                    }
                }
                const title = std.fmt.bufPrint(title_buf, "Command Inspection", .{}) catch "Command Inspection";
                if (selected_record) |record| {
                    const command = if (record.text_len > 0 and record.text_len <= record.text.len) record.text[0..record.text_len] else "(not reported)";
                    const cwd = if (record.cwd_len > 0 and record.cwd_len <= record.cwd.len) record.cwd[0..record.cwd_len] else "(not captured)";
                    var qpf: i64 = 0;
                    _ = win32.QueryPerformanceFrequency(&qpf);
                    var duration_buf: [48]u8 = undefined;
                    const duration = formatObservedDuration(record.duration_qpc_ticks, qpf, &duration_buf);
                    const output_available = selection.commandOutputAvailableLocked(sess, record.id);
                    const has_location = trackedLocationAvailable(record.prompt) or trackedLocationAvailable(record.command_start) or trackedLocationAvailable(record.output_start);
                    var exit_buf: [64]u8 = undefined;
                    const exit_status = if (record.has_exit_status) std.fmt.bufPrint(&exit_buf, "{d} (shell-defined; PowerShell uses 0/1)", .{record.exit_status}) catch "unavailable" else "unavailable";
                    const values = [_][]const u8{
                        command,
                        cwd,
                        @tagName(record.state),
                        exit_status,
                        duration,
                        if (output_available) "available" else "unavailable",
                        if (has_location) "available" else "evicted or unavailable",
                    };
                    const labels = [_][]const u8{ "Command", "Working directory", "Completion", "Reported status", "Observed interval", "Command output", "Terminal location" };
                    for (labels, values, 0..) |label, value, row| {
                        const line = std.fmt.bufPrint(&text_storage[row], "{s}: {s}", .{ label, utf8Prefix(value, text_storage[row].len - label.len - 2) }) catch label;
                        rows_out[row] = .{ .text_utf8 = line, .selected = row == 0 };
                    }
                    var metadata_count: usize = values.len;
                    if (record.text_len == 0 and (record.state == .complete or record.state == .interrupted)) {
                        const text_help = if (sess.cfg.shell_integration_command_text) "Text storage: Enabled; new shell reports <=256 UTF-8 bytes only." else "Text storage: Off; set shell_integration.command_text = true, then reload Fano.";
                        rows_out[metadata_count] = .{ .text_utf8 = text_help };
                        rows_out[metadata_count + 1] = .{ .text_utf8 = "PowerShell: Enable-FanoShellIntegration -ReportCommandText" };
                        metadata_count += 2;
                    }
                    if (self.history_inspection_output_expanded and self.history_inspection_output_session_id == sess.id and self.history_inspection_output_command_id == record.id) {
                        const retained_output_available = selection.commandOutputAvailableLocked(sess, record.id);
                        if (!retained_output_available) {
                            self.clearInspectionOutput();
                            self.history_inspection_output_expanded = true;
                            self.history_inspection_output_session_id = sess.id;
                            self.history_inspection_output_command_id = record.id;
                            self.history_inspection_output_status = .unavailable;
                        }
                        const status_text: []const u8 = if (!retained_output_available) "Output unavailable or evicted" else switch (self.history_inspection_output_status) {
                            .complete => "Output (expanded)",
                            .empty => "Output is empty",
                            .unavailable => "Output unavailable or evicted",
                            .too_large => "Output exceeds the 64 KiB preview limit",
                            .formatting_failed => "Output could not be formatted",
                            .out_of_memory => "Not enough memory to prepare output",
                        };
                        const status_row = metadata_count;
                        rows_out[status_row] = .{ .text_utf8 = status_text, .badge_utf8 = "output", .selected = false };
                        var row_count = status_row + 1;
                        if (retained_output_available and self.history_inspection_output_status == .empty) {
                            rows_out[row_count] = .{ .text_utf8 = "(empty output)", .selected = false };
                            row_count += 1;
                        } else if (retained_output_available and self.history_inspection_output_status == .complete) {
                            const output_bytes = self.history_inspection_output orelse "";
                            var line_index: usize = 0;
                            var line_start: usize = 0;
                            while (line_start <= output_bytes.len and row_count < rows_out.len) : (line_index += 1) {
                                const line_end = std.mem.indexOfScalarPos(u8, output_bytes, line_start, '\n') orelse output_bytes.len;
                                if (line_index >= self.history_inspection_output_first_line) {
                                    const prefix = if (line_end < output_bytes.len) "  " else "  ";
                                    const rendered = std.fmt.bufPrint(&text_storage[row_count], "{s}{s}", .{ prefix, utf8Prefix(output_bytes[line_start..line_end], 126) }) catch "  ";
                                    rows_out[row_count] = .{ .text_utf8 = rendered, .selected = false };
                                    row_count += 1;
                                }
                                if (line_end == output_bytes.len) break;
                                line_start = line_end + 1;
                            }
                        }
                        const sub = std.fmt.bufPrint(sub_buf, "Captured for session {d}, command {d}", .{ sess.id, record.id }) catch "Captured command metadata";
                        const footer = std.fmt.bufPrint(footer_buf, "Ctrl+Alt+Shift+P Collapse  ↑/↓ Scroll  Backspace: History  Esc: Close", .{}) catch "Collapse  Esc: Close";
                        return .{ .visible = true, .title_utf8 = title, .subtitle_utf8 = sub, .footer_utf8 = footer, .items = rows_out[0..row_count], .interactive_rows = false };
                    }
                    const sub = std.fmt.bufPrint(sub_buf, "Captured for session {d}, command {d}", .{ sess.id, record.id }) catch "Captured command metadata";
                    const footer = std.fmt.bufPrint(footer_buf, "Ctrl+Alt+Shift: P output, W directory | Ctrl+O select | Ctrl+Shift+O copy | Ctrl+Shift+C text | Backspace history", .{}) catch "Backspace: History  Esc: Close";
                    return .{ .visible = true, .title_utf8 = title, .subtitle_utf8 = sub, .footer_utf8 = footer, .items = rows_out[0..metadata_count], .interactive_rows = false };
                }
                self.clearInspectionOutput();
                self.history_selected_id = null;
                self.history_inspecting = false;
            }
            var matching: [128]usize = undefined;
            var matching_count: usize = 0;
            var selected_pos: ?usize = null;
            for (history.records[0..history.len], 0..) |*record, record_idx| {
                if (!historyRecordMatches(record, self.history_filter_buf[0..self.history_filter_len])) continue;
                if (matching_count < matching.len) {
                    matching[matching_count] = record_idx;
                    if (self.history_selected_id == record.id) selected_pos = matching_count;
                    matching_count += 1;
                }
            }
            if (selected_pos == null and matching_count > 0) {
                selected_pos = matching_count - 1;
                self.history_selected_id = history.records[matching[matching_count - 1]].id;
            }
            const selected = selected_pos orelse 0;
            const start = if (selected > 7) selected - 7 else 0;
            const end = @min(matching_count, start + rows_out.len);
            var out_count: usize = 0;
            for (matching[start..end], start..) |record_idx, pos| {
                const record = &history.records[record_idx];
                const command = if (record.text_len > 0 and record.text_len <= record.text.len)
                    record.text[0..record.text_len]
                else if (record.state == .prompt or record.state == .input)
                    "(awaiting execution)"
                else if (!sess.cfg.shell_integration_command_text)
                    "(text storage off; Inspect for opt-ins)"
                else
                    "(text not reported; Inspect for opt-ins)";
                const row = std.fmt.bufPrint(&text_storage[out_count], "{s}", .{utf8Prefix(command, text_storage[out_count].len)}) catch "(command)";
                var badge: []const u8 = "running";
                if (record.state == .complete) {
                    badge = if (record.has_exit_status)
                        (std.fmt.bufPrint(&badge_storage[out_count], "status {d}", .{record.exit_status}) catch "complete")
                    else
                        "complete";
                } else if (record.state == .interrupted) {
                    badge = "interrupted";
                } else if (record.state == .prompt or record.state == .input) {
                    badge = @tagName(record.state);
                }
                rows_out[out_count] = .{ .text_utf8 = row, .badge_utf8 = badge, .selected = pos == selected };
                out_count += 1;
            }
            const title = std.fmt.bufPrint(title_buf, "Command History", .{}) catch "Command History";
            const sub = std.fmt.bufPrint(sub_buf, "Filter: {s}  |  {d} retained", .{ self.history_filter_buf[0..self.history_filter_len], matching_count }) catch "Command history";
            const footer = std.fmt.bufPrint(footer_buf, "Up/Down select | Enter jump | Ctrl+Alt+Shift: I inspect, A mark, D diff, J bookmarks | Ctrl+O output | Esc close", .{}) catch "Enter jump | Esc close";
            return .{ .visible = true, .title_utf8 = title, .subtitle_utf8 = sub, .footer_utf8 = footer, .items = rows_out[0..out_count] };
        }

        // Read-only Environment Inspector, bound to the session selected when opened.
        const as = self.tabs.findSessionById(self.env_session_id) orelse {
            rows_out[0] = .{ .text_utf8 = "Owning session is closed" };
            return .{ .visible = true, .title_utf8 = "Session Diagnostics", .footer_utf8 = "Esc: Close", .items = rows_out[0..1] };
        };
        const env_snap = as.getEnvironmentSnapshot();
        var cwd_buf: [512]u8 = undefined;
        const best_opt = as.getBestCwd(&cwd_buf);
        const src_ctx: env_paths.TranslationContext = .{
            .kind = env_snap.kind,
            .distro_name = env_snap.distroName(),
            .msys_root = env_snap.msysRoot(),
        };

        var row_i: usize = 0;
        const appendRow = struct {
            fn put(
                idx: *usize,
                ro: *[16]renderer_mod.ModalItemDraw,
                ts: *[16][128]u8,
                bs: *[16][48]u8,
                k: []const u8,
                v: []const u8,
                b: []const u8,
            ) void {
                if (idx.* >= 16) return;
                const s = std.fmt.bufPrint(&ts[idx.*], "{s}: {s}", .{ k, v }) catch k;
                const bt = std.fmt.bufPrint(&bs[idx.*], "{s}", .{b}) catch "";
                ro[idx.*] = .{ .text_utf8 = s, .badge_utf8 = bt, .selected = false };
                idx.* += 1;
            }
        }.put;

        if (self.env_page == 1) {
            var value_buf: [128]u8 = undefined;
            appendRow(&row_i, rows_out, text_storage, badge_storage, "Fano build", @import("build_options").version, @tagName(@import("builtin").mode));
            appendRow(&row_i, rows_out, text_storage, badge_storage, "Terminal engine", "libghostty-vt 1.1.0", "pinned");
            const active_backend = if (as.pty) |pty| pty.api.backend.toString() else self.cfg.conpty_backend.toString();
            appendRow(&row_i, rows_out, text_storage, badge_storage, "ConPTY backend", active_backend, if (as.pty == null) "configured" else "observed");
            appendRow(&row_i, rows_out, text_storage, badge_storage, "Backend version", if (std.mem.eql(u8, active_backend, "preview")) "1.26.261109003" else "Windows inbox; exact version unavailable", "policy");
            appendRow(&row_i, rows_out, text_storage, badge_storage, "Renderer", if (self.renderer.gfx != null) "D3D11 active" else "unavailable", "observed");
            const dpi_text = std.fmt.bufPrint(&value_buf, "{d} DPI ({d:.2}x)", .{ self.dpi, @as(f64, @floatFromInt(self.dpi)) / 96.0 }) catch "unavailable";
            appendRow(&row_i, rows_out, text_storage, badge_storage, "Window scale", dpi_text, "observed");
            appendRow(&row_i, rows_out, text_storage, badge_storage, "Primary font", self.cfg.fontFamily(), "configured");
            appendRow(&row_i, rows_out, text_storage, badge_storage, "Fallback font", self.cfg.fontFallback() orelse "none", "configured");
            appendRow(&row_i, rows_out, text_storage, badge_storage, "Config source", if (self.has_explicit_cfg) "explicit path (hidden)" else "distributed/user or built-in", "path hidden");
            appendRow(&row_i, rows_out, text_storage, badge_storage, "Graphics build", if (@import("build_options").enable_graphics) "experimental candidate" else "ordinary: disabled", "compile policy");
            appendRow(&row_i, rows_out, text_storage, badge_storage, "Graphics runtime", if (self.cfg.graphics_enabled) "enabled by config" else "disabled", "effective setting");
            var scrollback_rows: usize = 0;
            as.mutex.lock();
            if (as.term != null) _ = c.ghostty_terminal_get(as.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &scrollback_rows);
            as.mutex.unlock();
            const scrollback_text = std.fmt.bufPrint(&value_buf, "{d} retained rows; cap {d} lines", .{ scrollback_rows, self.cfg.scrollback_lines }) catch "unavailable";
            appendRow(&row_i, rows_out, text_storage, badge_storage, "Scrollback", scrollback_text, "engine/accounting");
            if (as.pty) |pty| {
                const output = pty.out_queue.telemetry();
                const input = pty.in_queue.telemetry();
                const io_text = std.fmt.bufPrint(&value_buf, "out {d} B; in {d} B", .{ output.total_bytes, input.total_bytes }) catch "unavailable";
                appendRow(&row_i, rows_out, text_storage, badge_storage, "PTY traffic", io_text, "queue accounting");
            }
            appendRow(&row_i, rows_out, text_storage, badge_storage, "OSC 52 clipboard", "engine read/write callbacks disabled", "policy");
            appendRow(&row_i, rows_out, text_storage, badge_storage, "Compatibility", if (std.mem.eql(u8, active_backend, "inbox")) "Kitty/iTerm2 passthrough may be filtered" else "preview transport tested; not distributed", "warning");
            return .{ .visible = true, .title_utf8 = "Session Diagnostics", .subtitle_utf8 = "Observed, configured and inferred values are labeled", .footer_utf8 = "Tab: Environment  C: Copy private-path-free report  Esc: Close", .items = rows_out[0..row_i], .interactive_rows = false };
        }

        appendRow(&row_i, rows_out, text_storage, badge_storage, "Profile", as.profileName(), env_snap.confidence);
        appendRow(&row_i, rows_out, text_storage, badge_storage, "Environment", env_snap.kind.displayLabel(), env_snap.kind.shortBadge());
        appendRow(&row_i, rows_out, text_storage, badge_storage, "Shell", env_snap.shellName(), "");
        if (env_snap.distroName()) |dn| {
            appendRow(&row_i, rows_out, text_storage, badge_storage, "WSL Distro", dn, "Lxss");
        } else if (env_snap.msysFlavor()) |mf| {
            appendRow(&row_i, rows_out, text_storage, badge_storage, "MSYSTEM", mf, "MSYS2");
        }
        if (best_opt) |best| {
            appendRow(&row_i, rows_out, text_storage, badge_storage, "Tracked CWD", best.path, best.source);
            const win_tr = env_paths.toWindowsPath(best.path, src_ctx);
            appendRow(&row_i, rows_out, text_storage, badge_storage, "Windows Path", if (win_tr.ok) win_tr.path() else win_tr.note(), if (win_tr.ok) "exact" else "n/a");
            const wsl_tr = env_paths.toWslPath(best.path, .{ .kind = .wsl, .distro_name = env_snap.distroName() });
            appendRow(&row_i, rows_out, text_storage, badge_storage, "WSL Path", if (wsl_tr.ok) wsl_tr.path() else wsl_tr.note(), if (wsl_tr.ok) "posix" else "n/a");
            const msys_tr = env_paths.toMsysPosixPath(best.path, false);
            appendRow(&row_i, rows_out, text_storage, badge_storage, "MSYS/Git Path", if (msys_tr.ok) msys_tr.path() else msys_tr.note(), if (msys_tr.ok) "posix" else "n/a");
        } else {
            appendRow(&row_i, rows_out, text_storage, badge_storage, "Tracked CWD", "(not reported by shell OSC 7 / initial)", "none");
        }
        var grid_b: [48]u8 = undefined;
        const grid_s = std.fmt.bufPrint(&grid_b, "{d} cols x {d} rows | SID {d}", .{ as.cols, as.rows, as.id }) catch "";
        appendRow(&row_i, rows_out, text_storage, badge_storage, "Terminal Grid", grid_s, as.activity_state.toString());

        const title = std.fmt.bufPrint(title_buf, "Session Environment Inspector", .{}) catch "Environment Inspector";
        const sub = std.fmt.bufPrint(sub_buf, "Read-only session summary (no secret environment values exposed)", .{}) catch "";
        const ftr = std.fmt.bufPrint(footer_buf, "Tab: Build/resources  C: Copy private-path-free report  Esc: Close", .{}) catch "";
        return .{
            .visible = true,
            .title_utf8 = title,
            .subtitle_utf8 = sub,
            .footer_utf8 = ftr,
            .items = rows_out[0..row_i],
            .interactive_rows = false,
        };
    }

    fn launchChooserIndex(self: *App, idx: usize) void {
        self.ensureCatalogLoaded();
        if (idx >= self.discovered_catalog.count) return;
        const entry = self.discovered_catalog.entries[idx];
        const target = self.chooser_target;
        self.closeModalOverlay();

        const id_slice = entry.id();
        switch (target) {
            .new_tab => self.openNewTab(id_slice),
            .split_v => self.splitPane(.vertical, id_slice),
            .split_h => self.splitPane(.horizontal, id_slice),
            .new_window => {
                self.spawnNewWindowWithOptions(id_slice, null);
                var mbuf: [128]u8 = undefined;
                self.setStatusBanner(std.fmt.bufPrint(&mbuf, "Opened new window ({s})", .{id_slice}) catch "Opened new window");
            },
            .equivalent_dir => _ = self.openEquivalentDirectoryForProfileId(id_slice),
        }
    }

    fn openEquivalentDirectoryForProfileId(self: *App, target_id: []const u8) bool {
        self.ensureCatalogLoaded();
        const src_sess = self.tabs.activeSession() orelse return false;
        const src_env = src_sess.getEnvironmentSnapshot();

        var target_kind: env_classify.EnvironmentKind = .windows_native;
        var target_distro: ?[]const u8 = null;
        if (self.discovered_catalog.findById(target_id)) |de| {
            target_kind = de.kind;
            target_distro = de.distro();
        } else {
            const hint = env_classify.classifyProfileAndExecutable(target_id, "", "", &.{});
            target_kind = hint.kind;
            target_distro = hint.distroName();
        }

        var cwd_buf: [512]u8 = undefined;
        const best_opt = src_sess.getBestCwd(&cwd_buf);
        if (best_opt) |best| {
            const src_ctx: env_paths.TranslationContext = .{
                .kind = src_env.kind,
                .distro_name = src_env.distroName(),
                .msys_root = src_env.msysRoot(),
            };
            const tr = env_paths.translateForEnvironment(
                best.path,
                src_ctx,
                .{ .kind = target_kind, .distro_name = target_distro },
            );
            if (!tr.ok) {
                var err_msg: [192]u8 = undefined;
                self.setStatusBanner(std.fmt.bufPrint(&err_msg, "CWD map blocked: {s}", .{tr.note()}) catch tr.note());
                return false;
            }
            var spawn_cwd: []const u8 = tr.path();
            var win_tr: env_paths.TranslationResult = .{};
            if (target_kind != .wsl) {
                win_tr = env_paths.toWindowsPath(best.path, src_ctx);
                if (!win_tr.ok) {
                    var err_msg: [192]u8 = undefined;
                    self.setStatusBanner(std.fmt.bufPrint(&err_msg, "Windows CWD map blocked: {s}", .{win_tr.note()}) catch win_tr.note());
                    return false;
                }
                spawn_cwd = win_tr.path();
            }
            self.createAndAttachSession(target_id, spawn_cwd, .new_tab);
            var ok_msg: [192]u8 = undefined;
            self.setStatusBanner(std.fmt.bufPrint(&ok_msg, "{s} in {s}", .{ target_id, tr.path() }) catch "Opened equivalent directory");
            return true;
        }
        self.createAndAttachSession(target_id, null, .new_tab);
        self.setStatusBanner("Opened shell (no tracked source CWD)");
        return true;
    }

    fn copyActiveCwdOrSelection(self: *App, mode: enum { copy_raw_cwd, windows, wsl, posix }) void {
        const as = self.tabs.activeSession() orelse return;
        var cwd_buf: [512]u8 = undefined;
        const best = as.getBestCwd(&cwd_buf) orelse {
            self.setStatusBanner("No active working directory available");
            return;
        };
        if (mode == .copy_raw_cwd) {
            if (selection.copyUtf8ToClipboard(self.allocator, self.hwnd, best.path)) {
                var m: [192]u8 = undefined;
                self.setStatusBanner(std.fmt.bufPrint(&m, "Copied CWD: {s}", .{best.path}) catch "Copied CWD");
            }
            return;
        }

        const src_env = as.getEnvironmentSnapshot();
        const src_ctx: env_paths.TranslationContext = .{
            .kind = src_env.kind,
            .distro_name = src_env.distroName(),
            .msys_root = src_env.msysRoot(),
        };
        const target_ctx: env_paths.TranslationContext = switch (mode) {
            .windows => .{ .kind = .windows_native },
            .wsl => .{ .kind = .wsl, .distro_name = src_env.distroName() },
            .posix => .{ .kind = .msys2 },
            .copy_raw_cwd => unreachable,
        };
        const tr = env_desktop.copyPathTranslatedToClipboard(self.allocator, self.hwnd, best.path, src_ctx, target_ctx);
        if (tr.ok) {
            var m: [192]u8 = undefined;
            self.setStatusBanner(std.fmt.bufPrint(&m, "Copied translated path: {s}", .{tr.path()}) catch "Copied path");
        } else {
            self.setStatusBanner(tr.note());
        }
    }

    fn insertPickedFileIntoActiveSession(self: *App) void {
        if (self.tabs.activeSession() == null) return;
        const picked = env_desktop.promptUserForFileUtf8(self.allocator, self.hwnd) orelse return;
        defer self.allocator.free(picked);
        // Re-fetch active session AFTER GetOpenFileNameW modal return
        const as = self.tabs.activeSession() orelse return;
        const target_sid = as.id;
        const arr = [_][]const u8{picked};
        if (env_desktop.preparePathsPasteChecked(self.allocator, self.hwnd, as, &arr, self.cfg.desktop_path_quoting)) |ins| {
            defer self.allocator.free(ins);
            const live_sess = self.tabs.findSessionById(target_sid) orelse {
                self.setStatusBanner("Target session closed");
                return;
            };
            selection.pasteTextUtf8(live_sess, ins);
            schema.setSlice(&self.last_drop_summary_buf, &self.last_drop_summary_len, ins);
            var m: [192]u8 = undefined;
            self.setStatusBanner(std.fmt.bufPrint(&m, "Inserted path: {s}", .{ins}) catch "Inserted path");
        } else |err| {
            var m: [128]u8 = undefined;
            self.setStatusBanner(std.fmt.bufPrint(&m, "Path insert blocked: {s}", .{@errorName(err)}) catch "Path insert blocked");
        }
    }

    fn openActiveDirectoryInExplorer(self: *App) void {
        const as = self.tabs.activeSession() orelse return;
        const res = env_desktop.openSessionDirectoryInExplorer(self.allocator, self.hwnd, as);
        if (res.ok) {
            var m: [192]u8 = undefined;
            self.setStatusBanner(std.fmt.bufPrint(&m, "Explorer: {s}", .{res.resolvedPath()}) catch "Opened Explorer");
        } else {
            self.setStatusBanner(res.error_msg);
        }
    }

    fn openSelectedHyperlinkSafe(self: *App) void {
        const as = self.tabs.activeSession() orelse return;
        var uri_buf: [2048]u8 = undefined;
        const uri = as.getCellHyperlinkUtf8(as.render_cache.cursor_x, as.render_cache.cursor_y, &uri_buf) orelse {
            self.setStatusBanner("No OSC 8 hyperlink at cursor");
            return;
        };
        _ = self.openHyperlinkCandidate(uri, self.cfg.desktop_confirm_external_links);
    }

    fn openHyperlinkCandidate(self: *App, uri: []const u8, confirm: bool) bool {
        const chk = env_desktop.openHyperlinkSafe(self.allocator, self.hwnd, uri, confirm);
        if (chk.allowed) {
            var m: [192]u8 = undefined;
            self.setStatusBanner(std.fmt.bufPrint(&m, "Opened {s} link", .{chk.scheme}) catch "Opened link");
            return true;
        }
        var m: [192]u8 = undefined;
        self.setStatusBanner(std.fmt.bufPrint(&m, "Hyperlink blocked: {s}", .{chk.reason}) catch "Hyperlink blocked");
        return false;
    }

    pub fn onDropFiles(self: *App, hwnd: win32.HWND, hdrop: win32.HDROP) void {
        _ = hwnd;
        if (hdrop == null) return;
        defer win32.DragFinish(hdrop);

        if (!self.cfg.desktop_file_drop) {
            self.setStatusBanner("File drag-and-drop disabled by config");
            return;
        }

        var pt: win32.POINT = .{ .x = 0, .y = 0 };
        _ = win32.DragQueryPoint(hdrop, &pt);

        const at = self.tabs.activeTab() orelse return;
        const leaf = at.root.findLeafAtPoint(pt.x, pt.y, at.maximized_pane_id) orelse {
            self.setStatusBanner("Drop ignored: target a terminal pane");
            return;
        };
        const target_sess = self.tabs.findSessionById(leaf.session_id) orelse return;
        if (leaf.pane_id != at.active_pane_id) {
            const old_s = self.tabs.activeSession();
            at.active_pane_id = leaf.pane_id;
            self.switchFocusTransition(old_s, target_sess);
        }

        const total_files = win32.DragQueryFileW(hdrop, 0xFFFFFFFF, null, 0);
        if (total_files == 0) return;
        const capped_files: u32 = @min(total_files, 64);

        var path_list = std.ArrayList([]u8).empty;
        defer {
            for (path_list.items) |it| self.allocator.free(it);
            path_list.deinit(self.allocator);
        }
        var wpath: [512]u16 = undefined;
        var fi: u32 = 0;
        while (fi < capped_files) : (fi += 1) {
            const ch_len = win32.DragQueryFileW(hdrop, fi, &wpath, @intCast(wpath.len - 1));
            if (ch_len == 0 or ch_len >= wpath.len) continue;
            const u8p = std.unicode.utf16LeToUtf8Alloc(self.allocator, wpath[0..ch_len]) catch continue;
            path_list.append(self.allocator, u8p) catch {
                self.allocator.free(u8p);
                continue;
            };
        }
        if (path_list.items.len == 0) return;

        const target_sid = target_sess.id;
        if (env_desktop.preparePathsPasteChecked(self.allocator, self.hwnd, target_sess, path_list.items, self.cfg.desktop_path_quoting)) |ins| {
            defer self.allocator.free(ins);
            const live_sess = self.tabs.findSessionById(target_sid) orelse {
                self.setStatusBanner("Target session closed");
                return;
            };
            selection.pasteTextUtf8(live_sess, ins);
            schema.setSlice(&self.last_drop_summary_buf, &self.last_drop_summary_len, ins);
            var m: [192]u8 = undefined;
            self.setStatusBanner(std.fmt.bufPrint(&m, "Dropped {d} item(s) into {s}", .{ path_list.items.len, live_sess.profileName() }) catch "Dropped files");
        } else |err| {
            var m: [128]u8 = undefined;
            self.setStatusBanner(std.fmt.bufPrint(&m, "Drop failed: {s}", .{@errorName(err)}) catch "Drop failed");
        }
    }

    fn handleSimulatedDropScript(self: *App, semi_paths: []const u8, px: i32, py: i32) bool {
        if (!self.cfg.desktop_file_drop) {
            self.setStatusBanner("File drag-and-drop disabled by config");
            return false;
        }
        const at = self.tabs.activeTab() orelse return false;
        const target_sess: *Session = if (px >= 0 and py >= 0) blk: {
            const leaf = at.root.findLeafAtPoint(px, py, at.maximized_pane_id) orelse {
                self.setStatusBanner("Drop ignored: outside pane");
                return false;
            };
            const ts = self.tabs.findSessionById(leaf.session_id) orelse return false;
            if (leaf.pane_id != at.active_pane_id) {
                const old_s = self.tabs.activeSession();
                at.active_pane_id = leaf.pane_id;
                self.switchFocusTransition(old_s, ts);
            }
            break :blk ts;
        } else (self.tabs.activeSession() orelse return false);

        var plist = std.ArrayList([]const u8).empty;
        defer plist.deinit(self.allocator);
        var it = std.mem.tokenizeScalar(u8, semi_paths, ';');
        while (it.next()) |tok| {
            const t = std.mem.trim(u8, tok, " \t");
            if (t.len > 0) plist.append(self.allocator, t) catch {};
        }
        if (plist.items.len == 0) return false;

        const target_sid = target_sess.id;
        if (env_desktop.preparePathsPasteChecked(self.allocator, self.hwnd, target_sess, plist.items, self.cfg.desktop_path_quoting)) |ins| {
            defer self.allocator.free(ins);
            const live_sess = self.tabs.findSessionById(target_sid) orelse {
                self.setStatusBanner("Target session closed");
                return false;
            };
            selection.pasteTextUtf8(live_sess, ins);
            schema.setSlice(&self.last_drop_summary_buf, &self.last_drop_summary_len, ins);
            return true;
        } else |_| {
            self.setStatusBanner("Simulated drop blocked");
            return false;
        }
    }

    fn dumpInteropSnapshot(self: *App, path: []const u8) void {
        self.ensureCatalogLoaded();
        const f = std.Io.Dir.cwd().createFile(self.io, path, .{}) catch return;
        defer f.close(self.io);

        const as = self.tabs.activeSession();
        var cwd_buf: [512]u8 = undefined;
        var win_s: []const u8 = "";
        var wsl_s: []const u8 = "";
        var posix_s: []const u8 = "";
        var best_path: []const u8 = "";
        var best_src: []const u8 = "none";
        var best_kind: []const u8 = "unknown";
        var env_str: []const u8 = "unknown";
        var distro_str: []const u8 = "";
        var win_tr: env_paths.TranslationResult = .{};
        var wsl_tr: env_paths.TranslationResult = .{};
        var msys_tr: env_paths.TranslationResult = .{};

        if (as) |s| {
            const es = s.getEnvironmentSnapshot();
            env_str = es.kind.toString();
            distro_str = es.distroName() orelse "";
            if (s.getBestCwd(&cwd_buf)) |b| {
                best_path = b.path;
                best_src = b.source;
                best_kind = b.kind.toString();
                const sctx: env_paths.TranslationContext = .{ .kind = es.kind, .distro_name = es.distroName(), .msys_root = es.msysRoot() };
                win_tr = env_paths.toWindowsPath(b.path, sctx);
                wsl_tr = env_paths.toWslPath(b.path, .{ .kind = .wsl, .distro_name = es.distroName() });
                msys_tr = env_paths.toMsysPosixPath(b.path, false);
                if (win_tr.ok) win_s = win_tr.path();
                if (wsl_tr.ok) wsl_s = wsl_tr.path();
                if (msys_tr.ok) posix_s = msys_tr.path();
            }
        }

        const clip_opt = selection.readClipboardUtf8(self.allocator, self.hwnd);
        defer if (clip_opt) |cb| self.allocator.free(cb);
        var clip_clean: [256]u8 = undefined;
        var clip_len: usize = 0;
        if (clip_opt) |cb| {
            const capped = @min(cb.len, clip_clean.len);
            for (cb[0..capped]) |ch| {
                clip_clean[clip_len] = if (ch == '\r' or ch == '\n') ' ' else ch;
                clip_len += 1;
            }
        }

        const writeKv = struct {
            fn w(io: std.Io, file: std.Io.File, k: []const u8, v: []const u8) void {
                var b: [768]u8 = undefined;
                const s = std.fmt.bufPrint(&b, "{s}={s}\n", .{ k, v }) catch return;
                _ = file.writeStreamingAll(io, s) catch {};
            }
        }.w;

        var num_b: [32]u8 = undefined;
        writeKv(self.io, f, "CATALOG", std.fmt.bufPrint(&num_b, "{d}", .{self.discovered_catalog.count}) catch "0");
        writeKv(self.io, f, "WSL_DISTROS", std.fmt.bufPrint(&num_b, "{d}", .{self.discovered_catalog.wsl_distro_count}) catch "0");
        writeKv(self.io, f, "ENV_KIND", env_str);
        writeKv(self.io, f, "DISTRO", distro_str);
        writeKv(self.io, f, "CWD", best_path);
        writeKv(self.io, f, "CWD_KIND", best_kind);
        writeKv(self.io, f, "CWD_SRC", best_src);
        writeKv(self.io, f, "TR_WIN", win_s);
        writeKv(self.io, f, "TR_WSL", wsl_s);
        writeKv(self.io, f, "TR_POSIX", posix_s);
        writeKv(self.io, f, "LAST_DROP", self.last_drop_summary_buf[0..self.last_drop_summary_len]);
        writeKv(self.io, f, "CLIPBOARD", clip_clean[0..clip_len]);
        writeKv(self.io, f, "STATUS", self.last_action_status_buf[0..self.last_action_status_len]);
    }

    fn dumpModalSnapshot(self: *App, path: []const u8) void {
        const f = std.Io.Dir.cwd().createFile(self.io, path, .{}) catch return;
        defer f.close(self.io);

        if (self.tabs.activeSession()) |session| {
            session.mutex.lock();
            const bracketed = selection.bracketedPasteLocked(session);
            const mode = session.cfg.pasteModeForProfile(session.profileName());
            session.mutex.unlock();
            var state_buf: [128]u8 = undefined;
            const state = std.fmt.bufPrint(&state_buf, "PASTE_MODE={s} BRACKETED={} ALT={}\n", .{ mode.toString(), bracketed, session.isAlternateScreen() }) catch "";
            _ = f.writeStreamingAll(self.io, state) catch {};
        }

        var rows_buf: [16]renderer_mod.ModalItemDraw = undefined;
        var text_storage: [16][128]u8 = undefined;
        var badge_storage: [16][48]u8 = undefined;
        var title_buf: [96]u8 = undefined;
        var sub_buf: [160]u8 = undefined;
        var footer_buf: [128]u8 = undefined;
        const mo_opt = self.buildModalOverlayParams(&rows_buf, &text_storage, &badge_storage, &title_buf, &sub_buf, &footer_buf);

        var line_buf: [512]u8 = undefined;
        if (mo_opt) |mo| {
            const hdr = std.fmt.bufPrint(&line_buf, "OPEN=true KIND={s} ROWS={d} TITLE={s}\nSUB={s}\n", .{
                @tagName(self.modal_kind),
                mo.items.len,
                mo.title_utf8,
                mo.subtitle_utf8,
            }) catch return;
            _ = f.writeStreamingAll(self.io, hdr) catch {};
            const rects = self.renderer.modal_rects;
            const footer_line = std.fmt.bufPrint(&line_buf, "FOOTER={s}\nFOOTER_LINES={d} CONDENSED={any} VISIBLE_ROWS={d} ROW_FIRST={d} PANEL={d},{d},{d},{d}\n", .{ mo.footer_utf8, rects.footer_lines, rects.footer_condensed, rects.row_count, rects.row_first, rects.box.x, rects.box.y, rects.box.w, rects.box.h }) catch return;
            _ = f.writeStreamingAll(self.io, footer_line) catch {};
            const status = std.fmt.bufPrint(&line_buf, "STATUS={s}\n", .{self.last_action_status_buf[0..self.last_action_status_len]}) catch return;
            _ = f.writeStreamingAll(self.io, status) catch {};
            for (mo.items, 0..) |it, idx| {
                const rline = std.fmt.bufPrint(&line_buf, "ROW[{d}] SEL={any} {s} [{s}]\n", .{ idx, it.selected, it.text_utf8, it.badge_utf8 }) catch continue;
                _ = f.writeStreamingAll(self.io, rline) catch {};
            }
        } else {
            _ = f.writeStreamingAll(self.io, "OPEN=false KIND=none ROWS=0\n") catch {};
            const status = std.fmt.bufPrint(&line_buf, "STATUS={s}\n", .{self.last_action_status_buf[0..self.last_action_status_len]}) catch return;
            _ = f.writeStreamingAll(self.io, status) catch {};
        }
    }

    pub fn dumpLayoutSnapshotPublic(self: *App, path: []const u8) void {
        self.dumpLayoutSnapshot(path);
    }

    fn dumpLayoutSnapshot(self: *App, path: []const u8) void {
        const f = std.Io.Dir.cwd().createFile(self.io, path, .{}) catch return;
        defer f.close(self.io);

        var line_buf: [512]u8 = undefined;
        var wr: win32.RECT = std.mem.zeroes(win32.RECT);
        if (self.hwnd != null) _ = win32.GetWindowRect(self.hwnd, &wr);
        const hdr = std.fmt.bufPrint(&line_buf, "TABS={d} SESSIONS={d} ACTIVE_TAB_ID={d} FULLSCREEN={any} FOCUS_MODE={any} DECORATIONS={s} TITLEBAR_VISIBLE={any} TAB_PLACEMENT={s} EFFECTIVE_TAB_PLACEMENT={s} TAB_STRIP_VISIBLE={any} WIN_W={d} WIN_H={d} SEL_SID={d} SEL_PANE={d} IME_PREEDIT={d}\n", .{
            self.tabs.tabs.items.len,
            self.tabs.sessions.items.len,
            self.tabs.active_tab_id,
            self.is_fullscreen,
            self.cfg.focus_mode,
            self.cfg.decorations.toString(),
            self.cfg.showTitleBar(),
            self.cfg.tab_placement.toString(),
            self.cfg.effectiveTabPlacement().toString(),
            self.last_tab_strip_rect != null,
            wr.right - wr.left,
            wr.bottom - wr.top,
            self.sel_session_id,
            self.sel_pane_id,
            self.ime_comp_len,
        }) catch return;
        _ = f.writeStreamingAll(self.io, hdr) catch {};

        var now_qpc: i64 = 0;
        _ = win32.QueryPerformanceCounter(&now_qpc);
        var leaves = std.ArrayList(*layout.Leaf).empty;
        defer leaves.deinit(self.allocator);

        for (self.tabs.tabs.items, 0..) |t, ti| {
            var tbuf: [128]u8 = undefined;
            const title = self.tabs.tabDisplayTitle(&t, &tbuf);
            const act = self.tabs.tabActivityState(&t, &self.cfg, now_qpc, self.metrics.qpc_hz);
            const tline = std.fmt.bufPrint(&line_buf, "TAB[{d}] id={d} panes={d} active_pane={d} max_pane={any} activity={s} rect={d},{d},{d},{d} title={s}\n", .{
                ti,
                t.id,
                t.paneCount(),
                t.active_pane_id,
                t.maximized_pane_id,
                act.toString(),
                t.tab_rect.x,
                t.tab_rect.y,
                t.tab_rect.w,
                t.tab_rect.h,
                title,
            }) catch continue;
            _ = f.writeStreamingAll(self.io, tline) catch {};

            leaves.clearRetainingCapacity();
            t.root.collectLeaves(self.allocator, &leaves) catch {};
            for (leaves.items, 0..) |l, pi| {
                const s_opt = self.tabs.findSessionById(l.session_id);
                const prof = if (s_opt) |s| s.profileName() else "?";
                const cols = if (s_opt) |s| s.cols else 0;
                const rows = if (s_opt) |s| s.rows else 0;
                const unread = if (s_opt) |s| s.has_unread else false;
                const exited = if (s_opt) |s| s.child_exited else false;
                const failed = if (s_opt) |s| s.init_failed else false;
                const mods_down: c.GhosttyMods = if (s_opt) |s| blk: {
                    s.mutex.lock();
                    defer s.mutex.unlock();
                    break :blk s.active_down_mods;
                } else 0;
                const pline = std.fmt.bufPrint(&line_buf, "  PANE[{d}] id={d} sid={d} prof={s} grid={d}x{d} rect={d},{d},{d},{d} unread={any} exited={any} failed={any} mods=0x{x}\n", .{
                    pi,
                    l.pane_id,
                    l.session_id,
                    prof,
                    cols,
                    rows,
                    l.rect.x,
                    l.rect.y,
                    l.rect.w,
                    l.rect.h,
                    unread,
                    exited,
                    failed,
                    mods_down,
                }) catch continue;
                _ = f.writeStreamingAll(self.io, pline) catch {};
            }
        }
    }

    fn sendUiScriptRequest(self: *App, kind: ScriptReqKind, arg: []const u8, dx: i32, dy: i32, index: usize) void {
        self.script_mutex.lock();
        defer self.script_mutex.unlock();
        while (self.script_req.active and !self.exit_requested.load(.acquire)) {
            self.script_cond.timedWait(&self.script_mutex, 200);
        }
        if (self.exit_requested.load(.acquire)) return;
        self.script_req.kind = kind;
        schema.setSlice(&self.script_req.arg_buf, &self.script_req.arg_len, arg);
        self.script_req.dx = dx;
        self.script_req.dy = dy;
        self.script_req.index = index;
        self.script_req.active = true;
        if (self.hwnd != null) {
            _ = win32.PostMessageW(self.hwnd, win32.WM_USER_VT_WAKE, 0, 0);
        }
        while (self.script_req.active and !self.exit_requested.load(.acquire)) {
            self.script_cond.timedWait(&self.script_mutex, 500);
        }
    }

    fn abortTestScript(self: *App) void {
        self.script_failed.store(true, .release);
        self.exit_requested.store(true, .release);
        if (self.hwnd != null) _ = win32.PostMessageW(self.hwnd, win32.WM_CLOSE, 0, 0);
    }

    fn tabHasViewportText(self: *App, tab_index: usize, needle: []const u8) bool {
        if (tab_index >= self.tabs.tabs.items.len) return false;
        const tab = &self.tabs.tabs.items[tab_index];
        for (self.tabs.sessions.items) |s| {
            if (tab.root.findLeafBySession(s.id) != null and s.containsViewportText(needle)) return true;
        }
        return false;
    }

    fn testScriptWorker(self: *App, script_path: []const u8) void {
        const script_bytes = std.Io.Dir.cwd().readFileAlloc(self.io, script_path, self.allocator, .limited(256 * 1024)) catch return;
        defer self.allocator.free(script_bytes);

        const body = if (std.mem.startsWith(u8, script_bytes, "\xEF\xBB\xBF")) script_bytes[3..] else script_bytes;
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |raw_line| {
            if (self.exit_requested.load(.acquire)) break;
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;

            const sess_opt = self.tabs.activeSession();

            if (std.mem.startsWith(u8, line, "wait_ms ")) {
                const ms = std.fmt.parseInt(u32, std.mem.trim(u8, line["wait_ms ".len..], " "), 10) catch 100;
                win32.Sleep(ms);
            } else if (std.mem.startsWith(u8, line, "assert_no_file ")) {
                const path = line["assert_no_file ".len..];
                if (std.Io.Dir.cwd().access(self.io, path, .{})) |_| {
                    self.abortTestScript();
                    break;
                } else |err| if (err != error.FileNotFound) {
                    self.abortTestScript();
                    break;
                }
            } else if (std.mem.startsWith(u8, line, "wait_file ")) {
                const path = line["wait_file ".len..];
                var found = false;
                for (0..1000) |_| {
                    if (self.exit_requested.load(.acquire)) break;
                    if (std.Io.Dir.cwd().access(self.io, path, .{})) |_| {
                        found = true;
                        break;
                    } else |_| {}
                    win32.Sleep(10);
                }
                if (!found) {
                    self.abortTestScript();
                    break;
                }
            } else if (std.mem.startsWith(u8, line, "wait_text_strict ")) {
                const rest = line["wait_text_strict ".len..];
                if (std.mem.lastIndexOfScalar(u8, rest, ' ')) |sp| {
                    const needle = rest[0..sp];
                    const to_ms = std.fmt.parseInt(u32, std.mem.trim(u8, rest[sp + 1 ..], " "), 10) catch 3000;
                    var waited: u32 = 0;
                    var found = false;
                    while (waited < to_ms and !self.exit_requested.load(.acquire)) {
                        if (self.checkTextViewportOnUi(null, needle)) {
                            found = true;
                            break;
                        }
                        win32.Sleep(25);
                        waited += 25;
                    }
                    if (!found) {
                        self.abortTestScript();
                        break;
                    }
                } else {
                    self.abortTestScript();
                    break;
                }
            } else if (std.mem.startsWith(u8, line, "wait_tab_text_strict ")) {
                const rest_all = std.mem.trim(u8, line["wait_tab_text_strict ".len..], " ");
                const sp1 = std.mem.indexOfScalar(u8, rest_all, ' ');
                const sp2 = if (sp1) |s1| std.mem.lastIndexOfScalar(u8, rest_all[s1 + 1 ..], ' ') else null;
                if (sp1 != null and sp2 != null) {
                    const tab_idx = std.fmt.parseInt(usize, rest_all[0..sp1.?], 10) catch 9999;
                    const rem = rest_all[sp1.? + 1 ..];
                    const needle = std.mem.trim(u8, rem[0..sp2.?], " ");
                    const to_ms = std.fmt.parseInt(u32, std.mem.trim(u8, rem[sp2.? + 1 ..], " "), 10) catch 3000;
                    var waited: u32 = 0;
                    var found = false;
                    while (needle.len > 0 and waited < to_ms and !self.exit_requested.load(.acquire)) {
                        if (self.checkTextViewportOnUi(tab_idx, needle)) {
                            found = true;
                            break;
                        }
                        win32.Sleep(25);
                        waited += 25;
                    }
                    if (!found) {
                        self.abortTestScript();
                        break;
                    }
                } else {
                    self.abortTestScript();
                    break;
                }
            } else if (std.mem.startsWith(u8, line, "wait_text ")) {
                const rest = line["wait_text ".len..];
                if (std.mem.lastIndexOfScalar(u8, rest, ' ')) |sp| {
                    const needle = rest[0..sp];
                    const to_ms = std.fmt.parseInt(u32, std.mem.trim(u8, rest[sp + 1 ..], " "), 10) catch 3000;
                    var waited: u32 = 0;
                    while (waited < to_ms and !self.exit_requested.load(.acquire)) {
                        if (self.checkTextViewportOnUi(null, needle)) break;
                        win32.Sleep(25);
                        waited += 25;
                    }
                }
            } else if (std.mem.startsWith(u8, line, "type ")) {
                const txt = line["type ".len..];
                if (sess_opt) |s| {
                    if (s.pty) |p| _ = p.writeInput(txt);
                }
            } else if (std.mem.eql(u8, line, "enter")) {
                if (sess_opt) |s| {
                    keyboard.encodeAndSendWin32Key(s, true, win32.VK_RETURN, 0x1C, false, false, 0, &.{0x0D});
                    keyboard.encodeAndSendWin32Key(s, false, win32.VK_RETURN, 0x1C, false, false, 0, &.{});
                }
            } else if (std.mem.eql(u8, line, "ctrl_enter")) {
                if (sess_opt) |s| {
                    keyboard.encodeAndSendWin32Key(s, true, win32.VK_RETURN, 0x1C, false, false, c.GHOSTTY_MODS_CTRL, &.{});
                    keyboard.encodeAndSendWin32Key(s, false, win32.VK_RETURN, 0x1C, false, false, c.GHOSTTY_MODS_CTRL, &.{});
                }
            } else if (std.mem.eql(u8, line, "shift_enter")) {
                if (sess_opt) |s| {
                    keyboard.encodeAndSendWin32Key(s, true, win32.VK_RETURN, 0x1C, false, false, c.GHOSTTY_MODS_SHIFT, &.{0x0D});
                    keyboard.encodeAndSendWin32Key(s, false, win32.VK_RETURN, 0x1C, false, false, c.GHOSTTY_MODS_SHIFT, &.{});
                }
            } else if (std.mem.eql(u8, line, "ctrl_c")) {
                if (sess_opt) |s| {
                    keyboard.encodeAndSendWin32Key(s, true, 'C', 0x2E, false, false, c.GHOSTTY_MODS_CTRL, &.{0x03});
                    keyboard.encodeAndSendWin32Key(s, false, 'C', 0x2E, false, false, c.GHOSTTY_MODS_CTRL, &.{});
                }
            } else if (std.mem.eql(u8, line, "ctrl_break")) {
                if (sess_opt) |s| {
                    keyboard.encodeAndSendWin32Key(s, true, win32.VK_CANCEL, 0x46, true, false, c.GHOSTTY_MODS_CTRL, &.{});
                    keyboard.encodeAndSendWin32Key(s, false, win32.VK_CANCEL, 0x46, true, false, c.GHOSTTY_MODS_CTRL, &.{});
                }
            } else if (std.mem.eql(u8, line, "esc")) {
                if (sess_opt) |s| {
                    keyboard.encodeAndSendWin32Key(s, true, win32.VK_ESCAPE, 0x01, false, false, 0, &.{0x1B});
                    keyboard.encodeAndSendWin32Key(s, false, win32.VK_ESCAPE, 0x01, false, false, 0, &.{});
                }
            } else if (std.mem.eql(u8, line, "tab")) {
                if (sess_opt) |s| {
                    keyboard.encodeAndSendWin32Key(s, true, win32.VK_TAB, 0x0F, false, false, 0, &.{0x09});
                    keyboard.encodeAndSendWin32Key(s, false, win32.VK_TAB, 0x0F, false, false, 0, &.{});
                }
            } else if (std.mem.eql(u8, line, "backspace")) {
                if (sess_opt) |s| {
                    keyboard.encodeAndSendWin32Key(s, true, win32.VK_BACK, 0x0E, false, false, 0, &.{0x08});
                    keyboard.encodeAndSendWin32Key(s, false, win32.VK_BACK, 0x0E, false, false, 0, &.{});
                }
            } else if (std.mem.eql(u8, line, "backspace_down")) {
                if (sess_opt) |s| keyboard.encodeAndSendWin32Key(s, true, win32.VK_BACK, 0x0E, false, false, 0, &.{0x08});
            } else if (std.mem.eql(u8, line, "backspace_repeat")) {
                if (sess_opt) |s| keyboard.encodeAndSendWin32Key(s, true, win32.VK_BACK, 0x0E, false, true, 0, &.{0x08});
            } else if (std.mem.eql(u8, line, "backspace_up")) {
                if (sess_opt) |s| keyboard.encodeAndSendWin32Key(s, false, win32.VK_BACK, 0x0E, false, false, 0, &.{});
            } else if (std.mem.eql(u8, line, "up")) {
                if (sess_opt) |s| {
                    keyboard.encodeAndSendWin32Key(s, true, win32.VK_UP, 0x48, true, false, 0, &.{});
                    keyboard.encodeAndSendWin32Key(s, false, win32.VK_UP, 0x48, true, false, 0, &.{});
                }
            } else if (std.mem.eql(u8, line, "down")) {
                if (sess_opt) |s| {
                    keyboard.encodeAndSendWin32Key(s, true, win32.VK_DOWN, 0x50, true, false, 0, &.{});
                    keyboard.encodeAndSendWin32Key(s, false, win32.VK_DOWN, 0x50, true, false, 0, &.{});
                }
            } else if (std.mem.startsWith(u8, line, "key_vk ")) {
                if (sess_opt) |s| {
                    var it = std.mem.tokenizeScalar(u8, line["key_vk ".len..], ' ');
                    const vk = std.fmt.parseInt(u16, it.next() orelse "0", 16) catch 0;
                    const scan = std.fmt.parseInt(u16, it.next() orelse "0", 16) catch 0;
                    const ext = (std.fmt.parseInt(u8, it.next() orelse "0", 10) catch 0) != 0;
                    const rep = (std.fmt.parseInt(u8, it.next() orelse "0", 10) catch 0) != 0;
                    const down = (std.fmt.parseInt(u8, it.next() orelse "1", 10) catch 1) != 0;
                    const mods_v = std.fmt.parseInt(c.GhosttyMods, it.next() orelse "0", 16) catch 0;
                    const u16_v = std.fmt.parseInt(u16, it.next() orelse "0", 16) catch 0;
                    if (u16_v != 0) {
                        keyboard.encodeAndSendWin32Key(s, down, vk, scan, ext, rep, mods_v, &.{u16_v});
                    } else {
                        keyboard.encodeAndSendWin32Key(s, down, vk, scan, ext, rep, mods_v, &.{});
                    }
                }
            } else if (std.mem.startsWith(u8, line, "wm_char_u16 ")) {
                const cp = std.fmt.parseInt(u16, std.mem.trim(u8, line["wm_char_u16 ".len..], " "), 16) catch 0;
                if (cp > 0 and self.hwnd != null) {
                    _ = win32.PostMessageW(self.hwnd, win32.WM_CHAR, cp, 0);
                }
            } else if (std.mem.startsWith(u8, line, "paste_bytes ")) {
                if (sess_opt) |s| {
                    const sz = std.fmt.parseInt(usize, std.mem.trim(u8, line["paste_bytes ".len..], " "), 10) catch 0;
                    if (sz > 0 and sz <= 1024 * 1024) {
                        if (self.allocator.alloc(u8, sz)) |buf| {
                            defer self.allocator.free(buf);
                            @memset(buf, 'A');
                            buf[sz - 1] = 'Z';
                            selection.pasteTextUtf8(s, buf);
                        } else |_| {}
                    }
                }
            } else if (std.mem.startsWith(u8, line, "focus ")) {
                const gained = std.mem.eql(u8, std.mem.trim(u8, line["focus ".len..], " "), "1");
                if (self.hwnd != null) {
                    _ = win32.PostMessageW(self.hwnd, 0x0006, if (gained) 1 else 0, 0);
                }
            } else if (std.mem.startsWith(u8, line, "dblclick ")) {
                if (sess_opt) |s| {
                    var it = std.mem.tokenizeScalar(u8, line["dblclick ".len..], ' ');
                    const col = std.fmt.parseInt(u16, it.next() orelse "0", 10) catch 0;
                    const row = std.fmt.parseInt(u16, it.next() orelse "0", 10) catch 0;
                    self.sel_mode = .word;
                    self.sel_session_id = s.id;
                    self.sel_anchor = selection.selectWordAt(s, col, row);
                    self.needs_render = true;
                }
            } else if (std.mem.startsWith(u8, line, "tplclick ")) {
                if (sess_opt) |s| {
                    var it = std.mem.tokenizeScalar(u8, line["tplclick ".len..], ' ');
                    const col = std.fmt.parseInt(u16, it.next() orelse "0", 10) catch 0;
                    const row = std.fmt.parseInt(u16, it.next() orelse "0", 10) catch 0;
                    self.sel_mode = .line;
                    self.sel_session_id = s.id;
                    self.sel_anchor = selection.selectLineAt(s, col, row);
                    self.needs_render = true;
                }
            } else if (std.mem.startsWith(u8, line, "drag_extend ")) {
                var it = std.mem.tokenizeScalar(u8, line["drag_extend ".len..], ' ');
                const col = std.fmt.parseInt(u16, it.next() orelse "0", 10) catch 0;
                const row = std.fmt.parseInt(u16, it.next() orelse "0", 10) catch 0;
                self.applyActiveDragSelection(col, row);
            } else if (std.mem.startsWith(u8, line, "drag ")) {
                if (sess_opt) |s| {
                    var it = std.mem.tokenizeScalar(u8, line["drag ".len..], ' ');
                    const c0 = std.fmt.parseInt(u16, it.next() orelse "0", 10) catch 0;
                    const r0 = std.fmt.parseInt(u16, it.next() orelse "0", 10) catch 0;
                    const c1 = std.fmt.parseInt(u16, it.next() orelse "0", 10) catch 0;
                    const r1 = std.fmt.parseInt(u16, it.next() orelse "0", 10) catch 0;
                    self.sel_mode = .char;
                    self.sel_session_id = s.id;
                    self.sel_anchor = selection.getAnchorAtViewport(s, c0, r0);
                    self.applyActiveDragSelection(c1, r1);
                }
            } else if (std.mem.eql(u8, line, "device_loss")) {
                self.pending_device_loss.store(true, .release);
                if (self.hwnd != null) _ = win32.PostMessageW(self.hwnd, win32.WM_USER_VT_WAKE, 0, 0);
            } else if (std.mem.startsWith(u8, line, "test_recovery ")) {
                if (comptime @import("graphics/store.zig").available) {
                    const stage = std.fmt.parseInt(usize, line["test_recovery ".len..], 10) catch return self.abortTestScript();
                    if (stage > 10) return self.abortTestScript();
                    self.sendUiScriptRequest(.test_recovery, "", 0, 0, stage);
                } else return self.abortTestScript();
            } else if (std.mem.startsWith(u8, line, "exec_action ")) {
                const aname = std.mem.trim(u8, line["exec_action ".len..], " ");
                self.sendUiScriptRequest(.exec_action, aname, 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "new_tab_profile ")) {
                const pname = std.mem.trim(u8, line["new_tab_profile ".len..], " ");
                self.sendUiScriptRequest(.new_tab_profile, pname, 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "split_h_profile ")) {
                const pname = std.mem.trim(u8, line["split_h_profile ".len..], " ");
                self.sendUiScriptRequest(.split_h_profile, pname, 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "split_v_profile ")) {
                const pname = std.mem.trim(u8, line["split_v_profile ".len..], " ");
                self.sendUiScriptRequest(.split_v_profile, pname, 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "rename_tab ")) {
                const tname = std.mem.trim(u8, line["rename_tab ".len..], " ");
                self.sendUiScriptRequest(.rename_tab, tname, 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "rename_session ")) {
                const sname = std.mem.trim(u8, line["rename_session ".len..], " ");
                self.sendUiScriptRequest(.rename_session, sname, 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "collect_protocol ")) {
                self.sendUiScriptRequest(.protocol_collection, std.mem.trim(u8, line["collect_protocol ".len..], " "), 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "snapshot_resources ")) {
                self.sendUiScriptRequest(.snapshot_resources, std.mem.trim(u8, line["snapshot_resources ".len..], " "), 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "snapshot_layout ")) {
                const p = std.mem.trim(u8, line["snapshot_layout ".len..], " ");
                self.sendUiScriptRequest(.snapshot_layout, p, 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "drag_splitter ")) {
                var it = std.mem.tokenizeScalar(u8, line["drag_splitter ".len..], ' ');
                const idx = std.fmt.parseInt(usize, it.next() orelse "0", 10) catch 0;
                const dx = std.fmt.parseInt(i32, it.next() orelse "0", 10) catch 0;
                const dy = std.fmt.parseInt(i32, it.next() orelse "0", 10) catch 0;
                self.sendUiScriptRequest(.drag_splitter, "", dx, dy, idx);
            } else if (std.mem.startsWith(u8, line, "click_tab ")) {
                const idx = std.fmt.parseInt(usize, std.mem.trim(u8, line["click_tab ".len..], " "), 10) catch 0;
                self.sendUiScriptRequest(.click_tab, "", 0, 0, idx);
            } else if (std.mem.startsWith(u8, line, "click_pane ")) {
                const idx = std.fmt.parseInt(usize, std.mem.trim(u8, line["click_pane ".len..], " "), 10) catch 0;
                self.sendUiScriptRequest(.click_pane, "", 0, 0, idx);
            } else if (std.mem.startsWith(u8, line, "send_hotkey ")) {
                var it = std.mem.tokenizeScalar(u8, line["send_hotkey ".len..], ' ');
                const vk_val = std.fmt.parseInt(u16, it.next() orelse "0", 16) catch 0;
                const mods_val = std.fmt.parseInt(u32, it.next() orelse "0", 16) catch 0;
                self.sendUiScriptRequest(.send_hotkey, "", @bitCast(mods_val), 0, vk_val);
            } else if (std.mem.eql(u8, line, "search_open")) {
                self.sendUiScriptRequest(.search_open, "", 0, 0, 0);
            } else if (std.mem.eql(u8, line, "search_clear")) {
                self.sendUiScriptRequest(.search_clear, "", 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "search_type ")) {
                self.sendUiScriptRequest(.search_type, line["search_type ".len..], 0, 0, 0);
            } else if (std.mem.eql(u8, line, "search_next")) {
                self.sendUiScriptRequest(.search_next, "", 0, 0, 0);
            } else if (std.mem.eql(u8, line, "search_prev")) {
                self.sendUiScriptRequest(.search_prev, "", 0, 0, 0);
            } else if (std.mem.eql(u8, line, "search_close")) {
                self.sendUiScriptRequest(.search_close, "", 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "snapshot_search ")) {
                const sp = std.mem.trim(u8, line["snapshot_search ".len..], " ");
                self.sendUiScriptRequest(.snapshot_search, sp, 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "open_profile_chooser ")) {
                const m = std.mem.trim(u8, line["open_profile_chooser ".len..], " ");
                self.sendUiScriptRequest(.open_profile_chooser, m, 0, 0, 0);
            } else if (std.mem.eql(u8, line, "inspect_env")) {
                self.sendUiScriptRequest(.inspect_env, "", 0, 0, 0);
            } else if (std.mem.eql(u8, line, "modal_close")) {
                self.sendUiScriptRequest(.modal_close, "", 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "modal_select ")) {
                const idx = std.fmt.parseInt(usize, std.mem.trim(u8, line["modal_select ".len..], " "), 10) catch 0;
                self.sendUiScriptRequest(.modal_select, "", 0, 0, idx);
            } else if (std.mem.startsWith(u8, line, "switch_profile_cwd ")) {
                const pid = std.mem.trim(u8, line["switch_profile_cwd ".len..], " ");
                self.sendUiScriptRequest(.switch_profile_cwd, pid, 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "simulate_drop ")) {
                const paths_str = line["simulate_drop ".len..];
                self.sendUiScriptRequest(.simulate_drop, paths_str, -1, -1, 0);
            } else if (std.mem.startsWith(u8, line, "simulate_drop_xy ")) {
                var it = std.mem.tokenizeScalar(u8, line["simulate_drop_xy ".len..], ' ');
                const px = std.fmt.parseInt(i32, it.next() orelse "-1", 10) catch -1;
                const py = std.fmt.parseInt(i32, it.next() orelse "-1", 10) catch -1;
                const rest_s = std.mem.trim(u8, it.rest(), " ");
                self.sendUiScriptRequest(.simulate_drop, rest_s, px, py, 0);
            } else if (std.mem.eql(u8, line, "copy_dir")) {
                self.sendUiScriptRequest(.copy_dir, "", 0, 0, 0);
            } else if (std.mem.eql(u8, line, "copy_path_wsl")) {
                self.sendUiScriptRequest(.copy_path_wsl, "", 0, 0, 0);
            } else if (std.mem.eql(u8, line, "copy_path_windows")) {
                self.sendUiScriptRequest(.copy_path_windows, "", 0, 0, 0);
            } else if (std.mem.eql(u8, line, "copy_path_posix")) {
                self.sendUiScriptRequest(.copy_path_posix, "", 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "open_hyperlink ")) {
                const u = std.mem.trim(u8, line["open_hyperlink ".len..], " ");
                self.sendUiScriptRequest(.open_hyperlink, u, 0, 0, 0);
            } else if (std.mem.eql(u8, line, "open_explorer_check")) {
                self.sendUiScriptRequest(.open_explorer_check, "", 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "snapshot_interop ")) {
                const ip = std.mem.trim(u8, line["snapshot_interop ".len..], " ");
                self.sendUiScriptRequest(.snapshot_interop, ip, 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "capture_frame ")) {
                const path = std.mem.trim(u8, line["capture_frame ".len..], " ");
                self.sendUiScriptRequest(.capture_frame, path, 0, 0, 0);
            } else if (std.mem.eql(u8, line, "test_image_texture_failure")) {
                self.sendUiScriptRequest(.test_image_rollback, "", 0, 0, 1);
            } else if (std.mem.eql(u8, line, "test_image_view_failure")) {
                self.sendUiScriptRequest(.test_image_rollback, "", 0, 0, 2);
            } else if (std.mem.eql(u8, line, "test_replacement_texture_failure")) {
                self.sendUiScriptRequest(.test_image_rollback, "", 0, 0, 3);
            } else if (std.mem.eql(u8, line, "test_replacement_view_failure")) {
                self.sendUiScriptRequest(.test_image_rollback, "", 0, 0, 4);
            } else if (std.mem.eql(u8, line, "test_restoration_texture_failure")) {
                self.sendUiScriptRequest(.test_image_rollback, "", 0, 0, 5);
            } else if (std.mem.eql(u8, line, "test_restoration_view_failure")) {
                self.sendUiScriptRequest(.test_image_rollback, "", 0, 0, 6);
            } else if (std.mem.startsWith(u8, line, "test_kitty_batch ")) {
                const stage = std.fmt.parseInt(usize, line["test_kitty_batch ".len..], 10) catch return self.abortTestScript();
                if (stage > 3) return self.abortTestScript();
                self.sendUiScriptRequest(.test_kitty_batch, "", 0, 0, stage);
            } else if (std.mem.eql(u8, line, "test_kitty_release") or std.mem.eql(u8, line, "test_kitty_release_minimized")) {
                self.sendUiScriptRequest(.test_kitty_release, "", 0, 0, @intFromBool(std.mem.endsWith(u8, line, "minimized")));
            } else if (std.mem.eql(u8, line, "test_kitty_flood_start") or std.mem.eql(u8, line, "test_kitty_flood_full")) {
                self.sendUiScriptRequest(.test_kitty_flood, "", 0, 0, @intFromBool(std.mem.endsWith(u8, line, "full")));
            } else if (std.mem.startsWith(u8, line, "snapshot_modal ")) {
                const mp = std.mem.trim(u8, line["snapshot_modal ".len..], " ");
                self.sendUiScriptRequest(.snapshot_modal, mp, 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "snapshot_capture ")) {
                self.sendUiScriptRequest(.snapshot_capture, line["snapshot_capture ".len..], 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "paste_file ")) {
                self.sendUiScriptRequest(.paste_file, line["paste_file ".len..], 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "type_ui ")) {
                self.sendUiScriptRequest(.ui_text, line["type_ui ".len..], 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "workspace_manager_at ")) {
                self.sendUiScriptRequest(.workspace_manager_at, line["workspace_manager_at ".len..], 0, 0, 0);
            } else if (std.mem.startsWith(u8, line, "paste ")) {
                if (sess_opt) |s| selection.pasteTextUtf8(s, line["paste ".len..]);
            } else if (std.mem.eql(u8, line, "paste_clipboard")) {
                if (sess_opt) |s| self.pasteFromClipboardChecked(s.id);
            } else if (std.mem.eql(u8, line, "scroll_bottom")) {
                if (sess_opt) |s| s.scrollViewportBottom();
            } else if (std.mem.startsWith(u8, line, "key_u16 ")) {
                const cp = std.fmt.parseInt(u16, std.mem.trim(u8, line["key_u16 ".len..], " "), 16) catch 0;
                if (cp > 0 and sess_opt != null) keyboard.encodeAndSendWin32Key(sess_opt.?, true, 0, 0, false, false, 0, &.{cp});
            } else if (std.mem.startsWith(u8, line, "select ")) {
                if (sess_opt) |s| {
                    var it = std.mem.tokenizeScalar(u8, line["select ".len..], ' ');
                    const c0 = std.fmt.parseInt(u16, it.next() orelse "0", 10) catch 0;
                    const r0 = std.fmt.parseInt(u16, it.next() orelse "0", 10) catch 0;
                    const c1 = std.fmt.parseInt(u16, it.next() orelse "0", 10) catch 0;
                    const r1 = std.fmt.parseInt(u16, it.next() orelse "0", 10) catch 0;
                    selection.setSelectionSpan(s, c0, r0, c1, r1);
                    s.postCoalescedVtWake();
                }
            } else if (std.mem.eql(u8, line, "copy")) {
                if (sess_opt) |s| _ = selection.copySelectionToClipboard(s, self.hwnd);
            } else if (std.mem.startsWith(u8, line, "scroll ")) {
                const d = std.fmt.parseInt(isize, std.mem.trim(u8, line["scroll ".len..], " "), 10) catch -5;
                if (sess_opt) |s| s.scrollViewportLines(d);
            } else if (std.mem.startsWith(u8, line, "resize ")) {
                var it = std.mem.tokenizeScalar(u8, line["resize ".len..], ' ');
                const w = std.fmt.parseInt(i32, it.next() orelse "900", 10) catch 900;
                const h = std.fmt.parseInt(i32, it.next() orelse "600", 10) catch 600;
                if (self.hwnd != null) {
                    _ = win32.SetWindowPos(self.hwnd, null, 0, 0, w, h, win32.SWP_NOMOVE | win32.SWP_NOZORDER | win32.SWP_NOACTIVATE);
                }
            } else if (std.mem.eql(u8, line, "sweep_mouse")) {
                if (self.hwnd != null) {
                    const h = self.hwnd;
                    const cx_mid: i32 = @intCast(@max(20, self.client_w / 2));
                    const cy_mid: i32 = @intCast(@max(40, self.client_h / 2));
                    var step: i32 = 0;
                    while (step < 8) : (step += 1) {
                        const lp: win32.LPARAM = @bitCast(@as(isize, ((cy_mid + step * 8) << 16) | (cx_mid + step * 14)));
                        _ = win32.PostMessageW(h, win32.WM_MOUSEMOVE, 0, lp);
                        win32.Sleep(8);
                    }
                    var wr: win32.RECT = undefined;
                    if (win32.GetWindowRect(h, &wr) != 0) {
                        const nc_y = wr.top + 12;
                        var k: i32 = 0;
                        while (k < 6) : (k += 1) {
                            const nc_x = wr.right - 16 - k * 24;
                            const nclp: win32.LPARAM = @bitCast(@as(isize, (nc_y << 16) | (nc_x & 0xFFFF)));
                            _ = win32.PostMessageW(h, win32.WM_NCMOUSEMOVE, win32.HTCAPTION, nclp);
                            win32.Sleep(15);
                        }
                        _ = win32.PostMessageW(h, win32.WM_NCMOUSELEAVE, 0, 0);
                    }
                }
            } else if (std.mem.startsWith(u8, line, "snapshot ")) {
                const p = std.mem.trim(u8, line["snapshot ".len..], " ");
                self.sendUiScriptRequest(.snapshot, p, 0, 0, 0);
            } else if (std.mem.eql(u8, line, "quit")) {
                if (self.hwnd != null) _ = win32.PostMessageW(self.hwnd, win32.WM_CLOSE, 0, 0);
                break;
            }
        }
    }
};

pub fn validateWorkspaceWindowsDirectory(allocator: std.mem.Allocator, path: []const u8) !void {
    if (!std.fs.path.isAbsoluteWindows(path)) return error.InvalidWorkspaceDirectory;
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
    defer allocator.free(wide);
    const attrs = win32.GetFileAttributesW(wide);
    if (attrs == win32.INVALID_FILE_ATTRIBUTES or (attrs & win32.FILE_ATTRIBUTE_DIRECTORY) == 0) return error.WorkspaceDirectoryUnavailable;
}
