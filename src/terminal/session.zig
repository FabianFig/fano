const std = @import("std");
const WorkerThread = @import("../platform/thread.zig").Thread;
const win32 = @import("../platform/win32.zig");
const schema = @import("../config/schema.zig");
const conpty = @import("../pty/conpty.zig");
const profiles = @import("profiles.zig");
const cache_mod = @import("../render/cache.zig");
const search_engine = @import("../search/engine.zig");
const env_classify = @import("../env/classify.zig");
const env_paths = @import("../env/paths.zig");
const c = @import("ghostty");
const graphics = @import("../graphics/store.zig");
const command_history = @import("commands.zig");
const bookmarks = @import("bookmarks.zig");
const protocol = @import("../diagnostics/protocol.zig");
const capture_mod = @import("../diagnostics/capture.zig");
const GraphicsEvent = @import("../graphics/parser.zig").VtGraphicsScanner.Event;

fn terminalIsAlternateScreen(term: c.GhosttyTerminal) bool {
    if (term == null) return false;
    inline for (.{
        c.GHOSTTY_MODE_ALT_SCREEN_LEGACY,
        c.GHOSTTY_MODE_ALT_SCREEN,
        c.GHOSTTY_MODE_ALT_SCREEN_SAVE_CURSOR_CLEAR_ENTER,
    }) |mode| {
        var value: c.GhosttyTerminalModeConfig = .{ .mode = mode, .value = false };
        if (c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_MODE, &value) == c.GHOSTTY_SUCCESS and value.value) return true;
    }
    return false;
}

pub const CwdKind = enum(u8) {
    unknown,
    windows_local,
    wsl_mount,
    msys_posix,
    posix_root,

    pub fn toString(self: CwdKind) []const u8 {
        return switch (self) {
            .unknown => "unknown",
            .windows_local => "windows_local",
            .wsl_mount => "wsl_mount",
            .msys_posix => "msys_posix",
            .posix_root => "posix_root",
        };
    }
};

pub const BestCwd = struct {
    path: []const u8,
    kind: CwdKind,
    source: []const u8,
};

pub const ActivityState = enum(u8) {
    initializing,
    running_idle,
    output_active,
    unread_output,
    exited,
    failed,

    pub fn toString(self: ActivityState) []const u8 {
        return switch (self) {
            .initializing => "initializing",
            .running_idle => "idle",
            .output_active => "active",
            .unread_output => "unread",
            .exited => "exited",
            .failed => "failed",
        };
    }
};

