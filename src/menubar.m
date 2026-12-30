#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

typedef void (*vk_key_cb_t)(int key_index);
typedef void (*vk_bool_cb_t)(int value);
typedef void (*vk_void_cb_t)(void);

static vk_key_cb_t g_key_cb = NULL;
static vk_bool_cb_t g_enter_cb = NULL;
static vk_void_cb_t g_start_cb = NULL;
static vk_void_cb_t g_stop_cb = NULL;
static vk_void_cb_t g_toggle_cb = NULL;
static vk_void_cb_t g_quit_cb = NULL;

static const CGFloat kDashW = 420.0;
static const CGFloat kDashH = 564.0;
#define kWaveBars 22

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

// ---------- Floating Non-Activating Pill ----------

@interface VKPillPanel : NSPanel
@end

@implementation VKPillPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@interface VKPillView : NSVisualEffectView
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

// ---------- Live Waveform Visualizer ----------

@interface VKWaveformView : NSView {
    float _bars[kWaveBars];
    float _targetLevel;
    BOOL _listening;
    NSTimer *_timer;
    float _phase;
}
- (void)setMicLevel:(float)level;
- (void)setListening:(BOOL)listening;
- (void)stopTimer;
@end

@implementation VKWaveformView

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        for (NSInteger i = 0; i < kWaveBars; i++) {
            _bars[i] = 0.08f;
        }
        _targetLevel = 0.0f;
        _listening = NO;
        _phase = 0.0f;
    }
    return self;
}

- (void)setMicLevel:(float)level {
    _targetLevel = fmaxf(0.0f, fminf(1.0f, level));
}

- (void)setListening:(BOOL)listening {
    if (_listening == listening) return;
    _listening = listening;
    if (_listening) {
        if (!_timer) {
            _timer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 30.0)
                                                      target:self
                                                    selector:@selector(tick)
                                                    userInfo:nil
                                                     repeats:YES];
        }
    } else {
        _targetLevel = 0.0f;
        for (NSInteger i = 0; i < kWaveBars; i++) {
            _bars[i] = 0.08f;
        }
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
    _phase += 0.28f;
    for (NSInteger i = 0; i < kWaveBars; i++) {
        float center = (float)(kWaveBars - 1) * 0.5f;
        float dist = fabsf((float)i - center) / center;
        float env = 1.0f - (dist * dist * 0.65f);
        float wave = 0.65f + 0.35f * sinf(_phase + (float)i * 0.72f);
        float target = _listening
            ? fmaxf(0.12f, _targetLevel * env * wave)
            : 0.08f;
        _bars[i] = _bars[i] * 0.58f + target * 0.42f;
    }
    [self setNeedsDisplay:YES];
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = self.bounds;
    CGFloat barW = 4.0;
    CGFloat totalGap = b.size.width - (barW * kWaveBars);
    CGFloat gap = totalGap / (kWaveBars - 1);
    CGFloat midY = NSMidY(b);

    NSColor *color = _listening
        ? [NSColor systemRedColor]
        : [NSColor colorWithWhite:1.0 alpha:0.20];

    for (NSInteger i = 0; i < kWaveBars; i++) {
        CGFloat frac = _bars[i];
        CGFloat h = MAX(4.0, b.size.height * frac);
        CGFloat x = (CGFloat)i * (barW + gap);
        NSRect r = NSMakeRect(x, midY - h * 0.5, barW, h);
        NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:r xRadius:2.0 yRadius:2.0];
        if (_listening) {
            [[color colorWithAlphaComponent:(0.45 + 0.55 * frac)] setFill];
        } else {
            [color setFill];
        }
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
    self.title = @"Listening…  Release to Stop";
    self.bezelColor = [NSColor systemRedColor];
    if (g_start_cb) g_start_cb();

    // Local tracking guarantees release fires even if cursor leaves button.
    while (YES) {
        NSEvent *next = [self.window nextEventMatchingMask:(NSEventMaskLeftMouseUp | NSEventMaskLeftMouseDragged)];
        if (next.type == NSEventTypeLeftMouseUp) {
            break;
        }
    }

    if (g_stop_cb) g_stop_cb();
    self.highlighted = NO;
    self.title = @"Hold to Talk";
    self.bezelColor = [NSColor systemIndigoColor];
}

@end

// ---------- Helper Views ----------

