#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#include <stdint.h>
#include <stdbool.h>

// ============================================================================
// Rust C-ABI Callbacks
// ============================================================================
extern void rust_free_cstring(char *ptr);
extern void rust_on_global_hotkey_triggered(void);
extern void rust_on_app_became_active(void);
extern void rust_on_global_mouse_down(double cg_x, double cg_y);
extern void rust_on_super_panel_triggered(void);
extern char *rust_native_get_recent_items_json(bool expanded);
extern char *rust_native_search_query_json(const char *query_utf8);
extern void rust_native_execute_item(const char *item_json_utf8, bool cmd_held, bool tab_pressed);
extern void rust_native_open_shortcut_plugin(const char *plugin_id_utf8, bool detach_window);

// ============================================================================
// Global Low-Latency & Hotkey State
// ============================================================================
static id<NSObject> g_appNapActivityToken = nil;
static EventHandlerRef g_carbonEventHandlerRef = NULL;
static EventHotKeyRef g_carbonHotKeyRef = NULL;
static id g_flagsChangedMonitor = nil;
static id g_mouseDownMonitor = nil;
static id g_mouseUpMonitor = nil;
static id g_localKeyMonitor = nil;

// Double-Command optional state (only active when user explicitly chooses ⌘⌘)
static bool g_doubleCmdEnabled = false;
static bool g_prevCmdDown = false;
static bool g_cmdTainted = false;
static NSTimeInterval g_cmdPressStart = 0;
static NSTimeInterval g_lastCleanCmdRelease = 0;
static NSTimeInterval g_lastHotkeyTriggerAt = 0;

// Super Panel event-driven hold state (0% idle CPU!)
static bool g_superPanelEnabled = true;
static uint64_t g_superPanelHoldMs = 250;
static uint32_t g_superPanelTriggerMode = 0; // 0: right hold, 1: middle hold, 2: ctrl+right
static uint64_t g_spHoldSeq = 0;
static CGPoint g_spPressPt = {0, 0};

// Clipboard change tracking (on-demand, zero background polling)
static NSInteger g_lastKnownPasteboardCount = -1;
static NSTimeInterval g_lastDetectedCopyTime = 0;

// ============================================================================
// Helper: Colors & Graphics
// ============================================================================
static NSColor *OBColorRGBA(uint32_t hex, CGFloat alpha) {
    CGFloat r = ((hex >> 16) & 0xFF) / 255.0;
    CGFloat g = ((hex >> 8) & 0xFF) / 255.0;
    CGFloat b = (hex & 0xFF) / 255.0;
    return [NSColor colorWithSRGBRed:r green:g blue:b alpha:alpha];
}

static NSImage *OBCreateBadgeIcon(NSString *itemId, NSString *iconName, NSString *category, NSString *appPath, CGFloat size, NSCache<NSString *, NSImage *> *cache) {
    NSString *cacheKey = [NSString stringWithFormat:@"%@|%@|%@|%.0f", itemId ?: @"", iconName ?: @"", appPath ?: @"", size];
    NSImage *cached = [cache objectForKey:cacheKey];
    if (cached) {
        return cached;
    }

    // 1. Native macOS .app bundle or local file -> Zero-copy system icon via NSWorkspace!
    if (([category isEqualToString:@"app"] || [category isEqualToString:@"file"]) && appPath.length > 0) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:appPath]) {
            NSImage *wsIcon = [[NSWorkspace sharedWorkspace] iconForFile:appPath];
            if (wsIcon) {
                NSImage *resized = [[NSImage alloc] initWithSize:NSMakeSize(size, size)];
                [resized lockFocus];
                [[NSGraphicsContext currentContext] setImageInterpolation:NSImageInterpolationHigh];
                [wsIcon drawInRect:NSMakeRect(0, 0, size, size)
                          fromRect:NSZeroRect
                         operation:NSCompositingOperationSourceOver
                          fraction:1.0];
                [resized unlockFocus];
                [cache setObject:resized forKey:cacheKey];
                return resized;
            }
        }
    }

    // 2. Built-in Plugins & Smart Commands -> Crisp Gradient Rounded Squircle + SF Symbol
    uint32_t c1 = 0x6366F1;
    uint32_t c2 = 0x4F46E5;
    NSString *sfSymbol = @"sparkles";

    NSString *checkId = itemId ?: @"";
    if ([checkId containsString:@"calc-pad"] || [iconName isEqualToString:@"Calculator"]) {
        c1 = 0xF59E0B; c2 = 0xEA580C; sfSymbol = @"function";
    } else if ([checkId containsString:@"json-studio"] || [iconName isEqualToString:@"Braces"]) {
        c1 = 0x10B981; c2 = 0x059669; sfSymbol = @"curlybraces";
    } else if ([checkId containsString:@"diff-viewer"] || [iconName isEqualToString:@"GitCompare"]) {
        c1 = 0x0EA5E9; c2 = 0x2563EB; sfSymbol = @"arrow.left.arrow.right.square.fill";
    } else if ([checkId containsString:@"authenticator"] || [category isEqualToString:@"totp"] || [iconName isEqualToString:@"ShieldCheck"]) {
        c1 = 0x6366F1; c2 = 0x7C3AED; sfSymbol = @"checkmark.shield.fill";
    } else if ([checkId containsString:@"password-vault"] || [iconName isEqualToString:@"KeyRound"]) {
        c1 = 0xEC4899; c2 = 0xE11D48; sfSymbol = @"key.fill";
    } else if ([checkId containsString:@"ip-studio"] || [iconName isEqualToString:@"Globe"]) {
        c1 = 0x06B6D4; c2 = 0x0284C7; sfSymbol = @"network";
    } else if ([checkId containsString:@"port-studio"] || [iconName isEqualToString:@"Server"]) {
        c1 = 0x14B8A6; c2 = 0x0D9488; sfSymbol = @"server.rack";
    } else if ([checkId containsString:@"port-kill"] || [iconName isEqualToString:@"OctagonX"]) {
        c1 = 0xEF4444; c2 = 0xDC2626; sfSymbol = @"xmark.octagon.fill";
    } else if ([checkId containsString:@"unit-converter"] || [iconName isEqualToString:@"ArrowLeftRight"]) {
        c1 = 0x8B5CF6; c2 = 0x6D28D9; sfSymbol = @"scalemass.fill";
    } else if ([checkId containsString:@"ai-studio"] || [checkId containsString:@"ai-ask"] || [iconName isEqualToString:@"Sparkles"]) {
        c1 = 0x8B5CF6; c2 = 0xEC4899; sfSymbol = @"sparkles";
    } else if ([checkId containsString:@"utools-hub"] || [iconName isEqualToString:@"Blocks"]) {
        c1 = 0x3B82F6; c2 = 0x4F46E5; sfSymbol = @"square.grid.2x2.fill";
    } else if ([checkId containsString:@"user-center"] || [iconName isEqualToString:@"SlidersHorizontal"]) {
        c1 = 0x64748B; c2 = 0x475569; sfSymbol = @"slider.horizontal.3";
    } else if ([iconName isEqualToString:@"Clock"]) {
        c1 = 0x0EA5E9; c2 = 0x0284C7; sfSymbol = @"clock.fill";
    } else if ([iconName isEqualToString:@"Trash2"] || [checkId containsString:@"trash"]) {
        c1 = 0xF43F5E; c2 = 0xE11D48; sfSymbol = @"trash.fill";
    } else if ([checkId containsString:@"lock"]) {
        c1 = 0x64748B; c2 = 0x334155; sfSymbol = @"lock.fill";
    } else if ([checkId containsString:@"dark-mode"]) {
        c1 = 0x6366F1; c2 = 0x312E81; sfSymbol = @"moon.stars.fill";
    } else {
        c1 = 0x6366F1; c2 = 0x4F46E5; sfSymbol = @"bolt.fill";
    }

    NSImage *badge = [[NSImage alloc] initWithSize:NSMakeSize(size, size)];
    [badge lockFocus];
    CGFloat radius = round(size * 0.27);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(0, 0, size, size) xRadius:radius yRadius:radius];
    NSGradient *grad = [[NSGradient alloc] initWithStartingColor:OBColorRGBA(c1, 1.0) endingColor:OBColorRGBA(c2, 1.0)];
    [grad drawInBezierPath:path angle:-45.0];

    if (@available(macOS 11.0, *)) {
        NSImage *sym = [NSImage imageWithSystemSymbolName:sfSymbol accessibilityDescription:nil];
        if (!sym) {
            sym = [NSImage imageWithSystemSymbolName:@"sparkles" accessibilityDescription:nil];
        }
        if (sym) {
            NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:round(size * 0.48) weight:NSFontWeightSemibold];
            NSImage *configured = [sym imageWithSymbolConfiguration:cfg];
            NSImage *tinted = [configured copy];
            [tinted lockFocus];
            [[NSColor whiteColor] set];
            NSRect tintRect = NSMakeRect(0, 0, tinted.size.width, tinted.size.height);
            NSRectFillUsingOperation(tintRect, NSCompositingOperationSourceAtop);
            [tinted unlockFocus];

            NSSize sSize = tinted.size;
            NSRect dst = NSMakeRect((size - sSize.width) / 2.0, (size - sSize.height) / 2.0, sSize.width, sSize.height);
            [tinted drawInRect:dst fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:0.96];
        }
    }
    [badge unlockFocus];
    [cache setObject:badge forKey:cacheKey];
    return badge;
}

