/* test_fusion.c — synthetic IMU checks of the 3DOF fusion (sign conventions, gravity, bias, prediction). */
#include "wmr_fusion.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define G 9.81
#define DEG (M_PI / 180.0)

static int g_fail;

static void check(int ok, const char *what)
{
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) g_fail++;
}

static double noise(double sigma)
{
    double u1 = (rand() + 1.0) / (RAND_MAX + 2.0), u2 = (rand() + 1.0) / (RAND_MAX + 2.0);
    return sigma * sqrt(-2 * log(u1)) * cos(2 * M_PI * u2);
}

/* Simulated headset: true orientation, constant body rate, gyro bias. */
typedef struct {
    double q[4], bias[3];
    uint64_t t_ns;
    double gyro_noise, accel_noise;
} sim;

static void sim_step(sim *s, wmr_fusion *f, const double rate[3], double seconds)
{
    const double dt = 0.001;
    for (int i = 0; i < (int)(seconds / dt + 0.5); i++) {
        double rv[3] = {rate[0] * dt, rate[1] * dt, rate[2] * dt}, dq[4];
        wmr_quat_from_rotvec(rv, dq);
        wmr_quat_mul(s->q, dq, s->q);
        s->t_ns += 1000000;
        /* At rest the accelerometer reads the reaction to gravity: +g along world up. */
        double qc[4] = {-s->q[0], -s->q[1], -s->q[2], s->q[3]}, up[3] = {0, G, 0}, accel[3], gyro[3];
        wmr_quat_rotate(qc, up, accel);
        for (int k = 0; k < 3; k++) {
            accel[k] += noise(s->accel_noise);
            gyro[k] = rate[k] + s->bias[k] + noise(s->gyro_noise);
        }
        wmr_fusion_update(f, s->t_ns, gyro, accel);
    }
}

static void sim_init(sim *s, wmr_fusion *f, const double start_rv[3])
{
    memset(s, 0, sizeof(*s));
    wmr_quat_from_rotvec(start_rv, s->q);
    s->gyro_noise = 0.0016;
    s->accel_noise = 0.02;
    wmr_fusion_init(f);
}

static double angle_between(const double a[3], const double b[3])
{
    double d = a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
    return acos(fmax(-1, fmin(1, d)));
}

static double heading(const double q[4])
{
    double fwd[3] = {0, 0, -1}, w[3];
    wmr_quat_rotate(q, fwd, w);
    return atan2(-w[0], -w[2]);
}