@interface VKCardView : NSView
@end

@implementation VKCardView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 12.0;
        self.layer.backgroundColor = [[NSColor colorWithWhite:1.0 alpha:0.055] CGColor];
        self.layer.borderWidth = 1.0;
        self.layer.borderColor = [[NSColor colorWithWhite:1.0 alpha:0.10] CGColor];
    }
    return self;
}
@end

// ---------- Main Delegate ----------

@interface VKMenuDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate>
@property (strong) NSStatusItem *statusItem;
@property (strong) NSMenu *sharedMenu;
@property (strong) NSMenuItem *stateItem;
@property (strong) NSMenuItem *lastTextItem;
@property (strong) NSMenuItem *permHeaderItem;
@property (strong) NSMenuItem *permMicItem;
@property (strong) NSMenuItem *permAxItem;
@property (strong) NSMenuItem *permInputItem;
@property (strong) NSMenuItem *permHintItem;
@property (strong) NSMenuItem *enterItem;
@property (strong) NSMenuItem *pillToggleItem;
@property (strong) NSArray<NSMenuItem *> *keyItems;

@property (strong) VKPillPanel *pillPanel;
@property (strong) VKPillView *pillView;
@property (strong) NSImageView *pillIcon;
@property (strong) NSTextField *pillLabel;

@property (strong) NSWindow *dashWindow;
@property (strong) NSView *statusBadge;
@property (strong) NSView *statusDot;
@property (strong) NSTextField *statusBadgeLabel;
@property (strong) NSTextField *permCountLabel;
@property (strong) NSArray<NSTextField *> *permStatusPills;
@property (strong) NSArray<NSButton *> *permFixButtons;
@property (strong) VKWaveformView *waveformView;
@property (strong) NSTextField *testInputField;
@property (strong) VKPTTButton *testPTTButton;
@property (strong) NSPopUpButton *keyPopup;
@property (strong) NSSwitch *enterSwitch;
@property (strong) NSSwitch *pillSwitch;
@property (strong) NSButton *lastCopyBtn;
@property (strong) NSTimer *permPollTimer;

@property (copy) NSString *currentKeyLabel;
@property (copy) NSString *lastTranscript;
@property (assign) int keyIndex;
@property (assign) BOOL autoEnter;
@property (assign) int currentState; // 0 = ready, 1 = listening, 2 = error
@end

@implementation VKMenuDelegate