// ============================================================================
// Flipped Coordinate View & Custom Panel / Controls
// ============================================================================
@interface OBFlippedView : NSView
@property (nonatomic, copy) void (^onDrawBlock)(NSRect dirtyRect);
@end

@implementation OBFlippedView
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    if (self.onDrawBlock) {
        self.onDrawBlock(dirtyRect);
    }
}
@end

@interface OBClickableItemView : OBFlippedView
@property (nonatomic, assign) NSInteger itemIndex;
@property (nonatomic, assign) BOOL hovered;
@property (nonatomic, copy) void (^onHover)(NSInteger idx);
@property (nonatomic, copy) void (^onClick)(NSInteger idx, BOOL cmdHeld);
@end

@implementation OBClickableItemView {
    NSTrackingArea *_trackingArea;
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_trackingArea) {
        [self removeTrackingArea:_trackingArea];
    }
    _trackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds
                                                 options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect)
                                                   owner:self
                                                userInfo:nil];
    [self addTrackingArea:_trackingArea];
}
- (void)mouseEntered:(NSEvent *)event {
    self.hovered = YES;
    if (self.onHover) self.onHover(self.itemIndex);
    [self setNeedsDisplay:YES];
}
- (void)mouseExited:(NSEvent *)event {
    self.hovered = NO;
    [self setNeedsDisplay:YES];
}
- (void)mouseDown:(NSEvent *)event {
    BOOL cmdHeld = ([event modifierFlags] & NSEventModifierFlagCommand) != 0;
    if (self.onClick) self.onClick(self.itemIndex, cmdHeld);
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
@end

@interface OBHeaderDragView : OBFlippedView
@end

@implementation OBHeaderDragView
- (void)mouseDown:(NSEvent *)event {
    [self.window performWindowDragWithEvent:event];
}
@end

@interface OBNativePanel : NSPanel
@end

@implementation OBNativePanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

// ============================================================================
// Main Native Launcher Controller
// ============================================================================
@interface OBNativeLauncherController : NSObject <NSWindowDelegate, NSTextFieldDelegate>
@property (nonatomic, strong) OBNativePanel *panel;
@property (nonatomic, strong) OBFlippedView *rootCardView;
@property (nonatomic, strong) OBHeaderDragView *headerView;
@property (nonatomic, strong) NSTextField *searchField;
@property (nonatomic, strong) NSButton *clearBtn;
@property (nonatomic, strong) OBClickableItemView *avatarBtn;
@property (nonatomic, strong) OBFlippedView *dividerView;
@property (nonatomic, strong) NSScrollView *bodyScrollView;
@property (nonatomic, strong) OBFlippedView *bodyDocView;
@property (nonatomic, strong) OBFlippedView *toastPillView;
@property (nonatomic, strong) NSTextField *toastLabel;

// Synced Settings
@property (nonatomic, copy) NSString *themeMode; // "light" | "dark" | "system"
@property (nonatomic, assign) double windowOpacityPct;
@property (nonatomic, assign) BOOL hideOnBlur;
@property (nonatomic, assign) BOOL showRecentInSearch;
@property (nonatomic, copy) NSString *searchBarMode; // "聚合模式" | "列表模式"
@property (nonatomic, copy) NSString *searchPlaceholder;
@property (nonatomic, assign) BOOL spaceToOpen;
@property (nonatomic, copy) NSString *autoClearWindow;
@property (nonatomic, copy) NSString *autoPasteWindow;

// Runtime State
@property (nonatomic, assign) BOOL isRecentExpanded;
@property (nonatomic, assign) NSInteger selectedIndex;
@property (nonatomic, strong) NSArray<NSDictionary *> *currentItems;
@property (nonatomic, assign) NSInteger totalRecentCount;
@property (nonatomic, assign) NSTimeInterval lastHiddenAt;
@property (nonatomic, strong) NSCache<NSString *, NSImage *> *iconCache;
@property (nonatomic, assign) uint64_t toastSeq;

- (void)setupWindow;
- (BOOL)isDarkActive;
- (void)applyThemeColors;
- (void)summonWithOptionalQuery:(NSString *)optQuery selectAll:(BOOL)selectAll;
- (void)hidePanel;
- (void)reloadContentForCurrentQuery;
- (void)showToast:(NSString *)msg;
@end

static OBNativeLauncherController *g_launcherCtrl = nil;

@implementation OBNativeLauncherController

- (instancetype)init {
    self = [super init];
    if (self) {
        _themeMode = @"light";
        _windowOpacityPct = 98.0;
        _hideOnBlur = YES;
        _showRecentInSearch = YES;
        _searchBarMode = @"聚合模式";
        _searchPlaceholder = @"搜索功能 / 本机应用 / 粘贴文本或输入算式";
        _spaceToOpen = NO;
        _autoClearWindow = @"立即清空";
        _autoPasteWindow = @"不自动粘贴";
        _isRecentExpanded = NO;
        _selectedIndex = 0;
        _currentItems = @[];
        _lastHiddenAt = 0;
        _iconCache = [[NSCache alloc] init];
        _iconCache.countLimit = 300;
        [self setupWindow];
    }
    return self;
}

- (BOOL)isDarkActive {
    if ([self.themeMode isEqualToString:@"dark"]) return YES;
    if ([self.themeMode isEqualToString:@"light"]) return NO;
    NSAppearance *app = [NSApp effectiveAppearance];
    if (@available(macOS 10.14, *)) {
        NSAppearanceName matched = [app bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
        return [matched isEqualToString:NSAppearanceNameDarkAqua];
    }
    return NO;
}

- (void)setupWindow {
    NSRect initRect = NSMakeRect(0, 0, 860, 172);
    NSWindowStyleMask mask = NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel;
    self.panel = [[OBNativePanel alloc] initWithContentRect:initRect
                                                  styleMask:mask
                                                    backing:NSBackingStoreBuffered
                                                      defer:NO];
    self.panel.delegate = self;
    self.panel.opaque = NO;
    self.panel.backgroundColor = [NSColor clearColor];
    self.panel.hasShadow = YES;
    self.panel.floatingPanel = YES;
    self.panel.becomesKeyOnlyIfNeeded = NO;
    self.panel.worksWhenModal = YES;
    self.panel.hidesOnDeactivate = NO;
    self.panel.releasedWhenClosed = NO;
    // Level 8 (NSModalPanelWindowLevel): floats above normal & fullscreen apps, strictly below macOS Chinese IME candidate window (level 20)!
    [self.panel setLevel:8];
    [self.panel setCollectionBehavior:(NSWindowCollectionBehaviorMoveToActiveSpace |
                                       NSWindowCollectionBehaviorTransient |
                                       NSWindowCollectionBehaviorIgnoresCycle |
                                       NSWindowCollectionBehaviorFullScreenAuxiliary)];

    __weak typeof(self) weakSelf = self;

    self.rootCardView = [[OBFlippedView alloc] initWithFrame:initRect];
    self.rootCardView.wantsLayer = YES;
    self.rootCardView.layer.cornerRadius = 16.0;
    self.rootCardView.layer.masksToBounds = YES;
    self.rootCardView.layer.borderWidth = 1.0;
    self.rootCardView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.rootCardView.onDrawBlock = ^(NSRect dirtyRect) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        BOOL dark = [strongSelf isDarkActive];
        NSColor *bg = dark ? OBColorRGBA(0x0E131F, 1.0) : OBColorRGBA(0xF8FAFC, 1.0);
        [bg setFill];
        NSRectFill(strongSelf.rootCardView.bounds);
    };
    [self.panel setContentView:self.rootCardView];

    // Top 52pt Search Header
    self.headerView = [[OBHeaderDragView alloc] initWithFrame:NSMakeRect(0, 0, 860, 52)];
    self.headerView.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    self.headerView.onDrawBlock = ^(NSRect dirtyRect) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        BOOL dark = [strongSelf isDarkActive];
        NSColor *hbg = dark ? OBColorRGBA(0x0E131F, 1.0) : OBColorRGBA(0xF3F4F6, 1.0);
        [hbg setFill];
        NSRectFill(strongSelf.headerView.bounds);
    };
    [self.rootCardView addSubview:self.headerView];

    // Native Search NSTextField (Vertically centered in 52pt header)
    self.searchField = [[NSTextField alloc] initWithFrame:NSMakeRect(18, 13, 764, 26)];
    self.searchField.bordered = NO;
    self.searchField.bezeled = NO;
    self.searchField.drawsBackground = NO;
    self.searchField.focusRingType = NSFocusRingTypeNone;
    self.searchField.font = [NSFont systemFontOfSize:15.5 weight:NSFontWeightRegular];
    self.searchField.delegate = self;
    self.searchField.maximumNumberOfLines = 1;
    self.searchField.cell.wraps = NO;
    self.searchField.cell.scrollable = YES;
    [self.headerView addSubview:self.searchField];

    // Clear "✕" Button
    self.clearBtn = [NSButton buttonWithTitle:@"✕" target:self action:@selector(onClearClicked)];
    self.clearBtn.frame = NSMakeRect(786, 15, 22, 22);
    self.clearBtn.bordered = NO;
    self.clearBtn.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    self.clearBtn.hidden = YES;
    [self.headerView addSubview:self.clearBtn];

    // Right OmniBox Brand Avatar Button (Click -> Open User Center Settings)
    self.avatarBtn = [[OBClickableItemView alloc] initWithFrame:NSMakeRect(814, 11, 30, 30)];
    self.avatarBtn.toolTip = @"个人中心与偏好设置 (⌘,)";
    self.avatarBtn.onDrawBlock = ^(NSRect dirtyRect) {
        NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(0, 0, 30, 30) xRadius:9 yRadius:9];
        NSGradient *g = [[NSGradient alloc] initWithStartingColor:OBColorRGBA(0x4F46E5, 1.0) endingColor:OBColorRGBA(0x7C3AED, 1.0)];
        [g drawInBezierPath:bp angle:-45.0];
        if (@available(macOS 11.0, *)) {
            NSImage *cube = [NSImage imageWithSystemSymbolName:@"cube.transparent.fill" accessibilityDescription:nil];
            if (cube) {
                NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:14.5 weight:NSFontWeightSemibold];
                NSImage *cImg = [[cube imageWithSymbolConfiguration:cfg] copy];
                [cImg lockFocus];
                [[NSColor whiteColor] set];
                NSRectFillUsingOperation(NSMakeRect(0, 0, cImg.size.width, cImg.size.height), NSCompositingOperationSourceAtop);
                [cImg unlockFocus];
                [cImg drawInRect:NSMakeRect((30 - cImg.size.width) / 2.0, (30 - cImg.size.height) / 2.0, cImg.size.width, cImg.size.height)];
            }
        }
    };
    self.avatarBtn.onClick = ^(NSInteger idx, BOOL cmdHeld) {
        rust_native_open_shortcut_plugin("user-center", cmdHeld);
    };
    [self.headerView addSubview:self.avatarBtn];

    // 1pt Divider below 52pt Header
    self.dividerView = [[OBFlippedView alloc] initWithFrame:NSMakeRect(0, 52, 860, 1)];
    self.dividerView.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    self.dividerView.onDrawBlock = ^(NSRect dirtyRect) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        BOOL dark = [strongSelf isDarkActive];
        NSColor *dc = dark ? OBColorRGBA(0x1E293B, 1.0) : OBColorRGBA(0xE2E8F0, 0.95);
        [dc setFill];
        NSRectFill(strongSelf.dividerView.bounds);
    };
    [self.rootCardView addSubview:self.dividerView];

    // Body ScrollView (y = 53..height)
    self.bodyScrollView = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 53, 860, 119)];
    self.bodyScrollView.drawsBackground = NO;
    self.bodyScrollView.hasVerticalScroller = YES;
    self.bodyScrollView.autohidesScrollers = YES;
    self.bodyScrollView.borderType = NSNoBorder;
    self.bodyScrollView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    self.bodyDocView = [[OBFlippedView alloc] initWithFrame:NSMakeRect(0, 0, 860, 119)];
    self.bodyScrollView.documentView = self.bodyDocView;
    [self.rootCardView addSubview:self.bodyScrollView];

    // Floating Toast Pill (Centered at top)
    self.toastPillView = [[OBFlippedView alloc] initWithFrame:NSMakeRect(250, 11, 360, 30)];
    self.toastPillView.wantsLayer = YES;
    self.toastPillView.layer.cornerRadius = 15.0;
    self.toastPillView.layer.borderWidth = 1.0;
    self.toastPillView.hidden = YES;
    self.toastPillView.onDrawBlock = ^(NSRect dirtyRect) {
        [OBColorRGBA(0x0F172A, 0.95) setFill];
        NSRectFill(weakSelf.toastPillView.bounds);
    };
    self.toastPillView.layer.borderColor = OBColorRGBA(0x10B981, 0.45).CGColor;

    self.toastLabel = [NSTextField labelWithString:@""];
    self.toastLabel.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
    self.toastLabel.textColor = OBColorRGBA(0xECFDF5, 1.0);
    self.toastLabel.alignment = NSTextAlignmentCenter;
    self.toastLabel.frame = NSMakeRect(12, 6, 336, 18);
    [self.toastPillView addSubview:self.toastLabel];
    [self.rootCardView addSubview:self.toastPillView positioned:NSWindowAbove relativeTo:self.headerView];

    [self applyThemeColors];
}

