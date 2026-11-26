// windows.mm — moving and tiling other apps' windows through the Accessibility API.
// Frames are in global display coordinates (origin at the top left of the main display).
#import "desk.h"

#import <ApplicationServices/ApplicationServices.h>

// Private, but the only way to match an Accessibility window with its window server number.
extern "C" AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *window);

static const CGFloat kGap = 6;

static BOOL axGetFrame(AXUIElementRef window, CGRect *frame)
{
    CFTypeRef pos = NULL, size = NULL;
    BOOL ok = AXUIElementCopyAttributeValue(window, kAXPositionAttribute, &pos) == kAXErrorSuccess &&
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute, &size) == kAXErrorSuccess &&
              AXValueGetValue((AXValueRef)pos, kAXValueTypeCGPoint, &frame->origin) &&
              AXValueGetValue((AXValueRef)size, kAXValueTypeCGSize, &frame->size);
    if (pos) CFRelease(pos);
    if (size) CFRelease(size);
    return ok;
}

static void axSetFrame(AXUIElementRef window, CGRect frame)
{
    AXValueRef pos = AXValueCreate(kAXValueTypeCGPoint, &frame.origin);
    AXValueRef size = AXValueCreate(kAXValueTypeCGSize, &frame.size);
    // Size, position, size: some apps clamp the size to the display they are leaving.
    AXUIElementSetAttributeValue(window, kAXSizeAttribute, size);
    AXUIElementSetAttributeValue(window, kAXPositionAttribute, pos);
    AXUIElementSetAttributeValue(window, kAXSizeAttribute, size);
    CFRelease(pos);
    CFRelease(size);
}

static BOOL axFlag(AXUIElementRef window, CFStringRef attribute)
{
    CFTypeRef value = NULL;
    BOOL set = AXUIElementCopyAttributeValue(window, attribute, &value) == kAXErrorSuccess && value && CFBooleanGetValue((CFBooleanRef)value);
    if (value) CFRelease(value);
    return set;
}

// Desktop, menu bar and widgets also show up as windows: only real, visible ones qualify.
static BOOL axIsMovable(AXUIElementRef window)
{
    CFTypeRef subrole = NULL;
    BOOL ok = AXUIElementCopyAttributeValue(window, kAXSubroleAttribute, &subrole) == kAXErrorSuccess && subrole &&
              (CFEqual(subrole, kAXStandardWindowSubrole) || CFEqual(subrole, kAXDialogSubrole) ||
               CFEqual(subrole, kAXFloatingWindowSubrole) || CFEqual(subrole, kAXSystemDialogSubrole));
    if (subrole) CFRelease(subrole);
    return ok && !axFlag(window, CFSTR("AXFullScreen"));
}

static BOOL centreInside(CGRect frame, CGRect area)
{
    return CGRectContainsPoint(area, CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame)));
}

// Calls `block` for every window of every app; stop by returning NO.
static void eachWindow(BOOL (^block)(AXUIElementRef window))
{
    for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
        if (app.processIdentifier == getpid() || app.activationPolicy == NSApplicationActivationPolicyProhibited) continue;
        AXUIElementRef axApp = AXUIElementCreateApplication(app.processIdentifier);
        AXUIElementSetMessagingTimeout(axApp, 0.3f);
        CFTypeRef windows = NULL;
        BOOL more = YES;
        if (AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute, &windows) == kAXErrorSuccess && windows)
            for (id item in (__bridge NSArray *)windows)
                if (!(more = block((__bridge AXUIElementRef)item))) break;
        if (windows) CFRelease(windows);
        CFRelease(axApp);
        if (!more) return;
    }
}

static BOOL trusted(void)
{
    if (AXIsProcessTrusted()) return YES;
    static BOOL warned;
    if (!warned) NSLog(@"no Accessibility permission: windows cannot be moved");
    warned = YES;
    return NO;
}

// ---- keeping windows on the desktops

// A window that shows only a sliver on the desktops is as good as lost: macOS leaves 40 points
// in sight when the display under a window goes away.
static BOOL stranded(CGRect frame, NSArray<NSValue *> *desktops)
{
    for (NSValue *desktop in desktops) {
        CGRect seen = CGRectIntersection(frame, NSRectToCGRect(desktop.rectValue));
        if (seen.size.width >= MIN(100, frame.size.width) && seen.size.height >= MIN(60, frame.size.height)) return NO;
    }
    return YES;
}

