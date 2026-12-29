//
//  LCMultitaskSceneViewController.m
//  Gnoix
//

#import "LCMultitaskSceneViewController.h"
#import "../../Container/LCMachOHelper.h"
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <Security/Security.h>
#import <mach/mach.h>

static NSString *gnoix_multitask_readJITLessCertPasswordFromKeychain(void) {
    NSString *service = [NSBundle mainBundle].bundleIdentifier ?: @"cn.oily.Gnoix";
    NSString *account = @"gnoix_jitless_cert_password";
    NSMutableArray<id> *groups = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    void (^addGroup)(NSString *) = ^(NSString *g) {
        if (g.length > 0 && ![g containsString:@"*"] && ![g isEqualToString:@"com.apple.token"] && ![seen containsObject:g]) {
            [seen addObject:g];
            [groups addObject:g];
        }
    };
    NSURL *provURL = [[NSBundle mainBundle] URLForResource:@"embedded" withExtension:@"mobileprovision"]
        ?: [[NSBundle mainBundle].bundleURL URLByAppendingPathComponent:@"embedded.mobileprovision"];
    NSData *provData = provURL ? [NSData dataWithContentsOfURL:provURL] : nil;
    if (provData.length > 0) {
        NSData *xmlStart = [@"<?xml" dataUsingEncoding:NSUTF8StringEncoding];
        NSData *xmlEnd = [@"</plist>" dataUsingEncoding:NSUTF8StringEncoding];
        NSRange startR = [provData rangeOfData:xmlStart options:0 range:NSMakeRange(0, provData.length)];
        NSRange endR = (startR.location != NSNotFound)
            ? [provData rangeOfData:xmlEnd options:NSDataSearchBackwards range:NSMakeRange(startR.location, provData.length - startR.location)]
            : NSMakeRange(NSNotFound, 0);
        if (startR.location != NSNotFound && endR.location != NSNotFound) {
            NSData *plistData = [provData subdataWithRange:NSMakeRange(startR.location, NSMaxRange(endR) - startR.location)];
            NSDictionary *plist = [NSPropertyListSerialization propertyListWithData:plistData options:0 format:NULL error:NULL];
            NSString *teamID = [(NSArray *)plist[@"TeamIdentifier"] firstObject];
            if ([teamID isKindOfClass:[NSString class]] && teamID.length > 0) {
                addGroup([NSString stringWithFormat:@"%@.cn.oily.gnoix.private", teamID]);
            }
            NSDictionary *ent = [plist[@"Entitlements"] isKindOfClass:[NSDictionary class]] ? plist[@"Entitlements"] : nil;
            NSString *appID = ent[@"application-identifier"];
            if ([appID isKindOfClass:[NSString class]]) addGroup(appID);
            NSArray *kcGroups = ent[@"keychain-access-groups"];
            if ([kcGroups isKindOfClass:[NSArray class]]) {
                for (id g in kcGroups) {
                    if ([g isKindOfClass:[NSString class]]) addGroup(g);
                }
            }
        }
    }
    [groups addObject:[NSNull null]];

    for (id group in groups) {
        NSMutableDictionary *query = [@{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: service,
            (__bridge id)kSecAttrAccount: account,
            (__bridge id)kSecReturnData: @YES,
            (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne
        } mutableCopy];
        if ([group isKindOfClass:[NSString class]]) {
            query[(__bridge id)kSecAttrAccessGroup] = group;
        }
        CFTypeRef result = NULL;
        OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
        if (status == errSecSuccess && result) {
            NSData *data = (__bridge_transfer NSData *)result;
            NSString *str = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            if (str.length > 0) {
                return str;
            }
        }
    }
    return nil;
}
#import <notify.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <signal.h>

// MARK: - 私有 UIKit / FrontBoard / RunningBoard 运行时协议声明

@class _UISceneHostingControllerAdvancedConfiguration, _UISceneHostingController, _UISceneHostingView, _UISceneEventDeferringHostComponent;

@interface _UISceneHostingControllerAdvancedConfiguration : NSObject
@property (nonatomic, strong) id sceneSpecification;
@property (nonatomic, strong) NSOrderedSet *additionalExtensions;
- (instancetype)initWithProcessIdentity:(id)identity;
@end

@interface _UISceneHostingView : UIView
- (id)_scenePresenter;
@end

@interface _UISceneHostingController : NSObject
- (instancetype)initWithAdvancedConfiguration:(_UISceneHostingControllerAdvancedConfiguration *)config;
- (id)_eventDeferringComponent;
- (_UISceneHostingView *)sceneView;
- (UIViewController *)sceneViewController;
- (void)invalidate;
@end

@interface _UISceneEventDeferringHostComponent : NSObject
@property (nonatomic, assign) NSInteger grantBehavior;
@property (nonatomic, assign) NSInteger selectionRequestBehavior;
- (void)setFirstResponderTrackingSelectionPath:(UIViewController *)path;
@end

@interface GnoixPrivateNSExtension : NSObject
+ (nullable instancetype)extensionWithIdentifier:(NSString *)identifier error:(NSError **)error;
@property (nonatomic, copy, nullable) NSArray<NSString *> *preferredLanguages;
@property (nonatomic, copy, nullable) void (^requestCancellationBlock)(NSUUID *uuid, NSError * _Nullable error);
@property (nonatomic, copy, nullable) void (^requestInterruptionBlock)(NSUUID *uuid);
- (void)beginExtensionRequestWithInputItems:(nullable NSArray *)inputItems
                                 completion:(void (^)(NSUUID * _Nullable requestIdentifier))completion;
- (int)pidForRequestIdentifier:(NSUUID *)requestIdentifier;
- (void)_kill:(int)signal;
@end

@interface UIViewController (GnoixPrivate)
- (void)viewDidMoveToWindow:(nullable UIWindow *)window shouldAppearOrDisappear:(BOOL)appear;
@end

@interface GnoixPrivateRBSProcessPredicate : NSObject
+ (instancetype)predicateMatchingIdentifier:(NSNumber *)identifier;
@end

@interface GnoixPrivateRBSProcessHandle : NSObject
+ (nullable instancetype)handleForPredicate:(id)predicate error:(NSError **)error;
@property (nonatomic, readonly) audit_token_t auditToken;
@property (nonatomic, readonly) id identity;
@end

@interface GnoixMultitaskJITBridge : NSObject
+ (void)enableJITForPID:(pid_t)pid completion:(void (^)(BOOL success, NSString * _Nullable errorMessage))completion;
+ (void)stopTXMDebuggerForPID:(pid_t)pid;
@end

@interface GnoixPrivateFBProcessManager : NSObject
+ (instancetype)sharedInstance;
- (void)registerProcessForAuditToken:(audit_token_t)auditToken;
@end

@interface GnoixPrivateFBSSceneIdentity : NSObject
+ (instancetype)identityForIdentifier:(NSString *)identifier;
@end

@interface GnoixPrivateFBSSceneClientIdentity : NSObject
+ (instancetype)identityForProcessIdentity:(id)processIdentity;
@end

@interface GnoixPrivateUIApplicationSceneSpecification : NSObject
+ (instancetype)specification;
@end

@interface GnoixPrivateFBSMutableSceneDefinition : NSObject
+ (instancetype)definition;
@property (nonatomic, strong) id identity;
@property (nonatomic, strong) id clientIdentity;
@property (nonatomic, strong) id specification;
@end

@interface GnoixPrivateBSCornerRadiusConfiguration : NSObject
- (instancetype)initWithTopLeft:(CGFloat)tl
                     bottomLeft:(CGFloat)bl
                    bottomRight:(CGFloat)br
                       topRight:(CGFloat)tr;
@end

@interface GnoixPrivateFBSMutableSceneParameters : NSObject
+ (instancetype)parametersForSpecification:(id)specification;
@property (nonatomic, strong) id settings;
@property (nonatomic, strong) id clientSettings;
- (void)updateSettingsWithBlock:(void (^)(id settings))block;
- (void)updateClientSettingsWithBlock:(void (^)(id clientSettings))block;
@end

@interface GnoixPrivateSceneSettings : NSObject
@property (nonatomic, assign) BOOL canShowAlerts;
@property (nonatomic, strong, nullable) id cornerRadiusConfiguration;
@property (nonatomic, strong, nullable) id displayConfiguration;
@property (nonatomic, assign, getter=isForeground) BOOL foreground;
@property (nonatomic, assign) NSUInteger deactivationReasons;
@property (nonatomic, assign) UIDeviceOrientation deviceOrientation;
@property (nonatomic, assign) UIInterfaceOrientation interfaceOrientation;
@property (nonatomic, assign) CGRect frame;
@property (nonatomic, assign) CGFloat level;
@property (nonatomic, copy, nullable) NSString *persistenceIdentifier;
@property (nonatomic, assign) BOOL statusBarDisabled;
@property (nonatomic, assign) UIEdgeInsets peripheryInsets;
@property (nonatomic, assign) UIEdgeInsets safeAreaInsetsPortrait;
@property (nonatomic, assign) UIEdgeInsets safeAreaEdgeInsets;
@property (nonatomic, assign) NSUInteger interruptionPolicy;
- (id)mutableCopy;
@end

@interface GnoixPrivateSceneClientSettings : NSObject
@property (nonatomic, assign) UIInterfaceOrientation interfaceOrientation;
@property (nonatomic, assign) UIInterfaceOrientationMask supportedInterfaceOrientations;
@property (nonatomic, assign) NSInteger statusBarStyle;
@property (nonatomic, assign) BOOL statusBarHidden;
@property (nonatomic, assign) BOOL idleTimerDisabled;
@property (nonatomic, assign) CGFloat brightnessLevel;
@property (nonatomic, assign) BOOL homeIndicatorAutoHidden;
@property (nonatomic, assign) UIRectEdge screenEdgesDeferringSystemGestures;
@end

@interface GnoixPrivateUIScenePresentationContext : NSObject
@property (nonatomic, assign) NSUInteger appearanceStyle;
@end

@interface GnoixPrivateUIScenePresenter : NSObject
@property (nonatomic, copy, readonly) NSString *identifier;
@property (nonatomic, readonly) UIView *presentationView;
@property (nonatomic, readonly) id scene;
- (void)modifyPresentationContext:(void (^)(GnoixPrivateUIScenePresentationContext *ctx))block;
- (void)activate;
- (void)deactivate;
- (void)invalidate;
@end

@interface GnoixPrivateFBScene : NSObject
@property (nonatomic, readonly) id uiPresentationManager;
@property (nonatomic, readonly) id settings;
@property (nonatomic, readonly, nullable) id clientSettings;
@property (nonatomic, weak, nullable) id delegate;
- (id)createPresenterWithIdentifier:(NSString *)identifier;
- (void)configureParameters:(void (^)(GnoixPrivateFBSMutableSceneParameters *parameters))parametersBlock;
- (void)updateSettingsWithBlock:(void (^)(GnoixPrivateSceneSettings *settings))block;
- (void)updateSettings:(id)settings
 withTransitionContext:(nullable id)transitionContext
            completion:(nullable void (^)(BOOL completed))completion;
- (void)addObserver:(id)observer;
- (void)removeObserver:(id)observer;
@end

@interface GnoixPrivateFBSceneManager : NSObject
+ (instancetype)sharedInstance;
- (nullable GnoixPrivateFBScene *)createSceneWithDefinition:(id)definition initialParameters:(id)parameters;
- (void)destroyScene:(NSString *)sceneIdentifier withTransitionContext:(nullable id)context;
@end

@interface GnoixPrivateFBSSceneSettingsDiff : NSObject
- (id)settingsByApplyingToMutableCopyOfSettings:(id)settings;
@end

@interface GnoixPrivateTransitionContext : NSObject
@property (nonatomic, copy, nullable) NSDictionary *payload;
@property (nonatomic, copy, nullable) NSSet *actions;
@end

@interface GnoixPrivateOpenURLAction : NSObject
- (instancetype)initWithURL:(NSURL *)url;
@end

@interface UIScreen (GnoixPrivate)
@property (nonatomic, readonly, nullable) id displayConfiguration;
@end

@interface UIWindowScene (GnoixPrivate)
- (void)_registerSettingsDiffActionArray:(NSArray *)actions forKey:(NSString *)key;
- (void)_unregisterSettingsDiffActionArrayForKey:(NSString *)key;
@end

@interface UIApplication (GnoixPrivate)
@property (nonatomic, readonly) UIInterfaceOrientation statusBarOrientation;
@end

// MARK: - LCMultitaskSceneViewController

@interface LCMultitaskSceneViewController ()

- (void)handleGuestDarwinSystemControlNotification;
- (void)handleGuestOrientationRequestFileIfNeeded;
- (UIInterfaceOrientation)currentHostInterfaceOrientation;
- (CGRect)logicalSceneFrameForOrientation:(UIInterfaceOrientation)orientation;

@property (nonatomic, copy, readwrite) NSString *bundleId;
@property (nonatomic, copy, readwrite) NSString *dataUUID;
@property (nonatomic, copy) NSString *lcHomePath;
@property (nonatomic, copy) NSString *hostUrlScheme;
@property (nonatomic, copy, readwrite, nullable) NSString *sceneID;
@property (nonatomic, assign, readwrite) int pid;
@property (nonatomic, assign, readwrite) BOOL isAppRunning;

@property (nonatomic, strong, readwrite) UIView *contentView;
@property (nonatomic, strong, nullable) _UISceneHostingController *hostingController;
@property (nonatomic, strong, nullable) GnoixPrivateNSExtension *extension;
@property (nonatomic, strong, nullable) NSUUID *requestIdentifier;
@property (nonatomic, strong, nullable) GnoixPrivateUIScenePresenter *presenter;
@property (nonatomic, strong, nullable) GnoixPrivateSceneSettings *sceneSettings;
@property (nonatomic, weak, nullable) UIWindowScene *registeredWindowScene;
@property (nonatomic, weak, nullable) GnoixPrivateFBScene *observedScene;
@property (nonatomic, assign) BOOL isAppTerminationCleanUpCalled;
@property (nonatomic, assign) BOOL isSceneReady;
/// 键盘焦点请求幂等标记：同一场景只下发一次，避免手势过程中反复重建客态 UI
@property (nonatomic, assign) BOOL didRequestKeyboardFocus;
@property (nonatomic, assign) NSUInteger resizeDebounceToken;
/// 缩放静止后才重建客态布局的防抖令牌（拖动过程中只做视觉缩放）
@property (nonatomic, assign) NSUInteger scaleReflowToken;
/// contentView 布局应用中的重入保护（打断 iOS 27 的 SceneRegionRegistration 布局反馈环）
@property (nonatomic, assign) BOOL isApplyingContentLayout;
/// 上一次真正应用过的「宿主尺寸 + 缩放比」，用于避免在 viewDidLayoutSubviews 里空转
@property (nonatomic, assign) CGSize lastContentLayoutSize;
@property (nonatomic, assign) CGFloat lastContentLayoutScale;
@property (nonatomic, assign) CGRect lastAppliedLogicalBounds;
@property (nonatomic, assign) CGSize lastAppliedHostViewSize;
@property (nonatomic, assign) CGFloat lastAppliedScaleRatio;
@property (nonatomic, assign) UIInterfaceOrientation lastAppliedOrientation;
@property (nonatomic, assign) BOOL lastAppliedStatusBarDisabled;
@property (nonatomic, assign) BOOL hasSyncedHostingSettingsOnce;
@property (nonatomic, assign) BOOL lastSyncedHostingForeground;
@property (nonatomic, assign) BOOL lastSyncedHostingStatusBarDisabled;
@property (nonatomic, assign) BOOL lastSyncedHostingPeerLocked;
@property (nonatomic, assign) UIInterfaceOrientation lastSyncedHostingLockedOrientation;
@property (nonatomic, strong, nullable) id lastAppliedDisplayConfiguration;
@property (nonatomic, assign) NSTimeInterval launchStartTime;
@property (nonatomic, assign, readwrite) BOOL isLandscapeOnlyApp;
@property (nonatomic, assign) NSTimeInterval lastHandledOpenURLTimestamp;
@property (nonatomic, assign) NSTimeInterval lastHandledGuestOrientationTimestamp;
@property (nonatomic, copy, nullable) NSString *pendingOpenURLString;
@property (nonatomic, assign, readwrite) UIInterfaceOrientation guestPreferredOrientation;
@property (nonatomic, assign, readwrite) BOOL isPeerOrientationLocked;
@property (nonatomic, assign, readwrite) BOOL isManualLandscapeForced;
@property (nonatomic, assign, readwrite) UIInterfaceOrientationMask guestSupportedInterfaceOrientations;
@property (nonatomic, copy, readwrite, nullable) NSString *lastExitReason;
/// RunningBoard 进程状态监控器（RBSProcessMonitor），实时捕获子进程存活与 Jetsam/崩溃退出原因
@property (nonatomic, strong, nullable) id processMonitor;
/// 解除 peer lock 后的短暂宽限期：忽略客态因宿主刚转屏而回传的迟到横屏请求
@property (nonatomic, assign) NSTimeInterval ignoreInducedLandscapeUntil;
/// 最近一次收到客态 Darwin 显式转屏通知的时间戳（防止旋转过渡初期 UIKit 残余竖屏 clientSettings 把横屏打回竖屏）
@property (nonatomic, assign, readwrite) BOOL guestIdleTimerDisabled;
@property (nonatomic, assign) BOOL guestReportedIdleTimerDisabled;
@property (nonatomic, assign) CGFloat lastAppliedClientBrightness;
@property (nonatomic, assign, readwrite) UIStatusBarStyle guestStatusBarStyle;
@property (nonatomic, assign, readwrite) BOOL guestHomeIndicatorAutoHidden;
@property (nonatomic, assign, readwrite) UIRectEdge guestScreenEdgesDeferringSystemGestures;

@end

// MARK: - UIKit / FrontBoard 宿主运行时补丁 (SafeArea 缩放校正 & 状态栏回顶转发)

static BOOL gLCHasRemoteSheetProviderSelector = NO;
static IMP gLCMOrigFBScenePerformUpdateWithoutActivation = NULL;
static IMP gLCMOrigUIStatusBarManagerHandleTapAction = NULL;
__weak static LCMultitaskSceneViewController *gLCMActiveStatusBarTargetVC = nil;
__weak static LCMultitaskSceneViewController *gLCMCurrentlyInitializingSceneVC = nil;
static NSHashTable<LCMultitaskSceneViewController *> *gLCMAllActiveScenes = nil;
static NSMutableSet<NSValue *> *gLCMLiveObserverPointers = nil;
static NSLock *gLCMObserverLock = nil;

static inline UIEdgeInsets LCMUIEdgeInsetsRotateToOrientation(UIEdgeInsets insets, UIInterfaceOrientation orientation) {
    switch (orientation) {
        case UIInterfaceOrientationLandscapeLeft:
            return UIEdgeInsetsMake(insets.left, 0, insets.right, insets.bottom);
        case UIInterfaceOrientationLandscapeRight:
            return UIEdgeInsetsMake(insets.left, insets.bottom, insets.right, 0);
        default:
            return insets;
    }
}

static UIEdgeInsets lcm_resolveHostWindowSafeAreaInsets(UIWindow * _Nullable preferredWindow, UIInterfaceOrientation orientation) {
    UIEdgeInsets rawInsets = preferredWindow ? preferredWindow.safeAreaInsets : UIEdgeInsetsZero;
    if (rawInsets.top < 1.0 && !UIInterfaceOrientationIsLandscape(orientation)) {
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)s;
            for (UIWindow *w in ws.windows) {
                if (w.safeAreaInsets.top > rawInsets.top) {
                    rawInsets = w.safeAreaInsets;
                }
            }
        }
    }
    return rawInsets;
}