- (void)applyThemeColors {
    BOOL dark = [self isDarkActive];
    self.rootCardView.layer.borderColor = (dark ? OBColorRGBA(0x334155, 0.85) : OBColorRGBA(0xCBD5E1, 0.95)).CGColor;
    self.searchField.textColor = dark ? OBColorRGBA(0xF1F5F9, 1.0) : OBColorRGBA(0x0F172A, 1.0);

    NSColor *phColor = dark ? OBColorRGBA(0x64748B, 1.0) : OBColorRGBA(0x94A3B8, 1.0);
    NSDictionary *attrs = @{
        NSForegroundColorAttributeName: phColor,
        NSFontAttributeName: [NSFont systemFontOfSize:15.5 weight:NSFontWeightRegular]
    };
    self.searchField.placeholderAttributedString = [[NSAttributedString alloc] initWithString:(self.searchPlaceholder ?: @"搜索功能 / 本机应用 / 粘贴文本或输入算式") attributes:attrs];
    self.clearBtn.contentTintColor = phColor;

    CGFloat alpha = fmin(1.0, fmax(0.75, self.windowOpacityPct / 100.0));
    [self.panel setAlphaValue:alpha];

    [self.rootCardView setNeedsDisplay:YES];
    [self.headerView setNeedsDisplay:YES];
    [self.dividerView setNeedsDisplay:YES];
}

- (void)onClearClicked {
    self.searchField.stringValue = @"";
    self.clearBtn.hidden = YES;
    self.selectedIndex = 0;
    [self reloadContentForCurrentQuery];
    [self focusSearchInputSelectAll:NO];
}

- (void)focusSearchInputSelectAll:(BOOL)selectAll {
    [self.panel makeFirstResponder:self.searchField];
    NSText *editor = [self.panel fieldEditor:YES forObject:self.searchField];
    if ([editor isKindOfClass:[NSTextView class]]) {
        NSTextView *tv = (NSTextView *)editor;
        tv.insertionPointColor = OBColorRGBA(0x6366F1, 1.0);
    }
    if (selectAll && self.searchField.stringValue.length > 0) {
        [self.searchField selectText:nil];
    } else if (editor) {
        NSUInteger len = self.searchField.stringValue.length;
        [editor setSelectedRange:NSMakeRange(len, 0)];
    }
}

