#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

typedef void (*vk_key_cb_t)(int key_index);
typedef void (*vk_bool_cb_t)(int value);
typedef void (*vk_void_cb_t)(void);

static vk_key_cb_t g_key_cb = NULL;
static vk_bool_cb_t g_enter_cb = NULL;
static vk_void_cb_t g_start_cb = NULL;
static vk_void_cb_t g_stop_cb = NULL;
static vk_void_cb_t g_toggle_cb = NULL;
static vk_void_cb_t g_quit_cb = NULL;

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
    self.dragStartScreen = [NSEvent mouseLocation];
    self.dragStartOrigin = self.window.frame.origin;
    self.didDrag = NO;
    (void)event;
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
        NSPoint origin = NSMakePoint(self.dragStartOrigin.x + dx, self.dragStartOrigin.y + dy);
        [self.window setFrameOrigin:origin];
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

// Push-to-talk button that never steals keyboard focus from the test text field.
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
    self.title = @"Listening… (Release to Stop)";
    self.bezelColor = [NSColor systemRedColor];
    if (g_start_cb) g_start_cb();

    // Track locally until mouseUp so release always fires even if cursor leaves the button.
    while (YES) {
        NSEvent *next = [self.window nextEventMatchingMask:(NSEventMaskLeftMouseUp | NSEventMaskLeftMouseDragged)];
        if (next.type == NSEventTypeLeftMouseUp) {
            break;
        }
    }

    if (g_stop_cb) g_stop_cb();
    self.highlighted = NO;
    self.title = @"Hold to Talk";
    self.bezelColor = [NSColor controlAccentColor];
}

@end

@interface VKMenuDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property (strong) NSStatusItem *statusItem;
@property (strong) NSMenu *sharedMenu;
@property (strong) NSMenuItem *stateItem;
@property (strong) NSMenuItem *lastTextItem;
@property (strong) NSMenuItem *permHeaderItem;
@property (strong) NSMenuItem *permMicItem;
@property (strong) NSMenuItem *permAxItem;
@property (strong) NSMenuItem *permInputItem;
@property (strong) NSMenuItem *permHintItem;
@property (strong) NSMenuItem *testDictationItem;
@property (strong) NSMenuItem *enterItem;
@property (strong) NSMenuItem *pillToggleItem;
@property (strong) NSArray<NSMenuItem *> *keyItems;
@property (strong) VKPillPanel *pillPanel;
@property (strong) VKPillView *pillView;
@property (strong) NSImageView *pillIcon;
@property (strong) NSTextField *pillLabel;
@property (strong) NSWindow *testWindow;
@property (strong) NSTextField *testStatusLabel;
@property (strong) NSTextField *testInputField;
@property (strong) VKPTTButton *testPTTButton;
@property (copy) NSString *currentKeyLabel;
@property (copy) NSString *lastTranscript;
@property (assign) int keyIndex;
@property (assign) BOOL autoEnter;
@property (assign) int currentState; // 0 = ready, 1 = listening, 2 = error
@end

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

@implementation VKMenuDelegate

