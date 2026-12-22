#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <d3d11_1.h>
#include <dxgi1_3.h>
#include <dcomp.h>
#include <dwmapi.h>
#include <dwrite_3.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include "gfx_bridge.h"

#if TERMINAL_SHAPING_TESTS
#include <stdio.h>
static bool shaping_trace = false;
#endif

#if TERMINAL_GRAPHICS_CANDIDATE
static thread_local uint32_t test_create_stage = 0;
static thread_local uint32_t test_live_contexts = 0;
extern "C" void ce_gfx_test_fail_create(uint32_t stage) { test_create_stage = stage; }
extern "C" uint32_t ce_gfx_test_live_contexts() { return test_live_contexts; }
#endif

#ifndef DWRITE_E_NOCOLOR
#define DWRITE_E_NOCOLOR ((HRESULT)0x8898500CL)
#endif

template <typename T>
struct ComPtr {
    T *p = nullptr;
    ComPtr() = default;
    ~ComPtr() { reset(); }
    ComPtr(const ComPtr &) = delete;
    ComPtr &operator=(const ComPtr &) = delete;
    void reset(T *np = nullptr) {
        if (p) p->Release();
        p = np;
    }
    T *get() const { return p; }
    T **put() {
        reset();
        return &p;
    }
    T *operator->() const { return p; }
    explicit operator bool() const { return p != nullptr; }
};

struct FontFileKey {
    IUnknown *loader_id = nullptr; // owning canonical IUnknown
    uint8_t *bytes = nullptr;
    uint32_t len = 0;
};

struct FontFaceEntry {
    IDWriteFontFace *face = nullptr;
    IUnknown *face_id = nullptr; // owning canonical IUnknown
    uint32_t face_index = 0;
    DWRITE_FONT_SIMULATIONS simulations = DWRITE_FONT_SIMULATIONS_NONE;
    bool key_valid = false;
    FontFileKey *files = nullptr;
    uint32_t file_count = 0;
    DWRITE_FONT_AXIS_VALUE *axes = nullptr;
    uint32_t axis_count = 0;
    wchar_t name_utf16[64] = {};

    FontFaceEntry() = default;
    ~FontFaceEntry() { reset_key(); }
    FontFaceEntry(const FontFaceEntry &) = delete;
    FontFaceEntry &operator=(const FontFaceEntry &) = delete;

    void clear_key_data() {
        key_valid = false;
        if (files) {
            for (uint32_t i = 0; i < file_count; ++i) {
                if (files[i].loader_id) files[i].loader_id->Release();
                free(files[i].bytes);
            }
            free(files);
            files = nullptr;
        }
        file_count = 0;
        free(axes);
        axes = nullptr;
        axis_count = 0;
    }

    void reset_key() {
        clear_key_data();
        if (face_id) {
            face_id->Release();
            face_id = nullptr;
        }
    }
};

struct CeGfxCtx {
    ComPtr<ID3D11Device> d3d_device;
    ComPtr<ID3D11DeviceContext> d3d_ctx;
    ComPtr<IDXGIDevice> dxgi_device;
    ComPtr<IDXGIDevice3> dxgi_device3;
    ComPtr<IDXGIFactory2> dxgi_factory;
    ComPtr<IDXGISwapChain1> swap_chain1;
    ComPtr<IDXGISwapChain2> swap_chain2;
    ComPtr<ID3D11RenderTargetView> rtv;
    HANDLE waitable_handle = nullptr;
    DWORD occlusion_cookie = 0;

    ComPtr<IDCompositionDevice> dcomp_device;
    ComPtr<IDCompositionTarget> dcomp_target;
    ComPtr<IDCompositionVisual> dcomp_visual;

    ComPtr<ID3D11VertexShader> vs;
    ComPtr<ID3D11PixelShader> ps;
    ComPtr<ID3D11InputLayout> input_layout;
    ComPtr<ID3D11Buffer> cbuffer;
    ComPtr<ID3D11Buffer> instance_vb;
    ComPtr<ID3D11BlendState> blend_premul;
    ComPtr<ID3D11RasterizerState> rast_state;
    ComPtr<ID3D11SamplerState> samp_point;
    ComPtr<ID3D11SamplerState> samp_linear;

    ComPtr<ID3D11Texture2D> atlas_tex;
    ComPtr<ID3D11ShaderResourceView> atlas_srv;
    ComPtr<ID3D11Texture2D> image_tex;
    ComPtr<ID3D11ShaderResourceView> image_srv;
    uint32_t max_instances = 0;
    uint32_t atlas_size = 0;
    uint32_t swap_w = 0;
    uint32_t swap_h = 0;
    uint32_t image_w = 0;
    uint32_t image_h = 0;
#if TERMINAL_GRAPHICS_CANDIDATE
    wchar_t capture_path[1024] = {};
    uint32_t test_image_failure = 0;
#endif

    ComPtr<IDWriteFactory> dw_factory;
    ComPtr<IDWriteFactory2> dw_factory2;
    ComPtr<IDWriteFactory4> dw_factory4;
    ComPtr<IDWriteTextAnalyzer> dw_analyzer;
    ComPtr<IDWriteFontCollection> dw_sys_fonts;
    ComPtr<IDWriteFontFallback> dw_fallback;
    ComPtr<IDWriteRenderingParams> dw_params;

    static const uint32_t MAX_FONTS = 64;
    FontFaceEntry fonts[MAX_FONTS] = {};
    uint32_t font_count = 0;
};

struct FrameCb {
    float inv_viewport_w;
    float inv_viewport_h;
    float pad0;
    float pad1;
};

struct ScriptSpan {
    UINT32 pos;
    UINT32 len;
    DWRITE_SCRIPT_ANALYSIS sa;
};

class TextSourceSink final : public IDWriteTextAnalysisSource, public IDWriteTextAnalysisSink {
public:
    const WCHAR *text;
    UINT32 length;
    ScriptSpan spans[64];
    UINT32 span_count;
    // The renderer supplies at most 1024 UTF-16 units per run. Unlike script
    // runs, bidi runs can alternate at every unit (including across fonts).
    static constexpr UINT32 MAX_BIDI_SPANS = 1024;
    struct BidiSpan { UINT32 pos, len; UINT8 level; } bidi_spans[MAX_BIDI_SPANS];
    UINT32 bidi_count = 0;

    UINT8 bidi_level_at(UINT32 pos) const {
        for (UINT32 i = 0; i < bidi_count; ++i) {
            if (pos >= bidi_spans[i].pos && pos - bidi_spans[i].pos < bidi_spans[i].len)
                return bidi_spans[i].level;
        }
        return 0;
    }

