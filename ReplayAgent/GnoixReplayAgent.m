//
//  GnoixReplayAgent.m
//  Companion tweak for Gnoix's MCP remote control, with an in-app visual recorder.
//
//  Design note (important): the overlay is NOT its own UIWindow.
//  A second UIWindow sits above the app and swallows every touch, even when its hitTest: returns nil -
//  UIKit does not forward the event back down to the app window (verified on device: the whole screen
//  became untappable). So the overlay is a plain subview of the app's key window whose hitTest: returns
//  the REC button and nil everywhere else, which lets UIKit fall through to the app's own views.
//
//  Commands (NDJSON over 127.0.0.1:8960):
//    tap / swipe / text / record_start / record_stop / replay / params_get / params_set /
//    ui_show / ui_hide / script_save / script_list / status
//
//  Pushes: hello, record, record_stop, params, scripts, ack, status, text
//
//  No third-party dependencies.
//

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>

static const int kGXPort = 8960;

#pragma mark - parameters

@interface GXParams : NSObject
@property (nonatomic) double speed;
@property (nonatomic) NSInteger loop;
@property (nonatomic) double stepDelayMs;
@property (nonatomic, copy) NSString *matchBy;
@property (nonatomic, copy) NSString *onError;
@property (nonatomic) BOOL showOverlay;
@property (nonatomic) BOOL ripple;
+ (instancetype)shared;
- (NSDictionary *)dictionary;
- (void)apply:(NSDictionary *)dict;
@end

@implementation GXParams
+ (instancetype)shared {
    static GXParams *p; static dispatch_once_t once;
    dispatch_once(&once, ^{
        p = [GXParams new];
        NSDictionary *d = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"gnoix.agent.params"];
        p.speed = d[@"speed"] ? [d[@"speed"] doubleValue] : 1.0;
        p.loop = d[@"loop"] ? [d[@"loop"] integerValue] : 1;
        p.stepDelayMs = d[@"stepDelayMs"] ? [d[@"stepDelayMs"] doubleValue] : 120;
        p.matchBy = d[@"matchBy"] ?: @"point";
        p.onError = d[@"onError"] ?: @"continue";
        p.showOverlay = d[@"showOverlay"] ? [d[@"showOverlay"] boolValue] : YES;
        p.ripple = d[@"ripple"] ? [d[@"ripple"] boolValue] : YES;
    });
    return p;
}
- (NSDictionary *)dictionary {
    return @{@"speed": @(self.speed), @"loop": @(self.loop), @"stepDelayMs": @(self.stepDelayMs),
             @"matchBy": self.matchBy ?: @"point", @"onError": self.onError ?: @"continue",
             @"showOverlay": @(self.showOverlay), @"ripple": @(self.ripple)};
}
- (void)apply:(NSDictionary *)d {
    if (d[@"speed"]) self.speed = [d[@"speed"] doubleValue];
    if (d[@"loop"]) self.loop = [d[@"loop"] integerValue];
    if (d[@"stepDelayMs"]) self.stepDelayMs = [d[@"stepDelayMs"] doubleValue];
    if (d[@"matchBy"]) self.matchBy = d[@"matchBy"];
    if (d[@"onError"]) self.onError = d[@"onError"];
    if (d[@"showOverlay"] != nil) self.showOverlay = [d[@"showOverlay"] boolValue];
    if (d[@"ripple"] != nil) self.ripple = [d[@"ripple"] boolValue];
    [[NSUserDefaults standardUserDefaults] setObject:[self dictionary] forKey:@"gnoix.agent.params"];
}
@end

#pragma mark - transport

static int gSocket = -1;

static int GXWrite(NSDictionary *payload) {
    if (gSocket < 0 || !payload) return -1;
    NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!json) return -1;
    NSMutableData *line = [json mutableCopy];
    uint8_t nl = '\n';
    [line appendBytes:&nl length:1];
    return (int)write(gSocket, line.bytes, line.length);
}

static void GXEvent(NSString *kind, NSDictionary *body) {
    NSMutableDictionary *p = [body mutableCopy] ?: [NSMutableDictionary dictionary];
    p[@"event"] = kind;
    p[@"ts"] = @((long long)(CFAbsoluteTimeGetCurrent() * 1000));
    GXWrite(p);
}

