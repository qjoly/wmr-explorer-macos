// desk.h — shared declarations of the VR desktop app.
#pragma once

#import <AppKit/AppKit.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

#include "geometry.h"
#include "wmr_rt.h"

// Live settings, changed from the main thread and read by the render thread.
struct DeskSettings {
    float widthDeg = 95;       // angular width of each virtual screen
    float gapDeg = 2;          // angle left between two screens
    float distance = 2.0f;     // m
    bool curved = true;
    int screenCount = 2;       // 1 to kMaxScreens
    int passthrough = 1;       // 0 off, 1 below the horizon (keyboard), 2 everywhere
    float passthroughDepth = 0.6f;
    float extraPredictMs = 12; // scan-out and panel latency past the vsync
    float ipdScale = 1.0f;
    float lodScale = 0.8f;     // <1 sharpens the desktop sampling
    float brightness = 1.0f;   // perceived level, 0.3 to 1
    float sceneGain = 0.45f;   // the backdrop photo is dimmed so that the screens stand out
    float floorY = -1.2f;
    bool recenter = true;      // request, cleared by the renderer
    double pointerPulse = 0;   // time of the last "where is my pointer" request
    // workspace anchor, written by the renderer on recenter
    float yaw = 0, pitch = 0;
    float anchorPos[3] = {0, 0, 0};
    // test override of the head pose (degrees)
    bool fixedPose = false;
    float fixedYaw = 0, fixedPitch = 0, fixedRoll = 0;
};

struct DeskStats {
    double renderFps;      // frames drawn per second
    double renderWorstMs;  // longest gap between two draws in the last window
    double cpuWorstMs;     // longest time spent preparing one frame on the render thread
    double guardWorstMs;   // longest pointer check
    double fps;            // presented frames per second
    double worstMs;        // longest gap between two presented frames in the last window
    int dropped;           // frames presented later than planned
    double gpuMs;
    double captureFps;
    double predictMs;      // prediction horizon in use
    double latencyMs;      // from the start of a frame's rendering to its presentation
    double targetErrorMs;  // actual presentation time minus the planned one
};

DeskSettings DeskSettingsGet(void);
void DeskSettingsUpdate(void (^block)(DeskSettings &s));

// ---- renderer.mm
@interface DeskRenderer : NSObject
@property(readonly) CAMetalLayer *layer;
// Skip the display link and pace on drawable availability (set before start).
@property BOOL blockingLoop;
// Called on the main thread when rendering stalled although the session is unlocked.
@property(copy) void (^stallHandler)(void);
// Test hook: kills the display link once, as if macOS had stopped calling it.
@property BOOL simulateStall;
// The panel is switched off: nothing is drawn and the watchdog stands down.
@property BOOL paused;
// Stamp every frame with its number so probeSurface: can measure the display latency.
@property BOOL latencyProbe;
- (void)probeSurface:(IOSurfaceRef)surface displayTime:(double)displayTime;
- (instancetype)initWithCalib:(const wmr_calib *)calib;
- (void)start;
- (void)stop;
// Latest frame of a desktop; may be called from any thread.
- (void)submitSurface:(IOSurfaceRef)surface screen:(int)index;
// Desktops in global display coordinates. The pointer is kept on them and off the headset panel.
- (void)setScreenBounds:(const CGRect *)bounds count:(int)count headset:(CGRect)headset;
// Pointer image drawn over the desktops at its live position (the captures then leave the pointer out).
// hotSpot is in points from the top left of the image; scale enlarges the whole pointer.
- (void)setCursorImage:(NSImage *)image hotSpot:(CGPoint)hotSpot scale:(double)scale;
@property BOOL cursorHidden;
// The watchdog leaves a sleeping panel alone.
@property CGDirectDisplayID panel;
// Equirectangular photo shown around the screens; NULL brings the built-in room back. Any thread.
- (void)setScene:(CGImageRef)image;
// The kMaxFloats floating windows (their pictures come as surfaces kMaxScreens and up), and the
// display they live on: there the pointer is kept inside them.
- (void)setFloats:(const DeskFloat *)floats park:(CGRect)park;
// Where a floating window that tags along is right now; NO for the ones that stay put.
- (BOOL)floatDirection:(int)index yaw:(double *)yaw pitch:(double *)pitch;
// Moving a floating window: once grabbed it keeps its place in the view as the head turns, a nudge
// shifts it (radians), and dropping hangs it where it is and tells where (NO when none was held).
- (void)grabFloat:(int)index;
- (void)nudgeGrab:(double)yaw pitch:(double)pitch;
- (BOOL)dropFloat:(double *)yaw pitch:(double *)pitch;
// The open menu, in global display coordinates (CGRectNull: closed): there its screen shows through
// the floating windows hanging in front of it.
- (void)setMenu:(CGRect)frame radius:(double)radius;
- (void)showHUD:(NSString *)text seconds:(double)seconds;
// The same, for what concerns the wearer alone: left out of a recording.
- (void)showNotice:(NSString *)text seconds:(double)seconds;
// Records what the headset shows into an H.264 movie: one flat 1920x1080 view from between the eyes,
// 30 pictures a second, with the sound of the Mac and, when asked, the microphone. NO when the movie
// cannot be written. `done` gets the path once it is complete, nil when nothing could be saved.
- (BOOL)startRecording:(NSString *)path microphone:(BOOL)microphone;
- (void)stopRecording:(void (^)(NSString *path))done;
@property(readonly) BOOL recording;
// Writes the next rendered panel image (both eyes, as sent to the headset) to a PNG.
- (void)snapshotTo:(NSString *)path;
- (DeskStats)stats;
@end