- (NSScreen *)screenUnderMouse {
    NSPoint mouseLoc = [NSEvent mouseLocation];
    for (NSScreen *scr in [NSScreen screens]) {
        if (NSPointInRect(mouseLoc, scr.frame)) {
            return scr;
        }
    }
    return [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
}

- (CGFloat)adaptiveWidthForScreen:(NSScreen *)scr {
    CGFloat sw = scr ? scr.frame.size.width : 1440.0;
    CGFloat clamped = fmin(1000.0, fmax(860.0, sw * 0.38));
    return round(clamped / 2.0) * 2.0;
}

- (CGFloat)adaptiveExpandedHeightForScreen:(NSScreen *)scr {
    CGFloat vh = scr ? scr.visibleFrame.size.height : 900.0;
    CGFloat clamped = fmin(820.0, fmax(580.0, vh * 0.62));
    return round(clamped / 2.0) * 2.0;
}

- (NSScreen *)activeScreenForReposition:(BOOL)reposition {
    if (reposition || !self.panel || self.panel.frame.size.width < 100.0) {
        return [self screenUnderMouse];
    }
    return self.panel.screen ?: [self screenUnderMouse];
}

- (CGFloat)resolvedPanelWidthForReposition:(BOOL)reposition {
    if (reposition || !self.panel || self.panel.frame.size.width < 100.0) {
        return [self adaptiveWidthForScreen:[self screenUnderMouse]];
    }
    return fmax(860.0, round(self.panel.frame.size.width));
}

- (void)layoutHeaderSubviewsForWidth:(CGFloat)winW {
    self.headerView.frame = NSMakeRect(0, 0, winW, 52);
    self.searchField.frame = NSMakeRect(18, 13, winW - 96.0, 26);
    self.clearBtn.frame = NSMakeRect(winW - 74.0, 15, 22, 22);
    self.avatarBtn.frame = NSMakeRect(winW - 46.0, 11, 30, 30);
    self.dividerView.frame = NSMakeRect(0, 52, winW, 1);
    if (!self.toastPillView.hidden) {
        CGFloat tw = self.toastPillView.frame.size.width;
        self.toastPillView.frame = NSMakeRect(round((winW - tw) / 2.0), 11, tw, 30);
    }
}

- (void)resizePanelKeepingTopAnchorToHeight:(CGFloat)targetHeight repositionToMouseScreen:(BOOL)reposition {
    NSScreen *scr = [self activeScreenForReposition:reposition];
    NSRect sFrame = scr ? scr.frame : NSMakeRect(0, 0, 1440, 900);
    CGFloat winW = [self resolvedPanelWidthForReposition:reposition];
    CGFloat winH = round(targetHeight);

    NSRect cur = self.panel.frame;
    CGFloat newX;
    CGFloat newY;

    if (reposition || cur.size.width < 100.0) {
        newX = round(sFrame.origin.x + (sFrame.size.width - winW) / 2.0);
        CGFloat topOffset = sFrame.size.height * 0.20;
        CGFloat topY = sFrame.origin.y + sFrame.size.height - topOffset;
        newY = round(topY - winH);
    } else {
        CGFloat topY = cur.origin.y + cur.size.height;
        newX = (fabs(cur.size.width - winW) <= 1.0)
                   ? cur.origin.x
                   : round(cur.origin.x + (cur.size.width - winW) / 2.0);
        newY = round(topY - winH);
    }

    NSRect nextFrame = NSMakeRect(newX, newY, winW, winH);
    if (fabs(cur.origin.x - nextFrame.origin.x) > 0.5 ||
        fabs(cur.origin.y - nextFrame.origin.y) > 0.5 ||
        fabs(cur.size.width - nextFrame.size.width) > 0.5 ||
        fabs(cur.size.height - nextFrame.size.height) > 0.5) {
        [self.panel setFrame:nextFrame display:YES];
    }

    [self layoutHeaderSubviewsForWidth:winW];

    CGFloat bodyH = fmax(0.0, winH - 53.0);
    self.dividerView.hidden = (winH <= 55.0);
    self.bodyScrollView.hidden = (winH <= 55.0);
    self.bodyScrollView.frame = NSMakeRect(0, 53, winW, bodyH);
}

- (void)summonWithOptionalQuery:(NSString *)optQuery selectAll:(BOOL)selectAll {
    // 1. Check auto-clear policy based on elapsed hidden duration
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSTimeInterval hiddenElapsed = (self.lastHiddenAt > 0) ? (now - self.lastHiddenAt) : 999999.0;
    NSTimeInterval clearThresh = 0.0;
    if ([self.autoClearWindow isEqualToString:@"1 分钟"]) clearThresh = 60.0;
    else if ([self.autoClearWindow isEqualToString:@"3 分钟"]) clearThresh = 180.0;
    else if ([self.autoClearWindow isEqualToString:@"5 分钟"]) clearThresh = 300.0;

    self.isRecentExpanded = NO;
    self.toastPillView.hidden = YES;

    BOOL shouldSelectAll = selectAll;
    if (optQuery != nil) {
        self.searchField.stringValue = optQuery;
    } else if (clearThresh == 0.0 || hiddenElapsed >= clearThresh) {
        self.searchField.stringValue = @"";
    } else if (self.searchField.stringValue.length > 0) {
        shouldSelectAll = YES;
    }

    self.clearBtn.hidden = (self.searchField.stringValue.length == 0);
    self.selectedIndex = 0;

    [self applyThemeColors];
    [self reloadContentForCurrentQueryWithReposition:YES];

    // 2. Instant sub-2ms native NSPanel reveal on active Space without stealing Full-Screen Main Window!
    [self.panel orderFrontRegardless];
    [self.panel makeKeyAndOrderFront:nil];
    [self.panel makeKeyWindow];
    [self focusSearchInputSelectAll:shouldSelectAll];

    // 3. Asynchronous Auto-Paste Check (runs AFTER panel is already visible on screen so pasteboard NEVER blocks wakeup!)
    if (optQuery == nil) {
        NSTimeInterval pasteWin = 0.0;
        if ([self.autoPasteWindow isEqualToString:@"3 秒内"]) pasteWin = 3.0;
        else if ([self.autoPasteWindow isEqualToString:@"5 秒内"]) pasteWin = 5.0;
        else if ([self.autoPasteWindow isEqualToString:@"10 秒内"]) pasteWin = 10.0;

        if (pasteWin > 0.0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSPasteboard *pb = [NSPasteboard generalPasteboard];
                NSInteger curCnt = pb.changeCount;
                if (g_lastKnownPasteboardCount != -1 && curCnt != g_lastKnownPasteboardCount) {
                    // Check if copied recently
                    g_lastKnownPasteboardCount = curCnt;
                    if (([NSDate timeIntervalSinceReferenceDate] - g_lastDetectedCopyTime) <= pasteWin || g_lastDetectedCopyTime == 0) {
                        NSString *clip = [pb stringForType:NSPasteboardTypeString];
                        NSString *trimmed = [clip stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                        if (trimmed.length > 0 && trimmed.length <= 500) {
                            self.searchField.stringValue = trimmed;
                            self.clearBtn.hidden = NO;
                            self.selectedIndex = 0;
                            [self reloadContentForCurrentQuery];
                            [self focusSearchInputSelectAll:YES];
                        }
                    }
                }
            });
        }
    }
}

- (void)hidePanel {
    if (!self.panel.isVisible) return;
    self.lastHiddenAt = [NSDate timeIntervalSinceReferenceDate];
    self.isRecentExpanded = NO;
    self.toastPillView.hidden = YES;
    if ([self.autoClearWindow isEqualToString:@"立即清空"]) {
        self.searchField.stringValue = @"";
        self.clearBtn.hidden = YES;
    }
    // Track current pasteboard baseline on hide so if user copies something while hidden, we know!
    g_lastKnownPasteboardCount = [NSPasteboard generalPasteboard].changeCount;
    g_lastDetectedCopyTime = [NSDate timeIntervalSinceReferenceDate];
    [self.panel orderOut:nil];
}

- (void)windowDidResignKey:(NSNotification *)notification {
    if (self.hideOnBlur && self.panel.isVisible) {
        [self hidePanel];
    }
}

// ============================================================================
// Content Rendering: Idle Recent Grid/List & Live Search Results
// ============================================================================
- (void)reloadContentForCurrentQuery {
    [self reloadContentForCurrentQueryWithReposition:NO];
}