#pragma mark - recording state

static NSMutableArray<NSDictionary *> *gSteps = nil;
static BOOL gRecording = NO;
static CFAbsoluteTime gT0 = 0;
static IMP gOrigSendEvent = NULL;
static NSInteger gTapCount = 0;

static void GXUpdateOverlay(void);
static void GXRecord(BOOL on);
static UIWindow *GXKeyWindow(void);

#pragma mark - overlay (passthrough subview)

@interface GXOverlayView : UIView
@property (nonatomic, strong) UIButton *recButton;
@property (nonatomic, strong) UILabel *badge;
@property (nonatomic, strong) UILabel *hint;
- (void)refresh;
- (void)pulseAt:(CGPoint)point;
@end

@implementation GXOverlayView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.clearColor;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

        CGFloat w = frame.size.width;
        UIButton *rec = [UIButton buttonWithType:UIButtonTypeSystem];
        rec.frame = CGRectMake(MAX(12, w - 96), 96, 84, 36);
        rec.backgroundColor = [UIColor colorWithWhite:0 alpha:0.72];
        [rec setTitle:@"REC" forState:UIControlStateNormal];
        [rec setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        rec.titleLabel.font = [UIFont boldSystemFontOfSize:14];
        rec.layer.cornerRadius = 18;
        rec.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        [rec addTarget:self action:@selector(toggleRecord) forControlEvents:UIControlEventTouchUpInside];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)];
        [rec addGestureRecognizer:pan];
        [self addSubview:rec];
        self.recButton = rec;

        UILabel *badge = [[UILabel alloc] initWithFrame:CGRectMake(MAX(12, w - 96), 138, 84, 22)];
        badge.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
        badge.textColor = UIColor.whiteColor;
        badge.backgroundColor = [UIColor colorWithWhite:0 alpha:0.6];
        badge.textAlignment = NSTextAlignmentCenter;
        badge.layer.cornerRadius = 8;
        badge.clipsToBounds = YES;
        badge.text = @"steps 0";
        badge.userInteractionEnabled = NO;
        badge.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        [self addSubview:badge];
        self.badge = badge;

        UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(MAX(12, w - 150), 164, 138, 18)];
        hint.font = [UIFont systemFontOfSize:10];
        hint.textColor = [UIColor colorWithWhite:1 alpha:0.85];
        hint.textAlignment = NSTextAlignmentRight;
        hint.userInteractionEnabled = NO;
        hint.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        hint.text = @"gnoix agent";
        [self addSubview:hint];
        self.hint = hint;
    }
    return self;
}

// 关键：只有 REC 按钮吃事件，其它一律返回 nil → UIKit 继续往下层 App 的视图走。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || self.alpha < 0.01) return nil;
    CGPoint inButton = [self convertPoint:point toView:self.recButton];
    if (self.recButton && CGRectContainsPoint(self.recButton.bounds, inButton)) {
        return [self.recButton hitTest:[self.recButton convertPoint:point fromView:self] withEvent:event] ?: self.recButton;
    }
    if (CGRectContainsPoint(self.badge.frame, point) || CGRectContainsPoint(self.hint.frame, point)) {
        return nil;   // 装饰不接事件
    }
    return nil;       // 其余穿透
}

- (void)drag:(UIPanGestureRecognizer *)pan {
    CGPoint t = [pan translationInView:self];
    self.recButton.center = CGPointMake(self.recButton.center.x + t.x, self.recButton.center.y + t.y);
    self.badge.center = CGPointMake(self.badge.center.x + t.x, self.badge.center.y + t.y);
    self.hint.center = CGPointMake(self.hint.center.x + t.x, self.hint.center.y + t.y);
    [pan setTranslation:CGPointZero inView:self];
}

- (void)refresh {
    self.badge.text = [NSString stringWithFormat:@"steps %lu", (unsigned long)gSteps.count];
    [self.recButton setTitle:(gRecording ? @"STOP" : @"REC") forState:UIControlStateNormal];
    self.recButton.backgroundColor = gRecording ? [UIColor colorWithRed:0.85 green:0.15 blue:0.15 alpha:0.85]
                                                : [UIColor colorWithWhite:0 alpha:0.72];
    self.hint.text = [NSString stringWithFormat:@"%.1fx  loop %ld", GXParams.shared.speed, (long)GXParams.shared.loop];
}

