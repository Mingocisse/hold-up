// Hold-Up: hold a key and the trackpad becomes a control pad.
#import <Cocoa/Cocoa.h>
#import <CoreAudio/CoreAudio.h>
#import <ServiceManagement/ServiceManagement.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import "pad_logic.h"

static const int64_t kOwnEvent = 0x484F4C44;        // marks keystrokes we post ourselves
static const NSTimeInterval kHoldDelay = 0.18;      // lets normal shortcuts through
static const NSInteger kRightCommand = 54, kRightOption = 61;

#pragma mark - Raw trackpad input (private MultitouchSupport framework)

typedef struct { float x, y; } MTVec;
typedef struct {
    int32_t frame; double timestamp;
    int32_t identifier, state, finger, hand;
    MTVec pos, vel;
    float total; int32_t pad0;
    float angle, major, minor;
    MTVec absPos, absVel;
    int32_t pad1, pad2; float density;
} MTTouch;
_Static_assert(sizeof(MTTouch) == 96, "MTTouch layout");

typedef void *MTDevice;
typedef void (*MTCallback)(MTDevice, MTTouch *, size_t, double, size_t);
static CFArrayRef (*MTCreateList)(void);
static void (*MTRegister)(MTDevice, MTCallback);
static void (*MTUnregister)(MTDevice, MTCallback);
static void (*MTStart)(MTDevice, int);
static void (*MTStop)(MTDevice);
static int (*MTFamily)(MTDevice, int *);

static int (*DSGet)(CGDirectDisplayID, float *);
static int (*DSSet)(CGDirectDisplayID, float);

static void loadPrivateSymbols(void) {
    void *mt = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY);
    if (mt) {
        MTCreateList = (CFArrayRef (*)(void))dlsym(mt, "MTDeviceCreateList");
        MTRegister = (void (*)(MTDevice, MTCallback))dlsym(mt, "MTRegisterContactFrameCallback");
        MTUnregister = (void (*)(MTDevice, MTCallback))dlsym(mt, "MTUnregisterContactFrameCallback");
        MTStart = (void (*)(MTDevice, int))dlsym(mt, "MTDeviceStart");
        MTStop = (void (*)(MTDevice))dlsym(mt, "MTDeviceStop");
        MTFamily = (int (*)(MTDevice, int *))dlsym(mt, "MTDeviceGetFamilyID");
    }
    void *ds = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
    if (ds) {
        DSGet = (int (*)(CGDirectDisplayID, float *))dlsym(ds, "DisplayServicesGetBrightness");
        DSSet = (int (*)(CGDirectDisplayID, float))dlsym(ds, "DisplayServicesSetBrightness");
    }
}

#pragma mark - Volume and brightness (values 0..1, or -1 when unavailable)

static AudioObjectID outputDevice(void) {
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, 0 };
    AudioObjectID dev = kAudioObjectUnknown; UInt32 size = sizeof dev;
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, &dev);
    return dev;
}
static const AudioObjectPropertyAddress kVolume = { 'vmvc', kAudioObjectPropertyScopeOutput, 0 };
static const AudioObjectPropertyAddress kMute = { kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, 0 };

static float getVolume(void) {
    Float32 v = 0; UInt32 size = sizeof v;
    return AudioObjectGetPropertyData(outputDevice(), &kVolume, 0, NULL, &size, &v) == noErr ? v : -1;
}
static BOOL isMuted(void) {
    UInt32 m = 0, size = sizeof m;
    return AudioObjectGetPropertyData(outputDevice(), &kMute, 0, NULL, &size, &m) == noErr && m;
}
static void setMuted(BOOL muted) {
    UInt32 m = muted;
    AudioObjectSetPropertyData(outputDevice(), &kMute, 0, NULL, sizeof m, &m);
}
static void setVolume(float v) {
    Float32 value = v;
    if (isMuted()) setMuted(NO);
    AudioObjectSetPropertyData(outputDevice(), &kVolume, 0, NULL, sizeof value, &value);
}
static CGDirectDisplayID brightnessDisplay(void) {  // the built-in screen, else the main one
    CGDirectDisplayID ids[16]; uint32_t n = 0;
    CGGetOnlineDisplayList(16, ids, &n);
    for (uint32_t i = 0; i < n; i++) if (CGDisplayIsBuiltin(ids[i])) return ids[i];
    return CGMainDisplayID();
}
static float getBrightness(void) {
    float v = 0;
    return DSGet && DSSet && DSGet(brightnessDisplay(), &v) == 0 ? v : -1;
}
static void setBrightness(float v) { if (DSSet) DSSet(brightnessDisplay(), v); }

