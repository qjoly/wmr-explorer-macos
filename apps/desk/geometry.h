// geometry.h — workspace geometry shared by the renderer and the gaze commands.
//
// Workspace frame: origin at the anchor (where the head was at the last recenter),
// x right, y up, -z towards the centre screen. Screens sit on a cylinder of radius
// `distance` around the y axis (curved), or on planes tangent to it (flat).
// The shader in shaders.h repeats this math per pixel: keep both in sync.
#pragma once

#include <math.h>
#include <string.h>

#include "wmr_rt.h"

static const int kMaxScreens = 3;

struct V3 { double x, y, z; };
struct M3 { double m[9]; }; // row-major, column vectors

static inline M3 mul(const M3 &a, const M3 &b)
{
    M3 r;
    for (int i = 0; i < 3; i++)
        for (int j = 0; j < 3; j++) r.m[i * 3 + j] = a.m[i * 3] * b.m[j] + a.m[i * 3 + 1] * b.m[3 + j] + a.m[i * 3 + 2] * b.m[6 + j];
    return r;
}
static inline M3 transpose(const M3 &a)
{
    M3 r;
    for (int i = 0; i < 3; i++)
        for (int j = 0; j < 3; j++) r.m[i * 3 + j] = a.m[j * 3 + i];
    return r;
}
static inline V3 apply(const M3 &a, V3 v)
{
    return {a.m[0] * v.x + a.m[1] * v.y + a.m[2] * v.z, a.m[3] * v.x + a.m[4] * v.y + a.m[5] * v.z, a.m[6] * v.x + a.m[7] * v.y + a.m[8] * v.z};
}
static inline M3 fromArray(const double *m)
{
    M3 r;
    memcpy(r.m, m, sizeof(r.m));
    return r;
}
static inline M3 fromQuat(wmr_quat q)
{
    double x = q.x, y = q.y, z = q.z, w = q.w;
    return {{1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w),
             2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w),
             2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)}};
}
static inline M3 rotX(double a) { return {{1, 0, 0, 0, cos(a), -sin(a), 0, sin(a), cos(a)}}; }
static inline M3 rotY(double a) { return {{cos(a), 0, sin(a), 0, 1, 0, -sin(a), 0, cos(a)}}; }
static inline M3 rotZ(double a) { return {{cos(a), -sin(a), 0, sin(a), cos(a), 0, 0, 0, 1}}; }

// Screen 0 is the main display in the centre; the next ones go right, then left.
static inline int DeskScreenSlot(int index) { return index == 0 ? 0 : index == 1 ? 1 : -1; }

// Yaw of a screen centre as seen from the anchor, in radians, positive to the left.
static inline double DeskScreenYaw(int index, double widthDeg, double gapDeg)
{
    return -DeskScreenSlot(index) * (widthDeg + gapDeg) * M_PI / 180.0;
}

struct DeskWorkspace {
    int screenCount;
    double aspect[kMaxScreens]; // width / height of each desktop
    double widthDeg, gapDeg, distance;
    bool curved;
};

struct DeskHit { int screen; double u, v; };

// Where a ray (workspace frame) crosses the surface screen i lies on, within the screen or not.
// u, v run 0..1 from the top left of that desktop.
static inline bool DeskRayScreen(const DeskWorkspace &w, int i, V3 o, V3 d, double *u, double *v)
{
    double theta = w.widthDeg * M_PI / 180.0, dist = w.distance, yaw = DeskScreenYaw(i, w.widthDeg, w.gapDeg);
    if (w.curved) {
        double a = d.x * d.x + d.z * d.z, b = 2 * (o.x * d.x + o.z * d.z), c = o.x * o.x + o.z * o.z - dist * dist;
        double disc = b * b - 4 * a * c;
        if (a < 1e-12 || disc < 0) return false;
        double t = (-b + sqrt(disc)) / (2 * a);
        V3 p = {o.x + t * d.x, o.y + t * d.y, o.z + t * d.z};
        double delta = atan2(p.x, -p.z) + yaw;
        delta -= 2 * M_PI * round(delta / (2 * M_PI));
        *u = delta / theta + 0.5;
        *v = 0.5 - p.y / (dist * theta / w.aspect[i]);
    } else {
        M3 toLocal = rotY(-yaw);
        V3 ol = apply(toLocal, o), dl = apply(toLocal, d);
        if (dl.z > -1e-9) return false;
        double t = (-dist - ol.z) / dl.z, width = 2 * dist * tan(fmin(theta, 2.9) / 2);
        *u = (ol.x + t * dl.x) / width + 0.5;
        *v = 0.5 - (ol.y + t * dl.y) / (width / w.aspect[i]);
    }
    return true;
}

