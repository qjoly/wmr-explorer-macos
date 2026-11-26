// shaders.h — Metal shader of the VR desktop, compiled at startup.
//
// One fragment per panel pixel: the pixel is turned into a view ray with the
// factory lens model (once per colour channel, which also removes the chromatic
// aberration), then the ray is intersected with the virtual screens.
// The screen geometry mirrors DeskRayHit() in geometry.h.
#pragma once

static const char *kDeskShaderSource = R"METAL(
#include <metal_stdlib>
using namespace metal;

struct EyeU {
    float4 invAffine[3];   // rows: undistorted panel pixel -> view-plane tangents
    float4 center[3];      // per channel: distortion centre (panel pixels)
    float4 k[3];           // per channel: radial polynomial
    float4 toScreen[3];    // rows: eye ray -> workspace frame
    float4 toHead[3];      // rows: eye ray -> head frame
    float4 originScreen;
    float4 originWorld;
    float4 originHead;
    float4 visible;        // xy centre, z radius of the area seen through the lens
};

struct CamU {
    float4 fromHead[3];    // rows: head frame -> camera frame
    float4 posHead;
    float4 fc;             // fx fy cx cy
    float4 kA;             // k1 k2 k3 codx
    float4 kB;             // k4 k5 k6 cody
    float4 misc;           // p1 p2 metric_radius^2 enabled
};

struct FrameU {
    EyeU eye[2];
    CamU cam[2];
    float4 anchor[3];      // rows: workspace frame -> world
    float4 screen;         // distance, angular width (rad), flat width (m), curved flag
    float4 screens[3];     // per screen: cos, sin of its yaw (to rotate into its frame), yaw, ready
    float4 screenSize[3];  // per screen: curved height (m), flat height (m)
    float4 pointer;        // screen index (-1: none), u, v, pulse progress (0..1, <0: off)
    float4 pointerSize;    // ring unit in u and in v, cursor image shown
    float4 cursor;         // cursor image size in u and in v, hot spot within the image (0..1)
    float4 opts;          // passthrough mode, passthrough depth (m), lod scale, brightness
    float4 hudRect;        // centre xy and half size xy on the head-frame view plane
    float4 misc;           // hud alpha, eye split (px), floor height (m), probe enabled
    float4 probe;          // frame number, recording mark shown, one pass for the three colours (no lens)
    float4 scene;          // backdrop image present, workspace yaw, gain
    float4 menu;           // the open menu, in points of its screen: centre x, y, half width, half height
    float4 menuScreen;     // its screen (-1: none), the size of that screen in points, corner radius
    float4 floatCentre[4]; // per floating window: centre in the workspace frame, state (0 off, 1 shown, 2 being moved)
    float4 floatRight[4];  // right vector divided by the width
    float4 floatUp[4];     // up vector divided by the height
    float4 floatNormal[4]; // normal, pointing away from the user
};

struct VOut { float4 pos [[position]]; };

