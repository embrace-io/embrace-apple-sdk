//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

// A3's sprites: N instanced quads, placed by the vertex shader from the instance id and the time, so the CPU's only
// per-frame work is one draw call. Drawn as a 4-vertex triangle strip per instance.

#include <metal_stdlib>
using namespace metal;

// SpriteUniforms in SpriteRenderer.swift, field for field.
struct SpriteUniforms {
    float time;
    float aspect;  // drawable width / height
    uint count;
    float size;    // half the sprite's width, in clip space
};

struct SpriteVertex {
    float4 position [[position]];
    float4 color;
};

vertex SpriteVertex sprite_vertex(uint vid [[vertex_id]], uint iid [[instance_id]], constant SpriteUniforms &uniforms [[buffer(0)]]) {
    // Strip order: (-1,-1), (1,-1), (-1,1), (1,1).
    float2 corner = float2(float(vid & 1u), float(vid >> 1u)) * 2.0 - 1.0;
    float index = float(iid);
    float phase = index * 2.399963;  // the golden angle spreads the sprites evenly
    float radius = 0.1 + 0.85 * fract(index * 0.618034);
    float speed = 0.3 + 0.7 * fract(index * 0.371);
    float angle = phase + uniforms.time * speed;
    float2 center = float2(cos(angle), sin(angle)) * radius;
    float2 position = center + corner * uniforms.size * float2(1.0, uniforms.aspect);

    SpriteVertex out;
    out.position = float4(position, 0.0, 1.0);
    out.color = float4(0.5 + 0.5 * cos(phase + float3(0.0, 2.1, 4.2)), 1.0);
    return out;
}

fragment float4 sprite_fragment(SpriteVertex in [[stage_in]]) {
    return in.color;
}
