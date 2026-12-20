const std = @import("std");
const w = @import("../platform/win32.zig");
const playback = @import("replay.zig");
const capture = @import("capture.zig");
const renderer_mod = @import("../render/renderer.zig");
const bridge = @import("../render/bridge.zig");
const schema = @import("../config/schema.zig");

extern "user32" fn IsWindow(w.HWND) callconv(.winapi) w.BOOL;
const TimerId: usize = 41;
extern "kernel32" fn GetFileType(w.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn GetFileInformationByHandle(w.HANDLE, *@import("../terminal/output_export.zig").FileStamp) callconv(.winapi) w.BOOL;

fn readLocalRecording(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len == 0 or path.len > 32768 or std.mem.indexOfScalar(u8, path, 0) != null or std.mem.startsWith(u8, path, "\\\\") or std.mem.startsWith(u8, path, "//") or std.mem.indexOf(u8, path, "://") != null) return error.LocalRecordingRequired;
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
    defer allocator.free(wide);
    const handle = w.CreateFileW(wide, w.GENERIC_READ, w.FILE_SHARE_READ, null, w.OPEN_EXISTING, w.FILE_ATTRIBUTE_NORMAL | 0x00200000, null);
    if (handle == null or handle == @as(w.HANDLE, @ptrFromInt(std.math.maxInt(usize)))) return error.RecordingOpenFailed;
    defer _ = w.CloseHandle(handle);
    if (GetFileType(handle) != 1) return error.RegularRecordingRequired;
    var stamp: @import("../terminal/output_export.zig").FileStamp = undefined;
    if (GetFileInformationByHandle(handle, &stamp) == 0 or (stamp.attributes & (0x400 | 0x10)) != 0) return error.RegularRecordingRequired;
    const size = (@as(u64, stamp.size_high) << 32) | stamp.size_low;
    if (size < capture.HeaderBytes or size > capture.MaxFileBytes) return error.InvalidRecordingSize;
    const bytes = try allocator.alloc(u8, @intCast(size));
    errdefer {
        @memset(bytes, 0);
        allocator.free(bytes);
    }
    var offset: usize = 0;
    while (offset < bytes.len) {
        var got: u32 = 0;
        if (w.ReadFile(handle, bytes[offset..].ptr, @intCast(bytes.len - offset), &got, null) == 0 or got == 0) return error.RecordingReadFailed;
        offset += got;
    }
    var extra: [1]u8 = undefined;
    var got: u32 = 0;
    if (w.ReadFile(handle, &extra, 1, &got, null) == 0 or got != 0) return error.RecordingChanged;
    return bytes;
}

fn now() i64 {
    var value: i64 = 0;
    _ = w.QueryPerformanceCounter(&value);
    return value;
}