- (void)toggleRecord {
    GXRecord(gRecording ? NO : YES);
    [self refresh];
}

- (void)pulseAt:(CGPoint)point {
    if (!GXParams.shared.ripple) return;
    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(point.x - 14, point.y - 14, 28, 28)];
    dot.backgroundColor = [UIColor colorWithRed:1 green:0.3 blue:0.3 alpha:0.35];
    dot.layer.cornerRadius = 14;
    dot.userInteractionEnabled = NO;
    [self addSubview:dot];
    [UIView animateWithDuration:0.45 animations:^{
        dot.transform = CGAffineTransformMakeScale(2.2, 2.2);
        dot.alpha = 0;
    } completion:^(BOOL finished) {
        dispatch_async(dispatch_get_main_queue(), ^{ [dot removeFromSuperview]; });
    }];
}
@end

static GXOverlayView *gOverlay = nil;

static void GXAttachOverlay(void) {
    UIWindow *window = GXKeyWindow();
    if (!window) return;
    if (!gOverlay) {
        gOverlay = [[GXOverlayView alloc] initWithFrame:window.bounds];
    }
    if (gOverlay.superview != window) {
        [gOverlay removeFromSuperview];
        gOverlay.frame = window.bounds;
        [window addSubview:gOverlay];
    }
    gOverlay.hidden = !GXParams.shared.showOverlay;
    [gOverlay refresh];
}

static void GXUpdateOverlay(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!GXParams.shared.showOverlay) {
            gOverlay.hidden = YES;
            return;
        }
        GXAttachOverlay();
        // 键盘/旋转时 window 可能换，隔一小会儿再校正一次
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ GXAttachOverlay(); });
    });
}

static NSDictionary *GXStep(UIView *hit, CGPoint p, NSString *op) {
    NSString *label = @"";
    for (UIView *v = hit; v; v = v.superview) {
        NSString *candidate = nil;
        if ([v isKindOfClass:[UILabel class]]) candidate = ((UILabel *)v).text;
        else if ([v isKindOfClass:[UIButton class]]) candidate = [(UIButton *)v titleForState:UIControlStateNormal];
        else if (v.accessibilityLabel.length) candidate = v.accessibilityLabel;
        else if (v.accessibilityIdentifier.length) candidate = v.accessibilityIdentifier;
        if (candidate.length) { label = candidate; break; }
    }
    return @{@"t": @((CFAbsoluteTimeGetCurrent() - gT0) * 1000.0),
             @"op": op, @"x": @(round(p.x)), @"y": @(round(p.y)),
             @"label": label, @"cls": NSStringFromClass(hit.class) ?: @""};
}

#pragma mark - touch injection

static UITouch *GXMakeTouch(UIWindow *window, UIView *view, CGPoint point, UITouchPhase phase) {
    UITouch *touch = [[UITouch alloc] init];
    @try {
        [touch setValue:window forKey:@"window"];
        [touch setValue:view forKey:@"view"];
        [touch setValue:@(phase) forKey:@"phase"];
        [touch setValue:@(CFAbsoluteTimeGetCurrent()) forKey:@"timestamp"];
        NSValue *value = [NSValue valueWithCGPoint:point];
        [touch setValue:value forKey:@"locationInWindow"];
        [touch setValue:value forKey:@"preciseLocationInWindow"];
    } @catch (NSException *e) { return nil; }
    return touch;
}

static UIWindow *GXKeyWindow(void) {
    UIWindow *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.isKeyWindow) return w;
            if (!fallback && w.windowLevel <= UIWindowLevelNormal + 1 && !w.hidden) fallback = w;
        }
    }
    return fallback ?: UIApplication.sharedApplication.windows.firstObject;
}