int main(void)
{
    srand(7);
    const double none[3] = {0, 0, 0};
    sim s;
    wmr_fusion f;
    double v[3], w[3];

    /* Gravity alignment from a tilted start. */
    double tilted[3] = {-20 * DEG, 0, 10 * DEG};
    sim_init(&s, &f, tilted);
    sim_step(&s, &f, none, 1.0);
    double up[3] = {0, 1, 0}, qc[4] = {-f.q[0], -f.q[1], -f.q[2], f.q[3]}, qtc[4] = {-s.q[0], -s.q[1], -s.q[2], s.q[3]};
    wmr_quat_rotate(qc, up, v);
    wmr_quat_rotate(qtc, up, w);
    check(angle_between(v, w) < 0.3 * DEG, "aligns to gravity when starting tilted");
    check(fabs(heading(f.q)) < 12 * DEG, "initial alignment does not invent a heading");

    /* Turning the head left is a positive rotation about head +y. */
    sim_init(&s, &f, none);
    sim_step(&s, &f, none, 0.5);
    double yaw_left[3] = {0, 1.0, 0};
    sim_step(&s, &f, yaw_left, 1.0);
    double fwd[3] = {0, 0, -1};
    wmr_quat_rotate(f.q, fwd, v);
    check(fabs(v[0] + sin(1.0)) < 0.02 && fabs(v[2] + cos(1.0)) < 0.02 && fabs(v[1]) < 0.02, "yaw left turns forward towards -x");

    /* Prediction follows a constant rate. */
    double q_pred[4], q_true[4], rv[3] = {0, 0.03, 0}, dq[4];
    wmr_fusion_predict(&f, 0.03, q_pred);
    wmr_quat_from_rotvec(rv, dq);
    wmr_quat_mul(s.q, dq, q_true);
    check(fabs(heading(q_pred) - heading(q_true)) < 0.2 * DEG, "prediction extrapolates the rotation");

    /* Looking up is a positive rotation about head +x. */
    sim_init(&s, &f, none);
    sim_step(&s, &f, none, 0.5);
    double pitch_up[3] = {0.5, 0, 0};
    sim_step(&s, &f, pitch_up, 1.0);
    wmr_quat_rotate(f.q, fwd, v);
    check(fabs(v[1] - sin(0.5)) < 0.02 && fabs(v[2] + cos(0.5)) < 0.02, "pitch up raises the forward vector");

    /* Gyro bias is learned at rest and heading stops drifting. */
    sim_init(&s, &f, none);
    s.bias[0] = 0.008; s.bias[1] = -0.012; s.bias[2] = 0.004;
    sim_step(&s, &f, none, 6.0);
    check(f.still == 1, "detects the resting headset");
    check(fabs(f.bias[0] - 0.008) < 5e-4 && fabs(f.bias[1] + 0.012) < 5e-4 && fabs(f.bias[2] - 0.004) < 5e-4, "learns the gyro bias at rest");
    double h0 = heading(f.q);
    sim_step(&s, &f, none, 20.0);
    check(fabs(heading(f.q) - h0) < 0.3 * DEG, "heading holds once the bias is known");

    /* A worn headset must not turn slow motion into bias. */
    sim_init(&s, &f, none);
    f.bias_enabled = 0;
    double slow[3] = {0, 0.02, 0};
    sim_step(&s, &f, slow, 8.0);
    check(fabs(f.bias[1]) < 1e-9, "bias is frozen while worn");
    check(fabs(heading(f.q) - heading(s.q)) < 0.5 * DEG, "slow rotation is tracked, not absorbed");

    /* A tilt error decays without touching the heading. */
    sim_init(&s, &f, none);
    sim_step(&s, &f, none, 0.5);
    double bump[3] = {12 * DEG, 0, 0}, bq[4];
    wmr_quat_from_rotvec(bump, bq);
    wmr_quat_mul(f.q, bq, f.q);
    h0 = heading(f.q);
    sim_step(&s, &f, none, 0.3);
    check(f.tilt_error > 6 * DEG, "tilt error is measured");
    sim_step(&s, &f, none, 12.0);
    double qe[4] = {-f.q[0], -f.q[1], -f.q[2], f.q[3]}, qt[4] = {-s.q[0], -s.q[1], -s.q[2], s.q[3]};
    wmr_quat_rotate(qe, up, v);
    wmr_quat_rotate(qt, up, w);
    check(angle_between(v, w) < 0.5 * DEG, "tilt error decays");
    check(fabs(heading(f.q) - h0) < 1.0 * DEG, "tilt correction leaves the heading alone");

    /* Uncorrected gyro bias must not tilt the horizon. */
    sim_init(&s, &f, none);
    f.bias_enabled = 0;
    s.bias[0] = 0.01;
    sim_step(&s, &f, none, 20.0);
    double qe2[4] = {-f.q[0], -f.q[1], -f.q[2], f.q[3]};
    wmr_quat_rotate(qe2, up, v);
    double true_up[3] = {0, 1, 0};
    printf("     tilt held against a 0.01 rad/s bias: %.2f deg\n", angle_between(v, true_up) / DEG);
    check(angle_between(v, true_up) < 1.0 * DEG, "gravity holds the horizon against gyro bias");

    /* Fast shaking with consistent gravity does not accumulate error. */
    sim_init(&s, &f, none);
    sim_step(&s, &f, none, 0.5);
    for (int i = 0; i < 20; i++) {
        double a[3] = {1.5, 2.5, -1.0}, b[3] = {-1.5, -2.5, 1.0};
        sim_step(&s, &f, a, 0.2);
        sim_step(&s, &f, b, 0.2);
    }
    double qd[4], qtc2[4] = {-s.q[0], -s.q[1], -s.q[2], s.q[3]};
    wmr_quat_mul(qtc2, f.q, qd);
    double err = 2 * acos(fmin(1, fabs(qd[3])));
    printf("     error after shaking: %.2f deg\n", err / DEG);
    check(err < 1.5 * DEG, "integration stays accurate under fast motion");

    printf("%s\n", g_fail ? "FAILED" : "all good");
    return g_fail ? 1 : 0;
}
