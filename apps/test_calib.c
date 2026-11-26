/* test_calib.c — offline checks of the calibration parser against a saved config.
 * Usage: test_calib wmr_config.json */
#include "wmr_calib.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>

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

int main(int argc, char **argv)
{
    char *json = read_file(argc > 1 ? argv[1] : "wmr_config.json");
    if (!json) { fprintf(stderr, "cannot read config\n"); return 2; }
    wmr_calib c;
    check(wmr_calib_parse(json, &c) == 0, "parse");

    /* The IMU is mounted axis-aligned: head x = -raw y, head y = -raw x, head z = -raw z (as OpenHMD hard-codes). */
    const double expect[9] = {0, -1, 0, -1, 0, 0, 0, 0, -1};
    double worst = 0;
    for (int i = 0; i < 9; i++) {
        worst = fmax(worst, fabs(c.gyro.R_head_sensor[i] - expect[i]));
        worst = fmax(worst, fabs(c.accel.R_head_sensor[i] - expect[i]));
    }
    check(worst < 0.03, "IMU axes map to head axes");

    check(fabs(c.ipd - 0.0624) < 0.001, "IPD");
    check(c.eye[0].pos_head[0] < -0.03 && c.eye[1].pos_head[0] > 0.03, "left eye is on the left");
    check(fabs(c.eye[0].pos_head[1]) < 0.003 && fabs(c.eye[0].pos_head[2]) < 0.003, "eyes sit on the head x axis");

    /* Looking straight through the lens centre points forward (-z) in the head frame. */
    for (int e = 0; e < 2; e++) {
        const double *R = c.eye[e].R_head_eye;
        check(fabs(R[2] ) < 0.01 && fabs(R[5]) < 0.01 && R[8] < -0.999, e ? "right eye looks forward" : "left eye looks forward");
        check(R[0] > 0.999 && R[4] < -0.999, e ? "right eye axes" : "left eye axes");
    }

    worst = 0;
    int unsolved = 0;
    for (int e = 0; e < 2; e++)
        for (int ch = 0; ch < 3; ch++)
            for (int y = 20; y < 1440; y += 100)
                for (int x = 20; x < 1440; x += 100) {
                    double px = x + e * 1440, t[2], back[2];
                    wmr_calib_pixel_to_tan(&c.eye[e], ch, px, y, t);
                    if (wmr_calib_tan_to_pixel(&c.eye[e], ch, t[0], t[1], back) != 0) unsolved++;
                    worst = fmax(worst, hypot(back[0] - px, back[1] - y));
                }
    check(unsolved == 0 && worst < 1e-3, "pixel -> tangent -> pixel round trip");

    for (int e = 0; e < 2; e++) {
        const wmr_eye_calib *eye = &c.eye[e];
        double l = atan(eye->tan_min[0]) * 180 / M_PI, r = atan(eye->tan_max[0]) * 180 / M_PI;
        double u = atan(-eye->tan_min[1]) * 180 / M_PI, d = atan(-eye->tan_max[1]) * 180 / M_PI;
        printf("     eye %d fov: left %.1f right %.1f up %.1f down %.1f deg, pos (%.4f %.4f %.4f)\n", e, l, r, u, d,
               eye->pos_head[0], eye->pos_head[1], eye->pos_head[2]);
        check(r - l > 85 && r - l < 115 && u - d > 85 && u - d < 115, "field of view is plausible");
        /* The lens centre maps close to the optical axis. */
        double t[2];
        wmr_calib_pixel_to_tan(eye, 1, eye->center[1][0], eye->center[1][1], t);
        check(hypot(t[0], t[1]) < 0.01, "distortion centre is on the optical axis");
    }

    check(c.cam_count == 2, "two tracking cameras");
    for (int k = 0; k < c.cam_count; k++) {
        const wmr_cam_calib *cam = &c.cam[k];
        double axis[3] = {0, 0, 1}, pix[2];
        int ok = wmr_calib_cam_project(cam, axis, pix);
        printf("     cam %d: f=(%.1f %.1f) c=(%.1f %.1f) axis->(%.1f %.1f) pos (%.3f %.3f %.3f) fwd (%.2f %.2f %.2f)\n", k,
               cam->fx, cam->fy, cam->cx, cam->cy, pix[0], pix[1], cam->pos_head[0], cam->pos_head[1], cam->pos_head[2],
               cam->R_head_cam[2], cam->R_head_cam[5], cam->R_head_cam[8]);
        check(ok == 0 && fabs(pix[0] - cam->cx) < 3 && fabs(pix[1] - cam->cy) < 3, "optical axis hits the principal point");
        check(fabs(cam->fx - cam->fy) < 2, "square pixels");
        /* Both cameras look forward and down, on their own side. */
        check(cam->R_head_cam[8] < -0.5 && cam->R_head_cam[5] < 0, "camera looks forward and down");
        check(k == 0 ? cam->pos_head[0] < -0.03 : cam->pos_head[0] > 0.03, "camera is on its side of the visor");
    }

    free(json);
    printf("%s\n", g_fail ? "FAILED" : "all good");
    return g_fail ? 1 : 0;
}
