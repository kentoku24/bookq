/// The shelf's shaders, compiled on the device at first use
/// (`ShelfGPU.prepare`). Source, not a `.metal` file: building one needs
/// Xcode's separately downloaded Metal Toolchain, which neither a fresh
/// checkout nor the CI image can be assumed to have.
///
/// Units: wall units (one cover = 1.0 × 1.5), y up, z toward the viewer,
/// z = 0 the plane the scroll view's content lies on. Colours are linear.
enum ShelfShaders {
    static let source = #"""
#include <metal_stdlib>
using namespace metal;

// Mirrors ShelfInstance / ShelfUniforms / ShelfPost (ShelfGPU.swift).
struct Instance {
    float4x4 model;   // rotation + translation; the size is separate
    float4 color;     // rgb, a = lost colour (cannot be read offline)
    float4 row;       // light y, base y, light on 0…1, bookcase centre x
    float4 size;      // box size, w = material (+100: the book being opened,
                      // +1000 per column of the bookcase it is part of)
    float4 extra;     // per material
    float4 space;     // origin and scale of the room it stands in
};
struct Uniforms {
    float4x4 viewProj;
    float4x4 lightProj;
    float4 eye;       // xyz, w = seconds
    float4 light;     // to the light, w = strength
    float4 room;      // floor y, crown top y, width per column, upright's width
    float4 look;      // shadow taps 0/1, shadow texel, point scale, dim 0…1
};
struct Post {
    float4 fade;      // rgb, a = amount
    float4 look;      // bloom, vignette, seconds, –
};

constant int kWood = 0, kWall = 1, kFloor = 2, kCover = 3, kPages = 4,
             kCloth = 5, kLight = 6, kSpine = 7, kRibbon = 8, kPost = 9;

constexpr sampler wrapSampler(filter::linear, mip_filter::linear, address::repeat,
                              max_anisotropy(4));
constexpr sampler clampSampler(filter::linear, mip_filter::linear, address::clamp_to_edge,
                               max_anisotropy(4));
constexpr sampler plainSampler(filter::linear, address::clamp_to_edge);
constexpr sampler shadowSampler(filter::linear, address::clamp_to_edge,
                                compare_func::less_equal);

constant float3 kWarm = float3(1.0, 0.66, 0.34);

// MARK: noise

static float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}
static float hash11(float n) { return fract(sin(n * 127.1) * 43758.5453); }

/// Value noise that repeats every `period` cells.
static float noise(float2 p, float2 period) {
    float2 i = floor(p), f = fract(p);
    f = f * f * (3 - 2 * f);
    float2 a = fmod(i + period * 8, period), b = fmod(i + 1 + period * 8, period);
    return mix(mix(hash21(a), hash21(float2(b.x, a.y)), f.x),
               mix(hash21(float2(a.x, b.y)), hash21(b), f.x), f.y);
}

/// Walnut with the grain along u. rgb = sqrt(colour), a = gloss.
kernel void woodKernel(texture2d<float, access::write> out [[texture(0)]],
                       uint2 id [[thread_position_in_grid]]) {
    float2 uv = (float2(id) + 0.5) / float2(out.get_width(), out.get_height());
    float warp = noise(uv * float2(3, 6), float2(3, 6)) * 0.6
               + noise(uv * float2(8, 20), float2(8, 20)) * 0.22;
    float ring = fract(uv.y * 7 + warp * 1.6);
    ring = smoothstep(0.0, 0.75, ring) * (1 - smoothstep(0.88, 1.0, ring));
    float fibre = noise(uv * float2(12, 380), float2(12, 380));
    float pore = smoothstep(0.80, 0.95, noise(uv * float2(40, 700), float2(40, 700)));
    float3 dark = float3(0.115, 0.050, 0.022), light = float3(0.300, 0.150, 0.070);
    float3 c = mix(light, dark, ring * 0.62 + fibre * 0.26);
    c *= 1 - pore * 0.35;
    c *= 0.86 + 0.28 * noise(uv * float2(2, 3) + 0.37, float2(2, 3));
    out.write(float4(sqrt(c), 0.45 + 0.4 * fibre - 0.3 * pore), id);
}

