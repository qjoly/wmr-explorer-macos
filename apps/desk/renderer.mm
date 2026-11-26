// renderer.mm — Metal renderer of the VR desktop, paced by the headset panel's vsync.
#import "desk.h"
#import "shaders.h"

#import <os/lock.h>
#import <pthread.h>
#import <simd/simd.h>
#include <utility>

#include "wmr_device.h"

// ---- settings shared with the main thread
static os_unfair_lock gSettingsLock = OS_UNFAIR_LOCK_INIT;
static DeskSettings gSettings;

DeskSettings DeskSettingsGet(void)
{
    os_unfair_lock_lock(&gSettingsLock);
    DeskSettings s = gSettings;
    os_unfair_lock_unlock(&gSettingsLock);
    return s;
}

void DeskSettingsUpdate(void (^block)(DeskSettings &s))
{
    os_unfair_lock_lock(&gSettingsLock);
    block(gSettings);
    os_unfair_lock_unlock(&gSettingsLock);
}

static void setRows(simd_float4 dst[3], const M3 &m)
{
    for (int i = 0; i < 3; i++) dst[i] = simd_make_float4((float)m.m[i * 3], (float)m.m[i * 3 + 1], (float)m.m[i * 3 + 2], 0);
}
static simd_float4 vec(V3 v, double w = 0) { return simd_make_float4((float)v.x, (float)v.y, (float)v.z, (float)w); }

// ---- uniforms, mirrored in shaders.h
struct EyeU { simd_float4 invAffine[3], center[3], k[3], toScreen[3], toHead[3], originScreen, originWorld, originHead, visible; };
struct CamU { simd_float4 fromHead[3], posHead, fc, kA, kB, misc; };
struct FrameU {
    EyeU eye[2];
    CamU cam[2];
    simd_float4 anchor[3], screen, screens[kMaxScreens], screenSize[kMaxScreens], pointer, pointerSize, cursor, opts, hudRect, misc, probe, scene;
    simd_float4 menu, menuScreen;
    simd_float4 floatCentre[kMaxFloats], floatRight[kMaxFloats], floatUp[kMaxFloats], floatNormal[kMaxFloats];
};

static const int kHudW = 1024, kHudH = 288;
static const double kPulseSeconds = 0.9;

@interface DeskRenderer () <CAMetalDisplayLinkDelegate>
@end

@implementation DeskRenderer {
    id<MTLDevice> _device;
    id<MTLCommandQueue> _queue;
    id<MTLRenderPipelineState> _pipeline;
    wmr_calib _calib;
    NSThread *_thread;
    CAMetalDisplayLink *_link;
    volatile BOOL _stop;
    volatile int _linkFrames;
    double _lastTarget, _period;

    os_unfair_lock _lock;
    // per surface: the screens, then the floating windows
    IOSurfaceRef _pending[kMaxSurfaces];
    id<MTLTexture> _deskTex[kMaxSurfaces];
    BOOL _deskReady[kMaxSurfaces];
    double _aspect[kMaxSurfaces];
    CGRect _screenBounds[kMaxScreens], _headsetBounds, _parkBounds, _menuFrame;
    double _menuRadius;
    int _screenCount;
    DeskFloat _floats[kMaxFloats], _frameFloats[kMaxFloats]; // guarded by _lock; the copy of the frame being drawn
    // where the windows that tag along are now (guarded by _lock), and where they were hung
    double _tagYaw[kMaxFloats], _tagPitch[kMaxFloats], _tagHungYaw[kMaxFloats], _tagHungPitch[kMaxFloats];
    BOOL _tagging[kMaxFloats];
    // the window being moved (guarded by _lock, -1: none), its copy for the frame being drawn, what the
    // mouse asked for since the last frame, and the place it keeps in the view
    int _grabbed, _frameGrabbed, _carried;
    double _nudgeYaw, _nudgePitch, _carrySide, _carryHeight;
    // recentring glides: anchor yaw, pitch and position at both ends
    float _glideFrom[5], _glideTo[5];
    double _glideStart, _lastFill;
    BOOL _anchored;

    id<MTLTexture> _camTex[2];
    uint8_t *_camBuf[2];
    uint64_t _camFrame;
    double _camFrameTime;

    id<MTLTexture> _hudTex;
    double _hudUntil;
    BOOL _hudPrivate; // the message on show is for the wearer alone

    // movie of what the headset shows: _recorder guarded by _lock, the rest belongs to the render thread
    DeskRecorder *_recorder, *_frameRecorder;
    int _recordTick;
    double _recordYaw, _recordPitch, _recordLast;

    // pointer image and backdrop, guarded by _lock; the _frame ones belong to the render thread
    id<MTLTexture> _cursorTex, _blankTex, _frameCursorTex, _sceneTex, _frameSceneTex;
    CGSize _cursorPoints;
    CGPoint _cursorHot;
    CGPoint _seenPointer; // where the pointer was at the last frame (render thread)

    NSString *_snapshotPath;

    // latency probe
    double _probeStart[65536];
    int _probeCounter, _probeLast, _probeCount, _probeIrregular;
    double _probeSum, _probeMin, _probeMax, _phaseMin, _phaseMax;

    // statistics, guarded by _lock
    double _lastPresented, _windowStart, _worst, _gpuSum, _predictSum, _latencySum, _targetErrSum;
    double _lastRender, _renderWindow, _renderWorst, _cpuWorst, _guardWorst;
    double _presentLate; // how long after the link's target frames really reach the panel (smoothed)
    int _presented, _dropped, _gpuCount, _captured, _rendered;
    DeskStats _stats;
}

- (instancetype)initWithCalib:(const wmr_calib *)calib
{
    self = [super init];
    _calib = *calib;
    _lock = OS_UNFAIR_LOCK_INIT;
    _menuFrame = CGRectNull;
    _grabbed = _frameGrabbed = _carried = -1;
    _device = MTLCreateSystemDefaultDevice();
    _queue = [_device newCommandQueue];

    _layer = [CAMetalLayer layer];
    _layer.device = _device;
    _layer.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
    _layer.framebufferOnly = YES;
    _layer.opaque = YES;
    _layer.drawableSize = CGSizeMake(calib->eye[0].display_w, calib->eye[0].display_h);
    _layer.maximumDrawableCount = 3;
    _layer.displaySyncEnabled = YES;
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    _layer.colorspace = srgb;
    CGColorSpaceRelease(srgb);

    NSError *error = nil;
    id<MTLLibrary> lib = [_device newLibraryWithSource:@(kDeskShaderSource) options:nil error:&error];
    if (!lib) {
        NSLog(@"shader compilation failed: %@", error);
        return nil;
    }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"vertMain"];
    pd.fragmentFunction = [lib newFunctionWithName:@"fragMain"];
    pd.colorAttachments[0].pixelFormat = _layer.pixelFormat;
    _pipeline = [_device newRenderPipelineStateWithDescriptor:pd error:&error];
    if (!_pipeline) {
        NSLog(@"pipeline creation failed: %@", error);
        return nil;
    }

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                  width:WMR_CAM_W height:WMR_CAM_H mipmapped:NO];
    for (int i = 0; i < 2; i++) {
        _camTex[i] = [_device newTextureWithDescriptor:td];
        _camBuf[i] = (uint8_t *)calloc(1, WMR_CAM_W * WMR_CAM_H);
    }
    td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB width:kHudW height:kHudH mipmapped:NO];
    _hudTex = [_device newTextureWithDescriptor:td];
    td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:1 height:1 mipmapped:NO];
    _blankTex = [_device newTextureWithDescriptor:td];
    const uint8_t clear[4] = {0, 0, 0, 0};
    [_blankTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:clear bytesPerRow:4];
    for (int i = 0; i < kMaxSurfaces; i++) {
        _aspect[i] = 16.0 / 10.0;
        [self allocDesk:i width:16 height:10];
    }
    return self;
}