#pragma mark - Actions

static NSArray<NSArray<NSString *> *> *actionList(void) {   // id, title, SF Symbol
    return @[
        @[@"previous", @"Previous", @"backward.fill"],
        @[@"playpause", @"Play/Pause", @"playpause.fill"],
        @[@"next", @"Next", @"forward.fill"],
        @[@"mute", @"Mute", @"speaker.slash.fill"],
        @[@"mission", @"Mission Control", @"rectangle.3.group"],
        @[@"desktop", @"Show Desktop", @"menubar.dock.rectangle"],
        @[@"screenshot", @"Screenshot", @"camera.viewfinder"],
        @[@"lock", @"Lock Screen", @"lock.fill"],
        @[@"displaysleep", @"Sleep Display", @"moon.fill"],
        @[@"none", @"Empty", @""],
    ];
}
static NSArray<NSString *> *actionInfo(NSString *action) {
    for (NSArray *a in actionList()) if ([a[0] isEqualToString:action]) return a;
    return nil;
}
static NSString *appPath(NSString *action) {
    return [action hasPrefix:@"app:"] ? [action substringFromIndex:4] : nil;
}
static NSString *actionTitle(NSString *action) {
    NSString *path = appPath(action);
    if (path) return path.lastPathComponent.stringByDeletingPathExtension;
    return actionInfo(action)[1] ?: @"Empty";
}

static void mediaKey(int key) {
    for (int down = 1; down >= 0; down--) {
        int state = down ? 0xA : 0xB;
        NSEvent *e = [NSEvent otherEventWithType:NSEventTypeSystemDefined location:NSZeroPoint
                                   modifierFlags:(NSEventModifierFlags)(state << 8) timestamp:0 windowNumber:0
                                         context:nil subtype:8 data1:(key << 16) | (state << 8) data2:-1];
        if (e.CGEvent) CGEventPost(kCGHIDEventTap, e.CGEvent);
    }
}
static void keystroke(CGKeyCode key, CGEventFlags flags) {
    for (int down = 1; down >= 0; down--) {
        CGEventRef e = CGEventCreateKeyboardEvent(NULL, key, down);
        CGEventSetFlags(e, flags);
        CGEventSetIntegerValueField(e, kCGEventSourceUserData, kOwnEvent);
        CGEventPost(kCGHIDEventTap, e);
        CFRelease(e);
    }
}
static void openApp(NSString *path, NSArray<NSString *> *arguments) {
    NSWorkspaceOpenConfiguration *c = [NSWorkspaceOpenConfiguration configuration];
    if (arguments) c.arguments = arguments;
    [NSWorkspace.sharedWorkspace openApplicationAtURL:[NSURL fileURLWithPath:path] configuration:c
                                    completionHandler:^(NSRunningApplication *app, NSError *error) {
        if (error) dispatch_async(dispatch_get_main_queue(), ^{ NSBeep(); });
    }];
}
static void runAction(NSString *a) {
    NSString *mission = @"/System/Applications/Mission Control.app";
    if (appPath(a)) openApp(appPath(a), nil);
    else if ([a isEqualToString:@"previous"]) mediaKey(18);
    else if ([a isEqualToString:@"playpause"]) mediaKey(16);
    else if ([a isEqualToString:@"next"]) mediaKey(17);
    else if ([a isEqualToString:@"mute"]) setMuted(!isMuted());
    else if ([a isEqualToString:@"mission"]) openApp(mission, nil);
    else if ([a isEqualToString:@"desktop"]) openApp(mission, @[@"1"]);
    else if ([a isEqualToString:@"screenshot"]) keystroke(23, kCGEventFlagMaskCommand | kCGEventFlagMaskShift);
    else if ([a isEqualToString:@"lock"]) keystroke(12, kCGEventFlagMaskCommand | kCGEventFlagMaskControl);
    else if ([a isEqualToString:@"displaysleep"])
        [NSTask launchedTaskWithExecutableURL:[NSURL fileURLWithPath:@"/usr/bin/pmset"]
                                    arguments:@[@"displaysleepnow"] error:NULL terminationHandler:nil];
}
static BOOL keepsPadOpen(NSString *a) {
    return [@[@"previous", @"playpause", @"next", @"mute", @"none"] containsObject:a];
}