// ---- recorder.mm
// One picture of a movie being recorded: drawn into `texture`, then handed back.
@interface DeskRecorderFrame : NSObject
@property(strong) id<MTLTexture> texture;
@end

// Writes pictures drawn with Metal to an H.264 movie, with the sound the Mac plays meanwhile and, when
// asked, the default microphone mixed in.
@interface DeskRecorder : NSObject
@property(readonly) NSString *path;
- (instancetype)initWithDevice:(id<MTLDevice>)device path:(NSString *)path width:(int)width height:(int)height fps:(int)fps
                    microphone:(BOOL)microphone;
// nil before the movie has started and while the encoder is behind: that picture is skipped.
- (DeskRecorderFrame *)nextFrame;
// Once the picture is drawn; `time` in seconds on the host clock (CACurrentMediaTime).
- (void)append:(DeskRecorderFrame *)frame at:(double)time;
// `done` runs on the main thread when the movie is complete, or could not be written.
- (void)finish:(void (^)(BOOL saved))done;
@end

// ---- palette.mm
static const double kMenuRadius = 16; // corners of the menu panel, in points

// The menu: windows and actions in one list, filtered as you type.
@interface DeskPalette : NSObject
// actions: (title, command, shortcut) triplets; a fourth element keeps the menu open after the
// action, for the ones that are repeated. `choose` receives a DeskListWindows entry or the chosen
// command under @"command"; `alternate` tells shift was held.
- (instancetype)initWithActions:(NSArray<NSArray *> *)actions choose:(void (^)(NSDictionary *item, BOOL alternate))choose;
// Optional note shown at the right of a window row, such as the screen it is on.
@property(copy) NSString * (^windowHint)(NSDictionary *window);
@property(readonly) BOOL visible;
// Where the panel is, in global display coordinates; CGRectNull while closed.
@property(readonly) CGRect frame;
// Where the pointer lands when it joins the menu: on the search field, clear of the rows.
@property(readonly) CGPoint entry;
// point: where the user looks, in global display coordinates; area: usable part of that display.
- (void)showAt:(CGPoint)point area:(CGRect)area;
- (void)close;
// What the keyboard does, for automation: type a query, press return.
- (void)setQuery:(NSString *)query;
- (void)activate:(BOOL)alternate;
// One line describing what is shown and selected (testing).
- (NSString *)summary;
@end

// ---- testsource.mm
// Synthetic desktop for tests: a labelled grid, or the image at `path` when given.
IOSurfaceRef DeskCreateTestSurface(int width, int height, NSString *path);

// ---- capture.mm
@interface DeskCapture : NSObject
// Whether the stream includes the pointer (default YES); set before starting.
@property BOOL showsCursor;
// Captures a display at its native pixel size. excludeSelf hides this app's own windows.
// displayTime is when the frame reached the display, on the CACurrentMediaTime clock.
- (void)startDisplay:(CGDirectDisplayID)display excludeSelf:(BOOL)excludeSelf fps:(int)fps
             handler:(void (^)(IOSurfaceRef surface, double displayTime))handler;
