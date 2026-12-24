#include <metal_stdlib>
using namespace metal;

struct BusVertex { float4 position; float4 normal; float4 color; };
// `motion`, trains only: nose up, lean to the right (radians), doors open (0-1; below 0 on the left), 1 for the last car.
struct BusInstance { float4 position; float4 style; float4 motion; };
struct BusUniforms { float4x4 matrix; float4 mode; float4 viewDirection; };
struct BusFragment {
    float4 position [[position]];
    float4 color;
    float3 normal;
    float material;
    float2 uv;
    float selection;
    float3 tint;
};

// Trains carry 16 + 0xRRGGBB in style.w; buses keep a wheel angle (< 2π) there.
inline float3 livery(float packed) {
    if (packed < 15.5) { return float3(-1.0); }
    const uint value = uint(packed - 16.0 + 0.5);
    return float3(float((value >> 16) & 255u), float((value >> 8) & 255u), float(value & 255u)) / 255.0;
}

// Keep the original 3D bus readable at city scale. Only its projected footprint
// grows; depth remains tied to the real road, rather than becoming a giant bus.
inline float4 readableBus(float4 clip, float4 center, float scale) {
    if (scale <= 1.001) { return clip; }
    const float2 anchor = center.xy * (clip.w / center.w);
    clip.xy = anchor + (clip.xy - anchor) * scale;
    return clip;
}

vertex BusFragment busVertex(uint vertexID [[vertex_id]], uint instanceID [[instance_id]],
                            constant BusVertex *vertices [[buffer(0)]],
                            constant BusUniforms &uniforms [[buffer(1)]],
                            constant BusInstance *instances [[buffer(2)]]) {
    const BusVertex v = vertices[vertexID];
    const BusInstance bus = instances[instanceID];
    const float c = cos(bus.style.x), s = sin(bus.style.x);
    float3 local = v.position.xyz;
    float3 normal = v.normal.xyz;
    if (v.position.w != 0 && bus.style.w < 15.5) {
        // Tires roll by actual distance along received GPS geometry. Stops also stop the wheels.
        const float wc = cos(bus.style.w), ws = sin(bus.style.w);
        const float2 wheel = local.yz - float2(v.position.w, 0.51);
        local.yz = float2(wc * wheel.x + ws * wheel.y, -ws * wheel.x + wc * wheel.y) + float2(v.position.w, 0.51);
        normal.yz = float2(wc * normal.y + ws * normal.z, -ws * normal.y + wc * normal.z);
    }
    if (bus.style.w > 15.5) {
        // The leaves on the platform's side slide apart.
        if (v.position.w != 0 && local.x * bus.motion.z > 0) { local.y += v.position.w * abs(bus.motion.z); }
        // The car leans into the bend and takes the slope of its track, turning about the rails.
        const float rc = cos(bus.motion.y), rs = sin(bus.motion.y), pc = cos(bus.motion.x), ps = sin(bus.motion.x);
        local.xz = float2(rc * local.x + rs * local.z, -rs * local.x + rc * local.z);
        normal.xz = float2(rc * normal.x + rs * normal.z, -rs * normal.x + rc * normal.z);
        local.yz = float2(pc * local.y - ps * local.z, ps * local.y + pc * local.z);
        normal.yz = float2(pc * normal.y - ps * normal.z, ps * normal.y + pc * normal.z);
    }
    // A train seen from afar is drawn wider than life. Its extra width travels in style.z: below 0, or
    // past 2 in a tunnel. The round ends grow with it.
    if (bus.style.w > 15.5) {
        const float broad = 1.0 + max(0.0, bus.style.z >= 2.0 ? bus.style.z - 2.0 : -bus.style.z);
        local.x *= broad;
        if (uniforms.mode.x == 0 && uniforms.mode.y > 0) { local.y += v.position.w * broad; }
    }
    // Local east/north/up, clockwise bearing. Camera handles pitch, rotation and scale.
    float3 p = float3(c * local.x + s * local.y, -s * local.x + c * local.y, local.z) + bus.position.xyz;
    BusFragment out;
    out.position = readableBus(uniforms.matrix * float4(p, 1),
                               uniforms.matrix * float4(bus.position.xyz + float3(0,0,1.75), 1), bus.position.w);
    out.color = v.color;
    out.tint = livery(bus.style.w);
    // The line-colour stripe takes the train's own livery.
    if (v.normal.w > 3.5 && v.normal.w < 4.5 && out.tint.x >= 0) { out.color.rgb = out.tint; }
    // White lamps lead, red ones follow.
    if (v.normal.w > 2.5 && v.normal.w < 3.5 && bus.style.w > 15.5 && bus.motion.w > 0.5) { out.color.rgb = float3(0.93, 0.10, 0.08); }
    if (uniforms.mode.x == 0) { out.color.a *= max(uniforms.mode.z, bus.style.y) * uniforms.mode.w; }
    out.normal = float3(c * normal.x + s * normal.y, -s * normal.x + c * normal.y, normal.z);
    out.material = v.normal.w;
    out.selection = bus.style.y;
    out.uv = float2(0);
    if (uniforms.mode.x == 1) { out.color.a *= bus.style.y; }
    if (uniforms.mode.x == 2) {
        out.color = float4(uniforms.viewDirection.w > 0 ? float3(0.10,0.57,1.0) : float3(0.12,0.42,0.96), bus.style.y * 0.9);
    }
    // A train in a tunnel: the same cars, translucent; the chosen one is all but solid.
    else if (bus.style.z > 1.5) { out.color.a *= mix(0.45, 0.85, bus.style.y); }
    else if (bus.style.z > 0) { out.color.a *= 0.48; }
    return out;
}

