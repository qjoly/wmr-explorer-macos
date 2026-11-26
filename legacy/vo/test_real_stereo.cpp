/* test_real_stereo.cpp — analyse la triangulation stéréo sur une vraie frame du casque. */
#include <opencv2/opencv.hpp>
#include <opencv2/features2d.hpp>
#include <cstdio>
#include <vector>
#include <algorithm>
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
static Mat pts2(const std::vector<Point2f> &p) {
    Mat m(2, (int)p.size(), CV_64F);
    for (size_t i = 0; i < p.size(); i++) { m.at<double>(0,(int)i)=p[i].x; m.at<double>(1,(int)i)=p[i].y; }
    return m;
}
int main(int argc, char **argv) {
    Mat cam0 = imread(argc > 1 ? argv[1] : "cam0.pgm", IMREAD_GRAYSCALE);
    Mat cam1 = imread(argc > 2 ? argv[2] : "cam1.pgm", IMREAD_GRAYSCALE);
    if (cam0.empty() || cam1.empty()) { printf("images manquantes\n"); return 1; }
    Mat K = Mat::zeros(3,3,CV_64F);
    K.at<double>(0,0)=FX; K.at<double>(1,1)=FY; K.at<double>(0,2)=CX; K.at<double>(1,2)=CY; K.at<double>(2,2)=1;
    Mat P1 = K * Mat::eye(3,4,CV_64F);
    Mat R1(3,3,CV_64F,(void*)R1d), t1(3,1,CV_64F,(void*)t1d);
    Mat Rt1; hconcat(R1,t1,Rt1);
    Mat P2 = K * Rt1;
    Mat P2inv = K * ( [&]{ Mat Rt; hconcat(R1.t(), -R1.t()*t1, Rt); return Rt; }() );

    Ptr<CLAHE> clahe = createCLAHE(2.0, Size(8,8));
    Mat g0, g1; clahe->apply(cam0, g0); clahe->apply(cam1, g1);
    Ptr<ORB> orb = ORB::create(1500);
    std::vector<KeyPoint> k0, k1; Mat d0, d1;
    orb->detectAndCompute(g0, noArray(), k0, d0);
    orb->detectAndCompute(g1, noArray(), k1, d1);
    printf("kp: %zu / %zu\n", k0.size(), k1.size());
    BFMatcher m(NORM_HAMMING);
    std::vector<std::vector<DMatch>> knn;
    m.knnMatch(d0, d1, knn, 2);
    std::vector<Point2f> a, b;
    std::vector<DMatch> all;
    for (auto &v : knn) {
        if (v.size() == 2 && v[0].distance < 0.85 * v[1].distance) {
            a.push_back(k0[v[0].queryIdx].pt);
            b.push_back(k1[v[0].trainIdx].pt);
            all.push_back(v[0]);
        }
    }
    printf("matches: %zu\n", a.size());
    if (a.size() >= 8) {
        // pose relative réelle entre les 2 vues (recoverPose sur les inliers F)
        {
            std::vector<Point2d> ad, bd;
            for (size_t i = 0; i < a.size(); i++) { ad.emplace_back(a[i].x, a[i].y); bd.emplace_back(b[i].x, b[i].y); }
            Mat mask;
            Mat E = findEssentialMat(ad, bd, K, RANSAC, 0.999, 1.0, 1000, mask);
            Mat Rr, tr;
            int inl = recoverPose(E, ad, bd, K, Rr, tr, mask);
            Mat rv; Rodrigues(Rr, rv);
            printf("recoverPose reel: inliers=%d angle=%.2f deg t=(%.3f %.3f %.3f)\n",
                   inl, norm(rv)*180/CV_PI, tr.at<double>(0), tr.at<double>(1), tr.at<double>(2));
            Mat rv1; Rodrigues(R1, rv1);
            printf("R1 config: angle=%.2f deg\n", norm(rv1)*180/CV_PI);
        }
        std::vector<Point2d> ad, bd;
        for (size_t i = 0; i < a.size(); i++) { ad.emplace_back(a[i].x, a[i].y); bd.emplace_back(b[i].x, b[i].y); }
        Mat mask;
        findFundamentalMat(ad, bd, FM_RANSAC, 3.0, 0.99, mask);
        std::vector<Point2f> fa, fb;
        int inl = 0;
        for (int i = 0; i < mask.rows; i++)
            if (mask.at<uchar>(i)) { fa.push_back(a[i]); fb.push_back(b[i]); inl++; }
        printf("inliers F: %d\n", inl);
        if (inl >= 8) {
            for (int variant = 0; variant < 4; variant++) {
            Mat P2v;
            bool sw = variant >= 2;
            if (variant % 2 == 0) P2v = sw ? P2 : P2; else P2v = sw ? P2inv : P2inv;
            if (sw) { // échange les images
                Mat pts4d0;
                triangulatePoints(P2v, P1, pts2(fb), pts2(fa), pts4d0);
                std::vector<double> zs0;
                for (int i = 0; i < pts4d0.cols; i++) { double w = pts4d0.at<double>(3,i); if (fabs(w)>1e-9) zs0.push_back(pts4d0.at<double>(2,i)/w); }
                std::sort(zs0.begin(), zs0.end());
                if (!zs0.empty()) printf("variant %d (swap): z med=%.2f p10=%.2f p90=%.2f n=%zu\n", variant, zs0[zs0.size()/2], zs0[zs0.size()/10], zs0[zs0.size()*9/10], zs0.size());
                continue;
            }
            Mat pts4d;
            triangulatePoints(P1, P2v, pts2(fa), pts2(fb), pts4d);
            std::vector<double> zs;
            for (int i = 0; i < pts4d.cols; i++) {
                double w = pts4d.at<double>(3, i);
                if (fabs(w) < 1e-9) continue;
                zs.push_back(pts4d.at<double>(2, i) / w);
            }
            std::sort(zs.begin(), zs.end());
            printf("variant %d: z: n=%zu min=%.2f p10=%.2f med=%.2f p90=%.2f max=%.2f\n", variant, zs.size(),
                   zs.front(), zs[zs.size()/10], zs[zs.size()/2], zs[zs.size()*9/10], zs.back());
            }
        }
    }
    return 0;
}