// MARK: boxes

struct BoxV {
    float4 clip [[position]];
    float3 world;      // in the units of the room it stands in: a small
                       // bookcase is lit and grained like a real one
    float3 toEye;
    float3 local;      // from the box centre, in wall units
    float3 normal;
    float3 face;       // the normal before the model's rotation
    float4 lit;        // position in the shadow map
    uint iid [[flat]];
};

static void cube(uint vid, thread float3 &p, thread float3 &n) {
    uint f = vid / 6, c = vid % 6;
    float2 q = float2((c == 1 || c == 2 || c == 4) ? 0.5 : -0.5,
                      (c == 2 || c == 4 || c == 5) ? 0.5 : -0.5);
    float s = (f & 1) ? -1.0 : 1.0;
    q.x *= s;
    switch (f / 2) {
        case 0: n = float3(s, 0, 0); p = float3(s * 0.5, q.x, q.y); break;
        case 1: n = float3(0, s, 0); p = float3(q.y, s * 0.5, q.x); break;
        default: n = float3(0, 0, s); p = float3(q.x, q.y, s * 0.5); break;
    }
}

vertex BoxV boxVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                      device const Instance *instances [[buffer(0)]],
                      constant Uniforms &u [[buffer(1)]],
                      constant uint &base [[buffer(2)]]) {
    device const Instance &i = instances[base + iid];
    float3 p, n;
    cube(vid, p, n);
    BoxV v;
    v.local = p * i.size.xyz;
    float4 w = i.model * float4(v.local, 1);
    v.world = (w.xyz - i.space.xyz) / i.space.w;
    v.toEye = u.eye.xyz - w.xyz;
    v.face = n;
    v.normal = (i.model * float4(n, 0)).xyz;
    v.clip = u.viewProj * w;
    v.lit = u.lightProj * w;
    v.iid = base + iid;
    return v;
}

vertex float4 shadowVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                           device const Instance *instances [[buffer(0)]],
                           constant Uniforms &u [[buffer(1)]],
                           constant uint &base [[buffer(2)]]) {
    device const Instance &i = instances[base + iid];
    float3 p, n;
    cube(vid, p, n);
    return u.lightProj * (i.model * float4(p * i.size.xyz, 1));
}

static float shadowed(float4 lit, depth2d<float> map, constant Uniforms &u) {
    float2 uv = lit.xy * float2(0.5, -0.5) + 0.5;
    if (any(uv < 0) || any(uv > 1)) return 1;
    float z = lit.z - 0.0016;
    float t = u.look.y;
    if (u.look.x < 0.5) return map.sample_compare(shadowSampler, uv, z);
    float sum = 0;
    for (int y = -1; y <= 1; y++)
        for (int x = -1; x <= 1; x++)
            sum += map.sample_compare(shadowSampler, uv + float2(x, y) * t * 1.6, z);
    return sum / 9;
}

/// The strip of light under the board above: brightest right below it.
static float strip(float3 p, float3 n, float4 row, float halfWidth) {
    float x = clamp(p.x, row.w - halfWidth, row.w + halfWidth);
    float3 l = float3(x, row.x, 0.0) - p;
    float d2 = dot(l, l) + 0.02;
    float nl = saturate(dot(n, l) / sqrt(d2) * 0.85 + 0.15);
    return row.z * nl / (0.30 + d2 * 1.9);
}