static BOOL GXSendTouch(UIWindow *window, CGPoint point, UITouchPhase phase) {
    UIView *hit = [window hitTest:point withEvent:nil] ?: window;
    UITouch *touch = GXMakeTouch(window, hit, point, phase);
    if (!touch) return NO;
    UIEvent *event = [[UIEvent alloc] init];
    @try {
        [event setValue:[NSSet setWithObject:touch] forKey:@"allTouches"];
        [window sendEvent:event];
        return YES;
    } @catch (NSException *e) { return NO; }
}

static BOOL GXTapSync(CGPoint point) {
    __block BOOL ok = NO;
    void (^work)(void) = ^{
        UIWindow *window = GXKeyWindow();
        if (!window) return;
        ok = GXSendTouch(window, point, UITouchPhaseBegan);
        ok = GXSendTouch(window, point, UITouchPhaseEnded) && ok;
        if (!ok) {
            UIView *hit = [window hitTest:point withEvent:nil];
            for (UIView *v = hit; v; v = v.superview) {
                if ([v isKindOfClass:[UIControl class]]) {
                    [(UIControl *)v sendActionsForControlEvents:UIControlEventTouchUpInside];
                    ok = YES; break;
                }
            }
        }
        if (ok) gTapCount++;
        if (gOverlay && GXParams.shared.ripple) [gOverlay pulseAt:point];
    };
    if (NSThread.isMainThread) work(); else dispatch_sync(dispatch_get_main_queue(), work);
    return ok;
}

static void GXSwipeSync(CGPoint from, CGPoint to) {
    void (^work)(void) = ^{
        UIWindow *window = GXKeyWindow();
        if (!window) return;
        GXSendTouch(window, from, UITouchPhaseBegan);
        for (NSInteger i = 1; i <= 12; i++) {
            CGFloat t = (CGFloat)i / 12.0;
            GXSendTouch(window, CGPointMake(from.x + (to.x - from.x) * t, from.y + (to.y - from.y) * t),
                        UITouchPhaseMoved);
        }
        GXSendTouch(window, to, UITouchPhaseEnded);
    };
    if (NSThread.isMainThread) work(); else dispatch_sync(dispatch_get_main_queue(), work);
}

static void GXTextSync(NSString *text) {
    void (^work)(void) = ^{
        UIResponder *responder = nil;
        SEL sel = NSSelectorFromString(@"_firstResponder");
        for (UIWindow *window in UIApplication.sharedApplication.windows) {
            if ([window respondsToSelector:sel]) {
                responder = ((id (*)(id, SEL))objc_msgSend)(window, sel);
                if (responder) break;
            }
        }
        if ([responder conformsToProtocol:@protocol(UIKeyInput)]) {
            [(id<UIKeyInput>)responder insertText:text ?: @""];
            GXEvent(@"text", @{@"ok": @YES, @"length": @(text.length)});
        } else {
            GXEvent(@"text", @{@"ok": @NO, @"reason": @"no first responder accepting text"});
        }
    };
    if (NSThread.isMainThread) work(); else dispatch_sync(dispatch_get_main_queue(), work);
}

#pragma mark - record / replay

static void GXSendEvent(id self, SEL _cmd, UIEvent *event) {
    if (gRecording) {
        for (UITouch *touch in event.allTouches) {
            if (touch.phase == UITouchPhaseEnded) {
                CGPoint p = [touch locationInView:touch.window];
                UIView *hit = [touch.window hitTest:p withEvent:event];
                NSDictionary *step = GXStep(hit, p, @"ended");
                [gSteps addObject:step];
                GXEvent(@"record", @{@"step": step});
                if (gOverlay) [gOverlay refresh];
            }
        }
    }
    if (gOrigSendEvent) ((void (*)(id, SEL, UIEvent *))gOrigSendEvent)(self, _cmd, event);
}

static void GXRecord(BOOL on) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method m = class_getInstanceMethod([UIWindow class], @selector(sendEvent:));
        if (m) gOrigSendEvent = method_setImplementation(m, (IMP)GXSendEvent);
    });
    if (on) { gSteps = [NSMutableArray array]; gT0 = CFAbsoluteTimeGetCurrent(); }
    gRecording = on;
    GXUpdateOverlay();
}

