const std = @import("std");
const c = @import("ghostty");
const search_engine = @import("../search/engine.zig");

pub const DecorationKind = enum(u8) {
    single_ul,
    double_ul,
    curly_ul,
    dotted_ul,
    dashed_ul,
    strikethrough,
    overline,
};

pub const CellBgRect = struct {
    col: u16,
    row: u16,
    span: u16,
    rgba: u32,
};

pub const DecorationSpan = struct {
    col: u16,
    row: u16,
    span: u16,
    kind: DecorationKind,
    rgba: u32,
};

pub const ShapedCellGlyph = struct {
    row: u16,
    col: u16,
    col_span: u16,
    font_id: u32,
    glyph_id: u16,
    em_px: f32,
    pen_offset_x: f32,
    offset_x: f32,
    offset_y: f32,
    rgba: u32,
    is_block_cursor_cell: bool,
};

pub const PaneRenderCache = struct {
    cached_bgs: std.ArrayListUnmanaged(CellBgRect) = .empty,
    cached_decs: std.ArrayListUnmanaged(DecorationSpan) = .empty,
    cached_glyphs: std.ArrayListUnmanaged(ShapedCellGlyph) = .empty,
    cached_search: std.ArrayListUnmanaged(search_engine.ViewportMatchRect) = .empty,

    cursor_visible: bool = true,
    cursor_x: u16 = 0,
    cursor_y: u16 = 0,
    cursor_style: c.GhosttyCursorStyle = c.GHOSTTY_CURSOR_STYLE_BLOCK,
    cursor_wide_tail: bool = false,
    cursor_color: u32 = 0xFFF7A27A,
    last_synced_active: bool = true,
    last_synced_blink_on: bool = true,
    has_synced: bool = false,

    pub fn deinit(self: *PaneRenderCache, allocator: std.mem.Allocator) void {
        self.cached_bgs.deinit(allocator);
        self.cached_decs.deinit(allocator);
        self.cached_glyphs.deinit(allocator);
        self.cached_search.deinit(allocator);
    }
};