- (void)reloadContentForCurrentQueryWithReposition:(BOOL)reposition {
    NSString *rawQ = self.searchField.stringValue ?: @"";
    NSString *trimmed = [rawQ stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    self.clearBtn.hidden = (rawQ.length == 0);

    // Clear previous subviews in bodyDocView
    for (NSView *sub in [self.bodyDocView.subviews copy]) {
        [sub removeFromSuperview];
    }

    if (trimmed.length == 0) {
        if (!self.showRecentInSearch) {
            self.currentItems = @[];
            [self resizePanelKeepingTopAnchorToHeight:53.0 repositionToMouseScreen:reposition];
            return;
        }
        char *cJson = rust_native_get_recent_items_json(self.isRecentExpanded);
        NSDictionary *payload = nil;
        if (cJson) {
            NSData *data = [NSData dataWithBytes:cJson length:strlen(cJson)];
            rust_free_cstring(cJson);
            payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        }
        NSArray *items = [payload isKindOfClass:[NSDictionary class]] ? payload[@"items"] : @[];
        self.totalRecentCount = [payload isKindOfClass:[NSDictionary class]] ? [payload[@"totalCount"] integerValue] : items.count;
        self.currentItems = [items isKindOfClass:[NSArray class]] ? items : @[];
        [self renderRecentSectionWithReposition:reposition];
    } else {
        char *cJson = rust_native_search_query_json([trimmed UTF8String]);
        NSArray *items = @[];
        if (cJson) {
            NSData *data = [NSData dataWithBytes:cJson length:strlen(cJson)];
            rust_free_cstring(cJson);
            id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([parsed isKindOfClass:[NSArray class]]) {
                items = parsed;
            }
        }
        self.currentItems = items;
        if (self.selectedIndex >= (NSInteger)items.count) {
            self.selectedIndex = 0;
        }
        [self renderSearchResultsWithQuery:trimmed reposition:reposition];
    }
}

- (void)renderRecentSectionWithReposition:(BOOL)reposition {
    BOOL dark = [self isDarkActive];
    BOOL isListMode = [self.searchBarMode isEqualToString:@"列表模式"];
    NSArray<NSDictionary *> *items = self.currentItems;
    NSScreen *scr = [self activeScreenForReposition:reposition];
    CGFloat panelW = [self resolvedPanelWidthForReposition:reposition];
    CGFloat expandedH = [self adaptiveExpandedHeightForScreen:scr];

    // Header Row ("最近使用" + "展开 (N) / 收起")
    NSTextField *secTitle = [NSTextField labelWithString:@"最近使用"];
    secTitle.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightSemibold];
    secTitle.textColor = dark ? OBColorRGBA(0xCBD5E1, 1.0) : OBColorRGBA(0x334155, 1.0);
    secTitle.frame = NSMakeRect(18, 9, 120, 17);
    [self.bodyDocView addSubview:secTitle];

    NSString *toggleText = self.isRecentExpanded ? @"收起" : [NSString stringWithFormat:@"展开 (%ld)", (long)self.totalRecentCount];
    NSButton *expandBtn = [NSButton buttonWithTitle:toggleText target:self action:@selector(onToggleRecentExpand)];
    expandBtn.bordered = NO;
    expandBtn.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular];
    expandBtn.contentTintColor = dark ? OBColorRGBA(0x94A3B8, 1.0) : OBColorRGBA(0x64748B, 1.0);
    expandBtn.frame = NSMakeRect(panelW - 96.0, 7, 82, 20);
    expandBtn.alignment = NSTextAlignmentRight;
    [self.bodyDocView addSubview:expandBtn];

    __weak typeof(self) weakSelf = self;

    if (!isListMode) {
        // 10-Column Adaptive Icon Grid
        CGFloat startX = 14.0;
        CGFloat startY = 32.0;
        CGFloat cellW = (panelW - 28.0) / 10.0;
        CGFloat cellBoxW = fmin(92.0, floor(cellW - 3.0));
        CGFloat cellH = 78.0;

        for (NSInteger i = 0; i < (NSInteger)items.count; i++) {
            NSDictionary *item = items[i];
            NSInteger row = i / 10;
            NSInteger col = i % 10;
            NSRect cellRect = NSMakeRect(round(startX + col * cellW), round(startY + row * (cellH + 4.0)), cellBoxW, cellH);

            OBClickableItemView *cell = [[OBClickableItemView alloc] initWithFrame:cellRect];
            cell.itemIndex = i;
            __weak OBClickableItemView *weakCell = cell;
            cell.onDrawBlock = ^(NSRect dirtyRect) {
                if (weakCell.hovered) {
                    NSColor *hc = dark ? OBColorRGBA(0x1E293B, 0.85) : OBColorRGBA(0xE2E8F0, 0.70);
                    [hc setFill];
                    [[NSBezierPath bezierPathWithRoundedRect:weakCell.bounds xRadius:11 yRadius:11] fill];
                }
            };
            cell.onClick = ^(NSInteger idx, BOOL cmdHeld) {
                [weakSelf triggerItemAtIndex:idx cmdHeld:cmdHeld tabPressed:NO];
            };

            NSImage *iconImg = OBCreateBadgeIcon(item[@"id"], item[@"icon"], item[@"category"], item[@"action_payload"], 40.0, self.iconCache);
            NSImageView *iv = [[NSImageView alloc] initWithFrame:NSMakeRect(round((cellBoxW - 40.0) / 2.0), 7, 40, 40)];
            iv.image = iconImg;
            [cell addSubview:iv];

            NSString *shortLabel = item[@"shortTitle"] ?: item[@"title"] ?: @"";
            NSTextField *lbl = [NSTextField labelWithString:shortLabel];
            lbl.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular];
            lbl.textColor = dark ? OBColorRGBA(0xCBD5E1, 1.0) : OBColorRGBA(0x334155, 1.0);
            lbl.alignment = NSTextAlignmentCenter;
            lbl.lineBreakMode = NSLineBreakByTruncatingTail;
            lbl.frame = NSMakeRect(2, 53, cellBoxW - 4.0, 16);
            [cell addSubview:lbl];

            [self.bodyDocView addSubview:cell];
        }

        NSInteger totalRows = (items.count + 9) / 10;
        CGFloat docH = startY + fmax(1, totalRows) * (cellH + 4.0) + 8.0;
        self.bodyDocView.frame = NSMakeRect(0, 0, panelW, docH);
        CGFloat targetWinH = self.isRecentExpanded ? expandedH : 172.0;
        [self resizePanelKeepingTopAnchorToHeight:targetWinH repositionToMouseScreen:reposition];
    } else {
        // List Mode
        CGFloat curY = 32.0;
        for (NSInteger i = 0; i < (NSInteger)items.count; i++) {
            NSView *rowView = [self buildResultRowViewForItem:items[i] index:i yOffset:curY isRecentList:YES panelWidth:panelW];
            [self.bodyDocView addSubview:rowView];
            curY += 46.0;
        }
        self.bodyDocView.frame = NSMakeRect(0, 0, panelW, curY + 10.0);
        CGFloat targetWinH = self.isRecentExpanded ? expandedH : 336.0;
        [self resizePanelKeepingTopAnchorToHeight:targetWinH repositionToMouseScreen:reposition];
    }
    [self.bodyDocView scrollPoint:NSMakePoint(0, 0)];
}

- (void)onToggleRecentExpand {
    self.isRecentExpanded = !self.isRecentExpanded;
    [self reloadContentForCurrentQuery];
}

- (void)renderSearchResultsWithQuery:(NSString *)query reposition:(BOOL)reposition {
    BOOL dark = [self isDarkActive];
    NSArray<NSDictionary *> *items = self.currentItems;
    NSScreen *scr = [self activeScreenForReposition:reposition];
    CGFloat panelW = [self resolvedPanelWidthForReposition:reposition];
    CGFloat maxSearchH = [self adaptiveExpandedHeightForScreen:scr];

    if (items.count == 0) {
        NSTextField *emptyTitle = [NSTextField labelWithString:[NSString stringWithFormat:@"未找到与 “%@” 匹配的应用或工具", query]];
        emptyTitle.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
        emptyTitle.textColor = dark ? OBColorRGBA(0xCBD5E1, 1.0) : OBColorRGBA(0x334155, 1.0);
        emptyTitle.alignment = NSTextAlignmentCenter;
        emptyTitle.frame = NSMakeRect(40, 40, panelW - 80.0, 20);
        [self.bodyDocView addSubview:emptyTitle];

        NSTextField *emptySub = [NSTextField labelWithString:[NSString stringWithFormat:@"输入 f %@ 可调用 Spotlight 搜索本地文件", query]];
        emptySub.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular];
        emptySub.textColor = dark ? OBColorRGBA(0x64748B, 1.0) : OBColorRGBA(0x64748B, 1.0);
        emptySub.alignment = NSTextAlignmentCenter;
        emptySub.frame = NSMakeRect(40, 64, panelW - 80.0, 18);
        [self.bodyDocView addSubview:emptySub];

        self.bodyDocView.frame = NSMakeRect(0, 0, panelW, 130);
        [self resizePanelKeepingTopAnchorToHeight:184.0 repositionToMouseScreen:reposition];
        return;
    }

    CGFloat curY = 8.0;
    for (NSInteger i = 0; i < (NSInteger)items.count; i++) {
        NSView *rowView = [self buildResultRowViewForItem:items[i] index:i yOffset:curY isRecentList:NO panelWidth:panelW];
        [self.bodyDocView addSubview:rowView];
        curY += 48.0;
    }
    CGFloat docH = curY + 8.0;
    self.bodyDocView.frame = NSMakeRect(0, 0, panelW, docH);

    NSInteger maxVisRows = (scr && scr.visibleFrame.size.height >= 1200.0) ? 10 : 8;
    NSInteger visCount = MIN((NSInteger)items.count, maxVisRows);
    CGFloat targetWinH = fmin(maxSearchH, 53.0 + visCount * 48.0 + 16.0);
    [self resizePanelKeepingTopAnchorToHeight:targetWinH repositionToMouseScreen:reposition];
    [self scrollSelectedRowToVisible];
}