// Captures one window, wherever it is and whatever covers it, at its current size.
- (void)startWindow:(CGWindowID)window fps:(int)fps handler:(void (^)(IOSurfaceRef surface, double displayTime))handler;
// Called once when the captured window no longer exists.
@property(copy) void (^lost)(void);
- (void)stop;
@property(readonly) BOOL running;
@end

// ---- vdisplay.mm
@interface DeskVirtualDisplay : NSObject
@property(readonly) CGDirectDisplayID displayID;
// serial tells the displays apart: macOS remembers its settings per display.
- (instancetype)initWithWidth:(int)width height:(int)height hiDPI:(BOOL)hiDPI refresh:(double)hz serial:(unsigned)serial;
// Desktop size in points; applied by the next arrange.
- (void)setWidth:(int)width height:(int)height;
// Lays the screens out in a row (0 centre and main, 1 right, 2 left) and parks the headset panel at a
// corner; `park`, the display of the floating windows, goes to the opposite corner (may be nil).
+ (BOOL)arrange:(NSArray<DeskVirtualDisplay *> *)screens headset:(CGDirectDisplayID)headset park:(DeskVirtualDisplay *)park;
@end

// Desktop sizes every virtual display offers, in points, smallest (biggest text) first.
extern const int kDeskSizes[][2];
extern const int kDeskSizeCount;

// Finds the headset panel among the online displays (0 if absent).
CGDirectDisplayID DeskFindHeadsetDisplay(const wmr_calib *calib);
NSScreen *DeskScreenForDisplay(CGDirectDisplayID display);

// ---- windows.mm (Accessibility)
// Window numbers of the ordinary app windows centred on a display area (cheap, no Accessibility calls).
// onScreenOnly leaves out minimised windows and the ones on other Spaces.
NSArray<NSNumber *> *DeskWindowsOnDisplay(CGRect bounds, BOOL onScreenOnly);
// Window numbers of the windows that show on none of the desktops, or just a sliver: on the headset
// panel, or left behind by a display that went away (cheap, no Accessibility calls).
NSArray<NSNumber *> *DeskStrandedWindows(NSArray<NSValue *> *desktops);
// Brings them onto `to`; returns what is needed to put back the ones that sat on `panel`.
NSArray *DeskGatherWindows(NSArray<NSValue *> *desktops, CGRect panel, CGRect to);
// `origin` is where the display the windows came from sits now.
void DeskRestoreWindows(NSArray *saved, CGPoint origin);
// The windows centred on those areas with their frames, for DeskRestoreWindows (origin 0, 0) to put
// them back after the displays have come and gone.
NSArray *DeskSaveLayout(NSArray<NSValue *> *areas);

typedef NS_ENUM(int, DeskLayout) { DeskLayoutFloat, DeskLayoutTall, DeskLayoutGrid, DeskLayoutMonocle, DeskLayoutCount };
typedef NS_ENUM(int, DeskPlacement) { DeskPlaceLeft, DeskPlaceRight, DeskPlaceFull, DeskPlaceCentre };

NSString *DeskLayoutName(DeskLayout layout);
// Frame of the focused window, in global display coordinates.
BOOL DeskFocusedWindowFrame(CGRect *frame);
// Which window that is.
BOOL DeskFocusedWindow(pid_t *pid, CGWindowID *number);
// Current frame of any window, straight from the window server (NO once it is closed).
BOOL DeskWindowFrame(CGWindowID number, CGRect *frame);
// `area` is the usable part of a display (no menu bar, no Dock).
BOOL DeskPlaceFocusedWindow(CGRect area, DeskPlacement placement);
// Presses the close button of the focused window.
BOOL DeskCloseFocusedWindow(void);
// Keeps the window size when it fits, and centres it on `point`.
BOOL DeskMoveFocusedWindow(CGRect area, CGPoint point);
BOOL DeskMoveWindow(pid_t pid, CGWindowID number, CGRect area, CGPoint point);
// Windows on screen, most recently used first (number, pid, app, title, frame), then the running
// apps that show none (pid, app): theirs are minimised, hidden or closed.
NSArray<NSDictionary *> *DeskListWindows(void);
// Brings a window to the front and gives it the keyboard; number 0 opens the app as the Dock would.
void DeskFocusWindow(pid_t pid, CGWindowID number);
// Arranges the windows of a display; the focused one becomes the master. Returns how many were placed.
int DeskTile(CGRect bounds, CGRect area, DeskLayout layout);
