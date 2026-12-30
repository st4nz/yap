#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ServiceManagement/ServiceManagement.h>

extern void vk_updater_start(void);
extern void vk_updater_check_now(void);

typedef void (*vk_key_cb_t)(int key_index);
typedef void (*vk_bool_cb_t)(int value);
typedef void (*vk_void_cb_t)(void);

static vk_key_cb_t g_key_cb = NULL;
static vk_bool_cb_t g_enter_cb = NULL;
static vk_void_cb_t g_start_cb = NULL;
static vk_void_cb_t g_stop_cb = NULL;
static vk_void_cb_t g_toggle_cb = NULL;
static vk_void_cb_t g_quit_cb = NULL;

static const CGFloat kPopW = 288.0;
#define kWaveBars 14

static NSArray<NSString *> *vk_key_labels(void) {
    return @[
        @"Right Option",
        @"Right Command",
        @"Right Control",
        @"Fn",
        @"F18",
        @"F19"
    ];
}

static BOOL vk_has_mic(void) {
    return [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
}

static BOOL vk_has_ax(void) {
    return AXIsProcessTrusted();
}

static BOOL vk_has_input(void) {
    if (@available(macOS 10.15, *)) {
        return CGPreflightListenEventAccess();
    }
    return YES;
}

static NSImage *vk_tinted_symbol(NSString *name, NSColor *color, NSString *desc) {
    if (@available(macOS 11.0, *)) {
        NSImage *img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:desc];
        if (img) {
            NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithHierarchicalColor:color];
            return [img imageWithSymbolConfiguration:cfg];
        }
    }
    return nil;
}

static void vk_activate_app(void) {
    if (@available(macOS 14.0, *)) {
        [NSApp activate];
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [NSApp activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
    }
}

static NSBox *vk_separator(CGFloat x, CGFloat y, CGFloat w) {
    NSBox *sep = [[NSBox alloc] initWithFrame:NSMakeRect(x, y, w, 1.0)];
    sep.boxType = NSBoxSeparator;
    return sep;
}

// ---------- Floating Non-Activating Pill ----------

@interface VKPillPanel : NSPanel
@end

@implementation VKPillPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

static CGColorRef vk_pill_idle_bg(void) {
    NSAppearance *app = [NSApp effectiveAppearance];
    BOOL dark = [app bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] == NSAppearanceNameDarkAqua;
    return dark
        ? [[NSColor colorWithWhite:0.12 alpha:0.90] CGColor]
        : [[NSColor colorWithWhite:0.97 alpha:0.92] CGColor];
}

static CGColorRef vk_pill_idle_border(void) {
    NSAppearance *app = [NSApp effectiveAppearance];
    BOOL dark = [app bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] == NSAppearanceNameDarkAqua;
    return dark
        ? [[NSColor colorWithWhite:1.0 alpha:0.18] CGColor]
        : [[NSColor colorWithWhite:0.0 alpha:0.14] CGColor];
}

@interface VKPillView : NSView
@property (assign) NSPoint dragStartScreen;
@property (assign) NSPoint dragStartOrigin;
@property (assign) BOOL didDrag;
@property (weak) NSMenu *contextMenu;
@end

@implementation VKPillView

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

- (void)mouseDown:(NSEvent *)event {
    (void)event;
    self.dragStartScreen = [NSEvent mouseLocation];
    self.dragStartOrigin = self.window.frame.origin;
    self.didDrag = NO;
}

- (void)mouseDragged:(NSEvent *)event {
    (void)event;
    NSPoint now = [NSEvent mouseLocation];
    CGFloat dx = now.x - self.dragStartScreen.x;
    CGFloat dy = now.y - self.dragStartScreen.y;
    if (!self.didDrag && (fabs(dx) > 3.0 || fabs(dy) > 3.0)) {
        self.didDrag = YES;
    }
    if (self.didDrag) {
        [self.window setFrameOrigin:NSMakePoint(self.dragStartOrigin.x + dx, self.dragStartOrigin.y + dy)];
    }
}

- (void)mouseUp:(NSEvent *)event {
    (void)event;
    if (self.didDrag) {
        NSPoint origin = self.window.frame.origin;
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setDouble:origin.x forKey:@"pillX"];
        [ud setDouble:origin.y forKey:@"pillY"];
        [ud setBool:YES forKey:@"pillSaved"];
    } else if (g_toggle_cb) {
        g_toggle_cb();
    }
}

- (void)rightMouseDown:(NSEvent *)event {
    if (self.contextMenu) {
        [NSMenu popUpContextMenu:self.contextMenu withEvent:event forView:self];
    }
}

@end

// ---------- Subtle Native Level Meter ----------

@interface VKLevelMeter : NSView {
    float _bars[kWaveBars];
    float _target;
    BOOL _listening;
    NSTimer *_timer;
    float _phase;
}
- (void)setMicLevel:(float)level;
- (void)setListening:(BOOL)listening;
- (void)stopTimer;
@end

@implementation VKLevelMeter

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        for (NSInteger i = 0; i < kWaveBars; i++) _bars[i] = 0.12f;
    }
    return self;
}