- (void)dealloc
{
    free(_camBuf[0]);
    free(_camBuf[1]);
}

- (void)allocDesk:(int)index width:(size_t)w height:(size_t)h
{
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB
                                                                                  width:w height:h mipmapped:YES];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    _deskTex[index] = [_device newTextureWithDescriptor:td];
}

// ---- inputs from other threads

static void releaseSurface(IOSurfaceRef s)
{
    IOSurfaceDecrementUseCount(s);
    CFRelease(s);
}

- (void)submitSurface:(IOSurfaceRef)surface screen:(int)index
{
    if (index < 0 || index >= kMaxSurfaces) return;
    // The use count keeps the capture pool from recycling the surface while we read it.
    CFRetain(surface);
    IOSurfaceIncrementUseCount(surface);
    os_unfair_lock_lock(&_lock);
    IOSurfaceRef old = _pending[index];
    _pending[index] = surface;
    _captured++;
    os_unfair_lock_unlock(&_lock);
    if (old) releaseSurface(old);
}

- (void)setScreenBounds:(const CGRect *)bounds count:(int)count headset:(CGRect)headset
{
    os_unfair_lock_lock(&_lock);
    _screenCount = MIN(count, kMaxScreens);
    for (int i = 0; i < _screenCount; i++) _screenBounds[i] = bounds[i];
    _headsetBounds = headset;
    os_unfair_lock_unlock(&_lock);
}

// Reads back the frame number drawn by the shader from a capture of the headset panel:
// display time of that capture minus the frame's render start is the real pipeline latency.
- (void)probeSurface:(IOSurfaceRef)surface displayTime:(double)displayTime
{
    if (displayTime <= 0 || IOSurfaceGetWidth(surface) < 256) return;
    IOSurfaceLock(surface, kIOSurfaceLockReadOnly, NULL);
    const uint8_t *base = (const uint8_t *)IOSurfaceGetBaseAddress(surface);
    size_t stride = IOSurfaceGetBytesPerRow(surface);
    int counter = 0;
    for (int bit = 0; bit < 16; bit++)
        if (base[8 * stride + (bit * 16 + 8) * 4 + 1] > 128) counter |= 1 << bit;
    IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);

    double latency = displayTime - _probeStart[counter];
    if (latency < 0 || latency > 0.5) return;
    // Where in the refresh cycle the frame showed up: 0 is the vblank.
    double period = _period > 0 ? _period : 1.0 / 90.0, phase = displayTime - _lastTarget;
    phase -= round(phase / period) * period;
    _probeSum += latency;
    _probeMin = _probeCount ? fmin(_probeMin, latency) : latency;
    _probeMax = fmax(_probeMax, latency);
    _phaseMin = _probeCount ? fmin(_phaseMin, phase) : phase;
    _phaseMax = _probeCount ? fmax(_phaseMax, phase) : phase;
    int step = (counter - _probeLast) & 0xffff;
    if (_probeCount && step != 1) _probeIrregular++;
    _probeLast = counter;
    if (++_probeCount >= 90) {
        fprintf(stderr, "probe: latency to display min %.1f avg %.1f max %.1f ms, flip %+.1f..%+.1f ms from the vblank, "
                        "%d of 90 captures out of sequence\n",
                _probeMin * 1e3, _probeSum / _probeCount * 1e3, _probeMax * 1e3, _phaseMin * 1e3, _phaseMax * 1e3, _probeIrregular);
        _probeCount = _probeIrregular = 0;
        _probeSum = _probeMax = 0;
    }
}

- (void)showHUD:(NSString *)text seconds:(double)seconds { [self showHUD:text seconds:seconds recorded:YES]; }
- (void)showNotice:(NSString *)text seconds:(double)seconds { [self showHUD:text seconds:seconds recorded:NO]; }