    TextSourceSink(const WCHAR *t, UINT32 l) : text(t), length(l), span_count(0) {}

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **ppv) override {
        if (!ppv) return E_POINTER;
        if (IsEqualGUID(riid, IID_IUnknown) ||
            IsEqualGUID(riid, __uuidof(IDWriteTextAnalysisSource))) {
            *ppv = static_cast<IDWriteTextAnalysisSource *>(this);
            AddRef();
            return S_OK;
        }
        if (IsEqualGUID(riid, __uuidof(IDWriteTextAnalysisSink))) {
            *ppv = static_cast<IDWriteTextAnalysisSink *>(this);
            AddRef();
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return 2; }
    ULONG STDMETHODCALLTYPE Release() override { return 1; }

    HRESULT STDMETHODCALLTYPE GetTextAtPosition(UINT32 textPosition, const WCHAR **textString, UINT32 *textLength) override {
        if (textPosition >= length) {
            *textString = nullptr;
            *textLength = 0;
        } else {
            *textString = text + textPosition;
            *textLength = length - textPosition;
        }
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE GetTextBeforePosition(UINT32 textPosition, const WCHAR **textString, UINT32 *textLength) override {
        if (textPosition == 0 || textPosition > length) {
            *textString = nullptr;
            *textLength = 0;
        } else {
            *textString = text;
            *textLength = textPosition;
        }
        return S_OK;
    }

    DWRITE_READING_DIRECTION STDMETHODCALLTYPE GetParagraphReadingDirection() override {
        return DWRITE_READING_DIRECTION_LEFT_TO_RIGHT;
    }

    HRESULT STDMETHODCALLTYPE GetLocaleName(UINT32 textPosition, UINT32 *textLength, const WCHAR **localeName) override {
        *textLength = (textPosition < length) ? (length - textPosition) : 0;
        *localeName = L"en-US";
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE GetNumberSubstitution(UINT32 textPosition, UINT32 *textLength, IDWriteNumberSubstitution **numberSubstitution) override {
        *textLength = (textPosition < length) ? (length - textPosition) : 0;
        *numberSubstitution = nullptr;
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE SetScriptAnalysis(UINT32 textPosition, UINT32 textLength, const DWRITE_SCRIPT_ANALYSIS *scriptAnalysis) override {
        if (span_count < 64 && textLength > 0) {
            spans[span_count++] = { textPosition, textLength, *scriptAnalysis };
        }
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE SetLineBreakpoints(UINT32, UINT32, const DWRITE_LINE_BREAKPOINT *) override {
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE SetBidiLevel(UINT32 pos, UINT32 len, UINT8, UINT8 resolved) override {
        if (len == 0) return S_OK;
        if (bidi_count == MAX_BIDI_SPANS) return E_OUTOFMEMORY;
        bidi_spans[bidi_count++] = {pos, len, resolved};
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE SetNumberSubstitution(UINT32, UINT32, IDWriteNumberSubstitution *) override {
        return S_OK;
    }
};

static HRESULT create_rtv(CeGfxCtx *ctx) {
    ComPtr<ID3D11Texture2D> back;
    HRESULT hr = ctx->swap_chain1->GetBuffer(0, __uuidof(ID3D11Texture2D), reinterpret_cast<void **>(back.put()));
    if (FAILED(hr)) return hr;
    return ctx->d3d_device->CreateRenderTargetView(back.get(), nullptr, ctx->rtv.put());
}

static IUnknown *canonical_unknown(IUnknown *obj) {
    if (!obj) return nullptr;
    IUnknown *unk = nullptr;
    if (FAILED(obj->QueryInterface(__uuidof(IUnknown), reinterpret_cast<void **>(&unk)))) return nullptr;
    return unk;
}

static void extract_font_face_key(IDWriteFontFace *face, FontFaceEntry *out) {
    out->face_id = canonical_unknown(face);
    out->face_index = face->GetIndex();
    out->simulations = face->GetSimulations();

    // DirectWrite reference keys are variable-length and unique only within
    // their IDWriteFontFileLoader. Never truncate them or drop loader scope.
    UINT32 file_count = 0;
    HRESULT hr = face->GetFiles(&file_count, nullptr);
    if ((SUCCEEDED(hr) || hr == HRESULT_FROM_WIN32(ERROR_INSUFFICIENT_BUFFER)) &&
        file_count > 0 && file_count <= 16) {
        IDWriteFontFile **raw_files = (IDWriteFontFile **)calloc(file_count, sizeof(IDWriteFontFile *));
        FontFileKey *keys = (FontFileKey *)calloc(file_count, sizeof(FontFileKey));
        if (raw_files && keys) {
            bool ok = SUCCEEDED(face->GetFiles(&file_count, raw_files));
            for (UINT32 i = 0; ok && i < file_count; ++i) {
                if (!raw_files[i]) { ok = false; break; }
                ComPtr<IDWriteFontFileLoader> loader;
                const void *ref_key = nullptr;
                UINT32 ref_size = 0;
                if (FAILED(raw_files[i]->GetLoader(loader.put())) || !loader ||
                    FAILED(raw_files[i]->GetReferenceKey(&ref_key, &ref_size)) ||
                    (ref_size > 0 && !ref_key)) {
                    ok = false;
                    break;
                }
                keys[i].loader_id = canonical_unknown(loader.get());
                if (!keys[i].loader_id) { ok = false; break; }
                if (ref_size > 0) {
                    keys[i].bytes = (uint8_t *)malloc(ref_size);
                    if (!keys[i].bytes) { ok = false; break; }
                    memcpy(keys[i].bytes, ref_key, ref_size);
                    keys[i].len = ref_size;
                }
            }
            for (UINT32 i = 0; i < file_count; ++i) {
                if (raw_files[i]) raw_files[i]->Release();
            }
            free(raw_files);
            if (ok) {
                out->files = keys;
                out->file_count = file_count;
                out->key_valid = true;
            } else {
                for (UINT32 i = 0; i < file_count; ++i) {
                    if (keys[i].loader_id) keys[i].loader_id->Release();
                    free(keys[i].bytes);
                }
                free(keys);
            }
        } else {
            free(raw_files);
            free(keys);
        }
    }

    if (out->key_valid) {
        ComPtr<IDWriteFontFace5> f5;
        if (SUCCEEDED(face->QueryInterface(__uuidof(IDWriteFontFace5), reinterpret_cast<void **>(f5.put()))) &&
            f5 && f5->HasVariations()) {
            UINT32 ac = f5->GetFontAxisValueCount();
            if (ac > 0 && ac <= 64) {
                DWRITE_FONT_AXIS_VALUE *ax = (DWRITE_FONT_AXIS_VALUE *)malloc(ac * sizeof(DWRITE_FONT_AXIS_VALUE));
                if (ax && SUCCEEDED(f5->GetFontAxisValues(ax, ac))) {
                    out->axes = ax;
                    out->axis_count = ac;
                } else {
                    free(ax);
                    out->clear_key_data();
                }
            } else if (ac > 64) {
                out->clear_key_data();
            }
        }
    }
}

static bool font_face_entries_match(const FontFaceEntry &a, const FontFaceEntry &b) {
    if (a.face_id && b.face_id && a.face_id == b.face_id) return true;
    if (!a.key_valid || !b.key_valid) return false;
    if (a.face_index != b.face_index || a.simulations != b.simulations) return false;
    if (a.file_count != b.file_count || a.axis_count != b.axis_count) return false;
    for (uint32_t i = 0; i < a.file_count; ++i) {
        if (a.files[i].loader_id != b.files[i].loader_id) return false;
        if (a.files[i].len != b.files[i].len) return false;
        if (a.files[i].len > 0 && memcmp(a.files[i].bytes, b.files[i].bytes, a.files[i].len) != 0) return false;
    }
    for (uint32_t i = 0; i < a.axis_count; ++i) {
        if (a.axes[i].axisTag != b.axes[i].axisTag || a.axes[i].value != b.axes[i].value) return false;
    }
    return true;
}

static uint32_t register_font_face(CeGfxCtx *ctx, IDWriteFontFace *face, const wchar_t *opt_name) {
    if (!face) return 0;
    FontFaceEntry key;
    extract_font_face_key(face, &key);

    for (uint32_t i = 0; i < ctx->font_count; ++i) {
        if (font_face_entries_match(ctx->fonts[i], key)) {
            return i;
        }
    }

    if (ctx->font_count >= CeGfxCtx::MAX_FONTS) {
        return 0;
    }
    uint32_t id = ctx->font_count++;
    FontFaceEntry &e = ctx->fonts[id];
    face->AddRef();
    e.face = face;
    e.face_id = key.face_id;
    e.face_index = key.face_index;
    e.simulations = key.simulations;
    e.key_valid = key.key_valid;
    e.files = key.files;
    e.file_count = key.file_count;
    e.axes = key.axes;
    e.axis_count = key.axis_count;
    key.face_id = nullptr;
    key.key_valid = false;
    key.files = nullptr;
    key.file_count = 0;
    key.axes = nullptr;
    key.axis_count = 0;
    if (opt_name) {
        wcsncpy(e.name_utf16, opt_name, 63);
        e.name_utf16[63] = 0;
    }
    return id;
}

static bool find_family_face(
    CeGfxCtx *ctx,
    const wchar_t *family,
    DWRITE_FONT_WEIGHT weight,
    DWRITE_FONT_STYLE style,
    uint32_t *out_font_id
) {
    UINT32 idx = 0;
    BOOL exists = FALSE;
    if (FAILED(ctx->dw_sys_fonts->FindFamilyName(family, &idx, &exists)) || !exists) {
        return false;
    }
    ComPtr<IDWriteFontFamily> fam;
    if (FAILED(ctx->dw_sys_fonts->GetFontFamily(idx, fam.put())) || !fam) {
        return false;
    }
    ComPtr<IDWriteFont> font;
    if (FAILED(fam->GetFirstMatchingFont(weight, DWRITE_FONT_STRETCH_NORMAL, style, font.put())) || !font) {
        return false;
    }
    ComPtr<IDWriteFontFace> face;
    if (FAILED(font->CreateFontFace(face.put())) || !face) {
        return false;
    }
    *out_font_id = register_font_face(ctx, face.get(), family);
    return true;
}

static uint32_t utf16_cp_at(const uint16_t *text, uint32_t len, uint32_t pos, uint32_t *out_units) {
    uint16_t w1 = text[pos];
    if (w1 >= 0xD800 && w1 <= 0xDBFF && (pos + 1) < len) {
        uint16_t w2 = text[pos + 1];
        if (w2 >= 0xDC00 && w2 <= 0xDFFF) {
            *out_units = 2;
            return 0x10000u + (((uint32_t)(w1 - 0xD800) << 10) | (uint32_t)(w2 - 0xDC00));
        }
    }
    *out_units = 1;
    return (uint32_t)w1;
}

static bool is_pua_cp(uint32_t cp) {
    return (cp >= 0xE000u && cp <= 0xF8FFu) || (cp >= 0xF0000u && cp <= 0x10FFFDu);
}

static bool face_has_cp(IDWriteFontFace *face, uint32_t cp) {
    UINT16 gid = 0;
    if (!face) return false;
    if (FAILED(face->GetGlyphIndices(&cp, 1, &gid))) return false;
    return gid != 0;
}

extern "C" {

CeGfxCtx *ce_gfx_create(
    void *hwnd_ptr,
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
) {
    HWND hwnd = static_cast<HWND>(hwnd_ptr);
    if (width_px == 0) width_px = 1;
    if (height_px == 0) height_px = 1;

    CeGfxCtx *ctx = new CeGfxCtx();
#if TERMINAL_GRAPHICS_CANDIDATE
    ++test_live_contexts;
    const uint32_t failure_stage = test_create_stage;
    test_create_stage = 0;
    if (failure_stage == 1) { if (out_hr) *out_hr = E_FAIL; ce_gfx_destroy(ctx); return nullptr; }
#endif
    ctx->max_instances = max_instances;
    ctx->atlas_size = atlas_size;

    UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
    if (debug_layer) flags |= D3D11_CREATE_DEVICE_DEBUG;

    D3D_FEATURE_LEVEL levels[] = {
        D3D_FEATURE_LEVEL_11_1,
        D3D_FEATURE_LEVEL_11_0,
        D3D_FEATURE_LEVEL_10_1,
        D3D_FEATURE_LEVEL_10_0,
    };
    D3D_FEATURE_LEVEL chosen = D3D_FEATURE_LEVEL_11_0;
    HRESULT hr = D3D11CreateDevice(
        nullptr,
        D3D_DRIVER_TYPE_HARDWARE,
        nullptr,
        flags,
        levels,
        4,
        D3D11_SDK_VERSION,
        ctx->d3d_device.put(),
        &chosen,
        ctx->d3d_ctx.put()
    );
    if (FAILED(hr) && debug_layer) {
        flags &= ~D3D11_CREATE_DEVICE_DEBUG;
        hr = D3D11CreateDevice(
            nullptr,
            D3D_DRIVER_TYPE_HARDWARE,
            nullptr,
            flags,
            levels,
            4,
            D3D11_SDK_VERSION,
            ctx->d3d_device.put(),
            &chosen,
            ctx->d3d_ctx.put()
        );
    }
    if (FAILED(hr)) {
        if (out_hr) *out_hr = hr;
        ce_gfx_destroy(ctx);
        return nullptr;
    }

    hr = ctx->d3d_device->QueryInterface(__uuidof(IDXGIDevice), reinterpret_cast<void **>(ctx->dxgi_device.put()));
#if TERMINAL_GRAPHICS_CANDIDATE
    if (failure_stage == 2) { if (out_hr) *out_hr = E_FAIL; ce_gfx_destroy(ctx); return nullptr; }
#endif
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }
    ctx->d3d_device->QueryInterface(__uuidof(IDXGIDevice3), reinterpret_cast<void **>(ctx->dxgi_device3.put()));

    hr = CreateDXGIFactory2(0, __uuidof(IDXGIFactory2), reinterpret_cast<void **>(ctx->dxgi_factory.put()));
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    DXGI_SWAP_CHAIN_DESC1 sc_desc = {};
    sc_desc.Width = width_px;
    sc_desc.Height = height_px;
    sc_desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    sc_desc.Stereo = FALSE;
    sc_desc.SampleDesc.Count = 1;
    sc_desc.SampleDesc.Quality = 0;
    sc_desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    sc_desc.BufferCount = 2;
    sc_desc.Scaling = DXGI_SCALING_STRETCH;
    sc_desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL;
    sc_desc.AlphaMode = DXGI_ALPHA_MODE_PREMULTIPLIED;
    sc_desc.Flags = DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT;

    hr = ctx->dxgi_factory->CreateSwapChainForComposition(
        ctx->d3d_device.get(),
        &sc_desc,
        nullptr,
        ctx->swap_chain1.put()
    );
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }
    ctx->swap_w = width_px;
    ctx->swap_h = height_px;

    hr = ctx->swap_chain1->QueryInterface(__uuidof(IDXGISwapChain2), reinterpret_cast<void **>(ctx->swap_chain2.put()));
    if (SUCCEEDED(hr) && ctx->swap_chain2) {
        ctx->swap_chain2->SetMaximumFrameLatency(1);
        ctx->waitable_handle = ctx->swap_chain2->GetFrameLatencyWaitableObject();
    }

    hr = create_rtv(ctx);
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    hr = DCompositionCreateDevice(ctx->dxgi_device.get(), __uuidof(IDCompositionDevice), reinterpret_cast<void **>(ctx->dcomp_device.put()));
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    hr = ctx->dcomp_device->CreateTargetForHwnd(hwnd, TRUE, ctx->dcomp_target.put());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    hr = ctx->dcomp_device->CreateVisual(ctx->dcomp_visual.put());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    hr = ctx->dcomp_visual->SetContent(ctx->swap_chain1.get());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    hr = ctx->dcomp_target->SetRoot(ctx->dcomp_visual.get());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    hr = ctx->dcomp_device->Commit();
#if TERMINAL_GRAPHICS_CANDIDATE
    if (failure_stage == 3) { if (out_hr) *out_hr = E_FAIL; ce_gfx_destroy(ctx); return nullptr; }
#endif
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    hr = ctx->d3d_device->CreateVertexShader(vs_bytes, vs_len, nullptr, ctx->vs.put());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    hr = ctx->d3d_device->CreatePixelShader(ps_bytes, ps_len, nullptr, ctx->ps.put());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    D3D11_INPUT_ELEMENT_DESC layout_desc[] = {
        { "TEXCOORD", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, offsetof(CeQuadInstance, x), D3D11_INPUT_PER_INSTANCE_DATA, 1 },
        { "TEXCOORD", 1, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, offsetof(CeQuadInstance, u0), D3D11_INPUT_PER_INSTANCE_DATA, 1 },
        { "COLOR",    0, DXGI_FORMAT_R8G8B8A8_UNORM,     0, offsetof(CeQuadInstance, color_rgba), D3D11_INPUT_PER_INSTANCE_DATA, 1 },
        { "TEXCOORD", 2, DXGI_FORMAT_R32_UINT,           0, offsetof(CeQuadInstance, mode), D3D11_INPUT_PER_INSTANCE_DATA, 1 },
    };
    hr = ctx->d3d_device->CreateInputLayout(layout_desc, 4, vs_bytes, vs_len, ctx->input_layout.put());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    D3D11_BUFFER_DESC cb_desc = {};
    cb_desc.ByteWidth = sizeof(FrameCb);
    cb_desc.Usage = D3D11_USAGE_DYNAMIC;
    cb_desc.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    cb_desc.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    hr = ctx->d3d_device->CreateBuffer(&cb_desc, nullptr, ctx->cbuffer.put());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    D3D11_BUFFER_DESC vb_desc = {};
    vb_desc.ByteWidth = max_instances * (uint32_t)sizeof(CeQuadInstance);
    vb_desc.Usage = D3D11_USAGE_DYNAMIC;
    vb_desc.BindFlags = D3D11_BIND_VERTEX_BUFFER;
    vb_desc.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    hr = ctx->d3d_device->CreateBuffer(&vb_desc, nullptr, ctx->instance_vb.put());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    D3D11_BLEND_DESC blend_desc = {};
    blend_desc.RenderTarget[0].BlendEnable = TRUE;
    blend_desc.RenderTarget[0].SrcBlend = D3D11_BLEND_ONE;
    blend_desc.RenderTarget[0].DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
    blend_desc.RenderTarget[0].BlendOp = D3D11_BLEND_OP_ADD;
    blend_desc.RenderTarget[0].SrcBlendAlpha = D3D11_BLEND_ONE;
    blend_desc.RenderTarget[0].DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
    blend_desc.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
    blend_desc.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
    hr = ctx->d3d_device->CreateBlendState(&blend_desc, ctx->blend_premul.put());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    D3D11_RASTERIZER_DESC rast_desc = {};
    rast_desc.FillMode = D3D11_FILL_SOLID;
    rast_desc.CullMode = D3D11_CULL_NONE;
    rast_desc.DepthClipEnable = TRUE;
    hr = ctx->d3d_device->CreateRasterizerState(&rast_desc, ctx->rast_state.put());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    D3D11_SAMPLER_DESC samp_desc = {};
    samp_desc.Filter = D3D11_FILTER_MIN_MAG_MIP_POINT;
    samp_desc.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
    samp_desc.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
    samp_desc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    samp_desc.MaxLOD = D3D11_FLOAT32_MAX;
    hr = ctx->d3d_device->CreateSamplerState(&samp_desc, ctx->samp_point.put());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    samp_desc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    hr = ctx->d3d_device->CreateSamplerState(&samp_desc, ctx->samp_linear.put());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    D3D11_TEXTURE2D_DESC atlas_desc = {};
    atlas_desc.Width = atlas_size;
    atlas_desc.Height = atlas_size;
    atlas_desc.MipLevels = 1;
    atlas_desc.ArraySize = 1;
    atlas_desc.Format = DXGI_FORMAT_R8_UNORM;
    atlas_desc.SampleDesc.Count = 1;
    atlas_desc.Usage = D3D11_USAGE_DEFAULT;
    atlas_desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    hr = ctx->d3d_device->CreateTexture2D(&atlas_desc, nullptr, ctx->atlas_tex.put());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    hr = ctx->d3d_device->CreateShaderResourceView(ctx->atlas_tex.get(), nullptr, ctx->atlas_srv.put());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    // DirectWrite setup
    hr = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory), reinterpret_cast<IUnknown **>(ctx->dw_factory.put()));
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    ctx->dw_factory->QueryInterface(__uuidof(IDWriteFactory2), reinterpret_cast<void **>(ctx->dw_factory2.put()));
    ctx->dw_factory->QueryInterface(__uuidof(IDWriteFactory4), reinterpret_cast<void **>(ctx->dw_factory4.put()));
    hr = ctx->dw_factory->CreateTextAnalyzer(ctx->dw_analyzer.put());
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    hr = ctx->dw_factory->GetSystemFontCollection(ctx->dw_sys_fonts.put(), FALSE);
    if (FAILED(hr)) { if (out_hr) *out_hr = hr; ce_gfx_destroy(ctx); return nullptr; }

    if (ctx->dw_factory2) {
        ctx->dw_factory2->GetSystemFontFallback(ctx->dw_fallback.put());
    }
    ctx->dw_factory->CreateCustomRenderingParams(
        1.8f, 0.5f, 0.0f, DWRITE_PIXEL_GEOMETRY_FLAT, DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC,
        ctx->dw_params.put()
    );

    if (out_hr) *out_hr = S_OK;
    return ctx;
}

void ce_gfx_destroy(CeGfxCtx *ctx) {
    if (!ctx) return;
#if TERMINAL_GRAPHICS_CANDIDATE
    --test_live_contexts;
#endif
    if (ctx->occlusion_cookie && ctx->dxgi_factory) {
        ctx->dxgi_factory->UnregisterOcclusionStatus(ctx->occlusion_cookie);
        ctx->occlusion_cookie = 0;
    }
    for (uint32_t i = 0; i < ctx->font_count; ++i) {
        if (ctx->fonts[i].face) {
            ctx->fonts[i].face->Release();
            ctx->fonts[i].face = nullptr;
        }
        ctx->fonts[i].reset_key();
    }
    ctx->font_count = 0;
    if (ctx->waitable_handle) {
        CloseHandle(ctx->waitable_handle);
        ctx->waitable_handle = nullptr;
    }
    if (ctx->dcomp_target) ctx->dcomp_target->SetRoot(nullptr);
    if (ctx->dcomp_visual) ctx->dcomp_visual->SetContent(nullptr);
    if (ctx->dcomp_device) ctx->dcomp_device->Commit();
    if (ctx->d3d_ctx) ctx->d3d_ctx->ClearState();
    delete ctx;
}

int32_t ce_gfx_resize(CeGfxCtx *ctx, uint32_t width_px, uint32_t height_px) {
    if (!ctx || !ctx->swap_chain1) return E_INVALIDARG;
    if (width_px == 0) width_px = 1;
    if (height_px == 0) height_px = 1;
    if (width_px == ctx->swap_w && height_px == ctx->swap_h && ctx->rtv) {
        return S_OK;
    }
    if (ctx->d3d_ctx) {
        ctx->d3d_ctx->OMSetRenderTargets(0, nullptr, nullptr);
    }
    ctx->rtv.reset();
    HRESULT hr = ctx->swap_chain1->ResizeBuffers(
        0,
        width_px,
        height_px,
        DXGI_FORMAT_UNKNOWN,
        DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT
    );
    if (FAILED(hr)) return hr;
    ctx->swap_w = width_px;
    ctx->swap_h = height_px;
    return create_rtv(ctx);
}

void ce_gfx_trim(CeGfxCtx *ctx) {
    if (ctx && ctx->dxgi_device3) {
        ctx->dxgi_device3->Trim();
    }
}

int32_t ce_gfx_set_backdrop(void *hwnd_ptr, uint32_t backdrop_mode) {
    HWND hwnd = static_cast<HWND>(hwnd_ptr);
    BOOL dark = TRUE;
    DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, sizeof(dark));

    DWM_WINDOW_CORNER_PREFERENCE corner = DWMWCP_ROUNDSMALL;
    DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &corner, sizeof(corner));

    if (backdrop_mode == 3 || backdrop_mode == 4) {
        MARGINS zero = { 0, 0, 0, 0 };
        DwmExtendFrameIntoClientArea(hwnd, &zero);
    } else {
        MARGINS margins = { -1, -1, -1, -1 };
        DwmExtendFrameIntoClientArea(hwnd, &margins);
    }

    int sbt = DWMSBT_NONE;
    switch (backdrop_mode) {
        case 0: sbt = DWMSBT_TRANSIENTWINDOW; break; // acrylic
        case 1: sbt = DWMSBT_MAINWINDOW; break;      // mica
        case 2: sbt = DWMSBT_TABBEDWINDOW; break;    // tabbed
        case 3: sbt = DWMSBT_NONE; break;            // none (pure translucent)
        default: sbt = DWMSBT_NONE; break;           // opaque
    }
    HRESULT hr = DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, &sbt, sizeof(sbt));
    return hr;
}

