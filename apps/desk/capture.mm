// capture.mm — ScreenCaptureKit stream of one display, delivered as IOSurfaces.
#import "desk.h"

#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <mach/mach_time.h>

@interface DeskCapture () <SCStreamOutput, SCStreamDelegate>
@end

@implementation DeskCapture {
    SCStream *_stream;
    dispatch_queue_t _queue;
    void (^_handler)(IOSurfaceRef, double);
    CGDirectDisplayID _display;
    CGWindowID _window; // non-zero: capture that window instead of a display
    BOOL _excludeSelf;
    int _fps, _retries, _generation;
    BOOL _wanted;
}

- (instancetype)init
{
    self = [super init];
    _showsCursor = YES;
    return self;
}

- (void)startDisplay:(CGDirectDisplayID)display excludeSelf:(BOOL)excludeSelf fps:(int)fps handler:(void (^)(IOSurfaceRef, double))handler
{
    _display = display;
    _window = 0;
    _excludeSelf = excludeSelf;
    [self startAt:fps handler:handler];
}

- (void)startWindow:(CGWindowID)window fps:(int)fps handler:(void (^)(IOSurfaceRef, double))handler
{
    _window = window;
    [self startAt:fps handler:handler];
}

- (void)startAt:(int)fps handler:(void (^)(IOSurfaceRef, double))handler
{
    _fps = fps;
    _handler = [handler copy];
    _wanted = YES;
    _retries = 0;
    _generation++;
    if (!_queue) _queue = dispatch_queue_create("wmr.desk.capture", DISPATCH_QUEUE_SERIAL);
    [self open];
}

- (void)open
{
    // Retries scheduled before a stop or a restart must not open a second stream.
    int generation = _generation;
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:NO
                                                completionHandler:^(SCShareableContent *content, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self->_wanted || generation != self->_generation || self->_stream) return;
            SCContentFilter *filter = nil;
            size_t w = 0, h = 0;
            if (self->_window) {
                for (SCWindow *window in content.windows) {
                    if (window.windowID != self->_window) continue;
                    filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
                    w = (size_t)(window.frame.size.width * filter.pointPixelScale);
                    h = (size_t)(window.frame.size.height * filter.pointPixelScale);
                }
            } else {
                SCDisplay *target = nil;
                for (SCDisplay *d in content.displays)
                    if (d.displayID == self->_display) target = d;
                NSMutableArray *excluded = [NSMutableArray array];
                if (self->_excludeSelf)
                    for (SCRunningApplication *app in content.applications)
                        if (app.processID == getpid()) [excluded addObject:app];
                if (target) filter = [[SCContentFilter alloc] initWithDisplay:target excludingApplications:excluded exceptingWindows:@[]];
                CGDisplayModeRef mode = CGDisplayCopyDisplayMode(self->_display);
                w = mode ? CGDisplayModeGetPixelWidth(mode) : CGDisplayPixelsWide(self->_display);
                h = mode ? CGDisplayModeGetPixelHeight(mode) : CGDisplayPixelsHigh(self->_display);
                if (mode) CGDisplayModeRelease(mode);
            }
            if (!filter || w == 0 || h == 0) {
                // A window that stays away was closed.
                if (self->_window && self->_retries >= 3) {
                    self->_wanted = NO;
                    if (self.lost) self.lost();
                    return;
                }
                // Sleeping displays are not shareable: keep trying, quietly, until they are back.
                if (self->_retries++ == 0 && !self->_window)
                    NSLog(@"capture: display %u is not shareable yet (%@), retrying", self->_display, error.localizedDescription ?: @"not listed");
                int64_t delay = (self->_retries < 30 ? 1 : 3) * NSEC_PER_SEC;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay), dispatch_get_main_queue(),
                               ^{ if (generation == self->_generation) [self open]; });
                return;
            }
            self->_retries = 0;

            SCStreamConfiguration *cfg = [SCStreamConfiguration new];
            cfg.width = w;
            cfg.height = h;
            // Just the window: its shadow would pad the picture.
            if (self->_window) cfg.ignoreShadowsSingleWindow = YES;
            cfg.minimumFrameInterval = CMTimeMake(1, self->_fps);
            cfg.pixelFormat = kCVPixelFormatType_32BGRA;
            cfg.colorSpaceName = kCGColorSpaceSRGB;
            cfg.showsCursor = self.showsCursor;
            cfg.queueDepth = 5;
            SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:self];
            self->_stream = stream;
            NSError *addError = nil;
            if (![stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:self->_queue error:&addError]) {
                NSLog(@"capture: cannot attach output: %@", addError);
                return;
            }
            [stream startCaptureWithCompletionHandler:^(NSError *startError) {
                if (!startError)
                    return NSLog(@"capture: %s %u at %zux%zu, %d fps", self->_window ? "window" : "display", self->_window ?: self->_display, w, h,
                                 self->_fps);
                NSLog(@"capture: start failed (%@), retrying", startError.localizedDescription);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                    if (self->_stream != stream) return;
                    self->_stream = nil;
                    if (generation == self->_generation) [self open];
                });
            }];
        });
    }];
}

- (void)stop
{
    _wanted = NO;
    _generation++;
    SCStream *stream = _stream;
    _stream = nil;
    if (!stream) return;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [stream stopCaptureWithCompletionHandler:^(NSError *error) { dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
}

- (BOOL)running { return _stream != nil; }

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer ofType:(SCStreamOutputType)type
{
    if (type != SCStreamOutputTypeScreen) return;
    CVImageBufferRef image = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!image) return; // idle frame: nothing changed on screen
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(image);
    if (!surface || !_handler) return;
    double displayTime = 0;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    if (attachments && CFArrayGetCount(attachments) > 0) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(attachments, 0);
        static mach_timebase_info_data_t tb;
        if (!tb.denom) mach_timebase_info(&tb);
        displayTime = [info[SCStreamFrameInfoDisplayTime] unsignedLongLongValue] * (double)tb.numer / tb.denom * 1e-9;
    }
    _handler(surface, displayTime);
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error
{
    NSLog(@"capture: stream stopped (%@)", error.localizedDescription);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_stream != stream) return;
        self->_stream = nil;
        int generation = self->_generation;
        // Display reconfigurations end the stream: reopen it on the new geometry.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(),
                       ^{ if (generation == self->_generation) [self open]; });
    });
}

@end
