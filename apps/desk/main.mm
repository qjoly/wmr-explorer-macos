// main.mm — wmr_desk: the Mac desktop on virtual screens inside the headset.
//
// The headset panel is an ordinary HDMI display. The desktop moves to one to three
// virtual displays, which are captured and drawn, lens-corrected and head-tracked,
// on a window covering the panel. Windows are placed and tiled from the keyboard.
#import "desk.h"

#import <AVFoundation/AVFoundation.h>
#import <Carbon/Carbon.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#include <dlfcn.h>
#include <sys/file.h>

static NSString *const kCommandNotification = @"wmr.desk.command";
static NSString *const kDefaultsSuite = @"io.github.wmr-explorer.desk";
static const char *kStatusPath = "/tmp/wmr_desk.status";
static const char *kLockPath = "/tmp/wmr_desk.lock";
static const char *kStandbyPath = "/tmp/wmr_desk.standby"; // display id of a headset switched off

static BOOL enableDisplay(CGDirectDisplayID display, bool enabled);
static void recoverStandby(void);

struct Options {
    int width = 1440, height = 900;
    bool hiDPI = true;
    NSString *source = @"virtual"; // virtual | main | test | image:<path> | none
    double duration = 0;
    bool moveWindows = true;
    bool stats = false;
    bool blockingLoop = false;
    bool latencyProbe = false;
    bool agent = false; // started by launchd at login
    double ipdMm = 0;
    NSString *cursor = @"drawn"; // drawn | captured | both
};

static Options gOptions;

// One preference domain whether run bare or from the app bundle, which cannot name its own domain as a suite.
static NSUserDefaults *deskDefaults(void)
{
    if ([NSBundle.mainBundle.bundleIdentifier isEqualToString:kDefaultsSuite]) return NSUserDefaults.standardUserDefaults;
    return [[NSUserDefaults alloc] initWithSuiteName:kDefaultsSuite];
}

static void usage(void)
{
    printf("usage: wmr_desk [options]        start the VR desktop\n"
           "       wmr_desk ctl <command>    drive a running instance\n\n"
           "options (the view and screen ones are remembered between runs):\n"
           "  --screens N        virtual screens around you, 1 to 3 (default 2)\n"
           "  --res WxH          desktop size of each screen in points (default 1440x900)\n"
           "  --lowdpi           no HiDPI backing for the virtual displays\n"
           "  --source S         virtual (default), main (mirror the current main display),\n"
           "                     test (built-in chart), image:<path>, none\n"
           "  --width-deg N      angular width of a screen (default 95)\n"
           "  --distance M       screen distance in metres (default 2)\n"
           "  --flat             flat screens instead of curved\n"
           "  --passthrough N    cameras: 0 off, 1 below the horizon (default), 2 everywhere\n"
           "  --passthrough-depth M  distance the camera image is aligned for (default 0.6)\n"
           "  --predict-ms N     pose prediction past the vsync (default 12)\n"
           "  --ipd MM           override the rendering IPD\n"
           "  --keep-windows     do not move windows off the headset panel\n"
           "  --cursor M         drawn (default: no capture lag), captured, both (testing)\n"
           "  --pose Y,P,R       fixed head pose in degrees (testing)\n"
           "  --duration S       quit after S seconds (testing)\n"
           "  --stats            log frame statistics every second\n"
           "  --blocking-loop    pace on drawable availability instead of the display link\n"
           "  --latency-probe    measure the delay from rendering to the panel (testing)\n"
           "  --agent            started by launchd: exit quietly when an instance already runs\n"
           "  --request-permissions  show the macOS privacy prompts for this app, then exit\n"
           "  --check-permissions    tell whether this app holds them, without asking\n"
           "  --install-agent        start this app now and at every login, as soon as the headset is plugged in\n"
           "  --make-button NAME COMMAND SYMBOL FOLDER BINARY  write a one-command app and its key image\n\n"
           "commands:\n"
           "  view     recenter followme bigger smaller closer farther curved passthrough brighter dimmer\n"
           "           scene (next backdrop) scene:<file> scenes-folder compass predict+ predict-\n"
           "  screens  screens:N zoom+ zoom-\n"
           "  windows  left right full centre here send close layout float unfloat move tagalong\n"
           "  menu     menu (same as a tap of ctrl+option), menu:<text> types in it, menu:go, menu:bring\n"
           "  other    pointer cursor:drawn|captured record (start or stop a movie) microphone recordings-folder\n"
           "           standby wake help status quit\n"
           "  testing  pose:Y,P,R pose:live snapshot:/path.png stall drift:<deg/s>\n");
}

static int keyCodeForChar(unichar c, int fallback)
{
    TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
    CFDataRef data = source ? (CFDataRef)TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) : NULL;
    int found = fallback;
    if (data) {
        const UCKeyboardLayout *layout = (const UCKeyboardLayout *)CFDataGetBytePtr(data);
        for (int code = 0; code < 128; code++) {
            UInt32 dead = 0;
            UniChar chars[4];
            UniCharCount n = 0;
            if (UCKeyTranslate(layout, code, kUCKeyActionDown, 0, LMGetKbdType(), kUCKeyTranslateNoDeadKeysMask, &dead, 4, &n, chars) == noErr &&
                n == 1 && chars[0] == c) {
                found = code;
                break;
            }
        }
    }
    if (source) CFRelease(source);
    return found;
}

// Hot keys: all with ctrl+option+command. Letters are looked up in the active layout
// (virtual key codes are physical positions), `shift` adds the shift key.
struct HotKey { unichar letter; int code; bool shift; NSString *command; };

// Title, command, key of the direct shortcut; a fourth element marks what gets repeated (the menu stays open).
static NSArray<NSArray *> *menuSections(void)
{
    return @[
        @[@[@"Recenter", @"recenter", @"R"], @[@"Bring the pointer here", @"pointer", @"M"],
          @[@"Pointer follows the gaze: on / off", @"follow", @""], @[@"Screens follow me (sofa, swivel chair): on / off", @"followme", @""], @[@"Drift correction by the cameras: on / off", @"compass", @""]],
        @[@[@"Window to the left half", @"left", @"←"], @[@"Window to the right half", @"right", @"→"], @[@"Window full screen", @"full", @"↑"],
          @[@"Window centred", @"centre", @"↓"], @[@"Bring the window here", @"here", @"G"],
          @[@"Float the window where I look", @"float", @"F"], @[@"Put the floating window back on a screen", @"unfloat", @"F"],
          @[@"Move the floating window I look at", @"move", @"=Hold Ctrl+Alt"],
          @[@"The floating window I look at follows me: on / off", @"tagalong", @""], @[@"Send the window to the next screen", @"send", @"S"],
          @[@"Close the window", @"close", @""],
          @[@"Next tiling layout", @"layout", @"T", @YES]],
        @[@[@"One screen", @"screens:1", @"1"], @[@"Two screens", @"screens:2", @"2"], @[@"Three screens", @"screens:3", @"3"],
          @[@"Bigger text", @"zoom+", @"Z"], @[@"Smaller text", @"zoom-", @"X"]],
        @[@[@"Bigger screens", @"bigger", @"⇧↑", @YES], @[@"Smaller screens", @"smaller", @"⇧↓", @YES], @[@"Closer", @"closer", @"⇧←", @YES],
          @[@"Farther", @"farther", @"⇧→", @YES], @[@"Curved / flat", @"curved", @"C", @YES], @[@"Passthrough cameras", @"passthrough", @"P", @YES],
          @[@"Brighter", @"brighter", @"B", @YES], @[@"Dimmer", @"dimmer", @"N", @YES], @[@"Next backdrop", @"scene", @"", @YES],
          @[@"Open the backdrops folder", @"scenes-folder", @""]],
        @[@[@"Record what the headset shows: start / stop", @"record", @"V"], @[@"Microphone in the recordings: on / off", @"microphone", @""],
          @[@"Open the recordings folder", @"recordings-folder", @""]],
        @[@[@"Show shortcuts", @"help", @"H"], @[@"Switch the headset off until it is picked up", @"standby", @""],
          @[@"Quit VR desktop", @"quit", @"Q"]],
    ];
}

// Key names are spelled out: the Mac symbols mean little on a keyboard that does not print them.
static NSString *const kHelpText = @"Menu: tap Ctrl+Alt       Shortcuts: Ctrl+Alt+Cmd + key\n"
                                   @"R recenter   M pointer here   T layout   1 2 3 screens\n"
                                   @"← → halves   ↑ full   ↓ centre   S next screen\n"
                                   @"G bring here   F float / put back   Hold Ctrl+Alt: move it\n"
                                   @"Z X text size   Shift ↑↓ screen size   Shift ←→ distance\n"
                                   @"B N brightness   C curved   P cameras   H help   Q quit";

static NSString *shortcutLabel(NSString *key)
{
    if (!key.length) return @"";
    // "=" marks a gesture that is not one of the shortcuts.
    if ([key hasPrefix:@"="]) return [key substringFromIndex:1];
    return [@"Ctrl+Alt+Cmd+" stringByAppendingString:[key stringByReplacingOccurrencesOfString:@"⇧" withString:@"Shift+"]];
}

// Private: bumps whenever the system cursor changes, which spares fetching its image at every poll.
static int (*gCursorSeed)(void);

// Pointer size chosen in the Accessibility settings (1 when unknown).
static double cursorScale(void)
{
    static int (*connection)(void) = (int (*)(void))dlsym(RTLD_DEFAULT, "CGSMainConnectionID");
    static int (*get)(int, float *) = (int (*)(int, float *))dlsym(RTLD_DEFAULT, "CGSGetCursorScale");
    float scale = 1;
    if (!connection || !get || get(connection(), &scale) != 0 || !(scale >= 1 && scale <= 8)) return 1;
    return scale;
}

@interface DeskWindow : NSWindow
@end
@implementation DeskWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

// A window taken out of the screens and hung somewhere around the user.
@interface FloatingWindow : NSObject
@property pid_t pid;
@property CGWindowID number;
@property DeskCapture *capture;
@property double yaw, pitch; // where it hangs, in the workspace frame
@property CGRect frame;      // on the display of the floating windows
@property CGSize streamSize; // window size its capture was opened for
@property double since, scale;
@property BOOL follow;       // tags along with the gaze
@property NSString *bundle;  // its app, for the rule that hangs it again next time
@end
@implementation FloatingWindow
@end

@interface DeskApp : NSObject <NSApplicationDelegate>
- (void)command:(NSString *)name;
@end

static NSMutableArray<NSString *> *gHotKeyCommands;

static OSStatus hotKeyPressed(EventHandlerCallRef next, EventRef event, void *user)
{
    EventHotKeyID hk;
    GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof(hk), NULL, &hk);
    if (hk.id < gHotKeyCommands.count) [(__bridge DeskApp *)user command:gHotKeyCommands[hk.id]];
    return noErr;
}

@implementation DeskApp {
    DeskRenderer *_renderer;
    DeskWindow *_window;
    NSStatusItem *_statusItem;
    NSUserDefaults *_defaults;

    // virtual screens: 0 centre (main display), 1 right, 2 left
    NSMutableArray<DeskVirtualDisplay *> *_screens;
    NSMutableArray<DeskCapture *> *_captures;
    DeskCapture *_mainCapture, *_probeCapture;
    CGDirectDisplayID _headset;
    DeskLayout _layouts[kMaxScreens];
    NSString *_tiled[kMaxScreens]; // window set each screen was last tiled for
    BOOL _tiling;

    NSMutableArray *_savedWindows;
    NSMutableSet *_stuckWindows;
    BOOL _sweeping, _sweepWanted;
    double _fluxUntil; // displays are being rearranged until then
    int _layoutGeneration;

    DeskPalette *_palette;
    CGPoint _menuPoint; // where the menu was asked for
    CGRect _menuArea;
    int _menuScreen;
    CGRect _menuShown;  // as last handed to the renderer
    double _menuSince;
    int _chord;
    uint32_t _chordInputs;
    double _chordSince;

    DeskVirtualDisplay *_park;              // where the floating windows live
    FloatingWindow *_floats[kMaxFloats];
    DeskFloat _shownFloats[kMaxFloats];     // as last handed to the renderer
    NSMutableSet<NSNumber *> *_ruleTried;   // windows a rule was applied to already
    BOOL _followMe;                         // the screens come round when all are out of sight
    double _awaySince;
    int _grab;                              // floating window being carried, -1 for none
    BOOL _grabMoved;                        // by the mouse
    CGPoint _grabAnchor;                    // where the pointer is held meanwhile
    V3 _grabGaze;                           // where the head pointed when it was picked up
    int _looked;                            // surface being looked at, -1 for none

    NSString *_scene;      // backdrop photo in use, nil for the built-in room
    int _sceneGeneration;
    dispatch_queue_t _sceneQueue;

    BOOL _packed;          // in standby with a monitor around: virtual screens put away, the desktop is the monitor's
    int _packedCount;      // how many screens to bring back
    // Window frames on the virtual screens and on the monitor, as each side was left; the one to put
    // back once the displays have settled.
    NSArray *_vrLayout, *_monitorLayout, *_pendingLayout;
    CGPoint _monitorOrigin; // where the monitor was when its layout was taken
    BOOL _switching;        // going into standby or out of it
    int _arrangeFailures, _displayCount;
    BOOL _standby;         // headset switched off to cool down: no video signal, no cameras
    int _standbyWorn;      // last reading of the presence sensor in standby
    BOOL _wakeArmed;       // it has come to rest since: the next movement switches it back on
    int _restTicks;
    V3 _restUp;            // its tilt where it lies: the up direction in the head frame
    BOOL _compass;         // the cameras hold the heading
    BOOL _followGaze;      // the pointer joins the screen being looked at
    BOOL _recordMicrophone; // the voice goes into the recordings
    CGPoint _lastPointer;
    double _pointerTravel; // recent mouse travel, in points
    int _gazeScreen;
    double _gazeSince;
    BOOL _gazeWanted;      // the gaze went to another surface, and the pointer has not been there since

    NSTimer *_timer, *_cursorTimer, *_chordTimer;
    id _activity;
    IOPMAssertionID _awake;
    double _started;
    int _ticks, _lastWorn, _lostTicks, _cameraStall, _offTicks, _exitCode, _cursorSeed;
    BOOL _quitting, _wasLost, _drawCursor;
}