- (void)setMicLevel:(float)level {
    _target = fmaxf(0.0f, fminf(1.0f, level));
}

- (void)setListening:(BOOL)listening {
    if (_listening == listening) return;
    _listening = listening;
    if (_listening) {
        if (!_timer) {
            _timer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 24.0)
                                                      target:self
                                                    selector:@selector(tick)
                                                    userInfo:nil
                                                     repeats:YES];
        }
    } else {
        _target = 0.0f;
        for (NSInteger i = 0; i < kWaveBars; i++) _bars[i] = 0.12f;
        [self stopTimer];
        [self setNeedsDisplay:YES];
    }
}

- (void)stopTimer {
    if (_timer) {
        [_timer invalidate];
        _timer = nil;
    }
}

- (void)tick {
    _phase += 0.30f;
    for (NSInteger i = 0; i < kWaveBars; i++) {
        float c = (float)(kWaveBars - 1) * 0.5f;
        float d = fabsf((float)i - c) / c;
        float env = 1.0f - (d * d * 0.55f);
        float w = 0.65f + 0.35f * sinf(_phase + (float)i * 0.85f);
        float goal = fmaxf(0.14f, _target * env * w);
        _bars[i] = _bars[i] * 0.55f + goal * 0.45f;
    }
    [self setNeedsDisplay:YES];
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = self.bounds;
    CGFloat barW = 2.5;
    CGFloat gap = (b.size.width - barW * kWaveBars) / (kWaveBars - 1);
    CGFloat midY = NSMidY(b);
    NSColor *fill = _listening ? [NSColor systemRedColor] : [NSColor tertiaryLabelColor];

    for (NSInteger i = 0; i < kWaveBars; i++) {
        CGFloat h = MAX(2.5, b.size.height * _bars[i]);
        NSRect r = NSMakeRect((CGFloat)i * (barW + gap), midY - h * 0.5, barW, h);
        NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:r xRadius:1.25 yRadius:1.25];
        [fill setFill];
        [p fill];
    }
}

@end

// ---------- Push-to-Talk Button (never steals focus) ----------

@interface VKPTTButton : NSButton
@end

@implementation VKPTTButton

- (BOOL)acceptsFirstResponder {
    return NO;
}

- (void)mouseDown:(NSEvent *)event {
    (void)event;
    if (!self.enabled) return;

    self.highlighted = YES;
    self.title = @"Listening…";
    self.bezelColor = [NSColor systemRedColor];
    if (g_start_cb) g_start_cb();

    while (YES) {
        NSEvent *next = [self.window nextEventMatchingMask:(NSEventMaskLeftMouseUp | NSEventMaskLeftMouseDragged)];
        if (next.type == NSEventTypeLeftMouseUp) {
            break;
        }
    }

    if (g_stop_cb) g_stop_cb();
    self.highlighted = NO;
    self.title = @"Hold to Talk";
    self.bezelColor = nil;
}

@end

// ---------- Main Delegate ----------

@interface VKMenuDelegate : NSObject <NSApplicationDelegate, NSPopoverDelegate>
@property (strong) NSStatusItem *statusItem;
@property (strong) NSPopover *popover;
@property (strong) NSMenu *pillMenu;
@property (strong) NSMenuItem *enterMenuItem;

@property (strong) VKPillPanel *pillPanel;
@property (strong) VKPillView *pillView;
@property (strong) NSImageView *pillIcon;
@property (strong) NSTextField *pillLabel;

@property (strong) NSView *popRoot;
@property (strong) NSTextField *titleLabel;
@property (strong) NSTextField *subtitleLabel;
@property (strong) NSTextField *stateText;
@property (strong) NSBox *headerSep;
@property (strong) NSView *permsAllGoodRow;
@property (strong) NSView *permsMissingBox;
@property (strong) NSArray<NSImageView *> *permIcons;
@property (strong) NSArray<NSButton *> *permButtons;
@property (strong) NSView *bottomStack;
@property (strong) VKLevelMeter *levelMeter;
@property (strong) NSTextField *testInputField;
@property (strong) NSPopUpButton *keyPopup;
@property (strong) NSSwitch *enterSwitch;
@property (strong) NSSwitch *pillSwitch;
@property (strong) NSSwitch *loginSwitch;
@property (strong) NSButton *lastCopyBtn;
@property (strong) NSTimer *permPollTimer;

@property (copy) NSString *currentKeyLabel;
@property (copy) NSString *lastTranscript;
@property (assign) int keyIndex;
@property (assign) BOOL autoEnter;
@property (assign) int currentState; // 0 = ready, 1 = listening, 2 = error
@property (assign) BOOL permsExpanded;
@property (assign) BOOL pillEnabled;
@end

@implementation VKMenuDelegate

