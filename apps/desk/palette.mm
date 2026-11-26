// palette.mm — the ctrl+option menu: windows and actions in one list, filtered as you type.
// A non-activating panel: it takes the keyboard without taking the front app's place.
#import "desk.h"

static const CGFloat kWidth = 700, kRow = 40, kField = 58, kFooter = 30;
static const NSInteger kMaxRows = 9;

static NSColor *white(CGFloat alpha) { return [NSColor colorWithWhite:1 alpha:alpha]; }

// How well `text` answers one typed word: 0 starts with it, 1 a word starts with it, 2 contains it, -1 no match.
static int rank(NSString *text, NSString *word)
{
    NSRange found = [text rangeOfString:word options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch];
    if (found.location == NSNotFound) return -1;
    if (found.location == 0) return 0;
    return [NSCharacterSet.alphanumericCharacterSet characterIsMember:[text characterAtIndex:found.location - 1]] ? 2 : 1;
}

// Apps that can be launched: the usual folders and their subfolders, one level down.
static NSArray<NSDictionary *> *installedApps(void)
{
    NSMutableArray *found = [NSMutableArray array];
    NSMutableSet *names = [NSMutableSet setWithObject:@"WMRDesk"];
    NSFileManager *files = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *folders = [@[@"/Applications", @"/System/Applications", [@"~/Applications" stringByExpandingTildeInPath]] mutableCopy];
    for (NSUInteger i = 0; i < folders.count; i++) {
        for (NSString *entry in [files contentsOfDirectoryAtPath:folders[i] error:nil]) {
            NSString *path = [folders[i] stringByAppendingPathComponent:entry];
            BOOL isFolder = NO;
            if (![entry.pathExtension isEqualToString:@"app"]) {
                if (i < 3 && [files fileExistsAtPath:path isDirectory:&isFolder] && isFolder) [folders addObject:path];
                continue;
            }
            NSString *name = [files displayNameAtPath:path];
            if ([name hasSuffix:@".app"]) name = [name substringToIndex:name.length - 4];
            if ([names containsObject:name]) continue;
            [names addObject:name];
            [found addObject:@{@"title" : name, @"path" : path, @"hint" : @"launch", @"text" : name}];
        }
    }
    return found;
}

@interface PalettePanel : NSPanel
@end
@implementation PalettePanel
- (BOOL)canBecomeKeyWindow { return YES; }
@end

@interface PaletteRowView : NSTableRowView
@end
@implementation PaletteRowView
// Same highlight whether or not the table has the keyboard (the search field keeps it).
- (void)drawSelectionInRect:(NSRect)dirtyRect
{
    [[NSColor.controlAccentColor colorWithAlphaComponent:0.9] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 8, 2) xRadius:9 yRadius:9] fill];
}
@end

@interface PaletteCell : NSView
@property(readonly) NSImageView *icon;
@property(readonly) NSTextField *title, *hint;
@end
@implementation PaletteCell
- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    _icon = [[NSImageView alloc] initWithFrame:NSMakeRect(22, 6, 28, 28)];
    _icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    _title = [NSTextField labelWithString:@""];
    _title.frame = NSMakeRect(62, 9, frame.size.width - 62 - 216, 22);
    _title.autoresizingMask = NSViewWidthSizable;
    _hint = [NSTextField labelWithString:@""];
    _hint.frame = NSMakeRect(frame.size.width - 208, 10, 186, 20);
    _hint.autoresizingMask = NSViewMinXMargin;
    _hint.alignment = NSTextAlignmentRight;
    _hint.font = [NSFont systemFontOfSize:14];
    _hint.textColor = white(0.55);
    for (NSView *view in @[_icon, _title, _hint]) [self addSubview:view];
    return self;
}
@end