uint8_t ce_gfx_check_opaque_env(uint8_t *out_high_contrast, uint32_t *out_hc_fg_rgba, uint32_t *out_hc_bg_rgba) {
    BOOL comp_enabled = TRUE;
    DwmIsCompositionEnabled(&comp_enabled);
    int remote = GetSystemMetrics(SM_REMOTESESSION);

    HIGHCONTRASTW hc = {};
    hc.cbSize = sizeof(hc);
    BOOL hc_ok = SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(hc), &hc, 0);
    bool is_hc = hc_ok && ((hc.dwFlags & HCF_HIGHCONTRASTON) != 0);
    if (out_high_contrast) *out_high_contrast = is_hc ? 1 : 0;
    if (is_hc) {
        COLORREF fg = GetSysColor(COLOR_WINDOWTEXT);
        COLORREF bg = GetSysColor(COLOR_WINDOW);
        if (out_hc_fg_rgba) *out_hc_fg_rgba = (uint32_t)fg | 0xFF000000u;
        if (out_hc_bg_rgba) *out_hc_bg_rgba = (uint32_t)bg | 0xFF000000u;
    }
    return (!comp_enabled || remote != 0 || is_hc) ? 1 : 0;
}

uint32_t ce_gfx_wait_frame(CeGfxCtx *ctx, uint32_t timeout_ms) {
    if (!ctx || !ctx->waitable_handle) return WAIT_OBJECT_0;
    return WaitForSingleObjectEx(ctx->waitable_handle, timeout_ms, FALSE);
}