fragment float4 boxFragment(BoxV v [[stage_in]],
                            device const Instance *instances [[buffer(0)]],
                            constant Uniforms &u [[buffer(1)]],
                            texture2d<float> wood [[texture(0)]],
                            texture2d<float> numbers [[texture(1)]],
                            depth2d<float> shadowMap [[texture(2)]],
                            texture2d<float> cover [[texture(3)]]) {
    device const Instance &i = instances[v.iid];
    int material = int(i.size.w + 0.5);
    float inner = float(material / 1000) * u.room.z;   // between the uprights
    material %= 1000;
    bool focused = material >= 100;
    if (focused) material -= 100;
    float3 n = normalize(v.normal), p = v.world;
    float3 toEye = normalize(v.toEye);
    float3 l = u.light.xyz;
    float shade = shadowed(v.lit, shadowMap, u);
    float key = saturate(dot(n, l)) * shade * u.light.w;
    float dim = focused ? 1.0 : 1.0 - 0.85 * u.look.w;
    float gloss = 0;
    float3 c;

    if (material == kLight) {
        // The strip itself; hot enough to bloom.
        return float4(kWarm * (0.25 + 5.0 * i.row.z) * dim, 1);
    }
    if (material == kWall) {
        float grain = noise(p.xy * 9, float2(4096)) * 0.5 + noise(p.xy * 47, float2(4096)) * 0.5;
        // From the top of the bookcases (extra: their left and right end).
        float side = max(max(i.extra.x - p.x, p.x - i.extra.y), 0.0);
        float glow = exp(-length(float2(side, p.y - u.room.y)) * 1.25);
        c = float3(0.026, 0.030, 0.044) * (0.85 + 0.3 * grain);
        c += kWarm * glow * (0.17 + 0.05 * grain) * i.row.z;
        return float4(c * (0.55 + 0.45 * shade) * dim, 1);
    }
    if (material == kFloor) {
        float plank = floor(p.x / 0.62);
        float2 uv = float2(p.z * 0.16 + hash11(plank) * 7, (p.x / 0.62) * 0.21 + hash11(plank + 3));
        float4 w = wood.sample(wrapSampler, uv);
        c = w.rgb * w.rgb * 0.55;
        float seam = abs(fract(p.x / 0.62) - 0.5) * 2;
        c *= 1 - 0.7 * smoothstep(0.965, 0.995, seam);
        // Light spilling from under the plinth, and its smeared mirror
        // image in the varnish.
        float d = max(p.z, 0.0);
        float spill = 1 / (1 + 14 * d * d);
        float fres = pow(1 - saturate(toEye.y), 3.0);
        c = c * (0.10 + 0.55 * key + kWarm * spill * 2.4 * i.row.z);
        c += kWarm * i.row.z * w.a * (0.10 * exp(-d * 2.2) + 0.05 * fres);
        return float4(c * dim, 1);
    }

    float led = strip(p, n, i.row, inner * 0.5);
    float lift = saturate((p.y - i.row.y) * 5);          // off the board
    float depthAO = mix(0.32, 1.0, saturate(1 + p.z * 1.15));  // into the case

    if (material == kCover && v.face.z > 0.5) {
        // The printed face. Lit so that the art keeps its own colours:
        // about 1× in the middle, a touch brighter under the light.
        float2 uv = v.local.xy / i.size.xy * float2(1, -1) + 0.5;
        float3 cloth = i.color.rgb;
        // One cover, or one of the nine on a sheet.
        float2 at = uv;
        if (i.extra.z > 0.5) {
            float k = i.extra.z - 1;
            at = (float2(fmod(k, 3), floor(k / 3)) + clamp(uv, 0.015, 0.985)) / 3;
        }
        float3 art = cover.sample(clampSampler, at).rgb;
        c = mix(cloth, art, i.extra.x);
        float grey = dot(c, float3(0.2126, 0.7152, 0.0722));
        c = mix(c, float3(grey) * 0.42, i.color.a);
        c *= 1 - i.extra.y * 0.62;                        // hidden, in 全表示
        // The groove beside the hinge (right: these books open leftwards)
        // and worn edges.
        float hinge = (uv.x - 0.955) / 0.012;
        c *= 1 - 0.30 * exp(-hinge * hinge);
        float2 e = min(uv, 1 - uv) * i.size.xy;
        float edge = 1 - smoothstep(0.0, 0.016, min(e.x, e.y));
        c = c * (1 - 0.25 * edge) + 0.05 * edge;
        float body = 0.56 + 0.36 * key + 0.17 * led;
        body *= 0.80 + 0.20 * lift;
        float3 h = normalize(l + toEye);
        float film = pow(saturate(dot(n, h)), 90) * 0.20 * shade
                   + pow(1 - saturate(dot(n, toEye)), 4) * 0.10;
        c = c * body * mix(float3(1), float3(1.06, 1.0, 0.92), saturate(led)) + film;
        return float4(c * dim, 1);
    }

    if (material == kWood || material == kPost) {
        float2 uv;
        if (material == kPost) {
            uv = float2(p.y * 0.17, (abs(v.face.x) > 0.5 ? p.z : p.x) * 0.24);
            // Each side of an upright faces its own bookcase.
            float4 row = i.row;
            if (abs(n.x) > 0.5) row.w = p.x + sign(n.x) * (inner + u.room.w) * 0.5;
            led = strip(p, n, row, inner * 0.5);
        } else {
            uv = float2(p.x * 0.17, (abs(v.face.y) > 0.5 ? p.z : p.y) * 0.24);
        }
        uv += i.extra.xy;
        float4 w = wood.sample(wrapSampler, uv);
        c = w.rgb * w.rgb * i.color.rgb;
        gloss = 0.35 * w.a;
        // The room's light gives out toward the back of the case; at full
        // strength it drew a hard bright panel there behind an empty row.
        float reach = saturate(1 + p.z * 1.6);
        key *= reach;
        shade *= reach;
        if (v.face.z > 0.5) {   // a softly rounded front edge
            float2 e = i.size.xy * 0.5 - abs(v.local.xy);
            float edge = 1 - smoothstep(0.0, 0.03, min(e.x, e.y));
            c *= 1 + 0.55 * edge;
        }
    } else if (material == kPages) {
        float leaf = hash11(floor((abs(v.face.z) > 0.5 ? 0.0 : v.local.z) * 260));
        c = float3(0.80, 0.74, 0.62) * (abs(v.face.z) > 0.5 ? 1.0 : 0.72 + 0.28 * leaf);
        if (v.face.z > 0.5) {
            // The page the book is opened at, printed on the paper.
            float2 uv = v.local.xy / i.size.xy * float2(1, -1) + 0.5;
            c = mix(c, cover.sample(clampSampler, uv).rgb, i.extra.x);
        }
    } else if (material == kSpine) {
        c = i.color.rgb;
        // On its own it faces front; on a whole book (extra.y) it is that
        // book's right side.
        bool side = i.extra.y > 0.5;
        float2 at = side ? float2(-v.local.z, v.local.y) : v.local.xy;
        float2 back = side ? i.size.zy : i.size.xy;
        float2 q = at / back + 0.5;
        if (side ? v.face.x > 0.5 : v.face.z > 0.5) {
            // Rounded back, two gilt bands, the volume number.
            float r = (q.x - 0.5) * 2;
            if (!side) {
                n = normalize(float3(r * 0.8, 0, 1));
                key = saturate(dot(n, l)) * shade * u.light.w;
            }
            c *= 1 - 0.55 * r * r;
            float band = step(0.90, q.y) * step(q.y, 0.915) + step(0.085, q.y) * step(q.y, 0.10);
            c = mix(c, float3(0.62, 0.44, 0.20), saturate(band) * 0.8);
            float volume = i.extra.x;
            if (volume >= 1 && volume < 100) {
                float width = min(back.x, 0.12) * 0.86;
                float2 a = (at - float2(0, back.y * 0.5 - 0.24)) / width * float2(1, -1) + 0.5;
                if (all(a > 0) && all(a < 1)) {
                    float2 cell = float2(fmod(volume, 10), floor(volume / 10));
                    float ink = numbers.sample(clampSampler, (cell + a) / 10).r;
                    c = mix(c, float3(0.92, 0.84, 0.68), ink);
                }
            }
        }
        float grey = dot(c, float3(0.2126, 0.7152, 0.0722));
        c = mix(c, float3(grey) * 0.4, i.color.a);
        gloss = 0.25;
    } else if (material == kRibbon) {
        float weave = 0.9 + 0.1 * sin(v.local.y * 420);
        c = i.color.rgb * weave;
        gloss = 0.5;
        // Swallowtail end.
        float2 q = v.local.xy / i.size.xy + 0.5;
        float cut = (0.5 - abs(q.x - 0.5)) * i.size.x * 1.1;
        if (q.y * i.size.y < cut) discard_fragment();
        return float4(c * (0.62 + 0.45 * key + 0.25 * led) * dim, 1);
    } else {   // cloth: boards and backs
        c = i.color.rgb * (0.86 + 0.14 * noise(v.local.xy * 120 + v.local.z * 90, float2(4096)));
        float grey = dot(c, float3(0.2126, 0.7152, 0.0722));
        c = mix(c, float3(grey) * 0.4, i.color.a);
        gloss = 0.12;
        if (i.extra.y > 0.5 && v.face.z < -0.5) c = float3(0.62, 0.56, 0.46);  // endpaper
    }

    float3 sky = mix(float3(0.10, 0.085, 0.075), float3(0.15, 0.16, 0.20), n.y * 0.5 + 0.5);
    float3 h = normalize(l + toEye);
    float spec = pow(saturate(dot(n, h)), 36) * gloss * shade * 0.35;
    float contact = 1 - 0.45 * exp(-max(p.y - i.row.y, 0.0) * 7) * (p.z < -0.04 ? 1 : 0);
    float3 lit = c * (sky * depthAO * contact + 0.78 * key + kWarm * led * 0.52 * mix(0.75, 1.0, depthAO))
               + spec * float3(1.0, 0.93, 0.84);
    return float4(lit * dim, 1);
}