static void lcm_hook_FBScene_performUpdateWithoutActivation(id selfObj, SEL _cmd, void (^updateBlock)(id settings, id context)) {
    if (gLCHasRemoteSheetProviderSelector) {
        SEL viewServiceSel = NSSelectorFromString(@"ui_viewServiceComponent");
        if ([selfObj respondsToSelector:viewServiceSel]) {
            id viewServiceComp = ((id (*)(id, SEL))objc_msgSend)(selfObj, viewServiceSel);
            if (viewServiceComp) {
                ((void (*)(id, SEL, id))gLCMOrigFBScenePerformUpdateWithoutActivation)(selfObj, _cmd, updateBlock);
                return;
            }
        }
    }

    Class hostingCtrlCls = NSClassFromString(@"_UISceneHostingController");
    SEL delegateSel = NSSelectorFromString(@"delegate");
    id controller = [selfObj respondsToSelector:delegateSel]
        ? ((id (*)(id, SEL))objc_msgSend)(selfObj, delegateSel)
        : nil;

    LCMultitaskSceneViewController *ownerVC = nil;
    if (gLCMObserverLock && gLCMAllActiveScenes) {
        [gLCMObserverLock lock];
        NSArray<LCMultitaskSceneViewController *> *allScenes = gLCMAllActiveScenes.allObjects;
        [gLCMObserverLock unlock];
        for (LCMultitaskSceneViewController *vc in allScenes) {
            if (vc.presenter.scene == selfObj || vc.observedScene == selfObj || (controller && vc.hostingController == controller)) {
                ownerVC = vc;
                break;
            }
        }
    }
    if (!ownerVC && gLCMCurrentlyInitializingSceneVC) {
        ownerVC = gLCMCurrentlyInitializingSceneVC;
    }

    UIView *hostingView = nil;
    if (hostingCtrlCls && [controller isKindOfClass:hostingCtrlCls]) {
        if ([controller respondsToSelector:@selector(sceneView)]) {
            hostingView = ((UIView * (*)(id, SEL))objc_msgSend)(controller, @selector(sceneView));
        }
        if (!hostingView && [controller respondsToSelector:@selector(sceneViewController)]) {
            UIViewController *svc = ((UIViewController * (*)(id, SEL))objc_msgSend)(controller, @selector(sceneViewController));
            hostingView = svc.view;
        }
    }
    if (!hostingView && ownerVC) {
        hostingView = ownerVC.contentView ?: ownerVC.view;
    }
    if (!hostingView && !ownerVC) {
        ((void (*)(id, SEL, id))gLCMOrigFBScenePerformUpdateWithoutActivation)(selfObj, _cmd, updateBlock);
        return;
    }

    __weak UIView *weakHostingView = hostingView;
    __weak LCMultitaskSceneViewController *weakOwnerVC = ownerVC;
    void (^wrappedBlock)(id, id) = [^(id rawSettings, id context) {
        if (updateBlock) {
            updateBlock(rawSettings, context);
        }
        UIView *strongView = weakHostingView;
        LCMultitaskSceneViewController *strongOwner = weakOwnerVC;
        GnoixPrivateSceneSettings *settings = (GnoixPrivateSceneSettings *)rawSettings;
        if (!settings || (!strongView && !strongOwner)) {
            return;
        }
        UIInterfaceOrientation orient = [settings respondsToSelector:@selector(interfaceOrientation)]
            ? settings.interfaceOrientation
            : UIInterfaceOrientationUnknown;
        if (orient == UIInterfaceOrientationUnknown) {
            orient = strongOwner ? [strongOwner currentHostInterfaceOrientation] : UIInterfaceOrientationPortrait;
            if (orient == UIInterfaceOrientationUnknown) {
                orient = UIInterfaceOrientationPortrait;
            }
        }
        // 对齐官方 LC MultitaskSupport/UIKitHooks.m：
        // 在 _performUpdateWithoutActivation: 中只同步缩放校正后的 SafeArea，
        // 严禁在此处强行改写 settings.interfaceOrientation 或 settings.frame（由 UIKit/_UISceneHostingController 原生驱动）。
        CGFloat scaleX = 1.0;
        CGFloat scaleY = 1.0;
        if (strongOwner) {
            CGFloat ratio = MIN(MAX(strongOwner.scaleRatio, 0.5), 2.0);
            scaleX = ratio;
            scaleY = ratio;
        } else if (strongView) {
            CGAffineTransform transform = strongView.transform;
            scaleX = (fabs(transform.a) > 0.01) ? transform.a : 1.0;
            scaleY = (fabs(transform.d) > 0.01) ? transform.d : 1.0;
        }

        UIEdgeInsets orig = (strongView && strongView.superview) ? strongView.superview.safeAreaInsets : UIEdgeInsetsZero;
        if (strongOwner && strongOwner.isNativeWindow) {
            UIWindow *hostWin = strongView.window ?: strongOwner.view.window;
            orig = lcm_resolveHostWindowSafeAreaInsets(hostWin, orient);
        } else if (strongView && strongView.window) {
            UIEdgeInsets winInsets = lcm_resolveHostWindowSafeAreaInsets(strongView.window, orient);
            CGRect frameInWin = [strongView convertRect:strongView.bounds toView:strongView.window];
            if (CGRectGetMinY(frameInWin) <= 2.0 && orig.top < winInsets.top) {
                orig.top = winInsets.top;
            }
            if (CGRectGetMaxY(frameInWin) >= CGRectGetHeight(strongView.window.bounds) - 2.0 && orig.bottom < winInsets.bottom) {
                orig.bottom = winInsets.bottom;
            }
            if (CGRectGetMinX(frameInWin) <= 2.0 && orig.left < winInsets.left) {
                orig.left = winInsets.left;
            }
            if (CGRectGetMaxX(frameInWin) >= CGRectGetWidth(strongView.window.bounds) - 2.0 && orig.right < winInsets.right) {
                orig.right = winInsets.right;
            }
        }
        if (gLCHasRemoteSheetProviderSelector && UIInterfaceOrientationIsLandscape(orient)) {
            orig.top = 0;
        }
        UIEdgeInsets insets = UIEdgeInsetsMake(orig.top / scaleY, orig.left / scaleX, orig.bottom / scaleY, orig.right / scaleX);
        // 1:1 对齐官方 LiveContainer MultitaskSupport/UIKitHooks.m：
        // iOS 18+/27 的 _UISceneHostingController 场景绝对不能写入 peripheryInsets（会叠加多余底栏/顶栏偏移），
        // 仅写入 safeAreaEdgeInsets (iOS 19+/27) 与 safeAreaInsetsPortrait。
        if (@available(iOS 19.0, *)) {
            if ([settings respondsToSelector:@selector(setSafeAreaEdgeInsets:)]) {
                settings.safeAreaEdgeInsets = insets;
            }
            if ([settings respondsToSelector:@selector(setSafeAreaInsetsPortrait:)]) {
                settings.safeAreaInsetsPortrait = LCMUIEdgeInsetsRotateToOrientation(insets, orient);
            }
        } else {
            if ([settings respondsToSelector:@selector(setSafeAreaInsetsPortrait:)]) {
                settings.safeAreaInsetsPortrait = insets;
            }
        }
        static NSMutableSet<NSString *> *sLoggedSafeAreaScenes = nil;
        if (strongOwner.sceneID.length > 0) {
            if (!sLoggedSafeAreaScenes) sLoggedSafeAreaScenes = [NSMutableSet set];
            if (![sLoggedSafeAreaScenes containsObject:strongOwner.sceneID]) {
                [sLoggedSafeAreaScenes addObject:strongOwner.sceneID];
                NSLog(@"[Multitask] 📐 FBScene SafeArea 同步: app=%@ isNative=%d orient=%ld scale=%.2f orig=(%.1f,%.1f,%.1f,%.1f) insets=(%.1f,%.1f,%.1f,%.1f)",
                      strongOwner.bundleId, strongOwner.isNativeWindow, (long)orient, scaleY,
                      orig.top, orig.left, orig.bottom, orig.right,
                      insets.top, insets.left, insets.bottom, insets.right);
            }
        }
        SEL setVerticalBarEdgeSel = NSSelectorFromString(@"setVerticalBarEdge:");
        if ([settings respondsToSelector:setVerticalBarEdgeSel] && strongView) {
            NSInteger barEdge = 0;
            if (strongView.traitCollection && [strongView.traitCollection respondsToSelector:NSSelectorFromString(@"verticalBarEdge")]) {
                barEdge = [[strongView.traitCollection valueForKey:@"verticalBarEdge"] integerValue];
            } else if (strongView.window && [strongView.window respondsToSelector:NSSelectorFromString(@"verticalBarEdge")]) {
                barEdge = [[strongView.window valueForKey:@"verticalBarEdge"] integerValue];
            }
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(settings, setVerticalBarEdgeSel, barEdge);
        }
    } copy];

    ((void (*)(id, SEL, id))gLCMOrigFBScenePerformUpdateWithoutActivation)(selfObj, _cmd, wrappedBlock);
}

static void lcm_hook_UIStatusBarManager_handleTapAction(id selfObj, SEL _cmd, id action) {
    LCMultitaskSceneViewController *target = [LCMultitaskSceneViewController activeStatusBarTargetVC];
    if (target &&
        target.isAppRunning &&
        !target.isSuspendedToBackground &&
        !target.shouldIgnoreSceneUpdates &&
        target.view.window != nil &&
        !target.view.hidden) {
        [target handleStatusBarTapAction:action];
        return;
    }
    if (gLCMOrigUIStatusBarManagerHandleTapAction) {
        ((void (*)(id, SEL, id))gLCMOrigUIStatusBarManagerHandleTapAction)(selfObj, _cmd, action);
    }
}

static void LCMUIKitFixesInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (@available(iOS 17.0, *)) {
            Class fbSceneCls = NSClassFromString(@"FBScene");
            if (fbSceneCls) {
                gLCHasRemoteSheetProviderSelector = [fbSceneCls instancesRespondToSelector:NSSelectorFromString(@"ui_viewServiceComponent")];
                SEL perfSel = NSSelectorFromString(@"_performUpdateWithoutActivation:");
                Method m = class_getInstanceMethod(fbSceneCls, perfSel);
                if (m) {
                    gLCMOrigFBScenePerformUpdateWithoutActivation = method_getImplementation(m);
                    method_setImplementation(m, (IMP)lcm_hook_FBScene_performUpdateWithoutActivation);
                }
            }
        }
        if (@available(iOS 16.0, *)) {
            Class sbMgrCls = NSClassFromString(@"UIStatusBarManager");
            if (sbMgrCls) {
                SEL tapSel = NSSelectorFromString(@"handleTapAction:");
                Method tapMethod = class_getInstanceMethod(sbMgrCls, tapSel);
                if (tapMethod) {
                    gLCMOrigUIStatusBarManagerHandleTapAction = method_getImplementation(tapMethod);
                    method_setImplementation(tapMethod, (IMP)lcm_hook_UIStatusBarManager_handleTapAction);
                }
            }
        }
    });
}

static void LCMRegistryInitIfNeeded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gLCMAllActiveScenes = [NSHashTable weakObjectsHashTable];
        gLCMLiveObserverPointers = [NSMutableSet set];
        gLCMObserverLock = [[NSLock alloc] init];
    });
}

static void lcm_registerSceneInstance(LCMultitaskSceneViewController *vc) {
    if (!vc) return;
    LCMRegistryInitIfNeeded();
    [gLCMObserverLock lock];
    [gLCMAllActiveScenes addObject:vc];
    [gLCMLiveObserverPointers addObject:[NSValue valueWithPointer:(__bridge const void *)vc]];
    [gLCMObserverLock unlock];
}

static void lcm_unregisterObserverPointer(void *ptr) {
    if (!ptr || !gLCMObserverLock) return;
    [gLCMObserverLock lock];
    [gLCMLiveObserverPointers removeObject:[NSValue valueWithPointer:ptr]];
    [gLCMObserverLock unlock];
}

static LCMultitaskSceneViewController * _Nullable lcm_retainIfObserverAlive(void *ptr) {
    if (!ptr || !gLCMObserverLock) return nil;
    LCMultitaskSceneViewController *retained = nil;
    [gLCMObserverLock lock];
    if ([gLCMLiveObserverPointers containsObject:[NSValue valueWithPointer:ptr]]) {
        retained = (__bridge LCMultitaskSceneViewController *)ptr;
    }
    [gLCMObserverLock unlock];
    return retained;
}

static UIWindow * _Nullable lcm_findActiveHostWindow(void) {
    UIApplication *app = UIApplication.sharedApplication;
    if (!app) return nil;
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        if (ws.activationState != UISceneActivationStateForegroundActive &&
            ws.activationState != UISceneActivationStateForegroundInactive) {
            continue;
        }
        for (UIWindow *win in ws.windows) {
            if (!win.hidden && win.alpha > 0.01 && win.isKeyWindow) {
                return win;
            }
        }
        for (UIWindow *win in ws.windows) {
            if (!win.hidden && win.alpha > 0.01) {
                return win;
            }
        }
    }
    return nil;
}

static void lcm_setHostSystemVolume(float volume) {
    float clamped = MIN(MAX(volume, 0.0f), 1.0f);
    void (^applyBlock)(void) = ^{
        static MPVolumeView *sHostVolumeView = nil;
        static UISlider *sHostVolumeSlider = nil;

        UIWindow *hostWin = lcm_findActiveHostWindow();
        if (!sHostVolumeView) {
            sHostVolumeView = [[MPVolumeView alloc] initWithFrame:CGRectMake(-1000.0, -1000.0, 100.0, 30.0)];
            sHostVolumeView.userInteractionEnabled = NO;
            sHostVolumeView.alpha = 0.011;
            for (UIView *subview in sHostVolumeView.subviews) {
                if ([subview isKindOfClass:[UISlider class]]) {
                    sHostVolumeSlider = (UISlider *)subview;
                    break;
                }
            }
        }
        if (hostWin && sHostVolumeView.superview != hostWin) {
            [hostWin addSubview:sHostVolumeView];
            [sHostVolumeView setNeedsLayout];
            [sHostVolumeView layoutIfNeeded];
        }

        if (sHostVolumeSlider) {
            [sHostVolumeSlider setValue:clamped animated:NO];
            [sHostVolumeSlider sendActionsForControlEvents:UIControlEventValueChanged | UIControlEventTouchUpInside];
            @try {
                id volController = [sHostVolumeSlider valueForKey:@"_volumeController"];
                SEL setVolDelaySel = NSSelectorFromString(@"setVolume:withNotificationDelay:");
                if (volController && [volController respondsToSelector:setVolDelaySel]) {
                    ((void (*)(id, SEL, float, float))objc_msgSend)(volController, setVolDelaySel, clamped, 0.0f);
                }
            } @catch (__unused NSException *e) {}
        }

        // 若刚刚挂载导致 MPVolumeController 异步能力检查尚未完成，延迟一拍保底同步并直接兜底 AVSystemController
        @try {
            Class avSysCls = NSClassFromString(@"AVSystemController");
            SEL sharedSysSel = NSSelectorFromString(@"sharedAVSystemController");
            SEL setVolCatSel = NSSelectorFromString(@"setVolumeTo:forCategory:");
            if (avSysCls && [avSysCls respondsToSelector:sharedSysSel]) {
                id avSys = ((id (*)(id, SEL))objc_msgSend)(avSysCls, sharedSysSel);
                if (avSys && [avSys respondsToSelector:setVolCatSel]) {
                    ((BOOL (*)(id, SEL, float, NSString *))objc_msgSend)(avSys, setVolCatSel, clamped, @"Audio/Video");
                }
            }
        } @catch (__unused NSException *e) {}
    };

    if ([NSThread isMainThread]) {
        applyBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), applyBlock);
    }
}

static void lcm_darwinSystemControlCallback(CFNotificationCenterRef center,
                                           void *observer,
                                           CFNotificationName name,
                                           const void *object,
                                           CFDictionaryRef userInfo)
{
    (void)center; (void)name; (void)object; (void)userInfo;
    LCMultitaskSceneViewController *vc = lcm_retainIfObserverAlive(observer);
    if (!vc) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [vc handleGuestDarwinSystemControlNotification];
    });
}

/// 判断当前系统的键盘仲裁是否走新的 deferring graph。
/// 只有走 deferring graph 时 grantBehavior / selectionRequestBehavior 才有意义，
/// 否则给 _UISceneEventDeferringHostComponent 塞非法值会在触摸时被系统判定异常。
/// 注：iOS 上 dlsym 被标记为不可用，因此直接以系统版本 (iOS 27+) 作为判定条件。
static BOOL LCMKeyboardArbiterUsesDeferringGraph(void) {
    if (@available(iOS 27.0, *)) {
        return YES;
    }
    return NO;
}

@implementation LCMultitaskSceneViewController

+ (void)refreshHostIdleTimerState {
    void (^applyBlock)(void) = ^{
        LCMRegistryInitIfNeeded();
        BOOL shouldDisable = NO;
        [gLCMObserverLock lock];
        NSArray<LCMultitaskSceneViewController *> *allScenes = gLCMAllActiveScenes.allObjects;
        [gLCMObserverLock unlock];
        for (LCMultitaskSceneViewController *vc in allScenes) {
            if (vc.isAppRunning &&
                !vc.isSuspendedToBackground &&
                !vc.isAppTerminationCleanUpCalled &&
                (vc.guestIdleTimerDisabled || vc.guestReportedIdleTimerDisabled)) {
                shouldDisable = YES;
                break;
            }
        }
        if (UIApplication.sharedApplication.idleTimerDisabled != shouldDisable) {
            UIApplication.sharedApplication.idleTimerDisabled = shouldDisable;
        }
    };

    if ([NSThread isMainThread]) {
        applyBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), applyBlock);
    }
}

+ (void)setActiveStatusBarTargetVC:(nullable LCMultitaskSceneViewController *)vc {
    gLCMActiveStatusBarTargetVC = vc;
}

+ (nullable LCMultitaskSceneViewController *)activeStatusBarTargetVC {
    return gLCMActiveStatusBarTargetVC;
}

- (BOOL)usesHostingControllerAPI {
    return self.hostingController != nil;
}

- (nullable UIViewController *)childViewControllerForStatusBarHidden {
    if (self.usesHostingControllerAPI && !(self.isNativeWindow && self.hideStatusBarInFullscreen)) {
        return self.hostingController.sceneViewController;
    }
    return nil;
}

- (nullable UIViewController *)childViewControllerForStatusBarStyle {
    if (self.usesHostingControllerAPI && !(self.isNativeWindow && self.hideStatusBarInFullscreen)) {
        return self.hostingController.sceneViewController;
    }
    return nil;
}

- (nullable UIViewController *)childViewControllerForHomeIndicatorAutoHidden {
    if (self.usesHostingControllerAPI) {
        return self.hostingController.sceneViewController;
    }
    return nil;
}

- (nullable UIViewController *)childViewControllerForScreenEdgesDeferringSystemGestures {
    if (self.usesHostingControllerAPI) {
        return self.hostingController.sceneViewController;
    }
    return nil;
}

- (BOOL)canBecomeFirstResponder {
    return YES;
}

- (void)setIsNativeWindow:(BOOL)isNativeWindow {
    _isNativeWindow = isNativeWindow;
    [self layoutContentViewForBounds:self.view.bounds];
}

- (void)setScaleRatio:(CGFloat)scaleRatio {
    CGFloat clamped = MIN(MAX(scaleRatio, 0.5), 2.0);
    _scaleRatio = clamped;

    // ── 拖动过程中只做「视觉缩放」，绝不重建布局 ─────────────────────────────
    // 旧实现在这里调用 layoutContentViewForBounds:（改 bounds/anchorPoint/transform）
    // 并且每 tick 都 updateSceneFrameWithDebounce: 下发一次 FBScene settings，
    // 一次拖动会产生几十次「容器重排 + 客态整页重绘」，表现就是界面闪烁 + 缩放跳变。
    // 现在：transform 即时生效（禁用 CA 隐式动画），布局重建推迟到滑块静止后一次性完成。
    if (self.contentView && !self.shouldIgnoreSceneUpdates) {
        // 拖动过程中同步改 bounds + transform：客态会按新的逻辑画布实时重排，
        // 观感就是"窗口不变、内容与排版随比例变化"。
        // FBScene settings（inset 折算）仍然防抖，避免每 tick 都下发一次设置。
        [self layoutContentViewForBounds:self.view.bounds];
    }

    [self scheduleSceneReflowAfterScaleChange];
}

/// 缩放拖动结束后，再用真实的缩放比例重建一次客态逻辑视口（让内容按比例重新排版）
- (void)scheduleSceneReflowAfterScaleChange {
    if (!self.isSceneReady || self.shouldIgnoreSceneUpdates) return;
    NSUInteger token = ++self.scaleReflowToken;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.scaleReflowToken != token) return;
        if (strongSelf.shouldIgnoreSceneUpdates || !strongSelf.isSceneReady) return;
        [strongSelf layoutContentViewForBounds:strongSelf.view.bounds];
        [strongSelf updateSceneFrameWithDebounce:NO];
    });
}

+ (void)installRBSTargetHookIfNeeded {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (@available(iOS 17.0, *)) {
            Class rbsTargetCls = NSClassFromString(@"RBSTarget");
            if (!rbsTargetCls) return;
            SEL targetSel = NSSelectorFromString(@"targetWithPid:environmentIdentifier:");
            Method m = class_getClassMethod(rbsTargetCls, targetSel);
            if (!m) return;
            id (*origImp)(id, SEL, int, NSString *) = (id (*)(id, SEL, int, NSString *))method_getImplementation(m);
            if (!origImp) return;
            IMP hookedImp = imp_implementationWithBlock(^id(id selfCls, int pid, NSString *envId) {
                NSString *resolvedEnvId = envId;
                if ([resolvedEnvId isKindOfClass:[NSString class]] && [resolvedEnvId containsString:@"LiveProcess"]) {
                    resolvedEnvId = [NSString stringWithFormat:@"LiveProcess:%d", pid];
                }
                return origImp(selfCls, targetSel, pid, resolvedEnvId);
            });
            method_setImplementation(m, hookedImp);
        }
    });
}