- (void)applicationDidFinishLaunching:(NSNotification *)note
{
    dispatch_async(dispatch_get_main_queue(), ^{ [self setup]; });
}

- (void)fail:(NSString *)message
{
    NSLog(@"%@", message);
    _exitCode = 1;
    [self quit];
}

- (BOOL)isVirtual { return [gOptions.source isEqualToString:@"virtual"]; }

- (void)setup
{
    _started = CACurrentMediaTime();
    _lastWorn = _grab = -1;
    _defaults = deskDefaults();
    _followGaze = ![_defaults objectForKey:@"followGaze"] || [_defaults boolForKey:@"followGaze"];
    _compass = ![_defaults objectForKey:@"compass"] || [_defaults boolForKey:@"compass"];
    _followMe = [_defaults boolForKey:@"followMe"];
    _recordMicrophone = ![_defaults objectForKey:@"recordMicrophone"] || [_defaults boolForKey:@"recordMicrophone"];
    [self updateCameras];
    NSArray *layouts = [_defaults arrayForKey:@"layouts"];
    for (int i = 0; i < kMaxScreens; i++) _layouts[i] = (DeskLayout)(i < (int)layouts.count ? [layouts[i] intValue] % DeskLayoutCount : 0);

    recoverStandby();
    const wmr_calib *calib = wmr_rt_calib();
    _headset = DeskFindHeadsetDisplay(calib);
    if (_headset == kCGNullDirectDisplay) return [self fail:@"headset display not found: check the HDMI cable"];

    _renderer = [[DeskRenderer alloc] initWithCalib:calib];
    if (!_renderer) return [self fail:@"cannot set up Metal"];
    _renderer.blockingLoop = gOptions.blockingLoop;
    _renderer.panel = _headset;
    __weak DeskApp *weakSelf = self;
    _renderer.stallHandler = ^{ [weakSelf renderingStalled]; };

    _activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical
                                                             reason:@"head-tracked rendering"];
    IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionLevelOn, CFSTR("wmr_desk"), &_awake);

    __weak DeskRenderer *renderer = _renderer;
    int wanted = DeskSettingsGet().screenCount;
    [self startCursor];
    if ([self isVirtual]) {
        _screens = [NSMutableArray array];
        _captures = [NSMutableArray array];
        _savedWindows = [NSMutableArray array];
        _stuckWindows = [NSMutableSet set];
        // With a monitor on the desk and the headset lying still, the desktop stays on the monitor
        // until the headset is picked up.
        if ([self monitor] && [self atRest]) {
            _packed = YES;
            _packedCount = wanted;
        } else {
            [self saveMonitorLayout];
            if (![self applyScreenCount:wanted]) return [self fail:@"cannot create the virtual display"];
        }
        // Without Accessibility, windows cannot be moved off the headset panel nor tiled: ask once.
        if (gOptions.moveWindows)
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES});
        [self sweepWindows:YES];
    } else if ([gOptions.source isEqualToString:@"main"]) {
        CGDirectDisplayID main = CGMainDisplayID();
        DeskSettingsUpdate(^(DeskSettings &s) { s.screenCount = 1; });
        _mainCapture = [DeskCapture new];
        [_mainCapture startDisplay:main excludeSelf:main == _headset fps:90
                           handler:^(IOSurfaceRef surface, double displayTime) { [renderer submitSurface:surface screen:0]; }];
    } else if ([gOptions.source isEqualToString:@"test"] || [gOptions.source hasPrefix:@"image:"]) {
        NSString *path = [gOptions.source hasPrefix:@"image:"] ? [gOptions.source substringFromIndex:6] : nil;
        int scale = gOptions.hiDPI ? 2 : 1;
        for (int i = 0; i < wanted; i++) {
            IOSurfaceRef surface = DeskCreateTestSurface(gOptions.width * scale, gOptions.height * scale, path);
            if (!surface) continue;
            [_renderer submitSurface:surface screen:i];
            CFRelease(surface);
        }
    }

    NSString *scene = [_defaults stringForKey:@"scene"];
    if ([[self scenes] containsObject:scene]) [self applyScene:scene];

    [self placeWindow];
    [_renderer start];

    if (gOptions.latencyProbe) {
        // Watch our own output on the headset panel to time the path to the display.
        _renderer.latencyProbe = YES;
        _probeCapture = [DeskCapture new];
        // Faster than the panel: the capture must never be the one that delays a frame.
        [_probeCapture startDisplay:_headset excludeSelf:NO fps:240
                            handler:^(IOSurfaceRef surface, double displayTime) { [renderer probeSurface:surface displayTime:displayTime]; }];
    }

    [self installHotKeys];
    [self installStatusItem];
    NSMutableArray *actions = [NSMutableArray array];
    for (NSArray *section in menuSections())
        for (NSArray *action in section) {
            NSMutableArray *labelled = [action mutableCopy];
            labelled[2] = shortcutLabel(action[2]);
            [actions addObject:labelled];
        }
    _palette = [[DeskPalette alloc] initWithActions:actions choose:^(NSDictionary *item, BOOL alternate) { [weakSelf chose:item alternate:alternate]; }];
    _palette.windowHint = ^(NSDictionary *window) { return [weakSelf screenHint:window]; };
    _chordTimer = [NSTimer timerWithTimeInterval:1.0 / 60 target:self selector:@selector(pollChord:) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:_chordTimer forMode:NSRunLoopCommonModes];
    [NSDistributedNotificationCenter.defaultCenter addObserver:self selector:@selector(remoteCommand:) name:kCommandNotification object:nil
                                            suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(screensChanged:)
                                               name:NSApplicationDidChangeScreenParametersNotification object:nil];
    // Breadcrumbs for the day rendering stalls: what changed around the window just before.
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(logEvent:)
                                               name:NSWindowDidChangeOcclusionStateNotification object:_window];
    for (NSNotificationName name in @[NSWorkspaceActiveSpaceDidChangeNotification, NSWorkspaceScreensDidSleepNotification,
                                      NSWorkspaceScreensDidWakeNotification, NSWorkspaceSessionDidResignActiveNotification,
                                      NSWorkspaceSessionDidBecomeActiveNotification])
        [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(logEvent:) name:name object:nil];
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
    [_renderer showHUD:@"WMR Desk\nTap Ctrl+Alt for the menu" seconds:6];
    NSLog(@"running: headset display %u, source %@, %d screen(s)", _headset, gOptions.source, DeskSettingsGet().screenCount);
    if (_packed) [self setStandby:YES];
}

// ---- virtual screens

- (int)screenCount { return [self isVirtual] ? (int)_screens.count : 0; }
- (CGRect)boundsOfScreen:(int)index { return CGDisplayBounds(_screens[index].displayID); }

// The part of a screen windows may use (no menu bar, no Dock), in global top-left coordinates.
- (CGRect)areaOfScreen:(int)index
{
    NSScreen *screen = DeskScreenForDisplay(_screens[index].displayID);
    if (!screen) return [self boundsOfScreen:index];
    NSRect visible = screen.visibleFrame;
    return CGRectMake(visible.origin.x, NSScreen.screens.firstObject.frame.size.height - NSMaxY(visible), visible.size.width, visible.size.height);
}

- (int)screenContaining:(CGPoint)point
{
    for (int i = 0; i < [self screenCount]; i++)
        if (CGRectContainsPoint([self boundsOfScreen:i], point)) return i;
    return -1;
}

// Index of the screen next to `index` in the row, or -1.
- (int)neighbourOf:(int)index direction:(int)direction
{
    int slot = DeskScreenSlot(index) + direction;
    for (int i = 0; i < [self screenCount]; i++)
        if (DeskScreenSlot(i) == slot) return i;
    return -1;
}

- (void)publishScreens
{
    CGRect bounds[kMaxScreens];
    int count = [self screenCount];
    for (int i = 0; i < count; i++) bounds[i] = [self boundsOfScreen:i];
    [_renderer setScreenBounds:bounds count:count headset:count ? CGDisplayBounds(_headset) : CGRectZero];
    DeskSettingsUpdate(^(DeskSettings &s) { s.screenCount = MAX(count, 1); });
    for (int i = 0; i < kMaxScreens; i++) _tiled[i] = nil;
    // A new arrangement may strand, or free, other windows.
    [_stuckWindows removeAllObjects];
    _layoutGeneration++;
    _fluxUntil = CACurrentMediaTime() + 2.0;
}

// While displays come and go their bounds are transient: a window moved then lands anywhere.
- (BOOL)layoutSettled
{
    if (CACurrentMediaTime() < _fluxUntil) return NO;
    if (_packed) return YES;
    CGRect panel = CGDisplayBounds(_headset);
    CGRect park = [self parkBounds];
    if (CGRectIntersectsRect(panel, park)) return NO;
    for (int i = 0; i < [self screenCount]; i++)
        if (CGRectIntersectsRect(panel, [self boundsOfScreen:i]) || CGRectIntersectsRect(park, [self boundsOfScreen:i])) return NO;
    return CGDisplayIsMain(_screens[0].displayID);
}

- (void)startCapture:(int)index
{
    __weak DeskRenderer *renderer = _renderer;
    [_captures[index] stop];
    [_captures[index] startDisplay:_screens[index].displayID excludeSelf:NO fps:90
                           handler:^(IOSurfaceRef surface, double displayTime) { [renderer submitSurface:surface screen:index]; }];
}

- (BOOL)applyScreenCount:(int)count
{
    count = MIN(MAX(count, 1), kMaxScreens);
    _fluxUntil = CACurrentMediaTime() + 15;
    while ((int)_screens.count > count) {
        // macOS only keeps a sliver of the removed display's windows in sight: the next sweep brings them back.
        [_captures.lastObject stop];
        [_captures removeLastObject];
        [_screens removeLastObject];
    }
    NSUInteger existing = _screens.count;
    while ((int)_screens.count < count) {
        DeskVirtualDisplay *display = [[DeskVirtualDisplay alloc] initWithWidth:gOptions.width height:gOptions.height hiDPI:gOptions.hiDPI
                                                                        refresh:90 serial:(unsigned)_screens.count + 1];
        if (!display) break;
        DeskCapture *capture = [DeskCapture new];
        capture.showsCursor = !_drawCursor || [gOptions.cursor isEqualToString:@"both"];
        [_screens addObject:display];
        [_captures addObject:capture];
    }
    if (_screens.count == 0) return NO;
    // The display the floating windows live on: nothing of it is shown but those windows.
    if (!_park) _park = [[DeskVirtualDisplay alloc] initWithWidth:2560 height:1600 hiDPI:gOptions.hiDPI refresh:60 serial:9];
    // Right after login the window server may not be ready to rearrange displays yet.
    BOOL arranged = NO;
    for (int attempt = 0; attempt < 5 && !(arranged = [DeskVirtualDisplay arrange:_screens headset:_headset park:_park]); attempt++)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.0]];
    if (!arranged) NSLog(@"the virtual display did not become the main display");
    for (NSUInteger i = existing; i < _screens.count; i++) [self startCapture:(int)i];
    [self publishScreens];
    return YES;
}

- (void)applyDesktopSize
{
    _fluxUntil = CACurrentMediaTime() + 15;
    for (DeskVirtualDisplay *screen in _screens) [screen setWidth:gOptions.width height:gOptions.height];
    [DeskVirtualDisplay arrange:_screens headset:_headset park:_park];
    // The streams keep their old pixel size: reopen them on the new one.
    for (int i = 0; i < [self screenCount]; i++) [self startCapture:i];
    [self publishScreens];
}

- (void)placeWindow
{
    NSScreen *screen = nil;
    for (int i = 0; i < 40 && !(screen = DeskScreenForDisplay(_headset)); i++)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    if (!screen) return [self fail:@"the headset is not part of the desktop"];
    if (!_window) {
        _window = [[DeskWindow alloc] initWithContentRect:screen.frame styleMask:NSWindowStyleMaskBorderless
                                                  backing:NSBackingStoreBuffered defer:NO];
        _window.level = NSScreenSaverWindowLevel;
        _window.opaque = YES;
        _window.hasShadow = NO;
        _window.backgroundColor = NSColor.blackColor;
        _window.ignoresMouseEvents = YES;
        _window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary |
                                     NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorFullScreenAuxiliary;
        NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, screen.frame.size.width, screen.frame.size.height)];
        view.layer = _renderer.layer;
        view.wantsLayer = YES;
        _window.contentView = view;
    }
    [_window setFrame:screen.frame display:YES];
    _renderer.layer.contentsScale = screen.backingScaleFactor;
    [_window orderFrontRegardless];
}

- (NSArray<NSValue *> *)desktops
{
    NSMutableArray *rects = [NSMutableArray array];
    for (int i = 0; i < [self screenCount]; i++) [rects addObject:[NSValue valueWithRect:NSRectFromCGRect([self boundsOfScreen:i])]];
    // Floating windows are at home on their own display.
    if (_park) [rects addObject:[NSValue valueWithRect:NSRectFromCGRect([self parkBounds])]];
    return rects;
}

// Windows on the headset panel sit behind our window, and a display that goes away leaves its
// windows off screen: bring them all onto the main desktop.
- (void)sweepWindows:(BOOL)force
{
    _sweepWanted |= force;
    if ((![self screenCount] && !_packed) || !gOptions.moveWindows || _sweeping || _quitting || ![self layoutSettled]) return;
    NSArray<NSValue *> *desktops = [self desktops];
    CGRect panel = CGDisplayBounds(_headset), to = [self screenCount] ? [self boundsOfScreen:0] : CGRectZero;
    CGPoint shift = CGPointZero;
    if (_packed) {
        // The virtual screens are put away: the monitor is the desktop, and what they left off it comes back.
        CGDirectDisplayID monitor = [self monitor];
        if (!monitor) return;
        to = CGDisplayBounds(monitor);
        desktops = @[[NSValue valueWithRect:NSRectFromCGRect(to)]];
        panel = CGRectNull;
        shift = CGPointMake(to.origin.x - _monitorOrigin.x, to.origin.y - _monitorOrigin.y);
    }
    // The Accessibility pass talks to every app: only run it when a window actually needs it.
    NSArray *layout = _pendingLayout;
    BOOL needed = _sweepWanted || layout;
    for (NSNumber *number in DeskStrandedWindows(desktops)) needed |= ![_stuckWindows containsObject:number];
    if (!needed) return;
    _sweepWanted = NO;
    _pendingLayout = nil;
    _sweeping = YES;
    int generation = _layoutGeneration;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        // First back where they were the last time these displays were the desktop.
        DeskRestoreWindows(layout, shift);
        NSArray *moved = DeskGatherWindows(desktops, panel, to);
        dispatch_async(dispatch_get_main_queue(), ^{
            // Keep the first recorded frame of a window: that is where it goes back on quit.
            for (NSDictionary *entry in moved) {
                BOOL known = NO;
                for (NSDictionary *old in self->_savedWindows) known |= [old[@"window"] isEqual:entry[@"window"]];
                if (!known) [self->_savedWindows addObject:entry];
            }
            // Whatever is still there refused to move: do not ask again, unless the displays changed meanwhile.
            if (generation == self->_layoutGeneration) [self->_stuckWindows addObjectsFromArray:DeskStrandedWindows(desktops)];
            self->_sweeping = NO;
        });
    });
}