- (void)setupUI {
    NSArray<NSString *> *labels = vk_key_labels();
    self.currentKeyLabel = labels[MIN(MAX(self.keyIndex, 0), (int)labels.count - 1)];

    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSStatusBarButton *btn = self.statusItem.button;
    if (btn) {
        btn.target = self;
        btn.action = @selector(togglePopover:);
        [btn sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];
    }

    NSMenu *pm = [[NSMenu alloc] initWithTitle:@"Yap"];
    NSMenuItem *openPop = [[NSMenuItem alloc] initWithTitle:@"Open Menu Bar Panel" action:@selector(openPopoverFromMenu:) keyEquivalent:@""];
    openPop.target = self;
    [pm addItem:openPop];

    self.enterMenuItem = [[NSMenuItem alloc] initWithTitle:@"Press Enter after" action:@selector(toggleEnterFromMenu:) keyEquivalent:@""];
    self.enterMenuItem.target = self;
    self.enterMenuItem.state = self.autoEnter ? NSControlStateValueOn : NSControlStateValueOff;
    [pm addItem:self.enterMenuItem];

    NSMenuItem *hidePill = [[NSMenuItem alloc] initWithTitle:@"Hide floating pill" action:@selector(hidePillFromMenu:) keyEquivalent:@""];
    hidePill.target = self;
    [pm addItem:hidePill];

    NSMenuItem *updItem = [[NSMenuItem alloc] initWithTitle:@"Check for updates…" action:@selector(checkForUpdates:) keyEquivalent:@""];
    updItem.target = self;
    [pm addItem:updItem];

    [pm addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit Yap" action:@selector(quitApp:) keyEquivalent:@"q"];
    quitItem.target = self;
    [pm addItem:quitItem];
    self.pillMenu = pm;

    self.pillEnabled = YES;
    [self setupFloatingPill];
    [self updateIconListening:NO error:NO detail:nil];
    vk_updater_start();

    // Only auto-open the popover on launch when setup is needed; otherwise keep RAM minimal.
    if (!(vk_has_mic() && vk_has_ax() && vk_has_input())) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self showPopover];
        });
    }
}

static BOOL vk_launch_at_login_enabled(void) {
    if (@available(macOS 13.0, *)) {
        return [SMAppService mainAppService].status == SMAppServiceStatusEnabled;
    }
    return NO;
}

