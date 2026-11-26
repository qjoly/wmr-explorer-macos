// vdisplay.mm — virtual desktop displays and their arrangement around the headset panel.
#import "desk.h"

// Private CoreGraphics classes behind every virtual-display tool on macOS.
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(CGFloat)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property(retain, nonatomic) NSArray *modes;
@property(nonatomic) unsigned int hiDPI;
@end

@class CGVirtualDisplay;
@interface CGVirtualDisplayDescriptor : NSObject
@property(retain, nonatomic) dispatch_queue_t queue;
@property(retain, nonatomic) NSString *name;
@property(nonatomic) NSUInteger maxPixelsWide;
@property(nonatomic) NSUInteger maxPixelsHigh;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int serialNum;
@property(nonatomic) unsigned int productID;
@property(nonatomic) unsigned int vendorID;
@property(copy, nonatomic) void (^terminationHandler)(id, CGVirtualDisplay *);
@end

@interface CGVirtualDisplay : NSObject
@property(readonly, nonatomic) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

static const unsigned kVirtualVendor = 0x574d, kVirtualProduct = 0x4445;

// Desktop sizes offered by every virtual display, smallest (biggest text) first.
const int kDeskSizes[][2] = {{1152, 720}, {1280, 800}, {1440, 900}, {1680, 1050}, {1920, 1200}};
const int kDeskSizeCount = sizeof(kDeskSizes) / sizeof(kDeskSizes[0]);

static void spin(double seconds)
{
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

@implementation DeskVirtualDisplay {
    CGVirtualDisplay *_display;
    int _width, _height, _scale;
}

- (instancetype)initWithWidth:(int)width height:(int)height hiDPI:(BOOL)hiDPI refresh:(double)hz serial:(unsigned)serial
{
    self = [super init];
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    if (!descriptorClass) {
        NSLog(@"virtual displays are not available on this macOS");
        return nil;
    }
    _width = width;
    _height = height;
    _scale = hiDPI ? 2 : 1;

    // The requested size comes first: macOS starts a new display on its first mode.
    NSMutableArray *modes = [NSMutableArray array];
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    [modes addObject:[[modeClass alloc] initWithWidth:width height:height refreshRate:hz]];
    int maxW = width, maxH = height;
    for (int i = 0; i < kDeskSizeCount; i++) {
        if (kDeskSizes[i][0] == width && kDeskSizes[i][1] == height) continue;
        [modes addObject:[[modeClass alloc] initWithWidth:kDeskSizes[i][0] height:kDeskSizes[i][1] refreshRate:hz]];
        maxW = MAX(maxW, kDeskSizes[i][0]);
        maxH = MAX(maxH, kDeskSizes[i][1]);
    }

    CGVirtualDisplayDescriptor *descriptor = [descriptorClass new];
    descriptor.queue = dispatch_get_main_queue();
    descriptor.name = serial == 1 ? @"WMR Desk" : serial < 9 ? [NSString stringWithFormat:@"WMR Desk %u", serial] : @"WMR Floating";
    descriptor.maxPixelsWide = maxW * _scale;
    descriptor.maxPixelsHigh = maxH * _scale;
    descriptor.sizeInMillimeters = CGSizeMake(width * 25.4 / 110.0, height * 25.4 / 110.0);
    descriptor.vendorID = kVirtualVendor;
    descriptor.productID = kVirtualProduct;
    descriptor.serialNum = serial;
    _display = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
    if (!_display) return nil;

    CGVirtualDisplaySettings *settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
    settings.hiDPI = hiDPI ? 1 : 0;
    settings.modes = modes;
    if (![_display applySettings:settings]) {
        NSLog(@"virtual display rejected its settings");
        return nil;
    }
    for (int i = 0; i < 40 && !CGDisplayIsOnline(_display.displayID); i++) spin(0.05);
    return self;
}

- (CGDirectDisplayID)displayID { return _display.displayID; }

- (void)setWidth:(int)width height:(int)height
{
    _width = width;
    _height = height;
}

- (CGDisplayModeRef)copyWantedMode
{
    NSDictionary *options = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes : @YES};
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(_display.displayID, (__bridge CFDictionaryRef)options);
    if (!modes) return NULL;
    CGDisplayModeRef found = NULL;
    for (CFIndex i = 0; i < CFArrayGetCount(modes); i++) {
        CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
        if ((int)CGDisplayModeGetWidth(m) == _width && (int)CGDisplayModeGetHeight(m) == _height &&
            (int)CGDisplayModeGetPixelWidth(m) == _width * _scale) {
            found = CGDisplayModeRetain(m);
            break;
        }
    }
    CFRelease(modes);
    return found;
}