@interface PaletteTable : NSTableView
@property(copy) void (^clicked)(void);
@end
@implementation PaletteTable {
    NSTrackingArea *_hover;
}
- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if (_hover) [self removeTrackingArea:_hover];
    _hover = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseMoved | NSTrackingActiveAlways | NSTrackingInVisibleRect
                                            owner:self userInfo:nil];
    [self addTrackingArea:_hover];
}
- (void)pick:(NSEvent *)event
{
    NSInteger row = [self rowAtPoint:[self convertPoint:event.locationInWindow fromView:nil]];
    if (row >= 0 && row != self.selectedRow) [self selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
}
- (void)mouseMoved:(NSEvent *)event { [self pick:event]; }
- (void)mouseDown:(NSEvent *)event
{
    [self pick:event];
    if (self.clicked) self.clicked();
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
@end

@interface DeskPalette () <NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate>
@end

@implementation DeskPalette {
    PalettePanel *_panel;
    NSTextField *_field;
    PaletteTable *_table;
    NSArray<NSArray *> *_actions;
    // _all: windows, running apps, actions; _launchable: installed apps that are not running, offered once something is typed.
    NSArray<NSDictionary *> *_all, *_shown, *_installed, *_launchable;
    double _installedAt;
    NSUInteger _windowCount;
    void (^_choose)(NSDictionary *, BOOL);
}

- (instancetype)initWithActions:(NSArray<NSArray *> *)actions choose:(void (^)(NSDictionary *, BOOL))choose
{
    self = [super init];
    _actions = actions;
    _choose = [choose copy];

    NSRect frame = NSMakeRect(0, 0, kWidth, kField + kRow + kFooter);
    _panel = [[PalettePanel alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                               backing:NSBackingStoreBuffered defer:NO];
    _panel.level = NSPopUpMenuWindowLevel;
    _panel.opaque = NO;
    _panel.backgroundColor = NSColor.clearColor;
    _panel.hasShadow = YES;
    _panel.hidesOnDeactivate = NO;
    _panel.animationBehavior = NSWindowAnimationBehaviorNone;
    _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary |
                                NSWindowCollectionBehaviorTransient | NSWindowCollectionBehaviorIgnoresCycle;
    _panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _panel.delegate = self;

    NSView *root = _panel.contentView;
    root.wantsLayer = YES;
    root.layer.cornerRadius = kMenuRadius;
    root.layer.masksToBounds = YES;
    root.layer.backgroundColor = [NSColor colorWithWhite:0.09 alpha:0.97].CGColor;
    root.layer.borderWidth = 1;
    root.layer.borderColor = white(0.16).CGColor;

    NSFont *big = [NSFont systemFontOfSize:24];
    _field = [[NSTextField alloc] initWithFrame:NSMakeRect(22, NSHeight(frame) - 46, kWidth - 44, 32)];
    _field.autoresizingMask = NSViewMinYMargin | NSViewWidthSizable;
    _field.bezeled = NO;
    _field.drawsBackground = NO;
    _field.focusRingType = NSFocusRingTypeNone;
    _field.font = big;
    _field.textColor = NSColor.whiteColor;
    _field.cell.usesSingleLineMode = YES;
    _field.cell.scrollable = YES;
    _field.placeholderAttributedString =
        [[NSAttributedString alloc] initWithString:@"Windows and actions" attributes:@{NSFontAttributeName : big, NSForegroundColorAttributeName : white(0.35)}];
    _field.delegate = self;

    NSView *line = [[NSView alloc] initWithFrame:NSMakeRect(0, NSHeight(frame) - kField, kWidth, 1)];
    line.autoresizingMask = NSViewMinYMargin | NSViewWidthSizable;
    line.wantsLayer = YES;
    line.layer.backgroundColor = white(0.12).CGColor;

    _table = [[PaletteTable alloc] initWithFrame:NSZeroRect];
    NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:@"item"];
    column.width = kWidth;
    [_table addTableColumn:column];
    _table.headerView = nil;
    _table.rowHeight = kRow;
    _table.intercellSpacing = NSZeroSize;
    _table.backgroundColor = NSColor.clearColor;
    _table.style = NSTableViewStylePlain;
    _table.refusesFirstResponder = YES;
    _table.dataSource = self;
    _table.delegate = self;
    __weak DeskPalette *weakSelf = self;
    _table.clicked = ^{ [weakSelf activate:(NSEvent.modifierFlags & NSEventModifierFlagShift) != 0]; };
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, kFooter, kWidth, kRow)];
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    scroll.drawsBackground = NO;
    scroll.documentView = _table;

    NSTextField *footer = [NSTextField labelWithString:@"Enter select      Shift+Enter bring the window here      Esc close"];
    footer.frame = NSMakeRect(22, 8, kWidth - 44, 16);
    footer.autoresizingMask = NSViewMaxYMargin | NSViewWidthSizable;
    footer.font = [NSFont systemFontOfSize:12];
    footer.textColor = white(0.45);

    for (NSView *view in @[_field, line, scroll, footer]) [root addSubview:view];
    [self indexApps];
    return self;
}

- (void)indexApps
{
    _installedAt = CACurrentMediaTime();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray *apps = installedApps();
        dispatch_async(dispatch_get_main_queue(), ^{ self->_installed = apps; });
    });
}

- (BOOL)visible { return _panel.isVisible; }

- (CGRect)frame
{
    if (!_panel.isVisible) return CGRectNull;
    NSRect frame = _panel.frame;
    return CGRectMake(frame.origin.x, NSScreen.screens.firstObject.frame.size.height - NSMaxY(frame), frame.size.width, frame.size.height);
}