- (NSView *)buildResultRowViewForItem:(NSDictionary *)item index:(NSInteger)idx yOffset:(CGFloat)yOffset isRecentList:(BOOL)isRecentList panelWidth:(CGFloat)panelW {
    BOOL dark = [self isDarkActive];
    __weak typeof(self) weakSelf = self;
    CGFloat rowW = panelW - 24.0;

    OBClickableItemView *row = [[OBClickableItemView alloc] initWithFrame:NSMakeRect(12, yOffset, rowW, 46)];
    row.itemIndex = idx;
    __weak OBClickableItemView *weakRow = row;
    row.onDrawBlock = ^(NSRect dirtyRect) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        BOOL isSel = (!isRecentList && strongSelf.selectedIndex == weakRow.itemIndex);
        if (isSel) {
            NSColor *fill = dark ? OBColorRGBA(0x6366F1, 0.22) : OBColorRGBA(0xEEF2FF, 0.96);
            NSColor *stroke = dark ? OBColorRGBA(0x6366F1, 0.42) : OBColorRGBA(0x6366F1, 0.28);
            NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(weakRow.bounds, 0.5, 0.5) xRadius:11 yRadius:11];
            [fill setFill];
            [bp fill];
            [stroke setStroke];
            bp.lineWidth = 1.0;
            [bp stroke];
        } else if (weakRow.hovered) {
            NSColor *fill = dark ? OBColorRGBA(0x1E293B, 0.55) : OBColorRGBA(0xE2E8F0, 0.55);
            [fill setFill];
            [[NSBezierPath bezierPathWithRoundedRect:weakRow.bounds xRadius:11 yRadius:11] fill];
        }
    };
    row.onHover = ^(NSInteger hoveredIdx) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || isRecentList) return;
        if (strongSelf.selectedIndex != hoveredIdx) {
            strongSelf.selectedIndex = hoveredIdx;
            for (NSView *v in strongSelf.bodyDocView.subviews) {
                [v setNeedsDisplay:YES];
            }
        }
    };
    row.onClick = ^(NSInteger clickedIdx, BOOL cmdHeld) {
        [weakSelf triggerItemAtIndex:clickedIdx cmdHeld:cmdHeld tabPressed:NO];
    };

    // Icon (32x32)
    NSImage *iconImg = OBCreateBadgeIcon(item[@"id"], item[@"icon"], item[@"category"], item[@"action_payload"], 32.0, self.iconCache);
    NSImageView *iv = [[NSImageView alloc] initWithFrame:NSMakeRect(12, 7, 32, 32)];
    iv.image = iconImg;
    [row addSubview:iv];

    // Title
    NSString *rawTitle = [item[@"title"] description] ?: @"";
    NSString *cleanTitle = [rawTitle stringByReplacingOccurrencesOfString:@"uTools 插件中心与沙箱挂载" withString:@"插件市场"];
    BOOL isCalc = [item[@"category"] isEqualToString:@"calc"];

    NSTextField *titleLbl = [NSTextField labelWithString:cleanTitle];
    titleLbl.font = isCalc ? [NSFont monospacedSystemFontOfSize:13.5 weight:NSFontWeightSemibold]
                           : [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium];
    titleLbl.textColor = isCalc ? OBColorRGBA(0x6366F1, 1.0)
                                : (dark ? OBColorRGBA(0xF8FAFC, 1.0) : OBColorRGBA(0x0F172A, 1.0));
    titleLbl.lineBreakMode = NSLineBreakByTruncatingTail;
    [titleLbl sizeToFit];
    CGFloat maxTitleW = rowW - 296.0;
    CGFloat titleW = fmin(titleLbl.frame.size.width, maxTitleW);
    titleLbl.frame = NSMakeRect(54, 5, titleW, 18);
    [row addSubview:titleLbl];

    // Optional Category Badge Pill
    NSString *badge = ([item[@"badge"] isKindOfClass:[NSString class]]) ? item[@"badge"] : nil;
    if (badge.length > 0) {
        NSTextField *badgeLbl = [NSTextField labelWithString:badge];
        badgeLbl.font = [NSFont systemFontOfSize:10.0 weight:NSFontWeightMedium];
        badgeLbl.textColor = dark ? OBColorRGBA(0xA5B4FC, 1.0) : OBColorRGBA(0x4F46E5, 1.0);
        [badgeLbl sizeToFit];
        CGFloat bw = badgeLbl.frame.size.width + 10.0;
        OBFlippedView *pill = [[OBFlippedView alloc] initWithFrame:NSMakeRect(54 + titleW + 8, 6, bw, 16)];
        pill.wantsLayer = YES;
        pill.layer.cornerRadius = 4.0;
        pill.layer.backgroundColor = (dark ? OBColorRGBA(0x6366F1, 0.18) : OBColorRGBA(0xEEF2FF, 1.0)).CGColor;
        pill.layer.borderWidth = 0.5;
        pill.layer.borderColor = OBColorRGBA(0x6366F1, 0.35).CGColor;
        badgeLbl.frame = NSMakeRect(5, 1, bw - 10.0, 14);
        [pill addSubview:badgeLbl];
        [row addSubview:pill];
    }

    // Subtitle
    NSString *subText = ([item[@"subtitle"] isKindOfClass:[NSString class]]) ? item[@"subtitle"] : @"";
    NSTextField *subLbl = [NSTextField labelWithString:subText];
    subLbl.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular];
    subLbl.textColor = dark ? OBColorRGBA(0x94A3B8, 1.0) : OBColorRGBA(0x64748B, 1.0);
    subLbl.lineBreakMode = NSLineBreakByTruncatingTail;
    subLbl.frame = NSMakeRect(54, 25, rowW - 206.0, 15);
    [row addSubview:subLbl];

    // Right Live 2FA TOTP Code OR Return Key Hint
    NSString *totpCode = ([item[@"totpCode"] isKindOfClass:[NSString class]]) ? item[@"totpCode"] : nil;
    if (totpCode.length >= 6) {
        NSString *fmtCode = [NSString stringWithFormat:@"%@ %@  (%@s)",
                             [totpCode substringToIndex:3],
                             [totpCode substringFromIndex:3],
                             item[@"totpRemaining"] ?: @"30"];
        NSTextField *codeLbl = [NSTextField labelWithString:fmtCode];
        codeLbl.font = [NSFont monospacedDigitSystemFontOfSize:12.5 weight:NSFontWeightBold];
        codeLbl.textColor = dark ? OBColorRGBA(0xA5B4FC, 1.0) : OBColorRGBA(0x4338CA, 1.0);
        [codeLbl sizeToFit];
        CGFloat cw = codeLbl.frame.size.width + 16.0;
        codeLbl.frame = NSMakeRect(rowW - 12.0 - cw, 14, cw, 18);
        [row addSubview:codeLbl];
    } else {
        NSString *cat = item[@"category"] ?: @"";
        NSString *rightHint = ([cat isEqualToString:@"app"] || [cat isEqualToString:@"file"]) ? @"⌘↵ 定位   ↵" : @"↵";
        NSTextField *enterLbl = [NSTextField labelWithString:rightHint];
        enterLbl.font = [NSFont monospacedSystemFontOfSize:10.5 weight:NSFontWeightMedium];
        enterLbl.textColor = dark ? OBColorRGBA(0x64748B, 0.9) : OBColorRGBA(0x94A3B8, 0.95);
        enterLbl.alignment = NSTextAlignmentRight;
        enterLbl.frame = NSMakeRect(rowW - 126.0, 15, 112, 16);
        [row addSubview:enterLbl];
    }

    return row;
}

- (void)scrollSelectedRowToVisible {
    if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)self.currentItems.count) return;
    CGFloat panelW = fmax(860.0, self.panel.frame.size.width);
    NSRect rowRect = NSMakeRect(0, 8.0 + self.selectedIndex * 48.0, panelW, 52.0);
    [self.bodyDocView scrollRectToVisible:rowRect];
    for (NSView *v in self.bodyDocView.subviews) {
        [v setNeedsDisplay:YES];
    }
}

- (void)triggerItemAtIndex:(NSInteger)idx cmdHeld:(BOOL)cmdHeld tabPressed:(BOOL)tabPressed {
    if (idx < 0 || idx >= (NSInteger)self.currentItems.count) return;
    NSDictionary *item = self.currentItems[idx];
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:item options:0 error:nil];
    if (!jsonData) return;
    NSString *jsonStr = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    if (jsonStr) {
        rust_native_execute_item([jsonStr UTF8String], cmdHeld, tabPressed);
    }
}

- (void)showToast:(NSString *)msg {
    if (!msg || msg.length == 0) return;
    self.toastLabel.stringValue = [NSString stringWithFormat:@"✓  %@", msg];
    [self.toastLabel sizeToFit];
    CGFloat panelW = fmax(860.0, self.panel.frame.size.width);
    CGFloat w = fmin(panelW - 100.0, fmax(200.0, self.toastLabel.frame.size.width + 32.0));
    self.toastPillView.frame = NSMakeRect(round((panelW - w) / 2.0), 11, w, 30);
    self.toastLabel.frame = NSMakeRect(12, 6, w - 24.0, 18);
    self.toastPillView.hidden = NO;
    [self.toastPillView setNeedsDisplay:YES];

    uint64_t seq = ++self.toastSeq;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.toastSeq == seq) {
            self.toastPillView.hidden = YES;
        }
    });
}