- (void)showHUD:(NSString *)text seconds:(double)seconds recorded:(BOOL)recorded
{
    size_t stride = kHudW * 4;
    NSMutableData *pixels = [NSMutableData dataWithLength:stride * kHudH];
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(pixels.mutableBytes, kHudW, kHudH, 8, stride, cs,
                                             kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);

    NSUInteger lines = [text componentsSeparatedByString:@"\n"].count;
    NSMutableParagraphStyle *para = [NSMutableParagraphStyle new];
    para.alignment = NSTextAlignmentCenter;
    NSDictionary *attrs = @{
        NSFontAttributeName : [NSFont systemFontOfSize:lines > 2 ? 30 : lines > 1 ? 40 : 54 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName : NSColor.whiteColor,
        NSParagraphStyleAttributeName : para,
    };
    NSRect bounds = [text boundingRectWithSize:NSMakeSize(kHudW - 64, kHudH) options:NSStringDrawingUsesLineFragmentOrigin attributes:attrs];
    // Dark plate just around the text. Nearly opaque: blended in linear light, 80 % black over a white page is mid-grey.
    CGFloat boxW = MIN(kHudW - 8, ceil(bounds.size.width) + 72), boxH = MIN(kHudH - 8, ceil(bounds.size.height) + 40);
    CGRect box = CGRectMake((kHudW - boxW) / 2, (kHudH - boxH) / 2, boxW, boxH);
    CGContextSetRGBFillColor(ctx, 0, 0, 0, 0.96);
    CGPathRef plate = CGPathCreateWithRoundedRect(box, 28, 28, NULL);
    CGContextAddPath(ctx, plate);
    CGContextFillPath(ctx);
    CGPathRelease(plate);

    NSGraphicsContext *gc = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = gc;
    [text drawWithRect:NSMakeRect(32, (kHudH - bounds.size.height) / 2, kHudW - 64, bounds.size.height)
               options:NSStringDrawingUsesLineFragmentOrigin attributes:attrs];
    [NSGraphicsContext restoreGraphicsState];
    CGContextRelease(ctx);

    [_hudTex replaceRegion:MTLRegionMake2D(0, 0, kHudW, kHudH) mipmapLevel:0 withBytes:pixels.bytes bytesPerRow:stride];
    os_unfair_lock_lock(&_lock);
    _hudUntil = CACurrentMediaTime() + seconds;
    _hudPrivate = !recorded;
    os_unfair_lock_unlock(&_lock);
}

- (BOOL)startRecording:(NSString *)path microphone:(BOOL)microphone
{
    DeskRecorder *recorder = [[DeskRecorder alloc] initWithDevice:_device path:path width:1920 height:1080 fps:30 microphone:microphone];
    os_unfair_lock_lock(&_lock);
    if (recorder) _recorder = recorder;
    os_unfair_lock_unlock(&_lock);
    return recorder != nil;
}

- (void)stopRecording:(void (^)(NSString *))done
{
    os_unfair_lock_lock(&_lock);
    DeskRecorder *recorder = _recorder;
    _recorder = nil;
    os_unfair_lock_unlock(&_lock);
    [recorder finish:^(BOOL saved) { if (done) done(saved ? recorder.path : nil); }];
}

- (BOOL)recording
{
    os_unfair_lock_lock(&_lock);
    BOOL recording = _recorder != nil;
    os_unfair_lock_unlock(&_lock);
    return recording;
}

- (void)setCursorImage:(NSImage *)image hotSpot:(CGPoint)hotSpot scale:(double)scale
{
    id<MTLTexture> texture = nil;
    CGSize points = CGSizeMake(image.size.width * scale, image.size.height * scale);
    // Two pixels per point like the desktops; mipmaps handle smaller sizes on the panel.
    size_t w = (size_t)ceil(points.width * 2), h = (size_t)ceil(points.height * 2);
    if (image && w >= 2 && h >= 2 && w <= 1024 && h <= 1024) {
        size_t stride = w * 4;
        NSMutableData *pixels = [NSMutableData dataWithLength:stride * h];
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(pixels.mutableBytes, w, h, 8, stride, cs,
                                                 kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        CGColorSpaceRelease(cs);
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
        [image drawInRect:NSMakeRect(0, 0, w, h) fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1];
        [NSGraphicsContext restoreGraphicsState];
        CGContextRelease(ctx);

        // The shader blends in linear light: premultiplied sRGB becomes premultiplied linear.
        uint8_t *p = (uint8_t *)pixels.mutableBytes;
        for (size_t i = 0; i < w * h; i++, p += 4) {
            float a = p[3] / 255.0f;
            if (a <= 0) continue;
            for (int c = 0; c < 3; c++) {
                float v = fminf(p[c] / 255.0f / a, 1);
                v = v <= 0.04045f ? v / 12.92f : powf((v + 0.055f) / 1.055f, 2.4f);
                p[c] = (uint8_t)lrintf(v * a * 255);
            }
        }
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:w height:h mipmapped:YES];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        texture = [_device newTextureWithDescriptor:td];
        [texture replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:pixels.bytes bytesPerRow:stride];
        // Committed before the texture is published: frames that use it come later on the same queue.
        id<MTLCommandBuffer> cb = [_queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit generateMipmapsForTexture:texture];
        [blit endEncoding];
        [cb commit];
    }
    os_unfair_lock_lock(&_lock);
    // Swapped so that the previous texture is released outside the lock.
    std::swap(_cursorTex, texture);
    _cursorPoints = points;
    _cursorHot = CGPointMake(hotSpot.x * scale, hotSpot.y * scale);
    os_unfair_lock_unlock(&_lock);
}

- (void)setFloats:(const DeskFloat *)floats park:(CGRect)park
{
    os_unfair_lock_lock(&_lock);
    memcpy(_floats, floats, sizeof(_floats));
    _parkBounds = park;
    os_unfair_lock_unlock(&_lock);
}

- (void)grabFloat:(int)index
{
    os_unfair_lock_lock(&_lock);
    _grabbed = index;
    _nudgeYaw = _nudgePitch = 0;
    os_unfair_lock_unlock(&_lock);
}

- (void)nudgeGrab:(double)yaw pitch:(double)pitch
{
    os_unfair_lock_lock(&_lock);
    _nudgeYaw += yaw;
    _nudgePitch += pitch;
    os_unfair_lock_unlock(&_lock);
}

- (BOOL)dropFloat:(double *)yaw pitch:(double *)pitch
{
    os_unfair_lock_lock(&_lock);
    int index = _grabbed;
    BOOL carried = index >= 0 && index < kMaxFloats && _tagging[index];
    if (carried) {
        // Hung where it is now, in the same breath: it must not swing back for a frame.
        *yaw = _floats[index].yaw = _tagHungYaw[index] = _tagYaw[index];
        *pitch = _floats[index].pitch = _tagHungPitch[index] = _tagPitch[index];
    }
    _grabbed = -1;
    os_unfair_lock_unlock(&_lock);
    return carried;
}

- (void)setMenu:(CGRect)frame radius:(double)radius
{
    os_unfair_lock_lock(&_lock);
    _menuFrame = frame;
    _menuRadius = radius;
    os_unfair_lock_unlock(&_lock);
}

- (BOOL)floatDirection:(int)index yaw:(double *)yaw pitch:(double *)pitch
{
    os_unfair_lock_lock(&_lock);
    BOOL tagging = index >= 0 && index < kMaxFloats && _tagging[index];
    if (tagging) {
        *yaw = _tagYaw[index];
        *pitch = _tagPitch[index];
    }
    os_unfair_lock_unlock(&_lock);
    return tagging;
}

- (void)setScene:(CGImageRef)image
{
    id<MTLTexture> texture = nil;
    if (image) {
        size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image), stride = w * 4;
        NSMutableData *pixels = [NSMutableData dataWithLength:stride * h];
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(pixels.mutableBytes, w, h, 8, stride, cs, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
        CGColorSpaceRelease(cs);
        CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image);
        CGContextRelease(ctx);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB
                                                                                      width:w height:h mipmapped:YES];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        texture = [_device newTextureWithDescriptor:td];
        [texture replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:pixels.bytes bytesPerRow:stride];
        id<MTLCommandBuffer> cb = [_queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit generateMipmapsForTexture:texture];
        [blit endEncoding];
        [cb commit];
    }
    os_unfair_lock_lock(&_lock);
    std::swap(_sceneTex, texture);
    os_unfair_lock_unlock(&_lock);
}

- (DeskStats)stats
{
    os_unfair_lock_lock(&_lock);
    DeskStats s = _stats;
    os_unfair_lock_unlock(&_lock);
    return s;
}

// ---- render thread

- (void)start
{
    _stop = NO;
    _thread = [[NSThread alloc] initWithTarget:self selector:@selector(threadMain) object:nil];
    _thread.qualityOfService = NSQualityOfServiceUserInteractive;
    [_thread start];
}

- (void)stop
{
    _stop = YES;
    while (_thread && !_thread.isFinished) usleep(2000);
    _thread = nil;
    for (int i = 0; i < kMaxSurfaces; i++) {
        os_unfair_lock_lock(&_lock);
        IOSurfaceRef old = _pending[i];
        _pending[i] = NULL;
        os_unfair_lock_unlock(&_lock);
        if (old) releaseSurface(old);
    }
}