NSArray<NSNumber *> *DeskStrandedWindows(NSArray<NSValue *> *desktops)
{
    NSMutableArray *found = [NSMutableArray array];
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    for (NSDictionary *info in windows) {
        if ([info[(id)kCGWindowLayer] intValue] != 0 || [info[(id)kCGWindowOwnerPID] intValue] == getpid()) continue;
        CGRect frame;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(id)kCGWindowBounds], &frame)) continue;
        if (frame.size.width < 60 || frame.size.height < 60) continue;
        if (stranded(frame, desktops)) [found addObject:info[(id)kCGWindowNumber]];
    }
    return found;
}

NSArray<NSNumber *> *DeskWindowsOnDisplay(CGRect bounds, BOOL onScreenOnly)
{
    NSMutableArray *found = [NSMutableArray array];
    CGWindowListOption scope = onScreenOnly ? kCGWindowListOptionOnScreenOnly : kCGWindowListOptionAll;
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(scope | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    for (NSDictionary *info in windows) {
        // Layer 0 holds ordinary app windows; menu bar extras and overlays live above.
        if ([info[(id)kCGWindowLayer] intValue] != 0 || [info[(id)kCGWindowOwnerPID] intValue] == getpid()) continue;
        CGRect frame;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(id)kCGWindowBounds], &frame)) continue;
        if (frame.size.width < 60 || frame.size.height < 60) continue;
        if (centreInside(frame, bounds)) [found addObject:info[(id)kCGWindowNumber]];
    }
    return found;
}

NSArray *DeskGatherWindows(NSArray<NSValue *> *desktops, CGRect panel, CGRect to)
{
    NSMutableArray *saved = [NSMutableArray array];
    if (!trusted()) return saved;
    const CGFloat menuBar = 30, margin = 8;
    CGRect area = CGRectMake(to.origin.x + margin, to.origin.y + menuBar, to.size.width - 2 * margin, to.size.height - menuBar - margin);
    __block int moved = 0;
    eachWindow(^BOOL(AXUIElementRef window) {
        CGRect frame, now;
        if (!axGetFrame(window, &frame) || !stranded(frame, desktops) || !axIsMovable(window)) return YES;
        BOOL onPanel = centreInside(frame, panel);
        // Shrink what does not fit; from the panel keep the relative placement, otherwise move as little as possible.
        CGRect target = frame;
        target.size.width = MIN(frame.size.width, area.size.width);
        target.size.height = MIN(frame.size.height, area.size.height);
        if (onPanel) {
            CGFloat rx = (CGRectGetMidX(frame) - panel.origin.x) / panel.size.width;
            CGFloat ry = (CGRectGetMidY(frame) - panel.origin.y) / panel.size.height;
            target.origin.x = area.origin.x + rx * area.size.width - target.size.width / 2;
            target.origin.y = area.origin.y + ry * area.size.height - target.size.height / 2;
        }
        target.origin.x = MIN(MAX(target.origin.x, area.origin.x), CGRectGetMaxX(area) - target.size.width);
        target.origin.y = MIN(MAX(target.origin.y, area.origin.y), CGRectGetMaxY(area) - target.size.height);
        axSetFrame(window, target);
        // Pinned windows ignore the request.
        if (axGetFrame(window, &now) && stranded(now, desktops)) return YES;
        moved++;
        // Only what sat on the panel goes back there on quit.
        if (onPanel) {
            CGRect relative = CGRectOffset(frame, -panel.origin.x, -panel.origin.y);
            [saved addObject:@{@"window" : (__bridge id)window, @"frame" : [NSValue valueWithRect:NSRectFromCGRect(relative)]}];
        }
        return YES;
    });
    if (moved) NSLog(@"brought %d windows back onto the desktop (%lu from the headset panel)", moved, (unsigned long)saved.count);
    return saved;
}

NSArray *DeskSaveLayout(NSArray<NSValue *> *areas)
{
    NSMutableArray *saved = [NSMutableArray array];
    if (!trusted()) return saved;
    eachWindow(^BOOL(AXUIElementRef window) {
        CGRect frame;
        if (!axGetFrame(window, &frame) || !axIsMovable(window)) return YES;
        for (NSValue *area in areas) {
            if (!centreInside(frame, NSRectToCGRect(area.rectValue))) continue;
            [saved addObject:@{@"window" : (__bridge id)window, @"frame" : [NSValue valueWithRect:NSRectFromCGRect(frame)]}];
            break;
        }
        return YES;
    });
    return saved;
}

void DeskRestoreWindows(NSArray *saved, CGPoint origin)
{
    for (NSDictionary *entry in saved) {
        CGRect frame = NSRectToCGRect([entry[@"frame"] rectValue]);
        axSetFrame((__bridge AXUIElementRef)entry[@"window"], CGRectOffset(frame, origin.x, origin.y));
    }
}