// ============================================================================
// NSTextFieldDelegate & Native Chinese IME-Safe Key Handling
// ============================================================================
- (void)controlTextDidChange:(NSNotification *)obj {
    // Check if spaceToOpen is enabled
    NSString *val = self.searchField.stringValue ?: @"";
    NSText *editor = [self.panel fieldEditor:NO forObject:self.searchField];
    BOOL composing = ([editor isKindOfClass:[NSTextView class]] && [(NSTextView *)editor hasMarkedText]);
    if (!composing && self.spaceToOpen && [val hasSuffix:@" "] && val.length > 1) {
        NSString *beforeSpace = [val substringToIndex:val.length - 1];
        NSString *trimBefore = [beforeSpace stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (![trimBefore.lowercaseString isEqualToString:@"f"] &&
            ![trimBefore.lowercaseString isEqualToString:@"find"] &&
            ![trimBefore.lowercaseString isEqualToString:@"ai"] &&
            ![trimBefore.lowercaseString isEqualToString:@"port"] &&
            ![trimBefore.lowercaseString isEqualToString:@"kill"] &&
            self.currentItems.count > 0) {
            self.searchField.stringValue = beforeSpace;
            [self triggerItemAtIndex:self.selectedIndex cmdHeld:NO tabPressed:NO];
            return;
        }
    }

    self.selectedIndex = 0;
    [self reloadContentForCurrentQuery];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)commandSelector {
    // CRITICAL: If macOS Chinese/Japanese IME has active marked (pre-edit) text, NEVER hijack keys!
    if ([textView hasMarkedText]) {
        return NO;
    }

    NSString *trimmed = [(self.searchField.stringValue ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    if (commandSelector == @selector(moveDown:)) {
        if (trimmed.length > 0 && self.currentItems.count > 0) {
            self.selectedIndex = (self.selectedIndex + 1) % (NSInteger)self.currentItems.count;
            [self scrollSelectedRowToVisible];
            return YES;
        }
    } else if (commandSelector == @selector(moveUp:)) {
        if (trimmed.length > 0 && self.currentItems.count > 0) {
            NSInteger cnt = (NSInteger)self.currentItems.count;
            self.selectedIndex = (self.selectedIndex - 1 + cnt) % cnt;
            [self scrollSelectedRowToVisible];
            return YES;
        }
    } else if (commandSelector == @selector(insertNewline:)) {
        if (trimmed.length > 0 && self.currentItems.count > 0) {
            BOOL cmdHeld = ([NSEvent modifierFlags] & NSEventModifierFlagCommand) != 0;
            [self triggerItemAtIndex:self.selectedIndex cmdHeld:cmdHeld tabPressed:NO];
            return YES;
        }
        return YES;
    } else if (commandSelector == @selector(insertTab:)) {
        if (trimmed.length > 0 && self.currentItems.count > 0) {
            NSDictionary *cur = self.currentItems[self.selectedIndex];
            if ([cur[@"id"] isEqualToString:@"quick:math"]) {
                [self triggerItemAtIndex:self.selectedIndex cmdHeld:NO tabPressed:YES];
                return YES;
            }
            self.selectedIndex = (self.selectedIndex + 1) % (NSInteger)self.currentItems.count;
            [self scrollSelectedRowToVisible];
            return YES;
        }
    } else if (commandSelector == @selector(cancelOperation:)) {
        if (self.searchField.stringValue.length > 0) {
            self.searchField.stringValue = @"";
            self.clearBtn.hidden = YES;
            self.selectedIndex = 0;
            [self reloadContentForCurrentQuery];
        } else if (self.isRecentExpanded) {
            self.isRecentExpanded = NO;
            [self reloadContentForCurrentQuery];
        } else {
            [self hidePanel];
        }
        return YES;
    }
    return NO;
}

@end

// ============================================================================
// Carbon Kernel-Level Global Hotkey Handler (`RegisterEventHotKey`)
// ============================================================================
static OSStatus OBCarbonHotKeyCallback(EventHandlerCallRef nextHandler, EventRef theEvent, void *userData) {
    EventHotKeyID hkID;
    OSStatus err = GetEventParameter(theEvent,
                                     kEventParamDirectObject,
                                     typeEventHotKeyID,
                                     NULL,
                                     sizeof(hkID),
                                     NULL,
                                     &hkID);
    if (err == noErr && hkID.signature == 'OBOX' && hkID.id == 1) {
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        if (now - g_lastHotkeyTriggerAt >= 0.16) {
            g_lastHotkeyTriggerAt = now;
            if ([NSThread isMainThread]) {
                rust_on_global_hotkey_triggered();
            } else {
                dispatch_async(dispatch_get_main_queue(), ^{
                    rust_on_global_hotkey_triggered();
                });
            }
        }
    }
    return noErr;
}

// ============================================================================
// Exported C Functions for Rust
// ============================================================================
void omnibox_macos_init_native_core(void) {
    void (^initBlock)(void) = ^{
        // 1. Disable macOS App Nap & Timer Throttling while STILL allowing idle display/system sleep!
        if (!g_appNapActivityToken) {
            NSActivityOptions opts = NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical;
            g_appNapActivityToken = [[NSProcessInfo processInfo] beginActivityWithOptions:opts
                                                                                   reason:@"OmniBox Instant Native Global Hotkey Launcher"];
        }

        // 2. Install Carbon Kernel EventHotKey Handler (0% idle CPU, sub-millisecond interrupt!)
        if (!g_carbonEventHandlerRef) {
            EventTypeSpec eventType;
            eventType.eventClass = kEventClassKeyboard;
            eventType.eventKind = kEventHotKeyPressed;
            InstallApplicationEventHandler(&OBCarbonHotKeyCallback, 1, &eventType, NULL, &g_carbonEventHandlerRef);
        }

        // 3. Instantiate Native AppKit Search Panel Controller
        if (!g_launcherCtrl) {
            g_launcherCtrl = [[OBNativeLauncherController alloc] init];
        }

        // 4. Local Command+1..9 / Command+, / Command+D / Command+W / Command+H shortcuts when Native Panel is Key
        if (!g_localKeyMonitor) {
            g_localKeyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent * _Nullable(NSEvent * _Nonnull event) {
                if (!g_launcherCtrl || !g_launcherCtrl.panel.isKeyWindow) {
                    return event;
                }
                NSEventModifierFlags mods = [event modifierFlags] & NSEventModifierFlagDeviceIndependentFlagsMask;
                BOOL cmdOnly = (mods & NSEventModifierFlagCommand) != 0 &&
                               (mods & NSEventModifierFlagShift) == 0 &&
                               (mods & NSEventModifierFlagOption) == 0 &&
                               (mods & NSEventModifierFlagControl) == 0;
                if (cmdOnly) {
                    NSString *ch = [[event charactersIgnoringModifiers] lowercaseString];
                    NSDictionary<NSString *, NSString *> *shortcutMap = @{
                        @"1": @"calc-pad",
                        @"2": @"json-studio",
                        @"3": @"diff-viewer",
                        @"4": @"authenticator",
                        @"5": @"password-vault",
                        @"6": @"ip-studio",
                        @"7": @"port-studio",
                        @"8": @"unit-converter",
                        @"9": @"ai-studio",
                        @"0": @"utools-hub",
                        @",": @"user-center",
                    };
                    NSString *targetPlugin = shortcutMap[ch];
                    if (targetPlugin) {
                        rust_native_open_shortcut_plugin([targetPlugin UTF8String], false);
                        return nil;
                    }
                    if ([ch isEqualToString:@"d"]) {
                        if (g_launcherCtrl.currentItems.count > 0 &&
                            g_launcherCtrl.selectedIndex >= 0 &&
                            g_launcherCtrl.selectedIndex < (NSInteger)g_launcherCtrl.currentItems.count) {
                            NSDictionary *cur = g_launcherCtrl.currentItems[g_launcherCtrl.selectedIndex];
                            if ([cur[@"category"] isEqualToString:@"plugin"]) {
                                NSString *pid = cur[@"action_payload"];
                                if ([pid isKindOfClass:[NSString class]] && pid.length > 0) {
                                    rust_native_open_shortcut_plugin([pid UTF8String], true);
                                    return nil;
                                }
                            }
                        }
                    } else if ([ch isEqualToString:@"w"] || [ch isEqualToString:@"h"]) {
                        [g_launcherCtrl hidePanel];
                        return nil;
                    }
                }
                return event;
            }];
        }

        // 5. Event-driven NSApplicationDidBecomeActiveNotification (replaces 36ms polling for Cmd+Tab detached windows!)
        [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            rust_on_app_became_active();
        }];

        // 6. Event-driven Global Mouse Down/Up Monitor (0% idle CPU! Only fires when a mouse button is actually clicked!)
        if (!g_mouseDownMonitor) {
            NSEventMask downMask = NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown;
            g_mouseDownMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:downMask handler:^(NSEvent * _Nonnull event) {
                // Convert Cocoa bottom-left mouse location to CoreGraphics top-left screen coordinates
                NSScreen *primary = [NSScreen screens].firstObject;
                CGFloat mainH = primary ? primary.frame.size.height : 900.0;
                NSPoint loc = [NSEvent mouseLocation];
                double cgX = loc.x;
                double cgY = mainH - loc.y;

                // Notify Rust for WebView workbench blur-hide check
                rust_on_global_mouse_down(cgX, cgY);

                // Event-driven Super Panel Long-Press Detection
                if (!g_superPanelEnabled) return;
                NSEventType et = event.type;
                NSEventModifierFlags flags = [event modifierFlags];
                BOOL ctrl = (flags & NSEventModifierFlagControl) != 0;
                BOOL cmd = (flags & NSEventModifierFlagCommand) != 0;
                BOOL opt = (flags & NSEventModifierFlagOption) != 0;

                BOOL matchTrigger = NO;
                if (g_superPanelTriggerMode == 1) {
                    matchTrigger = (et == NSEventTypeOtherMouseDown);
                } else if (g_superPanelTriggerMode == 2) {
                    matchTrigger = (et == NSEventTypeRightMouseDown && ctrl);
                } else {
                    matchTrigger = (et == NSEventTypeRightMouseDown && !ctrl && !cmd && !opt);
                }

                if (matchTrigger) {
                    uint64_t seq = ++g_spHoldSeq;
                    g_spPressPt = CGPointMake(loc.x, loc.y);
                    uint64_t holdMs = g_superPanelHoldMs;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(holdMs * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                        if (g_spHoldSeq != seq) return;
                        NSUInteger pressedBtns = [NSEvent pressedMouseButtons];
                        BOOL stillDown = (g_superPanelTriggerMode == 1) ? ((pressedBtns & (1 << 2)) != 0)
                                                                        : ((pressedBtns & (1 << 1)) != 0);
                        if (!stillDown) return;
                        NSPoint curLoc = [NSEvent mouseLocation];
                        double dist = hypot(curLoc.x - g_spPressPt.x, curLoc.y - g_spPressPt.y);
                        if (dist <= 6.0) {
                            rust_on_super_panel_triggered();
                        }
                    });
                }
            }];
        }

        if (!g_mouseUpMonitor) {
            NSEventMask upMask = NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp | NSEventMaskOtherMouseUp;
            g_mouseUpMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:upMask handler:^(NSEvent * _Nonnull event) {
                g_spHoldSeq++;
            }];
        }
    };

    if ([NSThread isMainThread]) {
        initBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), initBlock);
    }
}

