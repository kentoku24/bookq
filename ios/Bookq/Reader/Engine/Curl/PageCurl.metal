#include <metal_stdlib>
using namespace metal;

// The turning pages (spec 2026-12-25-ios-page-curl). Points on the screen
// plane are in points, y down, height towards the reader; sheet coordinates
// and the fold are those of BookqCore's `PaperFold`, whose formulas these
// functions repeat per vertex and per pixel.
//
// Colours are the display's encoded values from the texture to the drawable,
// as Core Animation treats them: filtered in linear light, a screentone
// would change its grey at the moment the resting page takes over.

// The structs mirror the ones in CurlRenderer.swift.
struct CurlFrame {
    float4 paper;       // blank paper
    float4 background;  // the reader's
    float2 screen;      // size
    float2 light;       // towards the light, per point of height
    float towards;      // which way u grows on screen
    float eye;          // distance of the reader's eye
    int leafCount;
    int bendCount;      // intervals in the bend table
};

struct CurlLeaf {
    float2 normal;
    float2 size;
    float2 origin;      // screen position of the spine's upper end
    float offset;
    float bend;
    float relief;       // 0…1: how much of the light and shadow to show
    float height;       // of the folded-back paper
    float margin;       // where the paper begins, from the spine
    float pad;
};

enum CurlKind { curlBlank = 0, curlPicture = 1, curlColour = 2 };

struct CurlFace {
    float4 colour;      // of a page that has no picture yet
    float2 fit;         // the picture's size as a share of the page's
    int kind;           // CurlKind
    int leftAtSpine;    // which of the page's sides is at the spine
    int index;          // the sheet's place in the run
    int isBack;
};

struct CurlPage {
    float4 shown;       // minX minY maxX maxY on screen
    float4 whole;       // the same of the page it is a part of
    float4 colour;
    float2 fit;
    int kind;
    int pad;
};

constexpr sampler pageSampler(coord::normalized, address::clamp_to_edge,
                              filter::linear, mip_filter::linear, max_anisotropy(8));

/// The resting page is drawn by Core Animation from the full-size bitmap.
/// Without the bias a page decoded a little larger than it is shown would
/// take a share of the half-size level and look softer than at rest.
constant float kDetail = -0.75;
/// Light that reaches paper facing away from the lamp.
constant float kAmbient = 0.56;
/// Darkest shadow, right where two sheets meet.
constant float kShadow = 0.62;

// MARK: - Paper

/// (across, height, angle) at `s` of the way round the bend.
static float3 bendAt(constant float4 *table, int count, float s) {
    const float x = saturate(s) * float(count);
    const int i = min(int(x), count - 1);
    return mix(table[i].xyz, table[i + 1].xyz, x - float(i));
}

struct SheetVertex {
    float4 position [[position]];
    float2 sheet;       // u, v
    float3 place;       // screen x, y and height
};

vertex SheetVertex curlSheetVertex(uint id [[vertex_id]],
                                   constant float2 *points [[buffer(0)]],
                                   constant CurlFrame &frame [[buffer(1)]],
                                   constant CurlLeaf &leaf [[buffer(2)]],
                                   constant float4 *bend [[buffer(3)]]) {
    const float2 p = points[id];
    const float t = dot(p, leaf.normal) - leaf.offset;
    float2 q = p;
    float height = 0;
    if (t > 0) {
        if (t < leaf.bend) {
            const float3 curve = bendAt(bend, frame.bendCount, t / leaf.bend);
            q = p - leaf.normal * (t - leaf.bend * curve.x);
            height = leaf.bend * curve.y;
        } else {
            q = p - leaf.normal * (2 * t - leaf.bend);
            height = leaf.height;
        }
    }
    SheetVertex out;
    out.sheet = p;
    out.place = float3(leaf.origin.x + frame.towards * q.x, leaf.origin.y + q.y, height);
    // Seen from over the middle of the screen: paper at height 0 is drawn
    // to scale, and what comes up spreads outwards.
    const float2 ndc = float2(out.place.x / frame.screen.x * 2 - 1,
                              1 - out.place.y / frame.screen.y * 2);
    out.position = float4(ndc, 0, 1 - height / frame.eye);
    return out;
}