- (void)setupPopover {
    // Follows system Light/Dark appearance automatically — no forced dark chrome.
    CGFloat pad = 14.0;
    CGFloat innerW = kPopW - pad * 2.0;
    CGFloat bottomH = 296.0;

    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kPopW, 376.0)];
    self.popRoot = root;

    // --- Header (pinned to top via autoresizingMask) ---
    NSTextField *title = [NSTextField labelWithString:@"Yap"];
    title.font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightSemibold];
    title.textColor = [NSColor labelColor];
    [root addSubview:title];
    self.titleLabel = title;

    NSTextField *stateTxt = [NSTextField labelWithString:@"Ready"];
    stateTxt.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium];
    stateTxt.textColor = [NSColor secondaryLabelColor];
    stateTxt.alignment = NSTextAlignmentRight;
    [root addSubview:stateTxt];
    self.stateText = stateTxt;

    NSTextField *sub = [NSTextField labelWithString:[self subtitleText]];
    sub.font = [NSFont systemFontOfSize:11.0];
    sub.textColor = [NSColor secondaryLabelColor];
    [root addSubview:sub];
    self.subtitleLabel = sub;

    NSBox *topSep = vk_separator(pad, 0, innerW);
    [root addSubview:topSep];
    self.headerSep = topSep;

    // --- Permissions: compact single line when all granted ---
    NSView *okRow = [[NSView alloc] initWithFrame:NSMakeRect(pad, 0, innerW, 24.0)];
    okRow.autoresizingMask = NSViewMinYMargin;
    NSImageView *okIcon = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 5, 14, 14)];
    okIcon.image = vk_tinted_symbol(@"checkmark.circle.fill", [NSColor systemGreenColor], @"Ready");
    [okRow addSubview:okIcon];
    NSTextField *okLbl = [NSTextField labelWithString:@"Microphone, Accessibility, Input ready"];
    okLbl.frame = NSMakeRect(20, 4, innerW - 20, 15);
    okLbl.font = [NSFont systemFontOfSize:11.5];
    okLbl.textColor = [NSColor secondaryLabelColor];
    [okRow addSubview:okLbl];
    [root addSubview:okRow];
    self.permsAllGoodRow = okRow;

    // --- Permissions: 3 clean rows only when something is missing ---
    NSView *missBox = [[NSView alloc] initWithFrame:NSMakeRect(pad, 0, innerW, 78.0)];
    missBox.autoresizingMask = NSViewMinYMargin;
    NSArray<NSString *> *pTitles = @[@"Microphone", @"Accessibility", @"Input Monitoring"];
    NSArray<NSString *> *pSels = @[@"fixMicPermission:", @"fixAxPermission:", @"fixInputPermission:"];
    NSMutableArray<NSImageView *> *icons = [NSMutableArray array];
    NSMutableArray<NSButton *> *btns = [NSMutableArray array];

    for (NSUInteger i = 0; i < 3; i++) {
        CGFloat ry = 52.0 - (CGFloat)i * 26.0;
        NSImageView *ic = [[NSImageView alloc] initWithFrame:NSMakeRect(0, ry + 5, 14, 14)];
        [missBox addSubview:ic];
        [icons addObject:ic];

        NSTextField *lbl = [NSTextField labelWithString:pTitles[i]];
        lbl.frame = NSMakeRect(20, ry + 4, 165, 16);
        lbl.font = [NSFont systemFontOfSize:12.0];
        lbl.textColor = [NSColor labelColor];
        [missBox addSubview:lbl];

        NSButton *b = [NSButton buttonWithTitle:@"Allow…" target:self action:NSSelectorFromString(pSels[i])];
        b.frame = NSMakeRect(innerW - 64, ry + 2, 64, 20);
        b.bordered = NO;
        b.alignment = NSTextAlignmentRight;
        b.contentTintColor = [NSColor controlAccentColor];
        b.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
        [missBox addSubview:b];
        [btns addObject:b];
    }
    self.permIcons = icons;
    self.permButtons = btns;
    [root addSubview:missBox];
    self.permsMissingBox = missBox;

    // --- Bottom stack (pinned to bottom) ---
    NSView *bottom = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kPopW, bottomH)];
    bottom.autoresizingMask = NSViewMaxYMargin;
    [root addSubview:bottom];
    self.bottomStack = bottom;

    [bottom addSubview:vk_separator(pad, bottomH - 1.0, innerW)];

    // Test dictation field + minimal level meter + Hold to Talk
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(pad, 216, innerW, 66)];
    field.placeholderString = @"Click here, hold below, and speak…";
    field.font = [NSFont systemFontOfSize:12.5];
    field.bezelStyle = NSTextFieldRoundedBezel;
    field.editable = YES;
    field.selectable = YES;
    field.usesSingleLineMode = NO;
    if ([field.cell isKindOfClass:[NSTextFieldCell class]]) {
        ((NSTextFieldCell *)field.cell).wraps = YES;
        ((NSTextFieldCell *)field.cell).scrollable = YES;
    }
    [bottom addSubview:field];
    self.testInputField = field;

    VKPTTButton *ptt = [[VKPTTButton alloc] initWithFrame:NSMakeRect(pad - 1, 182, 118, 26)];
    ptt.title = @"Hold to Talk";
    ptt.bezelStyle = NSBezelStyleRounded;
    ptt.controlSize = NSControlSizeRegular;
    ptt.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
    [bottom addSubview:ptt];

    VKLevelMeter *meter = [[VKLevelMeter alloc] initWithFrame:NSMakeRect(pad + 126, 188, 72, 14)];
    [bottom addSubview:meter];
    self.levelMeter = meter;

    NSButton *clr = [NSButton buttonWithTitle:@"Clear" target:self action:@selector(clearTestField:)];
    clr.frame = NSMakeRect(kPopW - pad - 48, 182, 48, 26);
    clr.bordered = NO;
    clr.alignment = NSTextAlignmentRight;
    clr.font = [NSFont systemFontOfSize:11.5];
    clr.contentTintColor = [NSColor secondaryLabelColor];
    [bottom addSubview:clr];

    [bottom addSubview:vk_separator(pad, 170, innerW)];

    // Settings rows (native macOS alignment, zero nested card chrome)
    NSTextField *kLbl = [NSTextField labelWithString:@"Trigger key"];
    kLbl.frame = NSMakeRect(pad, 140, 120, 16);
    kLbl.font = [NSFont systemFontOfSize:12.5];
    [bottom addSubview:kLbl];

    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(kPopW - pad - 134, 136, 134, 24) pullsDown:NO];
    popup.controlSize = NSControlSizeSmall;
    [popup addItemsWithTitles:vk_key_labels()];
    [popup selectItemAtIndex:MIN(MAX(self.keyIndex, 0), 5)];
    popup.target = self;
    popup.action = @selector(popupKeyChanged:);
    [bottom addSubview:popup];
    self.keyPopup = popup;

    NSTextField *eLbl = [NSTextField labelWithString:@"Press Enter after"];
    eLbl.frame = NSMakeRect(pad, 108, 160, 16);
    eLbl.font = [NSFont systemFontOfSize:12.5];
    [bottom addSubview:eLbl];

    NSSwitch *eSw = [[NSSwitch alloc] initWithFrame:NSMakeRect(kPopW - pad - 38, 105, 38, 22)];
    eSw.controlSize = NSControlSizeSmall;
    eSw.state = self.autoEnter ? NSControlStateValueOn : NSControlStateValueOff;
    eSw.target = self;
    eSw.action = @selector(switchEnterChanged:);
    [bottom addSubview:eSw];
    self.enterSwitch = eSw;

    NSTextField *fLbl = [NSTextField labelWithString:@"Floating button"];
    fLbl.frame = NSMakeRect(pad, 78, 160, 16);
    fLbl.font = [NSFont systemFontOfSize:12.5];
    [bottom addSubview:fLbl];

    NSSwitch *fSw = [[NSSwitch alloc] initWithFrame:NSMakeRect(kPopW - pad - 38, 75, 38, 22)];
    fSw.controlSize = NSControlSizeSmall;
    fSw.state = self.pillEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    fSw.target = self;
    fSw.action = @selector(switchPillChanged:);
    [bottom addSubview:fSw];
    self.pillSwitch = fSw;

    NSTextField *lLbl = [NSTextField labelWithString:@"Launch at login"];
    lLbl.frame = NSMakeRect(pad, 48, 160, 16);
    lLbl.font = [NSFont systemFontOfSize:12.5];
    [bottom addSubview:lLbl];

    NSSwitch *lSw = [[NSSwitch alloc] initWithFrame:NSMakeRect(kPopW - pad - 38, 45, 38, 22)];
    lSw.controlSize = NSControlSizeSmall;
    lSw.state = vk_launch_at_login_enabled() ? NSControlStateValueOn : NSControlStateValueOff;
    lSw.target = self;
    lSw.action = @selector(switchLoginChanged:);
    if (@available(macOS 13.0, *)) {
        lSw.enabled = YES;
    } else {
        lSw.enabled = NO;
    }
    [bottom addSubview:lSw];
    self.loginSwitch = lSw;

    [bottom addSubview:vk_separator(pad, 36, innerW)];

    // Minimal footer
    NSButton *copyBtn = [NSButton buttonWithTitle:@"Copy last" target:self action:@selector(copyLast:)];
    copyBtn.frame = NSMakeRect(pad, 9, 72, 18);
    copyBtn.bordered = NO;
    copyBtn.alignment = NSTextAlignmentLeft;
    copyBtn.font = [NSFont systemFontOfSize:11.5];
    BOOL hasLast = (self.lastTranscript.length > 0);
    copyBtn.contentTintColor = hasLast ? [NSColor labelColor] : [NSColor secondaryLabelColor];
    copyBtn.enabled = hasLast;
    [bottom addSubview:copyBtn];
    self.lastCopyBtn = copyBtn;

    NSButton *updBtn = [NSButton buttonWithTitle:@"Updates" target:self action:@selector(checkForUpdates:)];
    updBtn.frame = NSMakeRect((kPopW - 68) * 0.5, 9, 68, 18);
    updBtn.bordered = NO;
    updBtn.alignment = NSTextAlignmentCenter;
    updBtn.font = [NSFont systemFontOfSize:11.5];
    updBtn.contentTintColor = [NSColor secondaryLabelColor];
    [bottom addSubview:updBtn];

    NSButton *quitBtn = [NSButton buttonWithTitle:@"Quit" target:self action:@selector(quitApp:)];
    quitBtn.frame = NSMakeRect(kPopW - pad - 48, 9, 48, 18);
    quitBtn.bordered = NO;
    quitBtn.alignment = NSTextAlignmentRight;
    quitBtn.font = [NSFont systemFontOfSize:11.5];
    quitBtn.contentTintColor = [NSColor secondaryLabelColor];
    [bottom addSubview:quitBtn];

    NSViewController *vc = [[NSViewController alloc] init];
    vc.view = root;

    NSPopover *pop = [[NSPopover alloc] init];
    pop.contentViewController = vc;
    pop.behavior = NSPopoverBehaviorTransient;
    pop.animates = YES;
    pop.delegate = self;
    self.popover = pop;

    [self applyPopoverLayoutForPermsMissing:NO];
    self.permsExpanded = NO;
}