int omnibox_macos_register_hotkey(uint32_t key_code, uint32_t carbon_modifiers, bool enable_double_cmd) {
    __block int resultStatus = 0;
    void (^regBlock)(void) = ^{
        if (g_carbonHotKeyRef) {
            UnregisterEventHotKey(g_carbonHotKeyRef);
            g_carbonHotKeyRef = NULL;
        }
        if (g_flagsChangedMonitor) {
            [NSEvent removeMonitor:g_flagsChangedMonitor];
            g_flagsChangedMonitor = nil;
        }
        g_doubleCmdEnabled = enable_double_cmd;

        if (!enable_double_cmd) {
            EventHotKeyID hkID;
            hkID.signature = 'OBOX';
            hkID.id = 1;
            OSStatus status = RegisterEventHotKey(key_code,
                                                  carbon_modifiers,
                                                  hkID,
                                                  GetApplicationEventTarget(),
                                                  0,
                                                  &g_carbonHotKeyRef);
            resultStatus = (int)status;
        } else {
            // Event-driven FlagsChanged monitor ONLY if user explicitly switches setting back to Double Command (⌘⌘)
            g_prevCmdDown = false;
            g_lastCleanCmdRelease = 0;
            g_flagsChangedMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskFlagsChanged | NSEventMaskKeyDown) handler:^(NSEvent * _Nonnull event) {
                if (event.type == NSEventTypeKeyDown) {
                    g_cmdTainted = true;
                    return;
                }
                NSEventModifierFlags flags = [event modifierFlags];
                bool cmd = (flags & NSEventModifierFlagCommand) != 0;
                bool other = (flags & (NSEventModifierFlagOption | NSEventModifierFlagControl | NSEventModifierFlagShift)) != 0;
                NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];

                if (cmd && !g_prevCmdDown) {
                    g_cmdPressStart = now;
                    g_cmdTainted = other;
                    // Instant trigger on SECOND Command key-down edge if within 360ms of clean first tap!
                    if (!other && g_lastCleanCmdRelease > 0 && (now - g_lastCleanCmdRelease) <= 0.36 && (now - g_lastHotkeyTriggerAt) > 0.22) {
                        g_lastCleanCmdRelease = 0;
                        g_lastHotkeyTriggerAt = now;
                        g_cmdTainted = true;
                        rust_on_global_hotkey_triggered();
                    }
                } else if (cmd && other) {
                    g_cmdTainted = true;
                } else if (!cmd && g_prevCmdDown) {
                    NSTimeInterval held = now - g_cmdPressStart;
                    if (!g_cmdTainted && held >= 0.004 && held <= 0.35) {
                        g_lastCleanCmdRelease = now;
                    } else {
                        g_lastCleanCmdRelease = 0;
                    }
                }
                g_prevCmdDown = cmd;
            }];
            resultStatus = 0;
        }
    };

    if ([NSThread isMainThread]) {
        regBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), regBlock);
    }
    return resultStatus;
}

void omnibox_macos_sync_launcher_config(const char *config_json) {
    if (!config_json) return;
    NSString *jsonStr = [NSString stringWithUTF8String:config_json];
    if (!jsonStr) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        NSData *data = [jsonStr dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *cfg = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![cfg isKindOfClass:[NSDictionary class]]) return;

        if ([cfg[@"superPanelEnabled"] isKindOfClass:[NSNumber class]]) {
            g_superPanelEnabled = [cfg[@"superPanelEnabled"] boolValue];
        }
        if ([cfg[@"superPanelHoldMs"] isKindOfClass:[NSNumber class]]) {
            g_superPanelHoldMs = [cfg[@"superPanelHoldMs"] unsignedLongLongValue];
        }
        if ([cfg[@"superPanelTriggerMode"] isKindOfClass:[NSNumber class]]) {
            g_superPanelTriggerMode = [cfg[@"superPanelTriggerMode"] unsignedIntValue];
        }

        if (!g_launcherCtrl) return;
        if ([cfg[@"themeMode"] isKindOfClass:[NSString class]]) g_launcherCtrl.themeMode = cfg[@"themeMode"];
        if ([cfg[@"windowOpacity"] isKindOfClass:[NSNumber class]]) g_launcherCtrl.windowOpacityPct = [cfg[@"windowOpacity"] doubleValue];
        if ([cfg[@"hideOnBlur"] isKindOfClass:[NSNumber class]]) g_launcherCtrl.hideOnBlur = [cfg[@"hideOnBlur"] boolValue];
        if ([cfg[@"showRecentInSearch"] isKindOfClass:[NSNumber class]]) g_launcherCtrl.showRecentInSearch = [cfg[@"showRecentInSearch"] boolValue];
        if ([cfg[@"searchBarMode"] isKindOfClass:[NSString class]]) g_launcherCtrl.searchBarMode = cfg[@"searchBarMode"];
        if ([cfg[@"searchPlaceholder"] isKindOfClass:[NSString class]]) g_launcherCtrl.searchPlaceholder = cfg[@"searchPlaceholder"];
        if ([cfg[@"spaceToOpen"] isKindOfClass:[NSNumber class]]) g_launcherCtrl.spaceToOpen = [cfg[@"spaceToOpen"] boolValue];
        if ([cfg[@"autoClearWindow"] isKindOfClass:[NSString class]]) g_launcherCtrl.autoClearWindow = cfg[@"autoClearWindow"];
        if ([cfg[@"autoPasteWindow"] isKindOfClass:[NSString class]]) g_launcherCtrl.autoPasteWindow = cfg[@"autoPasteWindow"];

        [g_launcherCtrl applyThemeColors];
        if (g_launcherCtrl.panel.isVisible) {
            [g_launcherCtrl reloadContentForCurrentQuery];
        }
    });
}

void omnibox_macos_show_native_launcher(const char *initial_query_or_null, bool select_all) {
    NSString *optQuery = initial_query_or_null ? [NSString stringWithUTF8String:initial_query_or_null] : nil;
    void (^showBlock)(void) = ^{
        if (!g_launcherCtrl) {
            g_launcherCtrl = [[OBNativeLauncherController alloc] init];
        }
        [g_launcherCtrl summonWithOptionalQuery:optQuery selectAll:select_all];
    };
    if ([NSThread isMainThread]) {
        showBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), showBlock);
    }
}

void omnibox_macos_hide_native_launcher(void) {
    void (^hideBlock)(void) = ^{
        if (g_launcherCtrl) {
            [g_launcherCtrl hidePanel];
        }
    };
    if ([NSThread isMainThread]) {
        hideBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), hideBlock);
    }
}

bool omnibox_macos_is_native_launcher_visible(void) {
    if (!g_launcherCtrl || !g_launcherCtrl.panel) return false;
    return g_launcherCtrl.panel.isVisible && g_launcherCtrl.panel.isOnActiveSpace;
}

bool omnibox_macos_is_native_launcher_key(void) {
    if (!g_launcherCtrl || !g_launcherCtrl.panel) return false;
    return g_launcherCtrl.panel.isVisible && g_launcherCtrl.panel.isKeyWindow && g_launcherCtrl.panel.isOnActiveSpace;
}

void omnibox_macos_get_native_launcher_top_left(double *out_cocoa_x, double *out_cocoa_top_y, bool *out_valid) {
    if (!g_launcherCtrl || !g_launcherCtrl.panel || g_launcherCtrl.panel.frame.size.width < 100.0) {
        if (out_valid) *out_valid = false;
        return;
    }
    NSRect f = g_launcherCtrl.panel.frame;
    if (out_cocoa_x) *out_cocoa_x = f.origin.x;
    if (out_cocoa_top_y) *out_cocoa_top_y = f.origin.y + f.size.height;
    if (out_valid) *out_valid = true;
}

void omnibox_macos_show_native_toast(const char *message_utf8) {
    if (!message_utf8) return;
    NSString *msg = [NSString stringWithUTF8String:message_utf8];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_launcherCtrl && g_launcherCtrl.panel.isVisible) {
            [g_launcherCtrl showToast:msg];
        }
    });
}

void omnibox_macos_refresh_native_results(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_launcherCtrl && g_launcherCtrl.panel.isVisible) {
            [g_launcherCtrl reloadContentForCurrentQuery];
        }
    });
}
