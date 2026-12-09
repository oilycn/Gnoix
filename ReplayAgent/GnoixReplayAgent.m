//
//  GnoixReplayAgent.m
//  Companion tweak for Gnoix's MCP remote control.
//
//  Loaded into a guest app by Gnoix's TweakLoader. It dials the host on 127.0.0.1:8960 and speaks
//  newline-delimited JSON in both directions:
//
//      agent -> host : {"event":"hello","pid":..,"bundle":"..","caps":[...]}
//                      {"event":"record","step":{...}}
//                      {"event":"status", ...}
//      host -> agent : {"id":..,"cmd":"tap","x":..,"y":..}
//                      {"id":..,"cmd":"swipe","x1":..,"y1":..,"x2":..,"y2":..,"ms":300}
//                      {"id":..,"cmd":"text","text":".."}
//                      {"id":..,"cmd":"record_start"} / {"cmd":"record_stop"}
//                      {"id":..,"cmd":"status"}
//
//  Why a dylib at all: the in-process HTTP sidecar can only activate UIControls. Real touches,
//  drags and recording need sendEvent: injection from inside the app, and a dylib that dials out
//  also removes the per-pid port guessing entirely.
//
//  No third-party dependencies, ObjC only.
//

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <string.h>

static const int kGnoixAgentPort = 8960;

static int gSocket = -1;
static BOOL gRecording = NO;
static NSMutableArray *gSteps = nil;
static CFAbsoluteTime gStepT0 = 0;
static IMP gOrigSendEvent = NULL;
static NSInteger gTapCount = 0;

#pragma mark - line protocol

static void GXSend(NSDictionary *payload) {
    if (gSocket < 0 || !payload) return;
    NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!json) return;
    NSMutableData *line = [json mutableCopy];
    uint8_t nl = '\n';
    [line appendBytes:&nl length:1];
    // 单连接串行写：命令都在主队列处理，避免交错
    write(gSocket, line.bytes, line.length);
}

static void GXEvent(NSString *kind, NSDictionary *body) {
    NSMutableDictionary *payload = [body mutableCopy] ?: [NSMutableDictionary dictionary];
    payload[@"event"] = kind;
    payload[@"ts"] = @((long long)(CFAbsoluteTimeGetCurrent() * 1000));
    GXSend(payload);
}

#pragma mark - touch synthesis

// UITouch has no public initializer. Build one through KVC; if a future iOS rejects it we fall back
// to UIControl activation so the tool still reports something useful.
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
    } @catch (NSException *e) {
        return nil;
    }
    return touch;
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
    } @catch (NSException *e) {
        return NO;
    }
}

static BOOL GXTap(CGPoint point) {
    __block BOOL ok = NO;
    dispatch_sync(dispatch_get_main_queue(), ^{
        UIWindow *window = UIApplication.sharedApplication.keyWindow;
        if (!window) {
            for (UIWindow *w in UIApplication.sharedApplication.windows) {
                if (w.isKeyWindow) { window = w; break; }
            }
        }
        if (!window) { return; }
        ok = GXSendTouch(window, point, UITouchPhaseBegan);
        ok = GXSendTouch(window, point, UITouchPhaseEnded) && ok;
        if (!ok) {
            // Fallback: activate whatever control sits under the point.
            UIView *hit = [window hitTest:point withEvent:nil];
            for (UIView *v = hit; v; v = v.superview) {
                if ([v isKindOfClass:[UIControl class]]) {
                    [(UIControl *)v sendActionsForControlEvents:UIControlEventTouchUpInside];
                    ok = YES;
                    break;
                }
            }
        }
        if (ok) gTapCount++;
    });
    return ok;
}

static void GXSwipe(CGPoint from, CGPoint to, NSTimeInterval duration) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = UIApplication.sharedApplication.keyWindow;
        if (!window) return;
        NSInteger steps = 12;
        GXSendTouch(window, from, UITouchPhaseBegan);
        for (NSInteger i = 1; i <= steps; i++) {
            CGFloat t = (CGFloat)i / (CGFloat)steps;
            CGPoint p = CGPointMake(from.x + (to.x - from.x) * t, from.y + (to.y - from.y) * t);
            GXSendTouch(window, p, UITouchPhaseMoved);
        }
        GXSendTouch(window, to, UITouchPhaseEnded);
        (void)duration;
    });
}

static void GXText(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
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
    });
}

#pragma mark - recording

static void GXRecordStep(UIView *hit, CGPoint p, NSString *phase) {
    if (!gRecording || !gSteps) return;
    NSString *label = nil;
    for (UIView *v = hit; v && !label; v = v.superview) {
        if ([v isKindOfClass:[UILabel class]]) label = ((UILabel *)v).text;
        else if ([v isKindOfClass:[UIButton class]]) label = [(UIButton *)v titleForState:UIControlStateNormal];
        else if (v.accessibilityLabel.length) label = v.accessibilityLabel;
        else if (v.accessibilityIdentifier.length) label = v.accessibilityIdentifier;
    }
    NSDictionary *step = @{
        @"t": @((CFAbsoluteTimeGetCurrent() - gStepT0) * 1000.0),
        @"op": phase,
        @"x": @(round(p.x)), @"y": @(round(p.y)),
        @"label": label ?: @"",
        @"cls": NSStringFromClass(hit.class) ?: @""
    };
    [gSteps addObject:step];
    GXEvent(@"record", @{@"step": step});
}

