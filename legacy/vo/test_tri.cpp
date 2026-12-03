/* test_tri.cpp — triangulatePoints on its own, with points chosen INSIDE the field of both cameras. */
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
static Mat m3(double x,double y,double z){Mat m=Mat::zeros(3,1,CV_64F);m.at<double>(0)=x;m.at<double>(1)=y;m.at<double>(2)=z;return m;}
static Mat m4(double x,double y,double z,double w){Mat m=Mat::zeros(4,1,CV_64F);m.at<double>(0)=x;m.at<double>(1)=y;m.at<double>(2)=z;m.at<double>(3)=w;return m;}

int main() {
    Mat K = Mat::zeros(3,3,CV_64F);
    K.at<double>(0,0)=FX; K.at<double>(1,1)=FY; K.at<double>(0,2)=CX; K.at<double>(1,2)=CY; K.at<double>(2,2)=1;
    Mat P1 = K * Mat::eye(3,4,CV_64F);
    Mat R1(3,3,CV_64F,(void*)R1d), t1(3,1,CV_64F,(void*)t1d);
    Mat Rt1; hconcat(R1,t1,Rt1);
    Mat P2 = K * Rt1;

    srand(7);
    std::vector<Point2f> a, b;
    std::vector<Point3f> truth;
    for (int tries = 0; tries < 5000 && (int)a.size() < 100; tries++) {
        double x = (rand()%100)/20.0-2.5, y = (rand()%100)/40.0-1.25, z = (rand()%300)/100.0+1.0;
        Mat c0 = P1 * m4(x,y,z,1);
        Mat p1 = R1 * m3(x,y,z) + t1;
        if (p1.at<double>(2) <= 0.3) continue;
        Mat c1 = K * p1;
        double u0 = c0.at<double>(0)/c0.at<double>(2), v0 = c0.at<double>(1)/c0.at<double>(2);
        double u1 = c1.at<double>(0)/c1.at<double>(2), v1 = c1.at<double>(1)/c1.at<double>(2);
        if (u0<20||v0<20||u0>W-20||v0>H-20||u1<20||v1<20||u1>W-20||v1>H-20) continue;
        a.push_back(Point2f((float)u0,(float)v0));
        b.push_back(Point2f((float)u1,(float)v1));
        truth.push_back(Point3f((float)x,(float)y,(float)z));
    }
    printf("points in both FOVs: %zu\n", a.size());
    auto check = [&](const char *tag, Mat &p4d) {
        int ok = 0; double errsum = 0;
        for (int i = 0; i < p4d.cols; i++) {
            double w = p4d.at<double>(3,i);
            if (fabs(w) < 1e-9) continue;
            double x = p4d.at<double>(0,i)/w, y = p4d.at<double>(1,i)/w, z = p4d.at<double>(2,i)/w;
            double e = sqrt(pow(x-truth[i].x,2)+pow(y-truth[i].y,2)+pow(z-truth[i].z,2));
            errsum += e;
            if (e < 0.05) ok++;
        }
        printf("%s: %d/%zu within 5 cm, mean err=%.4f m\n", tag, ok, a.size(), a.empty()?0:errsum/a.size());
    };
    {
        Mat pts4d;
        triangulatePoints(P1, P2, a, b, pts4d);
        check("vector<Point2f>", pts4d);
    }
    {
        int N = a.size();
        Mat am(2, N, CV_32F), bm(2, N, CV_32F);
        for (int i = 0; i < N; i++) { am.at<float>(0,i)=a[i].x; am.at<float>(1,i)=a[i].y; bm.at<float>(0,i)=b[i].x; bm.at<float>(1,i)=b[i].y; }
        Mat pts4d;
        triangulatePoints(P1, P2, am, bm, pts4d);
        check("Mat 2xN CV_32F", pts4d);
    }
    {
        int N = a.size();
        Mat am(2, N, CV_64F), bm(2, N, CV_64F);
        for (int i = 0; i < N; i++) { am.at<double>(0,i)=a[i].x; am.at<double>(1,i)=a[i].y; bm.at<double>(0,i)=b[i].x; bm.at<double>(1,i)=b[i].y; }
        Mat pts4d;
        triangulatePoints(P1, P2, am, bm, pts4d);
        check("Mat 2xN CV_64F", pts4d);
    }
    {
        int N = a.size();
        Mat am(N, 1, CV_32FC2), bm(N, 1, CV_32FC2);
        for (int i = 0; i < N; i++) { am.at<Point2f>(i)=a[i]; bm.at<Point2f>(i)=b[i]; }
        Mat pts4d;
        triangulatePoints(P1, P2, am, bm, pts4d);
        check("Mat Nx1 CV_32FC2", pts4d);
    }
    return 0;
}
