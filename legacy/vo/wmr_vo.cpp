/* wmr_vo.cpp — VO monoculaire pour le Lenovo Explorer (caméra principale = celle
 * qui a le plus de features ORB) :
 *   appariement ORB frame-à-frame + matrice essentielle (findEssentialMat/recoverPose,
 *   amorcé K issu de la calibration usine) -> pose relative, accumulée en pose monde.
 *   La translation est à échelle près (unité arbitraire) ; la rotation est métrique.
 *   Le gyroscope sert d'amorce visuelle (non utilisé ici directement, le RANSAC suffit).
 * Repère monde = pose de la caméra principale à la première frame.
 */
#include "wmr_vo.h"

#include <opencv2/opencv.hpp>
#include <opencv2/features2d.hpp>
#include <opencv2/calib3d.hpp>

#include <cmath>
#include <cstdio>
#include <vector>
#include <mutex>
#include <algorithm>

using namespace cv;

static const int W = 640, H = 480;
static const double FX = 0.50053203105926514 * W, FY = 0.50015699863433838 * W;
static const double CX = 0.42044880986213684 * W, CY = 0.56027799844741821 * H;

static Mat mat3(const double v[9])
{
    Mat m = Mat::zeros(3, 3, CV_64F);
    for (int r = 0; r < 3; r++) for (int c = 0; c < 3; c++) m.at<double>(r, c) = v[r * 3 + c];
    return m;
}

static std::vector<Point2d> to_p2d(const std::vector<Point2f> &p)
{
    std::vector<Point2d> r;
    r.reserve(p.size());
    for (auto &q : p) r.emplace_back(q.x, q.y);
    return r;
}

struct wmr_vo {
    std::mutex mtx;
    Mat K = mat3((const double[9]){FX, 0, CX, 0, FY, CY, 0, 0, 1});
    bool primary_is_cam0 = true;
    Ptr<ORB> orb = ORB::create(1500, 1.2f, 8, 31, 0, 2, ORB::HARRIS_SCORE, 31);
    BFMatcher matcher = BFMatcher(NORM_HAMMING, false);

    Mat prev_img;                  /* image principale de la frame précédente (gris, CLAHE) */
    std::vector<Point2f> prev_pts; /* points suivis dans prev_img */
    bool has_prev = false;

    Mat R_wc = Mat::eye(3, 3, CV_64F); /* monde -> caméra */
    Mat t_wc = Mat::zeros(3, 1, CV_64F);
    uint64_t last_ts = 0;
    float gyro[3] = {0, 0, 0};
    float scale = 0.01f; /* échelle translation monoculaire : ~1 cm par unité */
    int tracked = 0, n_frames = 0;
};

wmr_vo *wmr_vo_create(void) { return new wmr_vo(); }
void wmr_vo_destroy(wmr_vo *vo) { delete vo; }

void wmr_vo_set_gyro(wmr_vo *vo, float wx, float wy, float wz)
{
    std::lock_guard<std::mutex> l(vo->mtx);
    vo->gyro[0] = wx; vo->gyro[1] = wy; vo->gyro[2] = wz;
}

static void quat_from_R(const Mat &R, float q[4])
{
    double tr = R.at<double>(0, 0) + R.at<double>(1, 1) + R.at<double>(2, 2);
    double qw, qx, qy, qz;
    if (tr > 0) {
        double s = sqrt(tr + 1.0) * 2;
        qw = 0.25 * s;
        qx = (R.at<double>(2, 1) - R.at<double>(1, 2)) / s;
        qy = (R.at<double>(0, 2) - R.at<double>(2, 0)) / s;
        qz = (R.at<double>(1, 0) - R.at<double>(0, 1)) / s;
    } else {
        int i = 0;
        if (R.at<double>(1, 1) > R.at<double>(0, 0)) i = 1;
        if (R.at<double>(2, 2) > R.at<double>(i, i)) i = 2;
        int j = (i + 1) % 3, k = (i + 2) % 3;
        double s = sqrt(1.0 + R.at<double>(i, i) - R.at<double>(j, j) - R.at<double>(k, k)) * 2;
        qw = (R.at<double>(k, j) - R.at<double>(j, k)) / s;
        double q[3];
        q[i] = 0.25 * s;
        q[j] = (R.at<double>(j, i) + R.at<double>(i, j)) / s;
        q[k] = (R.at<double>(k, i) + R.at<double>(i, k)) / s;
        qx = q[0]; qy = q[1]; qz = q[2];
    }
    double n = sqrt(qx * qx + qy * qy + qz * qz + qw * qw);
    q[0] = (float)(qx / n); q[1] = (float)(qy / n); q[2] = (float)(qz / n); q[3] = (float)(qw / n);
}

static void orb_match(const Mat &d1, const Mat &d2, const BFMatcher &m, std::vector<DMatch> &out,
                      float ratio = 0.85f)
{
    out.clear();
    if (d1.empty() || d2.empty()) return;
    std::vector<std::vector<DMatch>> knn;
    m.knnMatch(d1, d2, knn, 2);
    for (auto &v : knn) {
        if (v.size() == 2 && v[0].distance < ratio * v[1].distance) out.push_back(v[0]);
        else if (v.size() == 1 && v[0].distance < 48) out.push_back(v[0]);
    }
}

