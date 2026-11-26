/* test_compass.c — synthetic checks of the visual compass: a textured sphere far away, seen through the
 * calibrated tracking cameras, with a known heading error in the orientation handed to the compass.
 * Usage: test_compass wmr_config.json */
#include "wmr_calib.h"
#include "wmr_compass.h"
#include "wmr_fusion.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define DEG (M_PI / 180.0)
#define CAM_W 640
#define CAM_H 480
#define NOISE 1.5 /* grey levels rms */

static int g_fail;

static void check(int ok, const char *what)
{
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) g_fail++;
}

static char *read_file(const char *path)
{
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    rewind(f);
    char *buf = calloc(1, n + 1);
    if (fread(buf, 1, n, f) != (size_t)n) { free(buf); buf = NULL; }
    fclose(f);
    return buf;
}

static double lattice(int x, int y, int z, uint32_t seed)
{
    uint32_t h = seed + (uint32_t)x * 0x9E3779B1u + (uint32_t)y * 0x85EBCA77u + (uint32_t)z * 0xC2B2AE3Du;
    h ^= h >> 15;
    h *= 0x2C1B3C6Du;
    h ^= h >> 12;
    h *= 0x297A2D39u;
    h ^= h >> 15;
    return h * (2.0 / 4294967295.0) - 1;
}

/* Smooth random field in space: lattice values blended with a smoothstep. */
static double value_noise(const double p[3], uint32_t seed)
{
    int i[3];
    double f[3], v = 0;
    for (int k = 0; k < 3; k++) {
        double base = floor(p[k]);
        i[k] = (int)base;
        f[k] = p[k] - base;
        f[k] = f[k] * f[k] * (3 - 2 * f[k]);
    }
    for (int corner = 0; corner < 8; corner++) {
        int dx = corner & 1, dy = corner >> 1 & 1, dz = corner >> 2;
        double w = (dx ? f[0] : 1 - f[0]) * (dy ? f[1] : 1 - f[1]) * (dz ? f[2] : 1 - f[2]);
        v += w * lattice(i[0] + dx, i[1] + dy, i[2] + dz, seed);
    }
    return v;
}

/* Brightness of the far-away world in a direction, with detail from 20 degrees down to 1 degree. */
static double world(const double d[3])
{
    static const double size[4] = {20, 7, 2.5, 1}, weight[4] = {45, 30, 22, 14};
    double v = 110;
    for (int o = 0; o < 4; o++) {
        double s = 1 / (size[o] * DEG), p[3] = {d[0] * s, d[1] * s, d[2] * s};
        v += weight[o] * value_noise(p, 1000 + o);
    }
    return v;
}

static double noise(void)
{
    static uint32_t s = 2463534242u;
    double sum = -1;
    for (int i = 0; i < 2; i++) {
        s ^= s << 13;
        s ^= s >> 17;
        s ^= s << 5;
        sum += s / 4294967296.0;
    }
    return sum * NOISE * sqrt(6.0);
}

/* Pixel -> view-plane coordinates of its ray, by Newton on the forward model. Returns 0 inside the calibrated field. */
static int unproject(const wmr_cam_calib *cam, double px, double py, double t[2])
{
    const double h = 1e-6, limit = 0.999 * cam->metric_radius;
    t[0] = (px - cam->cx) / cam->fx;
    t[1] = (py - cam->cy) / cam->fy;
    for (int it = 0; it < 50; it++) {
        double dx = t[0] - cam->codx, dy = t[1] - cam->cody, n = hypot(dx, dy);
        if (n > limit) {
            t[0] = cam->codx + dx * limit / n;
            t[1] = cam->cody + dy * limit / n;
        }
        double r0[3] = {t[0], t[1], 1}, r1[3] = {t[0] + h, t[1], 1}, r2[3] = {t[0], t[1] + h, 1}, p0[2], p1[2], p2[2];
        if (wmr_calib_cam_project(cam, r0, p0) || wmr_calib_cam_project(cam, r1, p1) || wmr_calib_cam_project(cam, r2, p2)) return -1;
        double ex = px - p0[0], ey = py - p0[1];
        if (hypot(ex, ey) < 1e-6) return 0;
        double a = (p1[0] - p0[0]) / h, b = (p2[0] - p0[0]) / h, c = (p1[1] - p0[1]) / h, d = (p2[1] - p0[1]) / h, det = a * d - b * c;
        if (fabs(det) < 1e-9) return -1;
        t[0] += (d * ex - b * ey) / det;
        t[1] += (a * ey - c * ex) / det;
    }
    return -1;
}