static BOOL sessionLocked(void)
{
    NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    return [session[@"CGSSessionScreenIsLocked"] boolValue];
}

// Locked session or sleeping panel: the link is slow or silent on purpose.
- (BOOL)dark
{
    CGDirectDisplayID panel = self.panel;
    return self.paused || sessionLocked() || (panel != kCGNullDirectDisplay && CGDisplayIsAsleep(panel));
}

- (void)attachLink
{
    // Invalidating a link twice crashes inside QuartzCore: drop the reference right away.
    [_link invalidate];
    _link = nil;
    _link = [[CAMetalDisplayLink alloc] initWithMetalLayer:_layer];
    _link.delegate = self;
    _link.preferredFrameLatency = 1;
    _link.preferredFrameRateRange = CAFrameRateRangeMake(60, 120, 90);
    [_link addToRunLoop:NSRunLoop.currentRunLoop forMode:NSDefaultRunLoopMode];
}

- (void)threadMain
{
    pthread_setname_np("wmr-render");
    wmr_thread_realtime(1000.0 / 90.0);
    if (!self.blockingLoop) {
        [self attachLink];
        double started = CACurrentMediaTime(), slowSince = 0, lastKick = 0, lastDark = 0;
        int kicks = 0;
        const char *reason = NULL;
        while (!_stop && !reason) {
            @autoreleasepool {
                [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
            }
            double now = CACurrentMediaTime();
            if (_linkFrames == 0 && now - started > 3.0) {
                if ([self dark]) started = now;
                else reason = "is silent";
            }
            os_unfair_lock_lock(&_lock);
            // Frames reach the panel but too few of them: the link is being starved.
            BOOL slow = _stats.fps > 1 && _stats.fps < 60 && now - _lastPresented < 0.5;
            double idle = now - _lastRender;
            os_unfair_lock_unlock(&_lock);
            slowSince = slow ? (slowSince > 0 ? slowSince : now) : 0;
            if (slow && now - slowSince > 5.0) reason = "is too slow";

            // macOS sometimes stops calling the link although the window is still shown: the view
            // freezes for good.
            if (idle < 0.5) kicks = 0;
            if (_linkFrames > 0 && idle > 1.2 && now - lastKick > 4.0 && now - lastDark > 1.0) {
                if ([self dark]) {
                    lastDark = now;
                } else {
                    lastKick = now;
                    NSLog(@"no frame for %.1f s: restarting the display link", idle);
                    void (^handler)(void) = self.stallHandler;
                    if (handler) dispatch_async(dispatch_get_main_queue(), handler);
                    if (++kicks > 2) reason = "keeps stalling";
                    else [self attachLink];
                }
            }
        }
        [_link invalidate];
        _link = nil;
        if (_stop) return;
        NSLog(@"display link %s, falling back to a blocking render loop", reason);
    }

    // Paced by drawable availability: one free drawable per vsync, presented three frames later.
    _layer.displaySyncEnabled = YES;
    while (!_stop) {
        @autoreleasepool {
            id<CAMetalDrawable> drawable = [_layer nextDrawable];
            [self render:drawable target:CACurrentMediaTime() + 3.0 / 90.0];
            if (!drawable) usleep(5000);
        }
    }
}

- (void)metalDisplayLink:(CAMetalDisplayLink *)link needsUpdate:(CAMetalDisplayLinkUpdate *)update
{
    _linkFrames++;
    if (self.simulateStall) {
        // Test hook: go silent the way macOS sometimes makes the link go, and let the watchdog recover.
        self.simulateStall = NO;
        link.paused = YES;
        return;
    }
    @autoreleasepool {
        double target = update.targetPresentationTimestamp, delta = target - _lastTarget;
        if (delta > 0.005 && delta < 0.02) _period = _period > 0 ? _period + 0.05 * (delta - _period) : delta;
        _lastTarget = target;
        [self render:update.drawable target:target];
    }
}

- (void)uploadDesktop:(IOSurfaceRef)surface screen:(int)index commandBuffer:(id<MTLCommandBuffer>)cb
{
    size_t w = IOSurfaceGetWidth(surface), h = IOSurfaceGetHeight(surface);
    if (w < 16 || h < 16) { releaseSurface(surface); return; }
    if (_deskTex[index].width != w || _deskTex[index].height != h) [self allocDesk:index width:w height:h];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB
                                                                                  width:w height:h mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> src = [_device newTextureWithDescriptor:td iosurface:surface plane:0];
    if (!src) { releaseSurface(surface); return; }
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                toTexture:_deskTex[index] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit generateMipmapsForTexture:_deskTex[index]];
    [blit endEncoding];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { releaseSurface(surface); }];
    _aspect[index] = (double)w / (double)h;
    _deskReady[index] = YES;
}