- (void)applyPopoverLayoutForPermsMissing:(BOOL)missing {
    CGFloat pad = 14.0;
    CGFloat innerW = kPopW - pad * 2.0;
    CGFloat bottomH = 296.0;
    CGFloat permH = missing ? 78.0 : 24.0;
    CGFloat totalH = bottomH + 10.0 + permH + 10.0 + 56.0; // header = 56

    self.popRoot.frame = NSMakeRect(0, 0, kPopW, totalH);
    self.titleLabel.frame = NSMakeRect(pad, totalH - 28, 120, 18);
    self.stateText.frame = NSMakeRect(kPopW - pad - 96, totalH - 27, 96, 16);
    self.subtitleLabel.frame = NSMakeRect(pad, totalH - 45, innerW, 15);
    self.headerSep.frame = NSMakeRect(pad, totalH - 56, innerW, 1.0);

    CGFloat permY = bottomH + 10.0;
    self.permsAllGoodRow.hidden = missing;
    self.permsAllGoodRow.frame = NSMakeRect(pad, permY, innerW, 24.0);
    self.permsMissingBox.hidden = !missing;
    self.permsMissingBox.frame = NSMakeRect(pad, permY, innerW, 78.0);
    self.bottomStack.frame = NSMakeRect(0, 0, kPopW, bottomH);
    self.popover.contentSize = NSMakeSize(kPopW, totalH);
}

- (NSString *)subtitleText {
    return [NSString stringWithFormat:@"Hold %@ to dictate", self.currentKeyLabel ?: @"Right Option"];
}

- (void)releasePopoverViews {
    self.popover = nil;
    self.popRoot = nil;
    self.titleLabel = nil;
    self.subtitleLabel = nil;
    self.stateText = nil;
    self.headerSep = nil;
    self.permsAllGoodRow = nil;
    self.permsMissingBox = nil;
    self.permIcons = nil;
    self.permButtons = nil;
    self.bottomStack = nil;
    self.levelMeter = nil;
    self.testInputField = nil;
    self.keyPopup = nil;
    self.enterSwitch = nil;
    self.pillSwitch = nil;
    self.lastCopyBtn = nil;
}