fragment float4 busFragment(BusFragment in [[stage_in]], constant BusUniforms &uniforms [[buffer(1)]]) {
    if (uniforms.mode.x == 2) { return in.color; }
    const float soft = max(fwidth(in.color.r), 1e-4);
    const float3 n = normalize(in.normal);
    const float3 light = normalize(float3(-0.45, -0.35, 0.82));
    const float diffuse = 0.70 + 0.28 * max(0.0, dot(n, light));
    const float3 view = normalize(uniforms.viewDirection.xyz);
    const float rim = pow(1.0 - abs(dot(n, view)), 3.0);
    float3 color = in.color.rgb * diffuse;
    const bool saloon = in.material > 4.5, glass = saloon || (in.material > 0.5 && in.material < 1.5);
    if (glass || in.material < 1.5) {
        const float specular = pow(max(0.0, dot(n, normalize(light + view))), glass ? 48.0 : 28.0);
        color += specular * (glass ? 0.12 : 0.055);
        color += rim * float3(0.035, 0.042, 0.050);
    }
    // After dark the saloon's light shines out of its windows.
    // The paint around them falls into the dusk, or a white body would outshine its own windows.
    if (in.tint.x >= 0 && uniforms.viewDirection.w > 0) {
        // Its own colours stay bright enough to tell the line by.
        const float paint = max3(in.color.r, in.color.g, in.color.b) - min3(in.color.r, in.color.g, in.color.b);
        color = saloon ? mix(color, float3(1.0, 0.87, 0.60), 0.94)
                       : color * mix(float3(0.50, 0.53, 0.60), float3(0.92), smoothstep(0.12, 0.5, paint));
    }
    // Lamps are self-lit; the livery stripe (material 4) is shaded like paint.
    if (in.material > 2.5 && in.material < 3.5) { color = in.color.rgb; }
    // Far-away buses retain their body geometry, but lose harsh window/roof
    // contrast smoothly. A muted transit blue keeps the flow quiet while making
    // it read as vehicles rather than as gray road texture on the city map.
    if (uniforms.mode.x == 0 && uniforms.mode.y > 0) {
        if (in.tint.x >= 0) {
            // Distant trains are quiet grey bars; a hairline of the map's own ground parts them from their
            // line, and turns blue round the chosen one. in.color.r runs from the middle (0) to the edge (1).
            const bool night = uniforms.viewDirection.w > 0;
            const float3 ground = night ? float3(0.09, 0.10, 0.12) : float3(0.98);
            const float3 rim = mix(ground, night ? float3(0.24, 0.64, 0.96) : float3(0.12, 0.46, 0.96), in.selection);
            const float3 body = (night ? float3(0.66, 0.68, 0.72) : float3(0.50, 0.52, 0.56)) * (1.0 - 0.10 * smoothstep(0.35, 0.72, in.color.r));
            color = mix(body, rim, saturate((in.color.r - 0.72) / soft + 0.5));
            const float cover = in.color.a * saturate((1.0 - in.color.r) / soft);
            if (cover < 0.02) { discard_fragment(); }
            return float4(color, cover);
        } else {
            const float3 flow = uniforms.viewDirection.w > 0 ? float3(0.56, 0.69, 0.86) : float3(0.38, 0.53, 0.73);
            color = mix(color, flow * diffuse, uniforms.mode.y * 0.6);
        }
    }
    if (uniforms.mode.x == 0 && in.material < 0.5) {
        color = mix(color, uniforms.viewDirection.w > 0 ? float3(0.24,0.64,0.96) : float3(0.31,0.59,0.85), in.selection * (in.tint.x >= 0 ? 0.0 : 0.55));
    }
    return float4(color, in.color.a);
}

