/* test_geom.cpp — détermine la convention géométrique stéréo HT0/HT1 :
 * vues synthétiques avec correspondances parfaites, puis recoverPose + triangulation. */
#include <opencv2/opencv.hpp>
#include <cstdio>
#include <cstdlib>
#include <cmath>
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

static Mat m3(double x, double y, double z) { Mat m = Mat::zeros(3, 1, CV_64F); m.at<double>(0)=x; m.at<double>(1)=y; m.at<double>(2)=z; return m; }
static Mat m4(double x, double y, double z, double w) { Mat m = Mat::zeros(4, 1, CV_64F); m.at<double>(0)=x; m.at<double>(1)=y; m.at<double>(2)=z; m.at<double>(3)=w; return m; }

int main() {
    Mat K = Mat::zeros(3, 3, CV_64F);
    K.at<double>(0,0)=FX; K.at<double>(1,1)=FY; K.at<double>(0,2)=CX; K.at<double>(1,2)=CY; K.at<double>(2,2)=1;
    Mat P1 = K * Mat::eye(3, 4, CV_64F);
    Mat R1(3, 3, CV_64F, (void *)R1d), t1(3, 1, CV_64F, (void *)t1d);
    Mat Rt1; hconcat(R1, t1, Rt1);
    Mat P2 = K * Rt1;

    srand(1);
    std::vector<Point2f> a, b;
    std::vector<Point3f> truth;
    for (int i = 0; i < 200; i++) {
        double x = (rand()%100)/25.0-2, y = (rand()%100)/50.0-1, z = (rand()%400)/100.0+1.5;
        truth.push_back(Point3f((float)x, (float)y, (float)z));
        Mat c0 = P1 * m4(x, y, z, 1);
        Mat p1 = R1 * m3(x, y, z) + t1;
        Mat c1 = K * p1;
        a.push_back(Point2f((float)(c0.at<double>(0)/c0.at<double>(2)), (float)(c0.at<double>(1)/c0.at<double>(2))));
        b.push_back(Point2f((float)(c1.at<double>(0)/c1.at<double>(2)), (float)(c1.at<double>(1)/c1.at<double>(2))));
    }

    // pose relative réelle entre les deux vues
    Mat mask;
    Mat E = findEssentialMat(a, b, K, RANSAC, 0.999, 0.5, 1000, mask);
    Mat Rrec, trec;
    int inl = recoverPose(E, a, b, K, Rrec, trec, mask);
    Mat rv; Rodrigues(Rrec, rv);
    Mat rv1; Rodrigues(R1, rv1);
    printf("recoverPose: inliers=%d/%zu angle=%.2f deg (R1 config: %.2f deg)\n",
           inl, a.size(), norm(rv)*180/CV_PI, norm(rv1)*180/CV_PI);
    printf("t recuperee (norme %.3f, attendu ~%.3f): (%.3f %.3f %.3f)\n",
           norm(trec), norm(t1), trec.at<double>(0), trec.at<double>(1), trec.at<double>(2));

    // triangulation avec P2 = K[R1|t1]
    Mat pts4d;
    triangulatePoints(P1, P2, a, b, pts4d);
    double err = 0; int ok = 0, finite = 0;
    for (int i = 0; i < pts4d.cols; i++) {
        double w = pts4d.at<double>(3, i);
        if (fabs(w) < 1e-9) continue;
        finite++;
        double x = pts4d.at<double>(0,i)/w, y = pts4d.at<double>(1,i)/w, z = pts4d.at<double>(2,i)/w;
        double e = sqrt(pow(x-truth[i].x,2)+pow(y-truth[i].y,2)+pow(z-truth[i].z,2));
        if (e < 0.05) ok++;
        err += e;
    }
    printf("triangulation P2=K[R1|t1]: finite=%d, %d/200 a <5cm, err moy=%.4f m\n",
           finite, ok, finite ? err/finite : 0.0);
    return 0;
}