// Screens with a layout are tiled again whenever their set of windows changes.
- (void)retile:(BOOL)force
{
    if (_tiling || _quitting || ![self layoutSettled]) return;
    for (int i = 0; i < [self screenCount]; i++) {
        if (_layouts[i] == DeskLayoutFloat) continue;
        CGRect bounds = [self boundsOfScreen:i], area = [self areaOfScreen:i];
        NSArray *numbers = [DeskWindowsOnDisplay(bounds, YES) sortedArrayUsingSelector:@selector(compare:)];
        NSString *signature = [NSString stringWithFormat:@"%@ %@", [numbers componentsJoinedByString:@","], NSStringFromRect(NSRectFromCGRect(area))];
        if (!force && [signature isEqualToString:_tiled[i]]) continue;
        _tiled[i] = signature;
        _tiling = YES;
        DeskLayout layout = _layouts[i];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            DeskTile(bounds, area, layout);
            dispatch_async(dispatch_get_main_queue(), ^{ self->_tiling = NO; });
        });
        return; // one screen per pass: the next tick does the following one
    }
}

- (void)logEvent:(NSNotification *)note
{
    NSLog(@"%@ (window %@)", note.name, (_window.occlusionState & NSWindowOcclusionStateVisible) ? @"visible" : @"occluded");
}

- (void)renderingStalled
{
    NSLog(@"rendering stalled: window %@, on active space %d, screen %@",
          (_window.occlusionState & NSWindowOcclusionStateVisible) ? @"visible" : @"occluded", _window.isOnActiveSpace,
          _window.screen.localizedName);
    [_window orderFrontRegardless];
}

- (void)screensChanged:(NSNotification *)note
{
    // A display plugged in or out is a new deal for the arrangement.
    uint32_t count = 0;
    CGGetOnlineDisplayList(0, NULL, &count);
    if ((int)count != _displayCount) _arrangeFailures = 0;
    _displayCount = (int)count;
    if (_quitting || _standby) return;
    NSLog(@"display configuration changed");
    if (!CGDisplayIsOnline(_headset)) return [self fail:@"headset display went away"];
    [self placeWindow];
    if ([self screenCount]) [self publishScreens];
}

// ---- pointer

// The renderer draws the pointer itself, where it is at each frame: the one in the capture lags behind.
- (void)startCursor
{
    gCursorSeed = (int (*)(void))dlsym(RTLD_DEFAULT, "CGSCurrentCursorSeed");
    BOOL wanted = [self isVirtual] && ![gOptions.cursor isEqualToString:@"captured"];
    _drawCursor = wanted && gCursorSeed && NSCursor.currentSystemCursor.image;
    if (wanted && !_drawCursor) NSLog(@"the system cursor cannot be read: the screen capture will show the pointer");
    [_cursorTimer invalidate];
    _cursorTimer = nil;
    if (!_drawCursor) return [_renderer setCursorImage:nil hotSpot:CGPointZero scale:1];
    _cursorSeed = -1;
    // Common modes: keeps following the cursor while a menu is open.
    _cursorTimer = [NSTimer timerWithTimeInterval:1.0 / 60 target:self selector:@selector(pollCursor:) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:_cursorTimer forMode:NSRunLoopCommonModes];
    [self pollCursor:nil];
}

- (void)pollCursor:(NSTimer *)timer
{
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    _renderer.cursorHidden = !CGCursorIsVisible();
#pragma clang diagnostic pop
    int seed = gCursorSeed();
    if (seed == _cursorSeed) return;
    NSCursor *cursor = NSCursor.currentSystemCursor;
    if (!cursor.image) return;
    _cursorSeed = seed;
    [_renderer setCursorImage:cursor.image hotSpot:cursor.hotSpot scale:cursorScale()];
}

// Who shows the pointer: "drawn" (the renderer), "captured" (the screen capture) or "both".
- (void)setCursorMode:(NSString *)mode
{
    gOptions.cursor = mode;
    [self startCursor];
    for (int i = 0; i < [self screenCount]; i++) {
        _captures[i].showsCursor = !_drawCursor || [mode isEqualToString:@"both"];
        [self startCapture:i];
    }
}

// The cameras serve the passthrough view and the compass. Starting and stopping them blocks for a
// moment: off the main thread.
- (void)updateCameras
{
    BOOL compass = _compass && !_standby, wanted = !_standby && (compass || DeskSettingsGet().passthrough != 0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (wmr_rt_cameras_enable(wanted) != 0) DeskSettingsUpdate(^(DeskSettings &s) { s.passthrough = 0; });
        wmr_rt_compass_enable(compass);
    });
}

// ---- standby

// The headset has no off switch and its panel follows the video signal: to let it cool down, its
// display is taken out of the desktop.
static BOOL enableDisplay(CGDirectDisplayID display, bool enabled)
{
    typedef CGError (*Configure)(CGDisplayConfigRef, CGDirectDisplayID, bool);
    static Configure configure = (Configure)dlsym(RTLD_DEFAULT, "CGSConfigureDisplayEnabled");
    CGDisplayConfigRef config;
    if (!configure || CGBeginDisplayConfiguration(&config) != kCGErrorSuccess) return NO;
    configure(config, display, enabled);
    return CGCompleteDisplayConfiguration(config, kCGConfigureForSession) == kCGErrorSuccess;
}

// macOS does not switch the display back on when the process that took it out dies: the next run does.
static void recoverStandby(void)
{
    NSString *saved = [NSString stringWithContentsOfFile:@(kStandbyPath) encoding:NSUTF8StringEncoding error:nil];
    if (!saved) return;
    CGDirectDisplayID display = (CGDirectDisplayID)saved.intValue;
    enableDisplay(display, true);
    for (int i = 0; i < 100 && !CGDisplayIsOnline(display); i++) usleep(50000);
    unlink(kStandbyPath);
    NSLog(@"headset display switched back on after an unclean exit");
}

// A real monitor plugged in besides the headset, or 0.
- (CGDirectDisplayID)monitor
{
    CGDirectDisplayID online[16];
    uint32_t count = 0;
    CGGetOnlineDisplayList(16, online, &count);
    for (uint32_t i = 0; i < count; i++)
        if (online[i] != _headset && CGDisplayVendorNumber(online[i]) != 0x574d) return online[i];
    return kCGNullDirectDisplay;
}

// Whether the headset lies still: the fusion takes three seconds to tell.
- (BOOL)atRest
{
    for (int i = 0; i < 40; i++) {
        wmr_state st;
        BOOL tracking = wmr_rt_get_state(&st) == 0;
        // On a head it turns at more than a few degrees a second before long.
        double turning = hypot(hypot(st.angular_velocity.x, st.angular_velocity.y), st.angular_velocity.z);
        if (tracking && (st.worn == 1 || turning > 0.06)) return NO;
        if (tracking && st.resting) return YES;
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    }
    return NO;
}

// With a monitor on the desk, a headset in standby hands the desktop back to it: the virtual screens
// go away, as when quitting, and come back when the headset wakes up.
- (void)packScreens
{
    if (!_packed) _packedCount = MAX([self screenCount], 1);
    // The monitor finds its windows where it left them; the floating ones will hang again by their app's rule.
    _pendingLayout = _monitorLayout;
    [_ruleTried removeAllObjects];
    for (int i = 0; i < kMaxFloats; i++) {
        [_floats[i].capture stop];
        _floats[i] = nil;
    }
    for (DeskCapture *capture in _captures) [capture stop];
    [_captures removeAllObjects];
    [_screens removeAllObjects];
    _park = nil;
    _packed = YES;
    _sweepWanted = YES;
    NSLog(@"desktop handed back to the monitor");
}

// Each side finds its windows where it left them. Taken while the displays are still in place.
- (void)saveScreensLayout
{
    if (![self screenCount] || !gOptions.moveWindows) return;
    NSMutableArray *screens = [NSMutableArray array];
    for (int i = 0; i < [self screenCount]; i++) [screens addObject:[NSValue valueWithRect:NSRectFromCGRect([self boundsOfScreen:i])]];
    _vrLayout = DeskSaveLayout(screens);
}

- (void)saveMonitorLayout
{
    CGDirectDisplayID monitor = [self monitor];
    if (!monitor || !gOptions.moveWindows) return;
    CGRect bounds = CGDisplayBounds(monitor);
    _monitorOrigin = bounds.origin;
    _monitorLayout = DeskSaveLayout(@[[NSValue valueWithRect:NSRectFromCGRect(bounds)]]);
}

