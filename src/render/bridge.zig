pub const CeGfxCtx = opaque {};

pub const CeQuadInstance = extern struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    u0: f32,
    v0: f32,
    u1: f32,
    v1: f32,
    color_rgba: u32,
    mode: u32,
};

pub const CeShapedGlyph = extern struct {
    font_id: u32,
    glyph_id: u16,
    cluster_col: u16,
    cluster_col_span: u16,
    is_color_layer: u8,
    _pad0: u8,
    em_px: f32,
    advance_px: f32,
    offset_x: f32,
    offset_y: f32,
    color_rgba: u32,
};

pub const CeGlyphBitmap = extern struct {
    left: i32,
    top: i32,
    width: u32,
    height: u32,
};

pub const CeCellMetrics = extern struct {
    cell_w: i32,
    cell_h: i32,
    baseline_y: i32,
    em_px: f32,
    primary_font_id: u32,
    bold_font_id: u32,
    italic_font_id: u32,
    bold_italic_font_id: u32,
    nerd_font_id: u32,
    primary_found: u8,
    nerd_found: u8,
    _pad: [2]u8,
};

pub extern "c" fn ce_gfx_create(
    hwnd: ?*anyopaque,
    width_px: u32,
    height_px: u32,
    vs_bytes: [*]const u8,
    vs_len: u32,
    ps_bytes: [*]const u8,
    ps_len: u32,
    max_instances: u32,
    atlas_size: u32,
    debug_layer: u8,
    out_hr: *i32,
) ?*CeGfxCtx;

pub extern "c" fn ce_gfx_destroy(ctx: ?*CeGfxCtx) void;
pub extern "c" fn ce_gfx_resize(ctx: *CeGfxCtx, width_px: u32, height_px: u32) i32;
pub extern "c" fn ce_gfx_trim(ctx: *CeGfxCtx) void;
pub extern "c" fn ce_gfx_set_backdrop(hwnd: ?*anyopaque, backdrop_mode: u32) i32;
pub extern "c" fn ce_gfx_check_opaque_env(out_high_contrast: *u8, out_hc_fg_rgba: *u32, out_hc_bg_rgba: *u32) u8;
pub extern "c" fn ce_gfx_wait_frame(ctx: *CeGfxCtx, timeout_ms: u32) u32;
pub extern "c" fn ce_gfx_register_occlusion(ctx: *CeGfxCtx, hwnd: ?*anyopaque, msg_id: u32) i32;
pub extern "c" fn ce_gfx_unregister_occlusion(ctx: *CeGfxCtx) void;
pub extern "c" fn ce_gfx_test_occlusion(ctx: *CeGfxCtx) i32;
pub extern "c" fn ce_gfx_get_device_removed_reason(ctx: *CeGfxCtx) i32;
pub extern "c" fn ce_gfx_upload_atlas_rect(ctx: *CeGfxCtx, x: u32, y: u32, w: u32, h: u32, pixels: [*]const u8, stride: u32) void;
pub extern "c" fn ce_gfx_upload_image(ctx: *CeGfxCtx, w: u32, h: u32, premul_rgba: [*]const u8) i32;
pub extern "c" fn ce_gfx_render_and_present(
    ctx: *CeGfxCtx,
    instances: [*]const CeQuadInstance,
    count: u32,
    width_px: u32,
    height_px: u32,
    sync_interval: u32,
    out_prep_done_qpc: *i64,
    out_present_enter_qpc: *i64,
    out_present_exit_qpc: *i64,
) i32;

pub const CeImageView = opaque {};
pub const CeImageDraw = extern struct {
    instance: u32,
    view: *CeImageView,
};
pub extern "c" fn ce_gfx_create_image(ctx: *CeGfxCtx, w: u32, h: u32, pixels: [*]const u8, len: usize) ?*CeImageView;
pub extern "c" fn ce_gfx_fail_next_test_image(ctx: *CeGfxCtx, stage: u32) void;
pub extern "c" fn ce_gfx_release_image(view: *CeImageView) void;
pub extern "c" fn ce_gfx_request_test_capture(ctx: *CeGfxCtx, path: [*]const u16, len: usize) void;
pub extern "c" fn ce_gfx_render_with_images(
    ctx: *CeGfxCtx,
    instances: [*]const CeQuadInstance,
    count: u32,
    width_px: u32,
    height_px: u32,
    sync_interval: u32,
    out_prep_done_qpc: *i64,
    out_present_enter_qpc: *i64,
    out_present_exit_qpc: *i64,
    images: [*]const CeImageDraw,
    image_count: usize,
) i32;

pub extern "c" fn ce_dw_resolve_fonts(
    ctx: *CeGfxCtx,
    family_utf16: [*:0]const u16,
    fallback_utf16: ?[*:0]const u16,
    font_size_pt: f32,
    font_weight: u32,
    cell_spacing_x: i32,
    cell_spacing_y: i32,
    dpi: u32,
    out_metrics: *CeCellMetrics,
) i32;

pub extern "c" fn ce_dw_shape_run(
    ctx: *CeGfxCtx,
    utf16: [*]const u16,
    utf16_len: u32,
    utf16_cols: [*]const u16,
    col_widths: [*]const u8,
    is_bold: u8,
    is_italic: u8,
    enable_ligatures: u8,
    metrics: *const CeCellMetrics,
    out_glyphs: [*]CeShapedGlyph,
    max_glyphs: u32,
    out_count: *u32,
) i32;

pub extern "c" fn ce_dw_rasterize_glyph(
    ctx: *CeGfxCtx,
    font_id: u32,
    glyph_id: u16,
    em_px: f32,
    out_bmp: *CeGlyphBitmap,
    scratch_buf: [*]u8,
    scratch_cap: u32,
) i32;

pub extern "c" fn ce_dw_get_font_name(ctx: *CeGfxCtx, font_id: u32, out_utf8: [*]u8, cap: u32) u32;
pub extern "c" fn ce_gfx_test_fail_create(stage: u32) void;
pub extern "c" fn ce_gfx_test_live_contexts() u32;