// The point of screen i at u, v: the reverse of DeskRayScreen.
static inline V3 DeskScreenPoint(const DeskWorkspace &w, int i, double u, double v)
{
    double theta = w.widthDeg * M_PI / 180.0, dist = w.distance, yaw = DeskScreenYaw(i, w.widthDeg, w.gapDeg);
    if (w.curved) {
        double phi = (u - 0.5) * theta - yaw;
        return {dist * sin(phi), (0.5 - v) * dist * theta / w.aspect[i], -dist * cos(phi)};
    }
    double width = 2 * dist * tan(fmin(theta, 2.9) / 2);
    return apply(rotY(yaw), {(u - 0.5) * width, (0.5 - v) * width / w.aspect[i], -dist});
}

// Where a ray meets a screen.
static inline bool DeskRayHit(const DeskWorkspace &w, V3 o, V3 d, DeskHit *hit)
{
    for (int i = 0; i < w.screenCount; i++) {
        double u, v;
        if (!DeskRayScreen(w, i, o, d, &u, &v) || u < 0 || u > 1 || v < 0 || v > 1) continue;
        *hit = {i, u, v};
        return true;
    }
    return false;
}

// The screen a ray passes closest to: u, v lie outside 0..1 when it misses it. `away` is by how much,
// as an angle (radians).
static inline bool DeskRayNearest(const DeskWorkspace &w, V3 o, V3 d, DeskHit *hit, double *away)
{
    double theta = w.widthDeg * M_PI / 180.0;
    *away = INFINITY;
    for (int i = 0; i < w.screenCount; i++) {
        double u, v;
        if (!DeskRayScreen(w, i, o, d, &u, &v)) continue;
        double miss = hypot(fmax(fabs(u - 0.5) - 0.5, 0) * theta, fmax(fabs(v - 0.5) - 0.5, 0) * theta / w.aspect[i]);
        if (miss >= *away) continue;
        *away = miss;
        *hit = {i, u, v};
    }
    return *away < INFINITY;
}

// Floating windows: flat panels facing the anchor, anywhere around it. As surfaces they come
// after the screens: surface kMaxScreens + n is floating window n.
static const int kMaxFloats = 4;
static const int kMaxSurfaces = kMaxScreens + kMaxFloats;

struct DeskFloat {
    bool on;
    double yaw, pitch;    // direction of the panel centre from the anchor (radians, yaw positive to the left)
    double width, height; // metres
    double distance;
    double x, y, w, h;    // frame of the window on its display, global coordinates: where the pointer is when on the panel
    bool follow;          // tags along: dragged with the gaze so as to stay in sight
};

struct DeskFloatBasis { V3 centre, right, up, normal; };

static inline DeskFloatBasis DeskFloatFrame(const DeskFloat &f)
{
    V3 n = {-sin(f.yaw) * cos(f.pitch), sin(f.pitch), -cos(f.yaw) * cos(f.pitch)}, r = {cos(f.yaw), 0, -sin(f.yaw)};
    V3 up = {r.y * n.z - r.z * n.y, r.z * n.x - r.x * n.z, r.x * n.y - r.y * n.x};
    return {{n.x * f.distance, n.y * f.distance, n.z * f.distance}, r, up, n};
}

// The point of a floating panel at u, v, on it or beyond its edges.
static inline V3 DeskFloatPoint(const DeskFloat &f, double u, double v)
{
    DeskFloatBasis b = DeskFloatFrame(f);
    double x = (u - 0.5) * f.width, y = (0.5 - v) * f.height;
    return {b.centre.x + b.right.x * x + b.up.x * y, b.centre.y + b.right.y * x + b.up.y * y, b.centre.z + b.right.z * x + b.up.z * y};
}

// Where a ray (workspace frame) meets a floating panel; u, v run 0..1 from its top left.
static inline bool DeskFloatHit(const DeskFloat &f, V3 o, V3 d, double *u, double *v)
{
    if (!f.on) return false;
    DeskFloatBasis b = DeskFloatFrame(f);
    double along = d.x * b.normal.x + d.y * b.normal.y + d.z * b.normal.z;
    if (along < 1e-6) return false;
    double t = ((b.centre.x - o.x) * b.normal.x + (b.centre.y - o.y) * b.normal.y + (b.centre.z - o.z) * b.normal.z) / along;
    V3 p = {o.x + t * d.x - b.centre.x, o.y + t * d.y - b.centre.y, o.z + t * d.z - b.centre.z};
    *u = (p.x * b.right.x + p.y * b.right.y + p.z * b.right.z) / f.width + 0.5;
    *v = 0.5 - (p.x * b.up.x + p.y * b.up.y + p.z * b.up.z) / f.height;
    return *u >= 0 && *u <= 1 && *v >= 0 && *v <= 1;
}