static void GXReplay(NSArray<NSDictionary *> *steps, double speed, NSInteger loop) {
    if (!steps.count) {
        GXEvent(@"ack", @{@"cmd": @"replay", @"ok": @NO, @"reason": @"empty script"});
        return;
    }
    double factor = speed <= 0 ? 1.0 : speed;
    NSInteger rounds = MAX(1, loop);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (NSInteger r = 0; r < rounds; r++) {
            double lastT = 0;
            for (NSDictionary *step in steps) {
                double t = [step[@"t"] doubleValue];
                double delay = (t - lastT) / 1000.0 / factor + GXParams.shared.stepDelayMs / 1000.0;
                lastT = t;
                if (delay > 0) [NSThread sleepForTimeInterval:delay];
                NSString *op = step[@"op"] ?: @"";
                CGPoint p = CGPointMake([step[@"x"] doubleValue], [step[@"y"] doubleValue]);
                if ([op isEqualToString:@"ended"] || [op isEqualToString:@"tap"]) {
                    if (!GXTapSync(p) && [GXParams.shared.onError isEqualToString:@"abort"]) {
                        GXEvent(@"ack", @{@"cmd": @"replay", @"ok": @NO, @"reason": @"step failed"});
                        return;
                    }
                } else if ([op isEqualToString:@"text"] && step[@"text"]) {
                    GXTextSync(step[@"text"]);
                }
            }
        }
        GXEvent(@"ack", @{@"cmd": @"replay", @"ok": @YES, @"steps": @(steps.count), @"loop": @(rounds)});
    });
}

#pragma mark - script storage

static NSString *GXScriptDir(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/GnoixAgentScripts"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSString *GXScriptPath(NSString *name) {
    NSString *safe = (name.length ? name : @"default");
    return [GXScriptDir() stringByAppendingPathComponent:[safe stringByAppendingPathExtension:@"json"]];
}

static NSArray<NSDictionary *> *GXLoadScript(NSString *name) {
    NSData *d = [NSData dataWithContentsOfFile:GXScriptPath(name)];
    if (!d) return @[];
    NSDictionary *o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return o[@"steps"] ?: @[];
}

static BOOL GXSaveScript(NSString *name, NSArray *steps) {
    NSDictionary *o = @{@"name": name.length ? name : @"default",
                        @"steps": steps ?: @[],
                        @"createdAt": @((long long)[NSDate date].timeIntervalSince1970)};
    NSData *d = [NSJSONSerialization dataWithJSONObject:o options:NSJSONWritingPrettyPrinted error:nil];
    return [d writeToFile:GXScriptPath(name) atomically:YES];
}

#pragma mark - command dispatch