- (CGPoint)entry
{
    CGRect frame = self.frame;
    return CGPointMake(CGRectGetMidX(frame), CGRectGetMinY(frame) + kField / 2);
}

- (void)showAt:(CGPoint)point area:(CGRect)area
{
    NSMutableArray *all = [NSMutableArray array];
    NSArray<NSDictionary *> *windows = DeskListWindows();
    for (NSDictionary *window in windows) {
        NSMutableDictionary *item = [window mutableCopy];
        item[@"text"] = [NSString stringWithFormat:@"%@ %@", window[@"app"], window[@"title"]];
        item[@"hint"] = window[@"number"] ? (self.windowHint ? self.windowHint(window) : nil) : @"open";
        [all addObject:item];
    }
    _windowCount = windows.count;
    for (NSArray *action in _actions)
        [all addObject:@{@"title" : action[0], @"command" : action[1], @"hint" : action[2], @"text" : action[0], @"stays" : @(action.count > 3)}];
    _all = all;
    NSMutableSet *running = [NSMutableSet set];
    for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications)
        if (app.bundleURL) [running addObject:app.bundleURL.path];
    _launchable = [_installed filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *app, NSDictionary *bindings) {
        return ![running containsObject:app[@"path"]];
    }]];
    if (CACurrentMediaTime() - _installedAt > 300) [self indexApps];
    _field.stringValue = @"";

    // The first rows sit where the user looks; room is kept for the longest list below.
    CGFloat tallest = kField + kMaxRows * kRow + kFooter;
    CGFloat x = MIN(MAX(point.x - kWidth / 2, CGRectGetMinX(area) + 12), CGRectGetMaxX(area) - kWidth - 12);
    CGFloat top = MIN(MAX(point.y - 80, CGRectGetMinY(area) + 12), CGRectGetMaxY(area) - tallest - 12);
    // Global coordinates start at the top left of the main display, Cocoa's at its bottom left.
    CGFloat mainHeight = NSScreen.screens.firstObject.frame.size.height;
    [_panel setFrame:NSMakeRect(x, mainHeight - top - NSHeight(_panel.frame), kWidth, NSHeight(_panel.frame)) display:NO];
    [self refilter];
    [_panel orderFrontRegardless];
    [_panel makeKeyWindow];
    [_panel makeFirstResponder:_field];
}

- (void)close { [_panel orderOut:nil]; }

- (void)windowDidResignKey:(NSNotification *)note { [self close]; }

- (void)setQuery:(NSString *)query
{
    _field.stringValue = query;
    [self refilter];
}

- (void)refilter
{
    NSArray<NSString *> *words = [_field.stringValue componentsSeparatedByString:@" "];
    NSMutableArray<NSArray *> *ranked = [NSMutableArray array];
    BOOL typed = [_field.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].length > 0;
    for (NSDictionary *item in typed && _launchable ? [_all arrayByAddingObjectsFromArray:_launchable] : _all) {
        int worst = 0;
        for (NSString *word in words) {
            if (!word.length) continue;
            int r = rank(item[@"text"], word);
            worst = r < 0 ? -1 : MAX(worst, r);
            if (r < 0) break;
        }
        if (worst >= 0) [ranked addObject:@[@(worst), item]];
    }
    // Stable: among equals, windows stay in most-recently-used order, ahead of the actions.
    [ranked sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSArray *a, NSArray *b) { return [a[0] compare:b[0]]; }];
    NSMutableArray *shown = [NSMutableArray array];
    for (NSArray *entry in ranked) [shown addObject:entry[1]];
    if (!shown.count) [shown addObject:@{@"title" : @"No match", @"none" : @YES}];
    _shown = shown;
    [_table reloadData];

    NSRect frame = _panel.frame;
    CGFloat top = NSMaxY(frame);
    frame.size.height = kField + MIN((NSInteger)_shown.count, kMaxRows) * kRow + kFooter;
    frame.origin.y = top - frame.size.height;
    [_panel setFrame:frame display:YES];
    // Nothing typed: the previous window is one return away, as with cmd+tab.
    [self select:!typed && _windowCount > 1 ? 1 : 0];
}

