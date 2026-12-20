const std = @import("std");
const win32 = @import("win32.zig");
const schema = @import("../config/schema.zig");
const layout = @import("../session/layout.zig");
const manager = @import("../session/manager.zig");
const WindowBtn = @import("../render/renderer.zig").WindowBtn;

pub const CURSOR_TIMER_ID: usize = 1;

pub const GridPos = struct {
    col: u16,
    row: u16,
    in_grid: bool,
};

pub fn dipToPx(dpi: u32, dip: i32) i32 {
    return @divTrunc(dip * @as(i32, @intCast(@max(96, dpi))) + 48, 96);
}

pub fn titleBarPx(dpi: u32, cfg: *const schema.Config) i32 {
    if (!cfg.showTitleBar()) return 0;
    return @max(18, dipToPx(dpi, cfg.title_bar_height));
}

pub fn tabStripPx(dpi: u32, cfg: *const schema.Config, tab_count: usize, runtime_tab_bar_hidden: bool) i32 {
    if (!cfg.showTabBar(tab_count, runtime_tab_bar_hidden)) return 0;
    return switch (cfg.effectiveTabPlacement()) {
        .titlebar => 0, // lives inside titleBarPx
        .top, .bottom => @max(18, dipToPx(dpi, cfg.tab_strip_height)),
    };
}

pub fn contentRectPx(
    dpi: u32,
    client_w: u32,
    client_h: u32,
    cfg: *const schema.Config,
    tab_count: usize,
    runtime_tab_bar_hidden: bool,
) layout.RectI {
    const cw: i32 = @max(1, @as(i32, @intCast(client_w)));
    const ch: i32 = @max(1, @as(i32, @intCast(client_h)));
    const tb = titleBarPx(dpi, cfg);
    const strip = tabStripPx(dpi, cfg, tab_count, runtime_tab_bar_hidden);
    const plc = cfg.effectiveTabPlacement();
    const top_strip: i32 = if (plc == .top) strip else 0;
    const bot_strip: i32 = if (plc == .bottom) strip else 0;
    return .{
        .x = 0,
        .y = tb + top_strip,
        .w = cw,
        .h = @max(1, ch - tb - top_strip - bot_strip),
    };
}

pub fn computeTabBarLayout(
    dpi: u32,
    client_w: u32,
    client_h: u32,
    cfg: *const schema.Config,
    tabs: []manager.Tab,
    active_tab_id: u64,
    runtime_tab_bar_hidden: bool,
) ?layout.RectI {
    for (tabs) |*t| {
        t.tab_rect = .{};
        t.close_rect = .{};
    }
    if (!cfg.showTabBar(tabs.len, runtime_tab_bar_hidden) or tabs.len == 0) return null;

    const fw: i32 = @max(1, @as(i32, @intCast(client_w)));
    const fh: i32 = @max(1, @as(i32, @intCast(client_h)));
    const tb = titleBarPx(dpi, cfg);
    const plc = cfg.effectiveTabPlacement();

    const strip_rect: layout.RectI = switch (plc) {
        .titlebar => blk: {
            const bw = btnWidthPx(dpi);
            const rm = btnRightMarginPx(dpi);
            const drag_reserve = dipToPx(dpi, 44);
            const x0 = if (cfg.control_placement == .left) rm + bw * 3 + dipToPx(dpi, 8) else dipToPx(dpi, 6);
            const x1 = if (cfg.control_placement == .left) fw - drag_reserve else fw - rm - bw * 3 - drag_reserve;
            if (x1 <= x0 + dipToPx(dpi, 36)) {
                break :blk .{ .x = x0, .y = 0, .w = @max(1, x1 - x0), .h = tb };
            }
            break :blk .{ .x = x0, .y = 0, .w = x1 - x0, .h = tb };
        },
        .top => .{
            .x = 0,
            .y = tb,
            .w = fw,
            .h = @max(18, dipToPx(dpi, cfg.tab_strip_height)),
        },
        .bottom => blk: {
            const sh = @max(18, dipToPx(dpi, cfg.tab_strip_height));
            break :blk .{ .x = 0, .y = @max(tb, fh - sh), .w = fw, .h = sh };
        },
    };

    const margin_x = dipToPx(dpi, 4);
    const gap_x = dipToPx(dpi, 3);
    const avail_w = @max(24, strip_rect.w - margin_x * 2);
    const n_i: i32 = @intCast(tabs.len);
    const total_gaps = @max(0, (n_i - 1) * gap_x);
    const max_tw = @max(48, dipToPx(dpi, cfg.tab_max_width));
    const min_tw = dipToPx(dpi, 44);
    const equal_w = @divFloor(@max(min_tw, avail_w - total_gaps), n_i);
    const tab_w = std.math.clamp(equal_w, min_tw, max_tw);
    const cap_visible: usize = @max(1, @as(usize, @intCast(@divFloor(avail_w + gap_x, tab_w + gap_x))));

    var active_idx: usize = 0;
    for (tabs, 0..) |t, i| {
        if (t.id == active_tab_id) {
            active_idx = i;
            break;
        }
    }
    var first_idx: usize = 0;
    if (tabs.len > cap_visible and active_idx >= cap_visible) {
        first_idx = @min(tabs.len - cap_visible, active_idx - cap_visible + 1);
    }

    const close_sz = dipToPx(dpi, 12);
    const pad_v = dipToPx(dpi, 3);
    const tab_h = @max(14, strip_rect.h - pad_v * 2);
    const tab_y = strip_rect.y + @divFloor(strip_rect.h - tab_h, 2);

    var cur_x = strip_rect.x + margin_x;
    var i = first_idx;
    while (i < tabs.len and cur_x + min_tw <= strip_rect.right() - margin_x) : (i += 1) {
        const w = @min(tab_w, strip_rect.right() - margin_x - cur_x);
        tabs[i].tab_rect = .{ .x = cur_x, .y = tab_y, .w = w, .h = tab_h };
        if (w >= dipToPx(dpi, 68)) {
            tabs[i].close_rect = .{
                .x = cur_x + w - close_sz - dipToPx(dpi, 5),
                .y = tab_y + @divFloor(tab_h - close_sz, 2),
                .w = close_sz,
                .h = close_sz,
            };
        }
        cur_x += w + gap_x;
    }

    return strip_rect;
}