- (void)setupUI {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];

    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Yap"];
    menu.delegate = self;
    self.sharedMenu = menu;

    self.stateItem = [[NSMenuItem alloc] initWithTitle:[self readyTitle] action:nil keyEquivalent:@""];
    self.stateItem.enabled = NO;
    [menu addItem:self.stateItem];

    self.lastTextItem = [[NSMenuItem alloc] initWithTitle:@"No transcript yet" action:@selector(copyLast:) keyEquivalent:@""];
    self.lastTextItem.target = self;
    self.lastTextItem.enabled = NO;
    [menu addItem:self.lastTextItem];

    [menu addItem:[NSMenuItem separatorItem]];

    // Permissions status + click-to-guide rows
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

    self.testDictationItem = [[NSMenuItem alloc] initWithTitle:@"Test Dictation…" action:@selector(openTestWindow:) keyEquivalent:@""];
    self.testDictationItem.target = self;
    [menu addItem:self.testDictationItem];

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
    NSArray<NSString *> *labels = @[
        @"Right Option",
        @"Right Command",
        @"Right Control",
        @"Fn",
        @"F18",
        @"F19"
    ];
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

    NSMenuItem *permItem = [[NSMenuItem alloc] initWithTitle:@"Open Privacy Settings…" action:@selector(openPrivacy:) keyEquivalent:@""];
    permItem.target = self;
    [menu addItem:permItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit Yap" action:@selector(quitApp:) keyEquivalent:@"q"];
    quitItem.target = self;
    [menu addItem:quitItem];

    self.statusItem.menu = menu;

    [self setupFloatingPill];
    [self refreshPermissionsUI];
    [self updateIconListening:NO error:NO detail:nil];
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
    int count = (mic ? 1 : 0) + (ax ? 1 : 0) + (input ? 1 : 0);
    BOOL allGood = (count == 3);

    self.permHeaderItem.title = allGood
        ? @"Permissions — All ready (3/3)"
        : [NSString stringWithFormat:@"Permissions — Action needed (%d/3)", count];

    [self configurePermItem:self.permMicItem granted:mic name:@"Microphone"];
    [self configurePermItem:self.permAxItem granted:ax name:@"Accessibility (Device Control)"];
    [self configurePermItem:self.permInputItem granted:input name:@"Input Monitoring"];
    self.permHintItem.hidden = allGood;

    if (self.testWindow && self.testWindow.isVisible && self.testStatusLabel) {
        if (allGood) {
            self.testStatusLabel.stringValue = [NSString stringWithFormat:@"Hold the button (or %@) and speak.", self.currentKeyLabel ?: @"Right Option"];
            self.testStatusLabel.textColor = [NSColor secondaryLabelColor];
        } else {
            NSMutableArray<NSString *> *missing = [NSMutableArray array];
            if (!mic) [missing addObject:@"Microphone"];
            if (!ax) [missing addObject:@"Accessibility"];
            if (!input) [missing addObject:@"Input Monitoring"];
            self.testStatusLabel.stringValue = [NSString stringWithFormat:@"Missing: %@. Enable in menu bar.", [missing componentsJoinedByString:@", "]];
            self.testStatusLabel.textColor = [NSColor systemOrangeColor];
        }
    }

    return allGood;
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

- (void)ensureTestWindow {
    if (self.testWindow) return;

    CGFloat w = 340.0;
    CGFloat h = 196.0;
    NSWindow *win = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, w, h)
                  styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    win.title = @"Test Dictation";
    win.releasedWhenClosed = NO;
    win.level = NSFloatingWindowLevel;
    [win center];

    NSView *content = win.contentView;

    NSTextField *status = [NSTextField wrappingLabelWithString:@"Hold the button below and speak."];
    status.frame = NSMakeRect(18, h - 42, w - 36, 28);
    status.font = [NSFont systemFontOfSize:12.0];
    status.textColor = [NSColor secondaryLabelColor];
    [content addSubview:status];

    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(18, 66, w - 36, h - 116)];
    field.placeholderString = @"Words appear here as you speak…";
    field.font = [NSFont systemFontOfSize:13.5];
    field.bezeled = YES;
    field.bezelStyle = NSTextFieldRoundedBezel;
    field.editable = YES;
    field.selectable = YES;
    field.usesSingleLineMode = NO;
    if ([field.cell isKindOfClass:[NSTextFieldCell class]]) {
        ((NSTextFieldCell *)field.cell).wraps = YES;
        ((NSTextFieldCell *)field.cell).scrollable = YES;
    }
    [content addSubview:field];

    VKPTTButton *ptt = [[VKPTTButton alloc] initWithFrame:NSMakeRect(18, 18, w - 110, 36)];
    ptt.title = @"Hold to Talk";
    ptt.bezelStyle = NSBezelStyleRounded;
    ptt.bezelColor = [NSColor controlAccentColor];
    ptt.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold];
    [content addSubview:ptt];

    NSButton *clearBtn = [NSButton buttonWithTitle:@"Clear" target:self action:@selector(clearTestField:)];
    clearBtn.frame = NSMakeRect(w - 84, 18, 66, 36);
    clearBtn.bezelStyle = NSBezelStyleRounded;
    [content addSubview:clearBtn];

    self.testWindow = win;
    self.testStatusLabel = status;
    self.testInputField = field;
    self.testPTTButton = ptt;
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
            btn.title = warn ? @"!" : (listening ? @"●" : @"VK");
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
}

- (void)fixMicPermission:(NSMenuItem *)sender {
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

- (void)fixAxPermission:(NSMenuItem *)sender {
    (void)sender;
    NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"];
    [[NSWorkspace sharedWorkspace] openURL:url];
}

- (void)fixInputPermission:(NSMenuItem *)sender {
    (void)sender;
    if (@available(macOS 10.15, *)) {
        CGRequestListenEventAccess();
    }
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"];
    [[NSWorkspace sharedWorkspace] openURL:url];
}

- (void)openTestWindow:(NSMenuItem *)sender {
    (void)sender;
    [self ensureTestWindow];
    [self refreshPermissionsUI];
    [NSApp activateIgnoringOtherApps:YES];
    [self.testWindow makeKeyAndOrderFront:nil];
    [self.testWindow makeFirstResponder:self.testInputField];
}

- (void)clearTestField:(id)sender {
    (void)sender;
    self.testInputField.stringValue = @"";
    [self.testWindow makeFirstResponder:self.testInputField];
}

- (void)togglePill:(NSMenuItem *)sender {
    BOOL show = !self.pillPanel.isVisible;
    sender.state = show ? NSControlStateValueOn : NSControlStateValueOff;
    if (show) {
        [self.pillPanel orderFrontRegardless];
    } else {
        [self.pillPanel orderOut:nil];
    }
}

- (void)selectKey:(NSMenuItem *)sender {
    int idx = (int)sender.tag;
    self.keyIndex = idx;
    self.currentKeyLabel = sender.title;
    for (NSMenuItem *it in self.keyItems) {
        it.state = (it.tag == sender.tag) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    self.stateItem.title = [self readyTitle];
    if (g_key_cb) g_key_cb(idx);
    [self refreshPermissionsUI];
}

- (void)toggleEnter:(NSMenuItem *)sender {
    self.autoEnter = !self.autoEnter;
    sender.state = self.autoEnter ? NSControlStateValueOn : NSControlStateValueOff;
    if (g_enter_cb) g_enter_cb(self.autoEnter ? 1 : 0);
}

- (void)copyLast:(NSMenuItem *)sender {
    (void)sender;
    if (self.lastTranscript.length == 0) return;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:self.lastTranscript forType:NSPasteboardTypeString];
}

- (void)openPrivacy:(NSMenuItem *)sender {
    (void)sender;
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy"];
    [[NSWorkspace sharedWorkspace] openURL:url];
}

- (void)quitApp:(NSMenuItem *)sender {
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
    });
}

int vk_request_accessibility(void) {
    NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts) ? 1 : 0;
}