// MARK: flat things: titles, signs, badges

struct QuadV {
    float4 clip [[position]];
    float2 uv;
    uint iid [[flat]];
};

vertex QuadV quadVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                        device const Instance *instances [[buffer(0)]],
                        constant Uniforms &u [[buffer(1)]],
                        constant uint &base [[buffer(2)]]) {
    device const Instance &i = instances[base + iid];
    float2 q = float2((vid == 1 || vid == 2 || vid == 4) ? 1 : 0,
                      (vid == 2 || vid == 4 || vid == 5) ? 1 : 0);
    QuadV v;
    v.clip = u.viewProj * (i.model * float4((q - 0.5) * i.size.xy, 0, 1));
    v.uv = float2(q.x, 1 - q.y);
    v.iid = base + iid;
    return v;
}

static float dimmed(device const Instance &i, constant Uniforms &u) {
    return i.size.w > 50 ? 1.0 : 1.0 - 0.85 * u.look.w;
}

/// Text painted on wood. The texture holds coverage × strength.
fragment float4 textFragment(QuadV v [[stage_in]],
                             device const Instance *instances [[buffer(0)]],
                             constant Uniforms &u [[buffer(1)]],
                             texture2d<float> text [[texture(0)]]) {
    device const Instance &i = instances[v.iid];
    float a = text.sample(clampSampler, v.uv).r * i.color.a;
    float light = (0.72 + 0.28 * i.row.z) * dimmed(i, u);
    return float4(i.color.rgb * light * a, a);
}