- (void)togglePopover:(id)sender {
    (void)sender;
    if (self.popover && self.popover.isShown) {
        [self.popover performClose:nil];
    } else {
        [self showPopover];
    }
}

- (void)openPopoverFromMenu:(id)sender {
    (void)sender;
    [self showPopover];
}

- (void)showPopover {
    NSStatusBarButton *btn = self.statusItem.button;
    if (!btn) return;
    if (!self.popover) {
        [self setupPopover];
    }
    [self refreshPermissionsUI];
    if (self.currentState == 0) {
        [self updateIconListening:NO error:NO detail:nil];
    }
    vk_activate_app();
    [self.popover showRelativeToRect:btn.bounds ofView:btn preferredEdge:NSRectEdgeMinY];
    [self.popover.contentViewController.view.window makeFirstResponder:self.testInputField];
    [self startPermPolling];
}

- (void)popoverDidClose:(NSNotification *)notification {
    (void)notification;
    [self stopPermPolling];
    [self.levelMeter stopTimer];
    // Defer view teardown past AppKit's popover close transition to free graphics buffers.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.popover.isShown) {
            [self releasePopoverViews];
        }
    });
}

- (void)startPermPolling {
    if (self.permPollTimer) return;
    self.permPollTimer = [NSTimer scheduledTimerWithTimeInterval:1.5
                                                          target:self
                                                        selector:@selector(pollTick)
                                                        userInfo:nil
                                                         repeats:YES];
}

- (void)stopPermPolling {
    if (self.permPollTimer) {
        [self.permPollTimer invalidate];
        self.permPollTimer = nil;
    }
}

- (void)pollTick {
    if (!self.popover.isShown) {
        [self stopPermPolling];
        [self.levelMeter stopTimer];
        return;
    }
    [self refreshPermissionsUI];
    if (self.currentState == 0) {
        [self updateIconListening:NO error:NO detail:nil];
    }
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender;
    (void)flag;
    [self showPopover];
    return YES;
}

- (void)setupFloatingPill {
    CGFloat w = 132.0;
    CGFloat h = 36.0;
    NSRect vf = [[NSScreen mainScreen] visibleFrame];
    CGFloat x = vf.origin.x + (vf.size.width - w) * 0.5;
    CGFloat y = vf.origin.y + 18.0;

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud boolForKey:@"pillSaved"]) {
        CGFloat sx = [ud doubleForKey:@"pillX"];
        CGFloat sy = [ud doubleForKey:@"pillY"];
        NSPoint saved = NSMakePoint(sx, sy);
        for (NSScreen *scr in [NSScreen screens]) {
            if (NSPointInRect(NSMakePoint(saved.x + w * 0.5, saved.y + h * 0.5), scr.visibleFrame)) {
                x = sx;
                y = sy;
                break;
            }
        }
    }

    NSRect frame = NSMakeRect(x, y, w, h);
    VKPillPanel *panel = [[VKPillPanel alloc]
        initWithContentRect:frame
                  styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    panel.opaque = NO;
    panel.backgroundColor = [NSColor clearColor];
    panel.hasShadow = YES;
    panel.level = NSStatusWindowLevel;
    panel.collectionBehavior =
        NSWindowCollectionBehaviorCanJoinAllSpaces |
        NSWindowCollectionBehaviorFullScreenAuxiliary |
        NSWindowCollectionBehaviorStationary;
    panel.hidesOnDeactivate = NO;
    panel.becomesKeyOnlyIfNeeded = YES;

    VKPillView *view = [[VKPillView alloc] initWithFrame:NSMakeRect(0, 0, w, h)];
    view.wantsLayer = YES;
    view.layer.cornerRadius = h * 0.5;
    view.layer.masksToBounds = YES;
    view.layer.borderWidth = 1.0;
    view.layer.borderColor = vk_pill_idle_border();
    view.layer.backgroundColor = vk_pill_idle_bg();
    view.contextMenu = self.pillMenu;

    NSImageView *icon = [[NSImageView alloc] initWithFrame:NSMakeRect(13, 9, 18, 18)];
    icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    [view addSubview:icon];

    NSTextField *label = [NSTextField labelWithString:@"Yap"];
    label.frame = NSMakeRect(36, 9, w - 48, 18);
    label.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
    label.textColor = [NSColor labelColor];
    label.lineBreakMode = NSLineBreakByTruncatingHead;
    label.alignment = NSTextAlignmentLeft;
    [view addSubview:label];

    panel.contentView = view;
    [panel orderFrontRegardless];

    self.pillPanel = panel;
    self.pillView = view;
    self.pillIcon = icon;
    self.pillLabel = label;
}

