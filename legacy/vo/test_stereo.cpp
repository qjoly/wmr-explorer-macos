/* test_stereo.cpp — checks the HT0/HT1 stereo triangulation on a dumped frame. */
#include <opencv2/opencv.hpp>
#include <opencv2/features2d.hpp>
#include <opencv2/calib3d.hpp>
#include <cstdio>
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

int main(int argc, char **argv)
{
    const char *raw_path = argc > 1 ? argv[1] : "wmr_cam_frame0.raw";
    FILE *f = fopen(raw_path, "rb");
    if (!f) { printf("no raw\n"); return 1; }
    static uint8_t raw[700000];
    size_t raw_len = fread(raw, 1, sizeof(raw), f);
    fclose(f);
    const size_t F = 2 * W * (H + 1) + 26;
    static uint8_t payload[2 * W * (H + 1)];
    size_t off = 0, got = 0;
    while (got < F - 26 && off + 0x6000 <= raw_len) {
        memcpy(payload + got, raw + off + 32, 0x6000 - 32);
        got += 0x6000 - 32;
        off += 0x6000;
    }
    const size_t block = W * (H + 1);
    Mat cam0(H, W, CV_8UC1), cam1(H, W, CV_8UC1);
    for (int y = 0; y < H; y++) {
        memcpy(cam0.ptr(y), payload + W + y * W, W);
        memcpy(cam1.ptr(y), payload + block + W + y * W, W);
    }
    printf("cam0 mean=%.1f cam1 mean=%.1f\n", mean(cam0)[0], mean(cam1)[0]);
    imwrite("t_cam0.png", cam0);
    imwrite("t_cam1.png", cam1);

    Mat K = Mat::zeros(3, 3, CV_64F);
    K.at<double>(0,0)=FX; K.at<double>(1,1)=FY; K.at<double>(0,2)=CX; K.at<double>(1,2)=CY; K.at<double>(2,2)=1;
    Mat R1(3, 3, CV_64F, (void *)R1d), t1(3, 1, CV_64F, (void *)t1d);
    Mat P1 = K * Mat::eye(3, 4, CV_64F);
    Mat Rt1; hconcat(R1, t1, Rt1);
    Mat P2 = K * Rt1;

    Ptr<CLAHE> clahe = createCLAHE(2.0, Size(8,8));
    clahe->apply(cam0, cam0); clahe->apply(cam1, cam1);
    Ptr<ORB> orb = ORB::create(2000);
    std::vector<KeyPoint> k0, k1;
    Mat d0, d1;
    orb->detectAndCompute(cam0, noArray(), k0, d0);
    orb->detectAndCompute(cam1, noArray(), k1, d1);
    printf("keypoints: cam0=%zu cam1=%zu\n", k0.size(), k1.size());
    BFMatcher m(NORM_HAMMING);
    std::vector<std::vector<DMatch>> knn;
    m.knnMatch(d0, d1, knn, 2);
    std::vector<Point2f> p0, p1;
    KeyPoint::convert(k0, p0);
    KeyPoint::convert(k1, p1);
    std::vector<Point2f> a, b;
    int kept = 0;
    for (auto &v : knn) {
        if (v.size() == 2 && v[0].distance < 0.8 * v[1].distance) {
            a.push_back(p0[v[0].queryIdx]);
            b.push_back(p1[v[0].trainIdx]);
            kept++;
        }
    }
    printf("stereo matches kept: %d\n", kept);
    if (a.size() >= 8) {
        Mat pts4d;
        triangulatePoints(P1, P2, a, b, pts4d);
        int good = 0;
        double zmin = 1e9, zmax = 0, zsum = 0;
        for (int i = 0; i < pts4d.cols; i++) {
            double w = pts4d.at<double>(3, i);
            if (fabs(w) < 1e-9) continue;
            double z = pts4d.at<double>(2, i) / w;
            if (z > 0.2 && z < 15) { good++; zsum += z; if (z < zmin) zmin = z; if (z > zmax) zmax = z; }
        }
        printf("valid triangulated points: %d / %d  z: min=%.2f max=%.2f mean=%.2f\n", good, (int)a.size(),
               good ? zmin : 0, zmax, good ? zsum / good : 0);
    if (a.size() >= 12) {
        Mat maskE;
        Mat E = findEssentialMat(a, b, K, RANSAC, 0.999, 1.0, 1000, maskE);
        Mat Rrel, trel;
        int inl = recoverPose(E, a, b, K, Rrel, trel, maskE);
        double ang = norm(Rrel - Mat::eye(3,3,CV_64F));
        Mat rv; Rodrigues(Rrel, rv);
        printf("ESSENTIAL between cams: inliers=%d angle_rot=%.2f deg t=(%.3f %.3f %.3f) |t|=%.3f\n",
               inl, rv.at<double>(0)*0+ norm(rv)*180/CV_PI, trel.at<double>(0), trel.at<double>(1), trel.at<double>(2), norm(trel));
        printf("Rrel=\n%.3f %.3f %.3f\n%.3f %.3f %.3f\n%.3f %.3f %.3f\n",
               Rrel.at<double>(0,0),Rrel.at<double>(0,1),Rrel.at<double>(0,2),
               Rrel.at<double>(1,0),Rrel.at<double>(1,1),Rrel.at<double>(1,2),
               Rrel.at<double>(2,0),Rrel.at<double>(2,1),Rrel.at<double>(2,2));
    }
        // also try with R transposed (in case the convention is the other way round)
        Mat R1t = R1.t();
        Mat t1t = -R1.t() * t1;
        Mat Rt1t; hconcat(R1t, t1t, Rt1t);
        Mat P2t = K * Rt1t;
        Mat pts4dt;
        triangulatePoints(P1, P2t, a, b, pts4dt);
        int goodt = 0;
        for (int i = 0; i < pts4dt.cols; i++) {
            double w = pts4dt.at<double>(3, i);
            if (fabs(w) < 1e-9) continue;
            double z = pts4dt.at<double>(2, i) / w;
            if (z > 0.2 && z < 15) goodt++;
        }
        printf("with R^T: valid = %d / %d\n", goodt, (int)a.size());
    }
    return 0;
}