- (void)setupUI {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];

    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Yap"];
    menu.delegate = self;
    self.sharedMenu = menu;

    self.stateItem = [[NSMenuItem alloc] initWithTitle:[self readyTitle] action:nil keyEquivalent:@""];
    self.stateItem.enabled = NO;
    [menu addItem:self.stateItem];

    NSMenuItem *openItem = [[NSMenuItem alloc] initWithTitle:@"Open Yap…" action:@selector(openDashboard:) keyEquivalent:@","];
    openItem.target = self;
    [menu addItem:openItem];

    self.lastTextItem = [[NSMenuItem alloc] initWithTitle:@"No transcript yet" action:@selector(copyLast:) keyEquivalent:@""];
    self.lastTextItem.target = self;
    self.lastTextItem.enabled = NO;
    [menu addItem:self.lastTextItem];

    [menu addItem:[NSMenuItem separatorItem]];

    self.permHeaderItem = [[NSMenuItem alloc] initWithTitle:@"Permissions" action:nil keyEquivalent:@""];
    self.permHeaderItem.enabled = NO;
    [menu addItem:self.permHeaderItem];

    self.permMicItem = [[NSMenuItem alloc] initWithTitle:@"Microphone" action:@selector(fixMicPermission:) keyEquivalent:@""];
    self.permMicItem.target = self;
    [menu addItem:self.permMicItem];

    self.permAxItem = [[NSMenuItem alloc] initWithTitle:@"Accessibility" action:@selector(fixAxPermission:) keyEquivalent:@""];
    self.permAxItem.target = self;
    [menu addItem:self.permAxItem];

    self.permInputItem = [[NSMenuItem alloc] initWithTitle:@"Input Monitoring" action:@selector(fixInputPermission:) keyEquivalent:@""];
    self.permInputItem.target = self;
    [menu addItem:self.permInputItem];

    self.permHintItem = [[NSMenuItem alloc] initWithTitle:@"Click a missing item to open Settings" action:nil keyEquivalent:@""];
    self.permHintItem.enabled = NO;
    [menu addItem:self.permHintItem];

    [menu addItem:[NSMenuItem separatorItem]];

    self.pillToggleItem = [[NSMenuItem alloc] initWithTitle:@"Show floating button" action:@selector(togglePill:) keyEquivalent:@""];
    self.pillToggleItem.target = self;
    self.pillToggleItem.state = NSControlStateValueOn;
    [menu addItem:self.pillToggleItem];

    self.enterItem = [[NSMenuItem alloc] initWithTitle:@"Auto-press Enter" action:@selector(toggleEnter:) keyEquivalent:@""];
    self.enterItem.target = self;
    self.enterItem.state = self.autoEnter ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:self.enterItem];

    NSMenuItem *keyRoot = [[NSMenuItem alloc] initWithTitle:@"Hold-to-talk key" action:nil keyEquivalent:@""];
    NSMenu *keyMenu = [[NSMenu alloc] initWithTitle:@"Hold-to-talk key"];
    NSArray<NSString *> *labels = vk_key_labels();
    NSMutableArray<NSMenuItem *> *items = [NSMutableArray array];
    for (NSUInteger i = 0; i < labels.count; i++) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:labels[i] action:@selector(selectKey:) keyEquivalent:@""];
        it.target = self;
        it.tag = (NSInteger)i;
        it.state = ((int)i == self.keyIndex) ? NSControlStateValueOn : NSControlStateValueOff;
        [keyMenu addItem:it];
        [items addObject:it];
    }
    self.keyItems = items;
    self.currentKeyLabel = labels[MIN(MAX(self.keyIndex, 0), (int)labels.count - 1)];
    keyRoot.submenu = keyMenu;
    [menu addItem:keyRoot];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit Yap" action:@selector(quitApp:) keyEquivalent:@"q"];
    quitItem.target = self;
    [menu addItem:quitItem];

    self.statusItem.menu = menu;

    [self setupFloatingPill];
    [self buildDashboardWindow];
    [self refreshPermissionsUI];
    [self updateIconListening:NO error:NO detail:nil];
    [self showDashboard];
}