/// This window intentionally has no application/session dispatcher or terminal
/// input encoder. Only explicit local replay controls can mutate playback.
const Viewer = struct {
    player: playback.Playback,
    renderer: renderer_mod.Renderer,
    cfg: schema.Config,
    hwnd: w.HWND = null,
    width: u32 = 1080,
    height: u32 = 660,
    dpi: u32 = 96,
    timer: bool = false,
    failed: bool = false,
    needs_recovery: bool = false,
    retry_ms: u64 = 0,
    frames: u64 = 0,

    fn arm(self: *Viewer) !void {
        const active = self.player.playing or self.player.seeking != null or self.needs_recovery;
        if (active) {
            if (w.SetTimer(self.hwnd, TimerId, if (self.needs_recovery) 250 else 16, null) == 0) return error.TimerUnavailable;
            self.timer = true;
        } else {
            _ = w.KillTimer(self.hwnd, TimerId);
            self.timer = false;
        }
    }
    fn stopTimer(self: *Viewer) void {
        _ = w.KillTimer(self.hwnd, TimerId);
        self.timer = false;
    }
    fn recover(self: *Viewer) void {
        self.renderer.releaseFrameImages();
        if (self.renderer.gfx) |g| bridge.ce_gfx_destroy(g);
        self.renderer.gfx = null;
        self.renderer.glyph_atlas.clear(false);
        self.player.cache.has_synced = false;
        self.player.dirty = true;
        self.needs_recovery = true;
        self.retry_ms = w.GetTickCount64() + 250;
    }
    fn draw(self: *Viewer) !void {
        if (self.width == 0 or self.height == 0) return;
        if (self.renderer.gfx == null) {
            if (w.GetTickCount64() < self.retry_ms) return;
            self.renderer.initGfx(self.hwnd, self.width, self.height, self.dpi, &self.cfg) catch {
                self.needs_recovery = true;
                self.retry_ms = w.GetTickCount64() + 250;
                try self.arm();
                return;
            };
            self.needs_recovery = false;
            self.player.dirty = true;
        }
        const cw: u32 = @intCast(@max(1, self.renderer.metrics.cell_w));
        const ch: u32 = @intCast(@max(1, self.renderer.metrics.cell_h));
        const cols: u16 = @intCast(@min(self.player.cols, @max(1, (self.width -| 16) / cw)));
        const rows: u16 = @intCast(@min(@min(self.player.rows, @max(1, (self.height -| (ch * 3 + 20)) / ch)), playback.MaxVisibleCells / @as(u32, cols)));
        // Synchronizing after a window/font change is read-only for the engine.
        try self.renderer.syncGrid(self.player.source(cols, rows), &self.cfg, true, @intCast(self.player.wall_hz));
        self.player.dirty = false;
        const speed = playback.Speeds[self.player.speed];
        var status_buffer: [384]u8 = undefined;
        const status = try std.fmt.bufPrint(&status_buffer, "{s}  {d:.3}/{d:.3} s  record {d}/{d}  speed {d}/{d}x  grid {d}x{d}, view {d}x{d}{s}{s}", .{
            if (self.player.seeking != null) "SEEKING (Escape cancels)" else if (self.player.playing) "PLAY" else "PAUSED",
            @as(f64, @floatFromInt(self.player.positionTime())) / @as(f64, @floatFromInt(self.player.engine.replay.view.qpc_hz)),
            @as(f64, @floatFromInt(self.player.duration)) / @as(f64, @floatFromInt(self.player.engine.replay.view.qpc_hz)),
            self.player.index(),
            self.player.count(),
            speed.num,
            speed.den,
            self.player.cols,
            self.player.rows,
            cols,
            rows,
            if (cols < self.player.cols or rows < self.player.rows) " - viewport clipped" else "",
            if (self.player.engine.replay.view.truncated) " - truncated recording" else "",
        });
        const progress: f32 = if (self.player.duration != 0) @as(f32, @floatFromInt(self.player.positionTime())) / @as(f32, @floatFromInt(self.player.duration)) else if (self.player.count() == 0) 0 else @as(f32, @floatFromInt(self.player.index())) / @as(f32, @floatFromInt(self.player.count()));
        try self.renderer.buildReplayFrame(&self.cfg, &self.player.cache, self.width, self.height, self.dpi, status, progress);
        var a: i64 = 0;
        var b: i64 = 0;
        var d: i64 = 0;
        const hr = bridge.ce_gfx_render_and_present(self.renderer.gfx.?, self.renderer.instances.items.ptr, @intCast(self.renderer.instances.items.len), self.width, self.height, 1, &a, &b, &d);
        if (hr == w.DXGI_ERROR_DEVICE_REMOVED or hr == w.DXGI_ERROR_DEVICE_RESET) {
            self.recover();
            try self.arm();
            return;
        }
        if (hr < 0) return error.ReplayPresentFailed;
        self.frames += 1;
    }
    fn key(self: *Viewer, keycode: u32, ctrl: bool, repeat: bool) !void {
        if (repeat) return;
        const t = now();
        switch (keycode) {
            w.VK_SPACE => try self.player.toggle(t),
            w.VK_ESCAPE => self.player.cancel(t),
            w.VK_HOME => try self.player.restart(t),
            w.VK_END => try self.player.seek(self.player.count(), t),
            w.VK_RIGHT => _ = try self.player.step(t),
            w.VK_LEFT => try self.player.seek(self.player.index() -| 1, t),
            w.VK_PRIOR => try self.player.seek(self.player.index() -| 100, t),
            w.VK_NEXT => try self.player.seek(@min(self.player.count(), self.player.index() +| 100), t),
            w.VK_ADD, 0xbb => try self.player.setSpeed(self.player.speed + 1, t),
            w.VK_SUBTRACT, 0xbd => try self.player.setSpeed(self.player.speed -| 1, t),
            'W' => if (ctrl) {
                _ = w.PostMessageW(self.hwnd, w.WM_CLOSE, 0, 0);
                return;
            },
            else => return, // Explicit allowlist; never fall through to shell input.
        }
        _ = try self.player.tick(t, playback.MaxRecordsPerTick);
        try self.draw();
        try self.arm();
    }
    fn fail(self: *Viewer) void {
        self.failed = true;
        self.player.cancel(now());
        self.stopTimer();
        _ = w.PostMessageW(self.hwnd, w.WM_CLOSE, 0, 0);
    }
    fn procedure(hwnd: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT {
        const raw = w.GetWindowLongPtrW(hwnd, w.GWLP_USERDATA);
        const self: ?*Viewer = if (raw == 0) null else @ptrFromInt(@as(usize, @bitCast(raw)));
        if (self) |v| switch (msg) {
            w.WM_KEYDOWN => {
                v.key(@truncate(wp), (w.GetKeyState(w.VK_CONTROL) & @as(i16, @bitCast(@as(u16, 0x8000)))) != 0, (@as(usize, @bitCast(lp)) & (@as(usize, 1) << 30)) != 0) catch v.fail();
                return 0;
            },
            w.WM_CHAR, 0x0103, 0x0109, 0x0300, 0x0301, 0x0302, 0x0303 => return 0,
            w.WM_TIMER => {
                if (wp == TimerId and v.timer) {
                    _ = v.player.tick(now(), playback.MaxRecordsPerTick) catch {
                        v.fail();
                        return 0;
                    };
                    v.draw() catch v.fail();
                    v.arm() catch v.fail();
                }
                return 0;
            },
            w.WM_SIZE => {
                var rect: w.RECT = undefined;
                if (w.GetClientRect(hwnd, &rect) != 0) {
                    v.width = @intCast(@max(0, rect.right - rect.left));
                    v.height = @intCast(@max(0, rect.bottom - rect.top));
                }
                v.draw() catch v.fail();
                return 0;
            },
            w.WM_PAINT => {
                var ps: w.PAINTSTRUCT = undefined;
                _ = w.BeginPaint(hwnd, &ps);
                _ = w.EndPaint(hwnd, &ps);
                v.draw() catch v.fail();
                return 0;
            },
            w.WM_ERASEBKGND => return 1,
            w.WM_DPICHANGED => {
                v.dpi = @max(96, w.GetDpiForWindow(hwnd));
                v.recover();
                v.retry_ms = 0;
                v.draw() catch v.fail();
                return 0;
            },
            w.WM_CLOSE => {
                v.player.cancel(now());
                v.stopTimer();
                _ = w.DestroyWindow(hwnd);
                return 0;
            },
            w.WM_DESTROY => {
                v.stopTimer();
                _ = w.SetWindowLongPtrW(hwnd, w.GWLP_USERDATA, 0);
                w.PostQuitMessage(0);
                return 0;
            },
            else => {},
        };
        return w.DefWindowProcW(hwnd, msg, wp, lp);
    }
    fn smoke(self: *Viewer) !void {
        try self.draw();
        const count = self.player.count();
        if (count > 0) {
            try self.key(w.VK_RIGHT, false, false);
            if (self.player.index() != 1) return error.StepMismatch;
        }
        const before = self.player.index();
        _ = procedure(self.hwnd, w.WM_CHAR, 'x', 0);
        try self.key('V', true, false); // Clipboard paste is not a replay command.
        if (self.player.index() != before) return error.InputWasNotIgnored;
        try self.player.seek(count, now());
        while (self.player.seeking != null) _ = try self.player.tick(now(), playback.MaxRecordsPerTick);
        try self.draw();
        try self.player.restart(now());
        if (self.player.index() != 0) return error.RestartMismatch;
        try self.player.seek(count, now());
        self.player.cancel(now());
        if (self.player.seeking != null or self.player.playing) return error.CancelMismatch;
        const original_cols = self.player.cols;
        const original_rows = self.player.rows;
        _ = w.SetWindowPos(self.hwnd, null, 0, 0, 640, 320, w.SWP_NOMOVE | w.SWP_NOZORDER | w.SWP_NOACTIVATE);
        if (self.player.cols != original_cols or self.player.rows != original_rows) return error.WindowResizeChangedRecording;
        self.recover();
        self.retry_ms = 0;
        if (comptime @import("../graphics/store.zig").available) {
            bridge.ce_gfx_test_fail_create(3);
            try self.draw();
            if (!self.needs_recovery or self.renderer.gfx != null or !self.timer) return error.FailedRecoveryNotDeferred;
            self.retry_ms = 0;
        }
        try self.draw();
        if (self.needs_recovery or self.renderer.gfx == null) return error.RecoveryMismatch;
        self.player.playing = true;
        try self.arm();
        if (!self.timer) return error.TimerMismatch;
        self.player.cancel(now());
        try self.arm();
        if (self.timer) return error.TimerNotCancelled;
    }
};

pub fn run(allocator: std.mem.Allocator, _: std.Io, path: []const u8, hidden: bool, selftest: bool) !u64 {
    var hz: i64 = 0;
    if (w.QueryPerformanceFrequency(&hz) == 0 or hz <= 0) return error.InvalidClock;
    var player = blk: {
        const bytes = try readLocalRecording(allocator, path);
        defer {
            @memset(bytes, 0);
            allocator.free(bytes);
        }
        break :blk try playback.Playback.init(allocator, bytes, @intCast(hz), now());
    };
    var transferred = false;
    errdefer if (!transferred) player.deinit();
    const render = try renderer_mod.Renderer.init(allocator);
    var cfg = schema.Config.initDefault();
    cfg.cursor_blink = false;
    cfg.graphics_enabled = false;
    cfg.backdrop_mode = .opaque_mode;
    var viewer: Viewer = .{ .player = player, .renderer = render, .cfg = cfg };
    transferred = true;
    defer viewer.player.deinit();
    defer viewer.renderer.deinit();
    // Ownership transferred above; errors from this point use viewer cleanup.
    const hinst = w.GetModuleHandleW(null);
    const name = std.unicode.utf8ToUtf16LeStringLiteral("FanoIsolatedReplay");
    const wc: w.WNDCLASSEXW = .{ .lpfnWndProc = Viewer.procedure, .hInstance = hinst, .hCursor = w.LoadCursorW(null, w.IDC_ARROW), .lpszClassName = name };
    if (w.RegisterClassExW(&wc) == 0 and w.GetLastError() != 1410) return error.ReplayWindowClass;
    viewer.hwnd = w.CreateWindowExW(w.WS_EX_NOREDIRECTIONBITMAP, name, std.unicode.utf8ToUtf16LeStringLiteral("Fano RECORDING - read only"), w.WS_OVERLAPPEDWINDOW, w.CW_USEDEFAULT, w.CW_USEDEFAULT, 1080, 660, null, null, hinst, null) orelse return error.ReplayWindowCreate;
    defer {
        if (IsWindow(viewer.hwnd) != 0) {
            _ = w.SetWindowLongPtrW(viewer.hwnd, w.GWLP_USERDATA, 0);
            viewer.stopTimer();
            _ = w.DestroyWindow(viewer.hwnd);
        }
    }
    _ = w.SetWindowLongPtrW(viewer.hwnd, w.GWLP_USERDATA, @bitCast(@intFromPtr(&viewer)));
    viewer.dpi = @max(96, w.GetDpiForWindow(viewer.hwnd));
    var rect: w.RECT = undefined;
    _ = w.GetClientRect(viewer.hwnd, &rect);
    viewer.width = @intCast(@max(1, rect.right));
    viewer.height = @intCast(@max(1, rect.bottom));
    if (!hidden) _ = w.ShowWindow(viewer.hwnd, w.SW_SHOW);
    try viewer.draw();
    if (selftest) {
        try viewer.smoke();
        return viewer.frames;
    }
    var message: w.MSG = undefined;
    while (w.GetMessageW(&message, null, 0, 0) > 0) {
        _ = w.TranslateMessage(&message);
        _ = w.DispatchMessageW(&message);
    }
    if (viewer.failed) return error.ReplayViewerStopped;
    return viewer.frames;
}