/* Unit ray of every pixel, in the camera frame. */
static float *ray_table(const wmr_cam_calib *cam, int *outside)
{
    float *rays = malloc(sizeof(float) * 3 * CAM_W * CAM_H);
    for (int y = 0; y < CAM_H; y++) {
        float *row = rays + 3 * y * CAM_W;
        int first = -1, last = -1;
        for (int x = 0; x < CAM_W; x++) {
            double t[2];
            if (unproject(cam, x, y, t) != 0) continue;
            double n = sqrt(t[0] * t[0] + t[1] * t[1] + 1);
            row[3 * x] = (float)(t[0] / n);
            row[3 * x + 1] = (float)(t[1] / n);
            row[3 * x + 2] = (float)(1 / n);
            if (first < 0) first = x;
            last = x;
        }
        /* The corners lie outside the calibrated field: the row is stretched over them, leaving no edge to latch on. */
        for (int x = 0; x < CAM_W; x++) {
            if (x >= first && x <= last) continue;
            memcpy(row + 3 * x, row + 3 * (x < first ? first : last), 3 * sizeof(float));
            (*outside)++;
        }
    }
    return rays;
}

typedef struct {
    wmr_calib calib;
    wmr_compass *compass;
    float *rays[2];
    uint8_t img[CAM_W * CAM_H];
    double q_true[4], q_fused[4];
    double gain; /* exposure of the rendered frames */
    double cpu, worst;
    int calls;
} bench;

/* What camera k sees when the head has the true orientation. */
static void render(bench *b, int k)
{
    const double *R = b->calib.cam[k].R_head_cam;
    double axis[3][3];
    for (int i = 0; i < 3; i++) {
        double col[3] = {R[i], R[3 + i], R[6 + i]};
        wmr_quat_rotate(b->q_true, col, axis[i]);
    }
    for (int p = 0; p < CAM_W * CAM_H; p++) {
        const float *r = b->rays[k] + 3 * p;
        double d[3];
        for (int a = 0; a < 3; a++) d[a] = r[0] * axis[0][a] + r[1] * axis[1][a] + r[2] * axis[2][a];
        b->img[p] = (uint8_t)fmax(0, fmin(255, b->gain * world(d) + noise() + 0.5));
    }
}

static int update(bench *b, int k, double t)
{
    clock_t start = clock();
    int matched = wmr_compass_update(b->compass, k, b->img, b->q_fused, t);
    double spent = (double)(clock() - start) / CLOCKS_PER_SEC;
    b->cpu += spent;
    if (spent > b->worst) b->worst = spent;
    b->calls++;
    return matched;
}

/* Head at yaw (left positive), pitch (up positive) and roll, in degrees, while the fusion reports yaw_err degrees
 * of heading in excess and pitch_err of pitch. */
static void pose(bench *b, double yaw, double pitch, double roll, double yaw_err, double pitch_err)
{
    double ry[3] = {0, yaw * DEG, 0}, rx[3] = {pitch * DEG, 0, 0}, rz[3] = {0, 0, roll * DEG}, q[4];
    wmr_quat_from_rotvec(ry, b->q_true);
    wmr_quat_from_rotvec(rx, q);
    wmr_quat_mul(b->q_true, q, b->q_true);
    wmr_quat_from_rotvec(rz, q);
    wmr_quat_mul(b->q_true, q, b->q_true);

    double ey[3] = {0, yaw_err * DEG, 0}, ex[3] = {pitch_err * DEG, 0, 0};
    wmr_quat_from_rotvec(ey, q);
    wmr_quat_mul(q, b->q_true, b->q_fused);
    wmr_quat_from_rotvec(ex, q);
    wmr_quat_mul(b->q_fused, q, b->q_fused);
}

/* Feeds the view of both cameras; returns how many matched. */
static int look(bench *b, double yaw, double pitch, double roll, double yaw_err, double pitch_err, double t)
{
    pose(b, yaw, pitch, roll, yaw_err, pitch_err);
    int matched = 0;
    for (int k = 0; k < 2; k++) {
        render(b, k);
        matched += update(b, k, t);
    }
    return matched;
}

static double heading(const double q[4])
{
    double fwd[3] = {0, 0, -1}, w[3];
    wmr_quat_rotate(q, fwd, w);
    return atan2(-w[0], -w[2]);
}

/* Heading error left in Ry(-offset) * q_fused, degrees. */
static double left_over(const bench *b)
{
    double rv[3] = {0, -wmr_compass_offset(b->compass), 0}, fix[4], q[4];
    wmr_quat_from_rotvec(rv, fix);
    wmr_quat_mul(fix, b->q_fused, q);
    return remainder(heading(q) - heading(b->q_true), 2 * M_PI) / DEG;
}

