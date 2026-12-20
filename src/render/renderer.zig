const std = @import("std");
const builtin = @import("builtin");
const c = @import("ghostty");
const shaders = @import("shaders");
const w32 = @import("../platform/win32.zig");
const schema = @import("../config/schema.zig");
const atlas_mod = @import("atlas.zig");
const bridge = @import("bridge.zig");
const cache_mod = @import("cache.zig");
const layout = @import("../session/layout.zig");
const Session = @import("../terminal/session.zig").Session;
const ActivityState = @import("../terminal/session.zig").ActivityState;
const command_history = @import("../terminal/commands.zig");
const graphics = @import("../graphics/store.zig");

pub const ATLAS_SIZE: u32 = 2048;
pub const MAX_INSTANCES: u32 = 65536;

pub const WindowBtn = enum {
    none,
    min,
    max,
    close,
};

pub const VisiblePane = struct {
    sess: *Session,
    leaf: layout.Leaf,
    is_focused: bool,
};

pub const CommandMarkerKind = enum { running, success, failure, unknown };

pub const CommandMarkerRect = struct { x: f32, y: f32, w: f32, h: f32 };

pub const CommandMarkerGeometry = struct {
    rects: [9]CommandMarkerRect = undefined,
    len: usize = 0,

    fn add(self: *CommandMarkerGeometry, x: f32, y: f32, w: f32, h: f32, unit: f32) void {
        self.rects[self.len] = .{ .x = x * unit, .y = y * unit, .w = w * unit, .h = h * unit };
        self.len += 1;
    }
};

/// Pixel-grid shapes keep status distinguishable without depending on color.
pub fn commandMarkerGeometry(kind: CommandMarkerKind, x: f32, y: f32, unit: f32) CommandMarkerGeometry {
    var geometry: CommandMarkerGeometry = .{};
    switch (kind) {
        .running => {
            geometry.add(x + 2, y, 1, 1, unit);
            geometry.add(x + 1, y + 1, 1, 1, unit);
            geometry.add(x + 3, y + 1, 1, 1, unit);
            geometry.add(x, y + 2, 1, 1, unit);
            geometry.add(x + 4, y + 2, 1, 1, unit);
            geometry.add(x + 1, y + 3, 1, 1, unit);
            geometry.add(x + 3, y + 3, 1, 1, unit);
            geometry.add(x + 2, y + 4, 1, 1, unit);
        },
        .success => {
            geometry.add(x + 2, y, 1, 1, unit);
            geometry.add(x + 1, y + 1, 3, 1, unit);
            geometry.add(x, y + 2, 5, 1, unit);
            geometry.add(x + 1, y + 3, 3, 1, unit);
            geometry.add(x + 2, y + 4, 1, 1, unit);
        },
        .failure => {
            geometry.add(x, y, 1, 1, unit);
            geometry.add(x + 4, y, 1, 1, unit);
            geometry.add(x + 1, y + 1, 1, 1, unit);
            geometry.add(x + 3, y + 1, 1, 1, unit);
            geometry.add(x + 2, y + 2, 1, 1, unit);
            geometry.add(x + 1, y + 3, 1, 1, unit);
            geometry.add(x + 3, y + 3, 1, 1, unit);
            geometry.add(x, y + 4, 1, 1, unit);
            geometry.add(x + 4, y + 4, 1, 1, unit);
        },
        .unknown => geometry.add(x, y + 2, 5, 1, unit),
    }
    return geometry;
}

const CommandMarkerPoint = struct { viewport_row: u16, kind: CommandMarkerKind };

fn commandMarkerKind(record: *const command_history.Record) ?CommandMarkerKind {
    return switch (record.state) {
        .running => .running,
        .complete => if (!record.has_exit_status) .unknown else if (record.exit_status == 0) .success else .failure,
        .interrupted => .unknown,
        .prompt, .input => null,
    };
}

fn terminalIsAlternateScreenLocked(terminal: c.GhosttyTerminal) bool {
    if (terminal == null) return false;
    inline for (.{
        c.GHOSTTY_MODE_ALT_SCREEN_LEGACY,
        c.GHOSTTY_MODE_ALT_SCREEN,
        c.GHOSTTY_MODE_ALT_SCREEN_SAVE_CURSOR_CLEAR_ENTER,
    }) |mode| {
        var value: c.GhosttyTerminalModeConfig = .{ .mode = mode, .value = false };
        if (c.ghostty_terminal_get(terminal, c.GHOSTTY_TERMINAL_DATA_MODE, &value) == c.GHOSTTY_SUCCESS and value.value) return true;
    }
    return false;
}

pub const DividerDrawItem = struct {
    split_id: u64,
    rect: layout.RectI,
};

pub const TabDrawItem = struct {
    tab_id: u64,
    rect: layout.RectI,
    close_rect: layout.RectI,
    title_utf8: []const u8,
    is_active: bool,
    is_hovered: bool,
    close_hovered: bool,
    activity: ActivityState,
};

pub fn rgba(r: u8, g: u8, b: u8, a: u8) u32 {
    return @as(u32, r) | (@as(u32, g) << 8) | (@as(u32, b) << 16) | (@as(u32, a) << 24);
}

fn rgbToU32(rgb: c.GhosttyColorRgb, a: u8) u32 {
    return rgba(rgb.r, rgb.g, rgb.b, a);
}

fn resolveStyleColor(sc: c.GhosttyStyleColor, default_rgb: c.GhosttyColorRgb, palette: *const [256]c.GhosttyColorRgb) c.GhosttyColorRgb {
    return switch (sc.tag) {
        c.GHOSTTY_STYLE_COLOR_PALETTE => palette.*[sc.value.palette],
        c.GHOSTTY_STYLE_COLOR_RGB => sc.value.rgb,
        else => default_rgb,
    };
}

pub const SearchOverlayParams = struct {
    visible: bool = false,
    query_utf8: []const u8 = "",
    case_sensitive: bool = false,
    use_regex: bool = false,
    scope: schema.search_engine.SearchScope = .pane,
    current_one_based: usize = 0,
    total_matches: usize = 0,
    truncated: bool = false,
    has_error: bool = false,
    error_utf8: []const u8 = "",
};

pub const SearchBarRects = struct {
    visible: bool = false,
    box: layout.RectI = .{},
    case_btn: layout.RectI = .{},
    regex_btn: layout.RectI = .{},
    scope_btn: layout.RectI = .{},
    prev_btn: layout.RectI = .{},
    next_btn: layout.RectI = .{},
    close_btn: layout.RectI = .{},
};

pub const ModalItemDraw = struct {
    text_utf8: []const u8,
    badge_utf8: []const u8 = "",
    selected: bool = false,
};

pub const ModalOverlayParams = struct {
    visible: bool = false,
    title_utf8: []const u8 = "",
    subtitle_utf8: []const u8 = "",
    footer_utf8: []const u8 = "",
    items: []const ModalItemDraw = &.{},
    interactive_rows: bool = true,
};

pub const ModalRects = struct {
    visible: bool = false,
    box: layout.RectI = .{},
    close_btn: layout.RectI = .{},
    row_count: usize = 0,
    row_first: usize = 0,
    row_rects: [16]layout.RectI = @splat(layout.RectI{}),
    footer: layout.RectI = .{},
    footer_lines: usize = 0,
    footer_condensed: bool = false,
};

pub const ModalFooterLines = struct {
    lines: [16][]const u8 = undefined,
    len: usize = 0,
    truncated: bool = false,
};