// ---- listing and focusing

NSArray<NSDictionary *> *DeskListWindows(void)
{
    NSMutableArray *found = [NSMutableArray array];
    NSMutableSet *shown = [NSMutableSet set];
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    for (NSDictionary *info in windows) {
        NSNumber *pid = info[(id)kCGWindowOwnerPID];
        if ([info[(id)kCGWindowLayer] intValue] != 0 || pid.intValue == getpid()) continue;
        CGRect frame;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(id)kCGWindowBounds], &frame)) continue;
        if (frame.size.width < 120 || frame.size.height < 80 || [info[(id)kCGWindowAlpha] doubleValue] < 0.05) continue;
        [shown addObject:pid];
        [found addObject:@{@"number" : info[(id)kCGWindowNumber], @"pid" : pid, @"app" : info[(id)kCGWindowOwnerName] ?: @"",
                           @"title" : info[(id)kCGWindowName] ?: @"", @"frame" : [NSValue valueWithRect:NSRectFromCGRect(frame)]}];
    }
    // Minimised, hidden or closed to the menu bar: the app itself stands for its windows, as in the Dock.
    for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications)
        if (app.activationPolicy == NSApplicationActivationPolicyRegular && ![shown containsObject:@(app.processIdentifier)])
            [found addObject:@{@"pid" : @(app.processIdentifier), @"app" : app.localizedName ?: @"", @"title" : @""}];
    return found;
}

static AXUIElementRef copyWindow(pid_t pid, CGWindowID number)
{
    if (!trusted()) return NULL;
    AXUIElementRef app = AXUIElementCreateApplication(pid), match = NULL;
    AXUIElementSetMessagingTimeout(app, 0.5f);
    CFTypeRef windows = NULL;
    if (AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &windows) == kAXErrorSuccess && windows) {
        for (id item in (__bridge NSArray *)windows) {
            CGWindowID found = 0;
            if (_AXUIElementGetWindow((__bridge AXUIElementRef)item, &found) != kAXErrorSuccess || found != number) continue;
            match = (AXUIElementRef)CFRetain((__bridge CFTypeRef)item);
            break;
        }
        CFRelease(windows);
    }
    CFRelease(app);
    return match;
}

void DeskFocusWindow(pid_t pid, CGWindowID number)
{
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    AXUIElementRef window = number ? copyWindow(pid, number) : NULL;
    if (window) {
        AXUIElementPerformAction(window, kAXRaiseAction);
        AXUIElementSetAttributeValue(window, kAXMainAttribute, kCFBooleanTrue);
        CFRelease(window);
        [app activateWithOptions:0];
    } else if (number || !app.bundleURL) {
        // Without Accessibility the app still comes forward, with the window it last used.
        [app activateWithOptions:0];
    } else {
        // No window in sight: opening the app again brings one back, as a click in the Dock does.
        [NSWorkspace.sharedWorkspace openApplicationAtURL:app.bundleURL configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
    }
}

// ---- tiling

NSString *DeskLayoutName(DeskLayout layout)
{
    return @[@"free", @"master and stack", @"grid", @"one at a time"][layout];
}

static AXUIElementRef copyFocusedWindow(void)
{
    if (!trusted()) return NULL;
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (!front || front.processIdentifier == getpid()) return NULL;
    AXUIElementRef app = AXUIElementCreateApplication(front.processIdentifier);
    AXUIElementSetMessagingTimeout(app, 0.3f);
    CFTypeRef window = NULL;
    AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &window);
    CFRelease(app);
    return (AXUIElementRef)window;
}

BOOL DeskFocusedWindowFrame(CGRect *frame)
{
    AXUIElementRef window = copyFocusedWindow();
    if (!window) return NO;
    BOOL ok = axGetFrame(window, frame);
    CFRelease(window);
    return ok;
}

BOOL DeskFocusedWindow(pid_t *pid, CGWindowID *number)
{
    AXUIElementRef window = copyFocusedWindow();
    if (!window) return NO;
    BOOL ok = AXUIElementGetPid(window, pid) == kAXErrorSuccess && _AXUIElementGetWindow(window, number) == kAXErrorSuccess;
    CFRelease(window);
    return ok;
}

BOOL DeskWindowFrame(CGWindowID number, CGRect *frame)
{
    NSArray *info = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, number));
    return info.count && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[0][(id)kCGWindowBounds], frame);
}