- (void)setStandby:(BOOL)standby
{
    // Display changes run the timers: not twice at once.
    if (standby == _standby || _switching || ![self isVirtual] || _quitting) return;
    _switching = YES;
    _fluxUntil = CACurrentMediaTime() + 15;
    if (standby) {
        if (_renderer.recording) [self endRecording];
        BOOL pack = [self monitor] != kCGNullDirectDisplay;
        if (pack) [self saveScreensLayout];
        _renderer.paused = YES;
        // Left on a display that goes away, the window would land on the desktop.
        [_window orderOut:nil];
        // All set beforehand: taking the display out announces a new configuration at once, and dying
        // half way must leave the next run something to recover from.
        _standby = YES;
        _wakeArmed = NO;
        [@(_headset).stringValue writeToFile:@(kStandbyPath) atomically:YES encoding:NSUTF8StringEncoding error:nil];
        if (!enableDisplay(_headset, false)) {
            NSLog(@"the headset display cannot be switched off");
            unlink(kStandbyPath);
            _standby = _switching = NO;
            _renderer.paused = NO;
            [_window orderFrontRegardless];
            return;
        }
        NSLog(@"headset in standby: display and cameras off");
        if (pack) [self packScreens];
    } else {
        NSLog(@"waking the headset up");
        if (_packed) [self saveMonitorLayout];
        enableDisplay(_headset, true);
        for (int i = 0; i < 100 && !CGDisplayIsOnline(_headset); i++) [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        if (_packed) {
            _packed = NO;
            [self applyScreenCount:_packedCount];
            _pendingLayout = _vrLayout;
            _sweepWanted = YES;
        } else {
            [DeskVirtualDisplay arrange:_screens headset:_headset park:_park];
        }
        [self placeWindow];
        unlink(kStandbyPath);
        _renderer.paused = NO;
        DeskSettingsUpdate(^(DeskSettings &s) { s.recenter = true; });
        NSLog(@"headset back on");
    }
    _standby = standby;
    _switching = NO;
    _restTicks = 0;
    [self publishScreens];
    [self updateCameras];
}

// ---- floating windows

- (CGRect)parkBounds { return _park ? CGDisplayBounds(_park.displayID) : CGRectZero; }

// Each floating window has a quarter of that display to itself: they must not overlap to stay usable.
- (CGRect)parkCell:(int)slot
{
    CGRect b = [self parkBounds];
    CGFloat w = b.size.width / 2, h = b.size.height / 2, top = slot < 2 ? 40 : 12;
    return CGRectMake(b.origin.x + (slot % 2) * w + 12, b.origin.y + (slot / 2) * h + top, w - 24, h - top - 12);
}

// Hangs the focused window where the user looks. Asked again, it moves there, or goes back to a screen
// when it is the one being looked at. Returns the message to show.
- (NSString *)floatWindow
{
    if (!_park) return @"No room for floating windows";
    if (!AXIsProcessTrusted()) return @"Accessibility permission needed";
    pid_t pid;
    CGWindowID number;
    V3 origin, direction;
    CGPoint point;
    if (!DeskFocusedWindow(&pid, &number)) return @"No focused window";
    if (![self gazeOrigin:&origin direction:&direction]) return @"No head tracking";
    int slot = -1;
    for (int i = 0; i < kMaxFloats; i++)
        if (_floats[i].number == number) slot = i;
    if (slot >= 0 && [self gazeFloat:&point] == slot) return [self unfloat:slot];
    if (slot < 0 && (slot = [self hang:pid number:number]) < 0) return [NSString stringWithFormat:@"%d windows float already", kMaxFloats];
    _floats[slot].yaw = atan2(-direction.x, -direction.z);
    _floats[slot].pitch = asin(fmax(-0.85, fmin(0.85, direction.y)));
    [self saveRule:_floats[slot]];
    [self refreshFloats];
    return nil;
}

// Puts a floating window back on the screen behind it, or on the closest one. Returns the message to show.
- (NSString *)unfloat:(int)slot
{
    FloatingWindow *window = _floats[slot];
    CGRect area = [self areaOfScreen:0];
    CGPoint point = CGPointMake(CGRectGetMidX(area), CGRectGetMidY(area));
    DeskHit hit;
    double away;
    if ([self gaze:&hit away:&away]) {
        hit.u = fmin(fmax(hit.u, 0), 1);
        hit.v = fmin(fmax(hit.v, 0), 1);
        area = [self areaOfScreen:hit.screen];
        point = [self pointForHit:hit];
    }
    if (!DeskMoveWindow(window.pid, window.number, area, point)) return @"This window cannot be moved";
    // Dropped at once, without waiting for the next look at the windows.
    [self forgetRule:window];
    [window.capture stop];
    _floats[slot] = nil;
    [self refreshFloats];
    return nil;
}

// The floating window a command is about: the one being looked at, else the focused one, else the only
// one; -1 for none.
- (int)pickFloat
{
    CGPoint point;
    pid_t pid;
    CGWindowID number = 0;
    int slot = [self gazeFloat:&point], count = 0, last = -1;
    if (slot < 0) DeskFocusedWindow(&pid, &number);
    for (int i = 0; i < kMaxFloats; i++) {
        if (!_floats[i]) continue;
        count++;
        last = i;
        if (_floats[i].number == number) slot = i;
    }
    return slot < 0 && count == 1 ? last : slot;
}

// Picks a floating window up: it comes along with the head, and with the mouse for the fine part, until
// it is dropped.
- (BOOL)grab:(int)slot
{
    V3 origin;
    [self endGrab];
    if (slot < 0 || !_floats[slot] || ![self gazeOrigin:&origin direction:&_grabGaze]) return NO;
    _grab = slot;
    _grabMoved = NO;
    CGEventRef event = CGEventCreate(NULL);
    CGPoint pointer = CGEventGetLocation(event);
    CFRelease(event);
    // The pointer is held in place meanwhile: it needs room around it to tell which way the mouse goes.
    CGDirectDisplayID display;
    uint32_t count = 0;
    _grabAnchor = CGPointMake(round(pointer.x), round(pointer.y));
    if (CGGetDisplaysWithPoint(pointer, 1, &display, &count) == kCGErrorSuccess && count) {
        CGRect room = CGRectInset(CGDisplayBounds(display), 80, 80);
        _grabAnchor = CGPointMake(round(fmin(fmax(pointer.x, CGRectGetMinX(room)), CGRectGetMaxX(room))),
                                  round(fmin(fmax(pointer.y, CGRectGetMinY(room)), CGRectGetMaxY(room))));
    }
    CGWarpMouseCursorPosition(_grabAnchor);
    CGAssociateMouseAndMouseCursorPosition(true);
    [_renderer grabFloat:slot];
    return YES;
}

// The mouse shifts the carried window as it would move the pointer across a screen.
- (void)carry
{
    if (_grab < 0) return;
    if (!_floats[_grab] || _standby) return (void)[self endGrab];
    CGEventRef event = CGEventCreate(NULL);
    CGPoint pointer = CGEventGetLocation(event);
    CFRelease(event);
    double dx = pointer.x - _grabAnchor.x, dy = pointer.y - _grabAnchor.y;
    if (fabs(dx) < 0.01 && fabs(dy) < 0.01) return;
    double perPoint = DeskSettingsGet().widthDeg * M_PI / 180 / gOptions.width;
    [_renderer nudgeGrab:-dx * perPoint pitch:-dy * perPoint];
    _grabMoved = YES;
    CGWarpMouseCursorPosition(_grabAnchor);
    CGAssociateMouseAndMouseCursorPosition(true);
}

// Drops the carried window where it is now. Returns whether it went anywhere.
- (BOOL)endGrab
{
    int slot = _grab;
    if (slot < 0) return NO;
    _grab = -1;
    V3 origin, gaze;
    BOOL moved = _grabMoved;
    if ([self gazeOrigin:&origin direction:&gaze])
        moved |= gaze.x * _grabGaze.x + gaze.y * _grabGaze.y + gaze.z * _grabGaze.z < cos(1.5 * M_PI / 180);
    double yaw, pitch;
    FloatingWindow *window = _floats[slot];
    if ([_renderer dropFloat:&yaw pitch:&pitch] && window) {
        window.yaw = _shownFloats[slot].yaw = yaw;
        window.pitch = _shownFloats[slot].pitch = pitch;
        [self saveRule:window];
    }
    return moved;
}

// Takes a window out of the screens, onto the hidden display. Returns its slot, -1 when all are taken.
- (int)hang:(pid_t)pid number:(CGWindowID)number
{
    int slot = -1;
    for (int i = kMaxFloats - 1; i >= 0; i--)
        if (!_floats[i]) slot = i;
    if (slot < 0) return -1;
    CGRect cell = [self parkCell:slot];
    DeskMoveWindow(pid, number, cell, CGPointMake(CGRectGetMidX(cell), CGRectGetMidY(cell)));
    FloatingWindow *window = [FloatingWindow new];
    window.pid = pid;
    window.number = number;
    window.bundle = [NSRunningApplication runningApplicationWithProcessIdentifier:pid].bundleIdentifier;
    window.capture = [DeskCapture new];
    window.capture.showsCursor = !_drawCursor;
    window.since = CACurrentMediaTime();
    window.scale = 1;
    _floats[slot] = window;
    return slot;
}

// An app whose window was hung somewhere floats there again whenever it shows up, until the window
// is put back on a screen.
- (void)saveRule:(FloatingWindow *)window
{
    if (!window.bundle) return;
    NSMutableDictionary *rules = [([_defaults dictionaryForKey:@"floatRules"] ?: @{}) mutableCopy];
    rules[window.bundle] = @[@(window.yaw), @(window.pitch), @(window.scale), @(window.follow)];
    [_defaults setObject:rules forKey:@"floatRules"];
}

// Back on a screen, the window is not to be hung again, nor are the next ones of its app.
- (void)forgetRule:(FloatingWindow *)window
{
    if (!_ruleTried) _ruleTried = [NSMutableSet set];
    [_ruleTried addObject:@(window.number)];
    if (!window.bundle) return;
    NSMutableDictionary *rules = [([_defaults dictionaryForKey:@"floatRules"] ?: @{}) mutableCopy];
    [rules removeObjectForKey:window.bundle];
    [_defaults setObject:rules forKey:@"floatRules"];
}

- (void)applyRules
{
    NSDictionary *rules = [_defaults dictionaryForKey:@"floatRules"];
    if (!_park || _standby || !AXIsProcessTrusted() || ![self layoutSettled]) return;
    if (!_ruleTried) _ruleTried = [NSMutableSet set];
    CGRect park = [self parkBounds];
    for (NSDictionary *entry in DeskListWindows()) {
        NSNumber *number = entry[@"number"];
        if (!number) continue;
        pid_t pid = [entry[@"pid"] intValue];
        NSString *bundle = [NSRunningApplication runningApplicationWithProcessIdentifier:pid].bundleIdentifier;
        NSArray *rule = bundle ? rules[bundle] : nil;
        CGRect frame = NSRectToCGRect([entry[@"frame"] rectValue]);
        // One window per app, the most recently used one, and one try per window: some refuse to move.
        BOOL floating = NO, taken = [_ruleTried containsObject:number];
        for (int i = 0; i < kMaxFloats; i++) {
            floating |= _floats[i].number == number.unsignedIntValue;
            taken |= bundle && [_floats[i].bundle isEqualToString:bundle];
        }
        if (floating) continue;
        int slot = -1;
        if (rule.count >= 4 && !taken && frame.size.width >= 200 && frame.size.height >= 150) {
            [_ruleTried addObject:number];
            slot = [self hang:pid number:number.unsignedIntValue];
        }
        if (slot >= 0) {
            _floats[slot].yaw = [rule[0] doubleValue];
            _floats[slot].pitch = [rule[1] doubleValue];
            _floats[slot].scale = fmin(fmax([rule[2] doubleValue], 0.4), 3.0);
            _floats[slot].follow = [rule[3] boolValue];
            NSLog(@"%@ floats where it was last hung", bundle);
            return [self refreshFloats];
        }
        // On that display without floating, a window shows nowhere: macOS puts windows back on a display that returns.
        if (CGRectContainsPoint(park, CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame)))) {
            CGRect area = [self areaOfScreen:0];
            DeskMoveWindow(pid, number.unsignedIntValue, area, CGPointMake(CGRectGetMidX(area), CGRectGetMidY(area)));
        }
    }
}

// Follows what the floating windows became: moved, resized, closed, or taken back to a screen.
- (void)refreshFloats
{
    // The bounds of a display being rearranged would make every window look gone.
    if (!_park || ![self layoutSettled]) return;
    DeskSettings s = DeskSettingsGet();
    CGRect park = [self parkBounds];
    DeskFloat shown[kMaxFloats] = {};
    for (int i = 0; i < kMaxFloats; i++) {
        FloatingWindow *window = _floats[i];
        if (!window) continue;
        CGRect frame;
        BOOL there = DeskWindowFrame(window.number, &frame) && CGRectContainsPoint(park, CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame)));
        // A window takes a moment to arrive on that display.
        if (!there && CACurrentMediaTime() - window.since < 2.0) continue;
        if (!there) {
            // Still open: it was put back on a screen, and its app stops floating.
            if (DeskWindowFrame(window.number, &frame)) [self forgetRule:window];
            [window.capture stop];
            _floats[i] = nil;
            continue;
        }
        // A stream keeps the size it was opened with: reopened once a resize has come to rest.
        BOOL resizing = !CGSizeEqualToSize(frame.size, window.frame.size);
        window.frame = frame;
        if (!resizing && !CGSizeEqualToSize(frame.size, window.streamSize)) {
            window.streamSize = frame.size;
            __weak DeskRenderer *renderer = _renderer;
            [window.capture stop];
            [window.capture startWindow:window.number fps:60
                                handler:^(IOSurfaceRef surface, double displayTime) { [renderer submitSurface:surface screen:kMaxScreens + i]; }];
        }
        // Same size of text as on the screens, a little closer than them.
        double distance = s.distance * 0.92;
        double width = 2 * distance * tan(frame.size.width / gOptions.width * s.widthDeg * M_PI / 360) * window.scale;
        shown[i] = {true, window.yaw, window.pitch, width, width * frame.size.height / frame.size.width, distance,
                    frame.origin.x, frame.origin.y, frame.size.width, frame.size.height, (bool)window.follow};
    }
    memcpy(_shownFloats, shown, sizeof(shown));
    [_renderer setFloats:shown park:park];
}

// ---- recording

static NSString *recordingsFolder(void)
{
    NSString *folder = [NSHomeDirectory() stringByAppendingPathComponent:@"Movies/WMR Desk"];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    return folder;
}

// Starts a movie of what the headset shows, or ends the one being made.
- (void)toggleRecording
{
    if (_renderer.recording) return [self endRecording];
    NSDateFormatter *stamp = [NSDateFormatter new];
    stamp.dateFormat = @"yyyy-MM-dd HH.mm.ss";
    NSString *name = [NSString stringWithFormat:@"WMR Desk %@.mp4", [stamp stringFromDate:NSDate.date]];
    NSString *path = [recordingsFolder() stringByAppendingPathComponent:name];
    BOOL microphone = [self microphoneAllowed];
    if (![_renderer startRecording:path microphone:microphone]) return [_renderer showHUD:@"The movie cannot be written" seconds:3];
    NSLog(@"recording to %@%@", path, microphone ? @", with the microphone" : @"");
    [_renderer showNotice:microphone ? @"Recording, microphone on\nCtrl+Alt+Cmd+V stops" : @"Recording\nCtrl+Alt+Cmd+V stops" seconds:2.5];
}

// Whether the voice goes into the movie: wanted, and granted by macOS. Asked for only where the app
// carries the sentence macOS shows then: without it, asking ends the process.
- (BOOL)microphoneAllowed
{
    if (!_recordMicrophone) return NO;
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (status == AVAuthorizationStatusNotDetermined && [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"])
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {}];
    return status == AVAuthorizationStatusAuthorized;
}

- (void)endRecording
{
    __weak DeskRenderer *renderer = _renderer;
    [_renderer stopRecording:^(NSString *path) {
        if (!path) return [renderer showHUD:@"The movie could not be saved" seconds:3.5];
        NSLog(@"recording saved: %@", path);
        [renderer showHUD:[@"Saved in Movies/WMR Desk\n" stringByAppendingString:path.lastPathComponent] seconds:3.5];
    }];
}

// ---- backdrop

// 360° photos (equirectangular, any size) dropped here show up as backdrops.
static NSString *scenesFolder(void)
{
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString *folder = [support stringByAppendingPathComponent:@"WMRDesk/scenes"];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    return folder;
}

- (NSArray<NSString *> *)scenes
{
    NSMutableArray *names = [NSMutableArray array];
    NSArray *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:scenesFolder() error:nil];
    for (NSString *name in [files sortedArrayUsingSelector:@selector(compare:)])
        if ([@[@"jpg", @"jpeg", @"png", @"heic", @"tif", @"tiff"] containsObject:name.pathExtension.lowercaseString]) [names addObject:name];
    return names;
}

// name: a file of the backdrops folder, or nil for the built-in dark room.
- (void)applyScene:(NSString *)name
{
    _scene = name.length ? name : nil;
    int generation = ++_sceneGeneration;
    if (!_sceneQueue) _sceneQueue = dispatch_queue_create("wmr.desk.scene", DISPATCH_QUEUE_SERIAL);
    __weak DeskRenderer *renderer = _renderer;
    NSString *path = _scene ? [scenesFolder() stringByAppendingPathComponent:_scene] : nil;
    dispatch_async(_sceneQueue, ^{
        // Another choice was made while this one waited.
        if (generation != self->_sceneGeneration) return;
        if (!path) return [renderer setScene:NULL];
        // Decoded straight at the size the headset can show: such photos come in 16k.
        NSDictionary *options = @{(id)kCGImageSourceCreateThumbnailFromImageAlways : @YES, (id)kCGImageSourceThumbnailMaxPixelSize : @8192};
        CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
        CGImageRef image = source ? CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options) : NULL;
        if (image) [renderer setScene:image];
        else NSLog(@"cannot read the backdrop %@", path);
        if (image) CGImageRelease(image);
        if (source) CFRelease(source);
    });
}

// Returns the message to show.
- (NSString *)nextScene
{
    NSArray<NSString *> *scenes = [self scenes];
    if (!scenes.count) return @"No backdrop yet: put 360° photos in the backdrops folder";
    NSUInteger index = _scene ? [scenes indexOfObject:_scene] : NSNotFound;
    [self applyScene:index == NSNotFound ? scenes[0] : index + 1 < scenes.count ? scenes[index + 1] : nil];
    NSString *label = [_scene.stringByDeletingPathExtension stringByReplacingOccurrencesOfString:@"_" withString:@" "];
    return [@"Backdrop: " stringByAppendingString:label ?: @"dark room"];
}