+ (nullable NSString *)liveProcessExtensionPath {
    NSString *plugInsPath = NSBundle.mainBundle.builtInPlugInsPath;
    if (plugInsPath.length == 0) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    
    // 1. 优先检测标准 LiveProcess.appex
    NSString *primary = [plugInsPath stringByAppendingPathComponent:@"LiveProcess.appex"];
    if ([fm fileExistsAtPath:primary]) {
        return primary;
    }
    
    // 2. 备选检测 GnoixProcess.appex
    NSString *alt = [plugInsPath stringByAppendingPathComponent:@"GnoixProcess.appex"];
    if ([fm fileExistsAtPath:alt]) {
        return alt;
    }
    
    // 3. 全局动态扫描 PlugIns 目录下所有具备 com.apple.ar.viewer 扩展点的 appex
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:plugInsPath error:nil];
    for (NSString *item in items) {
        if ([item.pathExtension isEqualToString:@"appex"]) {
            NSString *candidate = [plugInsPath stringByAppendingPathComponent:item];
            NSString *infoPath = [candidate stringByAppendingPathComponent:@"Info.plist"];
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
            NSDictionary *extDict = info[@"NSExtension"];
            if ([extDict isKindOfClass:[NSDictionary class]]) {
                NSString *point = extDict[@"NSExtensionPointIdentifier"];
                if ([point isEqualToString:@"com.apple.ar.viewer"] || [item.lowercaseString containsString:@"process"]) {
                    return candidate;
                }
            }
        }
    }
    return nil;
}

+ (BOOL)isLiveProcessAvailable {
    return [self liveProcessBundleIdentifier].length > 0;
}

+ (nullable NSString *)liveProcessBundleIdentifier {
    NSString *extPath = [self liveProcessExtensionPath];
    if (extPath.length == 0) return nil;
    NSBundle *extBundle = [NSBundle bundleWithPath:extPath];
    NSString *bundleID = extBundle.bundleIdentifier;
    if (bundleID.length == 0) {
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:[extPath stringByAppendingPathComponent:@"Info.plist"]];
        bundleID = plist[@"CFBundleIdentifier"];
    }
    return bundleID.length > 0 ? bundleID : nil;
}

+ (nullable NSData *)createWorkerSecurityScopedBookmarkForURL:(NSURL *)url {
    if (!url) return nil;
    NSError *err = nil;
    NSData *data = [url bookmarkDataWithOptions:(NSURLBookmarkCreationOptions)0x800
                 includingResourceValuesForKeys:nil
                                  relativeToURL:nil
                                          error:&err];
    if (!data) {
        NSLog(@"[HeadlessWorker] ⚠️ 创建 0x800 安全作用域书签失败 (%@): %@", url.path, err.localizedDescription ?: @"unknown");
        err = nil;
        data = [url bookmarkDataWithOptions:NSURLBookmarkCreationMinimalBookmark
             includingResourceValuesForKeys:nil
                              relativeToURL:nil
                                      error:&err];
        if (!data) {
            NSLog(@"[HeadlessWorker] ⚠️ 创建 minimal 书签失败 (%@): %@", url.path, err.localizedDescription ?: @"unknown");
        }
    }
    return data;
}

+ (int)spawnHeadlessWorkerExtensionWithUserInfo:(NSDictionary *)userInfo
                                  onTermination:(void (^_Nullable)(int pid))onTermination
                                   outExtension:(id _Nullable * _Nullable)outExtension
                                   outRequestID:(NSUUID * _Nullable * _Nullable)outRequestID {
    [[self class] installRBSTargetHookIfNeeded];

    NSString *liveProcessID = [self liveProcessBundleIdentifier];
    if (liveProcessID.length == 0) return 0;

    Class extCls = NSClassFromString(@"NSExtension");
    if (!extCls) return 0;

    NSError *err = nil;
    GnoixPrivateNSExtension *ext = [extCls extensionWithIdentifier:liveProcessID error:&err];
    if (!ext) {
        NSLog(@"[HeadlessWorker] 创建 NSExtension 失败: %@", err.localizedDescription ?: @"unknown");
        return 0;
    }
    ext.preferredLanguages = @[];

    __block int resolvedPID = 0;
    __block BOOL didNotifyTermination = NO;
    __weak GnoixPrivateNSExtension *weakExt = ext;
    ext.requestCancellationBlock = ^(NSUUID *uuid, NSError * _Nullable error) {
        (void)uuid;
        (void)weakExt;
        NSLog(@"[HeadlessWorker] Worker 扩展取消 (pid=%d, err=%@)", resolvedPID, error.localizedDescription ?: @"none");
        if (!didNotifyTermination && onTermination) {
            didNotifyTermination = YES;
            onTermination(resolvedPID);
        }
    };
    ext.requestInterruptionBlock = ^(NSUUID *uuid) {
        (void)uuid;
        (void)weakExt;
        NSLog(@"[HeadlessWorker] Worker 扩展中断 (pid=%d)", resolvedPID);
        if (!didNotifyTermination && onTermination) {
            didNotifyTermination = YES;
            onTermination(resolvedPID);
        }
    };

    NSExtensionItem *item = [[NSExtensionItem alloc] init];
    item.userInfo = [userInfo copy];

    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    __block NSUUID *reqID = nil;
    void (^beginBlock)(void) = ^{
        [ext beginExtensionRequestWithInputItems:@[item]
                                      completion:^(NSUUID * _Nullable requestIdentifier) {
            reqID = requestIdentifier;
            if (requestIdentifier) {
                resolvedPID = [ext pidForRequestIdentifier:requestIdentifier];
                NSLog(@"[HeadlessWorker] beginExtensionRequest 完成: reqID=%@, pid=%d", requestIdentifier.UUIDString, resolvedPID);
            } else {
                NSLog(@"[HeadlessWorker] ⚠️ beginExtensionRequest 返回空 requestIdentifier");
            }
            dispatch_semaphore_signal(sema);
        }];
    };

    if ([NSThread isMainThread]) {
        beginBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), beginBlock);
    }

    long waitRes = dispatch_semaphore_wait(sema, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)));
    if (waitRes != 0 || !reqID || resolvedPID <= 0) {
        NSLog(@"[HeadlessWorker] 启动 Worker 扩展超时或无有效 PID (waitRes=%ld, pid=%d)", waitRes, resolvedPID);
        if ([ext respondsToSelector:@selector(_kill:)]) {
            [ext _kill:SIGKILL];
        }
        return 0;
    }

    if (outExtension) *outExtension = ext;
    if (outRequestID) *outRequestID = reqID;
    return resolvedPID;
}

+ (void)killHeadlessWorkerExtension:(id)extension {
    if (!extension) return;
    if ([extension respondsToSelector:@selector(_kill:)]) {
        [(GnoixPrivateNSExtension *)extension _kill:SIGKILL];
    }
}

+ (NSDictionary<NSString *, id> *)liveProcessDiagnostics {
    static NSDictionary<NSString *, id> *sCachedDiag = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableDictionary<NSString *, id> *dict = [NSMutableDictionary dictionary];
        NSString *extPath = [self liveProcessExtensionPath];
        NSString *hostID = NSBundle.mainBundle.bundleIdentifier ?: @"unknown";
        dict[@"hostBundleID"] = hostID;
        
        if (extPath.length == 0) {
            dict[@"available"] = @(NO);
            dict[@"error"] = @"PlugIns 目录下未找到任何 LiveProcess / Gnoix Process 扩展组件";
            sCachedDiag = [dict copy];
            return;
        }
        
        dict[@"extensionPath"] = extPath;
        NSString *extID = [self liveProcessBundleIdentifier];
        dict[@"extensionBundleID"] = extID ?: @"";
        
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *infoPath = [extPath stringByAppendingPathComponent:@"Info.plist"];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
        NSString *exeName = info[@"CFBundleExecutable"] ?: @"LiveProcess";
        NSString *exePath = [extPath stringByAppendingPathComponent:exeName];
        BOOL exeExists = [fm fileExistsAtPath:exePath];
        dict[@"executableExists"] = @(exeExists);
        
        if (exeExists) {
            NSDictionary *attrs = [fm attributesOfItemAtPath:exePath error:nil];
            NSNumber *perms = attrs[NSFilePosixPermissions];
            dict[@"executablePermissions"] = perms ? [NSString stringWithFormat:@"0%lo", (unsigned long)perms.unsignedLongValue] : @"unknown";
        }
        
        // 检查 embedded.mobileprovision
        NSString *provPath = [extPath stringByAppendingPathComponent:@"embedded.mobileprovision"];
        BOOL hasProv = [fm fileExistsAtPath:provPath];
        dict[@"hasProvision"] = @(hasProv);
        
        // 判断 Bundle ID 前缀对齐关系
        BOOL isAligned = NO;
        if (extID.length > 0 && hostID.length > 0) {
            isAligned = [extID hasPrefix:hostID];
        }
        dict[@"isAligned"] = @(isAligned);
        
        BOOL available = (extID.length > 0 && exeExists && isAligned);
        dict[@"available"] = @(available);
        sCachedDiag = [dict copy];
    });
    return sCachedDiag;
}

- (BOOL)detectIsLandscapeOnlyApp {
    if (self.lcHomePath.length == 0 || self.bundleId.length == 0) return NO;
    NSString *appPath = [[self.lcHomePath stringByAppendingPathComponent:@"Documents/Applications"] stringByAppendingPathComponent:self.bundleId];
    NSString *infoPath = [appPath stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
    if (![info isKindOfClass:[NSDictionary class]]) return NO;

    NSArray *orientations = info[@"UISupportedInterfaceOrientations~iphone"];
    if (![orientations isKindOfClass:[NSArray class]] || orientations.count == 0) {
        orientations = info[@"UISupportedInterfaceOrientations"];
    }
    if ([orientations isKindOfClass:[NSArray class]] && orientations.count > 0) {
        BOOL hasLandscape = NO;
        BOOL hasPortrait = NO;
        for (id item in orientations) {
            if (![item isKindOfClass:[NSString class]]) continue;
            if ([item containsString:@"Landscape"]) {
                hasLandscape = YES;
            } else if ([item containsString:@"Portrait"]) {
                hasPortrait = YES;
            }
        }
        return (hasLandscape && !hasPortrait);
    }

    NSString *initialOrient = info[@"UIInterfaceOrientation"];
    if ([initialOrient isKindOfClass:[NSString class]] && [initialOrient containsString:@"Landscape"]) {
        return YES;
    }
    return NO;
}

- (instancetype)initWithBundleId:(NSString *)bundleId
                        dataUUID:(NSString *)dataUUID
                      lcHomePath:(NSString *)lcHomePath
                   hostUrlScheme:(NSString *)hostUrlScheme
                        delegate:(nullable id<LCMultitaskSceneDelegate>)delegate
{
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        LCMUIKitFixesInit();
        _bundleId = [bundleId copy];
        _dataUUID = [dataUUID copy];
        _lcHomePath = [lcHomePath copy];
        _hostUrlScheme = [hostUrlScheme ?: @"gnoix" copy];
        _delegate = delegate;
        _scaleRatio = 1.0;
        _isNativeWindow = NO;
        _isAppRunning = NO;
        _isAppTerminationCleanUpCalled = NO;
        _isSceneReady = NO;
        _isSuspendedToBackground = NO;
        _keepAliveInBackground = NO;
        _shouldIgnoreSceneUpdates = NO;
        _shouldSkipDebounceOnce = NO;
        _resizeDebounceToken = 0;
        _lastAppliedLogicalBounds = CGRectZero;
        _lastAppliedScaleRatio = 1.0;
        _lastAppliedOrientation = UIInterfaceOrientationUnknown;
        _lastAppliedClientBrightness = -1.0;
        _lastHandledOpenURLTimestamp = 0.0;
        _isLandscapeOnlyApp = [self detectIsLandscapeOnlyApp];
        _guestPreferredOrientation = _isLandscapeOnlyApp ? UIInterfaceOrientationLandscapeRight : UIInterfaceOrientationUnknown;

        lcm_registerSceneInstance(self);

        _contentView = [[UIView alloc] initWithFrame:CGRectZero];
        _contentView.clipsToBounds = YES;
        _contentView.backgroundColor = [UIColor clearColor];

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self
               selector:@selector(hostAppDidEnterBackground:)
                   name:UIApplicationDidEnterBackgroundNotification
                 object:nil];
        [nc addObserver:self
               selector:@selector(hostAppWillEnterForeground:)
                   name:UIApplicationWillEnterForegroundNotification
                 object:nil];
        [nc addObserver:self
               selector:@selector(hostAppDidBecomeActive:)
                   name:UIApplicationDidBecomeActiveNotification
                 object:nil];

        NSString *controlKey = [self multitaskControlKey];
        NSString *sysCtrlNotifyName = [NSString stringWithFormat:@"cn.oily.gnoix.multitask.sysctrl.%@", controlKey];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge const void *)self,
                                        lcm_darwinSystemControlCallback,
                                        (__bridge CFStringRef)sysCtrlNotifyName,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);

        [self startLiveProcessExtension];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.view.clipsToBounds = YES;
    if (self.contentView.superview != self.view && !self.shouldIgnoreSceneUpdates) {
        [self.view addSubview:self.contentView];
    }
    [self layoutContentViewForBounds:self.view.bounds];
}

- (void)viewWillLayoutSubviews {
    // 绝不能在 willLayout 里改 contentView 的 bounds/transform：
    // iOS 27 的 SceneRegionRegistration 观察链会因此把本视图再次标记为需布局，
    // 与 viewDidLayoutSubviews 形成「布局 -> 改视图 -> 再布局」的无限反馈环，界面持续闪烁。
    [super viewWillLayoutSubviews];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (self.shouldIgnoreSceneUpdates || CGRectIsEmpty(self.view.bounds)) return;

    CGSize hostSize = self.view.bounds.size;
    CGFloat ratio = MIN(MAX(self.scaleRatio, 0.5), 2.0);
    BOOL sizeChanged = !CGSizeEqualToSize(hostSize, self.lastContentLayoutSize);
    BOOL scaleChanged = fabs(ratio - self.lastContentLayoutScale) > 0.001;
    if (!sizeChanged && !scaleChanged) return;

    // 注意：只更新本方法自己的去重标记，绝不能动 lastAppliedHostViewSize / lastAppliedScaleRatio，
    // 那是 updateSceneFrameWithDebounce: 内部判定「是否需要真正下发 FBScene settings」的依据，
    // 提前改写会让它误判为无变化而直接 return，导致缩放后客态视口永远不重排。
    self.lastContentLayoutSize = hostSize;
    self.lastContentLayoutScale = ratio;
    [self layoutContentViewForBounds:self.view.bounds];
    [self updateSceneFrameWithDebounce:YES];
}

- (void)viewDidMoveToWindow:(UIWindow *)window shouldAppearOrDisappear:(BOOL)appear {
    [super viewDidMoveToWindow:window shouldAppearOrDisappear:appear];
    if (self.shouldIgnoreSceneUpdates) {
        return;
    }
    if (window.windowScene && self.isSceneReady && self.sceneID.length > 0) {
        [self registerSettingsDiffObserverIfNeededForWindowScene:window.windowScene];
        [self updateSceneFrame];
    }
}

- (void)dealloc {
    lcm_unregisterObserverPointer((__bridge void *)self);
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    NSString *controlKey = [self multitaskControlKey];
    NSString *sysCtrlNotifyName = [NSString stringWithFormat:@"cn.oily.gnoix.multitask.sysctrl.%@", controlKey];
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                       (__bridge const void *)self,
                                       (__bridge CFStringRef)sysCtrlNotifyName,
                                       NULL);
    GnoixPrivateFBScene *scene = self.observedScene;
    if (scene && [scene respondsToSelector:@selector(removeObserver:)]) {
        [scene removeObserver:self];
        self.observedScene = nil;
    }
    [self unregisterSettingsDiffObserver];
}

// MARK: - 启动 LiveProcess.appex 并下发 Security-Scoped Bookmarks

- (nullable NSData *)createSecurityScopedBookmarkForURL:(NSURL *)url {
    if (!url) return nil;
    NSError *err = nil;
    // 在 iOS 上使用原始 0x800 (NSURLBookmarkCreationWithSecurityScope) 授予 App Extension 跨沙盒读写权限
    NSData *data = [url bookmarkDataWithOptions:(NSURLBookmarkCreationOptions)0x800
                 includingResourceValuesForKeys:nil
                                  relativeToURL:nil
                                          error:&err];
    if (!data) {
        data = [url bookmarkDataWithOptions:NSURLBookmarkCreationMinimalBookmark
             includingResourceValuesForKeys:nil
                              relativeToURL:nil
                                      error:&err];
    }
    return data;
}