vertex VOut vertMain(uint vid [[vertex_id]])
{
    float2 p[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    VOut o;
    o.pos = float4(p[vid], 0, 1);
    return o;
}

static float3 rows(float4 r0, float4 r1, float4 r2, float3 v)
{
    return float3(dot(r0.xyz, v), dot(r1.xyz, v), dot(r2.xyz, v));
}

// Dark room with a floor grid: gives the eyes a fixed reference around the screens.
static float3 environment(float3 d, float3 o, float floorY)
{
    float3 zenith = float3(0.003, 0.004, 0.010);
    float3 horizon = float3(0.016, 0.024, 0.045);
    float h = 1.0 - abs(d.y);
    float3 sky = mix(zenith, horizon, h * h * h);

    float t = (o.y - floorY) / max(-d.y, 1e-4);
    float2 g = o.xz + d.xz * t;
    float2 fw = max(fwidth(g), float2(1e-5));
    float2 dist = abs(fract(g - 0.5) - 0.5) / fw;
    float grid = (1.0 - saturate(min(dist.x, dist.y) - 0.5)) * saturate(1.0 - 2.0 * max(fw.x, fw.y));
    float3 ground = mix(float3(0.005, 0.007, 0.013), float3(0.05, 0.10, 0.17), grid);
    float fade = exp(-t * 0.14) * step(d.y, 0.0);
    return mix(sky, ground, fade);
}

// Equirectangular photo around the user: level with the horizon, turning with the screens.
static float3 backdrop(texture2d<float> tex, float3 d, float yaw, float gain)
{
    constexpr sampler smp(filter::linear, mip_filter::linear, s_address::repeat, t_address::clamp_to_edge, max_anisotropy(4));
    float2 uv = float2((atan2(d.x, -d.z) + yaw) / 6.2831853 + 0.5, acos(clamp(d.y, -1.0, 1.0)) / 3.14159265);
    // Behind the user the azimuth wraps: take the derivatives where it does not.
    float2 wrapped = float2(fract(uv.x + 0.5), uv.y);
    float2 gx = dfdx(uv), gy = dfdy(uv), hx = dfdx(wrapped), hy = dfdy(wrapped);
    if (dot(hx, hx) + dot(hy, hy) < dot(gx, gx) + dot(gy, gy)) { gx = hx; gy = hy; }
    return tex.sample(smp, uv, gradient2d(gx, gy)).rgb * gain;
}

// Projects a head-frame point into a tracking camera (rational 6KT model). Returns grey, weight.
static float2 camSample(texture2d<float> tex, sampler s, CamU c, float3 pointHead)
{
    float3 v = pointHead - c.posHead.xyz;
    float3 pc = rows(c.fromHead[0], c.fromHead[1], c.fromHead[2], v);
    float2 xp = pc.xy / max(pc.z, 1e-4) - float2(c.kA.w, c.kB.w);
    float rs = dot(xp, xp);
    float a = 1.0 + rs * (c.kA.x + rs * (c.kA.y + rs * c.kA.z));
    float b = 1.0 + rs * (c.kB.x + rs * (c.kB.y + rs * c.kB.z));
    float xyp = xp.x * xp.y;
    float2 tang = float2((rs + 2.0 * xp.x * xp.x) * c.misc.y + xyp * c.misc.x,
                         (rs + 2.0 * xp.y * xp.y) * c.misc.x + xyp * c.misc.y);
    float2 xd = xp * (a / b) + tang + float2(c.kA.w, c.kB.w);
    float2 uv = (xd * c.fc.xy + c.fc.zw) / float2(640.0, 480.0);
    float2 border = min(uv, 1.0 - uv);
    float w = saturate(min(border.x, border.y) * 20.0) * step(1e-3, pc.z) * step(rs, c.misc.z) * c.misc.w;
    return float2(tex.sample(s, uv, level(0)).r, w);
}

// The pointer image over a surface, drawn where the pointer is at this very frame (the captured
// picture is older) and not clipped by the surface's edges. Premultiplied.
static float4 cursorOver(texture2d<float> tex, constant FrameU &u, float2 uv, float2 gx, float2 gy)
{
    constexpr sampler smp(filter::linear, mip_filter::linear, address::clamp_to_zero);
    float2 cuv = (uv - u.pointer.yz) / u.cursor.xy + u.cursor.zw;
    if (cuv.x <= 0.0 || cuv.x >= 1.0 || cuv.y <= 0.0 || cuv.y >= 1.0) return float4(0);
    float2 lod = u.opts.z / u.cursor.xy;
    return tex.sample(smp, cuv, gradient2d(gx * lod, gy * lod));
}

// Shrinking ring around the pointer: makes it easy to find after a jump.
static float3 pulseRing(constant FrameU &u, float2 uv, float3 colour)
{
    float r = length((uv - u.pointer.yz) / u.pointerSize.xy);
    float radius = mix(7.0, 1.2, u.pointer.w);
    float ring = saturate(1.0 - abs(r - radius) / 0.45) * (1.0 - u.pointer.w * u.pointer.w);
    return mix(colour, float3(0.25, 0.85, 1.0), ring * 0.9);
}

// How much of a pixel lies inside the open menu (a rounded rectangle on its screen).
static float menuCover(constant FrameU &u, float2 uv, float2 fw)
{
    float2 size = u.menuScreen.yz;
    float radius = u.menuScreen.w;
    float2 d = abs(uv * size - u.menu.xy) - u.menu.zw + radius;
    float outside = length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - radius;
    return saturate(0.5 - outside / max(max(fw.x * size.x, fw.y * size.y), 1e-6));
}

// Surfaces 0 to 2 are the screens, 3 to 6 the floating windows.
fragment float4 fragMain(VOut in [[stage_in]],
                         constant FrameU &u [[buffer(0)]],
                         array<texture2d<float>, 7> desk [[texture(0)]],
                         texture2d<float> cam0 [[texture(7)]],
                         texture2d<float> cam1 [[texture(8)]],
                         texture2d<float> hud [[texture(9)]],
                         texture2d<float> cursorTex [[texture(10)]],
                         texture2d<float> scene [[texture(11)]])
{
    constexpr sampler deskSmp(filter::linear, mip_filter::linear, address::clamp_to_edge, max_anisotropy(8));
    constexpr sampler linSmp(filter::linear, address::clamp_to_edge);

    float2 px = in.pos.xy;
    // Latency probe: the frame number as 16 black/white blocks in the (invisible) top-left corner.
    if (u.misc.w > 0.5 && px.y < 16.0 && px.x < 256.0)
        return float4(float3((int(u.probe.x) >> int(px.x / 16.0)) & 1), 1.0);
    int e = px.x < u.misc.y ? 0 : 1;
    EyeU eye = u.eye[e];

    float lens = eye.visible.z - distance(px, eye.visible.xy);
    if (lens < -2.0) return float4(0, 0, 0, 1);

    float dist = u.screen.x, theta = u.screen.y, curved = u.screen.w;
    float3 result = float3(0);
    int channels = u.probe.z > 0.5 ? 1 : 3;
    for (int c = 0; c < channels; c++) {
        // Lens model: panel pixel -> ray in the eye frame (x right, y down, z forward).
        float2 d = px - eye.center[c].xy;
        float r2 = dot(d, d);
        float f = 1.0 + r2 * (eye.k[c].x + r2 * (eye.k[c].y + r2 * eye.k[c].z));
        float3 p = float3(d * f + eye.center[c].xy, 1.0);
        float3 t = rows(eye.invAffine[0], eye.invAffine[1], eye.invAffine[2], p);
        float3 ray = float3(t.xy / t.z, 1.0);

        float3 ds = rows(eye.toScreen[0], eye.toScreen[1], eye.toScreen[2], ray);
        float3 os = eye.originScreen.xyz;

        float3 dw = normalize(rows(u.anchor[0], u.anchor[1], u.anchor[2], ds));
        float3 col = u.scene.x > 0.5 ? backdrop(scene, dw, u.scene.y, u.scene.z) : environment(dw, eye.originWorld.xyz, u.misc.z);

        float3 dh = normalize(rows(eye.toHead[0], eye.toHead[1], eye.toHead[2], ray));
        if (u.opts.x > 0.5) {
            // Passthrough: reproject the tracking cameras assuming everything sits at one depth.
            float3 ph = eye.originHead.xyz + dh * u.opts.y;
            float2 s0 = camSample(cam0, linSmp, u.cam[0], ph);
            float2 s1 = camSample(cam1, linSmp, u.cam[1], ph);
            float2 own = e == 0 ? s0 : s1, other = e == 0 ? s1 : s0;
            float wOther = other.y * (1.0 - own.y);
            float grey = (own.x * own.y + other.x * wOther) / max(own.y + wOther, 1e-4);
            float where = u.opts.x > 1.5 ? 1.0 : smoothstep(-0.26, -0.42, dw.y);
            col = mix(col, float3(grey), where * saturate(own.y + wOther));
        }

        // Curved screens share one cylinder around the anchor, seen from inside.
        float qa = max(dot(ds.xz, ds.xz), 1e-8);
        float qb = 2.0 * dot(os.xz, ds.xz);
        float qc = dot(os.xz, os.xz) - dist * dist;
        float tc = (-qb + sqrt(max(qb * qb - 4.0 * qa * qc, 0.0))) / (2.0 * qa);
        float3 pc = os + tc * ds;
        float phi = atan2(pc.x, -pc.z);
        float4 cursorCol = float4(0);
        float menuShown = 0.0;

        for (int i = 0; i < 3; i++) {
            float4 sc = u.screens[i];
            if (sc.w < 0.5) continue;
            float delta = phi + sc.z;
            delta -= 6.2831853 * round(delta / 6.2831853);
            float2 uvCurved = float2(delta / theta + 0.5, 0.5 - pc.y / u.screenSize[i].x);

            // Flat screen: plane tangent to the cylinder, in the screen's own frame.
            float3 dl = float3(ds.x * sc.x + ds.z * sc.y, ds.y, -ds.x * sc.y + ds.z * sc.x);
            float3 ol = float3(os.x * sc.x + os.z * sc.y, os.y, -os.x * sc.y + os.z * sc.x);
            float tf = (-dist - ol.z) / min(dl.z, -1e-6);
            float3 pf = ol + tf * dl;
            float2 uvFlat = float2(pf.x / u.screen.z + 0.5, 0.5 - pf.y / u.screenSize[i].y);

            float2 uv = mix(uvFlat, uvCurved, curved);
            float front = mix(step(dl.z, 0.0), 1.0, curved);
            float2 gx = dfdx(uv), gy = dfdy(uv);
            if (u.pointerSize.z > 0.5 && int(u.pointer.x) == i && front > 0.5) cursorCol = cursorOver(cursorTex, u, uv, gx, gy);
            float2 fw = max(abs(gx) + abs(gy), float2(1e-7));
            float2 edge = saturate((0.5 - abs(uv - 0.5)) / fw + 0.5);
            // Where a screen is seen edge-on, uv races through every value: that is not coverage.
            float onScreen = edge.x * edge.y * front * step(max(fw.x, fw.y), 0.2);
            if (onScreen > 0.0) {
                float3 deskCol = desk[i].sample(deskSmp, uv, gradient2d(gx * u.opts.z, gy * u.opts.z)).rgb;
                if (u.pointer.w >= 0.0 && int(u.pointer.x) == i) deskCol = pulseRing(u, uv, deskCol);
                col = mix(col, deskCol, onScreen);
                if (int(u.menuScreen.x) == i) menuShown = menuCover(u, uv, fw) * onScreen;
            }
        }

        // Floating windows: flat panels in front of everything else, but the menu, which shows through.
        for (int j = 0; j < 4; j++) {
            float4 centre = u.floatCentre[j];
            if (centre.w < 0.5) continue;
            float3 normal = u.floatNormal[j].xyz;
            float along = dot(ds, normal);
            float3 hit = os + ds * (dot(centre.xyz - os, normal) / max(along, 1e-5)) - centre.xyz;
            float2 uv = float2(dot(hit, u.floatRight[j].xyz) + 0.5, 0.5 - dot(hit, u.floatUp[j].xyz));
            float2 gx = dfdx(uv), gy = dfdy(uv);
            float front = step(1e-4, along);
            float2 fw = max(abs(gx) + abs(gy), float2(1e-7));
            float2 edge = saturate((0.5 - abs(uv - 0.5)) / fw + 0.5);
            float onPanel = edge.x * edge.y * front * step(max(fw.x, fw.y), 0.2) * (1.0 - menuShown);
            if (onPanel > 0.0) {
                // A window comes with its own alpha (round corners), premultiplied.
                float4 panel = desk[3 + j].sample(deskSmp, uv, gradient2d(gx * u.opts.z, gy * u.opts.z));
                float3 panelCol = panel.rgb + col * (1.0 - panel.a);
                if (u.pointer.w >= 0.0 && int(u.pointer.x) == 3 + j) panelCol = pulseRing(u, uv, panelCol);
                if (centre.w > 1.5) {
                    // The one being moved wears a bright frame, a few pixels wide.
                    float2 inset = (0.5 - abs(uv - 0.5)) / fw;
                    panelCol = mix(panelCol, float3(0.25, 0.85, 1.0), saturate((6.0 - min(inset.x, inset.y)) / 1.5));
                }
                col = mix(col, panelCol, onPanel);
            }
            if (u.pointerSize.z > 0.5 && int(u.pointer.x) == 3 + j && front > 0.5) cursorCol = cursorOver(cursorTex, u, uv, gx, gy);
        }
        col = col * (1.0 - cursorCol.a) + cursorCol.rgb;

        if (u.misc.x > 0.001) {
            float2 th = dh.xy / max(-dh.z, 1e-4);
            float2 huv = (th - u.hudRect.xy) / (2.0 * u.hudRect.zw) + 0.5;
            huv.y = 1.0 - huv.y;
            float4 hc = hud.sample(linSmp, huv, level(0));
            float inside = step(0.0, huv.x) * step(huv.x, 1.0) * step(0.0, huv.y) * step(huv.y, 1.0) * step(dh.z, 0.0) * u.misc.x;
            col = col * (1.0 - hc.a * inside) + hc.rgb * inside;
        }
        if (u.probe.y > 0.5) {
            // Recording: a red dot at the top right of the view.
            float2 th = dh.xy / max(-dh.z, 1e-4);
            float spot = saturate((0.016 - distance(th, float2(0.5, 0.42))) / 0.003) * step(dh.z, 0.0);
            col = mix(col, float3(0.8, 0.03, 0.03), spot);
        }
        if (channels == 1) result = col;
        else result[c] = col[c];
    }
    return float4(result * saturate(lens) * u.opts.w, 1.0);
}
)METAL";