// With screens all around, carrying the pointer across by hand takes too long: it joins the
// screen being looked at as soon as the mouse moves.
- (void)followGaze
{
    // A window is being carried: the pointer is held where it was.
    if (_grab >= 0) return;
    CGEventRef event = CGEventCreate(NULL);
    CGPoint pointer = CGEventGetLocation(event);
    CFRelease(event);
    double moved = hypot(pointer.x - _lastPointer.x, pointer.y - _lastPointer.y), now = CACurrentMediaTime();
    _lastPointer = pointer;
    // A jump is a warp, not the hand.
    _pointerTravel = _pointerTravel * 0.85 + (moved < 200 ? moved : 0);
    // Surfaces: the screens, then the floating windows.
    DeskHit hit = {-1, 0.5, 0.5};
    CGPoint target = CGPointZero;
    int looked = [self gazeFloat:&target], under = [self screenContaining:pointer];
    if (looked >= 0) {
        looked += kMaxScreens;
    } else if ([self gaze:&hit]) {
        looked = hit.screen;
        target = [self pointForHit:hit];
    }
    _looked = looked;
    for (int i = 0; i < kMaxFloats; i++)
        if (_shownFloats[i].on && CGRectContainsPoint(CGRectMake(_shownFloats[i].x, _shownFloats[i].y, _shownFloats[i].w, _shownFloats[i].h), pointer))
            under = kMaxScreens + i;
    if (_palette.visible) {
        // An open menu is where the pointer is wanted, and its only way out of a floating window.
        looked = _followGaze || under >= kMaxScreens ? _menuScreen : -1;
        target = _palette.entry;
        hit = {_menuScreen, 0.5, 0.5};
    } else if (!_followGaze) {
        // Even switched off: a floating window with no screen behind it is only reached, or left, by looking.
        BOOL lone = (looked >= kMaxScreens && ![self floatOverScreen:looked - kMaxScreens]) ||
                    (looked >= 0 && under >= kMaxScreens && ![self floatOverScreen:under - kMaxScreens]);
        if (!lone) looked = -1;
    }
    if (looked != _gazeScreen) {
        _gazeScreen = looked;
        _gazeSince = now;
        _gazeWanted = YES;
    }
    // Once the pointer has been where the gaze is, it may leave by hand without being called back.
    if (under == looked) _gazeWanted = NO;
    // Only once the gaze has settled well inside another surface, and never in the middle of a drag.
    if (looked < 0 || !_gazeWanted || _pointerTravel < 6 || now - _gazeSince < 0.3) return;
    if (hit.u < 0.03 || hit.u > 0.97 || hit.v < 0.03 || hit.v > 0.97) return;
    if (CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft) ||
        CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonRight))
        return;
    _lastPointer = target;
    _pointerTravel = 0;
    _gazeWanted = NO;
    CGWarpMouseCursorPosition(_lastPointer);
    CGAssociateMouseAndMouseCursorPosition(true);
    DeskSettingsUpdate(^(DeskSettings &s) { s.pointerPulse = now; });
}

// Whether a floating window hangs in front of a screen: the pointer then gets to it across its edge.
- (BOOL)floatOverScreen:(int)slot
{
    V3 origin, direction;
    DeskFloat f = _shownFloats[slot];
    if (!f.on || ![self gazeOrigin:&origin direction:&direction]) return NO;
    [_renderer floatDirection:slot yaw:&f.yaw pitch:&f.pitch];
    V3 centre = DeskFloatPoint(f, 0.5, 0.5);
    DeskHit hit;
    DeskSettings s = DeskSettingsGet();
    DeskWorkspace w = {[self screenCount], {1.6, 1.6, 1.6}, s.widthDeg, s.gapDeg, s.distance, s.curved};
    for (int i = 0; i < w.screenCount; i++) {
        CGRect b = [self boundsOfScreen:i];
        w.aspect[i] = b.size.width / b.size.height;
    }
    return DeskRayHit(w, origin, {centre.x - origin.x, centre.y - origin.y, centre.z - origin.z}, &hit);
}

// ---- menu

enum { ChordIdle, ChordWatching, ChordSpoiled, ChordGrabbing };

// Keys, buttons and wheel turns the window server has seen so far.
static uint32_t inputCount(void)
{
    const CGEventType types[] = {kCGEventKeyDown, kCGEventLeftMouseDown, kCGEventRightMouseDown, kCGEventOtherMouseDown, kCGEventScrollWheel};
    uint32_t count = 0;
    for (CGEventType type : types) count += CGEventSourceCounterForEventType(kCGEventSourceStateCombinedSessionState, type);
    return count;
}

// The counters can trail the keys by a few polls: also look for an ordinary key held right now
// (codes 54 to 63 are the modifiers).
static BOOL keyHeld(void)
{
    for (CGKeyCode code = 0; code < 128; code++)
        if ((code < 54 || code > 63) && CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState, code)) return YES;
    return NO;
}

// The menu opens on a tap of ctrl+option alone: both down, nothing else pressed, all released within
// 0.7 s. Polled, because reading the keyboard state needs no permission while watching its events does.
// On a sofa or a swivel chair the screens come round: a second and a half with all of them out of sight
// and the head at rest brings them back in front.
- (void)followMe
{
    double now = CACurrentMediaTime();
    wmr_state st;
    BOOL steady = wmr_rt_get_state(&st) == 0 && hypot(hypot(st.angular_velocity.x, st.angular_velocity.y), st.angular_velocity.z) < 0.5;
    if (!_followMe || _standby || _palette.visible || _grab >= 0 || _looked >= 0 || !steady || ![self screenCount]) {
        _awaySince = now;
        return;
    }
    if (now - _awaySince < 1.5) return;
    _awaySince = now;
    DeskSettingsUpdate(^(DeskSettings &s) { s.recenter = true; });
}

// The open menu shows through the floating windows. The renderer is told a moment late: the menu takes
// a few frames to reach the picture of its screen.
- (void)publishMenu
{
    CGRect frame = _palette.frame;
    double now = CACurrentMediaTime();
    if (CGRectIsNull(frame)) _menuSince = 0;
    else if (!_menuSince) _menuSince = now;
    if (_menuSince && now - _menuSince < 0.05) frame = CGRectNull;
    if (CGRectEqualToRect(frame, _menuShown)) return;
    _menuShown = frame;
    [_renderer setMenu:frame radius:kMenuRadius];
}

- (void)pollChord:(NSTimer *)timer
{
    [self carry];
    [self followGaze];
    [self followMe];
    [self publishMenu];
    const CGEventFlags watched = kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskCommand | kCGEventFlagMaskShift;
    CGEventFlags held = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState) & watched;
    double now = CACurrentMediaTime();
    if (_chord == ChordIdle) {
        // Counted from before the modifiers went down: a key can follow them faster than one poll.
        if (!held) {
            _chordInputs = inputCount();
            return;
        }
        _chord = ChordWatching;
        _chordSince = 0;
    }
    const CGEventFlags both = kCGEventFlagMaskControl | kCGEventFlagMaskAlternate;
    CGPoint point;
    if (_chord == ChordWatching) {
        if (inputCount() != _chordInputs || keyHeld() || (held & (kCGEventFlagMaskCommand | kCGEventFlagMaskShift))) _chord = ChordSpoiled;
        else if (held == both && !_chordSince) _chordSince = now;
        else if (!held && _chordSince && now - _chordSince < 0.7) [self command:@"menu"];
        // Held on a floating window: it is picked up, and dropped when the keys are let go.
        else if (held == both && now - _chordSince > 0.35 && _grab < 0 && !_palette.visible && [self grab:[self gazeFloat:&point]])
            _chord = ChordGrabbing;
    } else if (_chord == ChordGrabbing && (held != both || inputCount() != _chordInputs || keyHeld())) {
        // Nothing moved: it may still turn out to be a slow tap, once both keys are up.
        BOOL moved = [self endGrab];
        _chord = moved || inputCount() != _chordInputs || keyHeld() ? ChordSpoiled : ChordWatching;
    }
    if (!held) _chord = ChordIdle;
}

- (void)toggleMenu
{
    // A window picked up from the menu is dropped by the next tap.
    if (_grab >= 0) return (void)[self endGrab];
    if (_palette.visible) return [_palette close];
    if (![self screenCount]) return [_renderer showHUD:@"No virtual screen" seconds:2.5];
    DeskHit hit;
    double away;
    if ([self gaze:&hit away:&away]) {
        // Looking past the screens: the menu takes the closest spot of the closest one.
        NSString *side = hit.u < 0 ? @"on your right" : hit.u > 1 ? @"on your left" : hit.v < 0 ? @"below" : @"above";
        hit.u = fmin(fmax(hit.u, 0), 1);
        hit.v = fmin(fmax(hit.v, 0), 1);
        _menuScreen = hit.screen;
        _menuPoint = [self pointForHit:hit];
        if (away > 0.3) [_renderer showHUD:[@"The menu is " stringByAppendingString:side] seconds:2.5];
    } else {
        // Not looking at a screen, or no tracking: the menu comes where the pointer is.
        CGEventRef event = CGEventCreate(NULL);
        _menuScreen = MAX([self screenContaining:CGEventGetLocation(event)], 0);
        CFRelease(event);
        CGRect bounds = [self boundsOfScreen:_menuScreen];
        _menuPoint = CGPointMake(CGRectGetMidX(bounds), bounds.origin.y + bounds.size.height * 0.4);
    }
    _menuArea = [self areaOfScreen:_menuScreen];
    [_palette showAt:_menuPoint area:_menuArea];
}

// Tells where to turn the head for a window that is not on the menu's screen.
- (NSString *)screenHint:(NSDictionary *)window
{
    CGRect frame = NSRectToCGRect([window[@"frame"] rectValue]);
    CGPoint centre = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
    if (CGRectContainsPoint([self parkBounds], centre)) return @"floating";
    int screen = [self screenContaining:centre];
    if (screen < 0 || screen == _menuScreen) return nil;
    return @[@"centre screen", @"right screen", @"left screen"][screen];
}