- (BOOL)refreshPermissionsUI {
    BOOL mic = vk_has_mic();
    BOOL ax = vk_has_ax();
    BOOL input = vk_has_input();
    BOOL states[3] = { mic, ax, input };
    BOOL missing = !(mic && ax && input);

    if (self.permsExpanded != missing) {
        self.permsExpanded = missing;
        [self applyPopoverLayoutForPermsMissing:missing];
    }

    for (NSUInteger i = 0; i < 3; i++) {
        if (i < self.permIcons.count) {
            self.permIcons[i].image = states[i]
                ? vk_tinted_symbol(@"checkmark.circle.fill", [NSColor systemGreenColor], @"Allowed")
                : vk_tinted_symbol(@"circle", [NSColor tertiaryLabelColor], @"Needed");
        }
        if (i < self.permButtons.count) {
            self.permButtons[i].hidden = states[i];
        }
    }

    if (self.loginSwitch) {
        self.loginSwitch.state = vk_launch_at_login_enabled() ? NSControlStateValueOn : NSControlStateValueOff;
    }

    return !missing;
}

- (void)updateIconListening:(BOOL)listening error:(BOOL)isError detail:(NSString *)detail {
    BOOL permsMissing = !(vk_has_mic() && vk_has_ax() && vk_has_input());
    BOOL warn = isError || (!listening && permsMissing);

    NSStatusBarButton *btn = self.statusItem.button;
    NSString *sym = listening ? @"waveform.circle.fill" : (warn ? @"exclamationmark.triangle" : @"mic");

    if (btn) {
        if (@available(macOS 11.0, *)) {
            NSImage *img = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:@"Yap"];
            if (img) {
                if (listening) {
                    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithHierarchicalColor:[NSColor systemRedColor]];
                    img = [img imageWithSymbolConfiguration:cfg];
                } else if (warn) {
                    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithHierarchicalColor:[NSColor systemOrangeColor]];
                    img = [img imageWithSymbolConfiguration:cfg];
                } else {
                    [img setTemplate:YES];
                }
                btn.image = img;
                btn.title = @"";
            }
        } else {
            btn.title = warn ? @"!" : (listening ? @"●" : @"YP");
        }
    }

    if (self.pillIcon && self.pillLabel && self.pillView) {
        if (@available(macOS 11.0, *)) {
            NSColor *tint = listening ? [NSColor systemRedColor] : (warn ? [NSColor systemOrangeColor] : [NSColor labelColor]);
            self.pillIcon.image = vk_tinted_symbol(sym, tint, @"Yap");
        }
        if (listening) {
            self.pillView.layer.borderColor = [[NSColor colorWithRed:1.0 green:0.25 blue:0.25 alpha:0.85] CGColor];
            self.pillView.layer.backgroundColor = [[NSColor colorWithRed:0.35 green:0.05 blue:0.05 alpha:0.88] CGColor];
            self.pillLabel.stringValue = (detail.length > 0) ? detail : @"Listening…";
        } else if (warn) {
            self.pillView.layer.borderColor = [[NSColor colorWithRed:1.0 green:0.65 blue:0.1 alpha:0.85] CGColor];
            self.pillView.layer.backgroundColor = vk_pill_idle_bg();
            self.pillLabel.stringValue = (isError && detail.length > 0) ? detail : @"Check perms";
        } else {
            self.pillView.layer.borderColor = vk_pill_idle_border();
            self.pillView.layer.backgroundColor = vk_pill_idle_bg();
            self.pillLabel.stringValue = @"Tap to talk";
        }
    }

    if (self.stateText) {
        if (listening) {
            self.stateText.stringValue = @"Listening";
            self.stateText.textColor = [NSColor systemRedColor];
        } else if (warn) {
            self.stateText.stringValue = @"Setup needed";
            self.stateText.textColor = [NSColor systemOrangeColor];
        } else {
            self.stateText.stringValue = @"Ready";
            self.stateText.textColor = [NSColor secondaryLabelColor];
        }
    }

    if (self.levelMeter) {
        [self.levelMeter setListening:listening];
    }
}

- (void)fixMicPermission:(id)sender {
    (void)sender;
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (status == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
            (void)granted;
            dispatch_async(dispatch_get_main_queue(), ^{
                [self refreshPermissionsUI];
                [self updateIconListening:NO error:NO detail:nil];
            });
        }];
    } else {
        NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"];
        [[NSWorkspace sharedWorkspace] openURL:url];
    }
}

- (void)fixAxPermission:(id)sender {
    (void)sender;
    NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"];
    [[NSWorkspace sharedWorkspace] openURL:url];
}

- (void)fixInputPermission:(id)sender {
    (void)sender;
    if (@available(macOS 10.15, *)) {
        CGRequestListenEventAccess();
    }
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"];
    [[NSWorkspace sharedWorkspace] openURL:url];
}

- (void)clearTestField:(id)sender {
    (void)sender;
    self.testInputField.stringValue = @"";
    [self.popover.contentViewController.view.window makeFirstResponder:self.testInputField];
}