#pragma mark - The on-screen pad

static NSColor *amber(void) { return [NSColor colorWithSRGBRed:1 green:0.698 blue:0.102 alpha:1]; }

@interface PadView : NSView
@property (copy) NSArray<NSString *> *actions;
@property PadTracker tracker;
@property float brightness, volume;
@property BOOL muted;
@property NSInteger fired;
@property (copy) NSString *message;
@end

@implementation PadView

- (void)drawSymbol:(NSString *)name size:(CGFloat)size color:(NSColor *)color center:(NSPoint)c {
    NSImageSymbolConfiguration *conf =
        [[NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightMedium]
            configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithPaletteColors:@[color]]];
    NSImage *img = [[NSImage imageWithSystemSymbolName:name accessibilityDescription:nil] imageWithSymbolConfiguration:conf];
    NSSize s = img.size;
    [img drawInRect:NSMakeRect(c.x - s.width / 2, c.y - s.height / 2, s.width, s.height)];
}

- (void)drawText:(NSString *)text size:(CGFloat)size color:(NSColor *)color center:(NSPoint)c width:(CGFloat)width {
    NSMutableParagraphStyle *p = [NSMutableParagraphStyle new];
    p.alignment = NSTextAlignmentCenter;
    p.lineBreakMode = NSLineBreakByTruncatingTail;
    [text drawInRect:NSMakeRect(c.x - width / 2, c.y - size * 0.7, width, size * 1.4) withAttributes:@{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:size weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: color, NSParagraphStyleAttributeName: p }];
}

- (void)drawSlider:(NSRect)r value:(float)value symbol:(NSString *)symbol active:(BOOL)active {
    NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:r xRadius:14 yRadius:14];
    [[NSColor colorWithWhite:1 alpha:0.08] setFill];
    [shape fill];
    if (value > 0) {
        [NSGraphicsContext saveGraphicsState];
        [shape addClip];
        [(active ? amber() : [NSColor colorWithWhite:1 alpha:0.28]) setFill];
        NSRectFillUsingOperation(NSMakeRect(r.origin.x, r.origin.y, r.size.width, r.size.height * value),
                                 NSCompositingOperationSourceOver);
        [NSGraphicsContext restoreGraphicsState];
    }
    // Amber needs dark ink, but only where the fill sits behind it.
    NSColor *top = active && r.size.height * value > r.size.height - 14 ? NSColor.blackColor : NSColor.whiteColor;
    NSColor *bottom = active && r.size.height * value > 24 ? NSColor.blackColor : NSColor.whiteColor;
    NSString *label = value < 0 ? @"–" : [NSString stringWithFormat:@"%d", (int)lroundf(value * 100)];
    [self drawText:label size:13 color:top center:NSMakePoint(NSMidX(r), NSMaxY(r) - 18) width:r.size.width];
    [self drawSymbol:symbol size:16 color:bottom center:NSMakePoint(NSMidX(r), NSMinY(r) + 20)];
}

