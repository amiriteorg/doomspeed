#include <metal_stdlib>
using namespace metal;

// Everything is in points, relative to the centre of the drawing: x right, y down, z towards the viewer.

struct Target {
    float4 place;  // xyz, and the dot's diameter
    float4 color;  // straight alpha
};

struct Particle {
    float4 place;
    float4 velocity;
    float4 color;
};

struct Frame {
    float4x4 rotation;
    float2 viewport;
    float2 center;
    float step;
    float pixels;     // pixels per point
    float backLimit;  // particles further back than this are hidden, for solid globes
    float snap;       // 1 puts every particle in place at once
};

kernel void advance(device Particle *particles [[buffer(0)]],
                    constant Target *targets [[buffer(1)]],
                    constant Frame &frame [[buffer(2)]],
                    uint i [[thread_position_in_grid]]) {
    Particle p = particles[i];
    float3 goal = (frame.rotation * float4(targets[i].place.xyz, 1)).xyz;
    float size = targets[i].place.w;
    float4 color = targets[i].color;
    if (frame.backLimit > -1e5) {
        float edge = smoothstep(frame.backLimit, frame.backLimit + 26, goal.z);
        color.a *= edge;
        size *= mix(0.55, 1.0, edge);
    }
    if (frame.snap > 0) {
        p.place = float4(goal, size);
        p.velocity = 0;
        p.color = color;
    } else {
        // A spring that arrives in about a sixth of a second and doesn't swing.
        const float stiffness = 900;
        p.velocity.xyz += ((goal - p.place.xyz) * stiffness - p.velocity.xyz * 2 * sqrt(stiffness)) * frame.step;
        p.place.xyz += p.velocity.xyz * frame.step;
        p.place.w += (size - p.place.w) * min(1.0, frame.step * 25);
        p.color += (color - p.color) * min(1.0, frame.step * 25);
    }
    particles[i] = p;
}

struct Dot {
    float4 position [[position]];
    float diameter [[point_size]];
    float width;  // the same again, because a fragment can't read a point's size on every GPU
    float4 color;
};

vertex Dot dotVertex(const device Particle *particles [[buffer(0)]], constant Frame &frame [[buffer(1)]], uint i [[vertex_id]]) {
    Particle p = particles[i];
    float depth = 900 / (900 - clamp(p.place.z, -600.0, 600.0));
    float2 point = frame.center + p.place.xy * depth;
    float wanted = max(p.place.w * depth * frame.pixels, 0.0);

    Dot out;
    out.position = float4(point.x / frame.viewport.x * 2 - 1, 1 - point.y / frame.viewport.y * 2, 0, 1);
    // One extra pixel for the soft edge. Dots thinner than a pixel get fainter instead of smaller.
    out.diameter = max(wanted, 1.0) + 1;
    out.width = out.diameter;
    out.color = p.color;
    out.color.a *= min(1.0, wanted * wanted);
    if (out.color.a < 0.004) out.position = float4(-4, -4, 0, 1);
    return out;
}

fragment float4 dotFragment(Dot in [[stage_in]], float2 where [[point_coord]]) {
    float distance = length(where - 0.5) * in.width;
    float alpha = in.color.a * saturate((in.width - 1) * 0.5 - distance + 0.5);
    return float4(in.color.rgb * alpha, alpha);
}
