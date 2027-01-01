#include <metal_stdlib>
using namespace metal;

// Inverse warp centered on the lip contour. The surrounding face stays fixed.
[[ stitchable ]] float2 callMouth(float2 position, float2 center, float width, float level) {
    float2 p = (position - center) / max(width, 1.0f);
    float edge = 1.0f - smoothstep(0.15f, 0.70f, length(p * float2(1, 1.4)));
    float jaw = smoothstep(-0.07f, 0.10f, p.y);
    float opening = mix(-0.032f, 0.11f, jaw);
    return position - width * level * edge * float2(-0.07f * p.x, opening);
}