pub fn leafPxToGrid(leaf: *const layout.Leaf, cell_w: i32, cell_h: i32, px: i32, py: i32) GridPos {
    const cw = @max(1, cell_w);
    const ch = @max(1, cell_h);
    const in_grid = leaf.rect.contains(px, py);
    const rel_x = @max(0, px - leaf.grid_x);
    const rel_y = @max(0, py - leaf.grid_y);
    const col: u16 = @intCast(@min(@as(i32, @max(1, leaf.grid_cols) - 1), @divFloor(rel_x, cw)));
    const row: u16 = @intCast(@min(@as(i32, @max(1, leaf.grid_rows) - 1), @divFloor(rel_y, ch)));
    return .{ .col = col, .row = row, .in_grid = in_grid };
}

pub fn btnWidthPx(dpi: u32) i32 {
    return dipToPx(dpi, 34);
}

pub fn btnRightMarginPx(dpi: u32) i32 {
    return dipToPx(dpi, 6);
}

pub fn hitTestButton(dpi: u32, client_w: u32, cfg: *const schema.Config, cx: i32, cy: i32) WindowBtn {
    if (!cfg.showTitleBar()) return .none;
    const tb = titleBarPx(dpi, cfg);
    if (cy < 0 or cy >= tb) return .none;
    const bw = btnWidthPx(dpi);
    const rm = btnRightMarginPx(dpi);
    const left_edge: i32 = if (cfg.control_placement == .left)
        rm
    else
        @as(i32, @intCast(client_w)) - rm - bw * 3;
    const right_edge = left_edge + bw * 3;
    if (cx < left_edge or cx >= right_edge) return .none;
    const idx = @divFloor(cx - left_edge, bw);
    if (cfg.control_placement == .left) {
        return switch (idx) {
            0 => .close,
            1 => .min,
            2 => .max,
            else => .none,
        };
    }
    return switch (idx) {
        0 => .min,
        1 => .max,
        2 => .close,
        else => .none,
    };
}

