#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <d3dcompiler.h>
#include <stdio.h>

static int compile_one(const char *src_path, const char *entry, const char *target, const char *out_path) {
    wchar_t wsrc[MAX_PATH] = {};
    MultiByteToWideChar(CP_UTF8, 0, src_path, -1, wsrc, MAX_PATH);

    ID3DBlob *code = nullptr;
    ID3DBlob *err = nullptr;
    HRESULT hr = D3DCompileFromFile(
        wsrc, nullptr, D3D_COMPILE_STANDARD_FILE_INCLUDE,
        entry, target, D3DCOMPILE_OPTIMIZATION_LEVEL3, 0,
        &code, &err
    );
    if (FAILED(hr)) {
        if (err) {
            fprintf(stderr, "D3DCompileFromFile(%s): %s\n", entry, (const char *)err->GetBufferPointer());
            err->Release();
        } else {
            fprintf(stderr, "D3DCompileFromFile(%s) failed hr=0x%08X\n", entry, (unsigned)hr);
        }
        if (code) code->Release();
        return 1;
    }
    if (err) err->Release();

    FILE *f = fopen(out_path, "wb");
    if (!f) {
        fprintf(stderr, "Cannot open output %s\n", out_path);
        code->Release();
        return 1;
    }
    fwrite(code->GetBufferPointer(), 1, code->GetBufferSize(), f);
    fclose(f);
    code->Release();
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 4) {
        fprintf(stderr, "Usage: compile_shaders <hlsl_path> <vs_cso_out> <ps_cso_out>\n");
        return 2;
    }
    if (compile_one(argv[1], "vs_main", "vs_4_0", argv[2]) != 0) return 1;
    if (compile_one(argv[1], "ps_main", "ps_4_0", argv[3]) != 0) return 1;
    return 0;
}
