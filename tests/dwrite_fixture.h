// Test-only private font loading: no installation or system font changes.
// S_OK: installed faces cover the input; S_FALSE: an installed font is missing.
// Propagate API failures so the system probe cannot hide a broken fallback API.
static int32_t probe_fallback_coverage(CeGfxCtx *ctx, const CeCellMetrics *metrics,
                                       const uint16_t *text, uint32_t len,
                                       IDWriteFontCollection *collection,
                                       IDWriteFontFallback *fallback) {
    TextSourceSink source(reinterpret_cast<const wchar_t *>(text), len);
    auto &base = ctx->fonts[metrics->primary_font_id];
    for (uint32_t pos = 0; pos < len;) {
        uint32_t units;
        uint32_t cp = utf16_cp_at(text, len, pos, &units);
        if (!face_has_cp(base.face, cp)) {
            if (!fallback) return E_NOINTERFACE;
            ComPtr<IDWriteFont> font;
            UINT32 mapped = 0;
            FLOAT scale;
            HRESULT hr = fallback->MapCharacters(&source, pos, len - pos,
                collection, base.name_utf16, DWRITE_FONT_WEIGHT_REGULAR,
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

extern "C" int32_t ce_dw_test_system_coverage(CeGfxCtx *ctx, const CeCellMetrics *metrics,
                                             const uint16_t *text, uint32_t len) {
    return probe_fallback_coverage(ctx, metrics, text, len,
                                   ctx->dw_sys_fonts.get(), ctx->dw_fallback.get());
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

namespace dw_test_fixture {

struct ByteBuf {
    uint8_t *data = nullptr;
    size_t len = 0;
    size_t cap = 0;
    ByteBuf() = default;
    ~ByteBuf() { free(data); }
    ByteBuf(const ByteBuf &) = delete;
    ByteBuf &operator=(const ByteBuf &) = delete;
    bool reserve(size_t need) {
        if (need <= cap) return true;
        size_t nc = cap ? cap : 256;
        while (nc < need) nc *= 2;
        uint8_t *p = static_cast<uint8_t *>(realloc(data, nc));
        if (!p) return false;
        data = p;
        cap = nc;
        return true;
    }
    bool push_bytes(const void *src, size_t n) {
        if (!reserve(len + n)) return false;
        if (n > 0) memcpy(data + len, src, n);
        len += n;
        return true;
    }
    bool push_u8(uint8_t v) { return push_bytes(&v, 1); }
    bool push_be16(uint16_t v) {
        uint8_t b[2] = { (uint8_t)(v >> 8), (uint8_t)(v & 0xff) };
        return push_bytes(b, 2);
    }
    bool push_be32(uint32_t v) {
        uint8_t b[4] = { (uint8_t)(v >> 24), (uint8_t)(v >> 16), (uint8_t)(v >> 8), (uint8_t)(v & 0xff) };
        return push_bytes(b, 4);
    }
    bool push_tag(const char tag[4]) { return push_bytes(tag, 4); }
    void put_be32(size_t off, uint32_t v) {
        data[off + 0] = (uint8_t)(v >> 24);
        data[off + 1] = (uint8_t)(v >> 16);
        data[off + 2] = (uint8_t)(v >> 8);
        data[off + 3] = (uint8_t)(v & 0xff);
    }
    bool pad4() {
        while ((len & 3) != 0) if (!push_u8(0)) return false;
        return true;
    }
};

static uint32_t ttf_checksum(const uint8_t *p, size_t n) {
    uint32_t sum = 0;
    size_t i = 0;
    for (; i + 4 <= n; i += 4) {
        sum += ((uint32_t)p[i] << 24) | ((uint32_t)p[i + 1] << 16) |
               ((uint32_t)p[i + 2] << 8) | (uint32_t)p[i + 3];
    }
    if (i < n) {
        uint32_t tail = 0;
        for (size_t k = 0; k < n - i; ++k) tail |= (uint32_t)p[i + k] << (24 - 8 * k);
        sum += tail;
    }
    return sum;
}

static bool push_utf16be(ByteBuf &b, const char *ascii) {
    for (const char *p = ascii; *p; ++p) {
        if (!b.push_be16((uint16_t)(unsigned char)*p)) return false;
    }
    return true;
}

// Builds a minimal valid TrueType font covering only ASCII: ' ', '(', ')', 'A', 'a', 'b'.
// It deliberately has zero Arabic glyph coverage.
static bool build_latin_only_ttf(ByteBuf &out, const char *family, const char *subfamily,
                                 const char *version, bool italic, uint16_t weight_class) {
    // Glyph IDs: 0=.notdef, 1=' ', 2='(', 3=')', 4='A', 5='a', 6='b'
    const uint16_t num_glyphs = 7;

    ByteBuf head;
    head.push_be32(0x00010000); // major/minor
    head.push_be32(0x00010000); // fontRevision
    head.push_be32(0);          // checkSumAdjustment (patched later)
    head.push_be32(0x5F0F3CF5); // magicNumber
    head.push_be16(0x000B);     // flags
    head.push_be16(1000);       // unitsPerEm
    head.push_be32(0); head.push_be32(0); // created
    head.push_be32(0); head.push_be32(0); // modified
    head.push_be16(0);          // xMin
    head.push_be16(0);          // yMin
    head.push_be16(600);        // xMax
    head.push_be16(700);        // yMax
    head.push_be16(italic ? 2 : 0); // macStyle
    head.push_be16(8);          // lowestRecPPEM
    head.push_be16(2);          // fontDirectionHint
    head.push_be16(0);          // indexToLocFormat (short)
    head.push_be16(0);          // glyphDataFormat

    ByteBuf hhea;
    hhea.push_be32(0x00010000);
    hhea.push_be16(800);        // ascent
    hhea.push_be16((uint16_t)(int16_t)-200); // descent
    hhea.push_be16(0);          // lineGap
    hhea.push_be16(600);        // advanceWidthMax
    hhea.push_be16(0); hhea.push_be16(0); hhea.push_be16(600);
    hhea.push_be16(1); hhea.push_be16(0); hhea.push_be16(0);
    hhea.push_be16(0); hhea.push_be16(0); hhea.push_be16(0); hhea.push_be16(0);
    hhea.push_be16(0);          // metricDataFormat
    hhea.push_be16(num_glyphs); // numberOfHMetrics

    ByteBuf maxp;
    maxp.push_be32(0x00010000);
    maxp.push_be16(num_glyphs);
    for (int i = 0; i < 13; ++i) maxp.push_be16(i == 0 ? 4 : (i == 1 ? 1 : 0));

    ByteBuf hmtx;
    for (uint16_t i = 0; i < num_glyphs; ++i) {
        hmtx.push_be16(600);
        hmtx.push_be16(50);
    }

    // Simple empty-contour glyf table (valid minimal rectangles would be larger; zero-length glyphs are legal in TTF)
    ByteBuf glyf;
    ByteBuf loca;
    for (uint16_t i = 0; i <= num_glyphs; ++i) loca.push_be16(0);

    // cmap format 4 mapping U+0020, U+0028..0029, U+0041, U+0061..0062
    const uint16_t seg_count = 5;
    const uint16_t ends[seg_count]   = { 0x0020, 0x0029, 0x0041, 0x0062, 0xFFFF };
    const uint16_t starts[seg_count] = { 0x0020, 0x0028, 0x0041, 0x0061, 0xFFFF };
    const int16_t deltas[seg_count]  = {
        (int16_t)(1 - 0x0020),
        (int16_t)(2 - 0x0028),
        (int16_t)(4 - 0x0041),
        (int16_t)(5 - 0x0061),
        1,
    };
    ByteBuf sub;
    sub.push_be16(4);
    sub.push_be16(16 + seg_count * 8);
    sub.push_be16(0); // language
    sub.push_be16(seg_count * 2);
    sub.push_be16(8); // searchRange
    sub.push_be16(2); // entrySelector
    sub.push_be16(seg_count * 2 - 8);
    for (uint16_t i = 0; i < seg_count; ++i) sub.push_be16(ends[i]);
    sub.push_be16(0); // reservedPad
    for (uint16_t i = 0; i < seg_count; ++i) sub.push_be16(starts[i]);
    for (uint16_t i = 0; i < seg_count; ++i) sub.push_be16((uint16_t)deltas[i]);
    for (uint16_t i = 0; i < seg_count; ++i) sub.push_be16(0);

    ByteBuf cmap;
    cmap.push_be16(0);
    cmap.push_be16(1);
    cmap.push_be16(3); // Windows
    cmap.push_be16(1); // Unicode BMP
    cmap.push_be32(12);
    cmap.push_bytes(sub.data, sub.len);

    // name table (platform 3, encoding 1, lang 0x0409)
    const char *strs[5] = { family, subfamily, family, version, family };
    const uint16_t name_ids[5] = { 1, 2, 3, 5, 6 };
    ByteBuf str_buf;
    uint16_t str_off[5], str_len[5];
    for (int i = 0; i < 5; ++i) {
        str_off[i] = (uint16_t)str_buf.len;
        push_utf16be(str_buf, strs[i]);
        str_len[i] = (uint16_t)(str_buf.len - str_off[i]);
    }
    ByteBuf name;
    name.push_be16(0);
    name.push_be16(5);
    name.push_be16(6 + 5 * 12);
    for (int i = 0; i < 5; ++i) {
        name.push_be16(3);
        name.push_be16(1);
        name.push_be16(0x0409);
        name.push_be16(name_ids[i]);
        name.push_be16(str_len[i]);
        name.push_be16(str_off[i]);
    }
    name.push_bytes(str_buf.data, str_buf.len);

    ByteBuf os2;
    os2.push_be16(4); // version
    os2.push_be16(600); // xAvgCharWidth
    os2.push_be16(weight_class);
    os2.push_be16(5); // usWidthClass normal
    os2.push_be16(0); // fsType
    for (int i = 0; i < 11; ++i) os2.push_be16(0);
    for (int i = 0; i < 10; ++i) os2.push_u8(0); // panose
    os2.push_be32(1); os2.push_be32(0); os2.push_be32(0); os2.push_be32(0); // unicode range
    os2.push_tag("FANO");
    os2.push_be16((uint16_t)(italic ? 0x0001 : (weight_class >= 700 ? 0x0020 : 0x0040)));
    os2.push_be16(0x0020);
    os2.push_be16(0x0062);
    os2.push_be16(800);
    os2.push_be16((uint16_t)(int16_t)-200);
    os2.push_be16(0);
    os2.push_be16(800);
    os2.push_be16(200);
    os2.push_be32(1); os2.push_be32(0); // code page range
    os2.push_be16(500); // sxHeight
    os2.push_be16(700); // sCapHeight
    os2.push_be16(0); os2.push_be16(0x0020); os2.push_be16(0);

    ByteBuf post;
    post.push_be32(0x00030000); // format 3.0
    post.push_be32(italic ? 0xFFF40000u : 0u);
    post.push_be16((uint16_t)(int16_t)-100);
    post.push_be16(50);
    post.push_be32(1); // isFixedPitch
    post.push_be32(0); post.push_be32(0); post.push_be32(0); post.push_be32(0);

    struct Table { const char tag[5]; const ByteBuf *buf; };
    const Table tables[] = {
        { "OS/2", &os2 },
        { "cmap", &cmap },
        { "glyf", &glyf },
        { "head", &head },
        { "hhea", &hhea },
        { "hmtx", &hmtx },
        { "loca", &loca },
        { "maxp", &maxp },
        { "name", &name },
        { "post", &post },
    };
    const uint16_t nt = (uint16_t)(sizeof(tables) / sizeof(tables[0]));
    out.push_be32(0x00010000);
    out.push_be16(nt);
    out.push_be16(128); // searchRange
    out.push_be16(3);   // entrySelector
    out.push_be16(nt * 16 - 128);

    size_t dir_off = out.len;
    for (uint16_t i = 0; i < nt; ++i) {
        out.push_tag(tables[i].tag);
        out.push_be32(0); out.push_be32(0); out.push_be32(0);
    }
    size_t head_data_off = 0;
    for (uint16_t i = 0; i < nt; ++i) {
        out.pad4();
        size_t off = out.len;
        if (memcmp(tables[i].tag, "head", 4) == 0) head_data_off = off;
        out.push_bytes(tables[i].buf->data, tables[i].buf->len);
        out.pad4();
        uint32_t cs = ttf_checksum(out.data + off, tables[i].buf->len);
        out.put_be32(dir_off + i * 16 + 4, cs);
        out.put_be32(dir_off + i * 16 + 8, (uint32_t)off);
        out.put_be32(dir_off + i * 16 + 12, (uint32_t)tables[i].buf->len);
    }
    uint32_t full_cs = ttf_checksum(out.data, out.len);
    out.put_be32(head_data_off + 8, 0xB1B0AFBAu - full_cs);
    return true;
}

class MemoryFontStream final : public IDWriteFontFileStream {
    ULONG ref_ = 1;
    const uint8_t *data_;
    size_t size_;
public:
    MemoryFontStream(const uint8_t *d, size_t s) : data_(d), size_(s) {}
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **ppv) override {
        if (!ppv) return E_POINTER;
        if (IsEqualGUID(riid, IID_IUnknown) || IsEqualGUID(riid, __uuidof(IDWriteFontFileStream))) {
            *ppv = static_cast<IDWriteFontFileStream *>(this);
            AddRef();
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++ref_; }
    ULONG STDMETHODCALLTYPE Release() override { ULONG r = --ref_; if (r == 0) delete this; return r; }
    HRESULT STDMETHODCALLTYPE ReadFileFragment(const void **frag_start, UINT64 offset, UINT64 size, void **ctx) override {
        if (offset > size_ || size > size_ - offset) return E_FAIL;
        *frag_start = data_ + offset;
        *ctx = nullptr;
        return S_OK;
    }
    void STDMETHODCALLTYPE ReleaseFileFragment(void *) override {}
    HRESULT STDMETHODCALLTYPE GetFileSize(UINT64 *file_size) override { *file_size = size_; return S_OK; }
    HRESULT STDMETHODCALLTYPE GetLastWriteTime(UINT64 *last_write) override { *last_write = 0; return S_OK; }
};

class MemoryFontLoader final : public IDWriteFontFileLoader {
    ULONG ref_ = 1;
    struct Entry {
        uint8_t *key = nullptr;
        UINT32 key_len = 0;
        const uint8_t *data = nullptr;
        size_t data_len = 0;
    };
    Entry entries_[8] = {};
    uint32_t count_ = 0;
public:
    ~MemoryFontLoader() {
        for (uint32_t i = 0; i < count_; ++i) free(entries_[i].key);
    }
    bool add(const void *key, UINT32 key_len, const uint8_t *data, size_t data_len) {
        if (count_ >= 8) return false;
        uint8_t *copy = static_cast<uint8_t *>(malloc(key_len ? key_len : 1));
        if (!copy) return false;
        if (key_len) memcpy(copy, key, key_len);
        entries_[count_++] = { copy, key_len, data, data_len };
        return true;
    }
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **ppv) override {
        if (!ppv) return E_POINTER;
        if (IsEqualGUID(riid, IID_IUnknown) || IsEqualGUID(riid, __uuidof(IDWriteFontFileLoader))) {
            *ppv = static_cast<IDWriteFontFileLoader *>(this);
            AddRef();
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++ref_; }
    ULONG STDMETHODCALLTYPE Release() override { ULONG r = --ref_; if (r == 0) delete this; return r; }
    HRESULT STDMETHODCALLTYPE CreateStreamFromKey(const void *key, UINT32 key_size, IDWriteFontFileStream **stream) override {
        for (uint32_t i = 0; i < count_; ++i) {
            if (entries_[i].key_len == key_size && memcmp(entries_[i].key, key, key_size) == 0) {
                *stream = new MemoryFontStream(entries_[i].data, entries_[i].data_len);
                return S_OK;
            }
        }
        *stream = nullptr;
        return E_FAIL;
    }
};

struct LoaderRegistration {
    IDWriteFactory *factory = nullptr;
    IDWriteFontFileLoader *loader = nullptr;
    HRESULT register_loader(IDWriteFactory *f, IDWriteFontFileLoader *l) {
        HRESULT hr = f->RegisterFontFileLoader(l);
        if (SUCCEEDED(hr)) { factory = f; loader = l; }
        return hr;
    }
    ~LoaderRegistration() {
        if (factory && loader) factory->UnregisterFontFileLoader(loader);
    }
};

struct FallbackSwap {
    CeGfxCtx *ctx = nullptr;
    IDWriteFontCollection *old_col = nullptr;
    IDWriteFontFallback *old_fb = nullptr;
    FallbackSwap(CeGfxCtx *c, IDWriteFontCollection *col, IDWriteFontFallback *fb) : ctx(c) {
        old_col = ctx->dw_sys_fonts.get();
        old_fb = ctx->dw_fallback.get();
        if (old_col) old_col->AddRef();
        if (old_fb) old_fb->AddRef();
        if (col) col->AddRef();
        if (fb) fb->AddRef();
        ctx->dw_sys_fonts.reset(col);
        ctx->dw_fallback.reset(fb);
    }
    ~FallbackSwap() {
        ctx->dw_sys_fonts.reset(old_col);
        ctx->dw_fallback.reset(old_fb);
    }
};

static bool load_file_bytes(const wchar_t *path, ByteBuf &out) {
    HANDLE h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    LARGE_INTEGER sz = {};
    bool ok = GetFileSizeEx(h, &sz) && sz.QuadPart > 0 && sz.QuadPart <= 4 * 1024 * 1024;
    if (ok && out.reserve((size_t)sz.QuadPart)) {
        DWORD got = 0;
        ok = ReadFile(h, out.data, (DWORD)sz.QuadPart, &got, nullptr) && got == (DWORD)sz.QuadPart;
        if (ok) out.len = got;
    } else {
        ok = false;
    }
    CloseHandle(h);
    return ok;
}

static HRESULT build_collection_and_fallback(
    IDWriteFactory3 *f3,
    IDWriteFactory2 *f2,
    IDWriteFontFile *const *files,
    const DWRITE_FONT_SIMULATIONS *sims,
    uint32_t file_count,
    const DWRITE_UNICODE_RANGE *ranges,
    uint32_t range_count,
    const wchar_t *fallback_family,
    IDWriteFontCollection **out_col,
    IDWriteFontFallback **out_fb
) {
    ComPtr<IDWriteFontSetBuilder> builder;
    HRESULT hr = f3->CreateFontSetBuilder(builder.put());
    if (FAILED(hr)) return hr;
    for (uint32_t i = 0; i < file_count; ++i) {
        ComPtr<IDWriteFontFaceReference> ref;
        hr = f3->CreateFontFaceReference_(files[i], 0, sims ? sims[i] : DWRITE_FONT_SIMULATIONS_NONE, ref.put());
        if (FAILED(hr)) return hr;
        hr = builder->AddFontFaceReference(ref.get());
        if (FAILED(hr)) return hr;
    }
    ComPtr<IDWriteFontSet> fset;
    hr = builder->CreateFontSet(fset.put());
    if (FAILED(hr)) return hr;
    ComPtr<IDWriteFontCollection1> col1;
    hr = f3->CreateFontCollectionFromFontSet(fset.get(), col1.put());
    if (FAILED(hr)) return hr;
    ComPtr<IDWriteFontFallbackBuilder> fbb;
    hr = f2->CreateFontFallbackBuilder(fbb.put());
    if (FAILED(hr)) return hr;
    const wchar_t *families[1] = { fallback_family };
    hr = fbb->AddMapping(ranges, range_count, families, 1, col1.get(), nullptr, nullptr, 1.0f);
    if (FAILED(hr)) return hr;
    ComPtr<IDWriteFontFallback> fb;
    hr = fbb->CreateFontFallback(fb.put());
    if (FAILED(hr)) return hr;
    hr = col1->QueryInterface(__uuidof(IDWriteFontCollection), reinterpret_cast<void **>(out_col));
    if (FAILED(hr)) return hr;
    *out_fb = fb.get();
    (*out_fb)->AddRef();
    return S_OK;
}

struct UnusableFallback final : public IDWriteFontFallback {
    ULONG ref_ = 1;
    IDWriteFont *font_ = nullptr;
    explicit UnusableFallback(IDWriteFont *f) : font_(f) { if (font_) font_->AddRef(); }
    ~UnusableFallback() { if (font_) font_->Release(); }
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **ppv) override {
        if (!ppv) return E_POINTER;
        if (IsEqualGUID(riid, IID_IUnknown) || IsEqualGUID(riid, __uuidof(IDWriteFontFallback))) {
            *ppv = static_cast<IDWriteFontFallback *>(this);
            AddRef();
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++ref_; }
    ULONG STDMETHODCALLTYPE Release() override { ULONG r = --ref_; if (r == 0) delete this; return r; }
    HRESULT STDMETHODCALLTYPE MapCharacters(
        IDWriteTextAnalysisSource *,
        UINT32,
        UINT32 text_length,
        IDWriteFontCollection *,
        const WCHAR *,
        DWRITE_FONT_WEIGHT,
        DWRITE_FONT_STYLE,
        DWRITE_FONT_STRETCH,
        UINT32 *mapped_length,
        IDWriteFont **mapped_font,
        FLOAT *scale
    ) override {
        *mapped_length = text_length;
        *mapped_font = font_;
        if (font_) font_->AddRef();
        *scale = 1.0f;
        return S_OK;
    }
};

static void make_long_key(uint8_t *buf, size_t len, const char *suffix) {
    // Mimics DirectWrite's local file reference key layout: [8-byte FILETIME][UTF-16LE long prefix][suffix].
    memset(buf, 0x42, 8);
    const char *prefix = "C:\\PROGRAM FILES\\WINDOWSAPPS\\MICROSOFT.WINDOWSTERMINAL_1.25.0.0_X64__8WEKYB3D8BBWE\\";
    size_t pos = 8;
    for (const char *p = prefix; *p && pos + 2 <= len; ++p) {
        buf[pos++] = (uint8_t)*p;
        buf[pos++] = 0;
    }
    size_t slen = strlen(suffix);
    for (size_t i = 0; i < slen && pos < len; ++i) buf[pos++] = (uint8_t)suffix[i];
    while (pos < len) buf[pos++] = 0;
}

} // namespace dw_test_fixture

// Reproduces:
//   mode 0: long-prefix same-length colliding reference keys (primary lacks Arabic, fallback has Arabic)
//   mode 1: long-prefix different-length colliding reference keys (226 vs 214 bytes, matching WindowsApps MSIX layout)
//   mode 2: identical short reference key under two DIFFERENT IDWriteFontFileLoader instances
//   mode 3: fallback font WITHOUT Arabic coverage (real MapCharacters returns S_OK with font == nullptr -> S_FALSE)
//   mode 4: multiple faces from same family & different versions/identities + variable-font axes + simulations
//   mode 5: successful MapCharacters returning non-null font WITHOUT coverage (-> E_FAIL, never S_OK or S_FALSE)
extern "C" int32_t ce_dw_test_controlled_fallback(
    CeGfxCtx *ctx,
    const uint16_t *arabic_font_path,
    uint32_t mode,
    const uint16_t *text,
    uint32_t text_len,
    const uint16_t *cols,
    const uint8_t *widths,
    uint32_t *out_primary_id,
    int32_t *out_coverage,
    CeShapedGlyph *out_glyphs,
    uint32_t max_glyphs,
    uint32_t *out_count
) {
    using namespace dw_test_fixture;
    if (!ctx || !arabic_font_path || !out_primary_id || !out_coverage || !out_count) return E_INVALIDARG;
    *out_count = 0;
    *out_coverage = E_FAIL;

    ComPtr<IDWriteFactory3> f3;
    HRESULT hr = ctx->dw_factory->QueryInterface(__uuidof(IDWriteFactory3), reinterpret_cast<void **>(f3.put()));
    if (FAILED(hr)) return hr;

    ByteBuf latin_reg, latin_alt, arabic_bytes;
    if (!build_latin_only_ttf(latin_reg, "FanoTest", "Regular", "Version 1.0", false, 400)) return E_OUTOFMEMORY;
    if (!build_latin_only_ttf(latin_alt, (mode == 3 || mode == 5) ? "FanoNoArabic" : "FanoTest", (mode == 3 || mode == 5) ? "Regular" : "Italic", "Version 2.0", (mode != 3 && mode != 5), 400)) return E_OUTOFMEMORY;
    if (!load_file_bytes(reinterpret_cast<const wchar_t *>(arabic_font_path), arabic_bytes)) return HRESULT_FROM_WIN32(GetLastError());

    uint8_t key_a[226] = {}, key_b[226] = {};
    UINT32 key_a_len = 0, key_b_len = 0;
    ComPtr<MemoryFontLoader> loader_a;
    ComPtr<MemoryFontLoader> loader_b;
    loader_a.reset(new MemoryFontLoader());
    loader_b.reset(new MemoryFontLoader());

    if (mode == 0) {
        make_long_key(key_a, 214, "LATIN_PRIMARY.TTF");
        make_long_key(key_b, 214, "ARABIC_FALLBK.TTF");
        key_a_len = 214; key_b_len = 214;
    } else if (mode == 1) {
        make_long_key(key_a, 226, "CASCADIACODEITALIC.TTF");
        make_long_key(key_b, 214, "CASCADIACODE.TTF");
        key_a_len = 226; key_b_len = 214;
    } else if (mode == 2) {
        memcpy(key_a, "F0\0\0", 4);
        memcpy(key_b, "F0\0\0", 4);
        key_a_len = 4; key_b_len = 4;
    } else {
        make_long_key(key_a, 214, "PRIMARY_V1.TTF");
        make_long_key(key_b, 214, (mode == 3 || mode == 5) ? "FALLBACK_NO_AR.TTF" : "SECOND_FACE_V2.TTF");
        key_a_len = 214; key_b_len = 214;
    }

    const ByteBuf &fb_buf = (mode == 3 || mode == 5) ? latin_alt : arabic_bytes;
    if (!loader_a->add(key_a, key_a_len, latin_reg.data, latin_reg.len)) return E_OUTOFMEMORY;
    if (mode == 2) {
        if (!loader_b->add(key_b, key_b_len, fb_buf.data, fb_buf.len)) return E_OUTOFMEMORY;
    } else {
        if (!loader_a->add(key_b, key_b_len, fb_buf.data, fb_buf.len)) return E_OUTOFMEMORY;
    }

    LoaderRegistration reg_a, reg_b;
    hr = reg_a.register_loader(ctx->dw_factory.get(), loader_a.get());
    if (FAILED(hr)) return hr;
    if (mode == 2) {
        hr = reg_b.register_loader(ctx->dw_factory.get(), loader_b.get());
        if (FAILED(hr)) return hr;
    }

    ComPtr<IDWriteFontFile> file_a, file_b;
    hr = ctx->dw_factory->CreateCustomFontFileReference(key_a, key_a_len, loader_a.get(), file_a.put());
    if (FAILED(hr)) return hr;
    hr = ctx->dw_factory->CreateCustomFontFileReference(key_b, key_b_len, mode == 2 ? loader_b.get() : loader_a.get(), file_b.put());
    if (FAILED(hr)) return hr;

    IDWriteFontFile *fa_arr[1] = { file_a.get() };
    ComPtr<IDWriteFontFace> primary_face;
    hr = ctx->dw_factory->CreateFontFace(DWRITE_FONT_FACE_TYPE_TRUETYPE, 1, fa_arr, 0, DWRITE_FONT_SIMULATIONS_NONE, primary_face.put());
    if (FAILED(hr)) return hr;

    uint32_t primary_id = register_font_face(ctx, primary_face.get(), L"FanoTest");
    *out_primary_id = primary_id;

    if (mode == 4) {
        // Verify distinct font_ids for:
        // (1) same family, different face/version/long-prefix key
        // (2) same file/loader/key/face_index, different variation axis (wght=400 vs wght=700)
        // (3) same file/loader/key/face_index, different simulations (NONE vs BOLD)
        IDWriteFontFile *fb_arr[1] = { file_b.get() };
        ComPtr<IDWriteFontFace> ar_400_raw, ar_sim_bold;
        hr = ctx->dw_factory->CreateFontFace(DWRITE_FONT_FACE_TYPE_TRUETYPE, 1, fb_arr, 0, DWRITE_FONT_SIMULATIONS_NONE, ar_400_raw.put());
        if (FAILED(hr)) return hr;
        hr = ctx->dw_factory->CreateFontFace(DWRITE_FONT_FACE_TYPE_TRUETYPE, 1, fb_arr, 0, DWRITE_FONT_SIMULATIONS_BOLD, ar_sim_bold.put());
        if (FAILED(hr)) return hr;

        ComPtr<IDWriteFontFaceReference> ref_ar;
        hr = f3->CreateFontFaceReference_(file_b.get(), 0, DWRITE_FONT_SIMULATIONS_NONE, ref_ar.put());
        if (FAILED(hr)) return hr;
        ComPtr<IDWriteFontFace3> ar_f3;
        hr = ref_ar->CreateFontFace(ar_f3.put());
        if (FAILED(hr)) return hr;
        ComPtr<IDWriteFontFace5> ar_f5;
        hr = ar_f3->QueryInterface(__uuidof(IDWriteFontFace5), reinterpret_cast<void **>(ar_f5.put()));
        if (FAILED(hr)) return hr;
        ComPtr<IDWriteFontResource> ar_res;
        hr = ar_f5->GetFontResource(ar_res.put());
        if (FAILED(hr)) return hr;
        DWRITE_FONT_AXIS_VALUE ax400[1] = { { DWRITE_FONT_AXIS_TAG_WEIGHT, 400.0f } };
        DWRITE_FONT_AXIS_VALUE ax700[1] = { { DWRITE_FONT_AXIS_TAG_WEIGHT, 700.0f } };
        ComPtr<IDWriteFontFace5> ar_w400, ar_w700;
        hr = ar_res->CreateFontFace(DWRITE_FONT_SIMULATIONS_NONE, ax400, 1, ar_w400.put());
        if (FAILED(hr)) return hr;
        hr = ar_res->CreateFontFace(DWRITE_FONT_SIMULATIONS_NONE, ax700, 1, ar_w700.put());
        if (FAILED(hr)) return hr;

        // Also create a same-family ("FanoTest") Italic Version 2.0 face with long-prefix key
        ByteBuf fam_italic_key_buf;
        uint8_t fam_it_key[214] = {};
        make_long_key(fam_it_key, 214, "PRIMARY_V2_IT.TTF");
        if (!loader_a->add(fam_it_key, 214, latin_alt.data, latin_alt.len)) return E_OUTOFMEMORY;
        ComPtr<IDWriteFontFile> file_it;
        hr = ctx->dw_factory->CreateCustomFontFileReference(fam_it_key, 214, loader_a.get(), file_it.put());
        if (FAILED(hr)) return hr;
        IDWriteFontFile *fit_arr[1] = { file_it.get() };
        ComPtr<IDWriteFontFace> fam_it_face;
        hr = ctx->dw_factory->CreateFontFace(DWRITE_FONT_FACE_TYPE_TRUETYPE, 1, fit_arr, 0, DWRITE_FONT_SIMULATIONS_NONE, fam_it_face.put());
        if (FAILED(hr)) return hr;

        uint32_t id_it = register_font_face(ctx, fam_it_face.get(), L"FanoTest");
        uint32_t id_w400 = register_font_face(ctx, ar_w400.get(), L"Noto Sans Arabic");
        uint32_t id_w400_dup = register_font_face(ctx, ar_400_raw.get(), L"Noto Sans Arabic");
        uint32_t id_w700 = register_font_face(ctx, ar_w700.get(), L"Noto Sans Arabic");
        uint32_t id_sim_bold = register_font_face(ctx, ar_sim_bold.get(), L"Noto Sans Arabic");
        if (id_it == primary_id) return E_UNEXPECTED;
        if (id_w400 == primary_id || id_w700 == primary_id || id_sim_bold == primary_id) return E_UNEXPECTED;
        if (id_w400 == id_w700) return E_UNEXPECTED;
        if (id_w400 == id_sim_bold) return E_UNEXPECTED;
        if (id_w700 == id_sim_bold) return E_UNEXPECTED;
        if (id_w400 != id_w400_dup) return E_UNEXPECTED;
        *out_coverage = S_OK;
        return S_OK;
    }

    IDWriteFontFile *col_files[1] = { file_b.get() };
    DWRITE_UNICODE_RANGE ar_range[1] = { { 0x0600, 0x06FF } };
    ComPtr<IDWriteFontCollection> col;
    ComPtr<IDWriteFontFallback> fb;
    hr = build_collection_and_fallback(
        f3.get(), ctx->dw_factory2.get(), col_files, nullptr, 1,
        ar_range, 1, (mode == 3 || mode == 5) ? L"FanoNoArabic" : L"Noto Sans Arabic",
        col.put(), fb.put()
    );
    if (FAILED(hr)) return hr;

    if (mode == 5) {
        UINT32 fam_idx = 0;
        BOOL exists = FALSE;
        hr = col->FindFamilyName(L"FanoNoArabic", &fam_idx, &exists);
        if (FAILED(hr) || !exists) return E_FAIL;
        ComPtr<IDWriteFontFamily> fam;
        hr = col->GetFontFamily(fam_idx, fam.put());
        if (FAILED(hr)) return hr;
        ComPtr<IDWriteFont> unusable_font;
        hr = fam->GetFirstMatchingFont(DWRITE_FONT_WEIGHT_REGULAR, DWRITE_FONT_STRETCH_NORMAL, DWRITE_FONT_STYLE_NORMAL, unusable_font.put());
        if (FAILED(hr)) return hr;
        fb.reset(new UnusableFallback(unusable_font.get()));
    }

    FallbackSwap swap(ctx, col.get(), fb.get());
    CeCellMetrics m = {};
    m.primary_font_id = primary_id;
    m.bold_font_id = primary_id;
    m.italic_font_id = primary_id;
    m.bold_italic_font_id = primary_id;
    m.primary_found = 1;
    m.em_px = 16.0f;

    *out_coverage = probe_fallback_coverage(ctx, &m, text, text_len, col.get(), fb.get());
    return ce_dw_shape_run(ctx, text, text_len, cols, widths, 0, 0, 1, &m, out_glyphs, max_glyphs, out_count);
}