- (void)drawRect:(NSRect)dirty {
    NSRect b = NSInsetRect(self.bounds, 14, 14);
    if (self.message) {
        [self drawText:self.message size:15 color:NSColor.whiteColor
                center:NSMakePoint(NSMidX(b), NSMidY(b)) width:b.size.width];
        return;
    }
    PadTracker t = self.tracker;
    CGFloat edge = b.size.width * PAD_EDGE, gap = 4;
    [self drawSlider:NSInsetRect(NSMakeRect(NSMinX(b), NSMinY(b), edge, b.size.height), gap, gap)
               value:self.brightness symbol:@"sun.max.fill" active:t.down && t.startZone == ZONE_LEFT];
    [self drawSlider:NSInsetRect(NSMakeRect(NSMaxX(b) - edge, NSMinY(b), edge, b.size.height), gap, gap)
               value:self.volume symbol:self.muted ? @"speaker.slash.fill" : @"speaker.wave.2.fill"
              active:t.down && t.startZone == ZONE_RIGHT];

    CGFloat w = (b.size.width - 2 * edge) / 3, h = b.size.height / 2;
    BOOL picking = t.down && !t.resting && t.startZone < ZONE_LEFT;
    for (int i = 0; i < 6; i++) {
        NSRect r = NSInsetRect(NSMakeRect(NSMinX(b) + edge + (i % 3) * w, NSMinY(b) + (i < 3 ? h : 0), w, h), gap, gap);
        BOOL fired = self.fired == i, on = picking && t.zone == i;
        [(fired ? NSColor.whiteColor : on ? amber() : [NSColor colorWithWhite:1 alpha:0.08]) setFill];
        [[NSBezierPath bezierPathWithRoundedRect:r xRadius:14 yRadius:14] fill];

        NSString *action = self.actions[i];
        if ([action isEqualToString:@"none"]) continue;
        NSColor *ink = fired || on ? NSColor.blackColor : NSColor.whiteColor;
        NSPoint icon = NSMakePoint(NSMidX(r), NSMidY(r) + 10);
        if (appPath(action))
            [[NSWorkspace.sharedWorkspace iconForFile:appPath(action)]
                drawInRect:NSMakeRect(icon.x - 20, icon.y - 20, 40, 40)];
        else [self drawSymbol:actionInfo(action)[2] size:25 color:ink center:icon];
        [self drawText:actionTitle(action) size:12 color:ink
                center:NSMakePoint(NSMidX(r), NSMinY(r) + 20) width:r.size.width - 12];
    }

    if (t.down) {
        NSPoint p = NSMakePoint(NSMinX(b) + t.x * b.size.width, NSMinY(b) + t.y * b.size.height);
        NSBezierPath *dot = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(p.x - 11, p.y - 11, 22, 22)];
        [[NSColor colorWithWhite:1 alpha:0.45] setFill]; [dot fill];
        [[NSColor colorWithWhite:0 alpha:0.35] setStroke]; [dot stroke];
    }
}
@end

#pragma mark - App

@interface App : NSObject <NSApplicationDelegate, NSMenuDelegate>
@end

static App *app;
static CGEventRef onEvent(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *info);
static void onTouches(MTDevice device, MTTouch *touches, size_t count, double timestamp, size_t frame);

@implementation App {
    NSStatusItem *_status;
    NSPanel *_panel;
    PadView *_view;
    CFMachPortRef _tap;
    NSTimer *_holdTimer, *_watchdog;
    CFArrayRef _devices;
    BOOL _open;
    CFTimeInterval _openedAt;
    CGPoint _cursor;
    PadTracker _tracker;
    float _level;
    int _levelZone;
    BOOL _applying, _levelChanged;
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    loadPrivateSymbols();
    [NSUserDefaults.standardUserDefaults registerDefaults:@{
        @"holdKey": @(kRightCommand),
        @"actions": @[@"previous", @"playpause", @"next", @"mute", @"mission", @"screenshot"] }];
    [self buildPanel];
    _status = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    NSImage *mark = [NSImage imageWithSize:NSMakeSize(18, 18) flipped:NO drawingHandler:^BOOL(NSRect r) {
        [NSColor.blackColor setFill];       // the logo's H: two sliders and a fingertip
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(2, 2, 4, 14) xRadius:2 yRadius:2] fill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(12, 2, 4, 14) xRadius:2 yRadius:2] fill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(7, 8, 4, 4)] fill];
        return YES;
    }];
    mark.template = YES;                    // macOS recolors it for light and dark menu bars
    mark.accessibilityDescription = @"Hold-Up";
    _status.button.image = mark;
    _status.menu = [NSMenu new];
    _status.menu.delegate = self;
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{ (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES });
    [self startTap];
}