- (void)chose:(NSDictionary *)item alternate:(BOOL)alternate
{
    if (item[@"command"]) return [self command:item[@"command"]];
    if (item[@"path"])
        return [NSWorkspace.sharedWorkspace openApplicationAtURL:[NSURL fileURLWithPath:item[@"path"]]
                                                   configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
    pid_t pid = [item[@"pid"] intValue];
    CGWindowID number = [item[@"number"] unsignedIntValue];
    if (alternate && number && _menuScreen < [self screenCount]) {
        // Shift: the window comes to where the menu was asked for.
        _layouts[_menuScreen] = DeskLayoutFloat;
        DeskMoveWindow(pid, number, _menuArea, _menuPoint);
    }
    DeskFocusWindow(pid, number);
}

// ---- where the user is looking

// Where the head points, in the workspace frame.
- (BOOL)gazeOrigin:(V3 *)origin direction:(V3 *)direction
{
    DeskSettings s = DeskSettingsGet();
    wmr_state st;
    if (wmr_rt_get_state(&st) != 0 && !s.fixedPose) return NO;
    M3 head = fromQuat(st.head.orientation);
    V3 position = {st.head.position.x, st.head.position.y, st.head.position.z};
    if (s.fixedPose) {
        head = mul(rotY(s.fixedYaw * M_PI / 180), mul(rotX(s.fixedPitch * M_PI / 180), rotZ(s.fixedRoll * M_PI / 180)));
        position = {0, 0, 0};
    }
    M3 toWorkspace = transpose(mul(rotY(s.yaw), rotX(s.pitch)));
    *origin = apply(toWorkspace, {position.x - s.anchorPos[0], position.y - s.anchorPos[1], position.z - s.anchorPos[2]});
    *direction = apply(toWorkspace, apply(head, {0, 0, -1}));
    return YES;
}

// The screen being looked at. With `away`, the closest one when the gaze misses them all: hit->u and
// hit->v then lie outside 0..1, by an angle of `away` radians.
- (BOOL)gaze:(DeskHit *)hit away:(double *)away
{
    V3 origin, direction;
    if (![self gazeOrigin:&origin direction:&direction]) return NO;
    DeskSettings s = DeskSettingsGet();
    DeskWorkspace w = {[self screenCount], {1.6, 1.6, 1.6}, s.widthDeg, s.gapDeg, s.distance, s.curved};
    for (int i = 0; i < w.screenCount; i++) {
        CGRect b = [self boundsOfScreen:i];
        w.aspect[i] = b.size.width / b.size.height;
    }
    return away ? DeskRayNearest(w, origin, direction, hit, away) : DeskRayHit(w, origin, direction, hit);
}

- (BOOL)gaze:(DeskHit *)hit { return [self gaze:hit away:NULL]; }

// The floating window being looked at (they hang in front of the screens), or -1.
- (int)gazeFloat:(CGPoint *)point
{
    V3 origin, direction;
    if (![self gazeOrigin:&origin direction:&direction]) return -1;
    for (int i = 0; i < kMaxFloats; i++) {
        DeskFloat f = _shownFloats[i];
        [_renderer floatDirection:i yaw:&f.yaw pitch:&f.pitch];
        double u, v;
        if (!DeskFloatHit(f, origin, direction, &u, &v)) continue;
        *point = CGPointMake(f.x + u * f.w, f.y + v * f.h);
        return i;
    }
    return -1;
}

- (CGPoint)pointForHit:(DeskHit)hit
{
    CGRect b = [self boundsOfScreen:hit.screen];
    return CGPointMake(b.origin.x + hit.u * b.size.width, b.origin.y + hit.v * b.size.height);
}

// ---- commands

- (void)installHotKeys
{
    EventTypeSpec spec = {kEventClassKeyboard, kEventHotKeyPressed};
    InstallApplicationEventHandler(&hotKeyPressed, 1, &spec, (__bridge void *)self, NULL);
    HotKey keys[] = {
        {'r', kVK_ANSI_R, false, @"recenter"}, {'m', kVK_ANSI_M, false, @"pointer"}, {'g', kVK_ANSI_G, false, @"here"},
        {'t', kVK_ANSI_T, false, @"layout"}, {'c', kVK_ANSI_C, false, @"curved"}, {'p', kVK_ANSI_P, false, @"passthrough"},
        {'h', kVK_ANSI_H, false, @"help"}, {'q', kVK_ANSI_Q, false, @"quit"}, {'z', kVK_ANSI_Z, false, @"zoom+"},
        {'x', kVK_ANSI_X, false, @"zoom-"}, {'b', kVK_ANSI_B, false, @"brighter"}, {'n', kVK_ANSI_N, false, @"dimmer"},
        {'s', kVK_ANSI_S, false, @"send"}, {'f', kVK_ANSI_F, false, @"float"}, {'v', kVK_ANSI_V, false, @"record"},
        {0, kVK_LeftArrow, false, @"left"}, {0, kVK_RightArrow, false, @"right"}, {0, kVK_UpArrow, false, @"full"},
        {0, kVK_DownArrow, false, @"centre"},
        {0, kVK_UpArrow, true, @"bigger"}, {0, kVK_DownArrow, true, @"smaller"}, {0, kVK_LeftArrow, true, @"closer"},
        {0, kVK_RightArrow, true, @"farther"},
        // The digit row keeps its position on every layout.
        {0, kVK_ANSI_1, false, @"screens:1"}, {0, kVK_ANSI_2, false, @"screens:2"}, {0, kVK_ANSI_3, false, @"screens:3"},
    };
    gHotKeyCommands = [NSMutableArray array];
    for (const HotKey &key : keys) {
        int code = key.letter ? keyCodeForChar(key.letter, key.code) : key.code;
        EventHotKeyRef ref;
        EventHotKeyID hk = {'WMRD', (UInt32)gHotKeyCommands.count};
        [gHotKeyCommands addObject:key.command];
        if (RegisterEventHotKey(code, cmdKey | optionKey | controlKey | (key.shift ? shiftKey : 0), hk, GetApplicationEventTarget(), 0, &ref) != noErr)
            NSLog(@"hot key for %@ is not available", key.command);
    }
}

- (void)installStatusItem
{
    _statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    _statusItem.button.title = @"VR";
    NSMenu *menu = [NSMenu new];
    NSMenuItem *palette = [menu addItemWithTitle:@"Windows and actions…   tap Ctrl+Alt" action:@selector(menuCommand:) keyEquivalent:@""];
    palette.target = self;
    palette.representedObject = @"menu";
    for (NSArray *section in menuSections()) {
        if (menu.numberOfItems) [menu addItem:NSMenuItem.separatorItem];
        for (NSArray *item in section) {
            NSString *title = [NSString stringWithFormat:@"%@   %@", item[0], shortcutLabel(item[2])];
            NSMenuItem *mi = [menu addItemWithTitle:title action:@selector(menuCommand:) keyEquivalent:@""];
            mi.target = self;
            mi.representedObject = item[1];
        }
    }
    _statusItem.menu = menu;
}

- (void)menuCommand:(NSMenuItem *)item { [self command:item.representedObject]; }
- (void)remoteCommand:(NSNotification *)note { [self command:note.object]; }

- (void)saveSettings
{
    // Test sources must not leave their settings behind.
    if (![self isVirtual]) return;
    DeskSettings s = DeskSettingsGet();
    [_defaults setFloat:s.widthDeg forKey:@"widthDeg"];
    [_defaults setFloat:s.distance forKey:@"distance"];
    [_defaults setBool:s.curved forKey:@"curved"];
    [_defaults setInteger:s.passthrough forKey:@"passthrough"];
    [_defaults setFloat:s.extraPredictMs forKey:@"extraPredictMs"];
    [_defaults setFloat:s.brightness forKey:@"brightness"];
    [_defaults setBool:_followGaze forKey:@"followGaze"];
    [_defaults setBool:_compass forKey:@"compass"];
    [_defaults setBool:_followMe forKey:@"followMe"];
    [_defaults setBool:_recordMicrophone forKey:@"recordMicrophone"];
    [_defaults setObject:_scene ?: @"" forKey:@"scene"];
    [_defaults setInteger:_packed ? _packedCount : [self screenCount] forKey:@"screens"];
    [_defaults setInteger:gOptions.width forKey:@"desktopWidth"];
    [_defaults setInteger:gOptions.height forKey:@"desktopHeight"];
    [_defaults setObject:@[@(_layouts[0]), @(_layouts[1]), @(_layouts[2])] forKey:@"layouts"];
}

// Placement of the focused window. Returns the message to show.
- (NSString *)windowCommand:(NSString *)name
{
    if (![self screenCount]) return @"No virtual screen";
    if (!AXIsProcessTrusted()) return @"Accessibility permission needed";
    CGRect frame;
    if (!DeskFocusedWindowFrame(&frame)) return @"No focused window";
    int screen = [self screenContaining:CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame))];
    if (screen < 0) screen = 0;

    if ([name isEqualToString:@"here"]) {
        DeskHit hit;
        if (![self gaze:&hit]) return @"Look at a screen first";
        DeskMoveFocusedWindow([self areaOfScreen:hit.screen], [self pointForHit:hit]);
        _layouts[hit.screen] = DeskLayoutFloat;
        return nil;
    }
    if ([name isEqualToString:@"layout"]) {
        _layouts[screen] = (DeskLayout)((_layouts[screen] + 1) % DeskLayoutCount);
        _tiled[screen] = nil;
        [self retile:YES];
        return [NSString stringWithFormat:@"Layout: %@", DeskLayoutName(_layouts[screen])];
    }
    if ([name isEqualToString:@"close"]) return DeskCloseFocusedWindow() ? nil : @"This window cannot be closed";
    if ([name isEqualToString:@"send"]) {
        if ([self screenCount] < 2) return @"There is only one screen";
        // Same place on the next screen; each screen keeps its own tiling.
        CGRect from = [self areaOfScreen:screen], to = [self areaOfScreen:(screen + 1) % [self screenCount]];
        DeskMoveFocusedWindow(to, CGPointMake(to.origin.x + (CGRectGetMidX(frame) - from.origin.x) * to.size.width / from.size.width,
                                              to.origin.y + (CGRectGetMidY(frame) - from.origin.y) * to.size.height / from.size.height));
        return nil;
    }

    // Placing a window by hand takes its screen out of automatic tiling.
    _layouts[screen] = DeskLayoutFloat;
    BOOL left = [name isEqualToString:@"left"], right = [name isEqualToString:@"right"];
    if (left || right) {
        // Already on that half: carry on to the next screen, landing on its near half.
        CGRect area = [self areaOfScreen:screen];
        BOOL atEdge = left ? frame.origin.x < area.origin.x + 16 : CGRectGetMaxX(frame) > CGRectGetMaxX(area) - 16;
        BOOL isHalf = frame.size.width < area.size.width * 0.6;
        int next = [self neighbourOf:screen direction:left ? -1 : 1];
        if (atEdge && isHalf && next >= 0) {
            _layouts[next] = DeskLayoutFloat;
            DeskPlaceFocusedWindow([self areaOfScreen:next], left ? DeskPlaceRight : DeskPlaceLeft);
        } else {
            DeskPlaceFocusedWindow(area, left ? DeskPlaceLeft : DeskPlaceRight);
        }
    } else {
        DeskPlaceFocusedWindow([self areaOfScreen:screen], [name isEqualToString:@"full"] ? DeskPlaceFull : DeskPlaceCentre);
    }
    return nil;
}

- (void)command:(NSString *)name
{
    if (_quitting) return;
    if ([name isEqualToString:@"quit"]) return [self quit];
    // Test hooks: "pose:yaw,pitch,roll" pins the head, "pose:live" releases it, "snapshot:/path.png" dumps a frame,
    // "stall" silences the display link to exercise the watchdog.
    if ([name hasPrefix:@"snapshot:"]) return [_renderer snapshotTo:[name substringFromIndex:9]];
    if ([name isEqualToString:@"stall"]) {
        _renderer.simulateStall = YES;
        return;
    }
    if ([name hasPrefix:@"cursor:"]) return [self setCursorMode:[name substringFromIndex:7]];
    // "drift:<deg/s>" makes the heading drift like a poor gyro, to watch the compass hold it.
    if ([name hasPrefix:@"drift:"]) return wmr_rt_debug_yaw_drift([name substringFromIndex:6].doubleValue * M_PI / 180);
    // Layering, checked on a test source: "mock:float:/image.png" hangs that image as a floating window in
    // front of the centre screen, "mock:menu:x,y,w,h" pretends the menu is open there (points of that screen).
    if ([name hasPrefix:@"mock:float:"]) {
        IOSurfaceRef surface = DeskCreateTestSurface(800, 500, [name substringFromIndex:11]);
        if (!surface) return;
        [_renderer submitSurface:surface screen:kMaxScreens];
        CFRelease(surface);
        DeskFloat floats[kMaxFloats] = {{true, 0, 0, 1.6, 1.0, DeskSettingsGet().distance * 0.92, 0, 0, 800, 500, false}};
        return [_renderer setFloats:floats park:CGRectZero];
    }
    if ([name hasPrefix:@"mock:menu:"]) {
        float x, y, w, h;
        if (sscanf([name substringFromIndex:10].UTF8String, "%f,%f,%f,%f", &x, &y, &w, &h) != 4) return;
        CGRect screen = CGRectMake(0, 0, gOptions.width, gOptions.height);
        [_renderer setScreenBounds:&screen count:1 headset:CGRectZero];
        return [_renderer setMenu:CGRectMake(x, y, w, h) radius:kMenuRadius];
    }
    if ([name isEqualToString:@"menu"]) return [self toggleMenu];
    // The menu without a keyboard: "menu:<text>" types, "menu:go" is return, "menu:bring" shift+return.
    if ([name hasPrefix:@"menu:"]) {
        NSString *text = [name substringFromIndex:5];
        if ([text isEqualToString:@"go"] || [text isEqualToString:@"bring"]) return [_palette activate:[text isEqualToString:@"bring"]];
        if ([text isEqualToString:@"?"]) return NSLog(@"%@", [_palette summary]);
        if (!_palette.visible) [self toggleMenu];
        return [_palette setQuery:text];
    }
    if ([name hasPrefix:@"pose:"]) {
        float y = 0, p = 0, r = 0;
        BOOL fixed = sscanf([name substringFromIndex:5].UTF8String, "%f,%f,%f", &y, &p, &r) == 3;
        DeskSettingsUpdate(^(DeskSettings &s) {
            s.fixedPose = fixed;
            s.fixedYaw = y; s.fixedPitch = p; s.fixedRoll = r;
        });
        return;
    }

    // Recentring makes no sense with the headset off: it switches it back on, a way out when nothing can be read in it.
    if (_standby && [name isEqualToString:@"recenter"]) [self setStandby:NO];
    // With the virtual screens put away there is nothing else to act on.
    if (_packed && ![name isEqualToString:@"wake"]) return;

    NSString *hud = nil;
    double seconds = 2.5;
    CGPoint floatPoint;
    if ([@[@"left", @"right", @"full", @"centre", @"here", @"layout", @"send", @"close"] containsObject:name]) {
        hud = [self windowCommand:name];
    } else if ([name isEqualToString:@"standby"] || [name isEqualToString:@"wake"]) {
        [self setStandby:[name isEqualToString:@"standby"]];
    } else if ([name isEqualToString:@"compass"]) {
        _compass = !_compass;
        [self updateCameras];
        hud = _compass ? @"The cameras keep the screens in place" : @"Drift correction off";
    } else if ([name isEqualToString:@"float"]) {
        hud = [self floatWindow];
    } else if ([name isEqualToString:@"unfloat"] || [name isEqualToString:@"move"]) {
        int slot = [self pickFloat];
        if (slot < 0) {
            hud = @"Look at a floating window first";
        } else if ([name isEqualToString:@"unfloat"]) {
            hud = [self unfloat:slot];
        } else if ([self grab:slot]) {
            hud = @"Turn your head or move the mouse\nTap Ctrl+Alt to drop the window";
            seconds = 4;
        }
    } else if ([name isEqualToString:@"tagalong"]) {
        int slot = [self gazeFloat:&floatPoint];
        if (slot < 0) {
            hud = @"Look at a floating window first";
        } else {
            // Let go, it stays where it is now, not where it was first hung.
            double yaw, pitch;
            if (_floats[slot].follow && [_renderer floatDirection:slot yaw:&yaw pitch:&pitch]) {
                _floats[slot].yaw = yaw;
                _floats[slot].pitch = pitch;
            }
            _floats[slot].follow = !_floats[slot].follow;
            [self saveRule:_floats[slot]];
            [self refreshFloats];
            hud = _floats[slot].follow ? @"This window follows you" : @"This window stays where it hangs";
        }
    } else if ([name isEqualToString:@"followme"]) {
        _followMe = !_followMe;
        hud = _followMe ? @"The screens follow you" : @"The screens stay in place";
    } else if (([name isEqualToString:@"bigger"] || [name isEqualToString:@"smaller"]) && [self gazeFloat:&floatPoint] >= 0) {
        // Looking at a floating window: it alone changes size.
        FloatingWindow *window = _floats[[self gazeFloat:&floatPoint]];
        window.scale = fmin(fmax(window.scale * ([name isEqualToString:@"bigger"] ? 1.15 : 1 / 1.15), 0.4), 3.0);
        [self saveRule:window];
        [self refreshFloats];
        hud = [NSString stringWithFormat:@"Floating window %.0f %%", window.scale * 100];
    } else if ([name isEqualToString:@"scene"]) {
        hud = [self nextScene];
    } else if ([name hasPrefix:@"scene:"]) {
        NSString *wanted = [name substringFromIndex:6];
        [self applyScene:[[self scenes] containsObject:wanted] ? wanted : nil];
    } else if ([name isEqualToString:@"scenes-folder"]) {
        [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:scenesFolder()]];
    } else if ([name isEqualToString:@"record"]) {
        [self toggleRecording];
    } else if ([name isEqualToString:@"microphone"]) {
        _recordMicrophone = !_recordMicrophone;
        hud = !_recordMicrophone ? @"Recordings without the microphone"
              : [self microphoneAllowed] ? @"Recordings with the microphone" : @"Allow the microphone in System Settings first";
    } else if ([name isEqualToString:@"recordings-folder"]) {
        [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:recordingsFolder()]];
    } else if ([name isEqualToString:@"follow"]) {
        _followGaze = !_followGaze;
        hud = _followGaze ? @"The pointer follows the gaze" : @"The pointer stays where it is";
    } else if ([name isEqualToString:@"pointer"]) {
        DeskHit hit;
        if (![self screenCount]) hud = @"No virtual screen";
        else if ([self gazeFloat:&floatPoint] < 0 && ![self gaze:&hit]) hud = @"Look at a screen or a floating window first";
        else {
            // The floating windows hang in front of the screens.
            CGWarpMouseCursorPosition([self gazeFloat:&floatPoint] >= 0 ? floatPoint : [self pointForHit:hit]);
            CGAssociateMouseAndMouseCursorPosition(true);
        }
        DeskSettingsUpdate(^(DeskSettings &s) { s.pointerPulse = CACurrentMediaTime(); });
    } else if ([name hasPrefix:@"screens:"]) {
        int count = MIN(MAX([name substringFromIndex:8].intValue, 1), kMaxScreens);
        if (![self isVirtual]) hud = @"No virtual screen";
        else if (count != [self screenCount]) {
            [self applyScreenCount:count];
            hud = [self screenCount] == 1 ? @"One screen" : [NSString stringWithFormat:@"%d screens", [self screenCount]];
        }
    } else if ([name isEqualToString:@"zoom+"] || [name isEqualToString:@"zoom-"]) {
        // Smaller desktop, bigger text. Sizes off the list snap to the nearest step.
        int index = 0;
        for (int i = 0; i < kDeskSizeCount; i++)
            if (abs(kDeskSizes[i][0] - gOptions.width) < abs(kDeskSizes[index][0] - gOptions.width)) index = i;
        index = MIN(MAX(index + ([name isEqualToString:@"zoom+"] ? -1 : 1), 0), kDeskSizeCount - 1);
        if (![self isVirtual]) hud = @"No virtual screen";
        else if (kDeskSizes[index][0] != gOptions.width) {
            gOptions.width = kDeskSizes[index][0];
            gOptions.height = kDeskSizes[index][1];
            [self applyDesktopSize];
        }
        if ([self isVirtual]) hud = [NSString stringWithFormat:@"Desktop %d × %d", gOptions.width, gOptions.height];
    } else {
        __block NSString *message = nil;
        BOOL passthroughWas = DeskSettingsGet().passthrough != 0;
        DeskSettingsUpdate(^(DeskSettings &s) {
            if ([name isEqualToString:@"recenter"]) {
                s.recenter = true;
                message = @"Recentered";
            } else if ([name isEqualToString:@"bigger"] || [name isEqualToString:@"smaller"]) {
                s.widthDeg = fminf(fmaxf(s.widthDeg + ([name isEqualToString:@"bigger"] ? 5 : -5), 30), s.curved ? 115 : 110);
                message = [NSString stringWithFormat:@"Screen width %.0f°", s.widthDeg];
            } else if ([name isEqualToString:@"closer"] || [name isEqualToString:@"farther"]) {
                s.distance = fminf(fmaxf(s.distance * ([name isEqualToString:@"closer"] ? 0.85f : 1 / 0.85f), 0.5f), 12);
                message = [NSString stringWithFormat:@"Distance %.1f m", s.distance];
            } else if ([name isEqualToString:@"curved"]) {
                s.curved = !s.curved;
                message = s.curved ? @"Curved screens" : @"Flat screens";
            } else if ([name isEqualToString:@"passthrough"]) {
                s.passthrough = (s.passthrough + 1) % 3;
                message = @[@"Cameras off", @"Cameras: below the screens", @"Cameras: everywhere"][s.passthrough];
            } else if ([name isEqualToString:@"brighter"] || [name isEqualToString:@"dimmer"]) {
                float step = [name isEqualToString:@"brighter"] ? 0.1f : -0.1f;
                s.brightness = fminf(fmaxf(roundf((s.brightness + step) * 10) / 10, 0.3f), 1);
                message = [NSString stringWithFormat:@"Brightness %.0f %%", s.brightness * 100];
            } else if ([name isEqualToString:@"predict+"] || [name isEqualToString:@"predict-"]) {
                s.extraPredictMs = fminf(fmaxf(s.extraPredictMs + ([name isEqualToString:@"predict+"] ? 2 : -2), -10), 60);
                message = [NSString stringWithFormat:@"Prediction +%.0f ms", s.extraPredictMs];
            }
        });
        hud = message;
        if ([name isEqualToString:@"help"]) {
            hud = kHelpText;
            seconds = 10;
        }
        if ((DeskSettingsGet().passthrough != 0) != passthroughWas) [self updateCameras];
    }
    if (hud) [_renderer showHUD:hud seconds:seconds];
    [self saveSettings];
}

