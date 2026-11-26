// test_render.m — checks a wmr_desk snapshot against an independent forward projection.
//
// The test chart holds a pure green square at a known desktop position. Its image
// on the panel is located in the snapshot (green channel only, so one lens model),
// and compared with: desktop point -> 3D point on the curved screen -> eye ray ->
// panel pixel. The renderer does the inverse per pixel, so agreement validates
// geometry, stereo and lens model together.
//
// Snapshot conditions: --source test --res 1440x900 --pose 0,0,0 --passthrough 0, default screen.
// Usage: test_render config.json snapshot.png [width_deg=95] [distance=2]
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include "wmr_calib.h"

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc < 3) { fprintf(stderr, "usage: test_render config.json snapshot.png [width_deg] [distance]\n"); return 2; }
        double theta = (argc > 3 ? atof(argv[3]) : 95.0) * M_PI / 180.0, dist = argc > 4 ? atof(argv[4]) : 2.0;
        const double deskW = 1440, deskH = 900;
        // Centre of the green patch drawn by testsource.mm, in desktop points from the top left.
        const double markX = 240 + 100 + 30, markY = deskH - 200 + 35;

        NSString *json = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:nil];
        wmr_calib calib;
        if (!json || wmr_calib_parse(json.UTF8String, &calib) != 0) { fprintf(stderr, "bad config\n"); return 2; }
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(argv[2])], NULL);
        CGImageRef image = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
        if (!image) { fprintf(stderr, "cannot read %s\n", argv[2]); return 2; }
        int w = (int)CGImageGetWidth(image), h = (int)CGImageGetHeight(image);
        uint8_t *px = calloc((size_t)w * h, 4);
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(px, w, h, 8, (size_t)w * 4, cs, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
        CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image);

        int failures = 0;
        for (int e = 0; e < 2; e++) {
            const wmr_eye_calib *eye = &calib.eye[e];
            // Point of the curved screen showing the mark (screen frame = head frame for the test pose).
            double phi = (markX / deskW - 0.5) * theta, height = dist * theta / (deskW / deskH);
            double P[3] = {dist * sin(phi), (0.5 - markY / deskH) * height, -dist * cos(phi)};
            double d[3] = {P[0] - eye->pos_head[0], P[1] - eye->pos_head[1], P[2] - eye->pos_head[2]}, de[3];
            const double *R = eye->R_head_eye; /* eye -> head, so its transpose brings the ray into the eye frame */
            for (int i = 0; i < 3; i++) de[i] = R[i] * d[0] + R[3 + i] * d[1] + R[6 + i] * d[2];
            double expect[2];
            if (wmr_calib_tan_to_pixel(eye, 1, de[0] / de[2], de[1] / de[2], expect) != 0) { printf("eye %d: no solution\n", e); failures++; continue; }

            // Pure green only near the expected spot: colour fringes along the screen edges are green too.
            const int reach = 120;
            double sx = 0, sy = 0, n = 0;
            for (int y = MAX(0, (int)expect[1] - reach); y < MIN(h, (int)expect[1] + reach); y++)
                for (int x = MAX(e * w / 2, (int)expect[0] - reach); x < MIN((e + 1) * w / 2, (int)expect[0] + reach); x++) {
                    const uint8_t *p = px + ((size_t)y * w + x) * 4;
                    if (p[1] > 140 && p[0] < 50 && p[2] < 50) { sx += x + 0.5; sy += y + 0.5; n++; }
                }
            if (n < 50) { printf("eye %d: green mark not found (%0.f px)\n", e, n); failures++; continue; }
            double mx = sx / n, my = sy / n, err = hypot(mx - expect[0], my - expect[1]);
            printf("eye %d: mark expected at (%.1f, %.1f), found at (%.1f, %.1f), error %.2f px over %.0f px\n", e, expect[0], expect[1], mx,
                   my, err, n);
            if (err > 1.5) failures++;
        }
        printf("%s\n", failures ? "FAILED" : "all good");
        return failures ? 1 : 0;
    }
}