pub fn clientPxToGrid(
    dpi: u32,
    cfg: *const schema.Config,
    cell_w: i32,
    cell_h: i32,
    cols: u16,
    rows: u16,
    px: i32,
    py: i32,
) GridPos {
    const pad_x = dipToPx(dpi, cfg.padding_x);
    const pad_y = dipToPx(dpi, cfg.padding_y);
    const gx0 = pad_x;
    const gy0 = titleBarPx(dpi, cfg) + pad_y;
    const cw = @max(1, cell_w);
    const ch = @max(1, cell_h);
    const in_grid = py >= titleBarPx(dpi, cfg);
    const rel_x = @max(0, px - gx0);
    const rel_y = @max(0, py - gy0);
    const col: u16 = @intCast(@min(@as(i32, @max(1, cols) - 1), @divFloor(rel_x, cw)));
    const row: u16 = @intCast(@min(@as(i32, @max(1, rows) - 1), @divFloor(rel_y, ch)));
    return .{ .col = col, .row = row, .in_grid = in_grid };
}

pub fn computeGridDimensions(
    dpi: u32,
    client_w: u32,
    client_h: u32,
    cfg: *const schema.Config,
    cell_w: i32,
    cell_h: i32,
) struct { cols: u16, rows: u16 } {
    const pad_x = dipToPx(dpi, cfg.padding_x);
    const pad_y = dipToPx(dpi, cfg.padding_y);
    const tb = titleBarPx(dpi, cfg);
    const avail_w = @max(1, @as(i32, @intCast(client_w)) - pad_x * 2);
    const avail_h = @max(1, @as(i32, @intCast(client_h)) - tb - pad_y * 2);
    const cw = @max(1, cell_w);
    const ch = @max(1, cell_h);
    return .{
        .cols = @intCast(@max(10, @min(500, @divFloor(avail_w, cw)))),
        .rows = @intCast(@max(4, @min(200, @divFloor(avail_h, ch)))),
    };
}

pub fn registerAndCreateWindow(
    comptime Handler: type,
    handler: *Handler,
    cfg: *const schema.Config,
    initial_title_utf8: []const u8,
) !struct { hwnd: win32.HWND, dpi: u32, client_w: u32, client_h: u32 } {
    const hinst = win32.GetModuleHandleW(null);
    const cls_name = std.unicode.utf8ToUtf16LeStringLiteral("FanoAppWindowClass");

    var title_buf: [256]u8 = undefined;
    const t_len = @min(initial_title_utf8.len, title_buf.len - 1);
    if (t_len > 0) @memcpy(title_buf[0..t_len], initial_title_utf8[0..t_len]);
    title_buf[t_len] = 0;

    var wtitle_buf: [256:0]u16 = undefined;
    const wt_len = std.unicode.utf8ToUtf16Le(&wtitle_buf, title_buf[0..t_len]) catch 0;
    wtitle_buf[wt_len] = 0;

    const wc: win32.WNDCLASSEXW = .{
        .style = win32.CS_DBLCLKS,
        .lpfnWndProc = WindowProc(Handler).wndProc,
        .hInstance = hinst,
        .hIcon = win32.LoadImageW(hinst, @ptrFromInt(win32.FANO_ICON_RESOURCE_ID), win32.IMAGE_ICON, 32, 32, win32.LR_SHARED),
        .hCursor = win32.LoadCursorW(null, win32.IDC_ARROW),
        .lpszClassName = cls_name,
        .hIconSm = win32.LoadImageW(hinst, @ptrFromInt(win32.FANO_ICON_RESOURCE_ID), win32.IMAGE_ICON, 16, 16, win32.LR_SHARED),
    };
    if (win32.RegisterClassExW(&wc) == 0) return error.RegisterClassFailed;

    const px = cfg.pos_x orelse win32.CW_USEDEFAULT;
    const py = cfg.pos_y orelse win32.CW_USEDEFAULT;
    const hwnd = win32.CreateWindowExW(
        win32.WS_EX_NOREDIRECTIONBITMAP,
        cls_name,
        @ptrCast(&wtitle_buf),
        win32.WS_OVERLAPPEDWINDOW,
        px,
        py,
        cfg.width_dip,
        cfg.height_dip,
        null,
        null,
        hinst,
        null,
    ) orelse return error.CreateWindowFailed;

    _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, @bitCast(@intFromPtr(handler)));
    if (cfg.desktop_file_drop) {
        win32.DragAcceptFiles(hwnd, 1);
    }

    const actual_dpi = win32.GetDpiForWindow(hwnd);
    const dpi: u32 = if (actual_dpi >= 96) actual_dpi else 96;

    const scaled_w = dipToPx(dpi, cfg.width_dip);
    const scaled_h = dipToPx(dpi, cfg.height_dip);
    _ = win32.SetWindowPos(
        hwnd,
        null,
        0,
        0,
        scaled_w,
        scaled_h,
        win32.SWP_NOMOVE | win32.SWP_NOZORDER | win32.SWP_NOACTIVATE | win32.SWP_FRAMECHANGED,
    );

    var crect: win32.RECT = undefined;
    _ = win32.GetClientRect(hwnd, &crect);
    const cw: u32 = @intCast(@max(1, crect.right - crect.left));
    const ch: u32 = @intCast(@max(1, crect.bottom - crect.top));

    return .{
        .hwnd = hwnd,
        .dpi = dpi,
        .client_w = cw,
        .client_h = ch,
    };
}