// Keeps the pointer off the headset panel and tells the shader where it is.
- (void)trackPointer:(FrameU *)u settings:(const DeskSettings &)s pose:(wmr_pose)pose now:(double)now
{
    os_unfair_lock_lock(&_lock);
    int count = _screenCount;
    CGRect bounds[kMaxSurfaces], headset = _headsetBounds, park = _parkBounds;
    BOOL live[kMaxSurfaces];
    for (int i = 0; i < kMaxSurfaces; i++) {
        // As drawn in this frame: a window that tags along is where fillUniforms just put it.
        const DeskFloat &f = _frameFloats[i < kMaxScreens ? 0 : i - kMaxScreens];
        live[i] = i < kMaxScreens ? i < count : f.on;
        bounds[i] = i < kMaxScreens ? _screenBounds[i] : CGRectMake(f.x, f.y, f.w, f.h);
    }
    id<MTLTexture> cursorTex = _cursorTex;
    CGSize cursorPoints = _cursorPoints;
    CGPoint cursorHot = _cursorHot;
    os_unfair_lock_unlock(&_lock);
    u->pointer = simd_make_float4(-1, 0, 0, -1);
    u->pointerSize = simd_make_float4(1, 1, 0, 0);
    u->cursor = simd_make_float4(1, 1, 0, 0);
    _frameCursorTex = cursorTex ?: _blankTex;
    if (count == 0) return;

    CGEventRef ev = CGEventCreate(NULL);
    CGPoint p = CGEventGetLocation(ev);
    CFRelease(ev);
    BOOL onPark = CGRectContainsPoint(park, p), moved = fabs(p.x - _seenPointer.x) + fabs(p.y - _seenPointer.y) > 0.01;
    int under = -1;
    for (int i = 0; i < kMaxSurfaces; i++)
        if (live[i] && CGRectContainsPoint(bounds[i], p)) under = i;
    // Not while a button is held: resizing a floating window takes the pointer past its edge.
    // Nor while a window is carried: the app then holds the pointer in place itself.
    BOOL dragging = CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft) || _frameGrabbed >= 0;
    // What shows under the pointer is what it is on: a floating window takes it as it comes over, and
    // hands it back to the screen behind as it leaves.
    if (moved && !dragging && (under >= 0 ? under < kMaxScreens : onPark)) {
        DeskWorkspace w = {count, {_aspect[0], _aspect[1], _aspect[2]}, s.widthDeg, s.gapDeg, s.distance, s.curved};
        M3 At = transpose(mul(rotY(s.yaw), rotX(s.pitch)));
        V3 origin = apply(At, {pose.position.x - s.anchorPos[0], pose.position.y - s.anchorPos[1], pose.position.z - s.anchorPos[2]}), at;
        CGPoint to = p;
        if (under >= 0) {
            at = DeskScreenPoint(w, under, (p.x - bounds[under].origin.x) / bounds[under].size.width,
                                 (p.y - bounds[under].origin.y) / bounds[under].size.height);
            for (int j = 0; j < kMaxFloats; j++) {
                const DeskFloat &f = _frameFloats[j];
                double fu, fv;
                if (!_deskReady[kMaxScreens + j] || !DeskFloatHit(f, origin, {at.x - origin.x, at.y - origin.y, at.z - origin.z}, &fu, &fv)) continue;
                to = CGPointMake(f.x + fu * f.w, f.y + fv * f.h);
                under = kMaxScreens + j;
                break;
            }
        } else {
            int from = -1;
            double nearest = INFINITY;
            for (int j = 0; j < kMaxFloats; j++) {
                CGRect b = bounds[kMaxScreens + j];
                double dist = hypot(p.x - fmin(fmax(p.x, CGRectGetMinX(b)), CGRectGetMaxX(b)), p.y - fmin(fmax(p.y, CGRectGetMinY(b)), CGRectGetMaxY(b)));
                if (live[kMaxScreens + j] && dist < nearest) { nearest = dist; from = j; }
            }
            DeskHit hit;
            if (from >= 0) {
                const DeskFloat &f = _frameFloats[from];
                at = DeskFloatPoint(f, (p.x - f.x) / f.w, (p.y - f.y) / f.h);
                if (DeskRayHit(w, origin, {at.x - origin.x, at.y - origin.y, at.z - origin.z}, &hit)) {
                    to = CGPointMake(bounds[hit.screen].origin.x + hit.u * bounds[hit.screen].size.width,
                                     bounds[hit.screen].origin.y + hit.v * bounds[hit.screen].size.height);
                    under = hit.screen;
                }
            }
        }
        if (under >= 0 && !CGPointEqualToPoint(to, p)) {
            p = CGPointMake(fmin(fmax(to.x, CGRectGetMinX(bounds[under]) + 1), CGRectGetMaxX(bounds[under]) - 2),
                            fmin(fmax(to.y, CGRectGetMinY(bounds[under]) + 1), CGRectGetMaxY(bounds[under]) - 2));
            CGWarpMouseCursorPosition(p);
            CGAssociateMouseAndMouseCursorPosition(true);
        }
    }
    // Nothing is shown of the headset panel, nor of the floating windows' display outside them:
    // the pointer goes back to the closest spot of the closest surface.
    if (under < 0 && !dragging && (onPark || CGRectContainsPoint(headset, p))) {
        CGPoint best = p;
        double bestDist = INFINITY;
        for (int i = 0; i < kMaxSurfaces; i++) {
            if (!live[i]) continue;
            CGPoint q = {fmin(fmax(p.x, CGRectGetMinX(bounds[i]) + 2), CGRectGetMaxX(bounds[i]) - 3),
                         fmin(fmax(p.y, CGRectGetMinY(bounds[i]) + 2), CGRectGetMaxY(bounds[i]) - 3)};
            double dist = hypot(q.x - p.x, q.y - p.y);
            if (dist < bestDist) { bestDist = dist; best = q; }
        }
        p = best;
        CGWarpMouseCursorPosition(p);
        CGAssociateMouseAndMouseCursorPosition(true);
    }
    _seenPointer = p;
    double phase = (now - s.pointerPulse) / kPulseSeconds;
    for (int i = 0; i < kMaxSurfaces; i++) {
        if (!live[i] || !CGRectContainsPoint(bounds[i], p)) continue;
        u->pointer = simd_make_float4(i, (float)((p.x - bounds[i].origin.x) / bounds[i].size.width),
                                      (float)((p.y - bounds[i].origin.y) / bounds[i].size.height), phase >= 0 && phase <= 1 ? (float)phase : -1);
        BOOL drawn = cursorTex && !self.cursorHidden;
        u->pointerSize = simd_make_float4((float)(14.0 / bounds[i].size.width), (float)(14.0 / bounds[i].size.height), drawn ? 1 : 0, 0);
        if (drawn)
            u->cursor = simd_make_float4((float)(cursorPoints.width / bounds[i].size.width), (float)(cursorPoints.height / bounds[i].size.height),
                                         (float)(cursorHot.x / cursorPoints.width), (float)(cursorHot.y / cursorPoints.height));
    }
}