static float segment(float2 p, float2 a, float2 b) {
    float2 pa = p - a, ba = b - a;
    return length(pa - ba * saturate(dot(pa, ba) / dot(ba, ba)));
}

/// The round mark on a cover: extra.x = 1 downloading (ring, extra.y),
/// 2 on this device, 3 partly on this device (ring, extra.y), 4 waiting,
/// 5 "read this folder itself".
fragment float4 badgeFragment(QuadV v [[stage_in]],
                              device const Instance *instances [[buffer(0)]],
                              constant Uniforms &u [[buffer(1)]]) {
    device const Instance &i = instances[v.iid];
    float2 p = (v.uv - 0.5) * 2 * float2(1, -1);
    float w = fwidth(p.x) * 1.2;
    float r = length(p);
    float disc = 1 - smoothstep(0.92 - w, 0.92, r);
    int kind = int(i.extra.x + 0.5);
    float3 c = float3(0.012, 0.012, 0.015);
    float3 amber = float3(0.888, 0.420, 0.089);
    float ink = 0;
    if (kind == 2) {
        float d = min(segment(p, float2(-0.36, 0.0), float2(-0.08, -0.30)),
                      segment(p, float2(-0.08, -0.30), float2(0.40, 0.30)));
        ink = 1 - smoothstep(0.10 - w, 0.10, d);
        c = mix(c, float3(0.30, 0.78, 0.42), ink);
    } else if (kind == 5) {
        float d = min(min(segment(p, float2(0, -0.32), float2(0, 0.26)),
                          segment(p, float2(-0.44, 0.34), float2(0, 0.24))),
                      min(segment(p, float2(0.44, 0.34), float2(0, 0.24)),
                          min(segment(p, float2(-0.44, -0.24), float2(0, -0.34)),
                              segment(p, float2(0.44, -0.24), float2(0, -0.34)))));
        d = min(d, min(segment(p, float2(-0.44, 0.34), float2(-0.44, -0.24)),
                       segment(p, float2(0.44, 0.34), float2(0.44, -0.24))));
        ink = 1 - smoothstep(0.07 - w, 0.07, d);
        c = mix(c, float3(0.9), ink);
    } else {
        float turn = fract(atan2(p.x, p.y) / (2 * M_PI_F) + 1);
        float amount = i.extra.y;
        if (kind == 4) { turn = fract(turn - u.eye.w * 0.9); amount = 0.25; }
        float ring = 1 - smoothstep(0.09 - w, 0.09, abs(r - 0.64));
        c = mix(c, mix(float3(0.10), amber, step(turn, amount)), ring);
        if (kind == 1) {
            float2 q = abs(p);
            c = mix(c, float3(0.9), 1 - smoothstep(0.22 - w, 0.22, max(q.x, q.y)));
        } else {
            float d = min(segment(p, float2(0, 0.28), float2(0, -0.24)),
                          min(segment(p, float2(-0.2, -0.04), float2(0, -0.26)),
                              segment(p, float2(0.2, -0.04), float2(0, -0.26))));
            c = mix(c, float3(0.9), 1 - smoothstep(0.08 - w, 0.08, d));
        }
    }
    float a = disc * 0.86 * i.color.a;
    return float4(c * dimmed(i, u) * a, a);
}