int32_t ce_gfx_register_occlusion(CeGfxCtx *ctx, void *hwnd_ptr, uint32_t msg_id) {
    if (!ctx || !ctx->dxgi_factory) return E_INVALIDARG;
    return ctx->dxgi_factory->RegisterOcclusionStatusWindow(static_cast<HWND>(hwnd_ptr), msg_id, &ctx->occlusion_cookie);
}

void ce_gfx_unregister_occlusion(CeGfxCtx *ctx) {
    if (ctx && ctx->occlusion_cookie && ctx->dxgi_factory) {
        ctx->dxgi_factory->UnregisterOcclusionStatus(ctx->occlusion_cookie);
        ctx->occlusion_cookie = 0;
    }
}

int32_t ce_gfx_test_occlusion(CeGfxCtx *ctx) {
    if (!ctx || !ctx->swap_chain1) return S_OK;
    return ctx->swap_chain1->Present(0, DXGI_PRESENT_TEST);
}

int32_t ce_gfx_get_device_removed_reason(CeGfxCtx *ctx) {
    if (!ctx || !ctx->d3d_device) return E_FAIL;
    return ctx->d3d_device->GetDeviceRemovedReason();
}

void ce_gfx_upload_atlas_rect(
    CeGfxCtx *ctx,
    uint32_t x,
    uint32_t y,
    uint32_t w,
    uint32_t h,
    const uint8_t *pixels,
    uint32_t stride
) {
    if (!ctx || !ctx->atlas_tex || w == 0 || h == 0) return;
    D3D11_BOX box = {};
    box.left = x;
    box.top = y;
    box.front = 0;
    box.right = x + w;
    box.bottom = y + h;
    box.back = 1;
    ctx->d3d_ctx->UpdateSubresource(ctx->atlas_tex.get(), 0, &box, pixels, stride, 0);
}

int32_t ce_gfx_upload_image(
    CeGfxCtx *ctx,
    uint32_t w,
    uint32_t h,
    const uint8_t *premul_rgba
) {
    if (!ctx || w == 0 || h == 0) return E_INVALIDARG;
    ctx->image_srv.reset();
    ctx->image_tex.reset();

    D3D11_TEXTURE2D_DESC desc = {};
    desc.Width = w;
    desc.Height = h;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_IMMUTABLE;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;

    D3D11_SUBRESOURCE_DATA init = {};
    init.pSysMem = premul_rgba;
    init.SysMemPitch = w * 4;

    HRESULT hr = ctx->d3d_device->CreateTexture2D(&desc, &init, ctx->image_tex.put());
    if (FAILED(hr)) return hr;
    hr = ctx->d3d_device->CreateShaderResourceView(ctx->image_tex.get(), nullptr, ctx->image_srv.put());
    if (FAILED(hr)) return hr;
    ctx->image_w = w;
    ctx->image_h = h;
    return S_OK;
}