- (void)startTap {      // retries until Accessibility is granted, so no relaunch is needed
    if (_tap) return;
    CGEventMask mask = CGEventMaskBit(kCGEventFlagsChanged) | CGEventMaskBit(kCGEventKeyDown)
        | CGEventMaskBit(kCGEventMouseMoved) | CGEventMaskBit(kCGEventScrollWheel)
        | CGEventMaskBit(kCGEventLeftMouseDown) | CGEventMaskBit(kCGEventLeftMouseUp) | CGEventMaskBit(kCGEventLeftMouseDragged)
        | CGEventMaskBit(kCGEventRightMouseDown) | CGEventMaskBit(kCGEventRightMouseUp) | CGEventMaskBit(kCGEventRightMouseDragged);
    if (AXIsProcessTrusted())
        _tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, onEvent, NULL);
    if (!_tap) { [self performSelector:@selector(startTap) withObject:nil afterDelay:2]; return; }
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(NULL, _tap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), src, kCFRunLoopCommonModes);
    CFRelease(src);
}

- (void)buildPanel {
    NSRect r = NSMakeRect(0, 0, 520, 300);
    _panel = [[NSPanel alloc] initWithContentRect:r
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
    _panel.level = NSScreenSaverWindowLevel;
    _panel.opaque = NO;
    _panel.backgroundColor = NSColor.clearColor;
    _panel.ignoresMouseEvents = YES;
    _panel.hidesOnDeactivate = NO;
    _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary
        | NSWindowCollectionBehaviorStationary;
    _panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    NSVisualEffectView *glass = [[NSVisualEffectView alloc] initWithFrame:r];
    glass.material = NSVisualEffectMaterialHUDWindow;
    glass.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    glass.state = NSVisualEffectStateActive;
    glass.wantsLayer = YES;
    glass.layer.cornerRadius = 28;
    glass.layer.masksToBounds = YES;
    _view = [[PadView alloc] initWithFrame:r];
    _view.fired = ZONE_NONE;
    [glass addSubview:_view];
    _panel.contentView = glass;
}

#pragma mark Opening and closing

- (NSInteger)holdKey { return [NSUserDefaults.standardUserDefaults integerForKey:@"holdKey"]; }
- (NSArray<NSString *> *)actions { return [NSUserDefaults.standardUserDefaults stringArrayForKey:@"actions"]; }

- (CGEventFlags)holdMask { return self.holdKey == kRightCommand ? kCGEventFlagMaskCommand : kCGEventFlagMaskAlternate; }

- (void)cancelHold { [_holdTimer invalidate]; _holdTimer = nil; }

- (void)openPad {
    [self cancelHold];
    if (_open || CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft)) return;
    _open = YES;
    CFTimeInterval openedAt = _openedAt = CACurrentMediaTime();
    memset(&_tracker, 0, sizeof _tracker);

    CGEventRef e = CGEventCreate(NULL);
    _cursor = CGEventGetLocation(e);
    CFRelease(e);
    CGAssociateMouseAndMouseCursorPosition(false);

    int trackpads = 0;
    if (MTCreateList && MTRegister && MTUnregister && MTStart && MTStop && (_devices = MTCreateList())) {
        for (CFIndex i = 0; i < CFArrayGetCount(_devices); i++) {
            MTDevice d = (MTDevice)CFArrayGetValueAtIndex(_devices, i);
            if ([self isMagicMouse:d]) continue;
            MTRegister(d, onTouches);
            MTStart(d, 0);
            trackpads++;
        }
    }
    _view.message = trackpads ? nil : @"No trackpad found";
    _view.actions = self.actions;
    _view.fired = ZONE_NONE;
    [self refresh];

    NSScreen *screen = NSScreen.mainScreen;
    for (NSScreen *s in NSScreen.screens) if (NSMouseInRect(NSEvent.mouseLocation, s.frame, NO)) screen = s;
    NSRect f = screen.visibleFrame;
    [_panel setFrameOrigin:NSMakePoint(NSMidX(f) - _panel.frame.size.width / 2, NSMinY(f) + f.size.height * 0.14)];
    [self fadeTo:1];

    // If a key-up is ever missed, never leave the cursor locked. Only trust the system's
    // key state if it agrees the key is down now; otherwise fall back to a time limit.
    CGEventFlags own = self.holdMask;
    BOOL reliable = (CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState) & own) != 0;
    __weak App *weak = self;
    _watchdog = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
        BOOL up = !(CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState) & own);
        if (reliable && up) [weak closePad:@"watchdog: key is up"];
        else if (CACurrentMediaTime() - openedAt > 30) [weak closePad:@"watchdog: time limit"];
    }];
}

