/* wmr_vo.h — visio odométrie stéréo pour les 2 caméras de tracking du Lenovo Explorer. */
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct wmr_vo wmr_vo;

wmr_vo *wmr_vo_create(void);
void wmr_vo_destroy(wmr_vo *vo);

/* Dernière vitesse angulaire IMU (rad/s), utilisée comme amorce pour solvePnP. */
void wmr_vo_set_gyro(wmr_vo *vo, float wx, float wy, float wz);

/*
 * Pousse une frame stéréo (2 images 640x480, niveaux de gris).
 * Retourne 1 si la pose est valide ; out_pos/out_quat = pose caméra dans le
 * repère monde (origine = pose de la 1ère frame), quat = (x,y,z,w).
 */
int wmr_vo_push(wmr_vo *vo, const uint8_t *left, const uint8_t *right, uint64_t ts_ns,
                float out_pos[3], float out_quat[4]);

/* Stats */
void wmr_vo_stats(wmr_vo *vo, int *tracked, int *map_size);

#ifdef __cplusplus
}
#endif