- (void)fillUniforms:(FrameU *)u settings:(const DeskSettings &)s pose:(wmr_pose)pose now:(double)now
{
    M3 Rwh = fromQuat(pose.orientation);
    V3 head = {pose.position.x, pose.position.y, pose.position.z};
    M3 A = mul(rotY(s.yaw), rotX(s.pitch)), At = transpose(A);
    V3 anchor = {s.anchorPos[0], s.anchorPos[1], s.anchorPos[2]};

    for (int e = 0; e < 2; e++) {
        const wmr_eye_calib &c = _calib.eye[e];
        EyeU &eu = u->eye[e];
        M3 Rhe = fromArray(c.R_head_eye);
        V3 eyeHead = {c.pos_head[0] * s.ipdScale, c.pos_head[1], c.pos_head[2]};
        V3 off = apply(Rwh, eyeHead);
        V3 eyeWorld = {head.x + off.x, head.y + off.y, head.z + off.z};
        V3 rel = {eyeWorld.x - anchor.x, eyeWorld.y - anchor.y, eyeWorld.z - anchor.z};
        setRows(eu.invAffine, fromArray(c.inv_affine));
        for (int ch = 0; ch < 3; ch++) {
            eu.center[ch] = simd_make_float4((float)c.center[ch][0], (float)c.center[ch][1], 0, 0);
            eu.k[ch] = simd_make_float4((float)c.k[ch][0], (float)c.k[ch][1], (float)c.k[ch][2], 0);
        }
        setRows(eu.toScreen, mul(At, mul(Rwh, Rhe)));
        setRows(eu.toHead, Rhe);
        eu.originScreen = vec(apply(At, rel));
        eu.originWorld = vec(eyeWorld);
        eu.originHead = vec(eyeHead);
        eu.visible = simd_make_float4((float)c.visible_center[0], (float)c.visible_center[1], (float)c.visible_radius, 0);
    }
    for (int k = 0; k < 2; k++) {
        const wmr_cam_calib &c = _calib.cam[k];
        CamU &cu = u->cam[k];
        setRows(cu.fromHead, transpose(fromArray(c.R_head_cam)));
        cu.posHead = simd_make_float4((float)c.pos_head[0], (float)c.pos_head[1], (float)c.pos_head[2], 0);
        cu.fc = simd_make_float4((float)c.fx, (float)c.fy, (float)c.cx, (float)c.cy);
        cu.kA = simd_make_float4((float)c.k[0], (float)c.k[1], (float)c.k[2], (float)c.codx);
        cu.kB = simd_make_float4((float)c.k[3], (float)c.k[4], (float)c.k[5], (float)c.cody);
        cu.misc = simd_make_float4((float)c.p1, (float)c.p2, (float)(c.metric_radius * c.metric_radius), k < _calib.cam_count ? 1 : 0);
    }
    setRows(u->anchor, A);

    double theta = s.widthDeg * M_PI / 180.0, d = s.distance;
    double flatWidth = 2 * d * tan(fmin(theta, 2.9) / 2);
    u->screen = simd_make_float4((float)d, (float)theta, (float)flatWidth, s.curved ? 1 : 0);
    for (int i = 0; i < kMaxScreens; i++) {
        double yaw = DeskScreenYaw(i, s.widthDeg, s.gapDeg);
        // cos and sin of -yaw: rotates a workspace vector into the screen's own frame.
        u->screens[i] = simd_make_float4((float)cos(yaw), (float)-sin(yaw), (float)yaw, i < s.screenCount && _deskReady[i] ? 1 : 0);
        u->screenSize[i] = simd_make_float4((float)(d * theta / _aspect[i]), (float)(flatWidth / _aspect[i]), 0, 0);
    }
    u->opts = simd_make_float4((float)s.passthrough, s.passthroughDepth, s.lodScale, powf(s.brightness, 2.2f));
    // HUD: head-locked strip a little below the centre of the view.
    float halfW = 0.36f;
    u->hudRect = simd_make_float4(0, -0.24f, halfW, halfW * kHudH / kHudW);
    os_unfair_lock_lock(&_lock);
    double hudLeft = _hudUntil - now;
    _frameSceneTex = _sceneTex;
    // The menu belongs to the screen its centre is on.
    CGRect menu = _menuFrame, menuScreen = CGRectZero;
    int menuIndex = -1;
    for (int i = 0; i < _screenCount; i++) {
        if (!CGRectContainsPoint(_screenBounds[i], CGPointMake(CGRectGetMidX(menu), CGRectGetMidY(menu)))) continue;
        menuIndex = i;
        menuScreen = _screenBounds[i];
    }
    double menuRadius = _menuRadius;
    os_unfair_lock_unlock(&_lock);
    u->scene = simd_make_float4(_frameSceneTex ? 1 : 0, s.yaw, s.sceneGain, 0);
    u->menu = simd_make_float4(0, 0, 0, 0);
    u->menuScreen = simd_make_float4(-1, 1, 1, 0);
    if (menuIndex >= 0) {
        u->menu = simd_make_float4((float)(CGRectGetMidX(menu) - menuScreen.origin.x), (float)(CGRectGetMidY(menu) - menuScreen.origin.y),
                                   (float)(menu.size.width / 2), (float)(menu.size.height / 2));
        u->menuScreen = simd_make_float4(menuIndex, (float)menuScreen.size.width, (float)menuScreen.size.height, (float)menuRadius);
    }
    // Where the head points, in the workspace frame.
    V3 gaze = apply(At, apply(Rwh, {0, 0, -1}));
    double gazeYaw = atan2(-gaze.x, -gaze.z), gazePitch = asin(fmax(-1, fmin(1, gaze.y)));
    // A window being carried answers faster than one that tags along.
    double elapsed = fmin(fmax(now - _lastFill, 0), 0.1), glide = 1 - exp(-elapsed / 0.1), carry = 1 - exp(-elapsed / 0.04);
    _lastFill = now;
    if (_frameGrabbed < 0) _carried = -1;
    for (int j = 0; j < kMaxFloats; j++) {
        DeskFloat f = _frameFloats[j];
        BOOL carried = j == _frameGrabbed;
        if (f.on && (f.follow || carried)) {
            os_unfair_lock_lock(&_lock);
            // Hung, or hung again elsewhere: it starts from there.
            if (!_tagging[j] || f.yaw != _tagHungYaw[j] || f.pitch != _tagHungPitch[j]) {
                _tagYaw[j] = _tagHungYaw[j] = f.yaw;
                _tagPitch[j] = _tagHungPitch[j] = f.pitch;
                _tagging[j] = YES;
            }
            double side, height;
            if (carried) {
                // It keeps the place it had in the view when picked up, shifted by the mouse.
                if (_carried != j) {
                    _carried = j;
                    _carrySide = remainder(_tagYaw[j] - gazeYaw, 2 * M_PI);
                    _carryHeight = _tagPitch[j] - gazePitch;
                }
                side = _carrySide += _nudgeYaw;
                height = _carryHeight += _nudgePitch;
                _nudgeYaw = _nudgePitch = 0;
            } else {
                // Dragged along at the edge of a box around the gaze: always in sight, yet it can be looked at.
                side = fmax(-0.5, fmin(0.5, remainder(_tagYaw[j] - gazeYaw, 2 * M_PI)));
                height = fmax(-0.3, fmin(0.3, _tagPitch[j] - gazePitch));
            }
            double rate = carried ? carry : glide;
            _tagYaw[j] += remainder(gazeYaw + side - _tagYaw[j], 2 * M_PI) * rate;
            // Short of the poles, where a panel has no upright.
            _tagPitch[j] = fmax(-1.3, fmin(1.3, _tagPitch[j] + (gazePitch + height - _tagPitch[j]) * rate));
            f.yaw = _tagYaw[j];
            f.pitch = _tagPitch[j];
            os_unfair_lock_unlock(&_lock);
        } else {
            _tagging[j] = NO;
        }
        _frameFloats[j] = f;
        DeskFloatBasis b = DeskFloatFrame(f);
        double w = fmax(f.width, 1e-6), h = fmax(f.height, 1e-6);
        u->floatCentre[j] = vec(b.centre, f.on && _deskReady[kMaxScreens + j] ? (carried ? 2 : 1) : 0);
        u->floatRight[j] = vec({b.right.x / w, b.right.y / w, b.right.z / w});
        u->floatUp[j] = vec({b.up.x / h, b.up.y / h, b.up.z / h});
        u->floatNormal[j] = vec(b.normal);
    }
    u->misc = simd_make_float4((float)fmin(fmax(hudLeft / 0.3, 0), 1), (float)(_calib.eye[0].display_w / 2), s.floorY, 0);
    u->probe = simd_make_float4(0, 0, 0, 0);
}

