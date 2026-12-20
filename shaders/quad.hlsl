cbuffer FrameConstants : register(b0) {
    float2 inv_viewport_size;
    float2 _pad;
};

struct VSInput {
    float4 rect       : TEXCOORD0; // x, y, w, h (physical px)
    float4 uv_rect    : TEXCOORD1; // u0, v0, u1, v1
    float4 color      : COLOR0;    // R8G8B8A8_UNORM straight color (or tint for RGBA tex)
    uint   mode       : TEXCOORD2; // 0 = solid rect, 1 = R8 glyph, 2 = premul RGBA tex, 3 = SDF circle
};

struct PSInput {
    float4 pos   : SV_Position;
    float2 uv    : TEXCOORD0;
    float4 color : COLOR0;
    nointerpolation uint mode : TEXCOORD1;
};

PSInput vs_main(VSInput inst, uint vid : SV_VertexID) {
    float2 corner = float2((vid & 1u) != 0u ? 1.0 : 0.0, (vid & 2u) != 0u ? 1.0 : 0.0);
    float2 px = inst.rect.xy + corner * inst.rect.zw;
    float2 ndc = float2(px.x * inv_viewport_size.x * 2.0 - 1.0,
                        1.0 - px.y * inv_viewport_size.y * 2.0);
    PSInput outp;
    outp.pos = float4(ndc, 0.0, 1.0);
    outp.uv = lerp(inst.uv_rect.xy, inst.uv_rect.zw, corner);
    outp.color = inst.color;
    outp.mode = inst.mode;
    return outp;
}

Texture2D<float>  glyph_atlas : register(t0);
Texture2D<float4> image_atlas : register(t1);
SamplerState      samp_point  : register(s0);
SamplerState      samp_linear : register(s1);

float4 ps_main(PSInput inp) : SV_Target {
    if (inp.mode == 0u) {
        return float4(inp.color.rgb * inp.color.a, inp.color.a);
    } else if (inp.mode == 1u) {
        float raw_cov = glyph_atlas.SampleLevel(samp_point, inp.uv, 0);
        float cov = pow(saturate(raw_cov), 0.82);
        float a = cov * inp.color.a;
        return float4(inp.color.rgb * a, a);
    } else if (inp.mode == 2u) {
        float4 texel = image_atlas.SampleLevel(samp_linear, inp.uv, 0);
        return float4(texel.rgb * inp.color.rgb, texel.a) * inp.color.a;
    } else {
        // Antialiased circular window control via screen-space derivatives
        float2 centered = inp.uv - float2(0.5, 0.5);
        float dist = length(centered) - 0.46;
        float fw = max(fwidth(dist), 0.02);
        float cov = saturate(0.5 - dist / fw);
        float a = cov * inp.color.a;
        return float4(inp.color.rgb * a, a);
    }
}