CeImageView *ce_gfx_create_image(CeGfxCtx *ctx, uint32_t w, uint32_t h, const uint8_t *pixels, size_t len) {
    if (!ctx || !pixels || w == 0 || h == 0 || w > 4096 || h > 4096 || len != (size_t)w * h * 4)
        return nullptr;
#if TERMINAL_GRAPHICS_CANDIDATE
    const uint32_t failure = ctx->test_image_failure;
    ctx->test_image_failure = 0;
    if (failure == 1) return nullptr;
#endif
    D3D11_TEXTURE2D_DESC desc = {};
    desc.Width = w;
    desc.Height = h;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_IMMUTABLE;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    D3D11_SUBRESOURCE_DATA data = { pixels, w * 4, 0 };
    ComPtr<ID3D11Texture2D> texture;
    if (FAILED(ctx->d3d_device->CreateTexture2D(&desc, &data, texture.put()))) return nullptr;
#if TERMINAL_GRAPHICS_CANDIDATE
    if (failure == 2) return nullptr;
#endif
    ID3D11ShaderResourceView *view = nullptr;
    if (FAILED(ctx->d3d_device->CreateShaderResourceView(texture.get(), nullptr, &view))) return nullptr;
    return reinterpret_cast<CeImageView *>(view);
}

void ce_gfx_release_image(CeImageView *view) {
    if (view) reinterpret_cast<ID3D11ShaderResourceView *>(view)->Release();
}

#if TERMINAL_GRAPHICS_CANDIDATE
extern "C" void ce_gfx_fail_next_test_image(CeGfxCtx *ctx, uint32_t stage) {
    ctx->test_image_failure = stage;
}

extern "C" void ce_gfx_request_test_capture(CeGfxCtx *ctx, const uint16_t *path, size_t len) {
    if (!ctx || !path || len >= 1024) return;
    memcpy(ctx->capture_path, path, len * sizeof(uint16_t));
    ctx->capture_path[len] = 0;
}

static void ce_gfx_write_test_capture(CeGfxCtx *ctx, const wchar_t *path) {
    ComPtr<ID3D11Texture2D> back_buffer;
    if (FAILED(ctx->swap_chain1->GetBuffer(0, IID_PPV_ARGS(back_buffer.put())))) return;
    D3D11_TEXTURE2D_DESC desc = {};
    back_buffer->GetDesc(&desc);
    if (desc.Format != DXGI_FORMAT_B8G8R8A8_UNORM || desc.Width > 4096 || desc.Height > 4096) return;
    desc.Usage = D3D11_USAGE_STAGING;
    desc.BindFlags = 0;
    desc.MiscFlags = 0;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    ComPtr<ID3D11Texture2D> staging;
    if (FAILED(ctx->d3d_device->CreateTexture2D(&desc, nullptr, staging.put()))) return;
    ctx->d3d_ctx->CopyResource(staging.get(), back_buffer.get());
    D3D11_MAPPED_SUBRESOURCE mapped = {};
    if (FAILED(ctx->d3d_ctx->Map(staging.get(), 0, D3D11_MAP_READ, 0, &mapped))) return;
    HANDLE file = CreateFileW(path, GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file != INVALID_HANDLE_VALUE) {
        BITMAPFILEHEADER header = {};
        BITMAPINFOHEADER info = {};
        header.bfType = 0x4D42;
        header.bfOffBits = sizeof(header) + sizeof(info);
        info.biSize = sizeof(info);
        info.biWidth = (LONG)desc.Width;
        info.biHeight = -(LONG)desc.Height;
        info.biPlanes = 1;
        info.biBitCount = 32;
        info.biCompression = BI_RGB;
        info.biSizeImage = desc.Width * desc.Height * 4;
        header.bfSize = header.bfOffBits + info.biSizeImage;
        const auto write = [file](const void *bytes, DWORD size) {
            DWORD written = 0;
            return WriteFile(file, bytes, size, &written, nullptr) && written == size;
        };
        if (write(&header, sizeof(header)) && write(&info, sizeof(info))) {
            const auto *data = static_cast<const uint8_t *>(mapped.pData);
            for (UINT row = 0; row < desc.Height; ++row)
                if (!write(data + (size_t)row * mapped.RowPitch, desc.Width * 4)) break;
        }
        CloseHandle(file);
    }
    ctx->d3d_ctx->Unmap(staging.get(), 0);
}
#endif

int32_t ce_gfx_render_with_images(
    CeGfxCtx *ctx,
    const CeQuadInstance *instances,
    uint32_t count,
    uint32_t width_px,
    uint32_t height_px,
    uint32_t sync_interval,
    int64_t *out_prep_done_qpc,
    int64_t *out_present_enter_qpc,
    int64_t *out_present_exit_qpc,
    const CeImageDraw *images,
    size_t image_count
) {
    if (!ctx || !ctx->rtv) return E_INVALIDARG;
    if (count > ctx->max_instances) count = ctx->max_instances;

    D3D11_MAPPED_SUBRESOURCE mapped = {};
    HRESULT hr = ctx->d3d_ctx->Map(ctx->cbuffer.get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &mapped);
    if (FAILED(hr)) return hr;
    FrameCb cb = { 1.0f / (float)(width_px ? width_px : 1), 1.0f / (float)(height_px ? height_px : 1), 0.0f, 0.0f };
    memcpy(mapped.pData, &cb, sizeof(cb));
    ctx->d3d_ctx->Unmap(ctx->cbuffer.get(), 0);

    if (count > 0) {
        hr = ctx->d3d_ctx->Map(ctx->instance_vb.get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &mapped);
        if (FAILED(hr)) return hr;
        memcpy(mapped.pData, instances, count * sizeof(CeQuadInstance));
        ctx->d3d_ctx->Unmap(ctx->instance_vb.get(), 0);
    }

    const float clear_rgba[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
    ID3D11RenderTargetView *rtvs[1] = { ctx->rtv.get() };
    ctx->d3d_ctx->OMSetRenderTargets(1, rtvs, nullptr);
    ctx->d3d_ctx->ClearRenderTargetView(ctx->rtv.get(), clear_rgba);

    D3D11_VIEWPORT vp = { 0.0f, 0.0f, (float)width_px, (float)height_px, 0.0f, 1.0f };
    ctx->d3d_ctx->RSSetViewports(1, &vp);
    ctx->d3d_ctx->RSSetState(ctx->rast_state.get());

    const float blend_factor[4] = { 1, 1, 1, 1 };
    ctx->d3d_ctx->OMSetBlendState(ctx->blend_premul.get(), blend_factor, 0xFFFFFFFF);

    ctx->d3d_ctx->IASetInputLayout(ctx->input_layout.get());
    ctx->d3d_ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
    UINT stride = sizeof(CeQuadInstance);
    UINT offset = 0;
    ID3D11Buffer *vbs[1] = { ctx->instance_vb.get() };
    ctx->d3d_ctx->IASetVertexBuffers(0, 1, vbs, &stride, &offset);

    ctx->d3d_ctx->VSSetShader(ctx->vs.get(), nullptr, 0);
    ID3D11Buffer *cbs[1] = { ctx->cbuffer.get() };
    ctx->d3d_ctx->VSSetConstantBuffers(0, 1, cbs);

    ctx->d3d_ctx->PSSetShader(ctx->ps.get(), nullptr, 0);
    ID3D11ShaderResourceView *srvs[2] = { ctx->atlas_srv.get(), ctx->image_srv.get() };
    ctx->d3d_ctx->PSSetShaderResources(0, 2, srvs);
    ID3D11SamplerState *samps[2] = { ctx->samp_point.get(), ctx->samp_linear.get() };
    ctx->d3d_ctx->PSSetSamplers(0, 2, samps);

    UINT start = 0;
    for (size_t i = 0; i < image_count; ++i) {
        const UINT at = images[i].instance;
        if (at < start || at >= count) break;
        if (at > start) ctx->d3d_ctx->DrawInstanced(4, at - start, 0, start);
        auto *view = reinterpret_cast<ID3D11ShaderResourceView *>(images[i].view);
        ctx->d3d_ctx->PSSetShaderResources(1, 1, &view);
        ctx->d3d_ctx->DrawInstanced(4, 1, 0, at);
        ctx->d3d_ctx->PSSetShaderResources(1, 1, &srvs[1]);
        start = at + 1;
    }
    if (count > start) ctx->d3d_ctx->DrawInstanced(4, count - start, 0, start);

#if TERMINAL_GRAPHICS_CANDIDATE
    if (ctx->capture_path[0]) {
        ce_gfx_write_test_capture(ctx, ctx->capture_path);
        ctx->capture_path[0] = 0;
    }
#endif

    LARGE_INTEGER t_prep = {}, t_enter = {}, t_exit = {};
    QueryPerformanceCounter(&t_prep);
    t_enter = t_prep;
    hr = ctx->swap_chain1->Present(sync_interval, 0);
    QueryPerformanceCounter(&t_exit);

    if (out_prep_done_qpc) *out_prep_done_qpc = t_prep.QuadPart;
    if (out_present_enter_qpc) *out_present_enter_qpc = t_enter.QuadPart;
    if (out_present_exit_qpc) *out_present_exit_qpc = t_exit.QuadPart;
    return hr;
}

int32_t ce_gfx_render_and_present(
    CeGfxCtx *ctx, const CeQuadInstance *instances, uint32_t count, uint32_t width_px,
    uint32_t height_px, uint32_t sync_interval, int64_t *prep, int64_t *enter, int64_t *exit
) {
    return ce_gfx_render_with_images(ctx, instances, count, width_px, height_px, sync_interval,
                                     prep, enter, exit, nullptr, 0);
}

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
) {
    if (!ctx || !ctx->dw_sys_fonts || !out_metrics) return E_INVALIDARG;
    memset(out_metrics, 0, sizeof(*out_metrics));

    DWRITE_FONT_WEIGHT base_w = (DWRITE_FONT_WEIGHT)((font_weight >= 100 && font_weight <= 999) ? font_weight : 400);
    DWRITE_FONT_WEIGHT bold_w = (base_w >= DWRITE_FONT_WEIGHT_BOLD) ? DWRITE_FONT_WEIGHT_EXTRA_BOLD : DWRITE_FONT_WEIGHT_BOLD;

    const wchar_t *fam_w = reinterpret_cast<const wchar_t *>(family_utf16);
    uint32_t primary_id = 0;
    bool found = find_family_face(ctx, fam_w, base_w, DWRITE_FONT_STYLE_NORMAL, &primary_id);
    if (!found) {
        found = find_family_face(ctx, L"Cascadia Code", base_w, DWRITE_FONT_STYLE_NORMAL, &primary_id);
        fam_w = L"Cascadia Code";
    }
    if (!found) {
        found = find_family_face(ctx, L"Consolas", base_w, DWRITE_FONT_STYLE_NORMAL, &primary_id);
        fam_w = L"Consolas";
    }
    if (!found) return E_FAIL;
    out_metrics->primary_found = 1;
    out_metrics->primary_font_id = primary_id;

    uint32_t tmp_id = primary_id;
    out_metrics->bold_font_id = find_family_face(ctx, fam_w, bold_w, DWRITE_FONT_STYLE_NORMAL, &tmp_id) ? tmp_id : primary_id;
    out_metrics->italic_font_id = find_family_face(ctx, fam_w, base_w, DWRITE_FONT_STYLE_ITALIC, &tmp_id) ? tmp_id : primary_id;
    out_metrics->bold_italic_font_id = find_family_face(ctx, fam_w, bold_w, DWRITE_FONT_STYLE_ITALIC, &tmp_id) ? tmp_id : out_metrics->bold_font_id;

    if (fallback_utf16 && fallback_utf16[0] != 0) {
        if (find_family_face(ctx, reinterpret_cast<const wchar_t *>(fallback_utf16), DWRITE_FONT_WEIGHT_REGULAR, DWRITE_FONT_STYLE_NORMAL, &tmp_id)) {
            out_metrics->nerd_font_id = tmp_id;
            out_metrics->nerd_found = 1;
        }
    }
    const wchar_t *nerd_candidates[] = {
        L"Symbols Nerd Font Mono",
        L"Symbols Nerd Font",
        L"JetBrainsMono NF",
        L"JetBrainsMono NFM",
        L"Cascadia Code NF",
        L"CaskaydiaCove Nerd Font",
        L"Hack Nerd Font",
    };
    if (!out_metrics->nerd_found) {
        for (size_t i = 0; i < sizeof(nerd_candidates) / sizeof(nerd_candidates[0]); ++i) {
            if (find_family_face(ctx, nerd_candidates[i], DWRITE_FONT_WEIGHT_REGULAR, DWRITE_FONT_STYLE_NORMAL, &tmp_id)) {
                out_metrics->nerd_font_id = tmp_id;
                out_metrics->nerd_found = 1;
                break;
            }
        }
    }

    float em_px = font_size_pt * ((float)dpi / 72.0f);
    IDWriteFontFace *face = ctx->fonts[primary_id].face;
    DWRITE_FONT_METRICS fm = {};
    face->GetMetrics(&fm);

    float scale = em_px / (float)fm.designUnitsPerEm;
    UINT32 cp_m = '0';
    UINT16 gid_m = 0;
    DWRITE_GLYPH_METRICS gm = {};
    float advance_px = em_px * 0.6f;
    if (SUCCEEDED(face->GetGlyphIndices(&cp_m, 1, &gid_m)) && gid_m != 0) {
        if (SUCCEEDED(face->GetDesignGlyphMetrics(&gid_m, 1, &gm, FALSE))) {
            advance_px = (float)gm.advanceWidth * scale;
        }
    }

    float raw_height = (float)(fm.ascent + fm.descent + fm.lineGap) * scale;
    int32_t cell_w = (int32_t)ceilf(advance_px) + cell_spacing_x;
    int32_t cell_h = (int32_t)ceilf(raw_height * 1.12f) + cell_spacing_y;
    if (cell_w < 4) cell_w = 4;
    if (cell_h < 6) cell_h = 6;
    int32_t baseline_y = (int32_t)roundf((float)fm.ascent * scale + ((float)cell_h - raw_height) * 0.5f);

    out_metrics->em_px = em_px;
    out_metrics->cell_w = cell_w;
    out_metrics->cell_h = cell_h;
    out_metrics->baseline_y = baseline_y;
    return S_OK;
}