// target: when the frame reaches the panel.
- (void)render:(id<CAMetalDrawable>)drawable target:(double)target
{
    if (self.paused || (!drawable && !_snapshotPath)) return;
    double now = CACurrentMediaTime();
    DeskSettings s = DeskSettingsGet();

    IOSurfaceRef surfaces[kMaxSurfaces];
    os_unfair_lock_lock(&_lock);
    for (int i = 0; i < kMaxSurfaces; i++) {
        surfaces[i] = _pending[i];
        _pending[i] = NULL;
    }
    memcpy(_frameFloats, _floats, sizeof(_floats));
    _frameGrabbed = _grabbed;
    if (_recorder != _frameRecorder) _recordLast = 0;
    _frameRecorder = _recorder;
    BOOL hudRecorded = !_hudPrivate;
    if (_lastRender > 0 && now - _lastRender > _renderWorst) _renderWorst = now - _lastRender;
    double late = _presentLate;
    _lastRender = now;
    _rendered++;
    if (_renderWindow == 0) _renderWindow = now;
    if (now - _renderWindow >= 1.0) {
        _stats.renderFps = _rendered / (now - _renderWindow);
        _stats.renderWorstMs = _renderWorst * 1e3;
        _stats.cpuWorstMs = _cpuWorst * 1e3;
        _stats.guardWorstMs = _guardWorst * 1e3;
        _cpuWorst = _guardWorst = 0;
        // Nothing reaches the panel while the session is locked: do not keep stale numbers.
        if (now - _lastPresented > 1.0) _stats.fps = 0;
        _rendered = 0;
        _renderWorst = 0;
        _renderWindow = now;
    }
    os_unfair_lock_unlock(&_lock);

    id<MTLCommandBuffer> cb = [_queue commandBuffer];
    for (int i = 0; i < kMaxSurfaces; i++) {
        if (surfaces[i]) [self uploadDesktop:surfaces[i] screen:i commandBuffer:cb];
        // A surface that was switched off must not come back with its old picture.
        if (i < kMaxScreens ? i >= s.screenCount : !_frameFloats[i - kMaxScreens].on) _deskReady[i] = NO;
    }

    if (s.passthrough && wmr_rt_camera_copy(_camBuf[0], _camBuf[1], &_camFrame)) {
        for (int i = 0; i < 2; i++)
            [_camTex[i] replaceRegion:MTLRegionMake2D(0, 0, WMR_CAM_W, WMR_CAM_H) mipmapLevel:0 withBytes:_camBuf[i] bytesPerRow:WMR_CAM_W];
        _camFrameTime = now;
    }
    // Stale camera images are worse than none: hide passthrough until frames flow again.
    if (now - _camFrameTime > 1.0) s.passthrough = 0;

    // Pose at the time the photons leave the panel.
    double photon = target + late + s.extraPredictMs * 1e-3;
    wmr_pose pose;
    wmr_rt_predict((uint64_t)(photon * 1e9), &pose);
    if (s.fixedPose) {
        M3 R = mul(rotY(s.fixedYaw * M_PI / 180), mul(rotX(s.fixedPitch * M_PI / 180), rotZ(s.fixedRoll * M_PI / 180)));
        double w = sqrt(fmax(0, 1 + R.m[0] + R.m[4] + R.m[8])) / 2;
        // Test poses stay well away from the 180 degree singularity of this conversion.
        pose.orientation = (wmr_quat){(float)((R.m[7] - R.m[5]) / (4 * w)), (float)((R.m[2] - R.m[6]) / (4 * w)),
                                      (float)((R.m[3] - R.m[1]) / (4 * w)), (float)w};
        pose.position = (wmr_vec3){0, 0, 0};
    }
    if (s.recenter) {
        M3 R = fromQuat(pose.orientation);
        V3 fwd = apply(R, {0, 0, -1});
        float yaw = (float)atan2(-fwd.x, -fwd.z);
        float pitch = (float)asin(fmax(-1, fmin(1, fwd.y)));
        pitch = fminf(fmaxf(pitch, -1.0f), 1.0f);
        wmr_vec3 p = pose.position;
        float target[5] = {yaw, pitch, p.x, p.y, p.z}, current[5] = {s.yaw, s.pitch, s.anchorPos[0], s.anchorPos[1], s.anchorPos[2]};
        memcpy(_glideTo, target, sizeof(target));
        // The very first time there is nowhere to glide from.
        memcpy(_glideFrom, _anchored ? current : target, sizeof(target));
        _glideStart = now;
        _anchored = YES;
        DeskSettingsUpdate(^(DeskSettings &g) { g.recenter = false; });
    }
    if (_glideStart > 0) {
        // The screens swing to their new place in a third of a second: a jump loses the eye.
        double t = fmin((now - _glideStart) / 0.35, 1), k = t * t * (3 - 2 * t);
        simd_float4 from = simd_make_float4(_glideFrom[1], _glideFrom[2], _glideFrom[3], _glideFrom[4]);
        simd_float4 to = simd_make_float4(_glideTo[1], _glideTo[2], _glideTo[3], _glideTo[4]), a = from + (to - from) * (float)k;
        float yaw = (float)(_glideFrom[0] + remainder(_glideTo[0] - _glideFrom[0], 2 * M_PI) * k);
        if (t >= 1) _glideStart = 0;
        DeskSettingsUpdate(^(DeskSettings &g) {
            g.yaw = yaw;
            g.pitch = a.x;
            g.anchorPos[0] = a.y; g.anchorPos[1] = a.z; g.anchorPos[2] = a.w;
        });
        s = DeskSettingsGet();
    }

    FrameU u;
    [self fillUniforms:&u settings:s pose:pose now:now];
    u.probe.y = _frameRecorder ? 1 : 0;
    if (self.latencyProbe) {
        _probeCounter = (_probeCounter + 1) & 0xffff;
        _probeStart[_probeCounter] = now;
        u.probe.x = _probeCounter;
        u.misc.w = 1;
    }
    double beforePointer = CACurrentMediaTime();
    [self trackPointer:&u settings:s pose:pose now:now];
    double pointerTime = CACurrentMediaTime() - beforePointer;

    // A pending snapshot gets the very same frame, drawn into a readable texture.
    os_unfair_lock_lock(&_lock);
    NSString *snapshotPath = _snapshotPath;
    _snapshotPath = nil;
    os_unfair_lock_unlock(&_lock);
    id<MTLTexture> snapshot = nil;
    if (snapshotPath) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:_layer.pixelFormat
                                                                                      width:(NSUInteger)_layer.drawableSize.width
                                                                                     height:(NSUInteger)_layer.drawableSize.height mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModeShared;
        snapshot = [_device newTextureWithDescriptor:td];
        [self encode:cb uniforms:&u target:snapshot];
    }
    if (drawable) [self encode:cb uniforms:&u target:drawable.texture];

    __weak DeskRenderer *weakSelf = self;
    double predicted = photon - now;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        [weakSelf gpuTime:done.GPUEndTime - done.GPUStartTime];
        if (snapshot) [weakSelf writeSnapshot:snapshot path:snapshotPath];
    }];
    if (drawable) {
        [drawable addPresentedHandler:^(id<MTLDrawable> d) {
            [weakSelf framePresented:d.presentedTime predicted:predicted started:now target:target];
        }];
        [cb presentDrawable:drawable];
    }
    [cb commit];
    // One frame in three goes to the movie, on a command buffer of its own: the panel does not wait for it.
    if (_frameRecorder && drawable && _recordTick++ % 3 == 0)
        [self record:_frameRecorder uniforms:&u pose:pose settings:s time:target hud:hudRecorded];

    double done = CACurrentMediaTime();
    os_unfair_lock_lock(&_lock);
    if (done - now > _cpuWorst) _cpuWorst = done - now;
    if (pointerTime > _guardWorst) _guardWorst = pointerTime;
    os_unfair_lock_unlock(&_lock);
}