int wmr_vo_push(wmr_vo *vo, const uint8_t *cam0, const uint8_t *cam1, uint64_t ts_ns,
                float out_pos[3], float out_quat[4])
{
    try {
        std::lock_guard<std::mutex> l(vo->mtx);
        Mat C0(H, W, CV_8UC1, (void *)cam0);
        Mat C1(H, W, CV_8UC1, (void *)cam1);
        static Ptr<CLAHE> clahe = createCLAHE(2.0, Size(8, 8));
        vo->n_frames++;
        /* décimation : à 90 fps le mouvement inter-frame est trop faible pour la matrice
         * essentielle ; on ne traite qu'une frame sur 3 (~30 Hz) */
        if (vo->has_prev && vo->n_frames % 3 != 0) return -1;

        if (!vo->has_prev) {
            /* init : on évalue les 2 caméras pour choisir la principale */
            Mat g0, g1;
            clahe->apply(C0, g0);
            clahe->apply(C1, g1);
            std::vector<KeyPoint> k0, k1;
            Mat d0, d1;
            vo->orb->detectAndCompute(g0, noArray(), k0, d0);
            vo->orb->detectAndCompute(g1, noArray(), k1, d1);
            vo->primary_is_cam0 = k0.size() >= k1.size();
            if (mean(vo->primary_is_cam0 ? g0 : g1)[0] < 12.0) return -1; /* frame noire à l'init */
            vo->prev_img = (vo->primary_is_cam0 ? g0 : g1).clone();
            goodFeaturesToTrack(vo->prev_img, vo->prev_pts, 600, 0.01, 10);
            vo->has_prev = true;
            vo->last_ts = ts_ns;
            out_pos[0] = out_pos[1] = out_pos[2] = 0;
            out_quat[0] = out_quat[1] = out_quat[2] = 0; out_quat[3] = 1;
            fprintf(stderr, "[vo] init: primary=%s, %zu kp\n", vo->primary_is_cam0 ? "HT0" : "HT1",
                    vo->prev_pts.size());
            return 1;
        }

        Mat g;
        clahe->apply(vo->primary_is_cam0 ? C0 : C1, g);
        /* frame noire (exposure/reset) -> on saute sans toucher à l'état de suivi */
        if (mean(g)[0] < 12.0) return -1;
        Mat cur_img = g.clone();

        std::vector<Point2f> cur_pts;
        std::vector<uchar> status;
        std::vector<float> err;
        if (!vo->prev_pts.empty())
            calcOpticalFlowPyrLK(vo->prev_img, cur_img, vo->prev_pts, cur_pts, status, err,
                                 Size(21, 21), 3, TermCriteria(TermCriteria::COUNT + TermCriteria::EPS, 30, 0.01), 0, 0.001);
        std::vector<Point2f> pp, cur;
        for (size_t i = 0; i < cur_pts.size(); i++)
            if (i < status.size() && status[i]) { pp.push_back(vo->prev_pts[i]); cur.push_back(cur_pts[i]); }

        int ok = 0;
        if (pp.size() >= 10) {
            Mat mask;
            Mat E = findEssentialMat(to_p2d(pp), to_p2d(cur), vo->K, RANSAC, 0.999, 1.0, 1000, mask);
            if (!E.empty()) {
                Mat R_rel, t_rel;
                int inliers = recoverPose(E, to_p2d(pp), to_p2d(cur), vo->K, R_rel, t_rel, mask);
                if (inliers >= 6) {
                    /* accumule : monde->cam courant = R_rel * (monde->cam prev) */
                    vo->R_wc = R_rel * vo->R_wc;
                    vo->t_wc = R_rel * vo->t_wc + vo->scale * t_rel;
                    Mat R_w = vo->R_wc.t();
                    Mat pos = -R_w * vo->t_wc;
                    out_pos[0] = (float)pos.at<double>(0);
                    out_pos[1] = (float)pos.at<double>(1);
                    out_pos[2] = (float)pos.at<double>(2);
                    quat_from_R(R_w, out_quat);
                    ok = 1;
                    vo->tracked = inliers;
                    /* garde-fou anti-divergence */
                    double pl = sqrt((double)out_pos[0]*out_pos[0] + out_pos[1]*out_pos[1] + out_pos[2]*out_pos[2]);
                    if (pl > 30.0) {
                        fprintf(stderr, "[vo] divergence (%.1f) -> reset\n", pl);
                        vo->has_prev = false;
                        vo->prev_pts.clear();
                        vo->prev_img.release();
                        vo->R_wc = Mat::eye(3, 3, CV_64F);
                        vo->t_wc = Mat::zeros(3, 1, CV_64F);
                        out_pos[0] = out_pos[1] = out_pos[2] = 0;
                        out_quat[0] = out_quat[1] = out_quat[2] = 0; out_quat[3] = 1;
                        return 0;
                    }
                }
            }
        }

        /* met à jour le suivi ; si peu de points suivis, on re-détecte sur la frame courante */
        if (pp.size() >= 20) {
            vo->prev_pts = cur;
        } else {
            goodFeaturesToTrack(cur_img, vo->prev_pts, 600, 0.01, 10);
        }
        vo->prev_img = cur_img;
        vo->last_ts = ts_ns;
        if (vo->n_frames % 30 == 1)
            fprintf(stderr, "[vo] f%d: %zu match LK, ok=%d tracked=%d\n", vo->n_frames, pp.size(), ok, vo->tracked);
        if (!ok) {
            Mat R_w = vo->R_wc.t();
            Mat pos = -R_w * vo->t_wc;
            out_pos[0] = (float)pos.at<double>(0);
            out_pos[1] = (float)pos.at<double>(1);
            out_pos[2] = (float)pos.at<double>(2);
            quat_from_R(R_w, out_quat);
        }
        return ok;
    } catch (const cv::Exception &e) {
        fprintf(stderr, "[vo] exception: %.80s\n", e.what());
        return 0;
    } catch (...) {
        return 0;
    }
}

void wmr_vo_stats(wmr_vo *vo, int *tracked, int *map_size)
{
    std::lock_guard<std::mutex> l(vo->mtx);
    *tracked = vo->tracked;
    *map_size = 0;
}