- (void)select:(NSInteger)row
{
    [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
    [_table scrollRowToVisible:row];
}

- (void)activate:(BOOL)alternate
{
    NSInteger row = _table.selectedRow;
    NSDictionary *item = row >= 0 && row < (NSInteger)_shown.count ? _shown[row] : nil;
    if (!item || item[@"none"]) return;
    // Adjustments are repeated: the menu stays for the next return.
    if (![item[@"stays"] boolValue]) [self close];
    void (^choose)(NSDictionary *, BOOL) = _choose;
    // Once the panel is gone, the keyboard is back with the app the choice may apply to.
    dispatch_async(dispatch_get_main_queue(), ^{ choose(item, alternate); });
}

- (NSString *)summary
{
    NSMutableArray *rows = [NSMutableArray array];
    for (NSDictionary *item in _shown) [rows addObject:item[@"command"] ?: item[@"app"] ?: item[@"title"]];
    return [NSString stringWithFormat:@"menu: visible %d key %d query '%@' selected %ld of %lu: %@", self.visible, _panel.isKeyWindow, _field.stringValue,
                                      (long)_table.selectedRow, (unsigned long)_shown.count, [rows componentsJoinedByString:@", "]];
}

// ---- keyboard

- (void)controlTextDidChange:(NSNotification *)note { [self refilter]; }

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)selector
{
    NSInteger count = _shown.count, row = _table.selectedRow;
    if (selector == @selector(moveDown:) || selector == @selector(insertTab:)) {
        [self select:(row + 1) % count];
    } else if (selector == @selector(moveUp:) || selector == @selector(insertBacktab:)) {
        [self select:(row + count - 1) % count];
    } else if (selector == @selector(insertNewline:)) {
        [self activate:(NSApp.currentEvent.modifierFlags & NSEventModifierFlagShift) != 0];
    } else if (selector == @selector(cancelOperation:)) {
        [self close];
    } else {
        return NO;
    }
    return YES;
}

// ---- rows

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView { return _shown.count; }

- (NSTableRowView *)tableView:(NSTableView *)tableView rowViewForRow:(NSInteger)row { return [PaletteRowView new]; }

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)column row:(NSInteger)row
{
    static NSDictionary<NSString *, NSString *> *symbols;
    if (!symbols)
        symbols = @{
            @"recenter" : @"scope", @"pointer" : @"cursorarrow", @"left" : @"rectangle.lefthalf.filled", @"right" : @"rectangle.righthalf.filled",
            @"full" : @"rectangle.fill", @"centre" : @"rectangle.center.inset.filled", @"here" : @"arrow.down.to.line", @"layout" : @"rectangle.3.group",
            @"screens:1" : @"display", @"screens:2" : @"display.2", @"screens:3" : @"display.2", @"zoom+" : @"textformat.size.larger",
            @"zoom-" : @"textformat.size.smaller", @"bigger" : @"arrow.up.left.and.arrow.down.right", @"smaller" : @"arrow.down.right.and.arrow.up.left",
            @"closer" : @"plus.magnifyingglass", @"farther" : @"minus.magnifyingglass", @"curved" : @"pano", @"passthrough" : @"camera",
            @"brighter" : @"sun.max", @"dimmer" : @"sun.min", @"help" : @"keyboard", @"quit" : @"power",
        };
    PaletteCell *cell = [tableView makeViewWithIdentifier:@"cell" owner:self];
    if (!cell) {
        cell = [[PaletteCell alloc] initWithFrame:NSMakeRect(0, 0, kWidth, kRow)];
        cell.identifier = @"cell";
    }
    NSDictionary *item = _shown[row];
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *strong = @{NSFontAttributeName : [NSFont systemFontOfSize:17 weight:NSFontWeightMedium], NSForegroundColorAttributeName : NSColor.whiteColor,
                             NSParagraphStyleAttributeName : style};
    NSMutableAttributedString *title = [[NSMutableAttributedString alloc] initWithString:item[@"app"] ?: item[@"title"] attributes:strong];
    if (item[@"app"] && [item[@"title"] length]) {
        NSMutableDictionary *light = [strong mutableCopy];
        light[NSFontAttributeName] = [NSFont systemFontOfSize:17];
        light[NSForegroundColorAttributeName] = white(0.62);
        [title appendAttributedString:[[NSAttributedString alloc] initWithString:[@"   " stringByAppendingString:item[@"title"]] attributes:light]];
    }
    cell.title.attributedStringValue = title;
    cell.hint.stringValue = item[@"hint"] ?: @"";
    if (item[@"app"] || item[@"path"]) {
        cell.icon.image = item[@"path"] ? [NSWorkspace.sharedWorkspace iconForFile:item[@"path"]]
                                        : [NSRunningApplication runningApplicationWithProcessIdentifier:[item[@"pid"] intValue]].icon;
        cell.icon.contentTintColor = nil;
    } else {
        NSImage *symbol = [NSImage imageWithSystemSymbolName:symbols[item[@"command"] ?: @""] ?: @"command" accessibilityDescription:nil];
        cell.icon.image = [symbol imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:17 weight:NSFontWeightRegular]];
        cell.icon.contentTintColor = white(item[@"none"] ? 0 : 0.8);
    }
    return cell;
}

@end