static void GXSendEvent(id self, SEL _cmd, UIEvent *event) {
    if (gRecording) {
        for (UITouch *touch in event.allTouches) {
            CGPoint p = [touch locationInView:touch.window];
            UIView *hit = [touch.window hitTest:p withEvent:event];
            if (touch.phase == UITouchPhaseEnded) GXRecordStep(hit, p, @"ended");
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
    if (on) {
        gSteps = [NSMutableArray array];
        gStepT0 = CFAbsoluteTimeGetCurrent();
    }
    gRecording = on;
}

#pragma mark - command handling

static void GXHandle(NSDictionary *cmd) {
    NSString *name = cmd[@"cmd"];
    if (![name isKindOfClass:[NSString class]]) return;
    if ([name isEqualToString:@"status"]) {
        GXEvent(@"status", @{
            @"pid": @(getpid()),
            @"bundle": NSBundle.mainBundle.bundleIdentifier ?: @"",
            @"recording": @(gRecording),
            @"steps": @(gSteps.count),
            @"taps": @(gTapCount),
            @"uptime": @(CFAbsoluteTimeGetCurrent())
        });
        return;
    }
    if ([name isEqualToString:@"record_start"]) { GXRecord(YES); GXEvent(@"status", @{@"recording": @YES}); return; }
    if ([name isEqualToString:@"record_stop"]) {
        NSArray *steps = [gSteps copy] ?: @[];
        GXRecord(NO);
        GXEvent(@"record_stop", @{@"steps": steps, @"count": @(steps.count)});
        return;
    }
    if ([name isEqualToString:@"tap"]) {
        CGPoint p = CGPointMake([cmd[@"x"] doubleValue], [cmd[@"y"] doubleValue]);
        BOOL ok = GXTap(p);
        GXEvent(@"ack", @{@"cmd": name, @"ok": @(ok), @"x": @(p.x), @"y": @(p.y)});
        return;
    }
    if ([name isEqualToString:@"swipe"]) {
        CGPoint a = CGPointMake([cmd[@"x1"] doubleValue], [cmd[@"y1"] doubleValue]);
        CGPoint b = CGPointMake([cmd[@"x2"] doubleValue], [cmd[@"y2"] doubleValue]);
        double ms = cmd[@"ms"] ? [cmd[@"ms"] doubleValue] : 300;
        GXSwipe(a, b, ms / 1000.0);
        GXEvent(@"ack", @{@"cmd": name, @"ok": @YES});
        return;
    }
    if ([name isEqualToString:@"text"]) {
        GXText(cmd[@"text"] ?: @"");
        return;
    }
    GXEvent(@"ack", @{@"cmd": name, @"ok": @NO, @"reason": @"unknown command"});
}

#pragma mark - connection

static void GXReadLoop(void) {
    NSMutableData *buffer = [NSMutableData data];
    uint8_t chunk[4096];
    while (gSocket >= 0) {
        ssize_t n = read(gSocket, chunk, sizeof(chunk));
        if (n <= 0) break;
        [buffer appendBytes:chunk length:(NSUInteger)n];
        while (true) {
            NSRange nl = [buffer rangeOfData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]
                                      options:0 range:NSMakeRange(0, buffer.length)];
            if (nl.location == NSNotFound) break;
            NSData *line = [buffer subdataWithRange:NSMakeRange(0, nl.location)];
            [buffer replaceBytesInRange:NSMakeRange(0, nl.location + 1) withBytes:NULL length:0];
            NSDictionary *cmd = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
            if (![cmd isKindOfClass:[NSDictionary class]]) continue;
            dispatch_async(dispatch_get_main_queue(), ^{ GXHandle(cmd); });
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
    addr.sin_port = htons(kGnoixAgentPort);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) { close(fd); return NO; }
    gSocket = fd;
    GXEvent(@"hello", @{
        @"pid": @(getpid()),
        @"bundle": NSBundle.mainBundle.bundleIdentifier ?: @"",
        @"caps": @[@"tap", @"swipe", @"text", @"record", @"replay"]
    });
    return YES;
}

// Retry a few times: the host may still be starting up when a tweak loads very early.
static void GXStart(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (int i = 0; i < 30; i++) {
            if (GXConnect()) { GXReadLoop(); }
            [NSThread sleepForTimeInterval:2.0];
        }
    });
}

__attribute__((constructor))
static void GnoixReplayAgentInit(void) {
    @autoreleasepool {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ GXStart(); });
    }
}