- (void)configureMode:(CGDisplayConfigRef)config
{
    // The mode list of a fresh display fills in a moment after it comes online.
    CGDisplayModeRef mode = NULL;
    for (int attempt = 0; attempt < 20 && !(mode = [self copyWantedMode]); attempt++) spin(0.05);
    if (mode) {
        CGConfigureDisplayWithDisplayMode(config, _display.displayID, mode, NULL);
        CGDisplayModeRelease(mode);
    } else {
        NSLog(@"virtual display: %dx%d@%dx mode not listed, keeping the current one", _width, _height, _scale);
    }
}

+ (BOOL)arrange:(NSArray<DeskVirtualDisplay *> *)screens headset:(CGDirectDisplayID)headset park:(DeskVirtualDisplay *)park
{
    if (screens.count == 0) return NO;
    CGDisplayConfigRef config;
    if (CGBeginDisplayConfiguration(&config) != kCGErrorSuccess) return NO;
    int leftEdge = 0, rightEdge = 0, bottom = 0;
    for (NSUInteger i = 0; i < screens.count; i++) {
        DeskVirtualDisplay *screen = screens[i];
        [screen configureMode:config];
        // Whatever sits at the origin becomes the main display; the others line up on its sides.
        int slot = DeskScreenSlot((int)i), x = slot * screens[0]->_width;
        if (slot < 0) x = -screen->_width;
        CGConfigureDisplayOrigin(config, screen.displayID, x, 0);
        leftEdge = MIN(leftEdge, x);
        rightEdge = MAX(rightEdge, x + screen->_width);
        bottom = MAX(bottom, screen->_height);
    }
    if (park) {
        // Corner to corner as well: the pointer only gets there when sent.
        [park configureMode:config];
        CGConfigureDisplayOrigin(config, park.displayID, leftEdge - park->_width, -park->_height);
    }
    if (headset != kCGNullDirectDisplay) {
        CGConfigureDisplayMirrorOfDisplay(config, headset, kCGNullDirectDisplay);
        // Corner to corner: the pointer cannot wander onto the headset panel.
        CGConfigureDisplayOrigin(config, headset, rightEdge, bottom);
    }
    // Any other display, a monitor plugged in besides the headset, would keep the origin and stay the
    // main one: it goes to the bottom left corner, out of the way as well.
    CGDirectDisplayID online[16];
    uint32_t count = 0;
    CGGetOnlineDisplayList(16, online, &count);
    int x = leftEdge;
    for (uint32_t i = 0; i < count; i++) {
        BOOL ours = online[i] == headset || online[i] == park.displayID;
        for (DeskVirtualDisplay *screen in screens) ours |= online[i] == screen.displayID;
        if (ours) continue;
        x -= (int)CGDisplayBounds(online[i]).size.width;
        CGConfigureDisplayOrigin(config, online[i], x, bottom);
    }
    // App-only: the previous layout comes back by itself when the process ends, even on a crash.
    CGError err = CGCompleteDisplayConfiguration(config, kCGConfigureForAppOnly);
    if (err != kCGErrorSuccess) {
        NSLog(@"display arrangement failed (%d)", err);
        return NO;
    }
    spin(0.6);
    return CGDisplayIsMain(screens[0].displayID);
}

@end

CGDirectDisplayID DeskFindHeadsetDisplay(const wmr_calib *calib)
{
    CGDirectDisplayID ids[16];
    uint32_t count = 0;
    CGGetOnlineDisplayList(16, ids, &count);
    CGDirectDisplayID bySize = kCGNullDirectDisplay;
    for (uint32_t i = 0; i < count; i++) {
        if (CGDisplayVendorNumber(ids[i]) == kVirtualVendor) continue;
        /* Lenovo Explorer panel EDID */
        if (CGDisplayVendorNumber(ids[i]) == 0x30ae && CGDisplayModelNumber(ids[i]) == 0xb800) return ids[i];
        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(ids[i]);
        if (mode) {
            if ((int)CGDisplayModeGetPixelWidth(mode) == calib->eye[0].display_w &&
                (int)CGDisplayModeGetPixelHeight(mode) == calib->eye[0].display_h)
                bySize = ids[i];
            CGDisplayModeRelease(mode);
        }
    }
    return bySize;
}

NSScreen *DeskScreenForDisplay(CGDirectDisplayID display)
{
    for (NSScreen *screen in NSScreen.screens)
        if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == display) return screen;
    return nil;
}
