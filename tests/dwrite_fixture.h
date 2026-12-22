// Test-only private font loading: no installation or system font changes.
// S_OK: installed faces cover the input; S_FALSE: an installed font is missing.
// Propagate API failures so the system probe cannot hide a broken fallback API.
extern "C" int32_t ce_dw_test_system_coverage(CeGfxCtx *ctx, const CeCellMetrics *metrics,
                                             const uint16_t *text, uint32_t len) {
    TextSourceSink source(reinterpret_cast<const wchar_t *>(text), len);
    auto &base = ctx->fonts[metrics->primary_font_id];
    for (uint32_t pos = 0; pos < len;) {
        uint32_t units;
        uint32_t cp = utf16_cp_at(text, len, pos, &units);
        if (!face_has_cp(base.face, cp)) {
            if (!ctx->dw_fallback) return E_NOINTERFACE;
            ComPtr<IDWriteFont> font;
            UINT32 mapped = 0;
            FLOAT scale;
            HRESULT hr = ctx->dw_fallback->MapCharacters(&source, pos, len - pos,
                ctx->dw_sys_fonts.get(), base.name_utf16, DWRITE_FONT_WEIGHT_REGULAR,
                DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, &mapped, font.put(), &scale);
            if (FAILED(hr)) return hr;
            if (!mapped) return E_FAIL;
            if (!font) return S_FALSE;
            ComPtr<IDWriteFontFace> face;
            hr = font->CreateFontFace(face.put());
            if (FAILED(hr)) return hr;
            if (!face_has_cp(face.get(), cp)) return E_FAIL;
        }
        pos += units;
    }
    return S_OK;
}

extern "C" int32_t ce_dw_test_fixture(CeGfxCtx *ctx, const uint16_t *path, uint32_t *font_id) {
    ComPtr<IDWriteFactory3> factory;
    HRESULT hr = ctx->dw_factory->QueryInterface(__uuidof(IDWriteFactory3), reinterpret_cast<void **>(factory.put()));
    if (FAILED(hr)) return hr;
    ComPtr<IDWriteFontFaceReference> reference;
    hr = factory->CreateFontFaceReference(reinterpret_cast<const wchar_t *>(path), nullptr, 0, DWRITE_FONT_SIMULATIONS_NONE, reference.put());
    if (FAILED(hr)) return hr;
    ComPtr<IDWriteFontFace3> face;
    hr = reference->CreateFontFace(face.put());
    if (FAILED(hr)) return hr;
    *font_id = register_font_face(ctx, face.get(), L"Noto Sans Arabic");
    return S_OK;
}
extern "C" void ce_dw_test_trace(CeGfxCtx *ctx, uint8_t enabled) {
    shaping_trace = enabled != 0;
    if (!shaping_trace) return;
    for (uint32_t i=0; i<ctx->font_count; ++i) {
        ComPtr<IDWriteFontFace3> face;
        ComPtr<IDWriteLocalizedStrings> names;
        ComPtr<IDWriteLocalizedStrings> faces;
        ComPtr<IDWriteLocalizedStrings> versions;
        wchar_t name[256] = {};
        wchar_t face_name[256] = {};
        wchar_t version[256] = {};
        if (SUCCEEDED(ctx->fonts[i].face->QueryInterface(__uuidof(IDWriteFontFace3), reinterpret_cast<void **>(face.put()))) &&
            SUCCEEDED(face->GetFamilyNames(names.put()))) {
            names->GetString(0, name, 256);
            if (SUCCEEDED(face->GetFaceNames(faces.put()))) faces->GetString(0, face_name, 256);
            BOOL exists = FALSE;
            if (SUCCEEDED(face->GetInformationalStrings(DWRITE_INFORMATIONAL_STRING_VERSION_STRINGS, versions.put(), &exists)) && exists)
                versions->GetString(0, version, 256);
        }
        fprintf(stderr, "face=%u index=%u family=%ls style=%ls version=%ls\n", i, ctx->fonts[i].face_index, name, face_name, version);
    }
}