- (void)buildDashboardWindow {
    NSWindow *win = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, kDashW, kDashH)
                  styleMask:(NSWindowStyleMaskTitled |
                             NSWindowStyleMaskClosable |
                             NSWindowStyleMaskMiniaturizable |
                             NSWindowStyleMaskFullSizeContentView)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    win.title = @"Yap";
    win.titleVisibility = NSWindowTitleHidden;
    win.titlebarAppearsTransparent = YES;
    win.releasedWhenClosed = NO;
    win.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark];
    win.delegate = self;
    win.movableByWindowBackground = YES;
    [win center];

    NSVisualEffectView *bg = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, kDashW, kDashH)];
    bg.material = NSVisualEffectMaterialUnderWindowBackground;
    bg.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    bg.state = NSVisualEffectStateActive;
    win.contentView = bg;

    CGFloat pad = 20.0;
    CGFloat innerW = kDashW - pad * 2.0;

    // --- Header ---
    CGFloat headerY = kDashH - 82.0;
    NSView *badge = [[NSView alloc] initWithFrame:NSMakeRect(pad, headerY, 40, 40)];
    badge.wantsLayer = YES;
    badge.layer.cornerRadius = 11.0;
    badge.layer.masksToBounds = YES;
    CAGradientLayer *grad = [CAGradientLayer layer];
    grad.frame = badge.bounds;
    grad.colors = @[
        (id)[[NSColor colorWithRed:0.39 green:0.36 blue:0.96 alpha:1.0] CGColor],
        (id)[[NSColor colorWithRed:0.58 green:0.35 blue:0.96 alpha:1.0] CGColor]
    ];
    grad.startPoint = CGPointMake(0, 1);
    grad.endPoint = CGPointMake(1, 0);
    [badge.layer addSublayer:grad];
    NSImageView *badgeIcon = [[NSImageView alloc] initWithFrame:NSMakeRect(9, 9, 22, 22)];
    badgeIcon.image = vk_tinted_symbol(@"waveform", [NSColor whiteColor], @"Yap");
    [badge addSubview:badgeIcon];
    [bg addSubview:badge];

    NSTextField *titleLbl = [NSTextField labelWithString:@"Yap"];
    titleLbl.frame = NSMakeRect(pad + 52, headerY + 17, 150, 24);
    titleLbl.font = [NSFont systemFontOfSize:19.0 weight:NSFontWeightBold];
    titleLbl.textColor = [NSColor labelColor];
    [bg addSubview:titleLbl];

    NSTextField *subLbl = [NSTextField labelWithString:@"Offline English dictation · tinyasr"];
    subLbl.frame = NSMakeRect(pad + 52, headerY + 1, 210, 16);
    subLbl.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    subLbl.textColor = [NSColor secondaryLabelColor];
    [bg addSubview:subLbl];

    // Status pill badge on top right
    CGFloat sbW = 104.0;
    NSView *sb = [[NSView alloc] initWithFrame:NSMakeRect(kDashW - pad - sbW, headerY + 8, sbW, 24)];
    sb.wantsLayer = YES;
    sb.layer.cornerRadius = 12.0;
    sb.layer.backgroundColor = [[NSColor colorWithWhite:1.0 alpha:0.08] CGColor];
    sb.layer.borderWidth = 1.0;
    sb.layer.borderColor = [[NSColor colorWithWhite:1.0 alpha:0.12] CGColor];

    NSView *dot = [[NSView alloc] initWithFrame:NSMakeRect(10, 8, 8, 8)];
    dot.wantsLayer = YES;
    dot.layer.cornerRadius = 4.0;
    dot.layer.backgroundColor = [[NSColor systemGreenColor] CGColor];
    [sb addSubview:dot];

    NSTextField *sbLbl = [NSTextField labelWithString:@"Ready"];
    sbLbl.frame = NSMakeRect(24, 4, sbW - 30, 16);
    sbLbl.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    sbLbl.textColor = [NSColor labelColor];
    [sb addSubview:sbLbl];
    [bg addSubview:sb];

    self.statusBadge = sb;
    self.statusDot = dot;
    self.statusBadgeLabel = sbLbl;

    // --- Section 1: Permissions Card ---
    CGFloat y = headerY - 26.0;
    NSTextField *pSec = [self makeSectionLabel:@"PERMISSIONS" frame:NSMakeRect(pad + 2, y, 200, 14)];
    [bg addSubview:pSec];

    NSTextField *pCount = [NSTextField labelWithString:@"0 / 3"];
    pCount.frame = NSMakeRect(kDashW - pad - 60, y, 58, 14);
    pCount.alignment = NSTextAlignmentRight;
    pCount.font = [NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightSemibold];
    pCount.textColor = [NSColor secondaryLabelColor];
    [bg addSubview:pCount];
    self.permCountLabel = pCount;

    CGFloat pCardH = 138.0;
    y -= (pCardH + 6.0);
    VKCardView *pCard = [[VKCardView alloc] initWithFrame:NSMakeRect(pad, y, innerW, pCardH)];
    [bg addSubview:pCard];

    NSArray<NSString *> *pTitles = @[@"Microphone", @"Accessibility", @"Input Monitoring"];
    NSArray<NSString *> *pSubs = @[
        @"Captures audio only while recording",
        @"Live-types into any focused input field",
        @"Detects your global hold-to-talk key"
    ];
    NSArray<NSString *> *pSels = @[@"fixMicPermission:", @"fixAxPermission:", @"fixInputPermission:"];
    NSMutableArray<NSTextField *> *pills = [NSMutableArray array];
    NSMutableArray<NSButton *> *btns = [NSMutableArray array];

    for (NSUInteger i = 0; i < 3; i++) {
        CGFloat rowY = pCardH - (CGFloat)(i + 1) * 46.0;
        if (i > 0) {
            NSView *div = [[NSView alloc] initWithFrame:NSMakeRect(14, rowY + 45.5, innerW - 28, 1.0)];
            div.wantsLayer = YES;
            div.layer.backgroundColor = [[NSColor colorWithWhite:1.0 alpha:0.08] CGColor];
            [pCard addSubview:div];
        }

        NSTextField *rt = [NSTextField labelWithString:pTitles[i]];
        rt.frame = NSMakeRect(14, rowY + 21, 210, 17);
        rt.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium];
        rt.textColor = [NSColor labelColor];
        [pCard addSubview:rt];

        NSTextField *rs = [NSTextField labelWithString:pSubs[i]];
        rs.frame = NSMakeRect(14, rowY + 6, 255, 14);
        rs.font = [NSFont systemFontOfSize:11.0];
        rs.textColor = [NSColor secondaryLabelColor];
        [pCard addSubview:rs];

        NSTextField *okLbl = [NSTextField labelWithString:@"Allowed"];
        okLbl.frame = NSMakeRect(innerW - 76, rowY + 14, 62, 16);
        okLbl.alignment = NSTextAlignmentRight;
        okLbl.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold];
        okLbl.textColor = [NSColor systemGreenColor];
        [pCard addSubview:okLbl];
        [pills addObject:okLbl];

        NSButton *fix = [NSButton buttonWithTitle:@"Allow" target:self action:NSSelectorFromString(pSels[i])];
        fix.frame = NSMakeRect(innerW - 78, rowY + 10, 64, 26);
        fix.bezelStyle = NSBezelStyleRounded;
        fix.bezelColor = [NSColor systemOrangeColor];
        fix.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold];
        [pCard addSubview:fix];
        [btns addObject:fix];
    }
    self.permStatusPills = pills;
    self.permFixButtons = btns;

    // --- Section 2: Try It / Waveform Card ---
    y -= 24.0;
    [bg addSubview:[self makeSectionLabel:@"TEST DICTATION" frame:NSMakeRect(pad + 2, y, 200, 14)]];

    CGFloat tCardH = 162.0;
    y -= (tCardH + 6.0);
    VKCardView *tCard = [[VKCardView alloc] initWithFrame:NSMakeRect(pad, y, innerW, tCardH)];
    [bg addSubview:tCard];

    VKWaveformView *wave = [[VKWaveformView alloc] initWithFrame:NSMakeRect(16, tCardH - 42, innerW - 32, 30)];
    [tCard addSubview:wave];
    self.waveformView = wave;

    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(14, 54, innerW - 28, 60)];
    field.placeholderString = @"Click here, hold the button below, and speak…";
    field.font = [NSFont systemFontOfSize:13.0];
    field.bezeled = NO;
    field.drawsBackground = YES;
    field.backgroundColor = [NSColor colorWithWhite:0.0 alpha:0.26];
    field.textColor = [NSColor labelColor];
    field.wantsLayer = YES;
    field.layer.cornerRadius = 8.0;
    field.layer.borderWidth = 1.0;
    field.layer.borderColor = [[NSColor colorWithWhite:1.0 alpha:0.10] CGColor];
    field.editable = YES;
    field.selectable = YES;
    field.usesSingleLineMode = NO;
    if ([field.cell isKindOfClass:[NSTextFieldCell class]]) {
        ((NSTextFieldCell *)field.cell).wraps = YES;
        ((NSTextFieldCell *)field.cell).scrollable = YES;
    }
    [tCard addSubview:field];
    self.testInputField = field;

    VKPTTButton *ptt = [[VKPTTButton alloc] initWithFrame:NSMakeRect(14, 12, innerW - 96, 32)];
    ptt.title = @"Hold to Talk";
    ptt.bezelStyle = NSBezelStyleRounded;
    ptt.bezelColor = [NSColor systemIndigoColor];
    ptt.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightSemibold];
    [tCard addSubview:ptt];
    self.testPTTButton = ptt;

    NSButton *clearBtn = [NSButton buttonWithTitle:@"Clear" target:self action:@selector(clearTestField:)];
    clearBtn.frame = NSMakeRect(innerW - 74, 12, 60, 32);
    clearBtn.bezelStyle = NSBezelStyleRounded;
    [tCard addSubview:clearBtn];

    // --- Section 3: Controls Card ---
    y -= 24.0;
    [bg addSubview:[self makeSectionLabel:@"CONTROLS" frame:NSMakeRect(pad + 2, y, 200, 14)]];

    CGFloat cCardH = 126.0;
    y -= (cCardH + 6.0);
    VKCardView *cCard = [[VKCardView alloc] initWithFrame:NSMakeRect(pad, y, innerW, cCardH)];
    [bg addSubview:cCard];

    // Row 0: Hold-to-talk key
    CGFloat r0 = cCardH - 42.0;
    NSTextField *kLbl = [NSTextField labelWithString:@"Hold-to-talk key"];
    kLbl.frame = NSMakeRect(14, r0 + 12, 180, 17);
    kLbl.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium];
    [cCard addSubview:kLbl];

    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(innerW - 164, r0 + 8, 150, 26) pullsDown:NO];
    [popup addItemsWithTitles:vk_key_labels()];
    [popup selectItemAtIndex:MIN(MAX(self.keyIndex, 0), 5)];
    popup.target = self;
    popup.action = @selector(popupKeyChanged:);
    [cCard addSubview:popup];
    self.keyPopup = popup;

    NSView *d1 = [[NSView alloc] initWithFrame:NSMakeRect(14, r0 - 0.5, innerW - 28, 1.0)];
    d1.wantsLayer = YES;
    d1.layer.backgroundColor = [[NSColor colorWithWhite:1.0 alpha:0.08] CGColor];
    [cCard addSubview:d1];

    // Row 1: Auto-press Enter
    CGFloat r1 = cCardH - 84.0;
    NSTextField *eLbl = [NSTextField labelWithString:@"Auto-press Enter"];
    eLbl.frame = NSMakeRect(14, r1 + 12, 220, 17);
    eLbl.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium];
    [cCard addSubview:eLbl];

    NSSwitch *eSw = [[NSSwitch alloc] initWithFrame:NSMakeRect(innerW - 56, r1 + 8, 42, 24)];
    eSw.state = self.autoEnter ? NSControlStateValueOn : NSControlStateValueOff;
    eSw.target = self;
    eSw.action = @selector(switchEnterChanged:);
    [cCard addSubview:eSw];
    self.enterSwitch = eSw;

    NSView *d2 = [[NSView alloc] initWithFrame:NSMakeRect(14, r1 - 0.5, innerW - 28, 1.0)];
    d2.wantsLayer = YES;
    d2.layer.backgroundColor = [[NSColor colorWithWhite:1.0 alpha:0.08] CGColor];
    [cCard addSubview:d2];

    // Row 2: Floating pill
    CGFloat r2 = cCardH - 126.0;
    NSTextField *fLbl = [NSTextField labelWithString:@"Floating pill"];
    fLbl.frame = NSMakeRect(14, r2 + 12, 220, 17);
    fLbl.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium];
    [cCard addSubview:fLbl];

    NSSwitch *fSw = [[NSSwitch alloc] initWithFrame:NSMakeRect(innerW - 56, r2 + 8, 42, 24)];
    fSw.state = NSControlStateValueOn;
    fSw.target = self;
    fSw.action = @selector(switchPillChanged:);
    [cCard addSubview:fSw];
    self.pillSwitch = fSw;

    // --- Footer ---
    NSButton *copyBtn = [NSButton buttonWithTitle:@"Copy last transcript" target:self action:@selector(copyLast:)];
    copyBtn.frame = NSMakeRect(pad - 2, 12, 150, 26);
    copyBtn.bezelStyle = NSBezelStyleRounded;
    copyBtn.font = [NSFont systemFontOfSize:11.5];
    copyBtn.enabled = NO;
    [bg addSubview:copyBtn];
    self.lastCopyBtn = copyBtn;

    NSTextField *metaLbl = [NSTextField labelWithString:@"< 1 MB · 100% local"];
    metaLbl.frame = NSMakeRect(kDashW - pad - 180, 17, 178, 15);
    metaLbl.alignment = NSTextAlignmentRight;
    metaLbl.font = [NSFont systemFontOfSize:11.0];
    metaLbl.textColor = [NSColor tertiaryLabelColor];
    [bg addSubview:metaLbl];

    self.dashWindow = win;
}