// MARK: - Light

/// Share of the sky that a sheet at height `h` takes from a point at
/// distance `s` outside its edge (negative: under it). Exact for a half
/// plane; soft in proportion to the height, gone when the sheet lies down.
static float covered(float s, float h) {
    return 0.5 - 0.5 * s / sqrt(s * s + h * h + 1e-4);
}

/// Light left at `place` by the sheet `leaf` over it. `own`: the place is on
/// the front of that sheet itself, so only what is folded back over it counts.
static float shadow(constant CurlLeaf &leaf, constant CurlFrame &frame,
                    constant float4 *bend, float3 place, bool own) {
    if (leaf.bend <= 0) { return 1; }
    const float2 at = place.xy + frame.light * max(leaf.height - place.z, 0.0);
    const float2 p = float2((at.x - leaf.origin.x) * frame.towards, at.y - leaf.origin.y);
    const float past = dot(p, leaf.normal) - leaf.offset;

    // Straight across the fold from here: how much paper has been lifted, up
    // to the sheet's outer edge. Its upper and lower ends are left to the
    // soft limits below: straight across a leaning fold the paper is over all
    // at once there, and a shadow that went by it would end in a hard line.
    const float2 foot = p - leaf.normal * past;
    const float paper = (leaf.size.x - foot.x) / leaf.normal.x;
    const float gone = saturate(paper / leaf.bend);
    const float3 rim = bendAt(bend, frame.bendCount, min(gone, 0.5));
    const float3 edge = bendAt(bend, frame.bendCount, gone);
    const float outside = past - leaf.bend * rim.x;

    // On the page that comes up from under the sheet: everything on the
    // other side of the roll is covered.
    const float low = leaf.bend * rim.y;
    const float2 underEnd = float2(-foot.y - leaf.normal.y * leaf.bend * 0.5,
                                   foot.y + leaf.normal.y * leaf.bend * 0.5 - leaf.size.y);
    const float under = covered(outside, low)
        * max(covered(underEnd.x, low) + covered(underEnd.y, low) - 1, 0.0);

    // On what the sheet is folded back over: from its roll to its edge.
    const float lift = leaf.bend * edge.y;
    const float high = max(lift - place.z, lift * 0.3);
    const float back = leaf.bend - past;
    const float2 overEnd = float2(-foot.y - leaf.normal.y * back,
                                  foot.y + leaf.normal.y * back - leaf.size.y);
    const float over = max(covered(outside, high) + covered(back - paper, high) - 1, 0.0)
        * max(covered(overEnd.x, high) + covered(overEnd.y, high) - 1, 0.0);

    // From the one to the other across the roll. Only what lies beyond the
    // paper's ends can be seen there, where the shadow has to go on from the
    // page without a step.
    const float side = own ? 0 : smoothstep(0.0, max(leaf.bend * rim.x, 1e-3), past);
    return 1 - kShadow * leaf.relief * mix(over, under, side);
}

/// Half a step of noise where there is light and shadow: 8 bits are too few
/// for a soft shadow on white paper. Nothing where the paper is as at rest.
static float3 shade(float3 colour, float light, float2 pixel) {
    if (light > 0.9995 && light < 1.0005) { return colour; }
    const float noise = fract(52.9829189 * fract(dot(pixel, float2(0.06711056, 0.00583715))));
    return colour * light + (noise - 0.5) / 255;
}

// MARK: - Pages lying open

struct PageVertex {
    float4 position [[position]];
    float2 place;
    float2 uv;
};

vertex PageVertex curlPageVertex(uint id [[vertex_id]],
                                 constant CurlPage &page [[buffer(0)]],
                                 constant CurlFrame &frame [[buffer(1)]]) {
    PageVertex out;
    out.place = mix(page.shown.xy, page.shown.zw, float2(id & 1, id >> 1));
    out.uv = (out.place - page.whole.xy) / (page.whole.zw - page.whole.xy);
    out.position = float4(out.place.x / frame.screen.x * 2 - 1,
                          1 - out.place.y / frame.screen.y * 2, 0, 1);
    return out;
}

