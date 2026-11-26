/* test_vo_synth.cpp — valide le VO du runtime sur données synthétiques :
 * nuage de points 3D aléatoires, deux vues stéréo (géométrie usine HT0/HT1),
 * puis la caméra principale est déplacée d'une pose connue -> on vérifie la pose
 * récupérée par wmr_vo_push. */
#include "../runtime/wmr_vo.h"
#include <opencv2/opencv.hpp>
#include <cstdio>
#include <cmath>
#include <cstdlib>

using namespace cv;

static const int W = 640, H = 480;
static const double FX = 0.50053203105926514 * W, FY = 0.50015699863433838 * W;
static const double CX = 0.42044880986213684 * W, CY = 0.56027799844741821 * H;
static const double R1d[9] = {
    0.6468567848205566, 0.26662498712539673, -0.7144840359687805,
    -0.26846370100975037, 0.9565325975418091, 0.11389745026826859,
    0.7137951850891113, 0.11813770234584808, 0.6903187036514282,
};
static const double t1d[3] = {-0.1091262623667717, 0.01692994311451912, -0.04714683070778847};


static Mat m3(double x, double y, double z) {
    Mat m = Mat::zeros(3, 1, CV_64F);
    m.at<double>(0)=x; m.at<double>(1)=y; m.at<double>(2)=z; return m;
}
static Mat m4(double x, double y, double z, double w) {
    Mat m = Mat::zeros(4, 1, CV_64F);
    m.at<double>(0)=x; m.at<double>(1)=y; m.at<double>(2)=z; m.at<double>(3)=w; return m;
}
static Mat K;
static Mat P1, P2;

/* rend une image avec des "features" (petits carrés blancs) aux projections des points 3D */
static void render(const std::vector<Point3f> &pts, const Mat &P, uint8_t *img)
{
    memset(img, 8, W * H);
    Mat proj;
    std::vector<Point2f> pix;
    for (auto &p : pts) {
        Mat ph = m4(p.x, p.y, p.z, 1);
        Mat c = P * ph;
        double w = c.at<double>(2);
        if (w <= 0.1) continue;
        int x = (int)(c.at<double>(0) / w), y = (int)(c.at<double>(1) / w);
        if (x < 4 || y < 4 || x >= W - 4 || y >= H - 4) continue;
        pix.push_back(Point2f(x, y));
        for (int dy = -2; dy <= 2; dy++)
            for (int dx = -2; dx <= 2; dx++)
                img[(y + dy) * W + (x + dx)] = 220 + (rand() % 30);
    }
}

int main(void)
{
    K = Mat::zeros(3, 3, CV_64F);
    K.at<double>(0, 0) = FX; K.at<double>(1, 1) = FY; K.at<double>(0, 2) = CX;
    K.at<double>(1, 2) = CY; K.at<double>(2, 2) = 1;
    P1 = K * Mat::eye(3, 4, CV_64F);
    Mat R1(3, 3, CV_64F, (void *)R1d), t1(3, 1, CV_64F, (void *)t1d);
    Mat Rt1; hconcat(R1, t1, Rt1);
    P2 = K * Rt1;

    srand(42);
    std::vector<Point3f> world;
    for (int i = 0; i < 400; i++)
        world.push_back(Point3f((float)(rand() % 100) / 25.0f - 2.0f,   /* -2..2 m */
                                (float)(rand() % 100) / 50.0f - 1.0f,   /* -1..1 m */
                                (float)(rand() % 400) / 100.0f + 1.5f)); /* 1.5..5.5 m */

    uint8_t *imgA0 = new uint8_t[W * H], *imgA1 = new uint8_t[W * H];
    uint8_t *imgB0 = new uint8_t[W * H], *imgB1 = new uint8_t[W * H];

    /* frame A : caméra monde = identité */
    render(world, P1, imgA0);
    /* HT1 = R1,t1 dans le repère monde : points dans HT1 = R1*pw + t1 */
    {
        std::vector<Point3f> in1;
        for (auto &p : world) {
            Mat pw = m3(p.x, p.y, p.z);
            Mat p1 = R1 * pw + t1;
            in1.push_back(Point3f((float)p1.at<double>(0), (float)p1.at<double>(1), (float)p1.at<double>(2)));
        }
        render(in1, P1, imgA1); /* P1 car HT1 a sa propre K[I|0] ; on triche: on rend dans son repère avec P1 */
    }

    /* frame B : la caméra principale (HT0) a bougé : R_gt, t_gt (monde->cam B) */
    Mat R_gt; Rodrigues(m3(0.02, 0.05, -0.01), R_gt);
    Mat t_gt = m3(0.05, -0.02, 0.03);
    /* points monde vus par cam B : pB = R_gt * pw + t_gt ; on rend avec P1 (caméra) */
    {
        std::vector<Point3f> inB;
        for (auto &p : world) {
            Mat pw = m3(p.x, p.y, p.z);
            Mat pb = R_gt * pw + t_gt;
            inB.push_back(Point3f((float)pb.at<double>(0), (float)pb.at<double>(1), (float)pb.at<double>(2)));
        }
        render(inB, P1, imgB0);
    }
    /* HT1 en frame B : HT1 reste solidaire de HT0 : pose HT1 = [R1|t1] * pose HT0 */
    {
        Mat R1B = R1 * R_gt, t1B = R1 * t_gt + t1;
        std::vector<Point3f> inB1;
        for (auto &p : world) {
            Mat pw = m3(p.x, p.y, p.z);
            Mat pb = R1B * pw + t1B;
            inB1.push_back(Point3f((float)pb.at<double>(0), (float)pb.at<double>(1), (float)pb.at<double>(2)));
        }
        render(inB1, P1, imgB1);
    }

    wmr_vo *vo = wmr_vo_create();
    float pos[3], q[4];
    int ok0 = wmr_vo_push(vo, imgA0, imgA1, 1000000, pos, q);
    printf("init: ok=%d pos=(%.2f %.2f %.2f) q=(%.3f %.3f %.3f %.3f)\n", ok0, pos[0], pos[1], pos[2],
           q[0], q[1], q[2], q[3]);

    /* la pose monde de la caméra en frame B = inverse de (R_gt, t_gt) : R_w = R_gt^T, pos = -R_gt^T t_gt */
    Mat Rw_gt = R_gt.t();
    Mat pos_gt = -R_gt.t() * t_gt;
    printf("attendu: pos=(%.3f %.3f %.3f)\n", pos_gt.at<double>(0), pos_gt.at<double>(1), pos_gt.at<double>(2));

    int ok1 = wmr_vo_push(vo, imgB0, imgB1, 2000000, pos, q);
    printf("frame B: ok=%d pos=(%.3f %.3f %.3f) q=(%.3f %.3f %.3f %.3f)\n", ok1, pos[0], pos[1], pos[2],
           q[0], q[1], q[2], q[3]);

    /* quaternion attendu */
    Mat rvg; Rodrigues(Rw_gt, rvg);
    double tr = Rw_gt.at<double>(0,0)+Rw_gt.at<double>(1,1)+Rw_gt.at<double>(2,2);
    double qw = sqrt(std::max(0.0, tr + 1.0)) / 2;
    printf("angle rotation attendu: %.3f deg, mesuré: 2*acos(%.3f)=%.3f deg\n",
           norm(rvg) * 180 / CV_PI, q[3], 2 * acos(fmin(1.0, fabs(q[3]))) * 180 / CV_PI);

    wmr_vo_destroy(vo);
    return ok1 ? 0 : 1;
}