- (void)startLiveProcessExtension {
    self.launchStartTime = CACurrentMediaTime();
    [[self class] installRBSTargetHookIfNeeded];

    NSDictionary *diag = [LCMultitaskSceneViewController liveProcessDiagnostics];
    NSLog(@"[Multitask] 🚀 准备拉起多任务扩展: extID=%@, hostID=%@, aligned=%@, hasProv=%@, exePerms=%@",
          diag[@"extensionBundleID"], diag[@"hostBundleID"], diag[@"isAligned"], diag[@"hasProvision"], diag[@"executablePermissions"]);
    NSString *liveProcessID = [LCMultitaskSceneViewController liveProcessBundleIdentifier];
    if (liveProcessID.length == 0) {
        NSError *missingErr = [NSError errorWithDomain:@"GnoixMultitaskError"
                                                  code:1001
                                              userInfo:@{NSLocalizedDescriptionKey: @"未检测到 Gnoix Process 组件。若此前因免费 Apple ID 配额剥离了该组件，请在配额充足后重新完整安装宿主应用。"}];
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([self.delegate respondsToSelector:@selector(appSceneVC:didInitializeWithError:)]) {
                [self.delegate appSceneVC:self didInitializeWithError:missingErr];
            }
        });
        return;
    }

    NSError *extError = nil;
    Class extCls = NSClassFromString(@"NSExtension");
    GnoixPrivateNSExtension *ext = extCls ? [((Class)extCls) extensionWithIdentifier:liveProcessID error:&extError] : nil;
    if (!ext || extError) {
        NSError *reportErr = extError ?: [NSError errorWithDomain:@"GnoixMultitaskError"
                                                             code:1002
                                                         userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"无法加载 Gnoix Process (%@)", liveProcessID]}];
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([self.delegate respondsToSelector:@selector(appSceneVC:didInitializeWithError:)]) {
                [self.delegate appSceneVC:self didInitializeWithError:reportErr];
            }
        });
        return;
    }

    self.extension = ext;
    ext.preferredLanguages = @[];

    __weak typeof(self) weakSelf = self;
    [ext setRequestCancellationBlock:^(NSUUID *uuid, NSError * _Nullable error) {
        (void)uuid;
        if (weakSelf.isUserClosing) return;
        // #27：只有尚未完成场景初始化的极早期取消才算「启动失败」；
        // 已在后台正常运行的子进程被系统回收交给 appSceneVCAppDidExit 处理，避免误弹「启动阶段即被系统回收」。
        BOOL startupFailure = !weakSelf.isSceneReady;
        NSLog(@"[Multitask] %@ Gnoix Process 请求被取消: %@", startupFailure ? @"⚠️" : @"ℹ️", error.localizedDescription ?: @"unknown");
        [weakSelf appTerminationCleanUp];
        if (startupFailure && error && [weakSelf.delegate respondsToSelector:@selector(appSceneVC:didInitializeWithError:)]) {
            [weakSelf.delegate appSceneVC:weakSelf didInitializeWithError:error];
        }
    }];
    [ext setRequestInterruptionBlock:^(NSUUID *uuid) {
        (void)uuid;
        if (weakSelf.isUserClosing) {
            NSLog(@"[Multitask] ℹ️ Gnoix Process 子进程因用户关闭正常退出");
            [weakSelf appTerminationCleanUp];
            return;
        }
        BOOL startupFailure = !weakSelf.isSceneReady;
        NSLog(@"[Multitask] %@ Gnoix Process 子进程中断退出 (Interruption, startup=%@)",
              startupFailure ? @"⚠️" : @"ℹ️", startupFailure ? @"YES" : @"NO");
        [weakSelf appTerminationCleanUp];
        if (!startupFailure) return;
        NSError *interruptErr = [NSError errorWithDomain:@"GnoixMultitaskError"
                                                     code:1008
                                                 userInfo:@{NSLocalizedDescriptionKey: @"多任务子进程启动阶段即被系统回收 (崩溃或被强制终止)"}];
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([weakSelf.delegate respondsToSelector:@selector(appSceneVC:didInitializeWithError:)]) {
                [weakSelf.delegate appSceneVC:weakSelf didInitializeWithError:interruptErr];
            }
        });
    }];

    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *canonicalDocsURL = [fm URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
    NSString *docsPath = canonicalDocsURL.path ?: [self.lcHomePath stringByAppendingPathComponent:@"Documents"];
    NSURL *docsURL = canonicalDocsURL ?: [NSURL fileURLWithPath:docsPath isDirectory:YES];
    NSURL *appURL = [docsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"Applications/%@", self.bundleId] isDirectory:YES];
    NSURL *dataURL = [docsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@", self.dataUUID] isDirectory:YES];
    NSURL *tweaksURL = [docsURL URLByAppendingPathComponent:@"Tweaks" isDirectory:YES];
    NSURL *lcTweaksURL = [docsURL URLByAppendingPathComponent:@"LiveContainer/Tweaks" isDirectory:YES];
    NSURL *appGroupRootURL = [docsURL URLByAppendingPathComponent:@"LiveContainer/Data/AppGroup" isDirectory:YES];

    // 快速存在性预检：避免已存在时反复触发耗时的全目录树扫描与递归创建
    for (NSURL *u in @[dataURL, tweaksURL, lcTweaksURL, appGroupRootURL]) {
        if (![fm fileExistsAtPath:u.path]) {
            [fm createDirectoryAtURL:u withIntermediateDirectories:YES attributes:nil error:nil];
        }
    }
    if ([self multitaskControlSysCtrlFilePath].length > 0) {
        [fm removeItemAtPath:[self multitaskControlSysCtrlFilePath] error:nil];
    }
    if ([self multitaskControlOrientationFilePath].length > 0) {
        [fm removeItemAtPath:[self multitaskControlOrientationFilePath] error:nil];
    }
    // 清理上一次的崩溃黑匣子，确保本次若失败时读到的是最新堆栈而不是历史残留
    NSString *staleCrashLogPath = [docsPath stringByAppendingPathComponent:@"GnoixLiveProcessCrash.txt"];
    [fm removeItemAtPath:staleCrashLogPath error:nil];
    [self writeCooperativePauseState:self.isSuspendedToBackground];

    // 预先确保 LCAppInfo.plist 已启用文档与收件箱兼容标志，并迁移旧版误默认开启的 hideLiveContainer=YES
    // （统一经 GnoixContainerService -> 官方 LCAppInfo 模型读写，不再在此直接落盘 plist）
    NSString *lcAppInfoPath = [appURL.path stringByAppendingPathComponent:@"LCAppInfo.plist"];
    extern BOOL GnoixNormalizeLegacyMultiTaskLCAppInfo(const char *folderName);
    GnoixNormalizeLegacyMultiTaskLCAppInfo(appURL.lastPathComponent.UTF8String);
    NSMutableDictionary *lcAppInfo = [([NSDictionary dictionaryWithContentsOfFile:lcAppInfoPath] ?: @{}) mutableCopy];

    // 对齐官方 LiveContainer：始终为客态应用包、数据容器、Tweaks 目录分别签发独立安全作用域书签
    // （避免仅签发顶层 Documents 时在 iOS 26/27 触发 sandbox_extension_issue_file EPERM 导致客态无读写权限而黑屏卡死）
    NSMutableArray<NSData *> *bookmarks = [NSMutableArray array];
    for (NSURL *scopedTarget in @[appURL, dataURL, tweaksURL]) {
        if ([fm fileExistsAtPath:scopedTarget.path]) {
            NSData *bm = [self createSecurityScopedBookmarkForURL:scopedTarget];
            if (bm) {
                [bookmarks addObject:bm];
            }
        }
    }
    static NSData *s_cachedDocsBookmark = nil;
    static NSString *s_cachedDocsPath = nil;
    NSData *docsBookmark = nil;
    if (s_cachedDocsBookmark && [s_cachedDocsPath isEqualToString:docsPath]) {
        docsBookmark = s_cachedDocsBookmark;
    } else {
        docsBookmark = [self createSecurityScopedBookmarkForURL:docsURL];
        if (docsBookmark) {
            s_cachedDocsBookmark = docsBookmark;
            s_cachedDocsPath = [docsPath copy];
        }
    }
    if (docsBookmark) {
        [bookmarks addObject:docsBookmark];
    }

    // 2. 仅对位于 Documents 外部的特殊自定义路径（如用户从系统外部挂载的目录）按需补充书签
    NSString *customTweaksFolder = lcAppInfo[@"LCTweakFolder"];
    if ([customTweaksFolder isKindOfClass:[NSString class]] && customTweaksFolder.length > 0) {
        if (![customTweaksFolder hasPrefix:docsPath] && [fm fileExistsAtPath:customTweaksFolder]) {
            NSData *bm = [self createSecurityScopedBookmarkForURL:[NSURL fileURLWithPath:customTweaksFolder isDirectory:YES]];
            if (bm) [bookmarks addObject:bm];
        }
    }
    id sharedList = lcAppInfo[@"GnoixSharedTweaks"];
    if ([sharedList isKindOfClass:[NSArray class]]) {
        for (NSString *shPath in (NSArray *)sharedList) {
            if ([shPath isKindOfClass:[NSString class]] && shPath.length > 0) {
                if (![shPath hasPrefix:docsPath] && [fm fileExistsAtPath:shPath]) {
                    NSData *bm = [self createSecurityScopedBookmarkForURL:[NSURL fileURLWithPath:shPath]];
                    if (bm) [bookmarks addObject:bm];
                }
            }
        }
    }

    BOOL needsJIT = [lcAppInfo[@"isJITNeeded"] boolValue] || [lcAppInfo[@"isJITEnabled"] boolValue];
    NSURL *jitAbortURL = [dataURL URLByAppendingPathComponent:@".gnoix_jit_abort"];
    [fm removeItemAtURL:jitAbortURL error:nil];

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *userInfo = [NSMutableDictionary dictionary];
    userInfo[@"hostUrlScheme"] = self.hostUrlScheme ?: @"gnoix";
    userInfo[@"selected"] = self.bundleId;
    userInfo[@"selectedContainer"] = self.dataUUID;
    userInfo[@"LCDataUUID"] = self.dataUUID ?: @"";
    userInfo[@"lcHomePath"] = self.lcHomePath;
    userInfo[@"bookmarks"] = bookmarks;
    userInfo[@"LCTweakFolder"] = lcAppInfo[@"LCTweakFolder"] ?: @"";
    userInfo[@"GnoixSharedTweaks"] = lcAppInfo[@"GnoixSharedTweaks"] ?: @[];
    userInfo[@"dontInjectTweakLoader"] = lcAppInfo[@"dontInjectTweakLoader"] ?: @NO;
    userInfo[@"dontLoadTweakLoader"] = lcAppInfo[@"dontLoadTweakLoader"] ?: @NO;
    userInfo[@"GnoixUserSafeMode"] = lcAppInfo[@"GnoixUserSafeMode"] ?: @NO;
    userInfo[@"hideLiveContainer"] = lcAppInfo[@"hideLiveContainer"] ?: @NO;

    // 1:1 对齐 LC AppSceneViewController：消费宿主写入的 launchAppUrlScheme，让 LiveProcess main.m 写入 lcUserDefaults，
    // LCBootstrap 设置 lcLaunchURL，GuestHooks 在客态 scene 首次 connect 时下发 URL（含文件 bookmark 解析），
    // 避免宿主提前 forward 导致场景未就绪丢 URL。
    NSString *launchAppUrlScheme = [[NSUserDefaults standardUserDefaults] stringForKey:@"launchAppUrlScheme"];
    if (launchAppUrlScheme.length > 0) {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"launchAppUrlScheme"];
        [[NSUserDefaults standardUserDefaults] synchronize];
        userInfo[@"launchAppUrlScheme"] = launchAppUrlScheme;
        self.pendingOpenURLString = nil;
        NSLog(@"[Multitask] 📎 已通过 appInfo 传递 launchAppUrlScheme 给 LiveProcess: %@", launchAppUrlScheme);
    }

    // 1. 证书密码优先从 Keychain 私有组读取，仅通过内存 XPC userInfo 传给 LiveProcess，不再依赖 UD 明文轨
    NSString *certPassword = gnoix_multitask_readJITLessCertPasswordFromKeychain();
    if (!certPassword || certPassword.length == 0) {
        certPassword = [defaults stringForKey:@"LCCertificatePassword"] ?: @"";
    }
    userInfo[@"LCCertificatePassword"] = certPassword;
    userInfo[@"LCIgnoreJITOnLaunch"] = needsJIT ? @NO : @YES;
    if (needsJIT) {
        userInfo[@"GnoixWaitForJIT"] = @YES;
    }
    NSData *certData = [defaults dataForKey:@"LCCertificateData"];
    if (certData && certData.length >= 500) {
        userInfo[@"LCCertificateData"] = certData;
    }
    NSString *teamId = [defaults stringForKey:@"LCCertificateTeamID"] ?: [defaults stringForKey:@"LCCertificateTeamId"];
    if (teamId.length > 0) {
        userInfo[@"LCCertificateTeamID"] = teamId;
        userInfo[@"LCCertificateTeamId"] = teamId;
    }

    // 2. 将客态辅助凭据拷贝移至后台低优先级队列，不阻塞多任务子进程冷启动主线程
    NSString *effectivePass = userInfo[@"LCCertificatePassword"] ?: @"";
    NSData *bgCertData = certData;
    NSString *bgDocsPath = docsPath;
    NSURL *bgDataURL = dataURL;
    NSURL *bgAppURL = appURL;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *bgFM = [NSFileManager defaultManager];
        NSURL *guestDocsURL = [bgDataURL URLByAppendingPathComponent:@"Documents" isDirectory:YES];
        if (![bgFM fileExistsAtPath:guestDocsURL.path]) {
            [bgFM createDirectoryAtURL:guestDocsURL withIntermediateDirectories:YES attributes:nil error:nil];
        }
        // 第 3 批 hotd0g：停止向客态 Documents 写入 cert.p12 / pass.txt 明文文件，并清理存量残留
        NSURL *guestCertURL = [guestDocsURL URLByAppendingPathComponent:@"cert.p12"];
        if ([bgFM fileExistsAtPath:guestCertURL.path]) {
            [bgFM removeItemAtURL:guestCertURL error:nil];
        }
        NSURL *guestPassURL = [guestDocsURL URLByAppendingPathComponent:@"pass.txt"];
        if ([bgFM fileExistsAtPath:guestPassURL.path]) {
            [bgFM removeItemAtURL:guestPassURL error:nil];
        }
        NSURL *guestProvURL = [guestDocsURL URLByAppendingPathComponent:@"embedded.mobileprovision"];
        NSURL *guestAppProvURL = [bgAppURL URLByAppendingPathComponent:@"embedded.mobileprovision"];
        if (![bgFM fileExistsAtPath:guestProvURL.path] || ![bgFM fileExistsAtPath:guestAppProvURL.path]) {
            NSString *hostProvPath = [[NSBundle mainBundle] pathForResource:@"embedded" ofType:@"mobileprovision"];
            if (!hostProvPath || ![bgFM fileExistsAtPath:hostProvPath]) {
                hostProvPath = [bgDocsPath stringByAppendingPathComponent:@"embedded.mobileprovision"];
            }
            if (hostProvPath && [bgFM fileExistsAtPath:hostProvPath]) {
                if (![bgFM fileExistsAtPath:guestProvURL.path]) {
                    [bgFM copyItemAtPath:hostProvPath toPath:guestProvURL.path error:nil];
                }
                if (![bgFM fileExistsAtPath:guestAppProvURL.path]) {
                    [bgFM copyItemAtPath:hostProvPath toPath:guestAppProvURL.path error:nil];
                }
            }
        }
    });

    NSExtensionItem *item = [[NSExtensionItem alloc] init];
    item.userInfo = [userInfo copy];

    [ext beginExtensionRequestWithInputItems:@[item]
                                  completion:^(NSUUID * _Nullable requestIdentifier) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;

        if (!requestIdentifier) {
            NSError *initErr = [NSError errorWithDomain:@"GnoixMultitaskError"
                                                   code:1003
                                               userInfo:@{NSLocalizedDescriptionKey: @"启动 Gnoix Process 失败（子进程未响应或异常退出）"}];
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([strongSelf.delegate respondsToSelector:@selector(appSceneVC:didInitializeWithError:)]) {
                    [strongSelf.delegate appSceneVC:strongSelf didInitializeWithError:initErr];
                }
                [strongSelf appTerminationCleanUp];
            });
            return;
        }

        strongSelf.requestIdentifier = requestIdentifier;
        strongSelf.pid = [ext pidForRequestIdentifier:requestIdentifier];
        if (strongSelf.pid <= 0) {
            NSError *pidErr = [NSError errorWithDomain:@"GnoixMultitaskError"
                                                 code:1004
                                             userInfo:@{NSLocalizedDescriptionKey: @"无法获取 Gnoix Process 子进程 PID，进程可能已被系统终止"}];
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([strongSelf.delegate respondsToSelector:@selector(appSceneVC:didInitializeWithError:)]) {
                    [strongSelf.delegate appSceneVC:strongSelf didInitializeWithError:pidErr];
                }
                [strongSelf appTerminationCleanUp];
            });
            return;
        }

        if (needsJIT) {
            Class jitBridge = NSClassFromString(@"GnoixMultitaskJITBridge");
            if (jitBridge && [jitBridge respondsToSelector:@selector(enableJITForPID:completion:)]) {
                pid_t targetPID = strongSelf.pid;
                [jitBridge enableJITForPID:targetPID completion:^(BOOL success, NSString * _Nullable errorMessage) {
                    __strong typeof(weakSelf) callbackSelf = weakSelf;
                    if (success) {
                        if (!callbackSelf || callbackSelf.isAppTerminationCleanUpCalled || callbackSelf.isUserClosing) {
                            NSLog(@"[Multitask] 🧹 子进程 (PID: %d) 已退出，立即收回刚挂载的 JIT/TXM 调试会话", targetPID);
                            if ([jitBridge respondsToSelector:@selector(stopTXMDebuggerForPID:)]) {
                                [jitBridge stopTXMDebuggerForPID:targetPID];
                            }
                        } else {
                            NSLog(@"[Multitask] ⚡️ 已为多任务子进程 (PID: %d) 挂载端内 JIT/TXM 调试通道", targetPID);
                        }
                    } else {
                        NSLog(@"[Multitask] ⚠️ 多任务子进程 (PID: %d) 端内 JIT 挂载失败: %@", targetPID, errorMessage ?: @"unknown");
                        NSString *abortContent = (errorMessage.length > 0) ? errorMessage : @"1";
                        [abortContent writeToURL:jitAbortURL atomically:YES encoding:NSUTF8StringEncoding error:nil];
                    }
                }];
            } else {
                [@"1" writeToURL:jitAbortURL atomically:YES encoding:NSUTF8StringEncoding error:nil];
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            [strongSelf setUpAppPresenter];
        });
    }];
}

// MARK: - FBScene & _UIScenePresenter 搭建

- (void)layoutContentViewForBounds:(CGRect)bounds {
    if (self.shouldIgnoreSceneUpdates || CGRectIsEmpty(bounds) || !self.contentView) return;
    // 重入保护：本方法会改 contentView 的图层属性，而 iOS 27 的 SceneRegionRegistration
    // 观察链会把它再次标记为需要布局；一旦从布局回调里递归进入，就是死循环 + 持续闪烁。
    if (self.isApplyingContentLayout) return;
    self.isApplyingContentLayout = YES;

    // 版本标记：便于从真机日志确认本包是否包含「布局反馈环防护」
    static BOOL sLoggedLayoutGuardOnce = NO;
    if (!sLoggedLayoutGuardOnce) {
        sLoggedLayoutGuardOnce = YES;
        NSLog(@"[Multitask] 🛡️ 布局反馈环防护已启用 v2 (幂等布局 + 重入保护 + 缩放改逻辑画布重排)");
    }

    CGFloat ratio = MIN(MAX(self.scaleRatio, 0.5), 2.0);
    CGAffineTransform targetTransform = CGAffineTransformMakeScale(ratio, ratio);
    CGRect targetBounds = CGRectMake(0, 0, bounds.size.width, bounds.size.height);

    // 幂等 + 禁用隐式动画：值没变就一个字节都不改。
    // 旧实现每次先置 identity 再置目标值，一次布局等于两次图层提交，
    // 正是反馈环持续运转的燃料。
    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    if (self.usesHostingControllerAPI) {
        // 关键：bounds 必须是「逻辑尺寸 = 物理 / 比例」，而不是物理尺寸。
        // 只缩 transform、bounds 仍为物理值时，客态拿到的可用画布没有变大，
        // 于是它不会重排版，只是整页被压小 —— 这就是之前"像页面放大缩小"的直接原因。
        CGRect logicalBounds = CGRectMake(0, 0,
                                          bounds.size.width / ratio,
                                          bounds.size.height / ratio);
        if (!CGPointEqualToPoint(self.contentView.layer.anchorPoint, CGPointZero)) {
            self.contentView.layer.anchorPoint = CGPointZero;
        }
        if (!CGPointEqualToPoint(self.contentView.layer.position, CGPointZero)) {
            self.contentView.layer.position = CGPointZero;
        }
        if (!CATransform3DIsIdentity(self.contentView.layer.sublayerTransform)) {
            self.contentView.layer.sublayerTransform = CATransform3DIdentity;
        }
        if (!CGRectEqualToRect(self.contentView.bounds, logicalBounds)) {
            self.contentView.bounds = logicalBounds;
        }
        if (!CGAffineTransformEqualToTransform(self.contentView.transform, targetTransform)) {
            self.contentView.transform = targetTransform;
        }
        [CATransaction commit];
        self.isApplyingContentLayout = NO;
        return;
    }

    // 非 hosting（iOS 17 及更早）：容器自身 1:1，缩放由 sublayerTransform 施加
    if (!CGAffineTransformIsIdentity(self.contentView.transform)) {
        self.contentView.transform = CGAffineTransformIdentity;
    }
    if (!CGRectEqualToRect(self.contentView.frame, targetBounds)) {
        self.contentView.frame = targetBounds;
    }
    if (!CGPointEqualToPoint(self.contentView.layer.anchorPoint, CGPointZero)) {
        self.contentView.layer.anchorPoint = CGPointZero;
    }
    if (!CGPointEqualToPoint(self.contentView.layer.position, CGPointZero)) {
        self.contentView.layer.position = CGPointZero;
    }
    CATransform3D targetSublayer = CATransform3DMakeScale(ratio, ratio, 1.0);
    if (!CATransform3DEqualToTransform(self.contentView.layer.sublayerTransform, targetSublayer)) {
        self.contentView.layer.sublayerTransform = targetSublayer;
    }
    if (self.presenter.presentationView) {
        self.presenter.presentationView.transform = CGAffineTransformIdentity;
    }
    [CATransaction commit];
    self.isApplyingContentLayout = NO;
}

- (UIInterfaceOrientation)currentHostInterfaceOrientation {
    if (self.view.window.windowScene) {
        return self.view.window.windowScene.interfaceOrientation;
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (ws.activationState == UISceneActivationStateForegroundActive &&
                ws.interfaceOrientation != UIInterfaceOrientationUnknown) {
                return ws.interfaceOrientation;
            }
        }
    }
    return UIInterfaceOrientationPortrait;
}