int main(int argc, char **argv)
{
    char *json = read_file(argc > 1 ? argv[1] : "wmr_config.json");
    if (!json) { fprintf(stderr, "cannot read config\n"); return 2; }
    bench *b = calloc(1, sizeof(*b));
    if (wmr_calib_parse(json, &b->calib) != 0 || b->calib.cam_count < 2) { fprintf(stderr, "no camera calibration\n"); return 2; }
    b->compass = wmr_compass_create(&b->calib);
    if (!b->compass) { fprintf(stderr, "cannot create the compass\n"); return 2; }
    wmr_compass *c = b->compass;
    b->gain = 1;
    int outside = 0;
    for (int k = 0; k < 2; k++) b->rays[k] = ray_table(&b->calib.cam[k], &outside);
    printf("     %.1f%% of the pixels lie outside the calibrated field\n", 100.0 * outside / (2 * CAM_W * CAM_H));
    char line[160];
    double t = 0, err;

    /* Sign and size, stepping through the errors without a reset. */
    check(look(b, 0, 0, 0, 0, 0, t) == 0 && wmr_compass_offset(c) == 0 && wmr_compass_coverage(c) > 0.05, "first frames start the map");
    static const double steps[4] = {-4, -1, 0.5, 3};
    for (int i = 0; i < 4; i++) {
        int matched = look(b, 0, 0, 0, steps[i], 0, t += 1);
        err = left_over(b);
        snprintf(line, sizeof(line), "heading error of %+.1f deg measured (offset %+.3f, left %+.3f deg, quality %.2f)", steps[i],
                 wmr_compass_offset(c) / DEG, err, wmr_compass_quality(c));
        check(matched == 2 && fabs(err) < 0.1, line);
    }

    /* Tilted head, partial overlap. */
    wmr_compass_reset(c);
    check(wmr_compass_offset(c) == 0 && wmr_compass_coverage(c) == 0, "reset forgets the map and the offset");
    look(b, 0, 0, 0, 0, 0, t += 1);
    int matched = look(b, 20, 10, 8, 2.5, 0, t += 1);
    err = left_over(b);
    snprintf(line, sizeof(line), "tilted head with partial overlap (left %+.3f deg, quality %.2f)", err, wmr_compass_quality(c));
    check(matched == 2 && fabs(err) < 0.15, line);

    /* A darker exposure of the same view. */
    b->gain = 0.6;
    matched = look(b, 12, 4, -5, -1.5, 0, t += 1);
    b->gain = 1;
    err = left_over(b);
    snprintf(line, sizeof(line), "exposure cut to 60%% (left %+.3f deg, quality %.2f)", err, wmr_compass_quality(c));
    check(matched == 2 && fabs(err) < 0.15, line);

    /* A uniform image, over the map and away from it. */
    double coverage = wmr_compass_coverage(c), offset = wmr_compass_offset(c);
    memset(b->img, 128, sizeof(b->img));
    matched = 0;
    for (int i = 0; i < 2; i++) {
        pose(b, 150 * i, 0, 0, 1, 0);
        t += 1;
        for (int k = 0; k < 2; k++) matched += update(b, k, t);
    }
    check(matched == 0 && wmr_compass_quality(c) == 0, "a uniform image does not match");
    check(wmr_compass_coverage(c) == coverage && wmr_compass_offset(c) == offset, "a uniform image leaves the map and the offset alone");

    /* Looking around while the heading drifts by 8 degrees. */
    wmr_compass_reset(c);
    double worst = 0;
    matched = 0;
    for (int i = 0; i <= 48; i++) {
        matched += look(b, i <= 24 ? -60 + 5 * i : 180 - 5 * i, 0, 0, 8.0 * i / 48, 0, t += 0.5);
        worst = fmax(worst, fabs(left_over(b)));
    }
    err = left_over(b);
    printf("     sweep of +-60 deg: %d of 98 frames matched, worst error %.3f deg, coverage %.2f\n", matched, worst, wmr_compass_coverage(c));
    snprintf(line, sizeof(line), "the offset follows a drift of 8 deg along the sweep (left %+.3f deg)", err);
    check(matched == 96 && fabs(err) < 0.4, line);

    /* Gravity off by 0.7 degree in pitch. */
    wmr_compass_reset(c);
    look(b, 0, 0, 0, 0, 0, t += 1);
    matched = look(b, 0, 0, 0, 2, 0.7, t += 1);
    err = left_over(b);
    snprintf(line, sizeof(line), "pitch error of 0.7 deg on top of 2 deg of heading (left %+.3f deg, quality %.2f)", err, wmr_compass_quality(c));
    check(matched == 2 && fabs(err) < 0.2, line);

    /* The search only reaches 15 degrees once enough time has passed without a match. */
    wmr_compass_reset(c);
    look(b, 0, 0, 0, 0, 0, t += 1);
    look(b, 0, 0, 0, 0, 0, t += 1);
    double before = wmr_compass_offset(c);
    check(look(b, 0, 0, 0, 15, 0, t += 1) == 0 && wmr_compass_offset(c) == before, "a jump of 15 deg is out of reach right after a match");
    matched = look(b, 0, 0, 0, 15, 0, t += 300);
    err = left_over(b);
    snprintf(line, sizeof(line), "15 deg recovered after 300 s (left %+.3f deg, quality %.2f)", err, wmr_compass_quality(c));
    check(matched == 2 && fabs(err) < 0.2, line);

    wmr_compass_destroy(c);
    free(json);
    printf("     wmr_compass_update: %d calls, %.2f ms on average, %.2f ms at worst\n", b->calls, 1e3 * b->cpu / b->calls, 1e3 * b->worst);
    printf("%s\n", g_fail ? "FAILED" : "all good");
    return g_fail ? 1 : 0;
}