- (void)setPillVisible:(BOOL)show {
    self.pillEnabled = show;
    if (self.pillSwitch) {
        self.pillSwitch.state = show ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (show) {
        if (!self.pillPanel) {
            [self setupFloatingPill];
            [self updateIconListening:(self.currentState == 1) error:(self.currentState == 2) detail:nil];
        } else {
            [self.pillPanel orderFrontRegardless];
        }
    } else if (self.pillPanel) {
        [self.pillPanel orderOut:nil];
        self.pillPanel = nil;
        self.pillView = nil;
        self.pillIcon = nil;
        self.pillLabel = nil;
    }
}

- (void)hidePillFromMenu:(id)sender {
    (void)sender;
    [self setPillVisible:NO];
}

- (void)switchPillChanged:(NSSwitch *)sender {
    [self setPillVisible:(sender.state == NSControlStateValueOn)];
}

- (void)popupKeyChanged:(NSPopUpButton *)sender {
    NSArray<NSString *> *labels = vk_key_labels();
    int clamped = MIN(MAX((int)sender.indexOfSelectedItem, 0), (int)labels.count - 1);
    self.keyIndex = clamped;
    self.currentKeyLabel = labels[clamped];
    if (self.subtitleLabel) {
        self.subtitleLabel.stringValue = [self subtitleText];
    }
    if (g_key_cb) g_key_cb(clamped);
}

- (void)applyAutoEnter:(BOOL)on {
    self.autoEnter = on;
    self.enterMenuItem.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    if (self.enterSwitch) {
        self.enterSwitch.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (g_enter_cb) g_enter_cb(on ? 1 : 0);
}

- (void)toggleEnterFromMenu:(id)sender {
    (void)sender;
    [self applyAutoEnter:!self.autoEnter];
}

- (void)switchEnterChanged:(NSSwitch *)sender {
    [self applyAutoEnter:(sender.state == NSControlStateValueOn)];
}

- (void)switchLoginChanged:(NSSwitch *)sender {
    if (@available(macOS 13.0, *)) {
        SMAppService *svc = [SMAppService mainAppService];
        NSError *err = nil;
        if (sender.state == NSControlStateValueOn) {
            [svc registerAndReturnError:&err];
        } else {
            [svc unregisterAndReturnError:&err];
        }
        if (err) {
            NSLog(@"[yap] login item update failed: %@", err.localizedDescription);
        }
        sender.state = (svc.status == SMAppServiceStatusEnabled) ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

- (void)copyLast:(id)sender {
    (void)sender;
    if (self.lastTranscript.length == 0) return;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:self.lastTranscript forType:NSPasteboardTypeString];
}

- (void)checkForUpdates:(id)sender {
    (void)sender;
    if (self.popover && self.popover.isShown) {
        [self.popover performClose:nil];
    }
    vk_updater_check_now();
}

- (void)quitApp:(id)sender {
    (void)sender;
    if (g_quit_cb) g_quit_cb();
    [NSApp terminate:nil];
}

@end

static VKMenuDelegate *g_delegate = nil;

void vk_ui_init(
    int initial_key_index,
    int initial_auto_enter,
    vk_key_cb_t key_cb,
    vk_bool_cb_t enter_cb,
    vk_void_cb_t start_cb,
    vk_void_cb_t stop_cb,
    vk_void_cb_t toggle_cb,
    vk_void_cb_t quit_cb
) {
    @autoreleasepool {
        g_key_cb = key_cb;
        g_enter_cb = enter_cb;
        g_start_cb = start_cb;
        g_stop_cb = stop_cb;
        g_toggle_cb = toggle_cb;
        g_quit_cb = quit_cb;

        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];

        g_delegate = [[VKMenuDelegate alloc] init];
        g_delegate.keyIndex = initial_key_index;
        g_delegate.autoEnter = (initial_auto_enter != 0);
        [app setDelegate:g_delegate];
        [g_delegate setupUI];
    }
}

void vk_ui_run(void) {
    @autoreleasepool {
        [[NSApplication sharedApplication] run];
    }
}

void vk_ui_set_state(int state, const char *detail_utf8) {
    // state: 0 = ready, 1 = listening, 2 = error
    NSString *detail = detail_utf8 ? [NSString stringWithUTF8String:detail_utf8] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_delegate) return;
        g_delegate.currentState = state;
        [g_delegate refreshPermissionsUI];
        if (state == 1) {
            [g_delegate updateIconListening:YES error:NO detail:detail];
        } else if (state == 2) {
            [g_delegate updateIconListening:NO error:YES detail:detail];
        } else {
            [g_delegate updateIconListening:NO error:NO detail:detail];
        }
    });
}

void vk_ui_set_last_text(const char *text_utf8) {
    if (!text_utf8) return;
    NSString *text = [NSString stringWithUTF8String:text_utf8];
    if (!text || text.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_delegate) return;
        g_delegate.lastTranscript = text;
        if (g_delegate.lastCopyBtn) {
            g_delegate.lastCopyBtn.enabled = YES;
            g_delegate.lastCopyBtn.contentTintColor = [NSColor labelColor];
        }
    });
}

void vk_ui_set_mic_level(float level) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_delegate || !g_delegate.levelMeter) return;
        [g_delegate.levelMeter setMicLevel:level];
    });
}

int vk_request_accessibility(void) {
    NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts) ? 1 : 0;
}
