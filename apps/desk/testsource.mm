// testsource.mm — synthetic desktop used to check the renderer without a live capture.
#import "desk.h"

static void drawChart(CGContextRef ctx, int w, int h)
{
    // Laid out in points of a 2x desktop, origin at the top left.
    CGFloat scale = 2.0, pw = w / scale, ph = h / scale;
    CGContextTranslateCTM(ctx, 0, h);
    CGContextScaleCTM(ctx, scale, -scale);
    NSGraphicsContext *gc = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:YES];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = gc;

    [[NSColor colorWithWhite:0.96 alpha:1] setFill];
    NSRectFill(NSMakeRect(0, 0, pw, ph));

    [[NSColor colorWithRed:0.55 green:0.70 blue:0.95 alpha:1] setFill];
    for (CGFloat x = 0; x <= pw; x += 100) NSRectFill(NSMakeRect(x - 0.5, 0, 1, ph));
    for (CGFloat y = 0; y <= ph; y += 100) NSRectFill(NSMakeRect(0, y - 0.5, pw, 1));

    [[NSColor colorWithRed:0.85 green:0.1 blue:0.1 alpha:1] setFill];
    NSFrameRectWithWidth(NSMakeRect(0, 0, pw, ph), 3);

    // menu bar look-alike
    [[NSColor colorWithWhite:0.12 alpha:1] setFill];
    NSRectFill(NSMakeRect(3, 3, pw - 6, 24));
    NSDictionary *menu = @{NSFontAttributeName : [NSFont systemFontOfSize:13 weight:NSFontWeightMedium], NSForegroundColorAttributeName : NSColor.whiteColor};
    [@"  File   Edit   View   Window   Help" drawAtPoint:NSMakePoint(12, 6) withAttributes:menu];
    [@"TOP-RIGHT  12:34" drawAtPoint:NSMakePoint(pw - 140, 6) withAttributes:menu];

    NSDictionary *big = @{NSFontAttributeName : [NSFont boldSystemFontOfSize:34], NSForegroundColorAttributeName : NSColor.blackColor};
    [@"TOP-LEFT" drawAtPoint:NSMakePoint(16, 36) withAttributes:big];
    [@"BOTTOM-LEFT" drawAtPoint:NSMakePoint(16, ph - 56) withAttributes:big];
    NSString *br = @"BOTTOM-RIGHT";
    [br drawAtPoint:NSMakePoint(pw - [br sizeWithAttributes:big].width - 16, ph - 56) withAttributes:big];

    // centre mark
    [[NSColor colorWithRed:0.1 green:0.5 blue:0.2 alpha:1] setStroke];
    NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(pw / 2 - 60, ph / 2 - 60, 120, 120)];
    ring.lineWidth = 2;
    [ring stroke];
    [[NSColor blackColor] setFill];
    NSRectFill(NSMakeRect(pw / 2 - 80, ph / 2 - 0.5, 160, 1));
    NSRectFill(NSMakeRect(pw / 2 - 0.5, ph / 2 - 80, 1, 160));

    // text ladder
    CGFloat y = 110;
    for (NSNumber *size in @[@28, @20, @16, @13, @11, @9]) {
        NSDictionary *attrs = @{NSFontAttributeName : [NSFont systemFontOfSize:size.doubleValue], NSForegroundColorAttributeName : NSColor.blackColor};
        NSString *line = [NSString stringWithFormat:@"%@ pt  The quick brown fox jumps over the lazy dog 0123456789", size];
        [line drawAtPoint:NSMakePoint(220, y) withAttributes:attrs];
        y += size.doubleValue * 1.6;
    }

    // primaries and white on black: any colour fringe shows up here
    NSArray *colors = @[NSColor.redColor, NSColor.greenColor, NSColor.blueColor, NSColor.whiteColor];
    [[NSColor blackColor] setFill];
    NSRectFill(NSMakeRect(220, ph - 220, 420, 110));
    for (NSUInteger i = 0; i < colors.count; i++) {
        [colors[i] setFill];
        NSRectFill(NSMakeRect(240 + i * 100, ph - 200, 60, 70));
    }
    [NSGraphicsContext restoreGraphicsState];
}

IOSurfaceRef DeskCreateTestSurface(int width, int height, NSString *path)
{
    NSDictionary *props = @{
        (id)kIOSurfaceWidth : @(width),
        (id)kIOSurfaceHeight : @(height),
        (id)kIOSurfaceBytesPerElement : @4,
        (id)kIOSurfacePixelFormat : @((uint32_t)'BGRA'),
    };
    IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (!surface) return NULL;
    IOSurfaceLock(surface, 0, NULL);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(IOSurfaceGetBaseAddress(surface), width, height, 8, IOSurfaceGetBytesPerRow(surface), cs,
                                             kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    NSImage *image = path ? [[NSImage alloc] initWithContentsOfFile:path] : nil;
    CGImageRef cg = image ? [image CGImageForProposedRect:NULL context:nil hints:nil] : NULL;
    if (cg) CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), cg);
    else drawChart(ctx, width, height);
    CGContextRelease(ctx);
    IOSurfaceUnlock(surface, 0, NULL);
    return surface;
}