- (void)setUpAppPresenter {
    if (self.isAppTerminationCleanUpCalled) return;
    self.didRequestKeyboardFocus = NO;

    Class predCls = NSClassFromString(@"RBSProcessPredicate");
    Class handleCls = NSClassFromString(@"RBSProcessHandle");
    Class fbProcMgrCls = NSClassFromString(@"FBProcessManager");
    Class defCls = NSClassFromString(@"FBSMutableSceneDefinition");
    Class sceneIdCls = NSClassFromString(@"FBSSceneIdentity");
    Class clientIdCls = NSClassFromString(@"FBSSceneClientIdentity");
    Class specCls = NSClassFromString(@"UIApplicationSceneSpecification");
    Class paramsCls = NSClassFromString(@"FBSMutableSceneParameters");
    Class sceneMgrCls = NSClassFromString(@"FBSceneManager");

    if (!predCls || !handleCls || !fbProcMgrCls || !defCls || !sceneIdCls || !clientIdCls || !specCls || !paramsCls || !sceneMgrCls) {
        NSError *spiErr = [NSError errorWithDomain:@"GnoixMultitaskError"
                                             code:1005
                                         userInfo:@{NSLocalizedDescriptionKey: @"当前系统版本不支持 FrontBoard/RunningBoard 场景投影接口"}];
        if ([self.delegate respondsToSelector:@selector(appSceneVC:didInitializeWithError:)]) {
            [self.delegate appSceneVC:self didInitializeWithError:spiErr];
        }
        [self appTerminationCleanUp];
        return;
    }

    NSError *handleErr = nil;
    id predicate = [((Class)predCls) predicateMatchingIdentifier:@(self.pid)];
    GnoixPrivateRBSProcessHandle *handle = [((Class)handleCls) handleForPredicate:predicate error:&handleErr];
    if (!handle || !handle.identity) {
        NSError *err = handleErr ?: [NSError errorWithDomain:@"GnoixMultitaskError"
                                                        code:1006
                                                    userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"无法连接 Gnoix Process 进程句柄 (pid=%d)", self.pid]}];
        if ([self.delegate respondsToSelector:@selector(appSceneVC:didInitializeWithError:)]) {
            [self.delegate appSceneVC:self didInitializeWithError:err];
        }
        [self appTerminationCleanUp];
        return;
    }

    [[self class] installRBSTargetHookIfNeeded];

    audit_token_t token = handle.auditToken;
    [[((Class)fbProcMgrCls) sharedInstance] registerProcessForAuditToken:token];

    // 必须使用 "sceneID:LiveProcess-<dataUUID>" 格式，配合 RBSTarget Hook 让 RunningBoard 正确识别子进程断言
    self.sceneID = [NSString stringWithFormat:@"sceneID:LiveProcess-%@", self.dataUUID];

    GnoixPrivateFBSMutableSceneDefinition *definition = [((Class)defCls) definition];
    definition.identity = [((Class)sceneIdCls) identityForIdentifier:self.sceneID];
    definition.clientIdentity = [((Class)clientIdCls) identityForProcessIdentity:handle.identity];
    definition.specification = [((Class)specCls) specification];

    GnoixPrivateFBSMutableSceneParameters *parameters = [((Class)paramsCls) parametersForSpecification:definition.specification];
    [self layoutContentViewForBounds:self.view.bounds];
    UIInterfaceOrientation interfaceOrientation = [self currentHostInterfaceOrientation];
    __weak typeof(self) weakSelf = self;

    void (^configureSettings)(GnoixPrivateSceneSettings *) = ^(GnoixPrivateSceneSettings *settings) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !settings) return;
        if ([settings respondsToSelector:@selector(setCanShowAlerts:)]) {
            settings.canShowAlerts = YES;
        }
        if ([settings respondsToSelector:@selector(setUserInterfaceStyle:)]) {
            UIUserInterfaceStyle currentStyle = strongSelf.traitCollection.userInterfaceStyle;
            if (currentStyle == UIUserInterfaceStyleUnspecified) {
                currentStyle = strongSelf.view.window.traitCollection.userInterfaceStyle;
            }
            if (currentStyle == UIUserInterfaceStyleUnspecified) {
                currentStyle = [UIScreen mainScreen].traitCollection.userInterfaceStyle;
            }
            if (currentStyle != UIUserInterfaceStyleUnspecified) {
                ((void (*)(id, SEL, long long))objc_msgSend)(settings, @selector(setUserInterfaceStyle:), (long long)currentStyle);
            }
        }
        Class cornerCls = NSClassFromString(@"BSCornerRadiusConfiguration");
        CGFloat radius = strongSelf.contentView.layer.cornerRadius;
        if (cornerCls && [settings respondsToSelector:@selector(setCornerRadiusConfiguration:)]) {
            settings.cornerRadiusConfiguration = [[((Class)cornerCls) alloc] initWithTopLeft:radius
                                                                                  bottomLeft:radius
                                                                                 bottomRight:radius
                                                                                    topRight:radius];
        }
        UIScreen *activeScreen = strongSelf.view.window.windowScene.screen ?: UIScreen.mainScreen;
        if ([activeScreen respondsToSelector:@selector(displayConfiguration)] &&
            [settings respondsToSelector:@selector(setDisplayConfiguration:)]) {
            settings.displayConfiguration = activeScreen.displayConfiguration;
        }
        if ([settings respondsToSelector:@selector(setLevel:)]) {
            settings.level = 1.0;
        }
        if ([settings respondsToSelector:@selector(setPersistenceIdentifier:)]) {
            settings.persistenceIdentifier = strongSelf.dataUUID;
        }
        if ([settings respondsToSelector:@selector(setForeground:)]) {
            settings.foreground = !strongSelf.isSuspendedToBackground;
        }
        if ([settings respondsToSelector:@selector(setStatusBarDisabled:)]) {
            settings.statusBarDisabled = !strongSelf.isNativeWindow || strongSelf.hideStatusBarInFullscreen;
        }
        // 1:1 对齐官方 LiveContainer MultitaskSupport/AppSceneViewController.m：
        // iOS 18+/27 使用 _UISceneHostingController 时，frame / interfaceOrientation / safeArea 由托管视图与
        // _performUpdateWithoutActivation: 原生驱动，绝不在 configureParameters: 里强写 peripheryInsets；
        // 但若首帧初始化时 settings.interfaceOrientation 仍为 Unknown(0) 或 frame 为 CGRectZero，
        // 必须补齐真实初始方向与视口尺寸，避免客态（如企业微信）在启动弹窗阶段读到 0 宽高/Unknown 方向导致弹窗偏移到左下角。
        if (!strongSelf.usesHostingControllerAPI) {
            [strongSelf applyLayoutToMutableSettings:settings
                                interfaceOrientation:interfaceOrientation
                                          foreground:!strongSelf.isSuspendedToBackground];
        } else {
            UIInterfaceOrientation resolvedOrient = (interfaceOrientation != UIInterfaceOrientationUnknown)
                ? interfaceOrientation
                : UIInterfaceOrientationPortrait;
            if ([settings respondsToSelector:@selector(interfaceOrientation)] &&
                [settings respondsToSelector:@selector(setInterfaceOrientation:)] &&
                settings.interfaceOrientation == UIInterfaceOrientationUnknown) {
                settings.interfaceOrientation = resolvedOrient;
            }
            if ([settings respondsToSelector:@selector(frame)] &&
                [settings respondsToSelector:@selector(setFrame:)] &&
                CGRectIsEmpty(settings.frame)) {
                CGRect initFrame = [strongSelf logicalSceneFrameForOrientation:resolvedOrient];
                if (!CGRectIsEmpty(initFrame)) {
                    settings.frame = initFrame;
                }
            }
        }
    };

    void (^configureClientSettings)(GnoixPrivateSceneClientSettings *) = ^(GnoixPrivateSceneClientSettings *clientSettings) {
        if (!clientSettings) return;
        if ([clientSettings respondsToSelector:@selector(setInterfaceOrientation:)]) {
            clientSettings.interfaceOrientation = interfaceOrientation;
        }
        if ([clientSettings respondsToSelector:@selector(setStatusBarStyle:)]) {
            clientSettings.statusBarStyle = 0;
        }
    };

    if (@available(iOS 18.0, *)) {
        // 完全遵循 LiveContainer 官方实现：iOS 18+ 使用 _UISceneHostingController 托管
        Class advConfigCls = NSClassFromString(@"_UISceneHostingControllerAdvancedConfiguration");
        Class hostingCtrlCls = NSClassFromString(@"_UISceneHostingController");

        _UISceneHostingControllerAdvancedConfiguration *config = [[advConfigCls alloc] initWithProcessIdentity:handle.identity];
        config.sceneSpecification = definition.specification;
        if (@available(iOS 27.0, *)) {
            // iOS 27 无需手动添加 extension
        } else {
            Class deferExtCls = NSClassFromString(@"_UISceneHostingEventDeferringExtension");
            if (deferExtCls && [config respondsToSelector:@selector(setAdditionalExtensions:)]) {
                config.additionalExtensions = [NSOrderedSet orderedSetWithArray:@[deferExtCls]];
            }
        }

        gLCMCurrentlyInitializingSceneVC = self;
        self.hostingController = [[hostingCtrlCls alloc] initWithAdvancedConfiguration:config];
        gLCMCurrentlyInitializingSceneVC = nil;
        [self.contentView removeFromSuperview];
        self.contentView = self.hostingController.sceneViewController.view;
        self.contentView.backgroundColor = [UIColor systemBackgroundColor];
        self.contentView.clipsToBounds = NO;
        self.presenter = [self.contentView valueForKey:@"_scenePresenter"];
        self.sceneID = self.presenter.identifier;

        // 必须在 addSubview 激活 FBScene 之前调用 configureParameters:，否则 FrontBoard 会触发
        // "cannot call configureParameters on an active scene" 断言崩溃。
        GnoixPrivateFBScene *scene = (GnoixPrivateFBScene *)self.presenter.scene;
        if ([scene respondsToSelector:@selector(configureParameters:)]) {
            [scene configureParameters:^(GnoixPrivateFBSMutableSceneParameters *p) {
                [p updateSettingsWithBlock:^(id s) {
                    configureSettings((GnoixPrivateSceneSettings *)s);
                }];
                [p updateClientSettingsWithBlock:^(id cs) {
                    configureClientSettings((GnoixPrivateSceneClientSettings *)cs);
                }];
            }];
        }
        [self registerSceneObserverIfNeeded:scene];

        // LiveContainer 官方对齐：iOS 27 关键键盘焦点事件递延设置
        if ([self.hostingController respondsToSelector:NSSelectorFromString(@"_eventDeferringComponent")]) {
            _UISceneEventDeferringHostComponent *deferringComponent = [self.hostingController _eventDeferringComponent];
            if (deferringComponent && LCMKeyboardArbiterUsesDeferringGraph()) {
                if (@available(iOS 27.0, *)) {
                    @try {
                        // 对齐官方实现：tracking path 必须是承载客态内容的场景控制器，
                        // 而不是外层容器 VC；传错对象会在首次触摸时被 SpringBoard 的
                        // 焦点仲裁链路判定为非法 selection path 而强杀客态进程。
                        UIViewController *trackingPath = self.hostingController.sceneViewController ?: self;
                        [deferringComponent setValue:trackingPath forKey:@"_firstResponderTrackingSelectionPath"];
                    } @catch (NSException *e) {
                        NSLog(@"[Multitask] set _firstResponderTrackingSelectionPath exception: %@", e);
                    }
                    if ([deferringComponent respondsToSelector:@selector(setGrantBehavior:)]) {
                        deferringComponent.grantBehavior = 2;
                    }
                    if ([deferringComponent respondsToSelector:@selector(setSelectionRequestBehavior:)]) {
                        deferringComponent.selectionRequestBehavior = 2;
                    }
                }
            }
        }

        [self addChildViewController:self.hostingController.sceneViewController];
        self.contentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self.view addSubview:self.contentView];
        if (!CGRectIsEmpty(self.view.bounds)) {
            self.contentView.frame = self.view.bounds;
        }
        [self.hostingController.sceneViewController didMoveToParentViewController:self];

        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center removeObserver:self.extension name:UIApplicationDidBecomeActiveNotification object:UIApplication.sharedApplication];
        [center removeObserver:self.extension name:UIApplicationWillResignActiveNotification object:UIApplication.sharedApplication];
        [center removeObserver:self.extension name:UIApplicationDidEnterBackgroundNotification object:UIApplication.sharedApplication];
        [center removeObserver:self.extension name:UIApplicationWillEnterForegroundNotification object:UIApplication.sharedApplication];
    } else {
        // iOS 17 legacy path
        if ([parameters respondsToSelector:@selector(updateSettingsWithBlock:)]) {
            [parameters updateSettingsWithBlock:^(id s) {
                configureSettings((GnoixPrivateSceneSettings *)s);
            }];
        } else if ([parameters.settings respondsToSelector:@selector(setFrame:)]) {
            configureSettings((GnoixPrivateSceneSettings *)parameters.settings);
        }

        if ([parameters respondsToSelector:@selector(updateClientSettingsWithBlock:)]) {
            [parameters updateClientSettingsWithBlock:^(id cs) {
                configureClientSettings((GnoixPrivateSceneClientSettings *)cs);
            }];
        } else if ([parameters.clientSettings respondsToSelector:@selector(setInterfaceOrientation:)]) {
            configureClientSettings((GnoixPrivateSceneClientSettings *)parameters.clientSettings);
        }

        GnoixPrivateFBScene *scene = [[((Class)sceneMgrCls) sharedInstance] createSceneWithDefinition:definition initialParameters:parameters];
        if (!scene) {
            NSError *sceneErr = [NSError errorWithDomain:@"GnoixMultitaskError"
                                                   code:1007
                                               userInfo:@{NSLocalizedDescriptionKey: @"创建 FBScene 容器场景失败"}];
            if ([self.delegate respondsToSelector:@selector(appSceneVC:didInitializeWithError:)]) {
                [self.delegate appSceneVC:self didInitializeWithError:sceneErr];
            }
            [self appTerminationCleanUp];
            return;
        }

        if ([scene respondsToSelector:@selector(setDelegate:)]) {
            scene.delegate = self;
        }
        [self registerSceneObserverIfNeeded:scene];
        self.sceneSettings = (GnoixPrivateSceneSettings *)(scene.settings ?: parameters.settings);

        GnoixPrivateUIScenePresenter *presenter = [scene.uiPresentationManager createPresenterWithIdentifier:self.sceneID];
        [presenter modifyPresentationContext:^(GnoixPrivateUIScenePresentationContext *ctx) {
            ctx.appearanceStyle = 2;
        }];
        [presenter activate];

        self.presenter = presenter;
        [self.contentView removeFromSuperview];
        self.contentView = [[UIView alloc] init];
        self.contentView.backgroundColor = [UIColor systemBackgroundColor];
        [self.contentView addSubview:presenter.presentationView];
        [self.view addSubview:self.contentView];
        [self layoutContentViewForBounds:self.view.bounds];
    }

    self.contentView.layer.anchorPoint = CGPointMake(0, 0);
    self.contentView.layer.position = CGPointMake(0, 0);
    self.contentView.transform = CGAffineTransformIdentity;

    self.lastAppliedLogicalBounds = CGRectZero;
    self.lastAppliedScaleRatio = 0;
    self.lastAppliedOrientation = UIInterfaceOrientationUnknown;
    self.shouldSkipDebounceOnce = YES;
    self.isAppRunning = YES;
    self.isSceneReady = YES;
    [self startProcessMonitorForPID:self.pid];

    if (self.view.window.windowScene) {
        [self registerSettingsDiffObserverIfNeededForWindowScene:self.view.window.windowScene];
    }

    [self layoutContentViewForBounds:self.view.bounds];
    [self updateSceneFrameWithDebounce:NO];

    if ([self.delegate respondsToSelector:@selector(appSceneVC:didInitializeWithError:)]) {
        [self.delegate appSceneVC:self didInitializeWithError:nil];
    }
    [self flushPendingOpenURLIfNeeded];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    if (self.contentView) {
        self.contentView.backgroundColor = [UIColor systemBackgroundColor];
    }
    if (self.isAppRunning && !self.isSuspendedToBackground) {
        [self updateSceneFrameWithDebounce:NO];
    }
}

- (void)startProcessMonitorForPID:(pid_t)pid {
    [self stopProcessMonitor];
    if (pid <= 0) return;
    Class monitorCls = NSClassFromString(@"RBSProcessMonitor");
    Class predCls = NSClassFromString(@"RBSProcessPredicate");
    Class descCls = NSClassFromString(@"RBSProcessStateDescriptor");
    if (!monitorCls || !predCls || !descCls) return;

    SEL monitorWithConfigSel = NSSelectorFromString(@"monitorWithConfiguration:");
    if (![monitorCls respondsToSelector:monitorWithConfigSel]) return;

    __weak typeof(self) weakSelf = self;
    id predicate = [((Class)predCls) predicateMatchingIdentifier:@(pid)];
    if (!predicate) return;

    @try {
        void (^configBlock)(id) = ^(id config) {
            id descriptor = [((Class)descCls) performSelector:NSSelectorFromString(@"descriptor")];
            if ([descriptor respondsToSelector:NSSelectorFromString(@"setValues:")]) {
                ((void (*)(id, SEL, unsigned int))objc_msgSend)(descriptor, NSSelectorFromString(@"setValues:"), 1);
            }
            if ([config respondsToSelector:NSSelectorFromString(@"setStateDescriptor:")]) {
                ((void (*)(id, SEL, id))objc_msgSend)(config, NSSelectorFromString(@"setStateDescriptor:"), descriptor);
            }
            if ([config respondsToSelector:NSSelectorFromString(@"setPredicates:")]) {
                ((void (*)(id, SEL, NSArray *))objc_msgSend)(config, NSSelectorFromString(@"setPredicates:"), @[predicate]);
            }
            if ([config respondsToSelector:NSSelectorFromString(@"setUpdateHandler:")]) {
                void (^updateHandler)(id, id, id) = ^(id monitor, id process, id update) {
                    (void)monitor;
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf || strongSelf.isAppTerminationCleanUpCalled) return;
                    id state = [update respondsToSelector:NSSelectorFromString(@"state")] ? [update valueForKey:@"state"] : nil;
                    NSInteger taskState = 0;
                    if (state && [state respondsToSelector:NSSelectorFromString(@"taskState")]) {
                        taskState = [[state valueForKey:@"taskState"] integerValue];
                    }
                    // RBSProcessTaskState: 1 = Terminated
                    if (taskState == 1) {
                        NSString *reason = @"子进程已终止";
                        id exitContext = [update respondsToSelector:NSSelectorFromString(@"exitEvent")] ? [update valueForKey:@"exitEvent"] : nil;
                        id status = nil;
                        if (exitContext && [exitContext respondsToSelector:NSSelectorFromString(@"context")]) {
                            id ctx = [exitContext valueForKey:@"context"];
                            if (ctx && [ctx respondsToSelector:NSSelectorFromString(@"status")]) {
                                status = [ctx valueForKey:@"status"];
                            }
                        }
                        if (!status && [process respondsToSelector:NSSelectorFromString(@"lastExitContext")]) {
                            id lastCtx = [process valueForKey:@"lastExitContext"];
                            if (lastCtx && [lastCtx respondsToSelector:NSSelectorFromString(@"status")]) {
                                status = [lastCtx valueForKey:@"status"];
                            }
                        }
                        if (status) {
                            NSInteger domain = [status respondsToSelector:NSSelectorFromString(@"domain")] ? [[status valueForKey:@"domain"] integerValue] : 0;
                            NSInteger code = [status respondsToSelector:NSSelectorFromString(@"code")] ? [[status valueForKey:@"code"] integerValue] : 0;
                            if (domain == 1) {
                                reason = [NSString stringWithFormat:@"系统内存回收 (Jetsam/OOM, code=%ld)", (long)code];
                            } else if (domain == 2) {
                                reason = [NSString stringWithFormat:@"信号异常终止 (Signal %ld)", (long)code];
                            } else if (code != 0) {
                                reason = [NSString stringWithFormat:@"异常退出 (domain=%ld, code=%ld)", (long)domain, (long)code];
                            } else {
                                reason = @"子进程正常退出";
                            }
                        }
                        strongSelf.lastExitReason = reason;
                        NSLog(@"[Multitask] 📡 RBSProcessMonitor 捕获子进程退出: app=%@, pid=%d, reason=%@", strongSelf.bundleId, pid, reason);
                        [strongSelf appTerminationCleanUp];
                    }
                };
                ((void (*)(id, SEL, id))objc_msgSend)(config, NSSelectorFromString(@"setUpdateHandler:"), updateHandler);
            }
        };
        id monitor = ((id (*)(id, SEL, id))objc_msgSend)(monitorCls, monitorWithConfigSel, configBlock);
        self.processMonitor = monitor;
    } @catch (NSException *ex) {
        NSLog(@"[Multitask] RBSProcessMonitor 初始化异常（安全降级）: %@", ex);
    }
}

- (void)stopProcessMonitor {
    if (self.processMonitor) {
        if ([self.processMonitor respondsToSelector:@selector(invalidate)]) {
            [self.processMonitor performSelector:@selector(invalidate)];
        }
        self.processMonitor = nil;
    }
}

