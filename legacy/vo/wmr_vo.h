/* wmr_vo.h — stereo visual odometry for the 2 tracking cameras of the Lenovo Explorer. */
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct wmr_vo wmr_vo;

wmr_vo *wmr_vo_create(void);
void wmr_vo_destroy(wmr_vo *vo);

/* Latest IMU angular velocity (rad/s), used as a seed for solvePnP. */
void wmr_vo_set_gyro(wmr_vo *vo, float wx, float wy, float wz);

/*
 * Pushes a stereo frame (2 images 640x480, greyscale).
 * Returns 1 if the pose is valid; out_pos/out_quat = camera pose in the
 * world frame (origin = pose of the 1st frame), quat = (x,y,z,w).
 */
int wmr_vo_push(wmr_vo *vo, const uint8_t *left, const uint8_t *right, uint64_t ts_ns,
                float out_pos[3], float out_quat[4]);

/* Stats */
void wmr_vo_stats(wmr_vo *vo, int *tracked, int *map_size);

#ifdef __cplusplus
}
#endif