static void GXHandle(NSDictionary *cmd) {
    NSString *name = cmd[@"cmd"];
    if (![name isKindOfClass:[NSString class]]) return;

    if ([name isEqualToString:@"status"]) {
        GXEvent(@"status", @{@"pid": @(getpid()),
                             @"bundle": NSBundle.mainBundle.bundleIdentifier ?: @"",
                             @"recording": @(gRecording),
                             @"steps": @(gSteps.count),
                             @"taps": @(gTapCount),
                             @"params": [GXParams.shared dictionary]});
        return;
    }
    if ([name isEqualToString:@"tap"]) {
        BOOL ok = GXTapSync(CGPointMake([cmd[@"x"] doubleValue], [cmd[@"y"] doubleValue]));
        GXEvent(@"ack", @{@"cmd": name, @"ok": @(ok)});
        return;
    }
    if ([name isEqualToString:@"swipe"]) {
        GXSwipeSync(CGPointMake([cmd[@"x1"] doubleValue], [cmd[@"y1"] doubleValue]),
                    CGPointMake([cmd[@"x2"] doubleValue], [cmd[@"y2"] doubleValue]));
        GXEvent(@"ack", @{@"cmd": name, @"ok": @YES});
        return;
    }
    if ([name isEqualToString:@"text"]) {
        GXTextSync(cmd[@"text"] ?: @"");
        return;
    }
    if ([name isEqualToString:@"record_start"]) {
        GXRecord(YES);
        GXEvent(@"ack", @{@"cmd": name, @"ok": @YES});
        return;
    }
    if ([name isEqualToString:@"record_stop"]) {
        NSArray *steps = [gSteps copy] ?: @[];
        GXRecord(NO);
        GXEvent(@"record_stop", @{@"steps": steps, @"count": @(steps.count)});
        return;
    }
    if ([name isEqualToString:@"replay"]) {
        NSArray *steps = cmd[@"steps"] ?: GXLoadScript(cmd[@"name"] ?: @"default");
        double speed = cmd[@"speed"] ? [cmd[@"speed"] doubleValue] : GXParams.shared.speed;
        NSInteger loop = cmd[@"loop"] ? [cmd[@"loop"] integerValue] : GXParams.shared.loop;
        GXReplay(steps, speed, loop);
        return;
    }
    if ([name isEqualToString:@"script_save"]) {
        NSArray *steps = cmd[@"steps"] ?: [gSteps copy] ?: @[];
        BOOL ok = GXSaveScript(cmd[@"name"] ?: @"default", steps);
        GXEvent(@"ack", @{@"cmd": name, @"ok": @(ok), @"count": @(steps.count)});
        return;
    }
    if ([name isEqualToString:@"script_list"]) {
        NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:GXScriptDir() error:nil] ?: @[];
        GXEvent(@"scripts", @{@"files": files});
        return;
    }
    if ([name isEqualToString:@"params_get"]) {
        GXEvent(@"params", @{@"params": [GXParams.shared dictionary]});
        return;
    }
    if ([name isEqualToString:@"params_set"]) {
        [GXParams.shared apply:cmd[@"params"] ?: @{}];
        GXUpdateOverlay();
        GXEvent(@"params", @{@"params": [GXParams.shared dictionary]});
        return;
    }
    if ([name isEqualToString:@"ui_show"]) {
        GXParams.shared.showOverlay = YES;
        GXUpdateOverlay();
        GXEvent(@"ack", @{@"cmd": name, @"ok": @YES});
        return;
    }
    if ([name isEqualToString:@"ui_hide"]) {
        GXParams.shared.showOverlay = NO;
        GXUpdateOverlay();
        GXEvent(@"ack", @{@"cmd": name, @"ok": @YES});
        return;
    }

    GXEvent(@"ack", @{@"cmd": name, @"ok": @NO, @"reason": @"unknown command"});
}

#pragma mark - connection

static void GXReadLoop(void) {
    NSMutableData *buffer = [NSMutableData data];
    uint8_t chunk[4096];
    NSData *nlData = [@"\n" dataUsingEncoding:NSUTF8StringEncoding];
    while (gSocket >= 0) {
        ssize_t n = read(gSocket, chunk, sizeof(chunk));
        if (n <= 0) break;
        [buffer appendBytes:chunk length:(NSUInteger)n];
        while (true) {
            NSRange nl = [buffer rangeOfData:nlData options:0 range:NSMakeRange(0, buffer.length)];
            if (nl.location == NSNotFound) break;
            NSData *line = [buffer subdataWithRange:NSMakeRange(0, nl.location)];
            [buffer replaceBytesInRange:NSMakeRange(0, nl.location + 1) withBytes:NULL length:0];
            NSDictionary *cmd = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
            if ([cmd isKindOfClass:[NSDictionary class]]) {
                dispatch_async(dispatch_get_main_queue(), ^{ GXHandle(cmd); });
            }
        }
    }
    close(gSocket);
    gSocket = -1;
}

static BOOL GXConnect(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(kGXPort);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return NO;
    }
    gSocket = fd;
    GXEvent(@"hello", @{@"pid": @(getpid()),
                        @"bundle": NSBundle.mainBundle.bundleIdentifier ?: @"",
                        @"caps": @[@"tap", @"swipe", @"text", @"record", @"replay", @"ui", @"params"]});
    return YES;
}

static void GXStart(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (int i = 0; i < 30; i++) {
            if (GXConnect()) {
                GXUpdateOverlay();
                GXReadLoop();
            }
            [NSThread sleepForTimeInterval:2.0];
        }
    });
}

__attribute__((constructor))
static void GnoixReplayAgentInit(void) {
    @autoreleasepool {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ GXStart(); });
    }
}