// ---- housekeeping

- (void)tick:(NSTimer *)timer
{
    if (_quitting) return;
    _ticks++;
    [self refreshFloats];
    if (_ticks % 4 == 0) [self applyRules];
    if (_sweepWanted || _ticks % 4 == 0) [self sweepWindows:NO];
    [self retile:NO];
    // macOS sometimes has the last word on the arrangement: put ours back.
    // Not for ever: every attempt freezes the pointer for a moment.
    if ([self screenCount] && !_standby && CACurrentMediaTime() > _fluxUntil && ![self layoutSettled] && _arrangeFailures < 3) {
        NSLog(@"display arrangement lost: restoring it");
        _fluxUntil = CACurrentMediaTime() + 15;
        if ([DeskVirtualDisplay arrange:_screens headset:_headset park:_park]) _arrangeFailures = 0;
        else if (++_arrangeFailures == 3) NSLog(@"the display arrangement cannot be restored: waiting for the displays to change");
        [self publishScreens];
    }
    // A monitor plugged in while the headset sleeps takes the desktop over.
    if (_standby && !_packed && [self screenCount] && CACurrentMediaTime() > _fluxUntil && [self monitor]) {
        [self saveScreensLayout];
        [self packScreens];
    }
    wmr_state st;
    int tracking = wmr_rt_get_state(&st);
    DeskSettings s = DeskSettingsGet();
    // A trace of what the compass does in real use, to judge it afterwards.
    if (_compass && _ticks % 120 == 0)
        NSLog(@"compass: %.1f deg taken out, last match %.2f, %.0f %% mapped", st.compass_offset_deg, st.compass_quality, st.compass_coverage * 100);
    // The gyro bias, measured while the headset rests, is kept for the next run.
    if (tracking == 0 && st.resting && _ticks % 20 == 0) {
        wmr_vec3 b = st.gyro_bias;
        NSArray<NSNumber *> *saved = [_defaults arrayForKey:@"gyroBias"];
        if (saved.count != 3 || fabs(saved[0].floatValue - b.x) + fabs(saved[1].floatValue - b.y) + fabs(saved[2].floatValue - b.z) > 2e-4)
            [_defaults setObject:@[@(b.x), @(b.y), @(b.z)] forKey:@"gyroBias"];
    }
    // The runtime reconnects by itself (sleep, USB hiccup): just tell the user meanwhile.
    _lostTicks = tracking == 0 ? 0 : _lostTicks + 1;
    if (_lostTicks > 2 && _lostTicks % 6 == 3) [_renderer showHUD:@"Head tracking lost: check the headset USB cable" seconds:3];
    if (tracking == 0 && _wasLost) DeskSettingsUpdate(^(DeskSettings &g) { g.recenter = true; });
    _wasLost = _lostTicks > 2;

    // A camera stream that died (USB error, sleep) is restarted while passthrough is on.
    _cameraStall = (!_standby && (s.passthrough || _compass) && st.cam_hz < 1) ? _cameraStall + 1 : 0;
    if (_cameraStall > 6) {
        _cameraStall = 0;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            wmr_rt_cameras_enable(0);
            wmr_rt_cameras_enable(1);
        });
    }

    // Left where it lies, the headset is switched off: after two minutes, ten when its sensor still feels
    // a head (a stand may cover it), half a minute when it feels none and a monitor waits for the desktop.
    // It is judged on its tilt, which neither drifts nor minds a shaking desk: 8 degrees away from where
    // it lay means it was picked up, and switches it back on.
    V3 up = apply(transpose(fromQuat(st.head.orientation)), {0, 1, 0});
    double tilted = acos(fmax(-1, fmin(1, up.x * _restUp.x + up.y * _restUp.y + up.z * _restUp.z))) * 180 / M_PI;
    BOOL put = tracking == 0 && tilted < 3 && (st.worn != 1 || st.resting);
    // The presence sensor may tell first that the headset is being worn again.
    BOOL putOn = _standby && st.worn == 1 && _standbyWorn != 1;
    _standbyWorn = st.worn;
    if (putOn || (_standby && _wakeArmed && tracking == 0 && tilted > 8)) {
        [self setStandby:NO];
    } else if (!_standby || !_wakeArmed) {
        _restTicks = put ? _restTicks + 1 : 0;
        if (!put) _restUp = up;
        // Switched off by hand while still held: wait until it has been put down.
        if (_standby && _restTicks >= 6) _wakeArmed = YES;
        if (!_standby && _restTicks > (st.worn == 1 ? 1200 : st.worn == 0 && [self monitor] ? 60 : 240)) [self setStandby:YES];
    }

    // The panel may sleep once the headset has been left alone for a while: unplugged, taken off,
    // or lying still as long as the presence sensor has not spoken.
    BOOL unused = tracking != 0 || st.worn == 0 || (st.worn < 0 && st.resting);
    _offTicks = unused ? _offTicks + 1 : 0;
    if (_offTicks > 600 && _awake) {
        IOPMAssertionRelease(_awake);
        _awake = 0;
    } else if (_offTicks == 0 && !_awake) {
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionLevelOn, CFSTR("wmr_desk"), &_awake);
    }

    // Putting the headset on: wake the panel, face the screens and remind the shortcuts.
    if (st.worn == 1 && _lastWorn != 1) {
        IOPMAssertionID activity;
        IOPMAssertionDeclareUserActivity(CFSTR("wmr_desk: headset put on"), kIOPMUserActiveLocal, &activity);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            DeskSettingsUpdate(^(DeskSettings &g) { g.recenter = true; });
            [self->_renderer showHUD:@"Tap Ctrl+Alt for the menu" seconds:4];
        });
    }
    _lastWorn = st.worn;

    DeskStats fs = [_renderer stats];
    wmr_quat q = st.head.orientation;
    double fx = -2 * (q.x * q.z + q.y * q.w), fy = -2 * (q.y * q.z - q.x * q.w), fz = -(1 - 2 * (q.x * q.x + q.y * q.y));
    DeskHit hit = {-1, 0, 0};
    if ([self screenCount]) [self gaze:&hit];
    NSString *status = [NSString stringWithFormat:
        @"{\"render_fps\":%.1f,\"render_worst_ms\":%.1f,\"cpu_worst_ms\":%.1f,\"guard_worst_ms\":%.1f,\"fps\":%.1f,\"worst_ms\":%.1f,"
        @"\"dropped\":%d,\"gpu_ms\":%.2f,\"capture_fps\":%.1f,\"predict_ms\":%.1f,\"latency_ms\":%.1f,\"target_error_ms\":%.1f,"
        @"\"tracking\":%d,\"worn\":%d,\"resting\":%d,\"imu_hz\":%.0f,\"cam_hz\":%.0f,\"head_yaw\":%.1f,\"head_pitch\":%.1f,"
        @"\"width_deg\":%.0f,\"distance\":%.2f,\"curved\":%d,\"passthrough\":%d,\"anchor_yaw\":%.1f,\"anchor_pitch\":%.1f,"
        @"\"brightness\":%.1f,\"cursor\":\"%s\",\"awake\":%d,\"compass\":[%.2f,%.2f,%.2f],\"gyro_bias\":[%.3f,%.3f,%.3f],\"standby\":%d,\"temperature\":%.1f,"
        @"\"screens\":%d,\"desktop\":\"%dx%d\",\"layouts\":[%d,%d,%d],\"gaze\":[%d,%.2f,%.2f],\"recording\":%d,\"source\":\"%@\",\"uptime\":%.0f}\n",
        fs.renderFps, fs.renderWorstMs, fs.cpuWorstMs, fs.guardWorstMs, fs.fps, fs.worstMs, fs.dropped, fs.gpuMs, fs.captureFps,
        fs.predictMs, fs.latencyMs, fs.targetErrorMs, tracking == 0, st.worn, st.resting, st.imu_hz, st.cam_hz,
        atan2(-fx, -fz) * 180 / M_PI, asin(fmax(-1, fmin(1, fy))) * 180 / M_PI, s.widthDeg, s.distance, s.curved, s.passthrough,
        s.yaw * 180 / M_PI, s.pitch * 180 / M_PI, s.brightness, _drawCursor ? "drawn" : "captured", _awake != 0, st.compass_offset_deg,
        st.compass_quality, st.compass_coverage, st.gyro_bias.x * 180 / M_PI, st.gyro_bias.y * 180 / M_PI, st.gyro_bias.z * 180 / M_PI,
        _standby, st.temperature, s.screenCount,
        gOptions.width, gOptions.height, _layouts[0], _layouts[1], _layouts[2],
        hit.screen, hit.u, hit.v, _renderer.recording, gOptions.source, CACurrentMediaTime() - _started];
    [status writeToFile:@(kStatusPath) atomically:YES encoding:NSUTF8StringEncoding error:nil];
    if (gOptions.stats) fputs(status.UTF8String, stderr);

    if (gOptions.duration > 0 && CACurrentMediaTime() - _started > gOptions.duration) [self quit];
}

- (void)quit
{
    if (_quitting) return;
    _quitting = YES;
    [_timer invalidate];
    [_cursorTimer invalidate];
    [_chordTimer invalidate];
    [_palette close];
    [_probeCapture stop];
    [_mainCapture stop];
    for (DeskCapture *capture in _captures) [capture stop];
    // A movie in the making is closed properly first.
    __block BOOL saved = !_renderer.recording;
    [_renderer stopRecording:^(NSString *path) { saved = YES; }];
    for (int i = 0; i < 60 && !saved; i++) [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    [_renderer stop];
    [_window orderOut:nil];
    if (_standby) {
        // The desktop must find the panel again when the virtual displays go.
        enableDisplay(_headset, true);
        for (int i = 0; i < 100 && !CGDisplayIsOnline(_headset); i++) [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        unlink(kStandbyPath);
    }
    if (_screens.count) {
        // Windows of the side screens would end up off screen: gather them on the main one first.
        // The floating ones as well.
        if (gOptions.moveWindows) DeskGatherWindows(@[[self desktops].firstObject], CGRectNull, [self boundsOfScreen:0]);
        // Releasing the displays hands the desktop back to the monitor, or to the headset panel.
        [_screens removeAllObjects];
        _park = nil;
        CGDirectDisplayID monitor = [self monitor];
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:monitor ? 2.5 : 1.0]];
        if (monitor) {
            // Nothing goes back to the panel then: the monitor finds its windows where it left them, and
            // what macOS put off it joins them.
            CGRect to = CGDisplayBounds(monitor);
            if (gOptions.moveWindows) {
                DeskRestoreWindows(_monitorLayout, CGPointMake(to.origin.x - _monitorOrigin.x, to.origin.y - _monitorOrigin.y));
                DeskGatherWindows(@[[NSValue valueWithRect:NSRectFromCGRect(to)]], CGRectNull, to);
            }
        } else if (_savedWindows.count && CGDisplayIsOnline(_headset)) {
            DeskRestoreWindows(_savedWindows, CGDisplayBounds(_headset).origin);
        }
    }
    wmr_rt_shutdown();
    if (_awake) IOPMAssertionRelease(_awake);
    unlink(kStatusPath);
    NSLog(@"stopped");
    exit(_exitCode);
}