static void append_shaped_segment(
    CeGfxCtx *ctx,
    const TextSourceSink &bidi_source,
    uint32_t bidi_offset,
    const uint16_t *seg_text,
    uint32_t seg_len,
    const uint16_t *seg_cols,
    const uint8_t *col_widths,
    uint32_t font_id,
    float em_px,
    uint8_t enable_ligatures,
    CeShapedGlyph *out_glyphs,
    uint32_t max_glyphs,
    uint32_t *in_out_count
) {
    if (seg_len == 0 || font_id >= ctx->font_count) return;
    IDWriteFontFace *face = ctx->fonts[font_id].face;
    if (!face) return;

    const WCHAR *wtext = reinterpret_cast<const WCHAR *>(seg_text);
    TextSourceSink tss(wtext, seg_len);

    if (FAILED(ctx->dw_analyzer->AnalyzeScript(&tss, 0, seg_len, &tss))) {
        tss.span_count = 1;
        tss.spans[0] = { 0, seg_len, { 0, DWRITE_SCRIPT_SHAPES_DEFAULT } };
    }
    if (tss.span_count == 0) {
        tss.span_count = 1;
        tss.spans[0] = { 0, seg_len, { 0, DWRITE_SCRIPT_SHAPES_DEFAULT } };
    }

    DWRITE_FONT_FEATURE feats[2] = {
        { (DWRITE_FONT_FEATURE_TAG)DWRITE_MAKE_OPENTYPE_TAG('c', 'a', 'l', 't'), enable_ligatures ? 1u : 0u },
        { (DWRITE_FONT_FEATURE_TAG)DWRITE_MAKE_OPENTYPE_TAG('l', 'i', 'g', 'a'), enable_ligatures ? 1u : 0u },
    };
    DWRITE_TYPOGRAPHIC_FEATURES typo_feats = { feats, 2 };
    const DWRITE_TYPOGRAPHIC_FEATURES *feat_ptrs[1] = { &typo_feats };

    static const uint32_t MAX_SEG = 512;
    static const uint32_t MAX_GLYPHS_TMP = 1024;
    UINT16 cluster_map[MAX_SEG];
    DWRITE_SHAPING_TEXT_PROPERTIES text_props[MAX_SEG];
    UINT16 glyph_indices[MAX_GLYPHS_TMP];
    DWRITE_SHAPING_GLYPH_PROPERTIES glyph_props[MAX_GLYPHS_TMP];
    FLOAT glyph_advances[MAX_GLYPHS_TMP];
    DWRITE_GLYPH_OFFSET glyph_offsets[MAX_GLYPHS_TMP];

    // Intersect script and bidi runs; retain logical terminal cell positions.
    static constexpr UINT32 MAX_SHAPING_SPANS = TextSourceSink::MAX_BIDI_SPANS + 64;
    ScriptSpan shaping_spans[MAX_SHAPING_SPANS];
    UINT32 shaping_count = 0;
    for (UINT32 s = 0; s < tss.span_count; ++s) {
        UINT32 pos = tss.spans[s].pos;
        UINT32 end = pos + tss.spans[s].len;
        if (tss.spans[s].len > MAX_SEG) continue;
        while (pos < end) {
            UINT32 next = pos + 1;
            while (next < end && bidi_source.bidi_level_at(bidi_offset + next) == bidi_source.bidi_level_at(bidi_offset + pos)) ++next;
            if (shaping_count >= MAX_SHAPING_SPANS) break;
            shaping_spans[shaping_count++] = {pos, next - pos, tss.spans[s].sa};
            pos = next;
        }
    }
    for (UINT32 s = 0; s < shaping_count; ++s) {
        UINT32 sp_pos = shaping_spans[s].pos;
        UINT32 sp_len = shaping_spans[s].len;
        BOOL rtl = (bidi_source.bidi_level_at(bidi_offset + sp_pos) & 1) != 0;

        UINT32 actual_glyphs = 0;
        UINT32 feature_range_len = sp_len;
        HRESULT hr = ctx->dw_analyzer->GetGlyphs(
            wtext + sp_pos,
            sp_len,
            face,
            FALSE,
            rtl,
            &shaping_spans[s].sa,
            L"en-US",
            nullptr,
            feat_ptrs,
            &feature_range_len,
            1,
            MAX_GLYPHS_TMP,
            cluster_map,
            text_props,
            glyph_indices,
            glyph_props,
            &actual_glyphs
        );
        if (FAILED(hr) || actual_glyphs == 0 || actual_glyphs > MAX_GLYPHS_TMP) continue;

#if TERMINAL_SHAPING_TESTS
        if (shaping_trace) {
            fprintf(stderr, "shape face=%u script=%u shapes=%u rtl=%d text=", font_id, shaping_spans[s].sa.script, shaping_spans[s].sa.shapes, rtl);
            for (UINT32 i = 0; i < sp_len; ++i) fprintf(stderr, "%04x:%u,", seg_text[sp_pos+i], cluster_map[i]);
            fprintf(stderr, " gids=");
            for (UINT32 i = 0; i < actual_glyphs; ++i) fprintf(stderr, "%u,", glyph_indices[i]);
            fprintf(stderr, "\n");
        }
#endif

        hr = ctx->dw_analyzer->GetGlyphPlacements(
            wtext + sp_pos,
            cluster_map,
            text_props,
            sp_len,
            glyph_indices,
            glyph_props,
            actual_glyphs,
            face,
            em_px,
            FALSE,
            rtl,
            &shaping_spans[s].sa,
            L"en-US",
            feat_ptrs,
            &feature_range_len,
            1,
            glyph_advances,
            glyph_offsets
        );
        if (FAILED(hr)) continue;

        // Map each glyph index to its starting cell col and span
        UINT16 glyph_start_col[MAX_GLYPHS_TMP];
        UINT16 glyph_col_span[MAX_GLYPHS_TMP];
        for (UINT32 g = 0; g < actual_glyphs; ++g) {
            glyph_start_col[g] = seg_cols[sp_pos];
            glyph_col_span[g] = 1;
        }
        UINT32 u = 0;
        while (u < sp_len) {
            UINT16 g0 = cluster_map[u];
            UINT16 min_col = seg_cols[sp_pos + u];
            UINT16 max_end_col = (uint16_t)(min_col + col_widths[sp_pos + u]);
            UINT32 u2 = u + 1;
            while (u2 < sp_len && cluster_map[u2] == g0) {
                uint16_t c = seg_cols[sp_pos + u2];
                uint16_t ce = (uint16_t)(c + col_widths[sp_pos + u2]);
                if (c < min_col) min_col = c;
                if (ce > max_end_col) max_end_col = ce;
                u2++;
            }
            UINT16 g_end = (u2 < sp_len) ? cluster_map[u2] : (UINT16)actual_glyphs;
            if (g_end <= g0) g_end = g0 + 1;
            for (UINT32 g = g0; g < g_end && g < actual_glyphs; ++g) {
                glyph_start_col[g] = min_col;
                glyph_col_span[g] = (max_end_col > min_col) ? (max_end_col - min_col) : 1;
            }
            u = u2;
        }

        // Check color glyph layers via IDWriteFactory4::TranslateColorGlyphRun
        if (ctx->dw_factory4) {
            // Check per-cluster so normal monochrome runs don't pay unnecessary overhead
            UINT32 g = 0;
            while (g < actual_glyphs) {
                UINT16 cur_col = glyph_start_col[g];
                UINT16 cur_span = glyph_col_span[g];
                UINT32 g_end = g + 1;
                while (g_end < actual_glyphs && glyph_start_col[g_end] == cur_col) g_end++;

                DWRITE_GLYPH_RUN gr = {};
                gr.fontFace = face;
                gr.fontEmSize = em_px;
                gr.glyphCount = g_end - g;
                gr.glyphIndices = glyph_indices + g;
                gr.glyphAdvances = glyph_advances + g;
                gr.glyphOffsets = glyph_offsets + g;
                gr.isSideways = FALSE;
                gr.bidiLevel = bidi_source.bidi_level_at(bidi_offset + sp_pos);

                ComPtr<IDWriteColorGlyphRunEnumerator1> color_enum;
                DWRITE_GLYPH_IMAGE_FORMATS fmts = (DWRITE_GLYPH_IMAGE_FORMATS)(
                    DWRITE_GLYPH_IMAGE_FORMATS_COLR |
                    DWRITE_GLYPH_IMAGE_FORMATS_TRUETYPE |
                    DWRITE_GLYPH_IMAGE_FORMATS_CFF
                );
                HRESULT chr = ctx->dw_factory4->TranslateColorGlyphRun(
                    { 0.0f, 0.0f },
                    &gr,
                    nullptr,
                    fmts,
                    DWRITE_MEASURING_MODE_NATURAL,
                    nullptr,
                    0,
                    color_enum.put()
                );

                if (chr == S_OK && color_enum) {
                    BOOL has_run = FALSE;
                    while (SUCCEEDED(color_enum->MoveNext(&has_run)) && has_run) {
                        const DWRITE_COLOR_GLYPH_RUN1 *crun = nullptr;
                        if (FAILED(color_enum->GetCurrentRun(&crun)) || !crun) continue;
                        if (!crun->glyphRun.fontFace || crun->glyphRun.glyphCount == 0) continue;
                        uint32_t layer_fid = register_font_face(ctx, crun->glyphRun.fontFace, nullptr);
                        uint32_t rgba = 0xFFFFFFFFu;
                        if (crun->paletteIndex != 0xFFFF) {
                            uint8_t cr = (uint8_t)roundf(fminf(fmaxf(crun->runColor.r, 0.0f), 1.0f) * 255.0f);
                            uint8_t cg = (uint8_t)roundf(fminf(fmaxf(crun->runColor.g, 0.0f), 1.0f) * 255.0f);
                            uint8_t cb = (uint8_t)roundf(fminf(fmaxf(crun->runColor.b, 0.0f), 1.0f) * 255.0f);
                            uint8_t ca = (uint8_t)roundf(fminf(fmaxf(crun->runColor.a, 0.0f), 1.0f) * 255.0f);
                            rgba = (uint32_t)cr | ((uint32_t)cg << 8) | ((uint32_t)cb << 16) | ((uint32_t)ca << 24);
                        }
                        float pen_x = crun->baselineOriginX;
                        for (UINT32 lg = 0; lg < crun->glyphRun.glyphCount; ++lg) {
                            if (*in_out_count >= max_glyphs) break;
                            CeShapedGlyph &og = out_glyphs[(*in_out_count)++];
                            og.font_id = layer_fid;
                            og.glyph_id = crun->glyphRun.glyphIndices[lg];
                            og.cluster_col = cur_col;
                            og.cluster_col_span = cur_span;
                            og.is_color_layer = 1;
                            og._pad0 = 0;
                            og.em_px = crun->glyphRun.fontEmSize;
                            og.advance_px = 0.0f;
                            float ox = crun->glyphRun.glyphOffsets ? crun->glyphRun.glyphOffsets[lg].advanceOffset : 0.0f;
                            float oy = crun->glyphRun.glyphOffsets ? crun->glyphRun.glyphOffsets[lg].ascenderOffset : 0.0f;
                            og.offset_x = pen_x + ox;
                            og.offset_y = -crun->baselineOriginY + oy;
                            og.color_rgba = rgba;
                            pen_x += og.advance_px;
                        }
                    }
                    g = g_end;
                    continue;
                }

                for (UINT32 k = g; k < g_end; ++k) {
                    if (*in_out_count >= max_glyphs) break;
                    CeShapedGlyph &og = out_glyphs[(*in_out_count)++];
                    og.font_id = font_id;
                    og.glyph_id = glyph_indices[k];
                    og.cluster_col = glyph_start_col[k];
                    og.cluster_col_span = glyph_col_span[k];
                    og.is_color_layer = 0;
                    og._pad0 = 0;
                    og.em_px = em_px;
                    og.advance_px = glyph_advances[k];
                    og.offset_x = glyph_offsets[k].advanceOffset;
                    og.offset_y = glyph_offsets[k].ascenderOffset;
                    og.color_rgba = 0xFFFFFFFFu;
                }
                g = g_end;
            }
        } else {
            for (UINT32 k = 0; k < actual_glyphs; ++k) {
                if (*in_out_count >= max_glyphs) break;
                CeShapedGlyph &og = out_glyphs[(*in_out_count)++];
                og.font_id = font_id;
                og.glyph_id = glyph_indices[k];
                og.cluster_col = glyph_start_col[k];
                og.cluster_col_span = glyph_col_span[k];
                og.is_color_layer = 0;
                og._pad0 = 0;
                og.em_px = em_px;
                og.advance_px = glyph_advances[k];
                og.offset_x = glyph_offsets[k].advanceOffset;
                og.offset_y = glyph_offsets[k].ascenderOffset;
                og.color_rgba = 0xFFFFFFFFu;
            }
        }
    }
}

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
) {
    if (!ctx || !metrics || !out_count) return E_INVALIDARG;
    *out_count = 0;
    if (utf16_len == 0) return S_OK;

    uint32_t base_font_id = metrics->primary_font_id;
    DWRITE_FONT_WEIGHT weight = is_bold ? DWRITE_FONT_WEIGHT_BOLD : DWRITE_FONT_WEIGHT_REGULAR;
    DWRITE_FONT_STYLE style = is_italic ? DWRITE_FONT_STYLE_ITALIC : DWRITE_FONT_STYLE_NORMAL;
    if (is_bold && is_italic) base_font_id = metrics->bold_italic_font_id;
    else if (is_bold) base_font_id = metrics->bold_font_id;
    else if (is_italic) base_font_id = metrics->italic_font_id;

    IDWriteFontFace *base_face = ctx->fonts[base_font_id].face;
    const wchar_t *base_family = ctx->fonts[base_font_id].name_utf16[0] ? ctx->fonts[base_font_id].name_utf16 : L"Cascadia Code";
    IDWriteFontFace *nerd_face = metrics->nerd_found ? ctx->fonts[metrics->nerd_font_id].face : nullptr;

    TextSourceSink full_src(reinterpret_cast<const WCHAR *>(utf16), utf16_len);
    HRESULT bidi_hr = ctx->dw_analyzer->AnalyzeBidi(&full_src, 0, utf16_len, &full_src);
    if (FAILED(bidi_hr)) return bidi_hr;

    uint32_t pos = 0;
    while (pos < utf16_len && *out_count < max_glyphs) {
        uint32_t cp_units = 1;
        uint32_t cp = utf16_cp_at(utf16, utf16_len, pos, &cp_units);

        // 1) Fast path for PUA Nerd Font glyphs if primary font lacks them
        if (nerd_face && is_pua_cp(cp) && !face_has_cp(base_face, cp) && face_has_cp(nerd_face, cp)) {
            uint32_t end = pos + cp_units;
            while (end < utf16_len) {
                uint32_t nu = 1;
                uint32_t ncp = utf16_cp_at(utf16, utf16_len, end, &nu);
                if (!is_pua_cp(ncp) || face_has_cp(base_face, ncp) || !face_has_cp(nerd_face, ncp)) break;
                end += nu;
            }
            append_shaped_segment(
                ctx, full_src, pos, utf16 + pos, end - pos, utf16_cols + pos, col_widths + pos,
                metrics->nerd_font_id, metrics->em_px, 0,
                out_glyphs, max_glyphs, out_count
            );
            pos = end;
            continue;
        }

        // 2) Fast path for contiguous characters supported by primary face (preserves ligatures!)
        if (face_has_cp(base_face, cp)) {
            uint32_t end = pos + cp_units;
            while (end < utf16_len) {
                uint32_t nu = 1;
                uint32_t ncp = utf16_cp_at(utf16, utf16_len, end, &nu);
                if (!face_has_cp(base_face, ncp)) break;
                end += nu;
            }
            append_shaped_segment(
                ctx, full_src, pos, utf16 + pos, end - pos, utf16_cols + pos, col_widths + pos,
                base_font_id, metrics->em_px, enable_ligatures,
                out_glyphs, max_glyphs, out_count
            );
            pos = end;
            continue;
        }

        // 3) System IDWriteFontFallback::MapCharacters for CJK / Emoji / symbols
        if (ctx->dw_fallback) {
            UINT32 mapped_len = 0;
            ComPtr<IDWriteFont> mapped_font;
            FLOAT scale = 1.0f;
            HRESULT hr = ctx->dw_fallback->MapCharacters(
                &full_src,
                pos,
                utf16_len - pos,
                ctx->dw_sys_fonts.get(),
                base_family,
                weight,
                style,
                DWRITE_FONT_STRETCH_NORMAL,
                &mapped_len,
                mapped_font.put(),
                &scale
            );
#if TERMINAL_SHAPING_TESTS
            if (shaping_trace) fprintf(stderr, "fallback pos=%u len=%u hr=%08lx font=%d scale=%g\n", pos, mapped_len, (unsigned long)hr, mapped_font ? 1 : 0, scale);
#endif
            if (SUCCEEDED(hr) && mapped_len > 0) {
                uint32_t seg_fid = base_font_id;
                if (mapped_font) {
                    ComPtr<IDWriteFontFace> mface;
                    if (SUCCEEDED(mapped_font->CreateFontFace(mface.put())) && mface) {
                        seg_fid = register_font_face(ctx, mface.get(), nullptr);
                    }
                }
                append_shaped_segment(
                    ctx, full_src, pos, utf16 + pos, mapped_len, utf16_cols + pos, col_widths + pos,
                    seg_fid, metrics->em_px * scale, 0,
                    out_glyphs, max_glyphs, out_count
                );
                pos += mapped_len;
                continue;
            }
        }

        // Fallback if MapCharacters unavailable or failed: emit with primary face (.notdef box)
        append_shaped_segment(
            ctx, full_src, pos, utf16 + pos, cp_units, utf16_cols + pos, col_widths + pos,
            base_font_id, metrics->em_px, 0,
            out_glyphs, max_glyphs, out_count
        );
        pos += cp_units;
    }

    return S_OK;
}

