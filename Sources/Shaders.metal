#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct StereoUniforms {
    float k1;
    float k2;
    float ipdOffset;
};

vertex VertexOut stereoVertex(uint vid [[vertex_id]]) {
    float2 pos[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    float2 uvs[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };
    VertexOut out;
    out.position = float4(pos[vid], 0.0, 1.0);
    out.uv = uvs[vid];
    return out;
}

fragment float4 stereoFragment(
    VertexOut in [[stage_in]],
    texture2d<float> tex [[texture(0)]],
    constant StereoUniforms &u [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);

    bool isRight = in.uv.x >= 0.5;
    float2 eyeUV = float2(isRight ? (in.uv.x - 0.5) * 2.0 : in.uv.x * 2.0, in.uv.y);

    float2 centered = eyeUV * 2.0 - 1.0;
    centered.x += isRight ? -u.ipdOffset : u.ipdOffset;
    float r2 = dot(centered, centered);
    float distort = 1.0 + u.k1 * r2 + u.k2 * r2 * r2;
    float2 warped = (centered * distort) * 0.5 + 0.5;

    if (warped.x < 0.0 || warped.x > 1.0 || warped.y < 0.0 || warped.y > 1.0) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }

    float2 sbsUV = float2(isRight ? (0.5 + warped.x * 0.5) : (warped.x * 0.5), warped.y);
    return tex.sample(s, sbsUV);
}