- (void)updateSceneFrameWithTransitionContext:(nullable id)hostTransitionContext duration:(NSTimeInterval)duration {
    if (self.usesHostingControllerAPI || self.shouldIgnoreSceneUpdates || !self.isSceneReady || !self.presenter.scene) {
        [self updateSceneFrameWithDebounce:NO];
        return;
    }
    GnoixPrivateFBScene *scene = (GnoixPrivateFBScene *)self.presenter.scene;
    SEL updateWithCtxSel = @selector(updateSettings:withTransitionContext:completion:);
    if (![scene respondsToSelector:updateWithCtxSel]) {
        [self updateSceneFrameWithDebounce:NO];
        return;
    }
    id baseSettings = [scene respondsToSelector:@selector(settings)] ? [scene.settings mutableCopy] : nil;
    if (!baseSettings) {
        [self updateSceneFrameWithDebounce:NO];
        return;
    }

    UIInterfaceOrientation orientation = [self effectiveSceneOrientation];
    CGRect targetFrame = [self logicalSceneFrameForOrientation:orientation];
    [self applyLayoutToMutableSettings:(GnoixPrivateSceneSettings *)baseSettings
                  interfaceOrientation:orientation
                            foreground:!self.isSuspendedToBackground];

    Class ctxCls = NSClassFromString(@"UIApplicationSceneTransitionContext");
    id txContext = ctxCls ? [[((Class)ctxCls) alloc] init] : nil;
    if (txContext) {
        id animSettings = nil;
        SEL animSettingsSel = NSSelectorFromString(@"animationSettings");
        if (hostTransitionContext && [hostTransitionContext respondsToSelector:animSettingsSel]) {
            @try {
                animSettings = ((id (*)(id, SEL))objc_msgSend)(hostTransitionContext, animSettingsSel);
            } @catch (NSException * _unused) {
                animSettings = nil;
            }
        }
        if (!animSettings && duration > 0.01) {
            Class bsAnimCls = NSClassFromString(@"BSAnimationSettings");
            SEL durSel = NSSelectorFromString(@"settingsWithDuration:");
            if (bsAnimCls && [bsAnimCls respondsToSelector:durSel]) {
                animSettings = ((id (*)(id, SEL, NSTimeInterval))objc_msgSend)(bsAnimCls, durSel, duration);
            }
        }
        SEL setAnimSettingsSel = NSSelectorFromString(@"setAnimationSettings:");
        if (animSettings && [txContext respondsToSelector:setAnimSettingsSel]) {
            @try {
                ((void (*)(id, SEL, id))objc_msgSend)(txContext, setAnimSettingsSel, animSettings);
            } @catch (NSException * _unused) {}
        }
        SEL animFenceSel = NSSelectorFromString(@"animationFence");
        SEL setAnimFenceSel = NSSelectorFromString(@"setAnimationFence:");
        if (hostTransitionContext &&
            [hostTransitionContext respondsToSelector:animFenceSel] &&
            [txContext respondsToSelector:setAnimFenceSel]) {
            @try {
                id fence = ((id (*)(id, SEL))objc_msgSend)(hostTransitionContext, animFenceSel);
                if (fence) {
                    ((void (*)(id, SEL, id))objc_msgSend)(txContext, setAnimFenceSel, fence);
                }
            } @catch (NSException * _unused) {}
        }
    }

    [self layoutContentViewForBounds:self.view.bounds];
    [scene updateSettings:baseSettings withTransitionContext:txContext completion:nil];
    self.lastAppliedLogicalBounds = targetFrame;
    self.lastAppliedHostViewSize = self.view.bounds.size;
    self.lastAppliedScaleRatio = MIN(MAX(self.scaleRatio, 0.5), 2.0);
    self.lastAppliedOrientation = orientation;
    self.lastAppliedStatusBarDisabled = self.isNativeWindow && self.hideStatusBarInFullscreen;
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    if (self.isAppRunning && !self.isSuspendedToBackground) {
        // 对齐 LiveContainer 原生旋转路径：
        // 1. 在 animateAlongsideTransition 内即刻把 contentView（_UISceneHostingController.sceneViewController.view）
        //    同步布局到目标 size，让 UIKit 跨进程 animationFence 与宿主在同一帧平滑旋转，彻底消除两段式跳变；
        // 2. iOS 17 传统 FBScene 路径同样在过渡开始时带上 transitionDuration 下发平滑过渡动画。
        // 宿主正在切回竖屏（size.height > size.width）时，若非纯横屏应用，立即释放客态横屏偏好，
        // 避免 iOS 17 传统路径的 effectiveSceneOrientation 仍返回旧的 Landscape 导致横了转不回竖屏。
        if (!self.isPeerOrientationLocked && !self.isManualLandscapeForced && !self.isLandscapeOnlyApp && size.height > size.width &&
            UIInterfaceOrientationIsLandscape(self.guestPreferredOrientation)) {
            self.guestPreferredOrientation = UIInterfaceOrientationUnknown;
        }
        CGRect targetBounds = CGRectMake(0, 0, size.width, size.height);
        NSTimeInterval transitionDuration = coordinator.transitionDuration > 0 ? coordinator.transitionDuration : 0.3;
        [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> _Nonnull context) {
            (void)context;
            if (!CGRectIsEmpty(targetBounds)) {
                [self layoutContentViewForBounds:targetBounds];
            }
            if (!self.usesHostingControllerAPI) {
                [self updateSceneFrameWithTransitionContext:nil duration:transitionDuration];
            }
        } completion:^(id<UIViewControllerTransitionCoordinatorContext> _Nonnull context) {
            (void)context;
            if (!self.isPeerOrientationLocked && !self.isManualLandscapeForced && !self.isLandscapeOnlyApp &&
                (self.guestPreferredOrientation == UIInterfaceOrientationPortrait || size.height > size.width)) {
                self.guestPreferredOrientation = UIInterfaceOrientationUnknown;
            }
            [self layoutContentViewForBounds:self.view.bounds];
            self.shouldSkipDebounceOnce = YES;
            [self updateSceneFrameWithDebounce:NO];
        }];
    }
}

- (CGRect)logicalSceneFrameForOrientation:(UIInterfaceOrientation)orientation {
    CGFloat ratio = MIN(MAX(self.scaleRatio, 0.5), 2.0);
    // 逻辑视口 = 物理窗口 / 缩放比例：正因为客态"以为"自己有更大的画布，
    // 缩放后内容才会按新尺寸重新排版并继续铺满窗口（窗口本身尺寸不变）。
    // 若想改成 LiveContainer 原版那种"逻辑视口不变、整体画面缩放并从左上角溢出/留白"
    // 的观感，把下面这行改成 `CGFloat frameScale = 1.0;` 即可。
    CGFloat frameScale = ratio;

    if (self.isNativeWindow) {
        // 全屏模式：优先以当前卡片真实 bounds 为准（旋转/折叠展开时卡片立即贴合目标画布），
        // 其次回退活跃 windowScene.coordinateSpace.bounds 与对应 screen.bounds，杜绝 UIScreen.mainScreen 返回外屏旧尺寸
        CGSize screenSize = self.view.bounds.size;
        if ((screenSize.width < 10 || screenSize.height < 10) && self.view.window.windowScene) {
            screenSize = self.view.window.windowScene.coordinateSpace.bounds.size;
        }
        if (screenSize.width < 10 || screenSize.height < 10) {
            UIScreen *activeScreen = self.view.window.windowScene.screen ?: [UIScreen mainScreen];
            screenSize = activeScreen.bounds.size;
        }
        CGFloat maxDim = MAX(screenSize.width, screenSize.height) / frameScale;
        CGFloat minDim = MIN(screenSize.width, screenSize.height) / frameScale;
        // 对齐 FrontBoard 机制：在全屏下，不论是横屏还是竖屏，settings.frame 基础坐标系永远是 (minDim, maxDim)，
        // 横屏时 FrontBoard 自动叠加 90 度旋转投影，使得物理视口 100% 贴合 (maxDim, minDim)
        return CGRectMake(0, 0, minDim, maxDim);
    }

    CGSize boundsSize = self.view.bounds.size;
    if (boundsSize.width < 10 || boundsSize.height < 10) {
        boundsSize = UIScreen.mainScreen.bounds.size;
    }
    CGFloat w = boundsSize.width / frameScale;
    CGFloat h = boundsSize.height / frameScale;

    // 浮窗模式下对齐 LiveContainer 官方实现：横屏时对调宽高
    if (UIInterfaceOrientationIsLandscape(orientation)) {
        return CGRectMake(0, 0, h, w);
    }
    return CGRectMake(0, 0, w, h);
}

- (void)applyLayoutToMutableSettings:(GnoixPrivateSceneSettings *)settings
                  interfaceOrientation:(UIInterfaceOrientation)interfaceOrientation
                            foreground:(BOOL)foreground
{
    if (!settings) return;
    if ([settings respondsToSelector:@selector(setDisplayConfiguration:)]) {
        UIScreen *activeScreen = self.view.window.windowScene.screen ?: UIScreen.mainScreen;
        if ([activeScreen respondsToSelector:@selector(displayConfiguration)]) {
            id displayConfig = activeScreen.displayConfiguration;
            if (displayConfig) {
                settings.displayConfiguration = displayConfig;
            }
        }
    }
    if ([settings respondsToSelector:@selector(setForeground:)]) {
        // 关键修复：当宿主切入后台时如实设置为 NO，杜绝 RunningBoard 判定后台欺诈并发送 SIGKILL；
        // 宿主在前台时设为 YES，保证 FBScene 保持连接激活。
        settings.foreground = foreground;
    }
    if ([settings respondsToSelector:@selector(setDeactivationReasons:)]) {
        settings.deactivationReasons = 0;
    }
    if ([settings respondsToSelector:@selector(setDeviceOrientation:)]) {
        UIDeviceOrientation devOrientation = UIDevice.currentDevice.orientation;
        if (UIInterfaceOrientationIsLandscape(interfaceOrientation)) {
            if (interfaceOrientation == UIInterfaceOrientationLandscapeLeft) {
                devOrientation = UIDeviceOrientationLandscapeRight;
            } else {
                devOrientation = UIDeviceOrientationLandscapeLeft;
            }
        } else if (interfaceOrientation == UIInterfaceOrientationPortrait) {
            devOrientation = UIDeviceOrientationPortrait;
        } else if (interfaceOrientation == UIInterfaceOrientationPortraitUpsideDown) {
            devOrientation = UIDeviceOrientationPortraitUpsideDown;
        }
        settings.deviceOrientation = devOrientation;
    }
    if ([settings respondsToSelector:@selector(setInterfaceOrientation:)]) {
        settings.interfaceOrientation = interfaceOrientation;
    }
    if ([settings respondsToSelector:@selector(setUserInterfaceStyle:)]) {
        UIUserInterfaceStyle currentStyle = self.traitCollection.userInterfaceStyle;
        if (currentStyle == UIUserInterfaceStyleUnspecified) {
            currentStyle = self.view.window.traitCollection.userInterfaceStyle;
        }
        if (currentStyle == UIUserInterfaceStyleUnspecified) {
            currentStyle = [UIScreen mainScreen].traitCollection.userInterfaceStyle;
        }
        if (currentStyle != UIUserInterfaceStyleUnspecified) {
            ((void (*)(id, SEL, long long))objc_msgSend)(settings, @selector(setUserInterfaceStyle:), (long long)currentStyle);
        }
    }

    CGRect targetFrame = [self logicalSceneFrameForOrientation:interfaceOrientation];
    if ([settings respondsToSelector:@selector(setFrame:)]) {
        settings.frame = targetFrame;
    }

    // 官方 LiveContainer 在首帧 configureParameters 与缩放时同步真实安全区；
    // 若此时 self.view.window 尚未挂载完成，兜底取当前前台窗口的 safeAreaInsets，保证首帧就有正确的灵动岛 59pt / 底部 34pt！
    CGFloat ratio = MIN(MAX(self.scaleRatio, 0.5), 2.0);
    UIEdgeInsets rawInsets = UIEdgeInsetsZero;
    if (self.isNativeWindow) {
        if (self.view.window) {
            rawInsets = self.view.window.safeAreaInsets;
        }
        if (rawInsets.top < 1.0 && !UIInterfaceOrientationIsLandscape(interfaceOrientation)) {
            for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
                if (![s isKindOfClass:[UIWindowScene class]]) continue;
                UIWindowScene *ws = (UIWindowScene *)s;
                for (UIWindow *w in ws.windows) {
                    if (w.safeAreaInsets.top > rawInsets.top) {
                        rawInsets = w.safeAreaInsets;
                    }
                }
            }
        }
    }
    UIEdgeInsets scaledInsets = UIEdgeInsetsMake(rawInsets.top / ratio, rawInsets.left / ratio, rawInsets.bottom / ratio, rawInsets.right / ratio);
    // 1:1 对齐官方 LiveContainer MultitaskSupport/UIKitHooks.m：
    // iOS 18+/27 的 _UISceneHostingController 场景绝对不能写入 peripheryInsets（会与 safeAreaEdgeInsets 叠加导致顶栏/底栏安全区翻倍，
    // 出现输入框高出一个底部导航栏距离、选择列表顶出屏幕等错位），仅在非 HostingController 旧架构下才写入 peripheryInsets。
    if (!self.usesHostingControllerAPI && [settings respondsToSelector:@selector(setPeripheryInsets:)]) {
        settings.peripheryInsets = scaledInsets;
    }
    if (@available(iOS 19.0, *)) {
        if ([settings respondsToSelector:@selector(setSafeAreaEdgeInsets:)]) {
            settings.safeAreaEdgeInsets = scaledInsets;
        }
        if ([settings respondsToSelector:@selector(setSafeAreaInsetsPortrait:)]) {
            settings.safeAreaInsetsPortrait = LCMUIEdgeInsetsRotateToOrientation(scaledInsets, interfaceOrientation);
        }
    } else {
        if ([settings respondsToSelector:@selector(setSafeAreaInsetsPortrait:)]) {
            settings.safeAreaInsetsPortrait = scaledInsets;
        }
    }
    SEL setVerticalBarEdgeSel = NSSelectorFromString(@"setVerticalBarEdge:");
    if ([settings respondsToSelector:setVerticalBarEdgeSel]) {
        NSInteger barEdge = 0;
        if ([self.traitCollection respondsToSelector:NSSelectorFromString(@"verticalBarEdge")]) {
            barEdge = [[self.traitCollection valueForKey:@"verticalBarEdge"] integerValue];
        } else if (self.view.window && [self.view.window respondsToSelector:NSSelectorFromString(@"verticalBarEdge")]) {
            barEdge = [[self.view.window valueForKey:@"verticalBarEdge"] integerValue];
        } else if (self.view.window.windowScene && [self.view.window.windowScene respondsToSelector:NSSelectorFromString(@"verticalBarEdge")]) {
            barEdge = [[self.view.window.windowScene valueForKey:@"verticalBarEdge"] integerValue];
        }
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(settings, setVerticalBarEdgeSel, barEdge);
    }
    if ([settings respondsToSelector:@selector(setStatusBarDisabled:)]) {
        // 只有当用户显式开启「全屏时隐藏状态栏」且当前处于原生全屏窗口时才禁用状态栏；
        // 否则永远保持 NO，杜绝 FrontBoard 强行注销子进程状态栏导致退出全屏后状态栏蒸发消失
        settings.statusBarDisabled = (self.isNativeWindow && self.hideStatusBarInFullscreen);
    }
    if ([settings respondsToSelector:@selector(setInterruptionPolicy:)]) {
        settings.interruptionPolicy = 0;
    }
    SEL wantsKbSel = NSSelectorFromString(@"setWantsKeyboardFocus:");
    if ([settings respondsToSelector:wantsKbSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(settings, wantsKbSel, YES);
    }
    SEL ownKbSel = NSSelectorFromString(@"setPrefersProcessCanOwnKeyboardFocus:");
    if ([settings respondsToSelector:ownKbSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(settings, ownKbSel, YES);
    }
}

// MARK: - UIScene Settings Diff Synchronization

- (void)registerSettingsDiffObserverIfNeededForWindowScene:(UIWindowScene *)windowScene {
    if (self.usesHostingControllerAPI) return;
    if (!windowScene || self.sceneID.length == 0) return;
    if (self.registeredWindowScene == windowScene) return;
    [self unregisterSettingsDiffObserver];
    if ([windowScene respondsToSelector:@selector(_registerSettingsDiffActionArray:forKey:)]) {
        [windowScene _registerSettingsDiffActionArray:@[self] forKey:self.sceneID];
        self.registeredWindowScene = windowScene;
    }
}

- (void)unregisterSettingsDiffObserver {
    if (self.registeredWindowScene && self.sceneID.length > 0) {
        if ([self.registeredWindowScene respondsToSelector:@selector(_unregisterSettingsDiffActionArrayForKey:)]) {
            [self.registeredWindowScene _unregisterSettingsDiffActionArrayForKey:self.sceneID];
        }
        self.registeredWindowScene = nil;
    }
}

- (void)_performActionsForUIScene:(UIScene *)uiScene
              withUpdatedFBSScene:(id)fbsScene
                     settingsDiff:(GnoixPrivateFBSSceneSettingsDiff *)settingsDiff
                     fromSettings:(id)fromSettings
                transitionContext:(id)transitionContext
              lifecycleActionType:(unsigned int)lifecycleActionType
{
    (void)uiScene;
    (void)fbsScene;
    (void)settingsDiff;
    (void)fromSettings;
    (void)transitionContext;
    (void)lifecycleActionType;

    if (self.usesHostingControllerAPI) {
        return;
    }
    if (!self.isAppRunning) {
        [self appTerminationCleanUp];
        return;
    }
    if (self.shouldIgnoreSceneUpdates) {
        return;
    }
    
    // 对齐 LiveContainer (iOS 17)：若宿主下发了带动画上下文的 transitionContext（如屏幕旋转），
    // 直接透传 animationSettings / animationFence 给子进程 FBScene，实现同步平滑旋转；否则走防抖更新。
    if (transitionContext &&
        ([transitionContext respondsToSelector:NSSelectorFromString(@"animationSettings")] ||
         [transitionContext respondsToSelector:NSSelectorFromString(@"animationFence")])) {
        [self updateSceneFrameWithTransitionContext:transitionContext duration:0.3];
        return;
    }
    [self updateSceneFrameWithDebounce:YES];
}

- (UIInterfaceOrientation)effectiveSceneOrientation {
    if (self.isManualLandscapeForced && self.guestPreferredOrientation != UIInterfaceOrientationUnknown) {
        return self.guestPreferredOrientation;
    }
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"GnoixMultitask_FollowSystemOrientation"]) {
        return [self currentHostInterfaceOrientation];
    }
    if (self.guestPreferredOrientation != UIInterfaceOrientationUnknown) {
        return self.guestPreferredOrientation;
    }
    return [self currentHostInterfaceOrientation];
}

// MARK: - FBSceneObserver & FBSceneDelegate (全量同步 ClientSettings：方向/亮度/常亮/外观/防误触)

- (void)registerSceneObserverIfNeeded:(nullable GnoixPrivateFBScene *)scene {
    if (!scene || self.observedScene == scene) return;
    if (self.observedScene && [self.observedScene respondsToSelector:@selector(removeObserver:)]) {
        [self.observedScene removeObserver:self];
    }
    self.observedScene = scene;
    if ([scene respondsToSelector:@selector(addObserver:)]) {
        [scene addObserver:self];
    }
}

