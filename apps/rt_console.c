/* rt_console.c — prints the live head pose.
 * Usage: rt_console [seconds] [--cam prefix] [--config file]
 *   --cam     also dumps the tracking cameras to prefix0.pgm / prefix1.pgm
 *   --config  saves the factory calibration JSON read from the headset */
#include "wmr_rt.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void save_pgm(const char *path, const uint8_t *img)
{
    FILE *f = fopen(path, "wb");
    if (!f) return;
    fprintf(f, "P5\n640 480\n255\n");
    fwrite(img, 1, 640 * 480, f);
    fclose(f);
}

int main(int argc, char **argv)
{
    int secs = 30;
    const char *cam_prefix = NULL, *config_path = NULL;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--cam") && i + 1 < argc) cam_prefix = argv[++i];
        else if (!strcmp(argv[i], "--config") && i + 1 < argc) config_path = argv[++i];
        else secs = atoi(argv[i]);
    }
    if (wmr_rt_init_flags(cam_prefix ? WMR_RT_CAMERAS : 0) != 0) return 1;
    const wmr_calib *c = wmr_rt_calib();
    printf("runtime up, IPD %.1f mm\n", c->ipd * 1000);
    if (config_path) {
        FILE *f = fopen(config_path, "w");
        if (f) {
            fputs(wmr_rt_config_json(), f);
            fclose(f);
        }
    }

    uint64_t start = wmr_rt_now_ns();
    while (wmr_rt_now_ns() - start < (uint64_t)secs * 1000000000ULL) {
        wmr_state s;
        int ok = wmr_rt_get_state(&s);
        wmr_quat q = s.head.orientation;
        /* forward = R * (0,0,-1), right = R * (1,0,0) */
        double fx = -2 * (q.x * q.z + q.y * q.w), fy = -2 * (q.y * q.z - q.x * q.w), fz = -(1 - 2 * (q.x * q.x + q.y * q.y));
        double ry = 2 * (q.x * q.y + q.z * q.w);
        double yaw = atan2(-fx, -fz) * 180 / M_PI, pitch = asin(fmax(-1, fmin(1, fy))) * 180 / M_PI;
        double roll = asin(fmax(-1, fmin(1, ry))) * 180 / M_PI;
        printf("%s yaw %+7.2f pitch %+7.2f roll %+7.2f | w (%+.3f %+.3f %+.3f) bias (%+.4f %+.4f %+.4f) | "
               "imu %.0f Hz cam %.0f Hz rest %d worn %d tilt %.2f\n",
               ok == 0 ? "3DOF" : "----", yaw, pitch, roll, s.angular_velocity.x, s.angular_velocity.y, s.angular_velocity.z,
               s.gyro_bias.x, s.gyro_bias.y, s.gyro_bias.z, s.imu_hz, s.cam_hz, s.resting, s.worn, s.tilt_error_deg);
        fflush(stdout);
        usleep(500000);
    }

    if (cam_prefix) {
        static uint8_t cam0[640 * 480], cam1[640 * 480];
        uint64_t id = 0;
        if (wmr_rt_camera_copy(cam0, cam1, &id)) {
            char path[512];
            snprintf(path, sizeof(path), "%s0.pgm", cam_prefix);
            save_pgm(path, cam0);
            snprintf(path, sizeof(path), "%s1.pgm", cam_prefix);
            save_pgm(path, cam1);
            printf("saved camera frame %llu\n", (unsigned long long)id);
        }
    }
    wmr_rt_shutdown();
    return 0;
}
