// eye_view.m — simulates what each eye sees through the lenses from a panel image.
//
// Inverse of the renderer: every viewing direction is mapped back to the panel
// pixel that lights it (per colour channel). A correct panel image comes out as
// an undistorted, fringe-free perspective view.
//
// Usage: eye_view config.json panel.png out.png [half_extent_tan=1.2] [size=900] [centre_x=0] [centre_y=0]
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include "wmr_calib.h"

static float sample(const uint8_t *img, int w, int h, int channel, double x, double y)
{
    x -= 0.5;
    y -= 0.5;
    int x0 = (int)floor(x), y0 = (int)floor(y);
    if (x0 < 0 || y0 < 0 || x0 + 1 >= w || y0 + 1 >= h) return 0;
    double fx = x - x0, fy = y - y0;
    const uint8_t *p = img + ((size_t)y0 * w + x0) * 4 + channel;
    return (float)((p[0] * (1 - fx) + p[4] * fx) * (1 - fy) + (p[(size_t)w * 4] * (1 - fx) + p[(size_t)w * 4 + 4] * fx) * fy);
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc < 4) {
            fprintf(stderr, "usage: eye_view config.json panel.png out.png [half_extent_tan] [size] [centre_x] [centre_y]\n");
            return 2;
        }
        double extent = argc > 4 ? atof(argv[4]) : 1.2;
        int size = argc > 5 ? atoi(argv[5]) : 900;
        double cx = argc > 6 ? atof(argv[6]) : 0, cy = argc > 7 ? atof(argv[7]) : 0;

        NSString *json = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:nil];
        wmr_calib calib;
        if (!json || wmr_calib_parse(json.UTF8String, &calib) != 0) { fprintf(stderr, "bad config\n"); return 1; }

        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(argv[2])], NULL);
        CGImageRef image = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
        if (!image) { fprintf(stderr, "cannot read %s\n", argv[2]); return 1; }
        int w = (int)CGImageGetWidth(image), h = (int)CGImageGetHeight(image);
        if (w != calib.eye[0].display_w || h != calib.eye[0].display_h)
            fprintf(stderr, "warning: image is %dx%d, panel is %dx%d\n", w, h, calib.eye[0].display_w, calib.eye[0].display_h);
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        uint8_t *panel = calloc((size_t)w * h, 4);
        CGContextRef ctx = CGBitmapContextCreate(panel, w, h, 8, (size_t)w * 4, cs, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
        CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image);
        CGContextRelease(ctx);

        int ow = size * 2 + 8;
        uint8_t *out = calloc((size_t)ow * size, 4);
        for (int e = 0; e < 2; e++) {
            const wmr_eye_calib *eye = &calib.eye[e];
            double xmin = e * w / 2.0, xmax = (e + 1) * w / 2.0;
            for (int j = 0; j < size; j++)
                for (int i = 0; i < size; i++) {
                    double tx = cx + (2 * (i + 0.5) / size - 1) * extent, ty = cy + (2 * (j + 0.5) / size - 1) * extent;
                    uint8_t *o = out + ((size_t)j * ow + e * (size + 8) + i) * 4;
                    o[3] = 255;
                    for (int ch = 0; ch < 3; ch++) {
                        double pix[2];
                        if (wmr_calib_tan_to_pixel(eye, ch, tx, ty, pix) != 0) continue;
                        if (pix[0] < xmin || pix[0] >= xmax) continue;
                        if (hypot(pix[0] - eye->visible_center[0], pix[1] - eye->visible_center[1]) > eye->visible_radius) continue;
                        o[ch] = (uint8_t)(sample(panel, w, h, ch, pix[0], pix[1]) + 0.5f);
                    }
                }
        }
        CGContextRef octx = CGBitmapContextCreate(out, ow, size, 8, (size_t)ow * 4, cs, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
        CGImageRef result = CGBitmapContextCreateImage(octx);
        CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(argv[3])], CFSTR("public.png"), 1, NULL);
        CGImageDestinationAddImage(dst, result, NULL);
        int ok = CGImageDestinationFinalize(dst);
        printf("%s: left | right eye, +-%.2f tan (%.0f deg), %d px each\n", ok ? argv[3] : "write failed", extent, 2 * atan(extent) * 180 / M_PI, size);
        return ok ? 0 : 1;
    }
}