// The movie's view: one flat picture from between the eyes, 90 degrees wide, horizon level, easing
// after the head as a hand-held camera never could.
- (void)record:(DeskRecorder *)recorder uniforms:(const FrameU *)u pose:(wmr_pose)pose settings:(const DeskSettings &)s
          time:(double)time hud:(BOOL)hud
{
    DeskRecorderFrame *frame = [recorder nextFrame];
    if (!frame) return;
    M3 Rwh = fromQuat(pose.orientation);
    V3 fwd = apply(Rwh, {0, 0, -1}), head = {pose.position.x, pose.position.y, pose.position.z};
    double yaw = atan2(-fwd.x, -fwd.z), pitch = asin(fmax(-1, fmin(1, fwd.y)));
    double ease = _recordLast > 0 ? 1 - exp(-fmin(fmax(time - _recordLast, 0), 0.5) / 0.12) : 1;
    _recordLast = time;
    _recordYaw += remainder(yaw - _recordYaw, 2 * M_PI) * ease;
    _recordPitch += (pitch - _recordPitch) * ease;
    // Eye frame (x right, y down, z forward) to the head frame of that camera.
    M3 camera = mul(mul(rotY(_recordYaw), rotX(_recordPitch)), {{1, 0, 0, 0, -1, 0, 0, 0, -1}});
    M3 At = transpose(mul(rotY(s.yaw), rotX(s.pitch)));

    FrameU v = *u;
    EyeU &eye = v.eye[0];
    float w = frame.texture.width, h = frame.texture.height, focal = w / 2;
    eye.invAffine[0] = simd_make_float4(1 / focal, 0, -w / 2 / focal, 0);
    eye.invAffine[1] = simd_make_float4(0, 1 / focal, -h / 2 / focal, 0);
    eye.invAffine[2] = simd_make_float4(0, 0, 1, 0);
    for (int ch = 0; ch < 3; ch++) {
        eye.center[ch] = simd_make_float4(w / 2, h / 2, 0, 0);
        eye.k[ch] = simd_make_float4(0, 0, 0, 0);
    }
    setRows(eye.toScreen, mul(At, camera));
    // The real head frame: messages and camera images belong to it.
    setRows(eye.toHead, mul(transpose(Rwh), camera));
    eye.originScreen = vec(apply(At, {head.x - s.anchorPos[0], head.y - s.anchorPos[1], head.z - s.anchorPos[2]}));
    eye.originWorld = vec(head);
    eye.originHead = vec({0, 0, 0});
    eye.visible = simd_make_float4(w / 2, h / 2, 1e9f, 0);
    // Every pixel belongs to that one eye; no latency probe, no recording mark, no lens to split the colours.
    v.misc.y = 1e9f;
    v.misc.w = 0;
    if (!hud) v.misc.x = 0;
    v.probe = simd_make_float4(0, 0, 1, 0);

    id<MTLCommandBuffer> cb = [_queue commandBuffer];
    [self encode:cb uniforms:&v target:frame.texture];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { [recorder append:frame at:time]; }];
    [cb commit];
}

- (void)encode:(id<MTLCommandBuffer>)cb uniforms:(const FrameU *)u target:(id<MTLTexture>)target
{
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:_pipeline];
    [enc setFragmentBytes:u length:sizeof(*u) atIndex:0];
    for (int i = 0; i < kMaxSurfaces; i++) [enc setFragmentTexture:_deskTex[i] atIndex:i];
    [enc setFragmentTexture:_camTex[0] atIndex:kMaxSurfaces];
    [enc setFragmentTexture:_camTex[1] atIndex:kMaxSurfaces + 1];
    [enc setFragmentTexture:_hudTex atIndex:kMaxSurfaces + 2];
    [enc setFragmentTexture:_frameCursorTex ?: _blankTex atIndex:kMaxSurfaces + 3];
    [enc setFragmentTexture:_frameSceneTex ?: _blankTex atIndex:kMaxSurfaces + 4];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
}

- (void)snapshotTo:(NSString *)path
{
    os_unfair_lock_lock(&_lock);
    _snapshotPath = [path copy];
    os_unfair_lock_unlock(&_lock);
}

- (void)writeSnapshot:(id<MTLTexture>)texture path:(NSString *)path
{
    size_t w = texture.width, h = texture.height, stride = w * 4;
    NSMutableData *pixels = [NSMutableData dataWithLength:stride * h];
    [texture getBytes:pixels.mutableBytes bytesPerRow:stride fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
    CGImageRef image = CGImageCreate(w, h, 8, 32, stride, cs, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little, provider, NULL, false,
                                     kCGRenderingIntentDefault);
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:image];
    BOOL ok = [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
    NSLog(@"snapshot %@ %@", path, ok ? @"written" : @"FAILED");
    CGImageRelease(image);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(cs);
}

- (void)gpuTime:(double)seconds
{
    os_unfair_lock_lock(&_lock);
    _gpuSum += seconds;
    _gpuCount++;
    os_unfair_lock_unlock(&_lock);
}

- (void)framePresented:(double)when predicted:(double)predicted started:(double)started target:(double)target
{
    if (when <= 0) return;
    os_unfair_lock_lock(&_lock);
    _latencySum += when - started;
    _targetErrSum += when - target;
    // Frames sometimes land a whole refresh after the target: the prediction follows what is measured.
    double late = when - target;
    if (late > -0.02 && late < 0.06) _presentLate += 0.05 * (late - _presentLate);
    if (_lastPresented > 0) {
        double gap = when - _lastPresented;
        if (gap > _worst) _worst = gap;
        if (gap > 1.5 / 90.0) _dropped += (int)(gap * 90.0 + 0.5) - 1;
    }
    _lastPresented = when;
    _presented++;
    _predictSum += predicted;
    if (_windowStart == 0) _windowStart = when;
    double span = when - _windowStart;
    if (span >= 1.0) {
        _stats.fps = _presented / span;
        _stats.worstMs = _worst * 1e3;
        _stats.dropped = _dropped;
        _stats.gpuMs = _gpuCount ? _gpuSum / _gpuCount * 1e3 : 0;
        _stats.captureFps = _captured / span;
        _stats.predictMs = _predictSum / _presented * 1e3;
        _stats.latencyMs = _latencySum / _presented * 1e3;
        _stats.targetErrorMs = _targetErrSum / _presented * 1e3;
        _presented = _dropped = _gpuCount = _captured = 0;
        _worst = _gpuSum = _predictSum = _latencySum = _targetErrSum = 0;
        _windowStart = when;
    }
    os_unfair_lock_unlock(&_lock);
}

@end