- (void)closePad:(NSString *)reason {
    [self cancelHold];
    if (!_open) return;
    [NSUserDefaults.standardUserDefaults setObject:reason forKey:@"lastClose"];   // for troubleshooting
    _open = NO;
    [_watchdog invalidate]; _watchdog = nil;
    if (_devices) {
        for (CFIndex i = 0; i < CFArrayGetCount(_devices); i++) {
            MTDevice d = (MTDevice)CFArrayGetValueAtIndex(_devices, i);
            if ([self isMagicMouse:d]) continue;
            MTUnregister(d, onTouches);
            MTStop(d);
        }
        CFArrayRef old = _devices;      // let any in-flight frame finish before freeing
        _devices = NULL;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ CFRelease(old); });
    }
    CGWarpMouseCursorPosition(_cursor);
    CGAssociateMouseAndMouseCursorPosition(true);
    [self fadeTo:0];
}

- (BOOL)isMagicMouse:(MTDevice)d {
    int family = 0;
    if (MTFamily) MTFamily(d, &family);
    return family == 112 || family == 113;
}

- (void)fadeTo:(CGFloat)alpha {
    BOOL still = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
    if (alpha > 0 && !_panel.visible) _panel.alphaValue = 0;
    if (alpha > 0) [_panel orderFrontRegardless];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) {
        c.duration = still ? 0 : 0.1;
        self->_panel.animator.alphaValue = alpha;
    } completionHandler:^{ if (!self->_open) [self->_panel orderOut:nil]; }];
}

#pragma mark Touches