/// How far a book has been read, as a lit line in the board's edge.
fragment float4 barFragment(QuadV v [[stage_in]],
                            device const Instance *instances [[buffer(0)]],
                            constant Uniforms &u [[buffer(1)]]) {
    device const Instance &i = instances[v.iid];
    float on = step(v.uv.x, i.extra.x);
    float3 c = mix(float3(0.05, 0.035, 0.025), float3(1.30, 0.62, 0.13), on);
    return float4(c * dimmed(i, u), 1);
}

// MARK: dust in the light

struct DustV {
    float4 clip [[position]];
    float size [[point_size]];
    float glow;
};

vertex DustV dustVertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(1)]],
                        constant float4 &dust [[buffer(2)]]) {
    // dust: region width, height, amount, –. The motes stand in the room
    // (walking passes them); the region wraps around the viewer.
    float3 r = float3(hash11(vid + 1.0), hash11(vid + 71.0), hash11(vid + 151.0));
    float t = u.eye.w;
    float2 box = dust.xy;
    float2 drift = float2(sin(t * 0.13 + r.x * 40) * 0.12 + t * 0.012 * (r.z - 0.3),
                          cos(t * 0.11 + r.y * 40) * 0.10 - t * 0.010 * r.y);
    float2 q = fract(r.xy + (drift - u.eye.xy) / box) - 0.5;
    float3 p = float3(u.eye.xy + q * box, 0.25 + r.z * u.eye.z * 0.55);
    DustV v;
    v.clip = u.viewProj * float4(p, 1);
    float twinkle = 0.55 + 0.45 * sin(t * (0.5 + r.y) + r.x * 30);
    v.size = clamp(u.look.z * (0.006 + 0.012 * r.y) / v.clip.w, 1.5, 22.0);
    v.glow = dust.z * twinkle * (0.05 + 0.16 * r.x * r.x) * (1 - u.look.w);
    return v;
}