int32_t ce_dw_rasterize_glyph(
    CeGfxCtx *ctx,
    uint32_t font_id,
    uint16_t glyph_id,
    float em_px,
    CeGlyphBitmap *out_bmp,
    uint8_t *scratch_buf,
    uint32_t scratch_cap
) {
    if (!ctx || !out_bmp || font_id >= ctx->font_count) return E_INVALIDARG;
    memset(out_bmp, 0, sizeof(*out_bmp));
    IDWriteFontFace *face = ctx->fonts[font_id].face;
    if (!face) return E_INVALIDARG;

    FLOAT adv = 0.0f;
    DWRITE_GLYPH_OFFSET off = { 0.0f, 0.0f };
    DWRITE_GLYPH_RUN run = {};
    run.fontFace = face;
    run.fontEmSize = em_px;
    run.glyphCount = 1;
    run.glyphIndices = &glyph_id;
    run.glyphAdvances = &adv;
    run.glyphOffsets = &off;
    run.isSideways = FALSE;
    run.bidiLevel = 0;

    ComPtr<IDWriteGlyphRunAnalysis> analysis;
    HRESULT hr = ctx->dw_factory->CreateGlyphRunAnalysis(
        &run,
        1.0f,
        nullptr,
        DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC,
        DWRITE_MEASURING_MODE_NATURAL,
        0.0f,
        0.0f,
        analysis.put()
    );
    if (FAILED(hr) || !analysis) return hr;

    RECT rc = {};
    DWRITE_TEXTURE_TYPE tex_type = DWRITE_TEXTURE_CLEARTYPE_3x1;
    hr = analysis->GetAlphaTextureBounds(DWRITE_TEXTURE_CLEARTYPE_3x1, &rc);
    if (FAILED(hr) || rc.right <= rc.left || rc.bottom <= rc.top) {
        tex_type = DWRITE_TEXTURE_ALIASED_1x1;
        hr = analysis->GetAlphaTextureBounds(DWRITE_TEXTURE_ALIASED_1x1, &rc);
        if (FAILED(hr)) return hr;
    }

    if (rc.right <= rc.left || rc.bottom <= rc.top) {
        return S_OK; // Empty glyph (space etc.)
    }

    uint32_t w = (uint32_t)(rc.right - rc.left);
    uint32_t h = (uint32_t)(rc.bottom - rc.top);
    uint32_t pixels_count = w * h;
    if (pixels_count > scratch_cap) return E_OUTOFMEMORY;

    if (tex_type == DWRITE_TEXTURE_CLEARTYPE_3x1) {
        uint32_t rgb_bytes = pixels_count * 3;
        uint8_t *rgb_tmp = (uint8_t *)malloc(rgb_bytes);
        if (!rgb_tmp) return E_OUTOFMEMORY;
        hr = analysis->CreateAlphaTexture(DWRITE_TEXTURE_CLEARTYPE_3x1, &rc, rgb_tmp, rgb_bytes);
        if (SUCCEEDED(hr)) {
            for (uint32_t i = 0; i < pixels_count; ++i) {
                uint32_t r = rgb_tmp[i * 3 + 0];
                uint32_t g = rgb_tmp[i * 3 + 1];
                uint32_t b = rgb_tmp[i * 3 + 2];
                // Luminance-balanced grayscale coverage from DirectWrite RGB subpixel mask
                scratch_buf[i] = (uint8_t)((r * 77u + g * 150u + b * 29u + 128u) >> 8);
            }
        }
        free(rgb_tmp);
        if (FAILED(hr)) return hr;
    } else {
        hr = analysis->CreateAlphaTexture(DWRITE_TEXTURE_ALIASED_1x1, &rc, scratch_buf, pixels_count);
        if (FAILED(hr)) return hr;
    }

    out_bmp->left = rc.left;
    out_bmp->top = rc.top;
    out_bmp->width = w;
    out_bmp->height = h;
    return S_OK;
}

uint32_t ce_dw_get_font_name(
    CeGfxCtx *ctx,
    uint32_t font_id,
    uint8_t *out_utf8,
    uint32_t cap
) {
    if (!ctx || font_id >= ctx->font_count || !out_utf8 || cap == 0) return 0;
    const wchar_t *wname = ctx->fonts[font_id].name_utf16;
    if (!wname[0]) return 0;
    int len = WideCharToMultiByte(CP_UTF8, 0, wname, -1, reinterpret_cast<char *>(out_utf8), (int)cap, nullptr, nullptr);
    return (len > 1) ? (uint32_t)(len - 1) : 0;
}

} // extern "C"

#if TERMINAL_SHAPING_TESTS
#include "../../tests/dwrite_fixture.h"
#endif