pub const Session = struct {
    id: u64 = 1,
    allocator: std.mem.Allocator,
    cfg: schema.Config,
    graphics_store: if (graphics.available) ?*graphics.Store else void = if (graphics.available) null else {},
    graphics_reply_space: if (graphics.available) win32.WinCondition else void = if (graphics.available) .{} else {},
    graphics_waiting_for_reply_space: if (graphics.available) bool else void = if (graphics.available) false else {},
    cell_width_px: u32 = 1,
    cell_height_px: u32 = 1,
    mutex: win32.WinMutex = .{},

    term: c.GhosttyTerminal = null,
    rstate: c.GhosttyRenderState = null,
    row_iter: c.GhosttyRenderStateRowIterator = null,
    cell_iter: c.GhosttyRenderStateRowCells = null,
    key_enc: c.GhosttyKeyEncoder = null,
    key_ev: c.GhosttyKeyEvent = null,
    mouse_enc: c.GhosttyMouseEncoder = null,
    mouse_ev: c.GhosttyMouseEvent = null,

    render_cache: cache_mod.PaneRenderCache = .{},
    search: ?search_engine.SessionSearch = null,
    search_dirty: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    commands: ?*command_history.History = null,
    bookmarks: bookmarks.History = .{},
    protocol_inspector: ?*protocol.Inspector = null,
    raw_capture: ?*capture_mod.Capture = null,
    parser_instrumented: std.atomic.Value(bool) = .init(false),
    vt_processing_calls: std.atomic.Value(u64) = .init(0),
    vt_processing_total_qpc: std.atomic.Value(u64) = .init(0),
    vt_processing_max_qpc: std.atomic.Value(u64) = .init(0),
    pty: ?*conpty.PtySession = null,
    vt_thread: ?WorkerThread = null,
    closing: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    hwnd: win32.HWND = null,
    profile_name_buf: [64]u8 = undefined,
    profile_name_len: usize = 0,
    initial_cwd_buf: [512]u8 = undefined,
    initial_cwd_len: usize = 0,
    initial_cwd_kind: CwdKind = .unknown,
    tracked_cwd_buf: [512]u8 = undefined,
    tracked_cwd_len: usize = 0,
    tracked_cwd_kind: CwdKind = .unknown,
    tracked_cwd_source: []const u8 = "none",
    env_info: env_classify.SessionEnvironmentInfo = .{},
    user_name_buf: [128]u8 = undefined,
    user_name_len: usize = 0,

    cols: u16 = 100,
    rows: u16 = 30,
    grid_dirty: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    wake_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    session_title_utf8: [256]u8 = undefined,
    session_title_len: usize = 0,
    title_dirty: bool = true,

    active_down_mods: c.GhosttyMods = 0,
    bell_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    bell_seen: u64 = 0,
    t_first_vt_qpc: i64 = 0,
    graphics_vt_max_qpc: std.atomic.Value(i64) = .init(0),
    last_output_qpc: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    has_received_output: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    has_unread: bool = false,
    activity_state: ActivityState = .initializing,
    child_exited: bool = false,
    child_exit_code: u32 = 0,
    init_failed: bool = false,
    fail_reason_buf: [192]u8 = undefined,
    fail_reason_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator, cfg: schema.Config, cols: u16, rows: u16, cell_w: u32, cell_h: u32, profile_name: []const u8) !*Session {
        return initWithId(allocator, 1, cfg, cols, rows, cell_w, cell_h, profile_name, null);
    }

    pub fn initWithId(
        allocator: std.mem.Allocator,
        id: u64,
        cfg: schema.Config,
        cols: u16,
        rows: u16,
        cell_w: u32,
        cell_h: u32,
        profile_name: []const u8,
        initial_cwd: ?[]const u8,
    ) !*Session {
        const self = try allocator.create(Session);
        self.* = .{
            .id = id,
            .allocator = allocator,
            .cfg = cfg,
            .cols = @max(4, cols),
            .rows = @max(2, rows),
            .cell_width_px = @max(1, cell_w),
            .cell_height_px = @max(1, cell_h),
        };
        errdefer self.deinit();
        if (cfg.shell_integration_enabled) {
            self.commands = try allocator.create(command_history.History);
            self.commands.?.* = .{};
        }
        schema.setSlice(&self.profile_name_buf, &self.profile_name_len, profile_name);
        self.env_info = env_classify.classifyProfileAndExecutable(profile_name, "", "", &.{});
        if (initial_cwd) |cwd| {
            schema.setSlice(&self.initial_cwd_buf, &self.initial_cwd_len, cwd);
            self.initial_cwd_kind = classifyCwdKind(cwd);
        }
        try self.initTerminal(cell_w, cell_h);
        self.setDefaultSessionTitle();
        return self;
    }

    pub fn deinit(self: *Session) void {
        if (self.protocol_inspector) |inspector| self.allocator.destroy(inspector);
        if (self.raw_capture) |capture| {
            capture.deinit();
            self.allocator.destroy(capture);
        }
        self.bookmarks.deinit();
        if (self.commands) |history| {
            history.deinit();
            self.allocator.destroy(history);
            self.commands = null;
        }
        if (comptime graphics.available) {
            if (self.graphics_store) |store| store.destroy();
        }
        if (self.search) |*s| {
            s.deinit();
            self.search = null;
        }
        self.render_cache.deinit(self.allocator);
        if (self.mouse_ev != null) c.ghostty_mouse_event_free(self.mouse_ev);
        if (self.mouse_enc != null) c.ghostty_mouse_encoder_free(self.mouse_enc);
        if (self.key_ev != null) c.ghostty_key_event_free(self.key_ev);
        if (self.key_enc != null) c.ghostty_key_encoder_free(self.key_enc);
        if (self.cell_iter != null) c.ghostty_render_state_row_cells_free(self.cell_iter);
        if (self.row_iter != null) c.ghostty_render_state_row_iterator_free(self.row_iter);
        if (self.rstate != null) c.ghostty_render_state_free(self.rstate);
        if (self.term != null) c.ghostty_terminal_free(self.term);
        self.allocator.destroy(self);
    }

    pub fn startPty(self: *Session, io: std.Io, launch_info: *const profiles.ResolvedLaunch, hwnd: win32.HWND) !void {
        self.hwnd = hwnd;
        self.mutex.lock();
        self.env_info = env_classify.classifyProfileAndExecutable(
            launch_info.profile_name,
            launch_info.exe_path,
            launch_info.cmdline_utf8,
            launch_info.env_entries[0..launch_info.env_count],
        );
        if (launch_info.cwd_utf8) |cwd| {
            schema.setSlice(&self.initial_cwd_buf, &self.initial_cwd_len, cwd);
            self.initial_cwd_kind = classifyCwdKind(cwd);
        }
        self.mutex.unlock();
        const p = conpty.PtySession.spawn(
            self.allocator,
            io,
            &self.cfg,
            launch_info,
            self.cols,
            self.rows,
            hwnd,
            self.id,
        ) catch |err| {
            self.init_failed = true;
            self.activity_state = .failed;
            var ebuf: [192]u8 = undefined;
            const emsg = std.fmt.bufPrint(&ebuf, "Failed to start '{s}': {s}", .{ launch_info.profile_name, @errorName(err) }) catch "Failed to start shell";
            schema.setSlice(&self.fail_reason_buf, &self.fail_reason_len, emsg);
            self.processVtBytes(emsg);
            self.processVtBytes("\r\n");
            return err;
        };
        self.pty = p;
        if (comptime graphics.available) {
            self.graphics_store = graphics.Store.create(self.allocator, self.term, self.cfg, p.api.backend, self.cell_width_px, self.cell_height_px) catch null;
            if (self.graphics_store) |store| {
                store.cols = self.cols;
                store.rows = self.rows;
                _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_SIZE, @constCast(&onTerminalSize));
            }
        }
        self.activity_state = .running_idle;
        errdefer {
            // Clean up a partially started session without destroying the
            // Session object itself; the caller still owns it.
            self.closing.store(true, .release);
            self.wakeGraphicsReplyWaiter();
            p.beginStopAndCancelIo();
            if (self.vt_thread) |t| {
                t.join();
                self.vt_thread = null;
            }
            self.pty = null;
            p.destroyHandlesAndFree();
            if (comptime graphics.available) {
                if (self.graphics_store) |store| store.destroy();
                self.graphics_store = null;
            }
            self.init_failed = true;
            self.activity_state = .failed;
            var ebuf: [192]u8 = undefined;
            const emsg = std.fmt.bufPrint(&ebuf, "Failed to start '{s}': worker thread spawn failed", .{launch_info.profile_name}) catch "Failed to start shell workers";
            schema.setSlice(&self.fail_reason_buf, &self.fail_reason_len, emsg);
            self.processVtBytes(emsg);
            self.processVtBytes("\r\n");
        }

        self.vt_thread = try WorkerThread.spawn(vtWorkerMain, self);
        try p.startWorkers(self, onPtyOutputCb);
    }

    fn onPtyOutputCb(ctx: ?*anyopaque) void {
        _ = ctx;
    }

    fn vtWorkerMain(self: *Session) void {
        const p = self.pty orelse return;
        var buf: [32 * 1024]u8 = undefined;
        while (!self.closing.load(.acquire)) {
            const n = p.out_queue.popWait(&buf);
            if (n == 0) break;
            self.processVtBytes(buf[0..n]);
        }
        if (comptime graphics.available) {
            self.mutex.lock();
            if (self.graphics_store) |store| {
                store.chunks.cancel();
                store.multipart.cancel();
                store.scanner.resetState();
            }
            self.mutex.unlock();
        }
    }

    /// Strict ownership teardown: mark closing -> stop PTY & join I/O threads -> join vt_thread -> destroy handles -> free Session.
    pub fn stopAndDestroy(self: *Session) void {
        self.closing.store(true, .release);
        self.wakeGraphicsReplyWaiter();
        if (self.pty) |p| {
            p.beginStopAndCancelIo();
        }
        if (self.vt_thread) |t| {
            t.join();
            self.vt_thread = null;
        }
        if (self.pty) |p| {
            self.pty = null;
            p.destroyHandlesAndFree();
        }
        self.deinit();
    }

    fn wakeGraphicsReplyWaiter(self: *Session) void {
        if (comptime graphics.available) {
            self.mutex.lock();
            self.graphics_reply_space.signal();
            self.mutex.unlock();
        }
    }

    fn initTerminal(self: *Session, cell_w: u32, cell_h: u32) !void {
        if (c.ghostty_terminal_new(null, &self.term, self.cols, self.rows) != c.GHOSTTY_SUCCESS) {
            return error.GhosttyInitFailed;
        }
        applySecurityHardening(self.term);

        var sb_lines: usize = self.cfg.scrollback_lines;
        var sb_bytes: usize = self.cfg.scrollback_max_bytes;
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &sb_bytes);
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &sb_lines);

        var c_style: c.GhosttyCursorStyle = switch (self.cfg.cursor_style) {
            .block => c.GHOSTTY_CURSOR_STYLE_BLOCK,
            .beam => c.GHOSTTY_CURSOR_STYLE_BAR,
            .underline => c.GHOSTTY_CURSOR_STYLE_UNDERLINE,
        };
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE, &c_style);
        var c_blink: bool = self.cfg.cursor_blink;
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK, &c_blink);

        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_USERDATA, self);
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_WRITE_PTY, @constCast(&onWritePty));
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, @constCast(&onTitleChanged));
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_PWD_CHANGED, @constCast(&onPwdChanged));
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_BELL, @constCast(&onBell));
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_RESET, @constCast(&onTerminalReset));
        if (self.cfg.shell_integration_enabled) {
            _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT, @constCast(&onSemanticPrompt));
        }

        if (c.ghostty_render_state_new(null, &self.rstate) != c.GHOSTTY_SUCCESS) return error.GhosttyInitFailed;
        if (c.ghostty_render_state_row_iterator_new(null, &self.row_iter) != c.GHOSTTY_SUCCESS) return error.GhosttyInitFailed;
        if (c.ghostty_render_state_row_cells_new(null, &self.cell_iter) != c.GHOSTTY_SUCCESS) return error.GhosttyInitFailed;
        if (c.ghostty_key_encoder_new(null, &self.key_enc) != c.GHOSTTY_SUCCESS) return error.GhosttyInitFailed;
        if (c.ghostty_key_event_new(null, &self.key_ev) != c.GHOSTTY_SUCCESS) return error.GhosttyInitFailed;
        if (c.ghostty_mouse_encoder_new(null, &self.mouse_enc) != c.GHOSTTY_SUCCESS) return error.GhosttyInitFailed;
        if (c.ghostty_mouse_event_new(null, &self.mouse_ev) != c.GHOSTTY_SUCCESS) return error.GhosttyInitFailed;
        var track_cell: bool = true;
        _ = c.ghostty_mouse_encoder_set(self.mouse_enc, c.GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL, &track_cell);

        self.applyPaletteAndCursorLocked();
        _ = c.ghostty_terminal_resize(self.term, self.cols, self.rows, @max(1, cell_w), @max(1, cell_h));
    }

    fn applyPaletteAndCursorLocked(self: *Session) void {
        if (self.term == null) return;
        var c_style: c.GhosttyCursorStyle = switch (self.cfg.cursor_style) {
            .block => c.GHOSTTY_CURSOR_STYLE_BLOCK,
            .beam => c.GHOSTTY_CURSOR_STYLE_BAR,
            .underline => c.GHOSTTY_CURSOR_STYLE_UNDERLINE,
        };
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE, &c_style);
        var c_blink: bool = self.cfg.cursor_blink;
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK, &c_blink);

        var fg_rgb: c.GhosttyColorRgb = .{ .r = self.cfg.foreground_color.r, .g = self.cfg.foreground_color.g, .b = self.cfg.foreground_color.b };
        var bg_rgb: c.GhosttyColorRgb = .{ .r = self.cfg.background_color.r, .g = self.cfg.background_color.g, .b = self.cfg.background_color.b };
        var cur_rgb: c.GhosttyColorRgb = .{ .r = self.cfg.cursor_color.r, .g = self.cfg.cursor_color.g, .b = self.cfg.cursor_color.b };
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg_rgb);
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg_rgb);
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cur_rgb);

        var palette: [256]c.GhosttyColorRgb = undefined;
        for (0..16) |idx| {
            const p = self.cfg.palette[idx];
            palette[idx] = .{ .r = p.r, .g = p.g, .b = p.b };
        }
        const cube = [_]u8{ 0, 95, 135, 175, 215, 255 };
        for (16..232) |idx| {
            const v = idx - 16;
            palette[idx] = .{
                .r = cube[v / 36],
                .g = cube[(v / 6) % 6],
                .b = cube[v % 6],
            };
        }
        for (232..256) |idx| {
            const gray: u8 = @intCast(8 + (idx - 232) * 10);
            palette[idx] = .{ .r = gray, .g = gray, .b = gray };
        }
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, &palette);
    }

    pub fn applyRuntimeConfig(self: *Session, new_cfg: schema.Config) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.cfg = new_cfg;
        if (new_cfg.shell_integration_enabled and self.commands == null) {
            if (self.allocator.create(command_history.History)) |history| {
                history.* = .{};
                self.commands = history;
            } else |_| {
                self.cfg.shell_integration_enabled = false;
            }
        }
        if (!self.cfg.shell_integration_enabled) {
            if (self.commands) |history| history.reset();
        }
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT, if (self.cfg.shell_integration_enabled) @constCast(&onSemanticPrompt) else null);
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_RESET, @constCast(&onTerminalReset));
        if (comptime graphics.available) {
            if (self.graphics_store) |store| {
                if (!new_cfg.graphics_enabled) {
                    // Keep framing until the session closes so an in-flight control
                    // string cannot resume as ordinary terminal output.
                    store.clear();
                    store.scanner.disable();
                    store.chunks.limits.enabled = false;
                    store.multipart.limits.enabled = false;
                } else if ((store.scanner.limits.kitty_enabled and !new_cfg.graphics_kitty) or
                    (store.scanner.limits.iterm2_enabled and !new_cfg.graphics_iterm2))
                {
                    store.clear();
                    if (store.scanner.payload.items.len != 0) store.scanner.discardPayload(.disabled);
                    store.scanner.limits.kitty_enabled = store.scanner.limits.kitty_enabled and new_cfg.graphics_kitty;
                    store.scanner.limits.iterm2_enabled = store.scanner.limits.iterm2_enabled and new_cfg.graphics_iterm2;
                }
            }
        }
        self.applyPaletteAndCursorLocked();
        if (self.cfg.windowTitle()) |custom| {
            self.setSanitizedTitleUtf8(custom);
        } else {
            self.title_dirty = true;
        }
        self.grid_dirty.store(true, .release);
    }

    pub fn applySecurityHardening(term: c.GhosttyTerminal) void {
        if (term == null) return;
        var storage_cap: u64 = 0;
        _ = c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &storage_cap);
        var medium_file: bool = false;
        _ = c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_FILE, &medium_file);
        var medium_shm: bool = false;
        _ = c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_SHARED_MEM, &medium_shm);
        _ = c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_TEMP_FILE, null);
        var apc_kitty_max: usize = 1;
        _ = c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_APC_MAX_BYTES_KITTY, &apc_kitty_max);
        var apc_max: usize = 256;
        _ = c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_APC_MAX_BYTES, &apc_max);

        var title_report: bool = false;
        _ = c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_TITLE_REPORT, &title_report);
        var csum_report: bool = false;
        _ = c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_XT_CHECKSUM_REPORT, &csum_report);
        _ = c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_CLIPBOARD_READ, null);
        _ = c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, null);
        _ = c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_RESIZE_WINDOW, null);
    }

    pub fn stripExeSuffix(name: []const u8) []const u8 {
        if (name.len > 4 and std.ascii.eqlIgnoreCase(name[name.len - 4 ..], ".exe")) {
            return name[0 .. name.len - 4];
        }
        return name;
    }

    pub fn extractWindowsExeShortName(raw: []const u8) ?[]const u8 {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len < 5) return null;
        if (!std.ascii.eqlIgnoreCase(trimmed[trimmed.len - 4 ..], ".exe")) return null;
        if (std.mem.indexOfAny(u8, trimmed, "\\/") == null) return null;
        const base = std.fs.path.basename(trimmed);
        const short = stripExeSuffix(base);
        return if (short.len > 0) short else null;
    }

    fn formatShortWithCwd(self: *const Session, short_name: []const u8, out_buf: *[256]u8) []const u8 {
        const cfg_cwd = self.cfg.workingDirectory();
        var tmp_utf8: [512]u8 = undefined;
        var dir_slice: []const u8 = cfg_cwd;
        if (dir_slice.len == 0) {
            var wbuf: [512]u16 = undefined;
            const wlen = win32.GetCurrentDirectoryW(@intCast(wbuf.len), &wbuf);
            if (wlen > 0 and wlen < wbuf.len) {
                const u8_len = std.unicode.utf16LeToUtf8(&tmp_utf8, wbuf[0..wlen]) catch 0;
                dir_slice = tmp_utf8[0..u8_len];
            }
        }
        const trimmed_dir = std.mem.trimEnd(u8, dir_slice, "\\/");
        const cwd_base = std.fs.path.basename(trimmed_dir);
        if (cwd_base.len > 0) {
            return std.fmt.bufPrint(out_buf, "{s} - {s}", .{ short_name, cwd_base }) catch short_name;
        }
        return short_name;
    }

    pub fn setDefaultSessionTitle(self: *Session) void {
        if (self.cfg.windowTitle()) |custom| {
            self.setSanitizedTitleUtf8(custom);
            return;
        }
        const base = stripExeSuffix(std.fs.path.basename(self.profile_name_buf[0..self.profile_name_len]));
        if (self.cfg.title_mode == .shell_cwd) {
            var buf: [256]u8 = undefined;
            self.setSanitizedTitleUtf8(self.formatShortWithCwd(base, &buf));
        } else {
            self.setSanitizedTitleUtf8(base);
        }
    }

    pub fn applyExternalTitleUtf8(self: *Session, raw: []const u8) void {
        if (self.cfg.title_mode == .static_mode or self.cfg.windowTitle() != null) return;
        if (self.cfg.title_mode == .raw) {
            self.setSanitizedTitleUtf8(raw);
            return;
        }
        if (extractWindowsExeShortName(raw)) |short| {
            if (self.cfg.title_mode == .shell_cwd) {
                var buf: [256]u8 = undefined;
                self.setSanitizedTitleUtf8(self.formatShortWithCwd(short, &buf));
            } else {
                self.setSanitizedTitleUtf8(short);
            }
            return;
        }
        self.setSanitizedTitleUtf8(raw);
    }

    pub fn setSanitizedTitleUtf8(self: *Session, raw: []const u8) void {
        var out_len: usize = 0;
        var it = std.unicode.Utf8View.initUnchecked(raw).iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp < 0x20 or cp == 0x7F or (cp >= 0x80 and cp <= 0x9F)) continue;
            if ((cp >= 0x202A and cp <= 0x202E) or (cp >= 0x2066 and cp <= 0x2069) or cp == 0x200E or cp == 0x200F) continue;
            var enc_buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &enc_buf) catch continue;
            if (out_len + n >= self.session_title_utf8.len) break;
            @memcpy(self.session_title_utf8[out_len..][0..n], enc_buf[0..n]);
            out_len += n;
        }
        if (out_len == 0) {
            const fb = "terminal";
            @memcpy(self.session_title_utf8[0..fb.len], fb);
            out_len = fb.len;
        }
        self.session_title_len = out_len;
        self.title_dirty = true;
    }

    pub fn profileName(self: *const Session) []const u8 {
        return self.profile_name_buf[0..self.profile_name_len];
    }

    pub fn setUserAssignedName(self: *Session, name: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        schema.setSlice(&self.user_name_buf, &self.user_name_len, name);
        self.title_dirty = true;
    }

    pub fn copyDisplayTitleUtf8(self: *Session, out: []u8) []const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const src = if (self.user_name_len > 0)
            self.user_name_buf[0..self.user_name_len]
        else
            self.session_title_utf8[0..self.session_title_len];
        const n = @min(src.len, out.len);
        if (n > 0) @memcpy(out[0..n], src[0..n]);
        return out[0..n];
    }

    pub fn copyDuplicateCwd(self: *Session, out: []u8) ?[]const u8 {
        if (self.getBestCwd(out)) |best| {
            // Only reuse native Windows directories safely as Win32 CreateProcessW lpCurrentDirectory
            if (best.kind == .windows_local or best.kind == .unknown) return best.path;
            // Or translate /mnt/<d>/... -> <D>:\... for Windows-based duplicate CWD when exact
            const tr = env_paths.toWindowsPath(best.path, .{
                .kind = self.env_info.kind,
                .distro_name = self.env_info.distroName(),
                .msys_root = self.env_info.msysRoot(),
            });
            if (tr.ok and !tr.lossy and tr.path().len <= out.len and isValidLocalDirectory(tr.path())) {
                @memcpy(out[0..tr.path().len], tr.path());
                return out[0..tr.path().len];
            }
            if (self.env_info.kind == .wsl and best.path.len > 0 and best.path[0] == '/' and best.path.len <= out.len) {
                @memcpy(out[0..best.path.len], best.path);
                return out[0..best.path.len];
            }
        }
        return null;
    }

    pub fn getBestCwd(self: *Session, out: []u8) ?BestCwd {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.tracked_cwd_len > 0) {
            const src = self.tracked_cwd_buf[0..self.tracked_cwd_len];
            if (src.len <= out.len) {
                @memcpy(out[0..src.len], src);
                return .{
                    .path = out[0..src.len],
                    .kind = self.tracked_cwd_kind,
                    .source = self.tracked_cwd_source,
                };
            }
        }
        if (self.initial_cwd_len > 0) {
            const src = self.initial_cwd_buf[0..self.initial_cwd_len];
            if (src.len <= out.len) {
                @memcpy(out[0..src.len], src);
                return .{
                    .path = out[0..src.len],
                    .kind = self.initial_cwd_kind,
                    .source = "initial",
                };
            }
        }
        return null;
    }

    pub fn getEnvironmentSnapshot(self: *Session) env_classify.SessionEnvironmentInfo {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.env_info;
    }

    pub fn getCellHyperlinkUtf8(self: *Session, viewport_col: u16, viewport_row: u16, out: []u8) ?[]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.term == null or out.len == 0) return null;
        var gref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
        if (c.ghostty_terminal_grid_ref(self.term, .{
            .tag = c.GHOSTTY_POINT_TAG_VIEWPORT,
            .value = .{ .coordinate = .{ .x = viewport_col, .y = viewport_row } },
        }, &gref) != c.GHOSTTY_SUCCESS) {
            return null;
        }
        var written: usize = 0;
        if (c.ghostty_grid_ref_hyperlink_uri(&gref, out.ptr, out.len, &written) != c.GHOSTTY_SUCCESS) {
            return null;
        }
        if (written == 0 or written > out.len) return null;
        return out[0..written];
    }

    pub fn classifyCwdKind(path: []const u8) CwdKind {
        return switch (env_paths.classifyPath(path)) {
            .windows_drive, .windows_unc_wsl, .windows_unc_other => .windows_local,
            .wsl_mount => .wsl_mount,
            .msys_drive, .cygdrive => .msys_posix,
            .posix_root => .posix_root,
            .relative_or_unknown => .unknown,
        };
    }

    pub fn postCoalescedVtWake(self: *Session) void {
        if (self.hwnd == null or self.closing.load(.acquire)) return;
        if (self.wake_pending.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
            _ = win32.PostMessageW(
                self.hwnd,
                win32.WM_USER_VT_WAKE,
                0,
                @bitCast(@as(isize, @bitCast(self.id))),
            );
        }
    }

    pub fn processVtBytes(self: *Session, bytes: []const u8) void {
        var started: i64 = 0;
        if (comptime graphics.available) _ = win32.QueryPerformanceCounter(&started);
        self.mutex.lock();
        const measure_parser = self.parser_instrumented.load(.monotonic);
        var parser_started: i64 = 0;
        if (measure_parser) _ = win32.QueryPerformanceCounter(&parser_started);
        if (self.term != null) {
            if (self.protocol_inspector != null or self.raw_capture != null) {
                var observed_at: i64 = 0;
                _ = win32.QueryPerformanceCounter(&observed_at);
                if (self.protocol_inspector) |inspector| inspector.observe(self.id, .pty_output, observed_at, bytes);
                if (self.raw_capture) |capture| {
                    const scanner_owns_capture = if (comptime graphics.available) self.graphics_store != null else false;
                    if (!scanner_owns_capture) capture.append(observed_at, bytes);
                }
            }
            if (comptime graphics.available) {
                if (self.graphics_store) |store| {
                    const now = win32.GetTickCount64();
                    store.expire(now);
                    store.last_input_ms = now;
                    var remaining = bytes;
                    while (remaining.len != 0 and !self.closing.load(.acquire)) {
                        const consumed = store.scanner.processPrefix(remaining, self, onGraphicsEvent, graphicsCanContinue);
                        if (self.raw_capture) |capture| {
                            var captured_at: i64 = 0;
                            _ = win32.QueryPerformanceCounter(&captured_at);
                            capture.append(captured_at, remaining[0..consumed]);
                        }
                        remaining = remaining[consumed..];
                        if (remaining.len == 0) break;
                        self.grid_dirty.store(true, .release);
                        self.postCoalescedVtWake();
                        // Wait between scanner steps: no callbacks or borrowed
                        // payloads span the unlock, including on config reload.
                        while (!store.replyCapacityAvailable() and !self.closing.load(.acquire)) {
                            self.graphics_waiting_for_reply_space = true;
                            self.graphics_reply_space.wait(&self.mutex);
                            self.graphics_waiting_for_reply_space = false;
                        }
                    }
                } else {
                    c.ghostty_terminal_vt_write(self.term, bytes.ptr, bytes.len);
                }
            } else {
                c.ghostty_terminal_vt_write(self.term, bytes.ptr, bytes.len);
            }
            if (self.search) |*s| {
                if (s.query_len > 0) self.search_dirty.store(true, .release);
            }
            self.grid_dirty.store(true, .release);
        }
        if (measure_parser) {
            var parser_done: i64 = 0;
            _ = win32.QueryPerformanceCounter(&parser_done);
            const elapsed: u64 = @intCast(@max(0, parser_done - parser_started));
            _ = self.vt_processing_calls.fetchAdd(1, .monotonic);
            _ = self.vt_processing_total_qpc.fetchAdd(elapsed, .monotonic);
            _ = self.vt_processing_max_qpc.fetchMax(elapsed, .monotonic);
        }
        self.mutex.unlock();

        var t: i64 = 0;
        _ = win32.QueryPerformanceCounter(&t);
        if (comptime graphics.available) _ = self.graphics_vt_max_qpc.fetchMax(t - started, .monotonic);
        if (self.t_first_vt_qpc == 0) self.t_first_vt_qpc = t;
        self.last_output_qpc.store(t, .release);
        self.has_received_output.store(true, .release);
        self.postCoalescedVtWake();
    }

    /// The session mutex also serializes observation against UI inspection.
    /// No ring buffer exists until the user explicitly opens the inspector.
    pub fn setProtocolInspection(self: *Session, enabled: bool) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (enabled) {
            if (self.protocol_inspector == null) {
                const inspector = try self.allocator.create(protocol.Inspector);
                inspector.* = .{};
                self.protocol_inspector = inspector;
            }
        } else if (self.protocol_inspector) |inspector| {
            self.allocator.destroy(inspector);
            self.protocol_inspector = null;
        }
    }

    pub fn startRawCapture(self: *Session, qpc_hz: u64) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.raw_capture != null) return error.AlreadyCapturing;
        var now: i64 = 0;
        _ = win32.QueryPerformanceCounter(&now);
        const capture = try self.allocator.create(capture_mod.Capture);
        capture.* = capture_mod.Capture.init(self.allocator, self.id, qpc_hz, now, self.cols, self.rows);
        self.raw_capture = capture;
    }

    pub fn stopRawCapture(self: *Session) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.raw_capture) |capture| capture.stop();
    }

    pub fn discardRawCapture(self: *Session) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.raw_capture) |capture| {
            capture.deinit();
            self.allocator.destroy(capture);
            self.raw_capture = null;
        }
    }

    fn graphicsCanContinue(ctx: ?*anyopaque) bool {
        const self: *Session = @ptrCast(@alignCast(ctx.?));
        return self.graphics_store.?.replyCapacityAvailable();
    }

    // UI thread, whether or not a frame is due. Only the VT worker can wait
    // for reply capacity; this side never waits for PTY input space.
    pub fn settleGraphicsReplies(self: *Session, gfx: ?*@import("../render/bridge.zig").CeGfxCtx) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const store = self.graphics_store orelse return;
        if (gfx) |g| store.resolvePending(g) else store.failPending();
        while (store.nextReadyReply()) |index| {
            if (self.pty) |pty| if (store.replyBytes(index)) |bytes| {
                const admission = pty.tryWriteGraphicsReply(bytes);
                if (admission == .full) break;
                if (admission == .accepted) self.observeTerminalResponseLocked(bytes);
            };
            // Either queued atomically, policy suppressed it, or the owning
            // input transport has terminated.
            store.removeReply(index);
        }
        if (store.replyCapacityAvailable()) self.graphics_reply_space.signal();
    }

    fn onGraphicsEvent(ctx: ?*anyopaque, event: GraphicsEvent) void {
        const self: *Session = @ptrCast(@alignCast(ctx.?));
        const store = self.graphics_store.?;
        switch (event) {
            .ordinary => |slice| c.ghostty_terminal_vt_write(self.term, slice.ptr, slice.len),
            .terminal_reset => store.clear(),
            .kitty_complete => |cmd| {
                if (!store.scanner.limits.enabled) return;
                store.queueKitty(cmd, win32.GetTickCount64());
            },
            .iterm2_complete => |cmd| {
                if (store.scanner.limits.enabled) store.iterm(cmd);
            },
        }
    }

    pub fn resizeTerminal(self: *Session, new_cols: u16, new_rows: u16, cell_w: u32, cell_h: u32) void {
        const cw = @max(1, cell_w);
        const ch = @max(1, cell_h);
        const clamped_c = @max(4, new_cols);
        const clamped_r = @max(2, new_rows);
        self.mutex.lock();
        if (comptime graphics.available) {
            self.cell_width_px = cw;
            self.cell_height_px = ch;
            if (self.graphics_store) |store| {
                store.cell_w = cw;
                store.cell_h = ch;
                store.cols = clamped_c;
                store.rows = clamped_r;
            }
        }
        const changed = (clamped_c != self.cols or clamped_r != self.rows);
        if (changed and self.pty != null) {
            if (self.commands) |history| history.invalidateActiveLocations();
            // An already open command search owns separate pins. Do not let
            // ConPTY's active-screen repaint make those pins a stale scope.
            if (self.search) |*search| if (search.command_scoped) {
                search.setCommandQueryAndRun(search.query_buf[0..search.query_len], search.case_sensitive, search.use_regex, false, null);
            };
        }
        if (changed) if (self.raw_capture) |capture| {
            var now: i64 = 0;
            _ = win32.QueryPerformanceCounter(&now);
            capture.appendResize(now, clamped_c, clamped_r);
        };
        self.cols = clamped_c;
        self.rows = clamped_r;
        if (self.term != null) {
            _ = c.ghostty_terminal_resize(self.term, self.cols, self.rows, cw, ch);
            if (changed and self.pty != null) if (self.commands) |history| history.invalidateActiveLocations();
            if (self.search) |*s| {
                if (s.query_len > 0) self.search_dirty.store(true, .release);
            }
            self.grid_dirty.store(true, .release);
        }
        self.mutex.unlock();
        if (changed) {
            if (self.pty) |p| p.resize(self.cols, self.rows);
        }
    }

    pub fn scrollViewportLines(self: *Session, delta_rows: isize) void {
        self.mutex.lock();
        if (self.term != null) {
            const beh: c.GhosttyTerminalScrollViewport = .{
                .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA,
                .value = .{ .delta = delta_rows },
            };
            _ = c.ghostty_terminal_scroll_viewport(self.term, beh);
            self.grid_dirty.store(true, .release);
        }
        self.mutex.unlock();
        self.postCoalescedVtWake();
    }

    pub fn scrollViewportBottom(self: *Session) void {
        self.mutex.lock();
        if (self.term != null) {
            const beh: c.GhosttyTerminalScrollViewport = .{
                .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM,
                .value = .{ .delta = 0 },
            };
            _ = c.ghostty_terminal_scroll_viewport(self.term, beh);
            self.grid_dirty.store(true, .release);
        }
        self.mutex.unlock();
        self.postCoalescedVtWake();
    }

    pub fn scrollToCommand(self: *Session, delta: isize) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.term == null or !self.cfg.shell_integration_enabled) return false;
        var behavior: c.GhosttyTerminalScrollViewport = std.mem.zeroes(c.GhosttyTerminalScrollViewport);
        behavior.tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA_PROMPT;
        behavior.value.delta_prompt = delta;
        if (c.ghostty_terminal_scroll_viewport(self.term, behavior) != c.GHOSTTY_SUCCESS) return false;
        self.grid_dirty.store(true, .release);
        return true;
    }

    pub fn scrollToCommandId(self: *Session, id: u64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.term == null or !self.cfg.shell_integration_enabled or terminalIsAlternateScreen(self.term)) return false;
        const history = self.commands orelse return false;
        var record: ?*command_history.Record = null;
        for (history.records[0..history.len]) |*candidate| {
            if (candidate.session_id == self.id and candidate.id == id) {
                record = candidate;
                break;
            }
        }
        const selected = record orelse return false;
        const reference = if (selected.prompt != null and c.ghostty_tracked_grid_ref_has_value(selected.prompt))
            selected.prompt
        else if (selected.output_start != null and c.ghostty_tracked_grid_ref_has_value(selected.output_start))
            selected.output_start
        else
            return false;
        var viewport_point: c.GhosttyPointCoordinate = undefined;
        if (c.ghostty_tracked_grid_ref_point(reference, c.GHOSTTY_POINT_TAG_VIEWPORT, &viewport_point) != c.GHOSTTY_SUCCESS) {
            var point: c.GhosttyPointCoordinate = undefined;
            if (c.ghostty_tracked_grid_ref_point(reference, c.GHOSTTY_POINT_TAG_SCREEN, &point) != c.GHOSTTY_SUCCESS) return false;
            var scrollbar: c.GhosttyTerminalScrollbar = .{ .total = 0, .offset = 0, .len = 0 };
            if (c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &scrollbar) != c.GHOSTTY_SUCCESS) return false;
            const padding = @divFloor(scrollbar.len, 3);
            const row: usize = if (point.y > padding) @intCast(point.y - padding) else 0;
            const max_offset: usize = if (scrollbar.total > scrollbar.len) @intCast(scrollbar.total - scrollbar.len) else 0;
            const behavior: c.GhosttyTerminalScrollViewport = .{ .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW, .value = .{ .row = @min(row, max_offset) } };
            if (c.ghostty_terminal_scroll_viewport(self.term, behavior) != c.GHOSTTY_SUCCESS) return false;
        }
        self.grid_dirty.store(true, .release);
        return true;
    }

    pub fn scrollViewportTop(self: *Session) void {
        self.mutex.lock();
        if (self.term != null) {
            const beh: c.GhosttyTerminalScrollViewport = .{
                .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP,
                .value = .{ .delta = 0 },
            };
            _ = c.ghostty_terminal_scroll_viewport(self.term, beh);
            self.grid_dirty.store(true, .release);
        }
        self.mutex.unlock();
        self.postCoalescedVtWake();
    }

    pub fn isAlternateScreen(self: *Session) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return terminalIsAlternateScreen(self.term);
    }

    pub fn containsViewportText(self: *Session, needle: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.term == null) return false;
        var fmt: c.GhosttyFormatter = null;
        if (c.ghostty_formatter_terminal_new(null, &fmt, self.term) != c.GHOSTTY_SUCCESS) return false;
        defer c.ghostty_formatter_free(fmt);
        var emit: c.GhosttyFormatterFormat = c.GHOSTTY_FORMATTER_FORMAT_PLAIN;
        _ = c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_EMIT, &emit);
        var ptr: [*c]u8 = null;
        var len: usize = 0;
        if (c.ghostty_formatter_format_alloc(fmt, null, &ptr, &len) != c.GHOSTTY_SUCCESS or ptr == null) return false;
        defer c.ghostty_free(null, ptr, len);
        return std.mem.indexOf(u8, ptr[0..len], needle) != null;
    }

    pub fn dumpSnapshotText(
        self: *Session,
        io: std.Io,
        path: []const u8,
        cur_x: u16,
        cur_y: u16,
        cur_vis: bool,
    ) void {
        var text_buf: ?[]u8 = null;
        defer if (text_buf) |b| self.allocator.free(b);
        var cols: u16 = 0;
        var rows: u16 = 0;
        var title_copy: [256]u8 = undefined;
        var title_len: usize = 0;
        var storage_cap: u64 = 999;

        {
            self.mutex.lock();
            defer self.mutex.unlock();
            cols = self.cols;
            rows = self.rows;
            title_len = self.session_title_len;
            @memcpy(title_copy[0..title_len], self.session_title_utf8[0..title_len]);
            if (self.term != null) {
                _ = c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_STORAGE_LIMIT, &storage_cap);
                var fmt: c.GhosttyFormatter = null;
                if (c.ghostty_formatter_terminal_new(null, &fmt, self.term) == c.GHOSTTY_SUCCESS) {
                    defer c.ghostty_formatter_free(fmt);
                    var emit: c.GhosttyFormatterFormat = c.GHOSTTY_FORMATTER_FORMAT_PLAIN;
                    var trim: bool = true;
                    _ = c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_EMIT, &emit);
                    _ = c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_TRIM, &trim);
                    var ptr: [*c]u8 = null;
                    var len: usize = 0;
                    if (c.ghostty_formatter_format_alloc(fmt, null, &ptr, &len) == c.GHOSTTY_SUCCESS and ptr != null) {
                        text_buf = self.allocator.dupe(u8, ptr[0..len]) catch null;
                        c.ghostty_free(null, ptr, len);
                    }
                }
            }
        }

        const f = std.Io.Dir.cwd().createFile(io, path, .{}) catch return;
        defer f.close(io);
        var hdr_buf: [1024]u8 = undefined;
        const hdr = std.fmt.bufPrint(&hdr_buf, "COLS={d} ROWS={d} CURSOR={d},{d} VISIBLE={any} STORAGE_CAP={d} BELLS={d} TITLE={s}\n---TEXT---\n", .{
            cols,
            rows,
            cur_x,
            cur_y,
            cur_vis,
            storage_cap,
            self.bell_counter.load(.acquire),
            title_copy[0..title_len],
        }) catch return;
        _ = f.writeStreamingAll(io, hdr) catch {};
        if (text_buf) |b| _ = f.writeStreamingAll(io, b) catch {};
    }

    pub const SearchSummary = struct {
        total: usize = 0,
        selected: ?usize = null,
        has_error: bool = false,
        truncated: bool = false,
        err_buf: [96]u8 = undefined,
        err_len: usize = 0,

        pub fn errSlice(self: *const SearchSummary) []const u8 {
            return self.err_buf[0..self.err_len];
        }
    };

    pub fn runSearchQuery(
        self: *Session,
        query: []const u8,
        case_sensitive: bool,
        use_regex: bool,
        auto_select: bool,
    ) SearchSummary {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.runSearchQueryLocked(query, case_sensitive, use_regex, auto_select);
    }

    pub fn runCommandSearchQuery(
        self: *Session,
        query: []const u8,
        case_sensitive: bool,
        use_regex: bool,
        auto_select: bool,
        bounds: ?search_engine.CommandSearchBounds,
    ) SearchSummary {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.runCommandSearchQueryLocked(query, case_sensitive, use_regex, auto_select, bounds);
    }

    pub fn runCommandSearchQueryLocked(
        self: *Session,
        query: []const u8,
        case_sensitive: bool,
        use_regex: bool,
        auto_select: bool,
        bounds: ?search_engine.CommandSearchBounds,
    ) SearchSummary {
        if (self.term == null) return .{};
        if (self.search == null) self.search = search_engine.SessionSearch.init(self.allocator, self.term) catch return .{};
        if (self.search) |*s| {
            s.setCommandQueryAndRun(query, case_sensitive, use_regex, auto_select, bounds);
            self.search_dirty.store(false, .release);
            self.grid_dirty.store(true, .release);
            return summarizeSearch(s);
        }
        return .{};
    }

    pub fn runSearchQueryLocked(
        self: *Session,
        query: []const u8,
        case_sensitive: bool,
        use_regex: bool,
        auto_select: bool,
    ) SearchSummary {
        if (self.term == null) return .{};
        if (query.len == 0) {
            if (self.search) |*s| s.clear();
            self.search_dirty.store(false, .release);
            self.grid_dirty.store(true, .release);
            return .{};
        }
        if (self.search == null) {
            self.search = search_engine.SessionSearch.init(self.allocator, self.term) catch return .{};
        }
        if (self.search) |*s| {
            s.setQueryAndRun(query, case_sensitive, use_regex, auto_select);
            self.search_dirty.store(false, .release);
            self.grid_dirty.store(true, .release);
            return summarizeSearch(s);
        }
        return .{};
    }

    pub fn refreshSearchIfDirty(self: *Session) ?SearchSummary {
        if (!self.search_dirty.load(.acquire)) {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.search) |*s| return summarizeSearch(s);
            return null;
        }
        self.mutex.lock();
        defer self.mutex.unlock();
        self.search_dirty.store(false, .release);
        if (self.search) |*s| {
            if (s.query_len > 0) {
                s.refreshIfActive();
                self.grid_dirty.store(true, .release);
            }
            return summarizeSearch(s);
        }
        return null;
    }

    pub fn stepSearch(self: *Session, forward_older: bool, wrap: bool) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.search) |*s| {
            if (self.search_dirty.swap(false, .acq_rel)) {
                s.refreshIfActive();
            }
            const ok = if (forward_older) s.selectNext(wrap) else s.selectPrev(wrap);
            self.grid_dirty.store(true, .release);
            return ok;
        }
        return false;
    }

    pub fn selectSearchEdge(self: *Session, oldest: bool) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.search) |*s| {
            if (self.search_dirty.swap(false, .acq_rel)) {
                s.refreshIfActive();
            }
            const ok = s.selectEdge(oldest);
            self.grid_dirty.store(true, .release);
            return ok;
        }
        return false;
    }

    pub fn clearSearch(self: *Session) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.search_dirty.store(false, .release);
        if (self.search) |*s| {
            if (s.query_len > 0 or s.status != .idle) {
                s.clear();
                self.grid_dirty.store(true, .release);
            }
        }
        self.render_cache.cached_search.clearRetainingCapacity();
    }

    pub fn getSearchSummary(self: *Session) SearchSummary {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.search) |*s| return summarizeSearch(s);
        return .{};
    }

    pub fn createBookmarkAtViewport(self: *Session, label: []const u8) ?u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.term == null or terminalIsAlternateScreen(self.term)) return null;
        const point: c.GhosttyPoint = .{ .tag = c.GHOSTTY_POINT_TAG_VIEWPORT, .value = .{ .coordinate = .{ .x = 0, .y = 0 } } };
        return self.bookmarks.add(self.term, self.id, point, null, label);
    }

    pub fn addBookmarkAtScreenPointLocked(self: *Session, point: c.GhosttyPointCoordinate, command_id: ?u64, label: []const u8) ?u64 {
        if (self.term == null or terminalIsAlternateScreen(self.term)) return null;
        const grid_point: c.GhosttyPoint = .{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = point } };
        return self.bookmarks.add(self.term, self.id, grid_point, command_id, label);
    }

    pub fn navigateBookmark(self: *Session, direction: bookmarks.Direction) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.term == null or terminalIsAlternateScreen(self.term)) return false;
        var attempts: usize = 0;
        while (attempts < bookmarks.Capacity) : (attempts += 1) {
            const reference = self.bookmarks.navigate(direction, self.id) orelse return false;
            var point: c.GhosttyPointCoordinate = undefined;
            if (c.ghostty_tracked_grid_ref_point(reference, c.GHOSTTY_POINT_TAG_SCREEN, &point) != c.GHOSTTY_SUCCESS) {
                _ = self.bookmarks.removeCurrent();
                continue;
            }
            var viewport_point: c.GhosttyPointCoordinate = undefined;
            if (c.ghostty_tracked_grid_ref_point(reference, c.GHOSTTY_POINT_TAG_VIEWPORT, &viewport_point) != c.GHOSTTY_SUCCESS) {
                var scrollbar: c.GhosttyTerminalScrollbar = .{ .total = 0, .offset = 0, .len = 0 };
                if (c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &scrollbar) != c.GHOSTTY_SUCCESS) return false;
                const padding = @divFloor(scrollbar.len, 3);
                const row: usize = if (point.y > padding) @intCast(point.y - padding) else 0;
                const max_offset: usize = if (scrollbar.total > scrollbar.len) @intCast(scrollbar.total - scrollbar.len) else 0;
                const scroll: c.GhosttyTerminalScrollViewport = .{ .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW, .value = .{ .row = @min(row, max_offset) } };
                _ = c.ghostty_terminal_scroll_viewport(self.term, scroll);
            }
            self.grid_dirty.store(true, .release);
            return true;
        }
        return false;
    }

    pub fn removeCurrentBookmark(self: *Session) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const removed = self.bookmarks.removeCurrent();
        if (removed) self.grid_dirty.store(true, .release);
        return removed;
    }

    pub fn navigateBookmarkToId(self: *Session, id: u64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.term == null or terminalIsAlternateScreen(self.term)) return false;
        for (self.bookmarks.items[0..self.bookmarks.len], 0..) |*bookmark, index| {
            if (bookmark.id != id) continue;
            if (!c.ghostty_tracked_grid_ref_has_value(bookmark.location)) {
                _ = self.bookmarks.removeById(id);
                return false;
            }
            var point: c.GhosttyPointCoordinate = undefined;
            if (c.ghostty_tracked_grid_ref_point(bookmark.location, c.GHOSTTY_POINT_TAG_SCREEN, &point) != c.GHOSTTY_SUCCESS) {
                _ = self.bookmarks.removeById(id);
                return false;
            }
            var viewport_point: c.GhosttyPointCoordinate = undefined;
            if (c.ghostty_tracked_grid_ref_point(bookmark.location, c.GHOSTTY_POINT_TAG_VIEWPORT, &viewport_point) != c.GHOSTTY_SUCCESS) {
                var scrollbar: c.GhosttyTerminalScrollbar = .{ .total = 0, .offset = 0, .len = 0 };
                if (c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &scrollbar) != c.GHOSTTY_SUCCESS) return false;
                const padding = @divFloor(scrollbar.len, 3);
                const row: usize = if (point.y > padding) @intCast(point.y - padding) else 0;
                const max_offset: usize = if (scrollbar.total > scrollbar.len) @intCast(scrollbar.total - scrollbar.len) else 0;
                const behavior: c.GhosttyTerminalScrollViewport = .{ .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW, .value = .{ .row = @min(row, max_offset) } };
                if (c.ghostty_terminal_scroll_viewport(self.term, behavior) != c.GHOSTTY_SUCCESS) return false;
            }
            self.bookmarks.cursor = index;
            self.grid_dirty.store(true, .release);
            return true;
        }
        return false;
    }

    pub fn removeBookmarkById(self: *Session, id: u64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const removed = self.bookmarks.removeById(id);
        if (removed) self.grid_dirty.store(true, .release);
        return removed;
    }

    pub fn setBookmarkLabel(self: *Session, id: u64, label: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.bookmarks.setLabelById(id, label);
    }

    pub fn bookmarkCount(self: *Session) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.bookmarks.len;
    }

    fn summarizeSearch(s: *const search_engine.SessionSearch) SearchSummary {
        var out: SearchSummary = .{
            .total = s.totalMatches(),
            .selected = s.selectedIndex(),
            .has_error = (s.status == .regex_error),
            .truncated = s.results_truncated,
        };
        if (s.regexError()) |msg| {
            const n = @min(msg.len, out.err_buf.len);
            @memcpy(out.err_buf[0..n], msg[0..n]);
            out.err_len = n;
        }
        return out;
    }

    fn onWritePty(_: c.GhosttyTerminal, userdata: ?*anyopaque, ptr: [*c]const u8, len: usize) callconv(.c) void {
        const self: *Session = @ptrCast(@alignCast(userdata orelse return));
        if (len == 0) return;
        if (self.pty) |p| {
            if (p.writeInput(ptr[0..len])) self.observeTerminalResponseLocked(ptr[0..len]);
        }
    }

    fn observeTerminalResponseLocked(self: *Session, bytes: []const u8) void {
        if (self.protocol_inspector) |inspector| {
            var now: i64 = 0;
            _ = win32.QueryPerformanceCounter(&now);
            inspector.observe(self.id, .terminal_response, now, bytes);
        }
    }

    fn onTerminalSize(_: c.GhosttyTerminal, userdata: ?*anyopaque, out: [*c]c.GhosttySizeReportSize) callconv(.c) bool {
        const self: *Session = @ptrCast(@alignCast(userdata orelse return false));
        const store = self.graphics_store orelse return false;
        if (out == null or !store.scanner.limits.enabled) return false;
        out[0] = .{
            .rows = self.rows,
            .columns = self.cols,
            .cell_width = store.cell_w,
            .cell_height = store.cell_h,
        };
        return true;
    }

    fn onTitleChanged(term: c.GhosttyTerminal, userdata: ?*anyopaque) callconv(.c) void {
        const self: *Session = @ptrCast(@alignCast(userdata orelse return));
        var s: c.GhosttyString = .{ .ptr = null, .len = 0 };
        if (c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_TITLE, @ptrCast(&s)) == c.GHOSTTY_SUCCESS) {
            if (s.len > 0 and s.ptr != null) {
                self.applyExternalTitleUtf8(s.ptr[0..s.len]);
            }
        }
    }

    pub fn isValidLocalDirectory(path_utf8: []const u8) bool {
        if (path_utf8.len < 2 or path_utf8.len >= 500) return false;
        if (std.mem.startsWith(u8, path_utf8, "\\\\")) return false; // Never guess/probe remote UNC automatically
        var wbuf: [512:0]u16 = undefined;
        const wlen = std.unicode.utf8ToUtf16Le(&wbuf, path_utf8) catch return false;
        wbuf[wlen] = 0;
        const attr = win32.GetFileAttributesW(@ptrCast(&wbuf));
        return attr != win32.INVALID_FILE_ATTRIBUTES and (attr & win32.FILE_ATTRIBUTE_DIRECTORY) != 0;
    }

    pub fn parseLocalDirectoryFromOsc(raw: []const u8, out_buf: *[512]u8) ?[]const u8 {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return null;

        var path_raw = trimmed;
        if (std.ascii.startsWithIgnoreCase(trimmed, "file://")) {
            const after_scheme = trimmed["file://".len..];
            const slash_idx = std.mem.indexOfScalar(u8, after_scheme, '/') orelse return null;
            const host = after_scheme[0..slash_idx];
            if (host.len != 0 and !std.ascii.eqlIgnoreCase(host, "localhost")) {
                return null; // Refuse non-local host URIs cleanly without cross-env guessing
            }
            path_raw = after_scheme[slash_idx..];
            if (path_raw.len >= 3 and path_raw[0] == '/' and std.ascii.isAlphabetic(path_raw[1]) and path_raw[2] == ':') {
                path_raw = path_raw[1..];
            }
        }

        // Reject control characters or UNC/POSIX paths not rooted at a Windows drive letter
        if (path_raw.len < 2 or !std.ascii.isAlphabetic(path_raw[0]) or path_raw[1] != ':') return null;
        if (path_raw.len >= out_buf.len) return null;

        var out_len: usize = 0;
        var i: usize = 0;
        while (i < path_raw.len and out_len + 1 < out_buf.len) {
            const b = path_raw[i];
            if (b < 0x20 or b == 0x7F) return null;
            if (b == '%' and i + 2 < path_raw.len) {
                const hi = std.fmt.parseInt(u8, path_raw[i + 1 .. i + 3], 16) catch null;
                if (hi) |decoded| {
                    if (decoded < 0x20 or decoded == 0x7F) return null;
                    out_buf[out_len] = if (decoded == '/') '\\' else decoded;
                    out_len += 1;
                    i += 3;
                    continue;
                }
            }
            out_buf[out_len] = if (b == '/') '\\' else b;
            out_len += 1;
            i += 1;
        }
        out_buf[out_len] = 0;
        const candidate = out_buf[0..out_len];
        if (!std.unicode.utf8ValidateSlice(candidate)) return null;
        if (!isValidLocalDirectory(candidate)) return null;
        return candidate;
    }

    pub fn parseOscDirectoryForEnv(
        raw: []const u8,
        env_kind: env_classify.EnvironmentKind,
        out_buf: *[512]u8,
    ) ?struct { path: []const u8, kind: CwdKind, source: []const u8 } {
        if (parseLocalDirectoryFromOsc(raw, out_buf)) |local_p| {
            return .{ .path = local_p, .kind = .windows_local, .source = "osc7-windows" };
        }
        if (!env_kind.prefersPosixPaths()) return null;

        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return null;
        var path_raw = trimmed;
        if (std.ascii.startsWithIgnoreCase(trimmed, "file://")) {
            const after_scheme = trimmed["file://".len..];
            const slash_idx = std.mem.indexOfScalar(u8, after_scheme, '/') orelse return null;
            const host = after_scheme[0..slash_idx];
            if (host.len != 0 and !std.ascii.eqlIgnoreCase(host, "localhost")) {
                return null;
            }
            path_raw = after_scheme[slash_idx..];
        }
        if (path_raw.len == 0 or path_raw[0] != '/') return null;
        if (path_raw.len >= out_buf.len) return null;

        var out_len: usize = 0;
        var i: usize = 0;
        while (i < path_raw.len and out_len + 1 < out_buf.len) {
            const b = path_raw[i];
            if (b < 0x20 or b == 0x7F) return null;
            if (b == '%' and i + 2 < path_raw.len) {
                const hi = std.fmt.parseInt(u8, path_raw[i + 1 .. i + 3], 16) catch null;
                if (hi) |decoded| {
                    if (decoded < 0x20 or decoded == 0x7F) return null;
                    out_buf[out_len] = decoded;
                    out_len += 1;
                    i += 3;
                    continue;
                }
            }
            out_buf[out_len] = b;
            out_len += 1;
            i += 1;
        }
        if (out_len == 0) return null;
        const p = out_buf[0..out_len];
        if (!std.unicode.utf8ValidateSlice(p)) return null;
        const k = classifyCwdKind(p);
        if (k == .unknown) return null;
        return .{
            .path = p,
            .kind = k,
            .source = if (k == .wsl_mount) "osc7-wsl" else "osc7-posix",
        };
    }

    fn onPwdChanged(term: c.GhosttyTerminal, userdata: ?*anyopaque) callconv(.c) void {
        const self: *Session = @ptrCast(@alignCast(userdata orelse return));
        var s: c.GhosttyString = .{ .ptr = null, .len = 0 };
        if (c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_PWD, @ptrCast(&s)) == c.GHOSTTY_SUCCESS) {
            if (s.len > 0 and s.ptr != null) {
                var tmp: [512]u8 = undefined;
                if (parseOscDirectoryForEnv(s.ptr[0..s.len], self.env_info.kind, &tmp)) |parsed| {
                    schema.setSlice(&self.tracked_cwd_buf, &self.tracked_cwd_len, parsed.path);
                    self.tracked_cwd_kind = parsed.kind;
                    self.tracked_cwd_source = parsed.source;
                }
            } else {
                self.tracked_cwd_len = 0;
                self.tracked_cwd_kind = .unknown;
                self.tracked_cwd_source = "none";
            }
        }
    }

    fn onSemanticPrompt(_: c.GhosttyTerminal, userdata: ?*anyopaque, event: [*c]const c.GhosttyTerminalSemanticPrompt) callconv(.c) void {
        const self: *Session = @ptrCast(@alignCast(userdata orelse return));
        if (event == null or !self.cfg.shell_integration_enabled) return;
        if (terminalIsAlternateScreen(self.term)) return;
        if (self.protocol_inspector) |inspector| {
            var now: i64 = 0;
            _ = win32.QueryPerformanceCounter(&now);
            inspector.noteSemanticPrompt(self.id, now);
        }
        const ev: *const c.GhosttyTerminalSemanticPrompt = @ptrCast(event);
        if (self.commands) |history| {
            if (self.cfg.shell_integration_command_text) {
                history.onEvent(self.term, self.id, ev, self.tracked_cwd_buf[0..self.tracked_cwd_len]);
            } else {
                var without_command_text = ev.*;
                without_command_text.command.ptr = null;
                without_command_text.command.len = 0;
                history.onEvent(self.term, self.id, &without_command_text, self.tracked_cwd_buf[0..self.tracked_cwd_len]);
            }
        }
    }

    fn onTerminalReset(_: c.GhosttyTerminal, userdata: ?*anyopaque) callconv(.c) void {
        const self: *Session = @ptrCast(@alignCast(userdata orelse return));
        self.bookmarks.reset();
        if (self.commands) |history| history.reset();
        if (self.search) |*search| search.clear();
        self.search_dirty.store(false, .release);
        self.tracked_cwd_len = 0;
        self.tracked_cwd_kind = .unknown;
        self.tracked_cwd_source = "none";
    }

    fn onBell(_: c.GhosttyTerminal, userdata: ?*anyopaque) callconv(.c) void {
        const self: *Session = @ptrCast(@alignCast(userdata orelse return));
        _ = self.bell_counter.fetchAdd(1, .release);
        self.postCoalescedVtWake();
    }
};