- (void)handleGuestClientSettingsUpdate:(nullable GnoixPrivateSceneClientSettings *)clientSettings
                      oldClientSettings:(nullable GnoixPrivateSceneClientSettings *)oldClientSettings
                      transitionContext:(id)transitionContext
{
    (void)transitionContext;
    if (!self.isAppRunning || !clientSettings) return;
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;

    dispatch_block_t applyBlock = ^{
        if (!self.isAppRunning || self.isAppTerminationCleanUpCalled) return;

        // 1. 屏幕旋转请求 (interfaceOrientation / supportedInterfaceOrientations)
        UIInterfaceOrientation clientOrientation = UIInterfaceOrientationUnknown;
        if ([clientSettings respondsToSelector:@selector(interfaceOrientation)]) {
            clientOrientation = clientSettings.interfaceOrientation;
        }

        UIInterfaceOrientationMask supportedMask = 0;
        BOOL hasSupportedMask = NO;
        if ([clientSettings respondsToSelector:@selector(supportedInterfaceOrientations)]) {
            supportedMask = clientSettings.supportedInterfaceOrientations;
            hasSupportedMask = (supportedMask != 0);
        }
        if (hasSupportedMask && self.guestSupportedInterfaceOrientations != supportedMask) {
            self.guestSupportedInterfaceOrientations = supportedMask;
            if ([self.delegate respondsToSelector:@selector(appSceneVCDidUpdateSystemAppearance:)]) {
                [self.delegate appSceneVCDidUpdateSystemAppearance:self];
            }
        }

        BOOL followSystemOrient = [[NSUserDefaults standardUserDefaults] boolForKey:@"GnoixMultitask_FollowSystemOrientation"];
        BOOL explicitLandscapeMask = (hasSupportedMask && (supportedMask & UIInterfaceOrientationMaskPortrait) == 0 && (supportedMask & UIInterfaceOrientationMaskLandscape) != 0);
        BOOL explicitPortraitMask = (hasSupportedMask && (supportedMask & UIInterfaceOrientationMaskPortrait) != 0 && (supportedMask & UIInterfaceOrientationMaskLandscape) == 0);
        BOOL releasedLandscapeLock = (UIInterfaceOrientationIsLandscape(self.guestPreferredOrientation) &&
                                      !self.isLandscapeOnlyApp &&
                                      hasSupportedMask &&
                                      (supportedMask & UIInterfaceOrientationMaskPortrait) != 0 &&
                                      !UIDeviceOrientationIsLandscape([UIDevice currentDevice].orientation));

        NSTimeInterval now = CACurrentMediaTime();
        BOOL inCooldown = (now < self.ignoreInducedLandscapeUntil);
        BOOL manualLandscapeLocked = self.isManualLandscapeForced;
        BOOL wantsLandscape = (!manualLandscapeLocked && !followSystemOrient && !inCooldown && !self.isPeerOrientationLocked && explicitLandscapeMask);
        BOOL wantsPortrait = (!manualLandscapeLocked && !followSystemOrient && (explicitPortraitMask || releasedLandscapeLock));

        if (self.isPeerOrientationLocked && explicitLandscapeMask) {
            NSLog(@"[Multitask] 🚫 忽略 peer-locked 子进程的横屏上报: app=%@", self.bundleId);
        }
        if (inCooldown && explicitLandscapeMask) {
            NSLog(@"[Multitask] 🚫 宽限期内忽略迟到的横屏上报: app=%@", self.bundleId);
        }

        if (wantsLandscape) {
            UIInterfaceOrientation targetOrientation = UIInterfaceOrientationIsLandscape(clientOrientation)
                ? clientOrientation
                : ((supportedMask & UIInterfaceOrientationMaskLandscapeRight) != 0 ? UIInterfaceOrientationLandscapeRight : UIInterfaceOrientationLandscapeLeft);
            if (self.guestPreferredOrientation != targetOrientation) {
                self.guestPreferredOrientation = targetOrientation;
                if ([self.delegate respondsToSelector:@selector(appSceneVC:didRequestInterfaceOrientation:)]) {
                    [self.delegate appSceneVC:self didRequestInterfaceOrientation:targetOrientation];
                } else if ([self.delegate respondsToSelector:NSSelectorFromString(@"appSceneVC:didRequest:")]) {
                    ((void (*)(id, SEL, id, UIInterfaceOrientation))objc_msgSend)(self.delegate, NSSelectorFromString(@"appSceneVC:didRequest:"), self, targetOrientation);
                } else {
                    [self updateSceneFrame];
                }
            }
        } else if (wantsPortrait && !self.isLandscapeOnlyApp &&
                   UIInterfaceOrientationIsLandscape(self.guestPreferredOrientation)) {
            // 客态掩码显式恢复为纯竖屏：通知宿主退出全屏横屏并恢复竖屏
            self.guestPreferredOrientation = UIInterfaceOrientationPortrait;
            if ([self.delegate respondsToSelector:@selector(appSceneVC:didRequestInterfaceOrientation:)]) {
                [self.delegate appSceneVC:self didRequestInterfaceOrientation:UIInterfaceOrientationPortrait];
            } else if ([self.delegate respondsToSelector:NSSelectorFromString(@"appSceneVC:didRequest:")]) {
                ((void (*)(id, SEL, id, UIInterfaceOrientation))objc_msgSend)(self.delegate, NSSelectorFromString(@"appSceneVC:didRequest:"), self, UIInterfaceOrientationPortrait);
            } else {
                [self updateSceneFrame];
            }
        }

        // 2. 屏幕常亮状态 (UIApplication.idleTimerDisabled)
        if ([clientSettings respondsToSelector:@selector(idleTimerDisabled)]) {
            BOOL idleDisabled = clientSettings.idleTimerDisabled;
            if (self.guestIdleTimerDisabled != idleDisabled) {
                self.guestIdleTimerDisabled = idleDisabled;
                [LCMultitaskSceneViewController refreshHostIdleTimerState];
            }
        }

        // 3. 状态栏、Home 指示条与系统边缘手势防误触
        BOOL appearanceChanged = NO;
        if ([clientSettings respondsToSelector:@selector(statusBarHidden)]) {
            BOOL hidden = clientSettings.statusBarHidden;
            if (self.guestStatusBarHidden != hidden) {
                self.guestStatusBarHidden = hidden;
                appearanceChanged = YES;
            }
        }
        if ([clientSettings respondsToSelector:@selector(statusBarStyle)]) {
            UIStatusBarStyle style = (UIStatusBarStyle)clientSettings.statusBarStyle;
            if (self.guestStatusBarStyle != style) {
                self.guestStatusBarStyle = style;
                appearanceChanged = YES;
            }
        }
        if ([clientSettings respondsToSelector:@selector(homeIndicatorAutoHidden)]) {
            BOOL autoHidden = clientSettings.homeIndicatorAutoHidden;
            if (self.guestHomeIndicatorAutoHidden != autoHidden) {
                self.guestHomeIndicatorAutoHidden = autoHidden;
                appearanceChanged = YES;
            }
        }
        if ([clientSettings respondsToSelector:@selector(screenEdgesDeferringSystemGestures)]) {
            UIRectEdge edges = clientSettings.screenEdgesDeferringSystemGestures;
            if (self.guestScreenEdgesDeferringSystemGestures != edges) {
                self.guestScreenEdgesDeferringSystemGestures = edges;
                appearanceChanged = YES;
            }
        }

        if (appearanceChanged && [self.delegate respondsToSelector:@selector(appSceneVCDidUpdateSystemAppearance:)]) {
            [self.delegate appSceneVCDidUpdateSystemAppearance:self];
        }
    };

    if ([NSThread isMainThread]) {
        applyBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), applyBlock);
    }
}

- (void)scene:(GnoixPrivateFBScene *)scene didUpdateClientSettingsWithDiff:(id)clientSettingsDiff oldClientSettings:(id)oldClientSettings transitionContext:(id)transitionContext {
    (void)clientSettingsDiff;
    if (!self.isAppRunning || !scene) return;
    [self handleGuestClientSettingsUpdate:(GnoixPrivateSceneClientSettings *)scene.clientSettings
                        oldClientSettings:(GnoixPrivateSceneClientSettings *)oldClientSettings
                        transitionContext:transitionContext];
}

- (void)scene:(GnoixPrivateFBScene *)scene didUpdateClientSettingsWithDiff:(id)clientSettingsDiff transitionContext:(id)transitionContext {
    (void)clientSettingsDiff;
    if (!self.isAppRunning || !scene) return;
    [self handleGuestClientSettingsUpdate:(GnoixPrivateSceneClientSettings *)scene.clientSettings
                        oldClientSettings:nil
                        transitionContext:transitionContext];
}

- (void)scene:(GnoixPrivateFBScene *)scene didUpdateClientSettings:(id)update {
    (void)update;
    if (!self.isAppRunning || !scene) return;
    [self handleGuestClientSettingsUpdate:(GnoixPrivateSceneClientSettings *)scene.clientSettings
                        oldClientSettings:nil
                        transitionContext:nil];
}

- (void)scene:(GnoixPrivateFBScene *)scene didApplyUpdateWithContext:(id)context {
    (void)scene;
    (void)context;
    // 注意：didApplyUpdateWithContext 是宿主自身下发 settings 完成后的回执，
    // 绝不可在此处反调 handleGuestClientSettingsUpdate:，否则会与 updateSceneFrame 形成自我回调循环！
}

// MARK: - 动态调整分辨率 / 前后台 / URL / 终止

- (void)updateSettingsWithBlock:(void(^)(GnoixPrivateSceneSettings *settings))updateSettingsBlock {
    if (self.shouldIgnoreSceneUpdates) {
        return;
    }
    GnoixPrivateFBScene *scene = (GnoixPrivateFBScene *)self.presenter.scene;
    if (!self.usesHostingControllerAPI && self.contentView) {
        if ([scene respondsToSelector:@selector(updateSettingsWithBlock:)]) {
            [scene updateSettingsWithBlock:updateSettingsBlock];
        }
        return;
    }

    // iOS 18.0+ 官方对齐路径：_UISceneHostingController 原生依据 contentView.bounds 与 transform
    // 自动同步 frame、interfaceOrientation、safeAreaInsets 与跨进程旋转动画栅栏。
    // 绝不在每次布局/旋转时无谓复制 settings 或重复下发 wantsKeyboardFocus（会震荡客态响应链导致微信/企业微信崩溃）。
    if (self.contentView && self.usesHostingControllerAPI) {
        [self layoutContentViewForBounds:self.view.bounds];
        if (scene && [scene respondsToSelector:@selector(updateSettingsWithBlock:)]) {
            BOOL targetForeground = !self.isSuspendedToBackground;
            BOOL targetStatusBarDisabled = !self.isNativeWindow || self.hideStatusBarInFullscreen;
            BOOL peerLocked = self.isPeerOrientationLocked;
            UIInterfaceOrientation lockedOrient = peerLocked ? self.guestPreferredOrientation : UIInterfaceOrientationUnknown;

            BOOL needsSync = !self.hasSyncedHostingSettingsOnce ||
                             targetForeground != self.lastSyncedHostingForeground ||
                             targetStatusBarDisabled != self.lastSyncedHostingStatusBarDisabled ||
                             peerLocked != self.lastSyncedHostingPeerLocked ||
                             (peerLocked && lockedOrient != self.lastSyncedHostingLockedOrientation);
            if (needsSync) {
                self.hasSyncedHostingSettingsOnce = YES;
                self.lastSyncedHostingForeground = targetForeground;
                self.lastSyncedHostingStatusBarDisabled = targetStatusBarDisabled;
                self.lastSyncedHostingPeerLocked = peerLocked;
                self.lastSyncedHostingLockedOrientation = lockedOrient;
                [scene updateSettingsWithBlock:^(GnoixPrivateSceneSettings *liveSettings) {
                    if ([liveSettings respondsToSelector:@selector(setForeground:)]) {
                        liveSettings.foreground = targetForeground;
                    }
                    if ([liveSettings respondsToSelector:@selector(setDeactivationReasons:)]) {
                        liveSettings.deactivationReasons = targetForeground ? 0 : 1;
                    }
                    if ([liveSettings respondsToSelector:@selector(setStatusBarDisabled:)]) {
                        liveSettings.statusBarDisabled = targetStatusBarDisabled;
                    }
                    if (peerLocked && lockedOrient != UIInterfaceOrientationUnknown &&
                        [liveSettings respondsToSelector:@selector(setInterfaceOrientation:)]) {
                        liveSettings.interfaceOrientation = lockedOrient;
                    }
                }];
            }
        }
        return;
    }

    id baseSettings = [scene respondsToSelector:@selector(settings)] ? [scene.settings mutableCopy] : nil;
    if (!baseSettings) {
        Class settingsCls = NSClassFromString(@"UIMutableApplicationSceneSettings") ?: NSClassFromString(@"FBSMutableSceneSettings");
        baseSettings = settingsCls ? [[((Class)settingsCls) alloc] init] : nil;
    }
    if (updateSettingsBlock && baseSettings) {
        updateSettingsBlock(baseSettings);
    }

    if (self.contentView) {
        self.contentView.frame = self.view.bounds;
    } else {
        CGRect frame = CGRectZero;
        if ([baseSettings respondsToSelector:@selector(frame)]) {
            frame = [baseSettings frame];
        }
        if (CGRectIsEmpty(frame)) {
            frame = self.view.bounds;
        }
        self.view.frame = frame;
    }

    if (scene && [scene respondsToSelector:@selector(updateSettingsWithBlock:)]) {
        if (updateSettingsBlock) {
            [scene updateSettingsWithBlock:^(GnoixPrivateSceneSettings *liveSettings) {
                updateSettingsBlock(liveSettings);
            }];
        }
    }
}

- (void)restoreFromPictureInPicture {
    self.shouldIgnoreSceneUpdates = NO;
    self.shouldSkipDebounceOnce = YES;
    self.lastAppliedLogicalBounds = CGRectZero;
    if (self.contentView) {
        if (self.contentView.superview != self.view) {
            [self.view addSubview:self.contentView];
        }
        [self.view bringSubviewToFront:self.contentView];
        self.contentView.hidden = NO;
        self.contentView.alpha = 1.0;
        self.contentView.transform = CGAffineTransformIdentity;
        self.contentView.frame = self.view.bounds;
    }
    if (self.presenter && [self.presenter respondsToSelector:@selector(activate)]) {
        [self.presenter activate];
    }
    [self.view setNeedsLayout];
    [self layoutContentViewForBounds:self.view.bounds];
    [self updateSceneFrameWithDebounce:NO];
}

- (void)updateSceneFrame {
    [self updateSceneFrameWithDebounce:!self.shouldSkipDebounceOnce];
}

- (void)updateSceneFrameWithDebounce:(BOOL)debounce {
    if (self.shouldIgnoreSceneUpdates || !self.isSceneReady || !self.presenter.scene) return;

    BOOL forceUpdate = NO;
    if (self.shouldSkipDebounceOnce) {
        self.shouldSkipDebounceOnce = NO;
        debounce = NO;
        forceUpdate = YES;
    }

    NSUInteger token = ++self.resizeDebounceToken;
    __weak typeof(self) weakSelf = self;
    dispatch_block_t applyBlock = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.resizeDebounceToken != token || strongSelf.shouldIgnoreSceneUpdates) return;
        GnoixPrivateFBScene *scene = (GnoixPrivateFBScene *)strongSelf.presenter.scene;
        if (!scene) return;

        [strongSelf layoutContentViewForBounds:strongSelf.view.bounds];

        UIInterfaceOrientation orientation = [strongSelf effectiveSceneOrientation];
        CGRect targetFrame = [strongSelf logicalSceneFrameForOrientation:orientation];
        CGFloat currentScale = MIN(MAX(strongSelf.scaleRatio, 0.5), 2.0);
        BOOL targetStatusBarDisabled = strongSelf.isNativeWindow && strongSelf.hideStatusBarInFullscreen;
        CGSize currentHostSize = strongSelf.view.bounds.size;
        BOOL hostSizeChanged = !CGSizeEqualToSize(currentHostSize, strongSelf.lastAppliedHostViewSize);
        UIScreen *activeScreen = strongSelf.view.window.windowScene.screen ?: UIScreen.mainScreen;
        id currentDisplayConfig = [activeScreen respondsToSelector:@selector(displayConfiguration)] ? activeScreen.displayConfiguration : nil;
        BOOL displayConfigChanged = (currentDisplayConfig != nil &&
                                     strongSelf.lastAppliedDisplayConfiguration != nil &&
                                     ![currentDisplayConfig isEqual:strongSelf.lastAppliedDisplayConfiguration]);
        if (!forceUpdate &&
            !hostSizeChanged &&
            !displayConfigChanged &&
            CGRectEqualToRect(targetFrame, strongSelf.lastAppliedLogicalBounds) &&
            fabs(currentScale - strongSelf.lastAppliedScaleRatio) < 0.001 &&
            orientation == strongSelf.lastAppliedOrientation &&
            targetStatusBarDisabled == strongSelf.lastAppliedStatusBarDisabled) {
            return;
        }

        [strongSelf updateSettingsWithBlock:^(GnoixPrivateSceneSettings *settings) {
            [strongSelf applyLayoutToMutableSettings:settings
                                interfaceOrientation:orientation
                                          foreground:!strongSelf.isSuspendedToBackground];
        }];
        strongSelf.lastAppliedLogicalBounds = targetFrame;
        strongSelf.lastAppliedHostViewSize = currentHostSize;
        strongSelf.lastAppliedScaleRatio = currentScale;
        strongSelf.lastAppliedOrientation = orientation;
        strongSelf.lastAppliedStatusBarDisabled = targetStatusBarDisabled;
        if (currentDisplayConfig) {
            strongSelf.lastAppliedDisplayConfiguration = currentDisplayConfig;
        }
    };

    if (debounce) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.03 * NSEC_PER_SEC)), dispatch_get_main_queue(), applyBlock);
    } else {
        applyBlock();
    }
}

- (void)handleStatusBarTapAction:(id)action {
    if (!action || !self.isAppRunning) return;
    GnoixPrivateFBScene *scene = (GnoixPrivateFBScene *)self.presenter.scene;
    if (!scene) return;
    SEL updateTransSel = NSSelectorFromString(@"updateSettingsWithTransitionBlock:");
    if ([scene respondsToSelector:updateTransSel]) {
        id (^block)(id) = ^id(id settings) {
            (void)settings;
            Class ctxCls = NSClassFromString(@"UIApplicationSceneTransitionContext");
            if (!ctxCls) return nil;
            GnoixPrivateTransitionContext *context = [[((Class)ctxCls) alloc] init];
            if ([context respondsToSelector:@selector(setActions:)]) {
                context.actions = [NSSet setWithObject:action];
            }
            return context;
        };
        ((void (*)(id, SEL, id))objc_msgSend)(scene, updateTransSel, block);
    }
}

- (void)resetKeyboardFocusRequestFlag {
    self.didRequestKeyboardFocus = NO;
}

- (void)requestKeyboardFocus {
    GnoixPrivateFBScene *scene = (GnoixPrivateFBScene *)self.presenter.scene;
    if (!scene) return;
    // 幂等保护：同一场景只需下发一次键盘焦点请求。
    // 每次触摸都重复 updateSettingsWithBlock 会让客态 UI 在一次手势中被反复重建，
    // 企业微信/微信这类重度依赖 keyWindow 与 responder chain 的 App 会直接闪退。
    if (self.didRequestKeyboardFocus) return;
    self.didRequestKeyboardFocus = YES;
    if ([scene respondsToSelector:@selector(updateSettingsWithBlock:)]) {
        [scene updateSettingsWithBlock:^(GnoixPrivateSceneSettings *settings) {
            SEL wantsKbSel = NSSelectorFromString(@"setWantsKeyboardFocus:");
            if ([settings respondsToSelector:wantsKbSel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(settings, wantsKbSel, YES);
            }
            SEL ownKbSel = NSSelectorFromString(@"setPrefersProcessCanOwnKeyboardFocus:");
            if ([settings respondsToSelector:ownKbSel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(settings, ownKbSel, YES);
            }
        }];
    }
}

- (NSString *)multitaskControlKey {
    NSString *raw = self.dataUUID.length > 0 ? self.dataUUID : (self.bundleId.length > 0 ? self.bundleId : @"default");
    return [raw stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
}

- (NSString *)multitaskControlStateFilePath {
    if (self.lcHomePath.length == 0) return nil;
    NSString *dir = [[self.lcHomePath stringByAppendingPathComponent:@"Documents"] stringByAppendingPathComponent:@"MultitaskControl"];
    return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.state", [self multitaskControlKey]]];
}

- (NSString *)multitaskControlSysCtrlFilePath {
    if (self.lcHomePath.length == 0) return nil;
    NSString *dir = [[self.lcHomePath stringByAppendingPathComponent:@"Documents"] stringByAppendingPathComponent:@"MultitaskControl"];
    return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.sysctrl", [self multitaskControlKey]]];
}

- (NSString *)multitaskControlOrientationFilePath {
    if (self.lcHomePath.length == 0) return nil;
    NSString *dir = [[self.lcHomePath stringByAppendingPathComponent:@"Documents"] stringByAppendingPathComponent:@"MultitaskControl"];
    return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.orientation", [self multitaskControlKey]]];
}

- (void)lockOrientationForPeerSession {
    [self forceLockOrientationForPeerSession];
}

/// 强制把非驱动子进程锁到竖屏（即使它的客态刚刚上报过横屏）：
/// 屏幕上同一时刻只允许一个子进程占用横屏全屏，其它子进程必须保持竖屏。
- (void)forceLockOrientationForPeerSession {
    if (self.isLandscapeOnlyApp) return;
    _isPeerOrientationLocked = YES;
    _isManualLandscapeForced = NO;
    _ignoreInducedLandscapeUntil = 0;
    self.guestPreferredOrientation = UIInterfaceOrientationPortrait;
    [self updateSceneFrameWithDebounce:NO];
    NSLog(@"[Multitask] 🔒 子进程方向锁: app=%@ 强制锁定竖屏 (其它子进程进入横屏全屏)", self.bundleId);
}

- (void)lockOrientationToPortraitForPeerSession {
    [self forceLockOrientationForPeerSession];
}

- (void)unlockOrientationFromPeerSession {
    if (!_isPeerOrientationLocked) return;
    _isPeerOrientationLocked = NO;
    // 先显式锁到竖屏，避免宿主转屏动画尚未完成时 Unknown 回退读到旧的横屏方向
    self.guestPreferredOrientation = UIInterfaceOrientationPortrait;
    _ignoreInducedLandscapeUntil = CACurrentMediaTime() + 1.2;
    [self updateSceneFrameWithDebounce:NO];
    NSLog(@"[Multitask] 🔓 子进程方向锁已解除: app=%@ (宽限 1.2s 忽略迟到的横屏上报)", self.bundleId);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.isPeerOrientationLocked) return;
        if (strongSelf.guestPreferredOrientation == UIInterfaceOrientationPortrait &&
            CACurrentMediaTime() >= strongSelf.ignoreInducedLandscapeUntil) {
            strongSelf.guestPreferredOrientation = UIInterfaceOrientationUnknown;
            [strongSelf updateSceneFrameWithDebounce:YES];
            NSLog(@"[Multitask] 🔓 宽限结束，子进程恢复跟随宿主方向: app=%@", strongSelf.bundleId);
        }
    });
}

- (void)beginManualLandscapeForced:(UIInterfaceOrientation)orientation {
    if (!UIInterfaceOrientationIsLandscape(orientation)) {
        orientation = UIInterfaceOrientationLandscapeRight;
    }
    _isManualLandscapeForced = YES;
    _isPeerOrientationLocked = NO;
    _ignoreInducedLandscapeUntil = 0;
    self.guestPreferredOrientation = orientation;
    [self updateSceneFrameWithDebounce:NO];
    NSLog(@"[Multitask] 📐 手动强制横屏锁定: app=%@ orientation=%ld", self.bundleId, (long)orientation);
}

- (void)endManualLandscapeForced {
    if (!_isManualLandscapeForced) return;
    _isManualLandscapeForced = NO;
    NSLog(@"[Multitask] 📐 已解除手动强制横屏: app=%@", self.bundleId);
}

