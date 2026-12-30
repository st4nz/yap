#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Foundation/Foundation.h>

typedef void (*vk_key_cb_t)(int key_index);
typedef void (*vk_bool_cb_t)(int value);
typedef void (*vk_void_cb_t)(void);

static vk_key_cb_t g_key_cb = NULL;
static vk_bool_cb_t g_enter_cb = NULL;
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

@interface VKMenuDelegate : NSObject <NSApplicationDelegate>
@property (strong) NSStatusItem *statusItem;
@property (strong) NSMenu *sharedMenu;
@property (strong) NSMenuItem *stateItem;
@property (strong) NSMenuItem *lastTextItem;
@property (strong) NSMenuItem *enterItem;
@property (strong) NSMenuItem *pillToggleItem;
@property (strong) NSArray<NSMenuItem *> *keyItems;
@property (strong) VKPillPanel *pillPanel;
@property (strong) VKPillView *pillView;
@property (strong) NSImageView *pillIcon;
@property (strong) NSTextField *pillLabel;
@property (copy) NSString *currentKeyLabel;
@property (copy) NSString *lastTranscript;
@property (assign) int keyIndex;
@property (assign) BOOL autoEnter;
@end

@implementation VKMenuDelegate

- (void)setupUI {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];

    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Yap"];
    self.sharedMenu = menu;

    self.stateItem = [[NSMenuItem alloc] initWithTitle:[self readyTitle] action:nil keyEquivalent:@""];
    self.stateItem.enabled = NO;
    [menu addItem:self.stateItem];

    self.lastTextItem = [[NSMenuItem alloc] initWithTitle:@"No transcript yet" action:@selector(copyLast:) keyEquivalent:@""];
    self.lastTextItem.target = self;
    self.lastTextItem.enabled = NO;
    [menu addItem:self.lastTextItem];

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
    [self updateIconListening:NO error:NO detail:nil];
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

- (NSString *)readyTitle {
    NSString *lbl = self.currentKeyLabel ?: @"Right Option";
    return [NSString stringWithFormat:@"Ready — hold %@", lbl];
}

- (void)updateIconListening:(BOOL)listening error:(BOOL)isError detail:(NSString *)detail {
    NSStatusBarButton *btn = self.statusItem.button;
    NSString *sym = isError ? @"exclamationmark.triangle" : (listening ? @"waveform.circle.fill" : @"mic");

    if (btn) {
        if (@available(macOS 11.0, *)) {
            NSImage *img = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:@"Yap"];
            if (img) {
                if (listening) {
                    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithHierarchicalColor:[NSColor systemRedColor]];
                    img = [img imageWithSymbolConfiguration:cfg];
                } else {
                    [img setTemplate:YES];
                }
                btn.image = img;
                btn.title = @"";
            }
        } else {
            btn.title = isError ? @"!" : (listening ? @"●" : @"VK");
        }
    }

    if (self.pillIcon && self.pillLabel && self.pillView) {
        if (@available(macOS 11.0, *)) {
            NSImage *pimg = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:@"Yap"];
            if (pimg) {
                NSColor *tint = isError ? [NSColor systemOrangeColor] : (listening ? [NSColor systemRedColor] : [NSColor labelColor]);
                NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithHierarchicalColor:tint];
                self.pillIcon.image = [pimg imageWithSymbolConfiguration:cfg];
            }
        }
        if (listening) {
            self.pillView.layer.borderColor = [[NSColor colorWithRed:1.0 green:0.25 blue:0.25 alpha:0.85] CGColor];
            self.pillView.layer.backgroundColor = [[NSColor colorWithRed:0.35 green:0.05 blue:0.05 alpha:0.28] CGColor];
            self.pillLabel.stringValue = (detail.length > 0) ? detail : @"Listening…";
        } else if (isError) {
            self.pillView.layer.borderColor = [[NSColor colorWithRed:1.0 green:0.65 blue:0.1 alpha:0.85] CGColor];
            self.pillView.layer.backgroundColor = [[NSColor clearColor] CGColor];
            self.pillLabel.stringValue = (detail.length > 0) ? detail : @"Check perms";
        } else {
            self.pillView.layer.borderColor = [[NSColor colorWithWhite:1.0 alpha:0.22] CGColor];
            self.pillView.layer.backgroundColor = [[NSColor clearColor] CGColor];
            self.pillLabel.stringValue = @"Tap to talk";
        }
    }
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
    vk_void_cb_t toggle_cb,
    vk_void_cb_t quit_cb
) {
    @autoreleasepool {
        g_key_cb = key_cb;
        g_enter_cb = enter_cb;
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
