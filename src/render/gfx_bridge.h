#pragma once
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct CeGfxCtx CeGfxCtx;

typedef struct CeQuadInstance {
    float x;
    float y;
    float w;
    float h;
    float u0;
    float v0;
    float u1;
    float v1;
    uint32_t color_rgba;
    uint32_t mode; // 0 = solid premul rect, 1 = R8 glyph, 2 = premul RGBA tex, 3 = SDF circle
} CeQuadInstance;

typedef struct CeShapedGlyph {
    uint32_t font_id;
    uint16_t glyph_id;
    uint16_t cluster_col;
    uint16_t cluster_col_span;
    uint8_t is_color_layer;
    uint8_t _pad0;
    float em_px;
    float advance_px;
    float offset_x;
    float offset_y;
    uint32_t color_rgba;
} CeShapedGlyph;

typedef struct CeGlyphBitmap {
    int32_t left;
    int32_t top;
    uint32_t width;
    uint32_t height;
} CeGlyphBitmap;

typedef struct CeCellMetrics {
    int32_t cell_w;
    int32_t cell_h;
    int32_t baseline_y;
    float em_px;
    uint32_t primary_font_id;
    uint32_t bold_font_id;
    uint32_t italic_font_id;
    uint32_t bold_italic_font_id;
    uint32_t nerd_font_id;
    uint8_t primary_found;
    uint8_t nerd_found;
    uint8_t _pad[2];
} CeCellMetrics;

CeGfxCtx *ce_gfx_create(
    void *hwnd,
    uint32_t width_px,
    uint32_t height_px,
    const uint8_t *vs_bytes,
    uint32_t vs_len,
    const uint8_t *ps_bytes,
    uint32_t ps_len,
    uint32_t max_instances,
    uint32_t atlas_size,
    uint8_t debug_layer,
    int32_t *out_hr
);

void ce_gfx_destroy(CeGfxCtx *ctx);
int32_t ce_gfx_resize(CeGfxCtx *ctx, uint32_t width_px, uint32_t height_px);
void ce_gfx_trim(CeGfxCtx *ctx);
int32_t ce_gfx_set_backdrop(void *hwnd, uint32_t backdrop_mode);
uint8_t ce_gfx_check_opaque_env(uint8_t *out_high_contrast, uint32_t *out_hc_fg_rgba, uint32_t *out_hc_bg_rgba);
uint32_t ce_gfx_wait_frame(CeGfxCtx *ctx, uint32_t timeout_ms);
int32_t ce_gfx_register_occlusion(CeGfxCtx *ctx, void *hwnd, uint32_t msg_id);
void ce_gfx_unregister_occlusion(CeGfxCtx *ctx);
int32_t ce_gfx_test_occlusion(CeGfxCtx *ctx);
int32_t ce_gfx_get_device_removed_reason(CeGfxCtx *ctx);

void ce_gfx_upload_atlas_rect(
    CeGfxCtx *ctx,
    uint32_t x,
    uint32_t y,
    uint32_t w,
    uint32_t h,
    const uint8_t *pixels,
    uint32_t stride
);

int32_t ce_gfx_upload_image(
    CeGfxCtx *ctx,
    uint32_t w,
    uint32_t h,
    const uint8_t *premul_rgba
);

int32_t ce_gfx_render_and_present(
    CeGfxCtx *ctx,
    const CeQuadInstance *instances,
    uint32_t count,
    uint32_t width_px,
    uint32_t height_px,
    uint32_t sync_interval,
    int64_t *out_prep_done_qpc,
    int64_t *out_present_enter_qpc,
    int64_t *out_present_exit_qpc
);

typedef struct CeImageView CeImageView;
typedef struct CeImageDraw {
    uint32_t instance;
    CeImageView *view;
} CeImageDraw;

CeImageView *ce_gfx_create_image(CeGfxCtx *ctx, uint32_t w, uint32_t h, const uint8_t *pixels, size_t len);
void ce_gfx_release_image(CeImageView *view);
int32_t ce_gfx_render_with_images(
    CeGfxCtx *ctx, const CeQuadInstance *instances, uint32_t count,
    uint32_t width_px, uint32_t height_px, uint32_t sync_interval,
    int64_t *out_prep_done_qpc, int64_t *out_present_enter_qpc, int64_t *out_present_exit_qpc,
    const CeImageDraw *images, size_t image_count);

int32_t ce_dw_resolve_fonts(
    CeGfxCtx *ctx,
    const uint16_t *family_utf16,
    const uint16_t *fallback_utf16,
    float font_size_pt,
    uint32_t font_weight,
    int32_t cell_spacing_x,
    int32_t cell_spacing_y,
    uint32_t dpi,
    CeCellMetrics *out_metrics
);

int32_t ce_dw_shape_run(
    CeGfxCtx *ctx,
    const uint16_t *utf16,
    uint32_t utf16_len,
    const uint16_t *utf16_cols,
    const uint8_t *col_widths,
    uint8_t is_bold,
    uint8_t is_italic,
    uint8_t enable_ligatures,
    const CeCellMetrics *metrics,
    CeShapedGlyph *out_glyphs,
    uint32_t max_glyphs,
    uint32_t *out_count
);

int32_t ce_dw_rasterize_glyph(
    CeGfxCtx *ctx,
    uint32_t font_id,
    uint16_t glyph_id,
    float em_px,
    CeGlyphBitmap *out_bmp,
    uint8_t *scratch_buf,
    uint32_t scratch_cap
);

uint32_t ce_dw_get_font_name(
    CeGfxCtx *ctx,
    uint32_t font_id,
    uint8_t *out_utf8,
    uint32_t cap
);

#ifdef __cplusplus
}
#endif

#if TERMINAL_GRAPHICS_CANDIDATE
#ifdef __cplusplus
extern "C" void ce_gfx_test_fail_create(uint32_t stage);
extern "C" uint32_t ce_gfx_test_live_contexts();
#endif
#endif