pub fn setWindowTitleUtf8(hwnd: win32.HWND, title_utf8: []const u8) void {
    if (hwnd == null) return;
    var wbuf: [256:0]u16 = undefined;
    const wlen = std.unicode.utf8ToUtf16Le(&wbuf, title_utf8) catch 0;
    wbuf[wlen] = 0;
    _ = win32.SetWindowTextW(hwnd, @ptrCast(&wbuf));
}

pub fn WindowProc(comptime Handler: type) type {
    return struct {
        fn getHandler(hwnd: win32.HWND) ?*Handler {
            const raw = win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA);
            if (raw == 0) return null;
            return @ptrFromInt(@as(usize, @bitCast(raw)));
        }

        pub fn wndProc(hwnd: win32.HWND, msg: win32.UINT, wparam: win32.WPARAM, lparam: win32.LPARAM) callconv(.winapi) win32.LRESULT {
            const app = getHandler(hwnd);

            switch (msg) {
                win32.WM_NCCREATE => return 1,
                win32.WM_NCPAINT => return 0,
                win32.WM_NCACTIVATE => return win32.DefWindowProcW(hwnd, msg, wparam, -1),
                win32.WM_ERASEBKGND => return 1,

                win32.WM_NCCALCSIZE => {
                    if (wparam != 0) {
                        const nccp: *win32.NCCALCSIZE_PARAMS = @ptrFromInt(@as(usize, @bitCast(lparam)));
                        if (win32.IsZoomed(hwnd) != 0) {
                            const mon = w32MonitorFromWindow(hwnd);
                            var mi: win32.MONITORINFO = .{};
                            if (win32.GetMonitorInfoW(mon, &mi) != 0) {
                                nccp.rgrc[0] = mi.rcWork;
                            }
                        }
                        return 0;
                    }
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                },

                win32.WM_NCHITTEST => {
                    if (app) |self| {
                        const sx: i32 = @as(i16, @truncate(lparam & 0xFFFF));
                        const sy: i32 = @as(i16, @truncate((lparam >> 16) & 0xFFFF));

                        var wr: win32.RECT = undefined;
                        _ = win32.GetWindowRect(hwnd, &wr);
                        const border: i32 = dipToPx(self.dpi, 6);
                        const zoomed = (win32.IsZoomed(hwnd) != 0);

                        if (!zoomed and !self.is_fullscreen) {
                            const on_left = sx < wr.left + border;
                            const on_right = sx >= wr.right - border;
                            const on_top = sy < wr.top + border;
                            const on_bottom = sy >= wr.bottom - border;
                            if (on_top and on_left) return win32.HTTOPLEFT;
                            if (on_top and on_right) return win32.HTTOPRIGHT;
                            if (on_bottom and on_left) return win32.HTBOTTOMLEFT;
                            if (on_bottom and on_right) return win32.HTBOTTOMRIGHT;
                            if (on_left) return win32.HTLEFT;
                            if (on_right) return win32.HTRIGHT;
                            if (on_top) return win32.HTTOP;
                            if (on_bottom) return win32.HTBOTTOM;
                        }

                        var pt: win32.POINT = .{ .x = sx, .y = sy };
                        _ = win32.ScreenToClient(hwnd, &pt);
                        const btn = hitTestButton(self.dpi, self.client_w, &self.cfg, pt.x, pt.y);
                        switch (btn) {
                            .min => return win32.HTMINBUTTON,
                            .max => return win32.HTMAXBUTTON,
                            .close => return win32.HTCLOSE,
                            .none => {},
                        }
                        if (pt.y >= 0 and pt.y < titleBarPx(self.dpi, &self.cfg)) {
                            if (self.isPointInTitlebarTabs(pt.x, pt.y)) return win32.HTCLIENT;
                            return win32.HTCAPTION;
                        }
                        return win32.HTCLIENT;
                    }
                    return win32.HTCLIENT;
                },

                win32.WM_NCMOUSEMOVE => {
                    if (app) |self| {
                        const sx: i32 = @as(i16, @truncate(lparam & 0xFFFF));
                        const sy: i32 = @as(i16, @truncate((lparam >> 16) & 0xFFFF));
                        self.onNcMouseMove(hwnd, sx, sy);
                    }
                    // Intentional: prevent DefWindowProcW from painting stock DWM caption glow on custom chrome
                    return 0;
                },

                win32.WM_NCMOUSELEAVE => {
                    if (app) |self| self.onNcMouseLeave(hwnd);
                    return 0;
                },

                win32.WM_NCLBUTTONDOWN => {
                    if (app) |self| {
                        const btn: WindowBtn = switch (wparam) {
                            win32.HTMINBUTTON => .min,
                            win32.HTMAXBUTTON => .max,
                            win32.HTCLOSE => .close,
                            else => .none,
                        };
                        if (btn != .none) {
                            self.onNcButtonDown(btn);
                            return 0;
                        }
                    }
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                },

                win32.WM_NCLBUTTONUP => {
                    if (app) |self| {
                        const btn: WindowBtn = switch (wparam) {
                            win32.HTMINBUTTON => .min,
                            win32.HTMAXBUTTON => .max,
                            win32.HTCLOSE => .close,
                            else => .none,
                        };
                        if (self.onNcButtonUp(hwnd, btn)) return 0;
                    }
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                },

                win32.WM_NCRBUTTONUP => {
                    if (wparam == win32.HTCAPTION) {
                        const sx: i32 = @as(i16, @truncate(lparam & 0xFFFF));
                        const sy: i32 = @as(i16, @truncate((lparam >> 16) & 0xFFFF));
                        const menu = win32.GetSystemMenu(hwnd, 0);
                        if (menu != null) {
                            const cmd = win32.TrackPopupMenu(menu, win32.TPM_LEFTALIGN | win32.TPM_RETURNCMD, sx, sy, 0, hwnd, null);
                            if (cmd != 0) {
                                _ = win32.PostMessageW(hwnd, win32.WM_SYSCOMMAND, @intCast(cmd), 0);
                            }
                        }
                        return 0;
                    }
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                },

                win32.WM_ENTERSIZEMOVE => {
                    if (app) |self| self.in_size_move = true;
                    return 0;
                },

                win32.WM_EXITSIZEMOVE => {
                    if (app) |self| self.onExitSizeMove();
                    return 0;
                },

                win32.WM_SIZE => {
                    if (app) |self| {
                        const new_w: u32 = @max(1, @as(u32, @intCast(lparam & 0xFFFF)));
                        const new_h: u32 = @max(1, @as(u32, @intCast((lparam >> 16) & 0xFFFF)));
                        self.onSize(hwnd, wparam == win32.SIZE_MINIMIZED, new_w, new_h);
                    }
                    return 0;
                },

                win32.WM_DPICHANGED => {
                    if (app) |self| {
                        const new_dpi: u32 = @intCast(wparam & 0xFFFF);
                        const suggested: *const win32.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
                        self.onDpiChanged(hwnd, new_dpi, suggested);
                    }
                    return 0;
                },

                win32.WM_ACTIVATE => {
                    if (app) |self| {
                        const active_state: u16 = @truncate(wparam & 0xFFFF);
                        self.onActivate(hwnd, active_state != win32.WA_INACTIVE);
                    }
                    return 0;
                },

                win32.WM_SETTINGCHANGE => {
                    if (app) |self| self.onSettingChange(hwnd);
                    return 0;
                },

                win32.WM_SETCURSOR => {
                    if (app) |self| {
                        if ((lparam & 0xFFFF) == win32.HTCLIENT and self.onSetCursor(hwnd)) {
                            return 1;
                        }
                    }
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                },

                win32.WM_USER_OCCLUSION => {
                    if (app) |self| self.onOcclusion(hwnd);
                    return 0;
                },

                win32.WM_USER_VT_WAKE => {
                    if (app) |self| {
                        const sid: u64 = @bitCast(lparam);
                        self.onVtWake(sid);
                    }
                    return 0;
                },

                win32.WM_USER_CHILD_EXIT => {
                    if (app) |self| {
                        const sid: u64 = @bitCast(lparam);
                        self.onChildExit(hwnd, sid, @intCast(wparam));
                    }
                    return 0;
                },

                win32.WM_TIMER => {
                    if (app) |self| {
                        self.onCursorTimer(hwnd, @intCast(wparam));
                    }
                    return 0;
                },

                win32.WM_KEYDOWN, win32.WM_SYSKEYDOWN => {
                    if (app) |self| {
                        const vk: u16 = @intCast(wparam & 0xFFFF);
                        const scan: u16 = @intCast((@as(usize, @bitCast(lparam)) >> 16) & 0xFF);
                        const extended = ((@as(usize, @bitCast(lparam)) >> 24) & 1) != 0;
                        const repeat = ((@as(usize, @bitCast(lparam)) >> 30) & 1) != 0;

                        if (msg == win32.WM_SYSKEYDOWN and vk == win32.VK_SPACE) {
                            return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                        }
                        if (vk == win32.VK_PROCESSKEY) {
                            return 0;
                        }

                        var next_msg: win32.MSG = undefined;
                        const dead_msg_id = if (msg == win32.WM_SYSKEYDOWN) win32.WM_SYSDEADCHAR else win32.WM_DEADCHAR;
                        if (win32.PeekMessageW(&next_msg, hwnd, dead_msg_id, dead_msg_id, win32.PM_REMOVE) != 0) {
                            return 0;
                        }

                        var units: [8]u16 = undefined;
                        var u_count: usize = 0;
                        const char_msg_id = if (msg == win32.WM_SYSKEYDOWN) win32.WM_SYSCHAR else win32.WM_CHAR;
                        while (u_count < units.len and win32.PeekMessageW(&next_msg, hwnd, char_msg_id, char_msg_id, win32.PM_REMOVE) != 0) {
                            units[u_count] = @intCast(next_msg.wParam & 0xFFFF);
                            u_count += 1;
                        }
                        if (vk == win32.VK_PACKET and u_count == 0) {
                            return 0;
                        }

                        self.onKeyDown(vk, scan, extended, repeat, units[0..u_count]);
                        return 0;
                    }
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                },

                win32.WM_KEYUP, win32.WM_SYSKEYUP => {
                    if (app) |self| {
                        const vk: u16 = @intCast(wparam & 0xFFFF);
                        const scan: u16 = @intCast((@as(usize, @bitCast(lparam)) >> 16) & 0xFF);
                        const extended = ((@as(usize, @bitCast(lparam)) >> 24) & 1) != 0;
                        self.onKeyUp(vk, scan, extended);
                        return 0;
                    }
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                },

                win32.WM_CHAR, win32.WM_SYSCHAR => {
                    if (app) |self| {
                        const unit: u16 = @intCast(wparam & 0xFFFF);
                        self.onChar(unit);
                    }
                    return 0;
                },

                win32.WM_IME_SETCONTEXT => {
                    const filtered = lparam & ~win32.ISC_SHOWUICOMPOSITIONWINDOW;
                    return win32.DefWindowProcW(hwnd, msg, wparam, filtered);
                },

                win32.WM_IME_STARTCOMPOSITION => {
                    if (app) |self| self.onImeStartComposition(hwnd);
                    return 0;
                },

                win32.WM_IME_COMPOSITION => {
                    if (app) |self| self.onImeComposition(hwnd, lparam);
                    return 0;
                },

                win32.WM_IME_ENDCOMPOSITION => {
                    if (app) |self| self.onImeEndComposition();
                    return 0;
                },

                win32.WM_LBUTTONDBLCLK => {
                    if (app) |self| {
                        const sx: i32 = @as(i16, @truncate(lparam & 0xFFFF));
                        const sy: i32 = @as(i16, @truncate((lparam >> 16) & 0xFFFF));
                        self.onLButtonDblClk(hwnd, sx, sy);
                    }
                    return 0;
                },

                win32.WM_CAPTURECHANGED => {
                    if (app) |self| self.onCaptureChanged();
                    return 0;
                },

                win32.WM_DROPFILES => {
                    if (app) |self| self.onDropFiles(hwnd, @ptrFromInt(wparam));
                    return 0;
                },

                win32.WM_LBUTTONDOWN => {
                    if (app) |self| {
                        const sx: i32 = @as(i16, @truncate(lparam & 0xFFFF));
                        const sy: i32 = @as(i16, @truncate((lparam >> 16) & 0xFFFF));
                        self.onLButtonDown(hwnd, sx, sy);
                    }
                    return 0;
                },

                win32.WM_MOUSEMOVE => {
                    if (app) |self| {
                        const sx: i32 = @as(i16, @truncate(lparam & 0xFFFF));
                        const sy: i32 = @as(i16, @truncate((lparam >> 16) & 0xFFFF));
                        self.onMouseMove(sx, sy, wparam);
                    }
                    return 0;
                },

                win32.WM_LBUTTONUP => {
                    if (app) |self| {
                        const sx: i32 = @as(i16, @truncate(lparam & 0xFFFF));
                        const sy: i32 = @as(i16, @truncate((lparam >> 16) & 0xFFFF));
                        self.onLButtonUp(sx, sy, wparam);
                    }
                    return 0;
                },

                win32.WM_RBUTTONDOWN => {
                    if (app) |self| {
                        const sx: i32 = @as(i16, @truncate(lparam & 0xFFFF));
                        const sy: i32 = @as(i16, @truncate((lparam >> 16) & 0xFFFF));
                        self.onRButtonDown(sx, sy);
                    }
                    return 0;
                },

                win32.WM_RBUTTONUP => {
                    if (app) |self| {
                        const sx: i32 = @as(i16, @truncate(lparam & 0xFFFF));
                        const sy: i32 = @as(i16, @truncate((lparam >> 16) & 0xFFFF));
                        self.onRButtonUp(sx, sy, wparam);
                    }
                    return 0;
                },

                win32.WM_MBUTTONDOWN => {
                    if (app) |self| {
                        const sx: i32 = @as(i16, @truncate(lparam & 0xFFFF));
                        const sy: i32 = @as(i16, @truncate((lparam >> 16) & 0xFFFF));
                        self.onMButtonDown(sx, sy);
                    }
                    return 0;
                },

                win32.WM_MBUTTONUP => {
                    if (app) |self| {
                        const sx: i32 = @as(i16, @truncate(lparam & 0xFFFF));
                        const sy: i32 = @as(i16, @truncate((lparam >> 16) & 0xFFFF));
                        self.onMButtonUp(sx, sy, wparam);
                    }
                    return 0;
                },

                win32.WM_MOUSEWHEEL => {
                    if (app) |self| {
                        const delta_i16: i16 = @bitCast(@as(u16, @truncate((wparam >> 16) & 0xFFFF)));
                        var pt: win32.POINT = .{
                            .x = @as(i16, @truncate(lparam & 0xFFFF)),
                            .y = @as(i16, @truncate((lparam >> 16) & 0xFFFF)),
                        };
                        _ = win32.ScreenToClient(hwnd, &pt);
                        self.onMouseWheel(pt.x, pt.y, delta_i16, wparam);
                    }
                    return 0;
                },

                win32.WM_PAINT => {
                    var ps: win32.PAINTSTRUCT = undefined;
                    _ = win32.BeginPaint(hwnd, &ps);
                    _ = win32.EndPaint(hwnd, &ps);
                    if (app) |self| self.onPaint();
                    return 0;
                },

                win32.WM_CLOSE => {
                    if (app) |self| {
                        if (!self.confirmWindowClose(hwnd)) return 0;
                        self.exit_requested.store(true, .release);
                    }
                    _ = win32.DestroyWindow(hwnd);
                    return 0;
                },

                win32.WM_DESTROY => {
                    if (app) |self| self.exit_requested.store(true, .release);
                    win32.PostQuitMessage(0);
                    return 0;
                },

                else => return win32.DefWindowProcW(hwnd, msg, wparam, lparam),
            }
        }
    };
}

fn w32MonitorFromWindow(hwnd: win32.HWND) win32.HMONITOR {
    return win32.MonitorFromWindow(hwnd, win32.MONITOR_DEFAULTTONEAREST);
}