static float4 picture(texture2d<float> page, float2 uv, float2 fit) {
    const float2 q = (uv - 0.5) / fit + 0.5;
    // No branch: the texture's level of detail comes from q's derivatives.
    const float4 c = page.sample(pageSampler, q, bias(kDetail));
    const bool letterboxed = any(fit < 1) && (any(q < 0) || any(q > 1));
    return letterboxed ? float4(0) : c;
}

fragment float4 curlPageFragment(PageVertex in [[stage_in]],
                                 constant CurlPage &page [[buffer(0)]],
                                 constant CurlFrame &frame [[buffer(1)]],
                                 constant CurlLeaf *leaves [[buffer(2)]],
                                 constant float4 *bend [[buffer(3)]],
                                 texture2d<float> texture [[texture(0)]]) {
    float3 colour = page.colour.rgb;
    if (page.kind == curlPicture) {
        const float4 c = picture(texture, in.uv, page.fit);
        colour = c.rgb + (1 - c.a) * frame.background.rgb;
    }
    float light = 1;
    for (int i = 0; i < frame.leafCount; i++) {
        light *= shadow(leaves[i], frame, bend, float3(in.place, 0), false);
    }
    return float4(shade(colour, light, in.position.xy), 1);
}

// MARK: - Sheets in the air

fragment float4 curlSheetFragment(SheetVertex in [[stage_in]],
                                  constant CurlFace &face [[buffer(0)]],
                                  constant CurlFrame &frame [[buffer(1)]],
                                  constant CurlLeaf *leaves [[buffer(2)]],
                                  constant float4 *bend [[buffer(3)]],
                                  texture2d<float> texture [[texture(0)]]) {
    constant CurlLeaf &leaf = leaves[face.index];
    const bool isBack = face.isBack != 0;

    // What is printed here.
    const float2 p = in.sheet;
    float2 uv = float2((p.x - leaf.margin) / (leaf.size.x - leaf.margin), p.y / leaf.size.y);
    if (face.leftAtSpine == 0) { uv.x = 1 - uv.x; }
    const float4 c = picture(texture, uv, face.fit);
    float3 colour = face.colour.rgb;
    if (face.kind == curlPicture) {
        colour = c.rgb + (1 - c.a) * frame.background.rgb;
    } else if (face.kind == curlBlank) {
        // The front shows through, as ink does on thin paper.
        const float ink = c.a * (1 - dot(c.rgb, float3(0.299, 0.587, 0.114)));
        colour = frame.paper.rgb * (1 - 0.09 * ink);
    }

    // Which way the paper faces here.
    const float t = dot(p, leaf.normal) - leaf.offset;
    float angle = 0;
    if (t > 0) {
        angle = t < leaf.bend ? bendAt(bend, frame.bendCount, t / leaf.bend).z : M_PI_F;
    }
    const float side = isBack ? -1 : 1;
    const float2 across = float2(frame.towards * leaf.normal.x, leaf.normal.y);
    const float2 lean = -side * sin(angle) * across;
    // 1 where the paper lies flat, whichever face is up.
    const float lit = max(side * cos(angle) + dot(lean, frame.light), 0.0);
    float light = mix(1.0, kAmbient + (1 - kAmbient) * lit, leaf.relief);

    // Shadows: on the front, those of every sheet; on a back, those of the
    // sheets that come down on top of it.
    for (int i = isBack ? face.index + 1 : 0; i < frame.leafCount; i++) {
        light *= shadow(leaves[i], frame, bend, in.place, i == face.index);
    }

    // The cut edge of the paper, seen against the page below it.
    const float2 pixel = max(fwidth(p), 1e-4);
    const float3 cut = float3(leaf.size.x - p.x, p.y, leaf.size.y - p.y) / pixel.xyy;
    const float rim = 1 - saturate(min3(cut.x, cut.y, cut.z));
    light *= 1 - 0.16 * rim * saturate(in.place.z / 8);

    return float4(shade(colour, light, in.position.xy), 1);
}