- (void)touches:(const PadContact *)c count:(int)n {
    if (!_open) return;
    BOOL wasDown = _tracker.down;
    PadEvent e = pad_update(&_tracker, c, n, CACurrentMediaTime() - _openedAt);
    if (!wasDown && _tracker.startZone == ZONE_LEFT) _level = getBrightness();
    if (!wasDown && _tracker.startZone == ZONE_RIGHT) _level = getVolume();

    if (e.kind == PAD_SLIDE && _level >= 0) {
        _level = fminf(1, fmaxf(0, _level + e.delta));
        _levelZone = e.zone;
        _levelChanged = YES;
        [self applyLevel];
        if (e.zone == ZONE_LEFT) _view.brightness = _level;     // the bar follows the finger, not the hardware
        else { _view.volume = _level; _view.muted = NO; }
    } else if (e.kind == PAD_TAP) {
        NSString *action = self.actions[e.zone];
        if (!keepsPadOpen(action)) [self closePad:@"action"];
        runAction(action);
        if (![action isEqualToString:@"none"]) {
            _view.fired = e.zone;
            [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(clearFlash) object:nil];
            [self performSelector:@selector(clearFlash) withObject:nil afterDelay:0.14];
        }
    }
    if ((!wasDown && _tracker.down) || e.kind == PAD_TAP) [self refresh];
    else { _view.tracker = _tracker; _view.needsDisplay = YES; }
}
// Sets the newest level off the main thread. Movements that arrive while the hardware is busy
// are merged, so a slow audio device cannot hold up the pad or fall behind the finger.
- (void)applyLevel {
    if (_applying || !_levelChanged) return;
    _applying = YES;
    _levelChanged = NO;
    float level = _level;
    int zone = _levelZone;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        if (zone == ZONE_LEFT) setBrightness(level); else setVolume(level);
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_applying = NO;
            [self applyLevel];
        });
    });
}
- (void)clearFlash { _view.fired = ZONE_NONE; _view.needsDisplay = YES; }
- (void)refresh {
    _view.tracker = _tracker;
    _view.brightness = getBrightness();
    _view.volume = getVolume();
    _view.muted = isMuted();
    _view.needsDisplay = YES;
}

#pragma mark Keyboard and mouse

- (BOOL)swallow:(CGEventType)type event:(CGEventRef)event {   // YES hides the event from other apps
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        CGEventTapEnable(_tap, true);
        return NO;
    }
    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == kOwnEvent) return NO;

    if (type == kCGEventFlagsChanged) {
        NSInteger key = self.holdKey;
        CGEventFlags flags = CGEventGetFlags(event), own = self.holdMask;
        CGEventFlags deviceBit = key == kRightCommand ? 0x10 : 0x40;    // right-hand key only
        CGEventFlags others = (kCGEventFlagMaskCommand | kCGEventFlagMaskAlternate
                               | kCGEventFlagMaskShift | kCGEventFlagMaskControl) & ~own;
        BOOL isKey = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode) == key;
        if (flags & others) [self closePad:@"another modifier"];
        else if (!(flags & own) || (isKey && !(flags & deviceBit))) [self closePad:@"key released"];
        else if (isKey && !_open && !_holdTimer)
            _holdTimer = [NSTimer scheduledTimerWithTimeInterval:kHoldDelay target:self
                                                        selector:@selector(openPad) userInfo:nil repeats:NO];
        return NO;
    }
    if (type == kCGEventKeyDown) { [self closePad:@"key pressed"]; return NO; }        // it was a normal shortcut
    if (!_open) {
        if (type == kCGEventLeftMouseDown || type == kCGEventRightMouseDown) [self cancelHold];
        return NO;
    }
    if (type == kCGEventMouseMoved || type == kCGEventLeftMouseDragged || type == kCGEventRightMouseDragged)
        CGWarpMouseCursorPosition(_cursor);
    return YES;
}

#pragma mark Menu