- (NSTextField *)makeSectionLabel:(NSString *)text frame:(NSRect)frame {
    NSTextField *lbl = [NSTextField labelWithString:text];
    lbl.frame = frame;
    lbl.font = [NSFont systemFontOfSize:10.5 weight:NSFontWeightSemibold];
    lbl.textColor = [NSColor secondaryLabelColor];
    return lbl;
}

- (void)showDashboard {
    if (!self.dashWindow) return;
    [self refreshPermissionsUI];
    vk_activate_app();
    [self.dashWindow makeKeyAndOrderFront:nil];
    [self.dashWindow makeFirstResponder:self.testInputField];
    [self startPermPolling];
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
    if (!self.dashWindow.isVisible) {
        [self stopPermPolling];
        [self.waveformView stopTimer];
        return;
    }
    [self refreshPermissionsUI];
    if (self.currentState == 0) {
        [self updateIconListening:NO error:NO detail:nil];
    }
}

- (void)windowWillClose:(NSNotification *)notification {
    if (notification.object == self.dashWindow) {
        [self stopPermPolling];
        [self.waveformView stopTimer];
    }
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    if (notification.object == self.dashWindow) {
        [self refreshPermissionsUI];
        if (self.currentState == 0) {
            [self updateIconListening:NO error:NO detail:nil];
        }
    }
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender;
    (void)flag;
    [self showDashboard];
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
    view.material = NSVisualEffectMaterialHUDWindow;
    view.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    view.state = NSVisualEffectStateActive;
    view.wantsLayer = YES;
    view.layer.cornerRadius = h * 0.5;
    view.layer.masksToBounds = YES;
    view.layer.borderWidth = 1.0;
    view.layer.borderColor = [[NSColor colorWithWhite:1.0 alpha:0.22] CGColor];
    view.contextMenu = self.sharedMenu;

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

- (void)menuNeedsUpdate:(NSMenu *)menu {
    (void)menu;
    [self refreshPermissionsUI];
    if (self.currentState == 0) {
        [self updateIconListening:NO error:NO detail:nil];
    }
}

- (void)configurePermItem:(NSMenuItem *)item granted:(BOOL)granted name:(NSString *)name {
    if (granted) {
        item.title = name;
        item.image = vk_tinted_symbol(@"checkmark.circle.fill", [NSColor systemGreenColor], @"Granted");
        item.enabled = NO;
    } else {
        item.title = [NSString stringWithFormat:@"%@ — Click to allow", name];
        item.image = vk_tinted_symbol(@"exclamationmark.circle.fill", [NSColor systemOrangeColor], @"Missing");
        item.enabled = YES;
    }
}

- (BOOL)refreshPermissionsUI {
    BOOL mic = vk_has_mic();
    BOOL ax = vk_has_ax();
    BOOL input = vk_has_input();
    BOOL states[3] = { mic, ax, input };
    int count = (mic ? 1 : 0) + (ax ? 1 : 0) + (input ? 1 : 0);
    BOOL allGood = (count == 3);

    self.permHeaderItem.title = allGood
        ? @"Permissions — All ready (3/3)"
        : [NSString stringWithFormat:@"Permissions — Action needed (%d/3)", count];

    [self configurePermItem:self.permMicItem granted:mic name:@"Microphone"];
    [self configurePermItem:self.permAxItem granted:ax name:@"Accessibility (Device Control)"];
    [self configurePermItem:self.permInputItem granted:input name:@"Input Monitoring"];
    self.permHintItem.hidden = allGood;

    if (self.permCountLabel) {
        self.permCountLabel.stringValue = [NSString stringWithFormat:@"%d / 3", count];
        self.permCountLabel.textColor = allGood ? [NSColor systemGreenColor] : [NSColor systemOrangeColor];
    }
    for (NSUInteger i = 0; i < 3; i++) {
        if (i < self.permStatusPills.count) self.permStatusPills[i].hidden = !states[i];
        if (i < self.permFixButtons.count) self.permFixButtons[i].hidden = states[i];
    }

    return allGood;
}

- (NSString *)readyTitle {
    NSString *lbl = self.currentKeyLabel ?: @"Right Option";
    return [NSString stringWithFormat:@"Ready — hold %@", lbl];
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
            self.pillView.layer.backgroundColor = [[NSColor colorWithRed:0.35 green:0.05 blue:0.05 alpha:0.28] CGColor];
            self.pillLabel.stringValue = (detail.length > 0) ? detail : @"Listening…";
        } else if (warn) {
            self.pillView.layer.borderColor = [[NSColor colorWithRed:1.0 green:0.65 blue:0.1 alpha:0.85] CGColor];
            self.pillView.layer.backgroundColor = [[NSColor clearColor] CGColor];
            self.pillLabel.stringValue = (isError && detail.length > 0) ? detail : @"Check perms";
        } else {
            self.pillView.layer.borderColor = [[NSColor colorWithWhite:1.0 alpha:0.22] CGColor];
            self.pillView.layer.backgroundColor = [[NSColor clearColor] CGColor];
            self.pillLabel.stringValue = @"Tap to talk";
        }
    }

    if (self.statusDot && self.statusBadgeLabel) {
        if (listening) {
            self.statusDot.layer.backgroundColor = [[NSColor systemRedColor] CGColor];
            self.statusBadgeLabel.stringValue = @"Listening";
        } else if (warn) {
            self.statusDot.layer.backgroundColor = [[NSColor systemOrangeColor] CGColor];
            self.statusBadgeLabel.stringValue = @"Setup";
        } else {
            self.statusDot.layer.backgroundColor = [[NSColor systemGreenColor] CGColor];
            self.statusBadgeLabel.stringValue = @"Ready";
        }
    }

    if (self.waveformView) {
        [self.waveformView setListening:listening];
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

- (void)openDashboard:(id)sender {
    (void)sender;
    [self showDashboard];
}

- (void)clearTestField:(id)sender {
    (void)sender;
    self.testInputField.stringValue = @"";
    [self.dashWindow makeFirstResponder:self.testInputField];
}

- (void)setPillVisible:(BOOL)show {
    self.pillToggleItem.state = show ? NSControlStateValueOn : NSControlStateValueOff;
    if (self.pillSwitch) {
        self.pillSwitch.state = show ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (show) {
        [self.pillPanel orderFrontRegardless];
    } else {
        [self.pillPanel orderOut:nil];
    }
}

- (void)togglePill:(NSMenuItem *)sender {
    (void)sender;
    [self setPillVisible:!self.pillPanel.isVisible];
}

- (void)switchPillChanged:(NSSwitch *)sender {
    [self setPillVisible:(sender.state == NSControlStateValueOn)];
}

- (void)applyKeyIndex:(int)idx {
    NSArray<NSString *> *labels = vk_key_labels();
    int clamped = MIN(MAX(idx, 0), (int)labels.count - 1);
    self.keyIndex = clamped;
    self.currentKeyLabel = labels[clamped];
    for (NSMenuItem *it in self.keyItems) {
        it.state = (it.tag == clamped) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (self.keyPopup) {
        [self.keyPopup selectItemAtIndex:clamped];
    }
    self.stateItem.title = [self readyTitle];
    if (g_key_cb) g_key_cb(clamped);
}

- (void)selectKey:(NSMenuItem *)sender {
    [self applyKeyIndex:(int)sender.tag];
}

- (void)popupKeyChanged:(NSPopUpButton *)sender {
    [self applyKeyIndex:(int)sender.indexOfSelectedItem];
}

- (void)applyAutoEnter:(BOOL)on {
    self.autoEnter = on;
    self.enterItem.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    if (self.enterSwitch) {
        self.enterSwitch.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (g_enter_cb) g_enter_cb(on ? 1 : 0);
}

- (void)toggleEnter:(NSMenuItem *)sender {
    (void)sender;
    [self applyAutoEnter:!self.autoEnter];
}

- (void)switchEnterChanged:(NSSwitch *)sender {
    [self applyAutoEnter:(sender.state == NSControlStateValueOn)];
}

- (void)copyLast:(id)sender {
    (void)sender;
    if (self.lastTranscript.length == 0) return;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:self.lastTranscript forType:NSPasteboardTypeString];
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
            g_delegate.stateItem.title = detail.length > 0 ? detail : @"Listening…";
        } else if (state == 2) {
            [g_delegate updateIconListening:NO error:YES detail:detail];
            g_delegate.stateItem.title = detail.length > 0 ? detail : @"Error";
        } else {
            [g_delegate updateIconListening:NO error:NO detail:detail];
            g_delegate.stateItem.title = detail.length > 0 ? detail : [g_delegate readyTitle];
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
        NSString *preview = text.length > 42
            ? [[text substringToIndex:42] stringByAppendingString:@"…"]
            : text;
        g_delegate.lastTextItem.title = [NSString stringWithFormat:@"Copy: %@", preview];
        g_delegate.lastTextItem.enabled = YES;
        if (g_delegate.lastCopyBtn) {
            g_delegate.lastCopyBtn.enabled = YES;
        }
    });
}

void vk_ui_set_mic_level(float level) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_delegate || !g_delegate.waveformView) return;
        [g_delegate.waveformView setMicLevel:level];
    });
}

int vk_request_accessibility(void) {
    NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts) ? 1 : 0;
}