@end

// Run through LaunchServices so that macOS answers for the installed app, not for the shell.
// With `prompt`, the app also shows up in the privacy panes.
static int permissions(BOOL prompt)
{
    BOOL screen = CGPreflightScreenCaptureAccess();
    if (!screen && prompt) CGRequestScreenCaptureAccess();
    BOOL ax = AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @(prompt)});
    const char *missing = prompt ? "requested" : "missing";
    printf("screen recording: %s, accessibility: %s\n", screen ? "granted" : missing, ax ? "granted" : missing);
    // The prompts belong to this process: stay around while they are on screen.
    if (prompt && (!screen || !ax)) [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:20]];
    return screen && ax ? 0 : 1;
}

// Runs a system tool, found through PATH. Returns its exit status.
static int run(NSString *tool, NSArray<NSString *> *arguments, BOOL quiet)
{
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
    task.arguments = [@[tool] arrayByAddingObjectsFromArray:arguments];
    if (quiet) task.standardOutput = task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return -1;
    [task waitUntilExit];
    return task.terminationStatus;
}

// Starts the app at every login, as soon as the headset is plugged in: a LaunchAgent of the current
// user that runs this very binary. launchd retries while the headset is unplugged; a clean quit
// (exit 0) stays quit.
static int installAgent(void)
{
    NSString *label = kDefaultsSuite, *binary = NSBundle.mainBundle.executablePath.stringByResolvingSymlinksInPath;
    NSString *folder = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents"];
    NSString *plist = [folder stringByAppendingPathComponent:[label stringByAppendingPathExtension:@"plist"]];
    NSString *domain = [NSString stringWithFormat:@"gui/%d", getuid()], *service = [domain stringByAppendingPathComponent:label];
    NSDictionary *agent = @{
        @"Label" : label,
        @"ProgramArguments" : @[binary, @"--agent"],
        @"AssociatedBundleIdentifiers" : label,
        @"RunAtLoad" : @YES,
        @"KeepAlive" : @{@"SuccessfulExit" : @NO},
        @"ThrottleInterval" : @15,
        @"ProcessType" : @"Interactive",
        @"LimitLoadToSessionType" : @"Aqua",
        @"StandardErrorPath" : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/wmr_desk.log"],
    };
    // Loaded again only when it changed: macOS announces a new background item every time.
    BOOL current = [[NSDictionary dictionaryWithContentsOfFile:plist] isEqualToDictionary:agent] && run(@"launchctl", @[@"print", service], YES) == 0;
    if (current) {
        // Quit earlier, it stays quit until the next login: start it again.
        run(@"launchctl", @[@"kickstart", service], YES);
    } else {
        run(@"launchctl", @[@"bootout", service], YES);
        [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
        if (![agent writeToFile:plist atomically:YES] || run(@"launchctl", @[@"bootstrap", domain, plist], NO) != 0) {
            fprintf(stderr, "the login agent could not be installed (%s)\n", plist.UTF8String);
            return 1;
        }
    }
    // Asked through LaunchServices: the privacy prompts then name the app, not the shell.
    NSString *bundle = binary.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
    if ([bundle.pathExtension isEqualToString:@"app"]) run(@"open", @[@"-n", bundle, @"--args", @"--request-permissions"], NO);
    printf("WMR Desk starts at every login, as soon as the headset is plugged in.\n");
    return 0;
}

// A small app that sends one command, to put on a Stream Deck key ("System > Open"), and the image
// for that key. `target` is the wmr_desk binary it will call.
static int makeButton(NSString *name, NSString *command, NSString *symbol, NSString *folder, NSString *target)
{
    NSString *app = [folder stringByAppendingPathComponent:[NSString stringWithFormat:@"VR %@.app", name]];
    NSString *macos = [app stringByAppendingPathComponent:@"Contents/MacOS"], *run = [macos stringByAppendingPathComponent:@"run"];
    [NSFileManager.defaultManager createDirectoryAtPath:macos withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *script = [NSString stringWithFormat:@"#!/bin/sh\nexec \"%@\" ctl %@\n", target, command];
    BOOL ok = [script writeToFile:run atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions : @0755} ofItemAtPath:run error:nil];
    NSDictionary *info = @{@"CFBundleExecutable" : @"run", @"CFBundleIdentifier" : [@"io.github.wmr-explorer.button." stringByAppendingString:command],
                           @"CFBundleName" : name, @"CFBundlePackageType" : @"APPL", @"LSUIElement" : @YES};
    ok &= [info writeToFile:[app stringByAppendingPathComponent:@"Contents/Info.plist"] atomically:YES];

    const int size = 144;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:size pixelsHigh:size bitsPerSample:8 samplesPerPixel:4
                                                                      hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [[NSColor colorWithRed:0.07 green:0.09 blue:0.14 alpha:1] setFill];
    NSRectFill(NSMakeRect(0, 0, size, size));
    NSImageSymbolConfiguration *config = [NSImageSymbolConfiguration configurationWithPointSize:58 weight:NSFontWeightRegular];
    NSImage *glyph = [[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil] imageWithSymbolConfiguration:config];
    if (glyph) {
        // Symbols are templates: coloured through their own shape.
        NSImage *tinted = [NSImage imageWithSize:glyph.size flipped:NO drawingHandler:^BOOL(NSRect rect) {
            [glyph drawInRect:rect];
            [[NSColor colorWithRed:0.45 green:0.85 blue:1 alpha:1] set];
            NSRectFillUsingOperation(rect, NSCompositingOperationSourceIn);
            return YES;
        }];
        [tinted drawInRect:NSMakeRect((size - glyph.size.width) / 2, 46 + (76 - glyph.size.height) / 2, glyph.size.width, glyph.size.height)];
    }
    NSMutableParagraphStyle *centred = [NSMutableParagraphStyle new];
    centred.alignment = NSTextAlignmentCenter;
    [name drawInRect:NSMakeRect(0, 10, size, 28) withAttributes:@{NSFontAttributeName : [NSFont systemFontOfSize:20 weight:NSFontWeightSemibold],
                                                                  NSForegroundColorAttributeName : NSColor.whiteColor,
                                                                  NSParagraphStyleAttributeName : centred}];
    [NSGraphicsContext restoreGraphicsState];
    NSString *png = [folder stringByAppendingPathComponent:[NSString stringWithFormat:@"VR %@.png", name]];
    ok &= [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:png atomically:YES];
    return ok ? 0 : 1;
}

static int sendCommand(const char *command)
{
    if (!strcmp(command, "status")) {
        NSString *status = [NSString stringWithContentsOfFile:@(kStatusPath) encoding:NSUTF8StringEncoding error:nil];
        if (!status) { fprintf(stderr, "wmr_desk is not running\n"); return 1; }
        fputs(status.UTF8String, stdout);
        return 0;
    }
    [NSDistributedNotificationCenter.defaultCenter postNotificationName:kCommandNotification object:@(command) userInfo:nil
                                                    deliverImmediately:YES];
    // Give the notification server a moment before the process goes away.
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
    return 0;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc >= 3 && !strcmp(argv[1], "ctl")) return sendCommand(argv[2]);
        if (argc >= 2 && !strcmp(argv[1], "--request-permissions")) return permissions(YES);
        if (argc >= 2 && !strcmp(argv[1], "--check-permissions")) return permissions(NO);
        if (argc >= 2 && !strcmp(argv[1], "--install-agent")) return installAgent();
        if (argc >= 7 && !strcmp(argv[1], "--make-button"))
            return makeButton([@(argv[2]) stringByReplacingOccurrencesOfString:@"_" withString:@" "], @(argv[3]), @(argv[4]), @(argv[5]), @(argv[6]));

        // What the user last chose, then the command line on top.
        DeskSettings initial;
        NSUserDefaults *defaults = deskDefaults();
        if ([defaults objectForKey:@"widthDeg"]) initial.widthDeg = fminf(fmaxf([defaults floatForKey:@"widthDeg"], 30), 115);
        if ([defaults objectForKey:@"distance"]) initial.distance = fminf(fmaxf([defaults floatForKey:@"distance"], 0.5f), 12);
        if ([defaults objectForKey:@"curved"]) initial.curved = [defaults boolForKey:@"curved"];
        if ([defaults objectForKey:@"passthrough"]) initial.passthrough = (int)[defaults integerForKey:@"passthrough"] % 3;
        if ([defaults objectForKey:@"extraPredictMs"]) initial.extraPredictMs = [defaults floatForKey:@"extraPredictMs"];
        if ([defaults objectForKey:@"brightness"]) initial.brightness = fminf(fmaxf([defaults floatForKey:@"brightness"], 0.3f), 1);
        if ([defaults objectForKey:@"screens"]) initial.screenCount = (int)[defaults integerForKey:@"screens"];
        if ([defaults integerForKey:@"desktopWidth"] >= 800 && [defaults integerForKey:@"desktopHeight"] >= 500) {
            gOptions.width = (int)[defaults integerForKey:@"desktopWidth"];
            gOptions.height = (int)[defaults integerForKey:@"desktopHeight"];
        }

        for (int i = 1; i < argc; i++) {
            NSString *a = @(argv[i]);
            const char *v = i + 1 < argc ? argv[i + 1] : NULL;
            if ([a isEqualToString:@"--res"] && v && sscanf(v, "%dx%d", &gOptions.width, &gOptions.height) == 2) i++;
            else if ([a isEqualToString:@"--screens"] && v) { initial.screenCount = atoi(v); i++; }
            else if ([a isEqualToString:@"--lowdpi"]) gOptions.hiDPI = false;
            else if ([a isEqualToString:@"--source"] && v) { gOptions.source = @(v); i++; }
            else if ([a isEqualToString:@"--width-deg"] && v) { initial.widthDeg = atof(v); i++; }
            else if ([a isEqualToString:@"--distance"] && v) { initial.distance = atof(v); i++; }
            else if ([a isEqualToString:@"--flat"]) initial.curved = false;
            else if ([a isEqualToString:@"--passthrough"] && v) { initial.passthrough = atoi(v); i++; }
            else if ([a isEqualToString:@"--passthrough-depth"] && v) { initial.passthroughDepth = atof(v); i++; }
            else if ([a isEqualToString:@"--predict-ms"] && v) { initial.extraPredictMs = atof(v); i++; }
            else if ([a isEqualToString:@"--ipd"] && v) { gOptions.ipdMm = atof(v); i++; }
            else if ([a isEqualToString:@"--keep-windows"]) gOptions.moveWindows = false;
            else if ([a isEqualToString:@"--cursor"] && v) { gOptions.cursor = @(v); i++; }
            else if ([a isEqualToString:@"--pose"] && v &&
                     sscanf(v, "%f,%f,%f", &initial.fixedYaw, &initial.fixedPitch, &initial.fixedRoll) == 3) { initial.fixedPose = true; i++; }
            else if ([a isEqualToString:@"--duration"] && v) { gOptions.duration = atof(v); i++; }
            else if ([a isEqualToString:@"--stats"]) gOptions.stats = true;
            else if ([a isEqualToString:@"--blocking-loop"]) gOptions.blockingLoop = true;
            else if ([a isEqualToString:@"--latency-probe"]) gOptions.latencyProbe = true;
            else if ([a isEqualToString:@"--agent"]) gOptions.agent = true;
            else { usage(); return [a isEqualToString:@"--help"] ? 0 : 2; }
        }
        initial.screenCount = MIN(MAX(initial.screenCount, 1), kMaxScreens);

        int lock = open(kLockPath, O_CREAT | O_RDWR, 0600);
        if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB) != 0) {
            fprintf(stderr, "wmr_desk is already running\n");
            // launchd restarts the agent on failure: an instance started by hand is not one.
            return gOptions.agent ? 0 : 1;
        }
        // Checked before touching the headset: launchd retries until the permission is granted.
        BOOL captures = [gOptions.source isEqualToString:@"virtual"] || [gOptions.source isEqualToString:@"main"];
        if (captures && !CGPreflightScreenCaptureAccess()) {
            CGRequestScreenCaptureAccess();
            fprintf(stderr, "Screen Recording permission is missing: grant it in System Settings > Privacy & Security\n");
            return 1;
        }

        if (wmr_rt_init_flags(initial.passthrough ? WMR_RT_CAMERAS : 0) != 0) return 1;
        // The gyro bias measured by an earlier run: worn from the start, the headset never rests to measure it.
        NSArray<NSNumber *> *bias = [defaults arrayForKey:@"gyroBias"];
        if (bias.count == 3 && fabs(bias[0].doubleValue) < 0.05 && fabs(bias[1].doubleValue) < 0.05 && fabs(bias[2].doubleValue) < 0.05)
            wmr_rt_set_gyro_bias((wmr_vec3){bias[0].floatValue, bias[1].floatValue, bias[2].floatValue});
        if (gOptions.ipdMm > 0) initial.ipdScale = (float)(gOptions.ipdMm / 1000.0 / wmr_rt_calib()->ipd);
        DeskSettingsUpdate(^(DeskSettings &s) { s = initial; });

        NSApplication *app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        DeskApp *delegate = [DeskApp new];
        app.delegate = delegate;

        dispatch_source_t sources[2];
        int signals[2] = {SIGINT, SIGTERM};
        for (int i = 0; i < 2; i++) {
            signal(signals[i], SIG_IGN);
            sources[i] = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, signals[i], 0, dispatch_get_main_queue());
            dispatch_source_set_event_handler(sources[i], ^{ [delegate command:@"quit"]; });
            dispatch_resume(sources[i]);
        }
        [app run];
    }
    return 0;
}