- (NSMenuItem *)item:(NSString *)title action:(SEL)sel value:(id)value on:(BOOL)on {
    NSMenuItem *i = [[NSMenuItem alloc] initWithTitle:title action:sel keyEquivalent:@""];
    i.target = self; i.representedObject = value; i.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    return i;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    NSString *keyName = self.holdKey == kRightCommand ? @"Right Command" : @"Right Option";
    if (_tap) [menu addItem:[self item:[NSString stringWithFormat:@"Hold %@ to open the pad", keyName] action:NULL value:nil on:NO]];
    else [menu addItem:[self item:@"Allow access in Privacy & Security…" action:@selector(openPrivacy:) value:nil on:NO]];
    [menu addItem:NSMenuItem.separatorItem];

    NSArray *places = @[@"Top left", @"Top middle", @"Top right", @"Bottom left", @"Bottom middle", @"Bottom right"];
    NSArray *actions = self.actions;
    for (NSInteger n = 0; n < 6; n++) {
        NSMenuItem *slot = [self item:[NSString stringWithFormat:@"%@: %@", places[n], actionTitle(actions[n])] action:NULL value:nil on:NO];
        slot.submenu = [NSMenu new];
        for (NSArray *a in actionList())
            [slot.submenu addItem:[self item:a[1] action:@selector(setAction:) value:@[@(n), a[0]] on:[actions[n] isEqualToString:a[0]]]];
        [slot.submenu addItem:NSMenuItem.separatorItem];
        [slot.submenu addItem:[self item:@"Open an app…" action:@selector(chooseApp:) value:@(n) on:appPath(actions[n]) != nil]];
        [menu addItem:slot];
    }
    [menu addItem:NSMenuItem.separatorItem];

    NSMenuItem *keys = [self item:@"Hold key" action:NULL value:nil on:NO];
    keys.submenu = [NSMenu new];
    [keys.submenu addItem:[self item:@"Right Command" action:@selector(setKey:) value:@(kRightCommand) on:self.holdKey == kRightCommand]];
    [keys.submenu addItem:[self item:@"Right Option" action:@selector(setKey:) value:@(kRightOption) on:self.holdKey == kRightOption]];
    [menu addItem:keys];
    if (@available(macOS 13.0, *))
        [menu addItem:[self item:@"Open at login" action:@selector(toggleLogin:) value:nil
                              on:SMAppService.mainAppService.status == SMAppServiceStatusEnabled]];
    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *quit = [self item:@"Quit Hold-Up" action:@selector(terminate:) value:nil on:NO];
    quit.target = NSApp;
    [menu addItem:quit];
}

- (void)save:(NSString *)action slot:(NSInteger)n {
    NSMutableArray *a = self.actions.mutableCopy;
    a[n] = action;
    [NSUserDefaults.standardUserDefaults setObject:a forKey:@"actions"];
}
- (void)setAction:(NSMenuItem *)i { [self save:i.representedObject[1] slot:[i.representedObject[0] integerValue]]; }
- (void)setKey:(NSMenuItem *)i { [NSUserDefaults.standardUserDefaults setObject:i.representedObject forKey:@"holdKey"]; }
- (void)chooseApp:(NSMenuItem *)i {
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.directoryURL = [NSURL fileURLWithPath:@"/Applications"];
    p.allowedFileTypes = @[@"app"];
    [NSApp activateIgnoringOtherApps:YES];
    if ([p runModal] == NSModalResponseOK)
        [self save:[@"app:" stringByAppendingString:p.URL.path] slot:[i.representedObject integerValue]];
}
- (void)openPrivacy:(id)sender {
    [NSWorkspace.sharedWorkspace openURL:
        [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security"]];
}
- (void)toggleLogin:(id)sender {
    if (@available(macOS 13.0, *)) {
        SMAppService *s = SMAppService.mainAppService;
        NSError *error = nil;
        BOOL ok = s.status == SMAppServiceStatusEnabled ? [s unregisterAndReturnError:&error] : [s registerAndReturnError:&error];
        if (!ok && error) [[NSAlert alertWithError:error] runModal];
    }
}
- (void)applicationWillTerminate:(NSNotification *)n { [self closePad:@"quit"]; }
@end

static CGEventRef onEvent(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *info) {
    return [app swallow:type event:event] ? NULL : event;
}

static void onTouches(MTDevice device, MTTouch *touches, size_t count, double timestamp, size_t frame) {
    struct { PadContact c[10]; int n; } f = { .n = 0 };
    for (size_t i = 0; i < count && f.n < 10; i++)
        if (touches[i].state == 3 || touches[i].state == 4)     // making contact, or touching
            f.c[f.n++] = (PadContact){ touches[i].identifier, touches[i].pos.x, touches[i].pos.y };
    dispatch_async(dispatch_get_main_queue(), ^{ [app touches:f.c count:f.n]; });
}

int main(void) {
    @autoreleasepool {
        app = [App new];
        NSApplication *a = [NSApplication sharedApplication];
        [a setActivationPolicy:NSApplicationActivationPolicyAccessory];
        a.delegate = app;
        [a run];
    }
    return 0;
}