BOOL DeskPlaceFocusedWindow(CGRect area, DeskPlacement placement)
{
    AXUIElementRef window = copyFocusedWindow();
    if (!window) return NO;
    CGRect inner = CGRectInset(area, kGap, kGap), frame = inner;
    CGFloat half = (inner.size.width - kGap) / 2;
    if (placement == DeskPlaceLeft) frame.size.width = half;
    if (placement == DeskPlaceRight) frame = CGRectMake(CGRectGetMaxX(inner) - half, inner.origin.y, half, inner.size.height);
    if (placement == DeskPlaceCentre) frame = CGRectInset(inner, inner.size.width * 0.15, inner.size.height * 0.1);
    axSetFrame(window, frame);
    CFRelease(window);
    return YES;
}

// Takes ownership of `window`.
static BOOL centreOn(AXUIElementRef window, CGRect area, CGPoint point)
{
    CGRect frame;
    if (!window) return NO;
    BOOL ok = axGetFrame(window, &frame);
    if (ok) {
        CGRect inner = CGRectInset(area, kGap, kGap);
        frame.size.width = MIN(frame.size.width, inner.size.width);
        frame.size.height = MIN(frame.size.height, inner.size.height);
        frame.origin.x = MIN(MAX(point.x - frame.size.width / 2, inner.origin.x), CGRectGetMaxX(inner) - frame.size.width);
        frame.origin.y = MIN(MAX(point.y - frame.size.height / 2, inner.origin.y), CGRectGetMaxY(inner) - frame.size.height);
        axSetFrame(window, frame);
    }
    CFRelease(window);
    return ok;
}

BOOL DeskCloseFocusedWindow(void)
{
    AXUIElementRef window = copyFocusedWindow();
    if (!window) return NO;
    CFTypeRef button = NULL;
    BOOL ok = AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute, &button) == kAXErrorSuccess && button &&
              AXUIElementPerformAction((AXUIElementRef)button, kAXPressAction) == kAXErrorSuccess;
    if (button) CFRelease(button);
    CFRelease(window);
    return ok;
}

BOOL DeskMoveFocusedWindow(CGRect area, CGPoint point) { return centreOn(copyFocusedWindow(), area, point); }
BOOL DeskMoveWindow(pid_t pid, CGWindowID number, CGRect area, CGPoint point) { return centreOn(copyWindow(pid, number), area, point); }

int DeskTile(CGRect bounds, CGRect area, DeskLayout layout)
{
    if (layout == DeskLayoutFloat || !trusted()) return 0;
    // Front-to-back order of what is on screen now: the frontmost window becomes the master.
    NSMutableDictionary<NSNumber *, NSNumber *> *depth = [NSMutableDictionary dictionary];
    NSArray *onScreen = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    for (NSDictionary *info in onScreen)
        if ([info[(id)kCGWindowLayer] intValue] == 0) depth[info[(id)kCGWindowNumber]] = @(depth.count);

    NSMutableArray *windows = [NSMutableArray array];
    eachWindow(^BOOL(AXUIElementRef window) {
        CGRect frame;
        CGWindowID number = 0;
        if (!axGetFrame(window, &frame) || !centreInside(frame, bounds) || !axIsMovable(window)) return YES;
        if (axFlag(window, kAXMinimizedAttribute) || _AXUIElementGetWindow(window, &number) != kAXErrorSuccess || !depth[@(number)]) return YES;
        [windows addObject:@{@"window" : (__bridge id)window, @"depth" : depth[@(number)]}];
        return YES;
    });
    [windows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"depth"] compare:b[@"depth"]]; }];

    int n = (int)windows.count;
    CGRect inner = CGRectInset(area, kGap, kGap);
    for (int i = 0; i < n; i++) {
        CGRect frame = inner;
        if (layout == DeskLayoutTall && n > 1) {
            CGFloat master = floor((inner.size.width - kGap) * 0.56);
            if (i == 0) {
                frame.size.width = master;
            } else {
                CGFloat h = (inner.size.height - kGap * (n - 2)) / (n - 1);
                frame = CGRectMake(inner.origin.x + master + kGap, inner.origin.y + (i - 1) * (h + kGap), inner.size.width - master - kGap, h);
            }
        } else if (layout == DeskLayoutGrid && n > 1) {
            int cols = (int)ceil(sqrt((double)n)), rows = (n + cols - 1) / cols;
            CGFloat w = (inner.size.width - kGap * (cols - 1)) / cols, h = (inner.size.height - kGap * (rows - 1)) / rows;
            frame = CGRectMake(inner.origin.x + (i % cols) * (w + kGap), inner.origin.y + (i / cols) * (h + kGap), w, h);
        }
        axSetFrame((__bridge AXUIElementRef)windows[i][@"window"], frame);
    }
    return n;
}