fragment float4 dustFragment(DustV v [[stage_in]], float2 q [[point_coord]]) {
    float d = length(q - 0.5) * 2;
    float a = exp(-d * d * 3.2) - 0.04;
    return float4(kWarm * max(a, 0.0) * v.glow, 0);
}

// MARK: bloom and the final picture

struct FullV { float4 clip [[position]]; float2 uv; };

vertex FullV fullVertex(uint vid [[vertex_id]]) {
    float2 q = float2((vid << 1) & 2, vid & 2);
    FullV v;
    v.clip = float4(q * 2 - 1, 0, 1);
    v.uv = float2(q.x, 1 - q.y);
    return v;
}

fragment float4 brightFragment(FullV v [[stage_in]], texture2d<float> src [[texture(0)]]) {
    float2 t = 1.0 / float2(src.get_width(), src.get_height());
    float3 c = 0;
    for (int y = -1; y <= 1; y += 2)
        for (int x = -1; x <= 1; x += 2)
            c += min(src.sample(plainSampler, v.uv + float2(x, y) * t).rgb, 8.0);
    c *= 0.25;
    float m = max(c.r, max(c.g, c.b));
    return float4(c * smoothstep(0.95, 1.7, m), 1);
}

fragment float4 downFragment(FullV v [[stage_in]], texture2d<float> src [[texture(0)]]) {
    float2 t = 1.0 / float2(src.get_width(), src.get_height());
    float3 c = src.sample(plainSampler, v.uv).rgb * 4;
    for (int y = -1; y <= 1; y += 2)
        for (int x = -1; x <= 1; x += 2)
            c += src.sample(plainSampler, v.uv + float2(x, y) * t).rgb;
    return float4(c / 8, 1);
}

fragment float4 upFragment(FullV v [[stage_in]], texture2d<float> src [[texture(0)]]) {
    float2 t = 0.5 / float2(src.get_width(), src.get_height());
    float3 c = 0;
    c += src.sample(plainSampler, v.uv + float2(-2, 0) * t).rgb;
    c += src.sample(plainSampler, v.uv + float2(2, 0) * t).rgb;
    c += src.sample(plainSampler, v.uv + float2(0, -2) * t).rgb;
    c += src.sample(plainSampler, v.uv + float2(0, 2) * t).rgb;
    c += src.sample(plainSampler, v.uv + float2(-1, 1) * t).rgb * 2;
    c += src.sample(plainSampler, v.uv + float2(1, 1) * t).rgb * 2;
    c += src.sample(plainSampler, v.uv + float2(-1, -1) * t).rgb * 2;
    c += src.sample(plainSampler, v.uv + float2(1, -1) * t).rgb * 2;
    return float4(c / 12, 1);
}

fragment float4 finalFragment(FullV v [[stage_in]], constant Post &post [[buffer(0)]],
                              texture2d<float> hdr [[texture(0)]],
                              texture2d<float> bloom [[texture(1)]]) {
    float3 c = hdr.sample(plainSampler, v.uv).rgb;
    c += bloom.sample(plainSampler, v.uv).rgb * post.look.x;
    float2 q = (v.uv - 0.5) * float2(1.05, 1.0);
    c *= 1 - post.look.y * smoothstep(0.38, 0.78, length(q));
    // Straight through up to 0.8 — cover art keeps its colours — and a
    // soft shoulder above it.
    float3 over = max(c - 0.8, 0.0) / 0.2;
    c = min(c, 0.8) + 0.2 * (over / (1 + over));
    c = mix(c, post.fade.rgb, post.fade.a);
    // Half a step of noise: the dark gradients would band without it.
    float g = hash21(floor(v.clip.xy) + fract(post.look.z) * 61.0) - 0.5;
    return float4(max(c + g * 0.0022, 0.0), 1);
}
"""#
}