vertex BusFragment busShadowVertex(uint vertexID [[vertex_id]], uint instanceID [[instance_id]],
                                  constant BusVertex *vertices [[buffer(0)]],
                                  constant BusUniforms &uniforms [[buffer(1)]],
                                  constant BusInstance *instances [[buffer(2)]]) {
    const BusVertex v = vertices[vertexID];
    const BusInstance bus = instances[instanceID];
    const float c = cos(bus.style.x), s = sin(bus.style.x);
    // The shadow falls on the street even for a train on a viaduct. A chosen train stands on a band of
    // light at its own level instead, in place of a tint that would hide its colours.
    const float glow = bus.style.w > 15.5 ? bus.style.y : 0.0;
    const float2 bed = v.position.xy * float2(1.0 + 0.75 * glow, 1.0);
    float3 p = float3(c * bed.x + s * bed.y, -s * bed.x + c * bed.y, 0.035) + float3(bus.position.xy, glow > 0.0 ? bus.position.z + 0.10 + bed.y * tan(bus.motion.x) : 0);
    BusFragment out;
    out.position = readableBus(uniforms.matrix * float4(p, 1),
                               uniforms.matrix * float4(bus.position.xyz + float3(0,0,1.75), 1), bus.position.w);
    out.uv = v.normal.xy;
    // Nothing is cast from a tunnel; a viaduct train's shadow is softer for its height.
    const float lift = clamp(bus.position.z / 30.0, 0.0, 0.6);
    out.color = float4(uniforms.viewDirection.w > 0 ? float3(0.025) : float3(0.10,0.12,0.15),
                       bus.style.z > 1.5 ? 0.0 : (bus.style.z > 0 ? 0.10 : 0.22 * (1.0 - lift)));
    out.color.a *= max(uniforms.mode.z, bus.style.y);
    if (glow > 0.0) { out.color = mix(out.color, float4(uniforms.viewDirection.w > 0 ? float3(0.24,0.64,0.96) : float3(0.12,0.46,0.96), 0.85), glow); }
    out.normal = float3(0, 0, 1);
    out.material = 0;
    out.selection = bus.style.y;
    out.tint = float3(-1.0);
    return out;
}

fragment float4 busShadowFragment(BusFragment in [[stage_in]]) {
    const float2 q = abs(in.uv) - float2(0.67, 0.83);
    const float distance = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0);
    const float softness = 1.0 - smoothstep(0.0, 0.25, distance);
    const float contact = 1.0 - smoothstep(-0.18, 0.12, distance);
    const float3 color = mix(in.color.rgb, float3(0.12, 0.36, 0.77), in.selection * 0.12);
    return float4(color, in.color.a * softness * (0.55 + 0.45 * contact));
}