pub const Renderer = struct {
    allocator: std.mem.Allocator,
    gfx: ?*bridge.CeGfxCtx = null,
    glyph_atlas: atlas_mod.GlyphAtlas,
    metrics: bridge.CeCellMetrics = std.mem.zeroes(bridge.CeCellMetrics),

    instances: std.ArrayListUnmanaged(bridge.CeQuadInstance) = .empty,
    image_draws: std.ArrayListUnmanaged(bridge.CeImageDraw) = .empty,
    frame_images: std.ArrayListUnmanaged(*graphics.Image) = .empty,

    title_utf16: [256]u16 = undefined,
    title_utf16_len: usize = 0,
    title_glyphs: [256]bridge.CeShapedGlyph = undefined,
    title_glyph_count: u32 = 0,
    title_total_adv: f32 = 0,
    title_hash: u64 = 0,

    ime_utf16: [256]u16 = undefined,
    ime_utf16_len: usize = 0,
    ime_cursor_pos: u32 = 0,
    ime_glyphs: [256]bridge.CeShapedGlyph = undefined,
    ime_glyph_count: u32 = 0,
    ime_total_adv: f32 = 0,

    cursor_blink_on: bool = true,

    env_opaque_forced: bool = false,
    env_high_contrast: bool = false,
    hc_fg_rgba: u32 = 0xFFFFFFFF,
    hc_bg_rgba: u32 = 0xFF000000,

    cold_sync_us: f64 = 0,
    test_fail_initialization: bool = false,
    bell_flash_until_qpc: i64 = 0,
    search_bar_rects: SearchBarRects = .{},
    modal_rects: ModalRects = .{},

    pub fn init(allocator: std.mem.Allocator) !Renderer {
        return .{
            .allocator = allocator,
            .glyph_atlas = try atlas_mod.GlyphAtlas.init(allocator, ATLAS_SIZE),
        };
    }

    pub fn deinit(self: *Renderer) void {
        if (self.gfx) |g| {
            bridge.ce_gfx_destroy(g);
            self.gfx = null;
        }
        self.instances.deinit(self.allocator);
        self.releaseFrameImages();
        self.image_draws.deinit(self.allocator);
        self.frame_images.deinit(self.allocator);
        self.glyph_atlas.deinit();
    }

    pub fn initGfx(self: *Renderer, hwnd: w32.HWND, client_w: u32, client_h: u32, dpi: u32, cfg: *const schema.Config) !void {
        var hr: i32 = 0;
        const g = bridge.ce_gfx_create(
            hwnd,
            client_w,
            client_h,
            shaders.vs_dxbc.ptr,
            @intCast(shaders.vs_dxbc.len),
            shaders.ps_dxbc.ptr,
            @intCast(shaders.ps_dxbc.len),
            MAX_INSTANCES,
            ATLAS_SIZE,
            0,
            &hr,
        ) orelse return error.GfxCreateFailed;
        self.gfx = g;
        errdefer {
            bridge.ce_gfx_destroy(g);
            self.gfx = null;
        }
        if (comptime graphics.available) {
            if (self.test_fail_initialization) {
                self.test_fail_initialization = false;
                return error.GfxInitializationTestFailure;
            }
        }
        _ = bridge.ce_gfx_register_occlusion(g, hwnd, w32.WM_USER_OCCLUSION);
        try self.resolveFontsForDpi(dpi, cfg);
        self.updateEnvironmentAndBackdrop(hwnd, cfg);
    }

    pub fn resolveFontsForDpi(self: *Renderer, dpi: u32, cfg: *const schema.Config) !void {
        const g = self.gfx orelse return;
        const fam_w = try std.unicode.utf8ToUtf16LeAllocZ(self.allocator, cfg.fontFamily());
        defer self.allocator.free(fam_w);

        var fb_w: ?[:0]u16 = null;
        defer if (fb_w) |f| self.allocator.free(f);
        if (cfg.fontFallback()) |fb| {
            fb_w = try std.unicode.utf8ToUtf16LeAllocZ(self.allocator, fb);
        }

        const hr = bridge.ce_dw_resolve_fonts(
            g,
            fam_w.ptr,
            if (fb_w) |f| f.ptr else null,
            cfg.font_size,
            cfg.font_weight,
            cfg.cell_spacing_x,
            cfg.cell_spacing_y,
            dpi,
            &self.metrics,
        );
        if (hr < 0) return error.FontResolveFailed;
        self.glyph_atlas.clear(false);
    }

    pub fn effectiveOpaque(self: *const Renderer, cfg: *const schema.Config) bool {
        return cfg.opaque_fallback or cfg.backdrop_mode == .opaque_mode or self.env_opaque_forced;
    }

    pub fn updateEnvironmentAndBackdrop(self: *Renderer, hwnd: w32.HWND, cfg: *const schema.Config) void {
        var hc: u8 = 0;
        var hc_fg: u32 = 0xFFFFFFFF;
        var hc_bg: u32 = 0xFF000000;
        const forced = bridge.ce_gfx_check_opaque_env(&hc, &hc_fg, &hc_bg);
        self.env_opaque_forced = (forced != 0);
        self.env_high_contrast = (hc != 0);
        self.hc_fg_rgba = hc_fg;
        self.hc_bg_rgba = hc_bg;

        const mode_val: u32 = if (self.effectiveOpaque(cfg)) 4 else @backingInt(cfg.backdrop_mode);
        if (hwnd != null) {
            _ = bridge.ce_gfx_set_backdrop(hwnd, mode_val);
        }
    }

    fn shapeUtf8SingleLine(
        self: *Renderer,
        text_utf8: []const u8,
        out_glyphs: []bridge.CeShapedGlyph,
        out_adv: *f32,
    ) u32 {
        const g = self.gfx orelse {
            out_adv.* = 0;
            return 0;
        };
        if (self.metrics.primary_found == 0 or text_utf8.len == 0) {
            out_adv.* = 0;
            return 0;
        }
        var u16buf: [256]u16 = undefined;
        const n_u16 = std.unicode.utf8ToUtf16Le(&u16buf, text_utf8) catch 0;
        if (n_u16 == 0) {
            out_adv.* = 0;
            return 0;
        }
        var cols: [256]u16 = undefined;
        var widths: [256]u8 = undefined;
        for (0..n_u16) |i| {
            cols[i] = @intCast(i);
            widths[i] = 1;
        }
        var count: u32 = 0;
        _ = bridge.ce_dw_shape_run(
            g,
            &u16buf,
            @intCast(n_u16),
            &cols,
            &widths,
            0,
            0,
            0,
            &self.metrics,
            out_glyphs.ptr,
            @intCast(out_glyphs.len),
            &count,
        );
        var adv: f32 = 0;
        for (out_glyphs[0..count]) |sg| adv += sg.advance_px;
        out_adv.* = adv;
        return count;
    }

    pub fn updateWindowTitle(self: *Renderer, hwnd: w32.HWND, title_utf8: []const u8) void {
        const h = std.hash.Wyhash.hash(0, title_utf8);
        if (h == self.title_hash and self.title_glyph_count > 0) return;
        self.title_hash = h;

        const n_u16 = std.unicode.utf8ToUtf16Le(&self.title_utf16, title_utf8) catch 0;
        self.title_utf16_len = n_u16;

        if (hwnd != null) {
            var zbuf: [256:0]u16 = std.mem.zeroes([256:0]u16);
            const copy_n = @min(n_u16, 255);
            if (copy_n > 0) @memcpy(zbuf[0..copy_n], self.title_utf16[0..copy_n]);
            zbuf[copy_n] = 0;
            _ = w32.SetWindowTextW(hwnd, @ptrCast(&zbuf));
        }

        self.title_glyph_count = self.shapeUtf8SingleLine(title_utf8, &self.title_glyphs, &self.title_total_adv);
    }

    pub fn setImePreedit(self: *Renderer, units: []const u16, cursor_pos: u32) void {
        const g = self.gfx orelse return;
        const n = @min(units.len, self.ime_utf16.len);
        self.ime_cursor_pos = cursor_pos;
        if (n == self.ime_utf16_len and std.mem.eql(u16, units[0..n], self.ime_utf16[0..self.ime_utf16_len])) {
            return;
        }
        self.ime_utf16_len = n;
        if (n == 0) {
            self.ime_glyph_count = 0;
            self.ime_total_adv = 0;
            return;
        }
        @memcpy(self.ime_utf16[0..n], units[0..n]);

        var cols: [256]u16 = undefined;
        var widths: [256]u8 = undefined;
        for (0..n) |i| {
            cols[i] = @intCast(i);
            widths[i] = 1;
        }
        var count: u32 = 0;
        _ = bridge.ce_dw_shape_run(
            g,
            &self.ime_utf16,
            @intCast(n),
            &cols,
            &widths,
            0,
            0,
            0,
            &self.metrics,
            &self.ime_glyphs,
            @intCast(self.ime_glyphs.len),
            &count,
        );
        self.ime_glyph_count = count;
        var adv: f32 = 0;
        for (self.ime_glyphs[0..count]) |sg| adv += sg.advance_px;
        self.ime_total_adv = adv;
    }

    pub const GridSource = struct {
        term: c.GhosttyTerminal,
        rstate: c.GhosttyRenderState,
        row_iter: *c.GhosttyRenderStateRowIterator,
        cell_iter: *c.GhosttyRenderStateRowCells,
        cache: *cache_mod.PaneRenderCache,
        visible_cols: u16 = 512,
        visible_rows: u16 = 65535,
    };

    pub fn syncTerminalRenderState(self: *Renderer, sess: *Session, cfg: *const schema.Config, pane_is_active: bool, qpc_hz: i64) !void {
        if (self.gfx == null) return;
        const rc = &sess.render_cache;
        const need_cursor_sync = rc.has_synced and (rc.last_synced_active != pane_is_active or rc.last_synced_blink_on != self.cursor_blink_on);
        if (!sess.grid_dirty.load(.acquire) and rc.has_synced and !need_cursor_sync) return;
        sess.mutex.lock();
        defer sess.mutex.unlock();
        if (sess.term == null or sess.rstate == null) return;
        try self.syncGrid(.{ .term = sess.term, .rstate = sess.rstate, .row_iter = &sess.row_iter, .cell_iter = &sess.cell_iter, .cache = rc }, cfg, pane_is_active, qpc_hz);
        if (sess.search) |*srch| srch.collectViewportHighlightSpans(sess.cols, sess.rows, pane_is_active, &rc.cached_search);
        sess.grid_dirty.store(false, .release);
    }

    /// Caller exclusively owns or locks the engine and its render-state/cache.
    pub fn syncGrid(self: *Renderer, source: GridSource, cfg: *const schema.Config, pane_is_active: bool, qpc_hz: i64) !void {
        const g = self.gfx orelse return;
        const rc = source.cache;
        var t0: i64 = 0;
        _ = w32.QueryPerformanceCounter(&t0);
        if (source.term == null or source.rstate == null) return;

        if (c.ghostty_render_state_update(source.rstate, source.term) != c.GHOSTTY_SUCCESS) return error.RenderStateUpdateFailed;

        var cur: c.GhosttyRenderStateCursor = undefined;
        c.ghostty_sized_init(&cur, @sizeOf(c.GhosttyRenderStateCursor));
        _ = c.ghostty_render_state_get(source.rstate, c.GHOSTTY_RENDER_STATE_DATA_CURSOR, &cur);
        rc.cursor_visible = cur.visible and cur.viewport_has_value;
        rc.cursor_x = cur.viewport_x;
        rc.cursor_y = cur.viewport_y;
        rc.cursor_style = cur.visual_style;
        rc.cursor_wide_tail = cur.wide_tail;

        var colors: c.GhosttyRenderStateColors = undefined;
        c.ghostty_sized_init(&colors, @sizeOf(c.GhosttyRenderStateColors));
        _ = c.ghostty_render_state_get(source.rstate, c.GHOSTTY_RENDER_STATE_DATA_COLORS, &colors);
        if (colors.cursor_has_value) {
            rc.cursor_color = rgbToU32(colors.cursor, 255);
        } else {
            rc.cursor_color = cfg.cursor_color.toRgbaU32(255);
        }

        // Clear prior sync state before rebuilding so any error mid-sync leaves
        // has_synced=false and grid_dirty=true rather than a half-populated cache.
        rc.has_synced = false;
        errdefer {
            rc.has_synced = false;
            rc.cached_bgs.clearRetainingCapacity();
            rc.cached_decs.clearRetainingCapacity();
            rc.cached_glyphs.clearRetainingCapacity();
            rc.cached_search.clearRetainingCapacity();
        }
        rc.cached_bgs.clearRetainingCapacity();
        rc.cached_decs.clearRetainingCapacity();
        rc.cached_glyphs.clearRetainingCapacity();
        rc.cached_search.clearRetainingCapacity();

        _ = c.ghostty_render_state_get(source.rstate, c.GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, @ptrCast(source.row_iter));

        const max_cols: usize = 4096;
        var row_cps: [max_cols][16]u32 = undefined;
        var row_cp_lens: [max_cols]u8 = undefined;
        var row_widths: [max_cols]u8 = undefined;
        var row_fg: [max_cols]u32 = undefined;
        var row_bold: [max_cols]bool = undefined;
        var row_italic: [max_cols]bool = undefined;

        var utf16_buf: [1024]u16 = undefined;
        var utf16_cols: [1024]u16 = undefined;
        var utf16_widths: [1024]u8 = undefined;
        var shaped_out: [1024]bridge.CeShapedGlyph = undefined;

        const block_cursor_active = pane_is_active and rc.cursor_visible and
            (rc.cursor_style == c.GHOSTTY_CURSOR_STYLE_BLOCK) and
            (!cfg.cursor_blink or self.cursor_blink_on);
        const sel_bg_u32 = cfg.selection_background.toRgbaU32(0xC0);

        var row_idx: u16 = 0;
        while (c.ghostty_render_state_row_iterator_next(source.row_iter.*)) : (row_idx += 1) {
            if (row_idx >= source.visible_rows) break;
            var has_row_sel = false;
            var sel_start: u16 = 0;
            var sel_end: u16 = 0;
            var row_sel: c.GhosttyRenderStateRowSelection = undefined;
            c.ghostty_sized_init(&row_sel, @sizeOf(c.GhosttyRenderStateRowSelection));
            if (c.ghostty_render_state_row_get(source.row_iter.*, c.GHOSTTY_RENDER_STATE_ROW_DATA_SELECTION, &row_sel) == c.GHOSTTY_SUCCESS) {
                if (row_sel.end_x >= row_sel.start_x) {
                    has_row_sel = true;
                    sel_start = row_sel.start_x;
                    sel_end = row_sel.end_x;
                    const span = row_sel.end_x - row_sel.start_x + 1;
                    try rc.cached_bgs.append(self.allocator, .{
                        .col = row_sel.start_x,
                        .row = row_idx,
                        .span = span,
                        .rgba = sel_bg_u32,
                    });
                }
            }

            _ = c.ghostty_render_state_row_get(source.row_iter.*, c.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, @ptrCast(source.cell_iter));
            var col: u16 = 0;
            while (c.ghostty_render_state_row_cells_next(source.cell_iter.*)) : (col += 1) {
                if (col >= @min(max_cols, source.visible_cols)) continue;
                row_cp_lens[col] = 0;
                row_widths[col] = 1;
                row_fg[col] = 0;
                row_bold[col] = false;
                row_italic[col] = false;

                var raw_cell: c.GhosttyCell = 0;
                _ = c.ghostty_render_state_row_cells_get(source.cell_iter.*, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw_cell);
                var wide: c.GhosttyCellWide = c.GHOSTTY_CELL_WIDE_NARROW;
                _ = c.ghostty_cell_get(raw_cell, c.GHOSTTY_CELL_DATA_WIDE, &wide);
                if (wide == c.GHOSTTY_CELL_WIDE_WIDE) row_widths[col] = 2;
                if (wide == c.GHOSTTY_CELL_WIDE_SPACER_TAIL or wide == c.GHOSTTY_CELL_WIDE_SPACER_HEAD) {
                    row_widths[col] = 0;
                }

                var has_styling: bool = false;
                _ = c.ghostty_cell_get(raw_cell, c.GHOSTTY_CELL_DATA_HAS_STYLING, &has_styling);

                var style: c.GhosttyStyle = std.mem.zeroes(c.GhosttyStyle);
                var fg_rgb: c.GhosttyColorRgb = colors.foreground;
                var bg_rgb: c.GhosttyColorRgb = colors.background;
                var has_bg = false;

                if (has_styling) {
                    _ = c.ghostty_render_state_row_cells_get(source.cell_iter.*, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style);
                    _ = c.ghostty_render_state_row_cells_get(source.cell_iter.*, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &fg_rgb);
                    if (c.ghostty_render_state_row_cells_get(source.cell_iter.*, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &bg_rgb) == c.GHOSTTY_SUCCESS) {
                        has_bg = true;
                    }
                }

                if (self.env_high_contrast) {
                    fg_rgb = .{ .r = @intCast(self.hc_fg_rgba & 0xFF), .g = @intCast((self.hc_fg_rgba >> 8) & 0xFF), .b = @intCast((self.hc_fg_rgba >> 16) & 0xFF) };
                    bg_rgb = .{ .r = @intCast(self.hc_bg_rgba & 0xFF), .g = @intCast((self.hc_bg_rgba >> 8) & 0xFF), .b = @intCast((self.hc_bg_rgba >> 16) & 0xFF) };
                }

                const is_inverse = (style.flags & c.GHOSTTY_STYLE_FLAG_INVERSE) != 0;
                const is_faint = (style.flags & c.GHOSTTY_STYLE_FLAG_FAINT) != 0;
                const is_invisible = (style.flags & c.GHOSTTY_STYLE_FLAG_INVISIBLE) != 0;

                var eff_fg = if (is_inverse) bg_rgb else fg_rgb;
                const eff_bg = if (is_inverse) fg_rgb else bg_rgb;
                if (is_faint) {
                    eff_fg.r = @intCast((@as(u16, eff_fg.r) * 65) / 100);
                    eff_fg.g = @intCast((@as(u16, eff_fg.g) * 65) / 100);
                    eff_fg.b = @intCast((@as(u16, eff_fg.b) * 65) / 100);
                }

                const cell_selected = has_row_sel and col >= sel_start and col <= sel_end;
                if (cell_selected) {
                    if (cfg.selection_foreground) |sfg| {
                        eff_fg = .{ .r = sfg.r, .g = sfg.g, .b = sfg.b };
                    }
                }

                if ((has_bg or is_inverse) and !cell_selected) {
                    const bg_alpha: u8 = if (self.effectiveOpaque(cfg)) 255 else 242;
                    const bg_u32 = rgbToU32(eff_bg, bg_alpha);
                    if (rc.cached_bgs.items.len > 0) {
                        const prev = &rc.cached_bgs.items[rc.cached_bgs.items.len - 1];
                        if (prev.row == row_idx and prev.col + prev.span == col and prev.rgba == bg_u32) {
                            prev.span += 1;
                        } else {
                            try rc.cached_bgs.append(self.allocator, .{ .col = col, .row = row_idx, .span = 1, .rgba = bg_u32 });
                        }
                    } else {
                        try rc.cached_bgs.append(self.allocator, .{ .col = col, .row = row_idx, .span = 1, .rgba = bg_u32 });
                    }
                }

                if (has_styling) {
                    const ul_kind = (style.flags & c.GHOSTTY_STYLE_UNDERLINE_MASK) >> c.GHOSTTY_STYLE_UNDERLINE_SHIFT;
                    if (ul_kind != c.GHOSTTY_SGR_UNDERLINE_NONE) {
                        const ul_rgb = resolveStyleColor(style.underline_color, eff_fg, &colors.palette);
                        const dkind: cache_mod.DecorationKind = switch (ul_kind) {
                            c.GHOSTTY_SGR_UNDERLINE_DOUBLE => .double_ul,
                            c.GHOSTTY_SGR_UNDERLINE_CURLY => .curly_ul,
                            c.GHOSTTY_SGR_UNDERLINE_DOTTED => .dotted_ul,
                            c.GHOSTTY_SGR_UNDERLINE_DASHED => .dashed_ul,
                            else => .single_ul,
                        };
                        try rc.cached_decs.append(self.allocator, .{ .col = col, .row = row_idx, .span = 1, .kind = dkind, .rgba = rgbToU32(ul_rgb, 255) });
                    }
                    if ((style.flags & c.GHOSTTY_STYLE_FLAG_STRIKETHROUGH) != 0) {
                        try rc.cached_decs.append(self.allocator, .{ .col = col, .row = row_idx, .span = 1, .kind = .strikethrough, .rgba = rgbToU32(eff_fg, 255) });
                    }
                    if ((style.flags & c.GHOSTTY_STYLE_FLAG_OVERLINE) != 0) {
                        try rc.cached_decs.append(self.allocator, .{ .col = col, .row = row_idx, .span = 1, .kind = .overline, .rgba = rgbToU32(eff_fg, 255) });
                    }
                }

                var has_text: bool = false;
                _ = c.ghostty_cell_get(raw_cell, c.GHOSTTY_CELL_DATA_HAS_TEXT, &has_text);
                if (!has_text or is_invisible or row_widths[col] == 0) continue;

                var cp_buf: c.GhosttyCodepointBuffer = .{ .ptr = &row_cps[col], .cap = 16, .len = 0 };
                if (c.ghostty_render_state_row_cells_get(source.cell_iter.*, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, &cp_buf) == c.GHOSTTY_SUCCESS and cp_buf.len > 0) {
                    if (cp_buf.len == 1 and row_cps[col][0] == ' ') continue;
                    row_cp_lens[col] = @intCast(@min(cp_buf.len, 16));
                    if (block_cursor_active and row_idx == rc.cursor_y and col == rc.cursor_x) {
                        const ctc = cfg.cursor_text_color orelse schema.Rgb{
                            .r = colors.background.r,
                            .g = colors.background.g,
                            .b = colors.background.b,
                        };
                        row_fg[col] = ctc.toRgbaU32(255);
                    } else {
                        row_fg[col] = rgbToU32(eff_fg, 255);
                    }
                    row_bold[col] = (style.flags & c.GHOSTTY_STYLE_FLAG_BOLD) != 0;
                    row_italic[col] = (style.flags & c.GHOSTTY_STYLE_FLAG_ITALIC) != 0;
                }
            }

            const row_cols = @min(col, @min(max_cols, source.visible_cols));
            var c_idx: usize = 0;
            while (c_idx < row_cols) {
                if (row_cp_lens[c_idx] == 0) {
                    c_idx += 1;
                    continue;
                }
                const run_fg = row_fg[c_idx];
                const run_bold = row_bold[c_idx];
                const run_italic = row_italic[c_idx];
                var u16_len: usize = 0;

                var j = c_idx;
                while (j < row_cols and u16_len + 32 < utf16_buf.len) {
                    if (row_cp_lens[j] == 0) break;
                    if (row_fg[j] != run_fg or row_bold[j] != run_bold or row_italic[j] != run_italic) break;
                    const cp_n = row_cp_lens[j];
                    for (0..cp_n) |k| {
                        const cp = row_cps[j][k];
                        if (cp <= 0xFFFF) {
                            utf16_buf[u16_len] = @intCast(cp);
                            utf16_cols[u16_len] = @intCast(j);
                            utf16_widths[u16_len] = row_widths[j];
                            u16_len += 1;
                        } else if (cp <= 0x10FFFF) {
                            const v = cp - 0x10000;
                            utf16_buf[u16_len] = @intCast(0xD800 + (v >> 10));
                            utf16_cols[u16_len] = @intCast(j);
                            utf16_widths[u16_len] = row_widths[j];
                            u16_len += 1;
                            utf16_buf[u16_len] = @intCast(0xDC00 + (v & 0x3FF));
                            utf16_cols[u16_len] = @intCast(j);
                            utf16_widths[u16_len] = row_widths[j];
                            u16_len += 1;
                        }
                    }
                    j += @max(1, row_widths[j]);
                }

                if (u16_len > 0) {
                    var shaped_count: u32 = 0;
                    _ = bridge.ce_dw_shape_run(
                        g,
                        &utf16_buf,
                        @intCast(u16_len),
                        &utf16_cols,
                        &utf16_widths,
                        if (run_bold) 1 else 0,
                        if (run_italic) 1 else 0,
                        if (cfg.enable_ligatures) 1 else 0,
                        &self.metrics,
                        &shaped_out,
                        shaped_out.len,
                        &shaped_count,
                    );
                    var prev_col: u16 = 0xFFFF;
                    var pen_in_cluster: f32 = 0;
                    for (shaped_out[0..shaped_count]) |sg| {
                        if (sg.cluster_col != prev_col) {
                            prev_col = sg.cluster_col;
                            pen_in_cluster = 0;
                        }
                        const g_rgba = if (sg.is_color_layer != 0 and sg.color_rgba != 0xFFFFFFFF) sg.color_rgba else run_fg;
                        _ = try self.glyph_atlas.getOrRasterize(g, sg.font_id, sg.glyph_id, sg.em_px);
                        try rc.cached_glyphs.append(self.allocator, .{
                            .row = row_idx,
                            .col = sg.cluster_col,
                            .col_span = sg.cluster_col_span,
                            .font_id = sg.font_id,
                            .glyph_id = sg.glyph_id,
                            .em_px = sg.em_px,
                            .pen_offset_x = pen_in_cluster,
                            .offset_x = sg.offset_x,
                            .offset_y = sg.offset_y,
                            .rgba = g_rgba,
                            .is_block_cursor_cell = block_cursor_active and row_idx == rc.cursor_y and sg.cluster_col == rc.cursor_x,
                        });
                        pen_in_cluster += sg.advance_px;
                    }
                }
                c_idx = j;
            }
        }

        rc.last_synced_active = pane_is_active;
        rc.last_synced_blink_on = self.cursor_blink_on;
        rc.has_synced = true;
        // Clear the dirty flag only after a complete sync so a failed sync is retried
        // and cannot leave a stale cache marked clean. The session mutex is held, so
        // no concurrent VT write can be lost by clearing here.
        _ = c.ghostty_render_state_clean(source.rstate);
        var t1: i64 = 0;
        _ = w32.QueryPerformanceCounter(&t1);
        self.cold_sync_us = (@as(f64, @floatFromInt(t1 - t0)) * 1_000_000.0) / @as(f64, @floatFromInt(qpc_hz));
    }

    fn appendGridBackgrounds(self: *Renderer, rc: *const cache_mod.PaneRenderCache, pane_rect: layout.RectI, grid_x0: f32, grid_y0: f32) !void {
        const cw: f32 = @floatFromInt(self.metrics.cell_w);
        const ch: f32 = @floatFromInt(self.metrics.cell_h);
        for (rc.cached_bgs.items) |bg| {
            try self.appendClippedSolid(
                grid_x0 + @as(f32, @floatFromInt(bg.col)) * cw,
                grid_y0 + @as(f32, @floatFromInt(bg.row)) * ch,
                @as(f32, @floatFromInt(bg.span)) * cw,
                ch,
                bg.rgba,
                pane_rect,
            );
        }
    }

    fn appendGridText(self: *Renderer, rc: *const cache_mod.PaneRenderCache, cfg: *const schema.Config, pane_rect: layout.RectI, grid_x0: f32, grid_y0: f32, pane_win_active: bool, dpi: u32) !void {
        const cw: f32 = @floatFromInt(self.metrics.cell_w);
        const ch: f32 = @floatFromInt(self.metrics.cell_h);
        const g = self.gfx orelse return;
        const baseline: f32 = @floatFromInt(self.metrics.baseline_y);
        const stroke_t: f32 = @max(1.0, @round(@as(f32, @floatFromInt(dpi)) / 96.0));
        if (rc.cached_search.items.len > 0) {
            const match_rgba = if (self.env_high_contrast)
                rgba(0xFF, 0xFF, 0x00, 0x90)
            else
                cfg.search_highlight_color.toRgbaU32(0x74);
            const active_match_rgba = if (self.env_high_contrast)
                rgba(0x00, 0xFF, 0xFF, 0xB8)
            else
                cfg.search_active_highlight_color.toRgbaU32(0xB8);
            for (rc.cached_search.items) |sm| {
                try self.appendClippedSolid(
                    grid_x0 + @as(f32, @floatFromInt(sm.start_col)) * cw,
                    grid_y0 + @as(f32, @floatFromInt(sm.row)) * ch,
                    @as(f32, @floatFromInt(sm.span)) * cw,
                    ch,
                    if (sm.is_current) active_match_rgba else match_rgba,
                    pane_rect,
                );
            }
        }

        if (rc.cursor_visible and (!cfg.cursor_blink or self.cursor_blink_on)) {
            if (pane_win_active and rc.cursor_style == c.GHOSTTY_CURSOR_STYLE_BLOCK) {
                const cx = grid_x0 + @as(f32, @floatFromInt(rc.cursor_x)) * cw;
                const cy = grid_y0 + @as(f32, @floatFromInt(rc.cursor_y)) * ch;
                const c_w = cw * @as(f32, if (rc.cursor_wide_tail) 2.0 else 1.0);
                try self.appendClippedSolid(cx, cy, c_w, ch, rc.cursor_color, pane_rect);
            }
        }

        for (rc.cached_glyphs.items) |sg| {
            const cached = try self.glyph_atlas.getOrRasterize(g, sg.font_id, sg.glyph_id, sg.em_px);
            if (cached.width == 0 or cached.height == 0) continue;
            const cell_x = grid_x0 + @as(f32, @floatFromInt(sg.col)) * cw;
            const cell_y = grid_y0 + @as(f32, @floatFromInt(sg.row)) * ch;
            const gx = @round(cell_x + sg.pen_offset_x + sg.offset_x) + @as(f32, @floatFromInt(cached.left));
            const gy = @round(cell_y + baseline - sg.offset_y) + @as(f32, @floatFromInt(cached.top));
            try self.appendClippedGlyph(
                gx,
                gy,
                @floatFromInt(cached.width),
                @floatFromInt(cached.height),
                cached.u0,
                cached.v0,
                cached.u1,
                cached.v1,
                sg.rgba,
                pane_rect,
            );
        }

        for (rc.cached_decs.items) |dec| {
            const dx = grid_x0 + @as(f32, @floatFromInt(dec.col)) * cw;
            const dy = grid_y0 + @as(f32, @floatFromInt(dec.row)) * ch;
            const dw = @as(f32, @floatFromInt(dec.span)) * cw;
            switch (dec.kind) {
                .single_ul => try self.appendClippedSolid(dx, dy + ch - 2.0 * stroke_t, dw, stroke_t, dec.rgba, pane_rect),
                .double_ul => {
                    try self.appendClippedSolid(dx, dy + ch - 3.0 * stroke_t, dw, stroke_t, dec.rgba, pane_rect);
                    try self.appendClippedSolid(dx, dy + ch - stroke_t, dw, stroke_t, dec.rgba, pane_rect);
                },
                .curly_ul => {
                    const segs: u32 = 4;
                    const sw = dw / @as(f32, @floatFromInt(segs));
                    var k: u32 = 0;
                    while (k < segs) : (k += 1) {
                        const wave_off: f32 = if ((k & 1) == 0) 0.0 else stroke_t;
                        try self.appendClippedSolid(dx + @as(f32, @floatFromInt(k)) * sw, dy + ch - 2.5 * stroke_t + wave_off, @max(1.0, sw), stroke_t, dec.rgba, pane_rect);
                    }
                },
                .dotted_ul => {
                    var px_x = dx;
                    while (px_x + stroke_t <= dx + dw) : (px_x += stroke_t * 2.0) {
                        try self.appendClippedSolid(px_x, dy + ch - 2.0 * stroke_t, stroke_t, stroke_t, dec.rgba, pane_rect);
                    }
                },
                .dashed_ul => try self.appendClippedSolid(dx, dy + ch - 2.0 * stroke_t, dw * 0.65, stroke_t, dec.rgba, pane_rect),
                .strikethrough => try self.appendClippedSolid(dx, dy + @round(ch * 0.52), dw, stroke_t, dec.rgba, pane_rect),
                .overline => try self.appendClippedSolid(dx, dy, dw, stroke_t, dec.rgba, pane_rect),
            }
        }
    }

    fn appendGridCursor(self: *Renderer, rc: *const cache_mod.PaneRenderCache, cfg: *const schema.Config, pane_rect: layout.RectI, grid_x0: f32, grid_y0: f32, pane_win_active: bool, dpi: u32) !void {
        const cw: f32 = @floatFromInt(self.metrics.cell_w);
        const ch: f32 = @floatFromInt(self.metrics.cell_h);
        const stroke_t: f32 = @max(1.0, @round(@as(f32, @floatFromInt(dpi)) / 96.0));
        if (rc.cursor_visible and (!cfg.cursor_blink or self.cursor_blink_on)) {
            const cx = grid_x0 + @as(f32, @floatFromInt(rc.cursor_x)) * cw;
            const cy = grid_y0 + @as(f32, @floatFromInt(rc.cursor_y)) * ch;
            const c_w = cw * @as(f32, if (rc.cursor_wide_tail) 2.0 else 1.0);
            if (!pane_win_active or rc.cursor_style == c.GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW) {
                try self.appendClippedSolid(cx, cy, c_w, stroke_t, rc.cursor_color, pane_rect);
                try self.appendClippedSolid(cx, cy + ch - stroke_t, c_w, stroke_t, rc.cursor_color, pane_rect);
                try self.appendClippedSolid(cx, cy, stroke_t, ch, rc.cursor_color, pane_rect);
                try self.appendClippedSolid(cx + c_w - stroke_t, cy, stroke_t, ch, rc.cursor_color, pane_rect);
            } else if (rc.cursor_style == c.GHOSTTY_CURSOR_STYLE_UNDERLINE) {
                try self.appendClippedSolid(cx, cy + ch - 2.0 * stroke_t, c_w, 2.0 * stroke_t, rc.cursor_color, pane_rect);
            } else if (rc.cursor_style == c.GHOSTTY_CURSOR_STYLE_BAR) {
                try self.appendClippedSolid(cx, cy, 2.0 * stroke_t, ch, rc.cursor_color, pane_rect);
            }
        }
    }

    pub fn buildReplayFrame(self: *Renderer, cfg: *const schema.Config, cache: *const cache_mod.PaneRenderCache, width: u32, height: u32, dpi: u32, status: []const u8, progress: f32) !void {
        self.releaseFrameImages();
        self.instances.clearRetainingCapacity();
        self.image_draws.clearRetainingCapacity();
        const w: f32 = @floatFromInt(width);
        const h: f32 = @floatFromInt(height);
        const ch: f32 = @floatFromInt(self.metrics.cell_h);
        const baseline: f32 = @floatFromInt(self.metrics.baseline_y);
        const top = ch * 3 + 12;
        try self.appendSolidBox(0, 0, w, h, cfg.background_color.toRgbaU32(255));
        _ = try self.drawSingleLineText(8, baseline + 4, w - 8, "RECORDING - read only | Space play/pause | Right step | Left back | Home restart | End last", cfg.foreground_color.toRgbaU32(255));
        _ = try self.drawSingleLineText(8, ch + baseline + 4, w - 8, "PgUp/PgDn seek 100 | +/- speed | Escape cancel/pause | Ctrl+W close", cfg.foreground_color.toRgbaU32(255));
        _ = try self.drawSingleLineText(8, ch * 2 + baseline + 4, w - 8, status, cfg.cursor_color.toRgbaU32(255));
        try self.appendSolidBox(8, top - 3, @max(0, w - 16) * std.math.clamp(progress, 0, 1), 2, cfg.cursor_color.toRgbaU32(255));
        const pane: layout.RectI = .{ .x = 8, .y = @intFromFloat(top), .w = @max(0, @as(i32, @intCast(width)) - 16), .h = @max(0, @as(i32, @intCast(height)) - @as(i32, @intFromFloat(top)) - 8) };
        try self.appendGridBackgrounds(cache, pane, 8, top);
        try self.appendGridText(cache, cfg, pane, 8, top, true, dpi);
        try self.appendGridCursor(cache, cfg, pane, 8, top, true, dpi);
        if (self.instances.items.len > MAX_INSTANCES) return error.ReplayFrameBudgetExceeded;
    }

    pub const FrameParams = struct {
        cfg: *const schema.Config,
        client_w: u32,
        client_h: u32,
        dpi: u32,
        title_bar_px: i32,
        btn_width_px: i32,
        btn_right_margin_px: i32,
        ctrl_size_px: i32,
        is_active: bool,
        hovered_btn: WindowBtn,
        visible_panes: []const VisiblePane,
        active_leaf: ?layout.Leaf,
        dividers: []const DividerDrawItem,
        hovered_split_id: ?u64,
        tab_strip_rect: ?layout.RectI,
        tabs: []const TabDrawItem,
        show_activity_dots: bool,
        show_unread_dots: bool,
        rename_prompt_utf8: ?[]const u8 = null,
        search_overlay: ?SearchOverlayParams = null,
        modal_overlay: ?ModalOverlayParams = null,
        status_banner_utf8: ?[]const u8 = null,
        test_after_first_image_layer: if (builtin.is_test) ?*const fn (*Renderer, *Session) anyerror!void else void = if (builtin.is_test) null else {},
    };

    fn appendClippedSolid(
        self: *Renderer,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        col: u32,
        clip: layout.RectI,
    ) !void {
        const cl: f32 = @floatFromInt(clip.x);
        const ct: f32 = @floatFromInt(clip.y);
        const cr: f32 = @floatFromInt(clip.right());
        const cb: f32 = @floatFromInt(clip.bottom());
        const x0 = @max(x, cl);
        const y0 = @max(y, ct);
        const x1 = @min(x + w, cr);
        const y1 = @min(y + h, cb);
        if (x1 <= x0 or y1 <= y0) return;
        try self.instances.append(self.allocator, .{
            .x = x0,
            .y = y0,
            .w = x1 - x0,
            .h = y1 - y0,
            .u0 = 0,
            .v0 = 0,
            .u1 = 0,
            .v1 = 0,
            .color_rgba = col,
            .mode = 0,
        });
    }

    fn appendClippedGlyph(
        self: *Renderer,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        uv_u0: f32,
        uv_v0: f32,
        uv_u1: f32,
        uv_v1: f32,
        col: u32,
        clip: layout.RectI,
    ) !void {
        const quad = clippedQuad(x, y, w, h, uv_u0, uv_v0, uv_u1, uv_v1, col, clip) orelse return;
        try self.instances.append(self.allocator, quad);
    }

    fn clippedQuad(
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        uv_u0: f32,
        uv_v0: f32,
        uv_u1: f32,
        uv_v1: f32,
        col: u32,
        clip: layout.RectI,
    ) ?bridge.CeQuadInstance {
        if (w <= 0 or h <= 0) return null;
        const cl: f32 = @floatFromInt(clip.x);
        const ct: f32 = @floatFromInt(clip.y);
        const cr: f32 = @floatFromInt(clip.right());
        const cb: f32 = @floatFromInt(clip.bottom());
        const x0 = @max(x, cl);
        const y0 = @max(y, ct);
        const x1 = @min(x + w, cr);
        const y1 = @min(y + h, cb);
        if (x1 <= x0 or y1 <= y0) return null;
        const tx0 = (x0 - x) / w;
        const tx1 = (x1 - x) / w;
        const ty0 = (y0 - y) / h;
        const ty1 = (y1 - y) / h;
        return .{
            .x = x0,
            .y = y0,
            .w = x1 - x0,
            .h = y1 - y0,
            .u0 = uv_u0 + (uv_u1 - uv_u0) * tx0,
            .v0 = uv_v0 + (uv_v1 - uv_v0) * ty0,
            .u1 = uv_u0 + (uv_u1 - uv_u0) * tx1,
            .v1 = uv_v0 + (uv_v1 - uv_v0) * ty1,
            .color_rgba = col,
            .mode = 1,
        };
    }

    fn drawSingleLineText(
        self: *Renderer,
        x: f32,
        baseline_y: f32,
        max_x: f32,
        txt: []const u8,
        col_rgba: u32,
    ) !f32 {
        const g = self.gfx orelse return 0;
        if (txt.len == 0) return 0;
        var glyphs: [256]bridge.CeShapedGlyph = undefined;
        var adv: f32 = 0;
        const count = self.shapeUtf8SingleLine(txt, &glyphs, &adv);
        var pen: f32 = 0;
        for (glyphs[0..count]) |sg| {
            const cached = try self.glyph_atlas.getOrRasterize(g, sg.font_id, sg.glyph_id, sg.em_px);
            if (cached.width > 0 and cached.height > 0) {
                const gx = @round(x + pen + sg.offset_x) + @as(f32, @floatFromInt(cached.left));
                const gy = @round(baseline_y - sg.offset_y) + @as(f32, @floatFromInt(cached.top));
                if (gx + @as(f32, @floatFromInt(cached.width)) <= max_x) {
                    try self.instances.append(self.allocator, .{
                        .x = gx,
                        .y = gy,
                        .w = @floatFromInt(cached.width),
                        .h = @floatFromInt(cached.height),
                        .u0 = cached.u0,
                        .v0 = cached.v0,
                        .u1 = cached.u1,
                        .v1 = cached.v1,
                        .color_rgba = col_rgba,
                        .mode = 1,
                    });
                }
            }
            pen += sg.advance_px;
        }
        return adv;
    }

    fn modalTextWidth(self: *Renderer, text: []const u8) !f32 {
        var glyphs: [256]bridge.CeShapedGlyph = undefined;
        var advance: f32 = 0;
        const count = self.shapeUtf8SingleLine(text, &glyphs, &advance);
        const gfx = self.gfx orelse return advance;
        var pen: f32 = 0;
        var right = advance;
        for (glyphs[0..count]) |glyph| {
            const cached = try self.glyph_atlas.getOrRasterize(gfx, glyph.font_id, glyph.glyph_id, glyph.em_px);
            right = @max(right, @round(pen + glyph.offset_x) + @as(f32, @floatFromInt(cached.left)) + @as(f32, @floatFromInt(cached.width)));
            pen += glyph.advance_px;
        }
        return right;
    }

    /// A bounded body fragment with the same shaped ink bounds as the footer.
    pub fn fitModalPrefix(self: *Renderer, text: []const u8, width: f32) usize {
        var stop: usize = 0;
        var boundaries: [111]usize = undefined;
        boundaries[0] = 0;
        var count: usize = 0;
        while (stop < @min(text.len, 110)) {
            const size = std.unicode.utf8ByteSequenceLength(text[stop]) catch break;
            if (stop + size > @min(text.len, 110)) break;
            stop += size;
            count += 1;
            boundaries[count] = stop;
        }
        var low: usize = 0;
        var high = count;
        while (low < high) {
            const mid = low + (high - low + 1) / 2;
            const fragment = text[0..boundaries[mid]];
            var displayed: [110]u8 = undefined;
            for (fragment, 0..) |byte, index| displayed[index] = if (byte < 0x20 or byte == 0x7f) ' ' else byte;
            const measured = if (self.gfx != null) self.modalTextWidth(displayed[0..fragment.len]) catch break else @as(f32, @floatFromInt(mid)) * @as(f32, @floatFromInt(@max(1, self.metrics.cell_w)));
            if (measured <= @max(0, width - 1)) low = mid else high = mid - 1;
        }
        return boundaries[low];
    }

    /// Bounded layout of trusted shortcut guidance using the same shaped
    /// advances and raster ink bounds as drawing. Never split a UTF-8 scalar.
    pub fn wrapModalFooter(self: *Renderer, text: []const u8, width: f32, max_lines: usize) !ModalFooterLines {
        if (text.len > 256 or !std.unicode.utf8ValidateSlice(text)) return error.InvalidModalFooter;
        var result: ModalFooterLines = .{};
        var start: usize = 0;
        while (start < text.len and result.len < @min(max_lines, result.lines.len)) {
            while (start < text.len and (text[start] == ' ' or text[start] == '\n')) start += 1;
            if (start == text.len) break;
            const stop = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
            var boundaries: [257]usize = undefined;
            boundaries[0] = start;
            var count: usize = 0;
            var end = start;
            while (end < stop) {
                end += try std.unicode.utf8ByteSequenceLength(text[end]);
                count += 1;
                boundaries[count] = end;
            }
            var low: usize = 0;
            var high = count;
            while (low < high) {
                const mid = low + (high - low + 1) / 2;
                if (try self.modalTextWidth(text[start..boundaries[mid]]) <= @max(0, width - 1)) low = mid else high = mid - 1;
            }
            var cut = boundaries[low];
            if (cut == start) break;
            if (cut < stop) {
                if (std.mem.lastIndexOfScalar(u8, text[start..cut], ' ')) |space| {
                    if (space != 0) cut = start + space;
                }
            }
            result.lines[result.len] = std.mem.trimEnd(u8, text[start..cut], " ");
            result.len += 1;
            start = cut;
        }
        while (start < text.len and (text[start] == ' ' or text[start] == '\n')) start += 1;
        result.truncated = start < text.len;
        return result;
    }

    fn appendSolidBox(self: *Renderer, x: f32, y: f32, w: f32, h: f32, col_rgba: u32) !void {
        if (w <= 0 or h <= 0) return;
        try self.instances.append(self.allocator, .{
            .x = x,
            .y = y,
            .w = w,
            .h = h,
            .u0 = 0,
            .v0 = 0,
            .u1 = 0,
            .v1 = 0,
            .color_rgba = col_rgba,
            .mode = 0,
        });
    }

    pub fn releaseFrameImages(self: *Renderer) void {
        if (comptime graphics.available) {
            for (self.frame_images.items) |image| image.release();
            self.frame_images.clearRetainingCapacity();
            self.image_draws.clearRetainingCapacity();
        }
    }

    /// Snapshot and append the currently visible command states for one pane.
    /// All terminal references are resolved once under the session mutex; only
    /// viewport row and marker kind leave the lock, never record/ref pointers.
    pub fn prepareCommandIndicators(
        self: *Renderer,
        sess: *Session,
        cfg: *const schema.Config,
        pane: layout.RectI,
        grid_x: i32,
        grid_y: i32,
        cell_h: f32,
        dpi: u32,
    ) !usize {
        if (!cfg.shell_integration_indicators or pane.w <= 0 or pane.h <= 0) return 0;

        const scale = @max(1.0, @as(f32, @floatFromInt(@max(1, dpi))) / 96.0);
        const unit = scale;
        const pad_left: f32 = @floatFromInt(@max(0, grid_x - pane.x));
        const marker_extent = 5.0 * unit;
        const marker_gap = unit;
        if (pad_left < marker_extent + marker_gap or cell_h < marker_extent) return 0;

        var points: [command_history.Capacity]CommandMarkerPoint = undefined;
        var point_count: usize = 0;

        {
            sess.mutex.lock();
            defer sess.mutex.unlock();
            if (!sess.cfg.shell_integration_enabled or sess.term == null or terminalIsAlternateScreenLocked(sess.term)) return 0;
            const history = sess.commands orelse return 0;
            var scrollbar: c.GhosttyTerminalScrollbar = std.mem.zeroes(c.GhosttyTerminalScrollbar);
            if (c.ghostty_terminal_get(sess.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &scrollbar) != c.GHOSTTY_SUCCESS) return 0;
            const viewport_end = scrollbar.offset +| @as(u64, sess.rows);

            for (history.records[0..history.len]) |*record| {
                if (record.session_id != sess.id) continue;
                const kind = commandMarkerKind(record) orelse continue;
                var reference = record.prompt;
                if (reference == null or !c.ghostty_tracked_grid_ref_has_value(reference)) reference = record.command_start;
                if (reference == null or !c.ghostty_tracked_grid_ref_has_value(reference)) continue;
                var screen_point: c.GhosttyPointCoordinate = undefined;
                if (c.ghostty_tracked_grid_ref_point(reference, c.GHOSTTY_POINT_TAG_SCREEN, &screen_point) != c.GHOSTTY_SUCCESS) continue;
                if (screen_point.y < 0) continue;
                const screen_row: u64 = @intCast(screen_point.y);
                if (screen_row < scrollbar.offset or screen_row >= viewport_end) continue;
                if (point_count == points.len) break;
                points[point_count] = .{ .viewport_row = @intCast(screen_row - scrollbar.offset), .kind = kind };
                point_count += 1;
            }
        }

        if (point_count == 0) return 0;
        try self.instances.ensureUnusedCapacity(self.allocator, point_count * 9);
        const x = @round(@as(f32, @floatFromInt(grid_x)) - marker_extent - marker_gap);
        for (points[0..point_count]) |point| {
            const row_y = @as(f32, @floatFromInt(grid_y)) + @as(f32, @floatFromInt(point.viewport_row)) * cell_h;
            const y = @round(row_y + (cell_h - marker_extent) * 0.5);
            const color: u32 = if (self.env_high_contrast)
                self.hc_fg_rgba
            else switch (point.kind) {
                .running => cfg.palette[3].toRgbaU32(255),
                .success => cfg.palette[2].toRgbaU32(255),
                .failure => cfg.palette[1].toRgbaU32(255),
                .unknown => cfg.foreground_color.toRgbaU32(255),
            };
            const geometry = commandMarkerGeometry(point.kind, x, y, unit);
            for (geometry.rects[0..geometry.len]) |rect| {
                try self.appendClippedSolid(rect.x, rect.y, rect.w, rect.h, color, pane);
            }
        }
        return point_count;
    }

    const ImageLayer = enum { behind_background, behind_text, above_text };
    const PaneImage = struct {
        quad: bridge.CeQuadInstance,
        image: *graphics.Image,
        z_index: i32,
        layer: ImageLayer,
        view: ?*bridge.CeImageView = null,
    };

    fn imagePrecedes(_: void, a: PaneImage, b: PaneImage) bool {
        if (a.z_index != b.z_index) return a.z_index < b.z_index;
        return a.image.key < b.image.key;
    }

    fn capturePaneImages(self: *Renderer, sess: *Session, pane: layout.RectI, grid_x: f32, grid_y: f32, cw: f32, ch: f32, buffer: *[graphics.placement_limit]PaneImage) ![]const PaneImage {
        const gfx = self.gfx orelse return buffer[0..0];
        sess.mutex.lock();
        defer sess.mutex.unlock();
        const store = sess.graphics_store orelse return buffer[0..0];
        // Resolve before reading any placements. No tracked anchors or slot
        // indices escape this lock; the frame owns the images behind the views.
        store.resolvePending(gfx);
        store.sweep();
        const active = store.screen();
        var viewport: c.GhosttyGridRef = undefined;
        if (c.ghostty_terminal_grid_ref(sess.term, .{ .tag = c.GHOSTTY_POINT_TAG_VIEWPORT, .value = .{
            .coordinate = .{ .x = 0, .y = 0 },
        } }, &viewport) != c.GHOSTTY_SUCCESS) return buffer[0..0];
        var top: c.GhosttyPointCoordinate = undefined;
        if (c.ghostty_terminal_point_from_grid_ref(sess.term, &viewport, c.GHOSTTY_POINT_TAG_SCREEN, &top) != c.GHOSTTY_SUCCESS) return buffer[0..0];

        var len: usize = 0;
        for (store.placements) |maybe_placement| {
            const placement = maybe_placement orelse continue;
            if (placement.screen != active) continue;
            var anchor: c.GhosttyPointCoordinate = undefined;
            if (c.ghostty_tracked_grid_ref_point(placement.anchor, c.GHOSTTY_POINT_TAG_SCREEN, &anchor) != c.GHOSTTY_SUCCESS) continue;
            const image = store.images[placement.image_slot] orelse continue;
            const geometry = store.placementGeometry(placement.image_slot, placement.meta, placement.iterm_sizing) orelse continue;
            const x = grid_x + @as(f32, @floatFromInt(anchor.x)) * cw + @as(f32, @floatFromInt(placement.meta.cell_off_x));
            const y = grid_y + @as(f32, @floatFromInt(@as(i64, anchor.y) - top.y)) * ch + @as(f32, @floatFromInt(placement.meta.cell_off_y));
            const width: f32 = @floatFromInt(image.pixels.width);
            const height: f32 = @floatFromInt(image.pixels.height);
            var quad = clippedQuad(
                x,
                y,
                @floatFromInt(geometry.dst_w),
                @floatFromInt(geometry.dst_h),
                @as(f32, @floatFromInt(geometry.src_x)) / width,
                @as(f32, @floatFromInt(geometry.src_y)) / height,
                @as(f32, @floatFromInt(geometry.src_x + geometry.src_w)) / width,
                @as(f32, @floatFromInt(geometry.src_y + geometry.src_h)) / height,
                0xffffffff,
                pane,
            ) orelse continue;
            quad.mode = 2;
            const z = placement.meta.z_index;
            buffer[len] = .{
                .quad = quad,
                .image = image,
                .z_index = z,
                .layer = if (z < -1_073_741_824) .behind_background else if (z < 0) .behind_text else .above_text,
            };
            len += 1;
        }

        // Preserve the previous layer/z/ID order for drawing and lazy GPU
        // admission, including when only some views fit the remaining budget.
        std.mem.sort(PaneImage, buffer[0..len], {}, imagePrecedes);
        var ready: usize = 0;
        for (buffer[0..len]) |entry| {
            const view = entry.image.texture(gfx) orelse continue;
            try self.frame_images.ensureUnusedCapacity(self.allocator, 1);
            entry.image.retain();
            self.frame_images.appendAssumeCapacity(entry.image);
            buffer[ready] = entry;
            buffer[ready].view = view;
            ready += 1;
        }
        return buffer[0..ready];
    }

    fn appendPaneImageLayer(self: *Renderer, remaining: *[]const PaneImage, layer: ImageLayer) !void {
        while (remaining.*.len > 0 and remaining.*[0].layer == layer) {
            const entry = &remaining.*[0];
            try self.image_draws.ensureUnusedCapacity(self.allocator, 1);
            const instance: u32 = @intCast(self.instances.items.len);
            try self.instances.append(self.allocator, entry.quad);
            self.image_draws.appendAssumeCapacity(.{ .instance = instance, .view = entry.view.? });
            remaining.* = remaining.*[1..];
        }
    }

    pub fn buildFrameInstances(self: *Renderer, p: FrameParams) !void {
        const g = self.gfx orelse return;
        errdefer self.releaseFrameImages();
        self.instances.clearRetainingCapacity();
        self.search_bar_rects = .{};
        self.modal_rects = .{};

        const fw: f32 = @floatFromInt(p.client_w);
        const fh: f32 = @floatFromInt(p.client_h);
        const tb_h: f32 = @floatFromInt(p.title_bar_px);
        const cw: f32 = @floatFromInt(self.metrics.cell_w);
        const ch: f32 = @floatFromInt(self.metrics.cell_h);
        const baseline: f32 = @floatFromInt(self.metrics.baseline_y);
        const stroke_t: f32 = @max(1.0, @round(@as(f32, @floatFromInt(p.dpi)) / 96.0));

        const base_rgb: schema.Rgb = if (self.env_high_contrast)
            .{ .r = @intCast(self.hc_bg_rgba & 0xFF), .g = @intCast((self.hc_bg_rgba >> 8) & 0xFF), .b = @intCast((self.hc_bg_rgba >> 16) & 0xFF) }
        else
            p.cfg.background_color;

        const has_dwm_material = !self.effectiveOpaque(p.cfg) and (p.cfg.backdrop_mode != .none);
        const raw_op = p.cfg.background_opacity;
        const eff_opacity: f32 = if (self.effectiveOpaque(p.cfg) or raw_op >= 0.995)
            1.0
        else if (has_dwm_material)
            (if (!p.is_active) @min(1.0, raw_op * 0.58) else raw_op * 0.45)
        else
            (if (!p.is_active) @min(1.0, raw_op + 0.06) else raw_op);

        const bg_alpha: u8 = @intFromFloat(@round(eff_opacity * 255.0));
        try self.instances.append(self.allocator, .{ .x = 0, .y = 0, .w = fw, .h = fh, .u0 = 0, .v0 = 0, .u1 = 0, .v1 = 0, .color_rgba = base_rgb.toRgbaU32(bg_alpha), .mode = 0 });

        const tabs_in_titlebar = (p.tab_strip_rect != null and p.cfg.effectiveTabPlacement() == .titlebar and p.cfg.showTitleBar());

        if (p.cfg.showTitleBar()) {
            const tb_tint_alpha: u8 = if (self.effectiveOpaque(p.cfg)) 255 else @min(255, bg_alpha + 10);
            const tb_tint_rgb: schema.Rgb = .{
                .r = @intCast(@max(0, @as(i16, base_rgb.r) - 2)),
                .g = @intCast(@max(0, @as(i16, base_rgb.g) - 2)),
                .b = @intCast(@max(0, @as(i16, base_rgb.b) - 1)),
            };
            try self.instances.append(self.allocator, .{ .x = 0, .y = 0, .w = fw, .h = tb_h, .u0 = 0, .v0 = 0, .u1 = 0, .v1 = 0, .color_rgba = tb_tint_rgb.toRgbaU32(tb_tint_alpha), .mode = 0 });
            try self.instances.append(self.allocator, .{ .x = 0, .y = tb_h - 1.0, .w = fw, .h = 1.0, .u0 = 0, .v0 = 0, .u1 = 0, .v1 = 0, .color_rgba = rgba(0xFF, 0xFF, 0xFF, 0x16), .mode = 0 });
        }

        // Dedicated top/bottom tab strip background if outside titlebar
        if (p.tab_strip_rect) |srect| {
            if (!tabs_in_titlebar) {
                const strip_alpha: u8 = if (self.effectiveOpaque(p.cfg)) 255 else @min(255, bg_alpha + 8);
                const strip_rgb: schema.Rgb = .{
                    .r = @intCast(@max(0, @as(i16, base_rgb.r) - 3)),
                    .g = @intCast(@max(0, @as(i16, base_rgb.g) - 3)),
                    .b = @intCast(@max(0, @as(i16, base_rgb.b) - 2)),
                };
                try self.instances.append(self.allocator, .{
                    .x = @floatFromInt(srect.x),
                    .y = @floatFromInt(srect.y),
                    .w = @floatFromInt(srect.w),
                    .h = @floatFromInt(srect.h),
                    .u0 = 0,
                    .v0 = 0,
                    .u1 = 0,
                    .v1 = 0,
                    .color_rgba = strip_rgb.toRgbaU32(strip_alpha),
                    .mode = 0,
                });
                try self.instances.append(self.allocator, .{
                    .x = @floatFromInt(srect.x),
                    .y = @floatFromInt(srect.bottom() - 1),
                    .w = @floatFromInt(srect.w),
                    .h = 1.0,
                    .u0 = 0,
                    .v0 = 0,
                    .u1 = 0,
                    .v1 = 0,
                    .color_rgba = rgba(0xFF, 0xFF, 0xFF, 0x14),
                    .mode = 0,
                });
            }
        }

        // Render every visible pane inside its layout rect
        const multi_pane = p.visible_panes.len > 1;
        for (p.visible_panes) |vp| {
            const rc = &vp.sess.render_cache;
            const pane_rect = vp.leaf.rect;
            if (pane_rect.w <= 0 or pane_rect.h <= 0) continue;

            const grid_x0: f32 = @floatFromInt(vp.leaf.grid_x);
            const grid_y0: f32 = @floatFromInt(vp.leaf.grid_y);
            const pane_win_active = p.is_active and vp.is_focused;

            // Command marks live in the existing left padding and are clipped
            // to this pane. They are emitted before terminal text/images so
            // they cannot affect selection, hit testing, or graphics layers.
            if (p.cfg.shell_integration_indicators) {
                _ = try self.prepareCommandIndicators(
                    vp.sess,
                    p.cfg,
                    pane_rect,
                    vp.leaf.grid_x,
                    vp.leaf.grid_y,
                    ch,
                    p.dpi,
                );
            }

            var image_buffer: [if (graphics.available) graphics.placement_limit else 0]PaneImage = undefined;
            var pane_images: []const PaneImage = &.{};
            if (comptime graphics.available) {
                pane_images = try self.capturePaneImages(vp.sess, pane_rect, grid_x0, grid_y0, cw, ch, &image_buffer);
                try self.appendPaneImageLayer(&pane_images, .behind_background);
                if (comptime builtin.is_test) {
                    if (p.test_after_first_image_layer) |hook| try hook(self, vp.sess);
                }
            }

            try self.appendGridBackgrounds(rc, pane_rect, grid_x0, grid_y0);

            if (comptime graphics.available)
                try self.appendPaneImageLayer(&pane_images, .behind_text);

            try self.appendGridText(rc, p.cfg, pane_rect, grid_x0, grid_y0, pane_win_active, p.dpi);

            if (comptime graphics.available)
                try self.appendPaneImageLayer(&pane_images, .above_text);

            try self.appendGridCursor(rc, p.cfg, pane_rect, grid_x0, grid_y0, pane_win_active, p.dpi);

            if (multi_pane) {
                if (!vp.is_focused and !self.env_high_contrast and p.cfg.pane_inactive_dim > 0.005) {
                    const dim_a: u8 = @intFromFloat(@round(p.cfg.pane_inactive_dim * 255.0));
                    try self.appendClippedSolid(
                        @floatFromInt(pane_rect.x),
                        @floatFromInt(pane_rect.y),
                        @floatFromInt(pane_rect.w),
                        @floatFromInt(pane_rect.h),
                        base_rgb.toRgbaU32(dim_a),
                        pane_rect,
                    );
                } else if (vp.is_focused) {
                    const active_ring = (p.cfg.pane_active_border_color orelse p.cfg.cursor_color).toRgbaU32(0x70);
                    const rx: f32 = @floatFromInt(pane_rect.x);
                    const ry: f32 = @floatFromInt(pane_rect.y);
                    const rw: f32 = @floatFromInt(pane_rect.w);
                    const rh: f32 = @floatFromInt(pane_rect.h);
                    try self.appendClippedSolid(rx, ry, rw, stroke_t, active_ring, pane_rect);
                    try self.appendClippedSolid(rx, ry + rh - stroke_t, rw, stroke_t, active_ring, pane_rect);
                    try self.appendClippedSolid(rx, ry, stroke_t, rh, active_ring, pane_rect);
                    try self.appendClippedSolid(rx + rw - stroke_t, ry, stroke_t, rh, active_ring, pane_rect);
                }
            }
        }

        // Split dividers
        const div_col = (p.cfg.pane_inactive_border_color orelse schema.Rgb{ .r = 0x4E, .g = 0x56, .b = 0x6E }).toRgbaU32(0x88);
        const div_hover_col = (p.cfg.pane_active_border_color orelse p.cfg.cursor_color).toRgbaU32(0xDD);
        for (p.dividers) |di| {
            const is_hov = (p.hovered_split_id != null and p.hovered_split_id.? == di.split_id);
            const dr = di.rect;
            try self.instances.append(self.allocator, .{
                .x = @floatFromInt(dr.x),
                .y = @floatFromInt(dr.y),
                .w = @floatFromInt(dr.w),
                .h = @floatFromInt(dr.h),
                .u0 = 0,
                .v0 = 0,
                .u1 = 0,
                .v1 = 0,
                .color_rgba = if (is_hov) div_hover_col else div_col,
                .mode = 0,
            });
        }

        // IME preedit overlay on focused pane
        if (self.ime_utf16_len > 0 and self.ime_glyph_count > 0) {
            if (p.active_leaf) |al| {
                const ar = al.rect;
                const grid_x0: f32 = @floatFromInt(al.grid_x);
                const grid_y0: f32 = @floatFromInt(al.grid_y);
                const active_rc = for (p.visible_panes) |vp| {
                    if (vp.leaf.pane_id == al.pane_id) break &vp.sess.render_cache;
                } else null;
                const cx_u16: u16 = if (active_rc) |arc| arc.cursor_x else 0;
                const cy_u16: u16 = if (active_rc) |arc| arc.cursor_y else 0;
                const ccol: u32 = if (active_rc) |arc| arc.cursor_color else p.cfg.cursor_color.toRgbaU32(255);

                const ime_w = @max(cw, self.ime_total_adv);
                const max_right: f32 = @floatFromInt(ar.right());
                const ime_x = @min(grid_x0 + @as(f32, @floatFromInt(cx_u16)) * cw, @max(grid_x0, max_right - ime_w - 4.0));
                const ime_y = grid_y0 + @as(f32, @floatFromInt(cy_u16)) * ch;
                const ime_bg = base_rgb.toRgbaU32(238);
                const ime_fg = p.cfg.foreground_color.toRgbaU32(255);
                try self.appendClippedSolid(ime_x, ime_y, ime_w, ch, ime_bg, ar);
                try self.appendClippedSolid(ime_x, ime_y + ch - 2.0 * stroke_t, ime_w, 2.0 * stroke_t, ccol, ar);

                var ime_pen: f32 = 0;
                for (self.ime_glyphs[0..self.ime_glyph_count]) |sg| {
                    const cached = try self.glyph_atlas.getOrRasterize(g, sg.font_id, sg.glyph_id, sg.em_px);
                    if (cached.width > 0 and cached.height > 0) {
                        const gx = @round(ime_x + ime_pen + sg.offset_x) + @as(f32, @floatFromInt(cached.left));
                        const gy = @round(ime_y + baseline - sg.offset_y) + @as(f32, @floatFromInt(cached.top));
                        const g_rgba = if (sg.is_color_layer != 0 and sg.color_rgba != 0xFFFFFFFF) sg.color_rgba else ime_fg;
                        try self.appendClippedGlyph(
                            gx,
                            gy,
                            @floatFromInt(cached.width),
                            @floatFromInt(cached.height),
                            cached.u0,
                            cached.v0,
                            cached.u1,
                            cached.v1,
                            g_rgba,
                            ar,
                        );
                    }
                    ime_pen += sg.advance_px;
                }
            }
        }

        // Render tab pills if tab strip visible
        if (p.tab_strip_rect != null) {
            var tab_glyphs: [256]bridge.CeShapedGlyph = undefined;
            for (p.tabs) |td| {
                if (td.rect.w <= 0 or td.rect.h <= 0) continue;
                const tr = td.rect;
                const pill_col = if (td.is_active)
                    rgba(0xFF, 0xFF, 0xFF, if (p.is_active) 0x22 else 0x16)
                else if (td.is_hovered)
                    rgba(0xFF, 0xFF, 0xFF, 0x14)
                else
                    rgba(0xFF, 0xFF, 0xFF, 0x09);

                try self.instances.append(self.allocator, .{
                    .x = @floatFromInt(tr.x),
                    .y = @floatFromInt(tr.y),
                    .w = @floatFromInt(tr.w),
                    .h = @floatFromInt(tr.h),
                    .u0 = 0,
                    .v0 = 0,
                    .u1 = 0,
                    .v1 = 0,
                    .color_rgba = pill_col,
                    .mode = 0,
                });
                if (td.is_active) {
                    try self.instances.append(self.allocator, .{
                        .x = @floatFromInt(tr.x),
                        .y = @floatFromInt(tr.bottom() - 2),
                        .w = @floatFromInt(tr.w),
                        .h = 2.0,
                        .u0 = 0,
                        .v0 = 0,
                        .u1 = 0,
                        .v1 = 0,
                        .color_rgba = p.cfg.cursor_color.toRgbaU32(if (p.is_active) 0xFF else 0x90),
                        .mode = 0,
                    });
                }

                var label_x: f32 = @floatFromInt(tr.x + 8);
                if (p.show_activity_dots) {
                    const dot_col: ?u32 = switch (td.activity) {
                        .output_active => p.cfg.cursor_color.toRgbaU32(0xFF),
                        .unread_output => if (p.show_unread_dots) rgba(0xE0, 0xAF, 0x68, 0xFF) else null,
                        .exited => rgba(0xC7, 0x67, 0x67, 0xCC),
                        .failed => rgba(0xF7, 0x76, 0x8E, 0xFF),
                        .initializing, .running_idle => null,
                    };
                    if (dot_col) |dc| {
                        const dsz: f32 = @floatFromInt(@max(5, @divTrunc(@max(6, p.ctrl_size_px), 2) + 1));
                        try self.instances.append(self.allocator, .{
                            .x = label_x,
                            .y = @as(f32, @floatFromInt(tr.centerY())) - dsz * 0.5,
                            .w = dsz,
                            .h = dsz,
                            .u0 = 0,
                            .v0 = 0,
                            .u1 = 1,
                            .v1 = 1,
                            .color_rgba = dc,
                            .mode = 3,
                        });
                        label_x += dsz + 5.0;
                    }
                }

                const text_max_x: i32 = if (td.close_rect.w > 0) td.close_rect.x - 4 else tr.right() - 6;
                const label_start_x: i32 = @intFromFloat(label_x);
                if (text_max_x > label_start_x + 2) {
                    var tab_adv: f32 = 0;
                    const tc = self.shapeUtf8SingleLine(td.title_utf8, &tab_glyphs, &tab_adv);
                    const label_clip: layout.RectI = .{
                        .x = label_start_x,
                        .y = tr.y,
                        .w = text_max_x - label_start_x,
                        .h = tr.h,
                    };
                    const label_base = @round(@as(f32, @floatFromInt(tr.y)) + (@as(f32, @floatFromInt(tr.h)) - ch) * 0.5) + baseline;
                    const label_col = if (td.is_active) rgba(0xEC, 0xF0, 0xFA, 0xFF) else rgba(0x9A, 0xA4, 0xC4, 0xFF);
                    var tpen: f32 = 0;
                    for (tab_glyphs[0..tc]) |sg| {
                        const cached = try self.glyph_atlas.getOrRasterize(g, sg.font_id, sg.glyph_id, sg.em_px);
                        if (cached.width > 0 and cached.height > 0) {
                            const gx = @round(label_x + tpen + sg.offset_x) + @as(f32, @floatFromInt(cached.left));
                            const gy = @round(label_base - sg.offset_y) + @as(f32, @floatFromInt(cached.top));
                            try self.appendClippedGlyph(
                                gx,
                                gy,
                                @floatFromInt(cached.width),
                                @floatFromInt(cached.height),
                                cached.u0,
                                cached.v0,
                                cached.u1,
                                cached.v1,
                                label_col,
                                label_clip,
                            );
                        }
                        tpen += sg.advance_px;
                    }
                }

                if (td.close_rect.w > 0) {
                    const cr = td.close_rect;
                    const cc = if (td.close_hovered) rgba(0xF7, 0x76, 0x8E, 0xFF) else rgba(0x88, 0x92, 0xB0, 0xCC);
                    const box_s: f32 = @max(5.0, @as(f32, @floatFromInt(cr.w)) * 0.55);
                    try self.instances.append(self.allocator, .{
                        .x = @as(f32, @floatFromInt(cr.centerX())) - box_s * 0.5,
                        .y = @as(f32, @floatFromInt(cr.centerY())) - stroke_t * 0.5,
                        .w = box_s,
                        .h = stroke_t,
                        .u0 = 0,
                        .v0 = 0,
                        .u1 = 0,
                        .v1 = 0,
                        .color_rgba = cc,
                        .mode = 0,
                    });
                    if (td.close_hovered) {
                        try self.instances.append(self.allocator, .{
                            .x = @as(f32, @floatFromInt(cr.centerX())) - stroke_t * 0.5,
                            .y = @as(f32, @floatFromInt(cr.centerY())) - box_s * 0.5,
                            .w = stroke_t,
                            .h = box_s,
                            .u0 = 0,
                            .v0 = 0,
                            .u1 = 0,
                            .v1 = 0,
                            .color_rgba = cc,
                            .mode = 0,
                        });
                    }
                }
            }
        }

        if (p.cfg.showTitleBar()) {
            const bw: f32 = @floatFromInt(p.btn_width_px);
            const rm: f32 = @floatFromInt(p.btn_right_margin_px);
            const is_left = (p.cfg.control_placement == .left);
            const controls_left = if (is_left) rm else (fw - rm - bw * 3.0);
            const controls_right = controls_left + bw * 3.0;
            const title_col: u32 = if (p.is_active) rgba(0xA9, 0xB1, 0xD6, 0xFF) else rgba(0x6B, 0x73, 0x94, 0xFF);

            if (!tabs_in_titlebar) {
                var title_x = @round((fw - self.title_total_adv) * 0.5);
                const min_x = if (is_left) (controls_right + 8.0) else 12.0;
                const max_x = if (is_left) (fw - 12.0) else (controls_left - 8.0);
                if (title_x < min_x) title_x = min_x;
                if (title_x + self.title_total_adv > max_x) {
                    title_x = @max(min_x, max_x - self.title_total_adv);
                }
                const title_baseline = @round((tb_h - ch) * 0.5) + baseline;
                var pen_x: f32 = 0;
                for (self.title_glyphs[0..self.title_glyph_count]) |sg| {
                    const cached = try self.glyph_atlas.getOrRasterize(g, sg.font_id, sg.glyph_id, sg.em_px);
                    if (cached.width > 0 and cached.height > 0) {
                        const gx = @round(title_x + pen_x + sg.offset_x) + @as(f32, @floatFromInt(cached.left));
                        const gy = @round(title_baseline - sg.offset_y) + @as(f32, @floatFromInt(cached.top));
                        if (gx + @as(f32, @floatFromInt(cached.width)) < max_x) {
                            try self.instances.append(self.allocator, .{
                                .x = gx,
                                .y = gy,
                                .w = @floatFromInt(cached.width),
                                .h = @floatFromInt(cached.height),
                                .u0 = cached.u0,
                                .v0 = cached.v0,
                                .u1 = cached.u1,
                                .v1 = cached.v1,
                                .color_rgba = title_col,
                                .mode = 1,
                            });
                        }
                    }
                    pen_x += sg.advance_px;
                }
            }

            const ctrl_sz: f32 = @floatFromInt(@max(6, p.ctrl_size_px));
            const ctrl_mode: u32 = if (p.cfg.window_control_style == .circle) 3 else 0;
            const CtrlBtnSpec = struct { kind: WindowBtn, idx: f32, active_rgba: u32, hover_rgba: u32 };
            const btns_right = [_]CtrlBtnSpec{
                .{ .kind = .min, .idx = 0, .active_rgba = rgba(0xD9, 0xB2, 0x5F, 0xFF), .hover_rgba = rgba(0xE8, 0xC6, 0x77, 0xFF) },
                .{ .kind = .max, .idx = 1, .active_rgba = rgba(0x73, 0xAC, 0x75, 0xFF), .hover_rgba = rgba(0x88, 0xC4, 0x8A, 0xFF) },
                .{ .kind = .close, .idx = 2, .active_rgba = rgba(0xC7, 0x67, 0x67, 0xFF), .hover_rgba = rgba(0xE0, 0x79, 0x79, 0xFF) },
            };
            const btns_left = [_]CtrlBtnSpec{
                .{ .kind = .close, .idx = 0, .active_rgba = rgba(0xC7, 0x67, 0x67, 0xFF), .hover_rgba = rgba(0xE0, 0x79, 0x79, 0xFF) },
                .{ .kind = .min, .idx = 1, .active_rgba = rgba(0xD9, 0xB2, 0x5F, 0xFF), .hover_rgba = rgba(0xE8, 0xC6, 0x77, 0xFF) },
                .{ .kind = .max, .idx = 2, .active_rgba = rgba(0x73, 0xAC, 0x75, 0xFF), .hover_rgba = rgba(0x88, 0xC4, 0x8A, 0xFF) },
            };
            const btns = if (is_left) &btns_left else &btns_right;
            for (btns) |b| {
                const bx = controls_left + b.idx * bw;
                const hovered = (p.hovered_btn == b.kind);
                if (hovered) {
                    if (ctrl_mode == 3) {
                        const halo_sz = ctrl_sz + 6.0;
                        try self.instances.append(self.allocator, .{
                            .x = @round(bx + (bw - halo_sz) * 0.5),
                            .y = @round((tb_h - halo_sz) * 0.5),
                            .w = halo_sz,
                            .h = halo_sz,
                            .u0 = 0,
                            .v0 = 0,
                            .u1 = 1,
                            .v1 = 1,
                            .color_rgba = rgba(0xFF, 0xFF, 0xFF, 0x16),
                            .mode = 3,
                        });
                    } else {
                        try self.instances.append(self.allocator, .{ .x = bx + 2.0, .y = 3.0, .w = bw - 4.0, .h = tb_h - 6.0, .u0 = 0, .v0 = 0, .u1 = 0, .v1 = 0, .color_rgba = rgba(0xFF, 0xFF, 0xFF, 0x18), .mode = 0 });
                    }
                }
                const dot_col: u32 = if (hovered)
                    b.hover_rgba
                else if (p.is_active)
                    b.active_rgba
                else
                    rgba(0x4E, 0x56, 0x6E, 0xFF);
                try self.instances.append(self.allocator, .{
                    .x = @round(bx + (bw - ctrl_sz) * 0.5),
                    .y = @round((tb_h - ctrl_sz) * 0.5),
                    .w = ctrl_sz,
                    .h = ctrl_sz,
                    .u0 = 0,
                    .v0 = 0,
                    .u1 = 1,
                    .v1 = 1,
                    .color_rgba = dot_col,
                    .mode = ctrl_mode,
                });
            }
        }

        // Inline tab rename prompt bar
        if (p.rename_prompt_utf8) |prompt_txt| {
            var r_glyphs: [256]bridge.CeShapedGlyph = undefined;
            var r_adv: f32 = 0;
            _ = self.shapeUtf8SingleLine(prompt_txt, &r_glyphs, &r_adv);
            const box_w = @min(fw - 24.0, @max(260.0, r_adv + 24.0));
            const box_h = ch + 12.0;
            const box_x = @round((fw - box_w) * 0.5);
            const box_y: f32 = tb_h + 12.0;
            try self.appendSolidBox(box_x, box_y, box_w, box_h, rgba(0x1B, 0x1F, 0x2A, 0xF2));
            try self.appendSolidBox(box_x, box_y + box_h - 2.0, box_w, 2.0, p.cfg.cursor_color.toRgbaU32(0xFF));
            _ = try self.drawSingleLineText(box_x + 12.0, box_y + 6.0 + baseline, box_x + box_w - 8.0, prompt_txt, p.cfg.foreground_color.toRgbaU32(0xFF));
        }

        // Compact top-right search bar overlay
        if (p.search_overlay) |so| {
            if (so.visible and p.client_w >= 120 and p.client_h >= 60) {
                const top_anchor: f32 = blk: {
                    if (p.tab_strip_rect) |sr| {
                        if (sr.y >= @as(i32, @intFromFloat(tb_h)) and sr.y < @as(i32, @intCast(p.client_h / 2))) {
                            break :blk @floatFromInt(sr.bottom() + 6);
                        }
                    }
                    break :blk tb_h + 8.0;
                };
                const bar_w: f32 = @min(fw - 16.0, 454.0);
                const bar_h: f32 = @max(26.0, ch + 12.0);
                const bar_x: f32 = @round(@max(8.0, fw - bar_w - 10.0));
                const bar_y: f32 = @round(@min(top_anchor, fh - bar_h - 8.0));

                const bar_bg = if (self.env_high_contrast) rgba(0x00, 0x00, 0x00, 0xFA) else rgba(0x16, 0x19, 0x23, 0xF5);
                const border_col = if (so.has_error)
                    rgba(0xE0, 0x6C, 0x75, 0xFF)
                else if (self.env_high_contrast)
                    rgba(0xFF, 0xFF, 0xFF, 0xFF)
                else
                    rgba(0xFF, 0xFF, 0xFF, 0x28);
                const accent_col = if (so.has_error)
                    rgba(0xE0, 0x6C, 0x75, 0xFF)
                else
                    p.cfg.cursor_color.toRgbaU32(0xFF);
                const text_col = if (self.env_high_contrast) rgba(0xFF, 0xFF, 0xFF, 0xFF) else p.cfg.foreground_color.toRgbaU32(0xFF);
                const muted_col = rgba(0x88, 0x92, 0xAE, 0xFF);

                try self.appendSolidBox(bar_x, bar_y, bar_w, bar_h, bar_bg);
                try self.appendSolidBox(bar_x, bar_y, bar_w, 1.0, border_col);
                try self.appendSolidBox(bar_x, bar_y, 1.0, bar_h, border_col);
                try self.appendSolidBox(bar_x + bar_w - 1.0, bar_y, 1.0, bar_h, border_col);
                try self.appendSolidBox(bar_x, bar_y + bar_h - 2.0, bar_w, 2.0, accent_col);

                const bar_x_i: i32 = @intFromFloat(bar_x);
                const bar_y_i: i32 = @intFromFloat(bar_y);
                const bar_w_i: i32 = @intFromFloat(bar_w);
                const bar_h_i: i32 = @intFromFloat(bar_h);

                var rx = bar_x + bar_w - 6.0;
                const btn_h = bar_h - 8.0;
                const btn_y = bar_y + 4.0;
                const btn_y_i: i32 = @intFromFloat(btn_y);
                const btn_h_i: i32 = @intFromFloat(btn_h);
                const txt_base = bar_y + @round((bar_h - ch) * 0.5) + baseline;

                const BtnSpec = struct { w: f32, label: []const u8, active: bool, is_accent: bool };
                const scope_lbl: []const u8 = switch (so.scope) {
                    .pane => "Pane",
                    .tab => "Tab",
                    .window => "Win",
                    .command => "Cmd",
                };
                const btns = [_]BtnSpec{
                    .{ .w = 22.0, .label = "x", .active = false, .is_accent = false },
                    .{ .w = 22.0, .label = ">", .active = false, .is_accent = false },
                    .{ .w = 22.0, .label = "<", .active = false, .is_accent = false },
                    .{ .w = 48.0, .label = scope_lbl, .active = so.scope != .pane, .is_accent = true },
                    .{ .w = 26.0, .label = ".*", .active = so.use_regex, .is_accent = true },
                    .{ .w = 26.0, .label = "Aa", .active = so.case_sensitive, .is_accent = true },
                };
                var rects_tmp: [6]layout.RectI = undefined;
                for (btns, 0..) |b, bi| {
                    rx -= b.w;
                    const pill_bg = if (b.active and b.is_accent)
                        p.cfg.cursor_color.toRgbaU32(0x44)
                    else
                        rgba(0xFF, 0xFF, 0xFF, 0x0F);
                    try self.appendSolidBox(rx, btn_y, b.w, btn_h, pill_bg);
                    if (b.active and b.is_accent) {
                        try self.appendSolidBox(rx, btn_y + btn_h - 1.5, b.w, 1.5, accent_col);
                    }
                    _ = try self.drawSingleLineText(rx + 4.0, txt_base, rx + b.w - 2.0, b.label, if (b.active) text_col else rgba(0xC8, 0xD0, 0xE6, 0xFF));
                    rects_tmp[bi] = .{ .x = @intFromFloat(rx), .y = btn_y_i, .w = @intFromFloat(b.w), .h = btn_h_i };
                    rx -= 3.0;
                }

                var cnt_buf: [32]u8 = undefined;
                const cnt_txt: []const u8 = if (so.has_error)
                    "err"
                else if (so.query_utf8.len == 0)
                    ""
                else if (so.total_matches == 0)
                    if (so.truncated) "partial: 0" else "0/0"
                else if (so.truncated)
                    std.fmt.bufPrint(&cnt_buf, "partial: {d}", .{so.total_matches}) catch "partial"
                else if (so.current_one_based > 0)
                    std.fmt.bufPrint(&cnt_buf, "{d}/{d}", .{ so.current_one_based, so.total_matches }) catch "?"
                else
                    std.fmt.bufPrint(&cnt_buf, "0/{d}", .{so.total_matches}) catch "?";

                const cnt_w: f32 = if (cnt_txt.len > 0) @max(42.0, @as(f32, @floatFromInt(cnt_txt.len)) * cw + 6.0) else 6.0;
                rx -= cnt_w;
                if (cnt_txt.len > 0) {
                    const cnt_col = if (so.has_error) rgba(0xE0, 0x6C, 0x75, 0xFF) else if (so.total_matches == 0) rgba(0xE0, 0xB8, 0x72, 0xFF) else muted_col;
                    _ = try self.drawSingleLineText(rx, txt_base, rx + cnt_w, cnt_txt, cnt_col);
                }

                const q_left = bar_x + 8.0;
                const q_max = @max(q_left + 12.0, rx - 4.0);
                if (so.query_utf8.len == 0) {
                    _ = try self.drawSingleLineText(q_left, txt_base, q_max, "Find...", muted_col);
                    try self.appendSolidBox(q_left, bar_y + 5.0, 1.5, bar_h - 10.0, accent_col);
                } else {
                    const q_adv = try self.drawSingleLineText(q_left, txt_base, q_max, so.query_utf8, text_col);
                    try self.appendSolidBox(@min(q_max - 2.0, q_left + q_adv + 1.0), bar_y + 5.0, 1.5, bar_h - 10.0, accent_col);
                }

                if (so.has_error and so.error_utf8.len > 0) {
                    const err_y = bar_y + bar_h + 2.0;
                    const err_h = ch + 6.0;
                    try self.appendSolidBox(bar_x, err_y, bar_w, err_h, rgba(0x2B, 0x16, 0x1B, 0xF5));
                    _ = try self.drawSingleLineText(bar_x + 8.0, err_y + 3.0 + baseline, bar_x + bar_w - 6.0, so.error_utf8, rgba(0xF7, 0x76, 0x8E, 0xFF));
                }

                self.search_bar_rects = .{
                    .visible = true,
                    .box = .{ .x = bar_x_i, .y = bar_y_i, .w = bar_w_i, .h = bar_h_i },
                    .close_btn = rects_tmp[0],
                    .next_btn = rects_tmp[1],
                    .prev_btn = rects_tmp[2],
                    .scope_btn = rects_tmp[3],
                    .regex_btn = rects_tmp[4],
                    .case_btn = rects_tmp[5],
                };
            }
        }

        if (p.modal_overlay) |mo| {
            if (mo.visible and p.client_w >= 200 and p.client_h >= 120) {
                const row_h: f32 = @max(22.0, ch + 6.0);
                const box_w: f32 = @min(fw - 32.0, 620.0);
                const top_margin = @max(8.0, tb_h + 8.0);
                const max_box_h = @max(0, fh - top_margin - 8.0);
                var hdr_h: f32 = if (mo.subtitle_utf8.len > 0) (ch * 2.0 + 18.0) else (ch + 16.0);
                const footer_limit: usize = @intFromFloat(@max(0, @floor((max_box_h - hdr_h - row_h - 10) / @max(1, ch))));
                var footer = try self.wrapModalFooter(mo.footer_utf8, box_w - 24, footer_limit);
                const condensed = footer.truncated;
                if (condensed) {
                    footer = try self.wrapModalFooter("Resize | Esc", box_w - 24, @max(1, footer_limit));
                    if (footer.truncated) footer = try self.wrapModalFooter("Esc", box_w - 24, 1);
                }
                var ftr_h: f32 = if (footer.len != 0) @as(f32, @floatFromInt(footer.len)) * ch + 10 else 8;
                const compact = max_box_h < hdr_h + ftr_h;
                if (compact) {
                    hdr_h = 0;
                    footer = try self.wrapModalFooter("Esc", box_w - 24, 1);
                    ftr_h = @min(max_box_h, ch + 10);
                }
                const wanted_rows: usize = if (compact) 0 else @min(mo.items.len, 12);
                const max_vis_rows: usize = @min(wanted_rows, @as(usize, @intFromFloat(@max(0, @floor((max_box_h - hdr_h - ftr_h) / row_h)))));
                const box_h: f32 = @min(max_box_h, hdr_h + @as(f32, @floatFromInt(max_vis_rows)) * row_h + ftr_h);
                const box_x: f32 = @round((fw - box_w) * 0.5);
                const box_y: f32 = @round(@max(top_margin, (fh - box_h) * 0.5));
                var row_first: usize = 0;
                if (max_vis_rows > 0) {
                    for (mo.items, 0..) |item, index| if (item.selected and index >= max_vis_rows) {
                        row_first = index - max_vis_rows + 1;
                        break;
                    };
                }

                const panel_bg = if (self.env_high_contrast) rgba(0x00, 0x00, 0x00, 0xFC) else rgba(0x14, 0x17, 0x20, 0xF7);
                const border_col = if (self.env_high_contrast) rgba(0xFF, 0xFF, 0xFF, 0xFF) else rgba(0xFF, 0xFF, 0xFF, 0x2A);
                const accent_col = p.cfg.cursor_color.toRgbaU32(0xFF);
                const fg_col = if (self.env_high_contrast) rgba(0xFF, 0xFF, 0xFF, 0xFF) else p.cfg.foreground_color.toRgbaU32(0xFF);
                const muted_col = rgba(0x8A, 0x95, 0xB2, 0xFF);

                try self.appendSolidBox(box_x, box_y, box_w, box_h, panel_bg);
                try self.appendSolidBox(box_x, box_y, box_w, 1.0, border_col);
                try self.appendSolidBox(box_x, box_y + box_h - 1.0, box_w, 1.0, border_col);
                try self.appendSolidBox(box_x, box_y, 1.0, box_h, border_col);
                try self.appendSolidBox(box_x + box_w - 1.0, box_y, 1.0, box_h, border_col);
                try self.appendSolidBox(box_x, box_y, box_w, 2.0, accent_col);

                const close_w: f32 = 22.0;
                const close_h: f32 = 20.0;
                const close_x: f32 = box_x + box_w - close_w - 8.0;
                const close_y: f32 = box_y + 6.0;
                try self.appendSolidBox(close_x, close_y, close_w, close_h, rgba(0xFF, 0xFF, 0xFF, 0x14));
                _ = try self.drawSingleLineText(close_x + 6.0, close_y + 2.0 + baseline, close_x + close_w - 2.0, "x", fg_col);

                if (!compact) _ = try self.drawSingleLineText(box_x + 12.0, box_y + 7.0 + baseline, close_x - 6.0, mo.title_utf8, fg_col);
                if (!compact and mo.subtitle_utf8.len > 0) {
                    _ = try self.drawSingleLineText(box_x + 12.0, box_y + 9.0 + ch + baseline, box_x + box_w - 12.0, mo.subtitle_utf8, accent_col);
                }
                if (!compact) try self.appendSolidBox(box_x + 8.0, box_y + hdr_h - 3.0, box_w - 16.0, 1.0, rgba(0xFF, 0xFF, 0xFF, 0x16));

                self.modal_rects = .{
                    .visible = true,
                    .box = .{
                        .x = @intFromFloat(box_x),
                        .y = @intFromFloat(box_y),
                        .w = @intFromFloat(box_w),
                        .h = @intFromFloat(box_h),
                    },
                    .close_btn = .{
                        .x = @intFromFloat(close_x),
                        .y = @intFromFloat(close_y),
                        .w = @intFromFloat(close_w),
                        .h = @intFromFloat(close_h),
                    },
                    .row_count = max_vis_rows,
                    .row_first = row_first,
                    .footer = .{ .x = @intFromFloat(box_x + 12), .y = @intFromFloat(box_y + box_h - ftr_h), .w = @intFromFloat(box_w - 24), .h = @intFromFloat(ftr_h) },
                    .footer_lines = footer.len,
                    .footer_condensed = condensed or compact,
                };

                var ry = box_y + hdr_h;
                for (mo.items[row_first..][0..max_vis_rows], 0..) |item, ri| {
                    if (ry + row_h > box_y + box_h - ftr_h + 2.0) break;
                    if (item.selected) {
                        try self.appendSolidBox(box_x + 6.0, ry + 1.0, box_w - 12.0, row_h - 2.0, if (self.env_high_contrast) rgba(0x30, 0x30, 0x30, 0xFF) else p.cfg.selection_background.toRgbaU32(0xAA));
                        try self.appendSolidBox(box_x + 6.0, ry + 1.0, 3.0, row_h - 2.0, if (self.env_high_contrast) rgba(0xFF, 0xFF, 0xFF, 0xFF) else accent_col);
                    } else if (ri % 2 == 1 and !mo.interactive_rows) {
                        try self.appendSolidBox(box_x + 6.0, ry, box_w - 12.0, row_h, rgba(0xFF, 0xFF, 0xFF, 0x06));
                    }

                    const badge_space: f32 = if (item.badge_utf8.len > 0) @max(68.0, @as(f32, @floatFromInt(item.badge_utf8.len)) * cw + 14.0) else 8.0;
                    const text_max_x = box_x + box_w - badge_space - 10.0;
                    const text_base = ry + @round((row_h - ch) * 0.5) + baseline;
                    _ = try self.drawSingleLineText(box_x + 14.0, text_base, text_max_x, item.text_utf8, fg_col);
                    if (item.badge_utf8.len > 0) {
                        _ = try self.drawSingleLineText(text_max_x + 4.0, text_base, box_x + box_w - 10.0, item.badge_utf8, muted_col);
                    }

                    self.modal_rects.row_rects[ri] = .{
                        .x = @intFromFloat(box_x + 6.0),
                        .y = @intFromFloat(ry),
                        .w = @intFromFloat(box_w - 12.0),
                        .h = @intFromFloat(row_h),
                    };
                    ry += row_h;
                }

                for (footer.lines[0..footer.len], 0..) |line, index| {
                    _ = try self.drawSingleLineText(box_x + 12.0, box_y + box_h - ftr_h + 2.0 + baseline + @as(f32, @floatFromInt(index)) * ch, box_x + box_w - 12.0, line, muted_col);
                }
            }
        }

        if (p.status_banner_utf8) |st_msg| {
            if (st_msg.len > 0 and p.client_w >= 160) {
                var st_glyphs: [256]bridge.CeShapedGlyph = undefined;
                var st_adv: f32 = 0;
                _ = self.shapeUtf8SingleLine(st_msg, &st_glyphs, &st_adv);
                const bw = @min(fw - 20.0, @max(140.0, st_adv + 20.0));
                const bh = ch + 10.0;
                const bx = fw - bw - 10.0;
                const by = fh - bh - 10.0;
                try self.appendSolidBox(bx, by, bw, bh, rgba(0x16, 0x19, 0x23, 0xF0));
                try self.appendSolidBox(bx, by + bh - 2.0, bw, 2.0, p.cfg.cursor_color.toRgbaU32(0xFF));
                _ = try self.drawSingleLineText(bx + 10.0, by + 5.0 + baseline, bx + bw - 8.0, st_msg, p.cfg.foreground_color.toRgbaU32(0xFF));
            }
        }

        if (self.bell_flash_until_qpc != 0) {
            var now_qpc: i64 = 0;
            _ = w32.QueryPerformanceCounter(&now_qpc);
            if (now_qpc < self.bell_flash_until_qpc) {
                try self.instances.append(self.allocator, .{ .x = 0, .y = 0, .w = fw, .h = fh, .u0 = 0, .v0 = 0, .u1 = 0, .v1 = 0, .color_rgba = rgba(0xFF, 0xFF, 0xFF, 0x14), .mode = 0 });
            } else {
                self.bell_flash_until_qpc = 0;
            }
        }
    }
};