- (void)resetGuestPreferredOrientation:(UIInterfaceOrientation)orientation {
    _isPeerOrientationLocked = NO;
    if (!UIInterfaceOrientationIsLandscape(orientation)) {
        _isManualLandscapeForced = NO;
    }
    UIInterfaceOrientation previousOrientation = self.guestPreferredOrientation;
    if (orientation == UIInterfaceOrientationPortrait && UIInterfaceOrientationIsLandscape(previousOrientation)) {
        // 仅在真正从「横屏」退回「竖屏」时设立 0.6 秒防回弹宽限期；
        // 若原本就是竖屏，绝不设立宽限期，防止误伤客态随后的正常转横屏请求！
        _ignoreInducedLandscapeUntil = CACurrentMediaTime() + 0.6;
    } else if (UIInterfaceOrientationIsLandscape(orientation)) {
        _ignoreInducedLandscapeUntil = 0;
    }
    self.guestPreferredOrientation = orientation;
    (void)previousOrientation;
}

- (void)handleGuestDarwinSystemControlNotification {
    if (!self.isAppRunning || self.isAppTerminationCleanUpCalled) return;
    // 方向请求使用独立文件，可能不存在 sysctrl 文件，必须优先消费。
    [self handleGuestOrientationRequestFileIfNeeded];
    NSString *path = [self multitaskControlSysCtrlFilePath];
    if (path.length == 0) return;
    NSDictionary *payload = [NSDictionary dictionaryWithContentsOfFile:path];
    if (![payload isKindOfClass:[NSDictionary class]]) return;

    NSNumber *brightnessNum = payload[@"brightness"];
    if ([brightnessNum isKindOfClass:[NSNumber class]] && !self.isSuspendedToBackground) {
        CGFloat targetBrightness = (CGFloat)[brightnessNum doubleValue];
        // 核心安全保护：最低保留 0.05 亮度，严禁将宿主屏幕亮度置为 0 导致完全黑屏
        if (targetBrightness >= 0.05 && targetBrightness <= 1.0) {
            if (fabs(UIScreen.mainScreen.brightness - targetBrightness) > 0.001 || fabs(self.lastAppliedClientBrightness - targetBrightness) > 0.001) {
                self.lastAppliedClientBrightness = targetBrightness;
                UIScreen.mainScreen.brightness = targetBrightness;
            }
        }
    }

    NSNumber *volumeNum = payload[@"volume"];
    if ([volumeNum isKindOfClass:[NSNumber class]] && !self.isSuspendedToBackground) {
        float targetVolume = MIN(MAX([volumeNum floatValue], 0.0f), 1.0f);
        lcm_setHostSystemVolume(targetVolume);
    }

    NSNumber *idleNum = payload[@"idleTimerDisabled"];
    if ([idleNum isKindOfClass:[NSNumber class]]) {
        BOOL disabled = [idleNum boolValue];
        if (self.guestReportedIdleTimerDisabled != disabled) {
            self.guestReportedIdleTimerDisabled = disabled;
            [LCMultitaskSceneViewController refreshHostIdleTimerState];
        }
    }

    NSString *openURLString = payload[@"openURL"];
    NSNumber *openURLTimestampNum = payload[@"openURLTimestamp"];
    if ([openURLString isKindOfClass:[NSString class]] && openURLString.length > 0 &&
        [openURLTimestampNum isKindOfClass:[NSNumber class]]) {
        double ts = [openURLTimestampNum doubleValue];
        if (ts > self.lastHandledOpenURLTimestamp + 0.0001) {
            self.lastHandledOpenURLTimestamp = ts;
            NSURL *targetURL = [NSURL URLWithString:openURLString];
            if (targetURL) {
                [UIApplication.sharedApplication openURL:targetURL options:@{} completionHandler:nil];
            }
        }
    }

}

- (void)handleGuestOrientationRequestFileIfNeeded {
    if (!self.isAppRunning || self.isAppTerminationCleanUpCalled) return;
    NSString *path = [self multitaskControlOrientationFilePath];
    if (path.length == 0) return;
    NSDictionary *payload = [NSDictionary dictionaryWithContentsOfFile:path];
    if (![payload isKindOfClass:[NSDictionary class]]) return;
    // 请求文件即消费即删，避免同一条请求在后续通知/回前台时重复触发。
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];

    NSNumber *orientationNum = payload[@"orientation"];
    NSNumber *timestampNum = payload[@"timestamp"];
    if (![orientationNum isKindOfClass:[NSNumber class]] ||
        ![timestampNum isKindOfClass:[NSNumber class]]) return;
    double ts = [timestampNum doubleValue];
    if (ts <= self.lastHandledGuestOrientationTimestamp + 0.0001) return;
    self.lastHandledGuestOrientationTimestamp = ts;

    UIInterfaceOrientation orientation = (UIInterfaceOrientation)[orientationNum integerValue];
    if (orientation != UIInterfaceOrientationPortrait &&
        orientation != UIInterfaceOrientationPortraitUpsideDown &&
        orientation != UIInterfaceOrientationLandscapeLeft &&
        orientation != UIInterfaceOrientationLandscapeRight) return;

    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
        NSLog(@"[Multitask] ⏭️ 宿主非活跃，丢弃客态转屏请求: app=%@ orientation=%ld",
              self.bundleId, (long)orientation);
        return;
    }

    NSString *source = [payload[@"source"] isKindOfClass:[NSString class]] ? payload[@"source"] : @"guest";
    NSLog(@"[Multitask] 🧭 收到客态转屏请求: app=%@ orientation=%ld source=%@",
          self.bundleId, (long)orientation, source);
    if ([self.delegate respondsToSelector:@selector(appSceneVC:didRequestInterfaceOrientation:)]) {
        [self.delegate appSceneVC:self didRequestInterfaceOrientation:orientation];
    }
}

- (void)writeCooperativeControlStateCode:(NSString *)code {
    NSString *path = [self multitaskControlStateFilePath];
    if (path.length == 0 || code.length == 0) return;
    NSString *dir = [path stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    [code writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSString *notifyName = [NSString stringWithFormat:@"cn.oily.gnoix.multitask.state.%@", [self multitaskControlKey]];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)notifyName,
                                         NULL,
                                         NULL,
                                         true);
}

- (void)writeCooperativePauseState:(BOOL)paused {
    [self writeCooperativeControlStateCode:(paused ? @"1" : @"0")];
}

- (void)removeCooperativePauseStateFile {
    NSString *path = [self multitaskControlStateFilePath];
    if (path.length > 0) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
    NSString *sysCtrlPath = [self multitaskControlSysCtrlFilePath];
    if (sysCtrlPath.length > 0) {
        [[NSFileManager defaultManager] removeItemAtPath:sysCtrlPath error:nil];
    }
    NSString *orientationPath = [self multitaskControlOrientationFilePath];
    if (orientationPath.length > 0) {
        [[NSFileManager defaultManager] removeItemAtPath:orientationPath error:nil];
    }
}

- (void)setSceneForeground:(BOOL)foreground {
    BOOL paused = !foreground;
    self.isSuspendedToBackground = paused;
    // 保持 FBScene/UIScenePresenter 始终处于激活连接态，避免 RunningBoard 断连杀死扩展；
    if (self.presenter && [self.presenter respondsToSelector:@selector(activate)]) {
        [self.presenter activate];
    }

    // 关键修复：不管是 iOS 18+ 还是 iOS 17，均严格向 FBScene 同步真实 foreground 状态与去激活原因；
    // 彻底解决最小化且未开启后台保活时，因未下发 foreground=NO 导致客态应用误以为在前台全速运行并在后台偷跑播放声音的严重缺陷！
    GnoixPrivateFBScene *scene = (GnoixPrivateFBScene *)self.presenter.scene;
    if (scene && [scene respondsToSelector:@selector(updateSettingsWithBlock:)]) {
        [scene updateSettingsWithBlock:^(GnoixPrivateSceneSettings *settings) {
            if ([settings respondsToSelector:@selector(setForeground:)]) {
                settings.foreground = foreground;
            }
            if ([settings respondsToSelector:@selector(setDeactivationReasons:)]) {
                settings.deactivationReasons = foreground ? 0 : 1;
            }
        }];
    }
    [self writeCooperativePauseState:paused];
    [LCMultitaskSceneViewController refreshHostIdleTimerState];
    NSLog(@"[Multitask] 协同切换运行状态: app=%@, dataUUID=%@, foreground=%@, paused=%@",
          self.bundleId, self.dataUUID, foreground ? @"YES" : @"NO", paused ? @"YES" : @"NO");
}

- (void)setSceneSwitcherDeactivated:(BOOL)deactivated {
    if (self.isSuspendedToBackground) return;
    if (self.presenter && [self.presenter respondsToSelector:@selector(activate)]) {
        [self.presenter activate];
    }
    GnoixPrivateFBScene *scene = (GnoixPrivateFBScene *)self.presenter.scene;
    if (scene && [scene respondsToSelector:@selector(updateSettingsWithBlock:)]) {
        [scene updateSettingsWithBlock:^(GnoixPrivateSceneSettings *settings) {
            if ([settings respondsToSelector:@selector(setForeground:)]) {
                settings.foreground = YES;
            }
            if ([settings respondsToSelector:@selector(setDeactivationReasons:)]) {
                // UIApplicationSceneDeactivationReasonAppSwitcher (1 << 5) | systemGestures (1 << 0)
                // 与系统 iPhone 后台切换器一致：触发 WillResignActive 暂停媒体，但保持 foreground=YES 不丢弃画面帧缓冲
                settings.deactivationReasons = deactivated ? ((1 << 5) | 1) : 0;
            }
        }];
    }
    [self writeCooperativePauseState:deactivated];
}

- (void)openURLScheme:(NSString *)urlString {
    if (urlString.length == 0) return;
    if (!self.isSceneReady || !self.presenter.scene) {
        self.pendingOpenURLString = [urlString copy];
        NSLog(@"[Multitask] ⏳ 场景尚未就绪，已缓存待投递 URL: %@", urlString);
        return;
    }
    [self openURLSchemeNow:urlString];
}

- (void)openURLSchemeNow:(NSString *)urlString {
    if (urlString.length == 0 || !self.presenter.scene) return;
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return;
    NSLog(@"[Multitask] 🔗 向客态场景投递 URL: %@", urlString);

    Class ctxCls = NSClassFromString(@"UIApplicationSceneTransitionContext");
    Class actionCls = NSClassFromString(@"UIOpenURLAction");
    if (!ctxCls || !actionCls) return;

    GnoixPrivateFBScene *scene = (GnoixPrivateFBScene *)self.presenter.scene;
    if ([scene respondsToSelector:@selector(updateSettingsWithBlock:)]) {
        [scene updateSettingsWithBlock:^(GnoixPrivateSceneSettings *settings) {
            if ([settings respondsToSelector:@selector(setForeground:)]) {
                settings.foreground = YES;
            }
        }];
    }

    GnoixPrivateTransitionContext *ctx = [[((Class)ctxCls) alloc] init];
    if ([ctx respondsToSelector:@selector(setPayload:)]) {
        ctx.payload = @{UIApplicationLaunchOptionsURLKey: urlString};
    }
    GnoixPrivateOpenURLAction *action = [[((Class)actionCls) alloc] initWithURL:url];
    if (action && [ctx respondsToSelector:@selector(setActions:)]) {
        ctx.actions = [NSSet setWithObject:action];
    }
    id base = scene.settings ?: self.sceneSettings;
    GnoixPrivateSceneSettings *current = [base respondsToSelector:@selector(mutableCopy)] ? [base mutableCopy] : nil;
    if (current && [scene respondsToSelector:@selector(updateSettings:withTransitionContext:completion:)]) {
        [scene updateSettings:current withTransitionContext:ctx completion:nil];
    }
}

- (void)flushPendingOpenURLIfNeeded {
    if (self.pendingOpenURLString.length == 0 || !self.isSceneReady || !self.presenter.scene) return;
    NSString *urlString = [self.pendingOpenURLString copy];
    self.pendingOpenURLString = nil;
    __weak typeof(self) weakSelf = self;
    // 给 LiveProcess 子进程刚完成场景初始化后的 guest UIApplication 一点启动时间，避免首批 UIScene action 被吞
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.isAppRunning || strongSelf.isAppTerminationCleanUpCalled) return;
        if (!strongSelf.isSceneReady || !strongSelf.presenter.scene) {
            strongSelf.pendingOpenURLString = urlString;
            return;
        }
        NSLog(@"[Multitask] 📨 场景就绪补投递缓存 URL: %@", urlString);
        [strongSelf openURLSchemeNow:urlString];
    });
}

- (void)terminate {
    self.isUserClosing = YES;
    NSLog(@"[Multitask] ⏹️ 用户主动终止多任务会话: bundleId=%@, pid=%d", self.bundleId, self.pid);
    if (self.isAppRunning && self.extension) {
        self.isAppRunning = NO;
        [self.extension _kill:SIGTERM];
        GnoixPrivateNSExtension *ext = self.extension;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [ext _kill:SIGKILL];
        });
    }
    [self appTerminationCleanUp];
}

- (void)hostAppDidEnterBackground:(NSNotification *)note {
    (void)note;
    if (!self.isAppRunning) return;
    // 画中画 (PiP) 激活期间禁止写入协同暂停，保持画中画持续流畅渲染
    if (self.shouldIgnoreSceneUpdates) return;
    // 用户手动最小化且未开启后台保活 -> "1" 完全挂起；
    // 宿主切到后台/息屏 -> "2" 仅冻结 CADisplayLink GPU 帧循环，保留 .playback 后台音频 (如 Kumone)
    BOOL shouldPause = (self.isSuspendedToBackground && !self.keepAliveInBackground);
    if (shouldPause) {
        [self writeCooperativeControlStateCode:@"1"];
        GnoixPrivateFBScene *scene = (GnoixPrivateFBScene *)self.presenter.scene;
        if (scene && [scene respondsToSelector:@selector(updateSettingsWithBlock:)]) {
            [scene updateSettingsWithBlock:^(GnoixPrivateSceneSettings *settings) {
                if ([settings respondsToSelector:@selector(setForeground:)]) {
                    settings.foreground = NO;
                }
                if ([settings respondsToSelector:@selector(setDeactivationReasons:)]) {
                    settings.deactivationReasons = 1;
                }
            }];
        }
    } else {
        [self writeCooperativeControlStateCode:@"2"];
    }
    [LCMultitaskSceneViewController refreshHostIdleTimerState];
}

- (void)hostAppWillEnterForeground:(NSNotification *)note {
    (void)note;
    if (!self.isAppRunning) return;
    // 防误横屏：仅当宿主真正从后台切回前台且客态处于竖屏时，开启 0.6s 的 clientSettings 宽限期
    if (!self.isLandscapeOnlyApp &&
        !UIInterfaceOrientationIsLandscape(self.lastAppliedOrientation) &&
        !UIInterfaceOrientationIsLandscape(self.guestPreferredOrientation)) {
        self.ignoreInducedLandscapeUntil = MAX(self.ignoreInducedLandscapeUntil, CACurrentMediaTime() + 0.6);
    }
    BOOL shouldPause = self.isSuspendedToBackground && !self.keepAliveInBackground;
    [self writeCooperativeControlStateCode:(shouldPause ? @"1" : @"0")];
    if (!shouldPause && self.presenter && [self.presenter respondsToSelector:@selector(activate)]) {
        [self.presenter activate];
    }
}

- (void)hostAppDidBecomeActive:(NSNotification *)note {
    (void)note;
    if (!self.isAppRunning) return;
    // 注意：DidBecomeActive 在权限弹窗关闭、控制中心收起、扩展拉起时均会触发，
    // 绝不可在此处无条件设置 ignoreInducedLandscapeUntil，否则会误拦截客态正常的横屏请求！
    // 宿主回到前台时，恢复子进程（若用户手动最小化且未开后台保活则继续保持暂停）
    BOOL shouldPause = self.isSuspendedToBackground && !self.keepAliveInBackground;
    [self writeCooperativeControlStateCode:(shouldPause ? @"1" : @"0")];
    if (!shouldPause) {
        if (self.presenter && [self.presenter respondsToSelector:@selector(activate)]) {
            [self.presenter activate];
        }
        if (self.usesHostingControllerAPI) {
            GnoixPrivateFBScene *scene = (GnoixPrivateFBScene *)self.presenter.scene;
            if (scene && [scene respondsToSelector:@selector(updateSettingsWithBlock:)]) {
                [scene updateSettingsWithBlock:^(GnoixPrivateSceneSettings *settings) {
                    if ([settings respondsToSelector:@selector(setForeground:)]) {
                        settings.foreground = YES;
                    }
                    if ([settings respondsToSelector:@selector(setDeactivationReasons:)]) {
                        settings.deactivationReasons = 0;
                    }
                }];
            }
        }
        if (!self.shouldIgnoreSceneUpdates) {
            self.shouldSkipDebounceOnce = YES;
            [self updateSceneFrameWithDebounce:NO];
        }
    }
    [LCMultitaskSceneViewController refreshHostIdleTimerState];
}

- (void)appTerminationCleanUp {
    if (self.isAppTerminationCleanUpCalled) return;
    self.isAppTerminationCleanUpCalled = YES;
    if (self.pid > 0) {
        Class jitBridge = NSClassFromString(@"GnoixMultitaskJITBridge");
        SEL stopSel = NSSelectorFromString(@"stopTXMDebuggerForPID:");
        if (jitBridge && [jitBridge respondsToSelector:stopSel]) {
            void (*stopFn)(id, SEL, pid_t) = (void (*)(id, SEL, pid_t))objc_msgSend;
            stopFn(jitBridge, stopSel, self.pid);
        }
    }
    lcm_unregisterObserverPointer((__bridge void *)self);
    if (gLCMActiveStatusBarTargetVC == self) {
        gLCMActiveStatusBarTargetVC = nil;
    }
    self.isAppRunning = NO;
    self.isSceneReady = NO;
    self.guestIdleTimerDisabled = NO;
    self.guestReportedIdleTimerDisabled = NO;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    NSString *controlKey = [self multitaskControlKey];
    NSString *sysCtrlNotifyName = [NSString stringWithFormat:@"cn.oily.gnoix.multitask.sysctrl.%@", controlKey];
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                       (__bridge const void *)self,
                                       (__bridge CFStringRef)sysCtrlNotifyName,
                                       NULL);

    [LCMultitaskSceneViewController refreshHostIdleTimerState];

    NSTimeInterval lifespan = (self.launchStartTime > 0) ? (CACurrentMediaTime() - self.launchStartTime) : 999.0;
    if (lifespan < 2.0 && !self.isUserClosing) {
        NSString *docsPath = [self.lcHomePath stringByAppendingPathComponent:@"Documents"];
        NSString *crashPath = [docsPath stringByAppendingPathComponent:@"GnoixLiveProcessCrash.txt"];
        NSString *crashTrace = [NSString stringWithContentsOfFile:crashPath encoding:NSUTF8StringEncoding error:nil];
        if (crashTrace.length > 0) {
            NSLog(@"[Multitask] ⚠️ 子进程在 %.2fs 秒退，黑匣子堆栈开始:", lifespan);
            for (NSString *line in [crashTrace componentsSeparatedByString:@"\n"]) {
                // 使用 Multitask 标签，确保 SystemLogManager 的控制台过滤会保留完整堆栈并进入导出日志
                if (line.length > 0) NSLog(@"[Multitask] [LP-Crash] %@", line);
            }
        } else {
            NSLog(@"[Multitask] ⚠️ Gnoix Process 子进程在拉起后仅 %.2f 秒内秒退，且未生成崩溃黑匣子", lifespan);
        }
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [self stopProcessMonitor];
        [self unregisterSettingsDiffObserver];
        GnoixPrivateFBScene *observed = self.observedScene;
        if (observed && [observed respondsToSelector:@selector(removeObserver:)]) {
            [observed removeObserver:self];
        }
        self.observedScene = nil;
        [self removeCooperativePauseStateFile];
        [LCMultitaskSceneViewController refreshHostIdleTimerState];

        if (self.sceneID.length > 0) {
            Class sceneMgrCls = NSClassFromString(@"FBSceneManager");
            if (sceneMgrCls) {
                [[((Class)sceneMgrCls) sharedInstance] destroyScene:self.sceneID withTransitionContext:nil];
            }
        }
        if (self.usesHostingControllerAPI) {
            if (@available(iOS 17.0, *)) {
                [self.hostingController invalidate];
                [self.hostingController.sceneViewController removeFromParentViewController];
                self.hostingController = nil;
            }
        } else if (self.presenter) {
            [self.presenter deactivate];
            [self.presenter invalidate];
        }
        self.presenter = nil;
        if ([self.delegate respondsToSelector:@selector(appSceneVCAppDidExit:)]) {
            [self.delegate appSceneVCAppDidExit:self];
        }
    });
}

@end
