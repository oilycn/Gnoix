//
//  LCMachOHelper.m
//  Gnoix
//
//  LiveContainer 核心 Mach-O 头转换与动态库化工具实现 (纯动态解析 + 原生内建双引擎兜底)
//

#import "LCMachOHelper.h"
#import <mach-o/loader.h>
#import <mach-o/fat.h>
#import <mach-o/fixup-chains.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <dlfcn.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <signal.h>
#import <execinfo.h>
#import <pthread.h>

typedef void (^LCParseMachOCallback)(const char *path, struct mach_header_64 *header, int fd, void* filePtr);
typedef NSString * (*LCParseMachOFunc)(const char *path, bool readOnly, LCParseMachOCallback callback);
typedef int (*LCPatchExecSliceFunc)(const char *path, struct mach_header_64 *header, bool doInject);
typedef void (*LCPatchAddRPathFunc)(const char *path, struct mach_header_64 *header);
typedef void (*LCPatchAppBundleFixupARM64eSliceFunc)(NSURL *bundleURL);

static NSString *_currentGuestAppPath = nil;

extern void GnoixWriteContainerBootLog(NSString *message);

static void LCGuestLog(NSString *format, ...) {
#if DEBUG
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[LCGuest] %@", msg);
#endif
}

static void lc_patchQMUICompatibilityIfNeeded(void);

// MARK: - 系统 Bar 私有 KVC 兼容兜底 (仅针对 _UINavigationBarVisualProvider，严格对齐官方不污染 UIView/NSObject)

static void lc_installNavigationBarKVCShield(void) {
    lc_patchQMUICompatibilityIfNeeded();
}

static void lc_installGlobalPrivateKVCNets(void) {
    // 严禁全局替换 -[NSObject valueForUndefinedKey:]，避免阻断 UIKit / QMUI / 三方库内部 KVC @try/@catch 探测分支
}

static const void *kLCASIsAsyncTransactionContainerKey = &kLCASIsAsyncTransactionContainerKey;

static BOOL lc_as_isAsyncTransactionContainer(id self, SEL _cmd) {
    NSNumber *flag = objc_getAssociatedObject(self, kLCASIsAsyncTransactionContainerKey);
    return flag ? flag.boolValue : NO;
}

static void lc_as_setAsyncTransactionContainer(id self, SEL _cmd, BOOL flag) {
    objc_setAssociatedObject(self, kLCASIsAsyncTransactionContainerKey, @(flag), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static NSUInteger lc_as_asyncTransactionContainerState(id self, SEL _cmd) {
    return 0;
}

static void lc_as_cancelAsyncTransactions(id self, SEL _cmd) {
}

static const void *kLCASCurrentTransactionKey = &kLCASCurrentTransactionKey;
static const void *kLCASLayerTransactionsKey = &kLCASLayerTransactionsKey;

static id lc_as_currentAsyncTransaction(id self, SEL _cmd) {
    return objc_getAssociatedObject(self, kLCASCurrentTransactionKey);
}

static void lc_as_setCurrentAsyncTransaction(id self, SEL _cmd, id transaction) {
    objc_setAssociatedObject(self, kLCASCurrentTransactionKey, transaction, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static NSMutableSet *lc_as_asyncLayerTransactions(id self, SEL _cmd) {
    @synchronized (self) {
        NSMutableSet *transactions = objc_getAssociatedObject(self, kLCASLayerTransactionsKey);
        if (!transactions) {
            transactions = [NSMutableSet set];
            objc_setAssociatedObject(self, kLCASLayerTransactionsKey, transactions, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return transactions;
    }
}

static void lc_as_setAsyncLayerTransactions(id self, SEL _cmd, NSMutableSet *transactions) {
    @synchronized (self) {
        objc_setAssociatedObject(self, kLCASLayerTransactionsKey, transactions, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void lc_as_transactionContainerHook(id self, SEL _cmd, id transaction) {
}

static CALayer *lc_as_layerAsyncTransactionContainer(CALayer *self, SEL _cmd) {
    SEL isSel = @selector(asyncdisplaykit_isAsyncTransactionContainer);
    CALayer *container = self;
    while (container != nil) {
        if (((BOOL (*)(id, SEL))objc_msgSend)(container, isSel)) {
            return container;
        }
        container = container.superlayer;
    }
    return nil;
}

static CALayer *lc_as_layerParentTransactionContainer(CALayer *self, SEL _cmd) {
    SEL isSel = @selector(asyncdisplaykit_isAsyncTransactionContainer);
    CALayer *container = self.superlayer;
    while (container != nil) {
        if (((BOOL (*)(id, SEL))objc_msgSend)(container, isSel)) {
            return container;
        }
        container = container.superlayer;
    }
    return nil;
}

static BOOL lc_as_viewIsAsyncTransactionContainer(UIView *self, SEL _cmd) {
    return ((BOOL (*)(id, SEL))objc_msgSend)(self.layer, @selector(asyncdisplaykit_isAsyncTransactionContainer));
}

static void lc_as_viewSetAsyncTransactionContainer(UIView *self, SEL _cmd, BOOL flag) {
    ((void (*)(id, SEL, BOOL))objc_msgSend)(self.layer, @selector(asyncdisplaykit_setAsyncTransactionContainer:), flag);
}

static NSUInteger lc_as_viewAsyncTransactionContainerState(UIView *self, SEL _cmd) {
    return ((NSUInteger (*)(id, SEL))objc_msgSend)(self.layer, @selector(asyncdisplaykit_asyncTransactionContainerState));
}

static void lc_as_viewCancelAsyncTransactions(UIView *self, SEL _cmd) {
    ((void (*)(id, SEL))objc_msgSend)(self.layer, @selector(asyncdisplaykit_cancelAsyncTransactions));
}

static id lc_as_viewCurrentAsyncTransaction(UIView *self, SEL _cmd) {
    return ((id (*)(id, SEL))objc_msgSend)(self.layer, @selector(asyncdisplaykit_currentAsyncTransaction));
}

static void lc_as_viewSetCurrentAsyncTransaction(UIView *self, SEL _cmd, id transaction) {
    ((void (*)(id, SEL, id))objc_msgSend)(self.layer, @selector(asyncdisplaykit_setCurrentAsyncTransaction:), transaction);
}

static id lc_as_dynamicStub(id self, SEL _cmd) {
    return nil;
}

static BOOL lc_as_resolveInstanceMethod(Class cls, SEL _cmd, SEL selector) {
    NSString *name = NSStringFromSelector(selector);
    if (![name hasPrefix:@"asyncdisplaykit_"]) {
        return NO;
    }
    NSInteger colonCount = (NSInteger)[[name componentsSeparatedByString:@":"] count] - 1;
    NSMutableString *types = [NSMutableString stringWithString:(colonCount == 0 ? @"@@:" : @"v@:")];
    for (NSInteger i = 0; i < colonCount; i++) {
        [types appendString:@"@"];
    }
    class_addMethod(cls, selector, (IMP)lc_as_dynamicStub, types.UTF8String);
    LCGuestLog(@"🛡️ 动态补齐 AsyncDisplayKit 选择器: -[%@ %@]", NSStringFromClass(cls), name);
    return YES;
}

static void lc_addMethodIfMissing(Class cls, NSString *selectorName, IMP imp, const char *types) {
    if (!cls) return;
    SEL selector = NSSelectorFromString(selectorName);
    if (class_getInstanceMethod(cls, selector)) return;
    class_addMethod(cls, selector, imp, types);
}

// MARK: - 导航交互转场私有选择器兼容（「左滑返回」类插件）
// 插件会 hook _UINavigationInteractiveTransition 并调用 screenEdgePanGestureRecognizer，
// iOS 26/27 上该 selector 已移除 → unrecognized selector 直接把客态带崩。
static id lc_navTransitionEdgePan(id self, SEL _cmd) {
    NSArray<NSString *> *keys = @[
        @"_screenEdgePanGestureRecognizer",
        @"screenEdgePanGestureRecognizer",
        @"_gestureRecognizer",
        @"gestureRecognizer"
    ];
    for (NSString *key in keys) {
        @try {
            id value = [self valueForKey:key];
            if (value) return value;
        } @catch (__unused NSException *e) {}
    }
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList([self class], &count);
    id found = nil;
    for (unsigned int i = 0; i < count; i++) {
        const char *type = ivar_getTypeEncoding(ivars[i]);
        if (!type || !strstr(type, "GestureRecognizer")) continue;
        found = object_getIvar(self, ivars[i]);
        if (found) break;
    }
    if (ivars) free(ivars);
    return found;
}

static void lc_installNavigationTransitionCompatIfNeeded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSArray<NSString *> *classNames = @[
            @"_UINavigationInteractiveTransition",
            @"UINavigationInteractiveTransition",
            @"_UINavigationInteractiveTransitionBase",
            @"UIPercentDrivenInteractiveTransition"
        ];
        for (NSString *name in classNames) {
            Class cls = NSClassFromString(name);
            if (!cls) continue;
            for (NSString *selName in @[@"screenEdgePanGestureRecognizer", @"_screenEdgePanGestureRecognizer"]) {
                SEL sel = NSSelectorFromString(selName);
                if (!class_getInstanceMethod(cls, sel)) {
                    class_addMethod(cls, sel, (IMP)lc_navTransitionEdgePan, "@@:");
                }
            }
        }
        LCGuestLog(@"🛡️ 已安装导航转场私有选择器兼容兜底 (screenEdgePanGestureRecognizer)");
    });
}

static void lc_installAsyncDisplayKitCategoryFallbackIfNeeded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class caLayerClass = [CALayer class];
        if (caLayerClass) {
            lc_addMethodIfMissing(caLayerClass, @"asyncdisplaykit_isAsyncTransactionContainer", (IMP)lc_as_isAsyncTransactionContainer, "B@:");
            lc_addMethodIfMissing(caLayerClass, @"asyncdisplaykit_setAsyncTransactionContainer:", (IMP)lc_as_setAsyncTransactionContainer, "v@:B");
            lc_addMethodIfMissing(caLayerClass, @"asyncdisplaykit_asyncTransactionContainer", (IMP)lc_as_layerAsyncTransactionContainer, "@@:");
            lc_addMethodIfMissing(caLayerClass, @"asyncdisplaykit_parentTransactionContainer", (IMP)lc_as_layerParentTransactionContainer, "@@:");
            lc_addMethodIfMissing(caLayerClass, @"asyncdisplaykit_asyncTransactionContainerState", (IMP)lc_as_asyncTransactionContainerState, "Q@:");
            lc_addMethodIfMissing(caLayerClass, @"asyncdisplaykit_cancelAsyncTransactions", (IMP)lc_as_cancelAsyncTransactions, "v@:");
            lc_addMethodIfMissing(caLayerClass, @"asyncdisplaykit_currentAsyncTransaction", (IMP)lc_as_currentAsyncTransaction, "@@:");
            lc_addMethodIfMissing(caLayerClass, @"asyncdisplaykit_setCurrentAsyncTransaction:", (IMP)lc_as_setCurrentAsyncTransaction, "v@:@");
            lc_addMethodIfMissing(caLayerClass, @"asyncdisplaykit_asyncTransaction", (IMP)lc_as_currentAsyncTransaction, "@@:");
            lc_addMethodIfMissing(caLayerClass, @"asyncdisplaykit_asyncLayerTransactions", (IMP)lc_as_asyncLayerTransactions, "@@:");
            lc_addMethodIfMissing(caLayerClass, @"asyncdisplaykit_setAsyncLayerTransactions:", (IMP)lc_as_setAsyncLayerTransactions, "v@:@");
            lc_addMethodIfMissing(caLayerClass, @"asyncdisplaykit_asyncTransactionContainerWillBeginTransaction:", (IMP)lc_as_transactionContainerHook, "v@:@");
            lc_addMethodIfMissing(caLayerClass, @"asyncdisplaykit_asyncTransactionContainerDidCompleteTransaction:", (IMP)lc_as_transactionContainerHook, "v@:@");
            
            Class caLayerMeta = object_getClass(caLayerClass);
            class_addMethod(caLayerMeta, @selector(resolveInstanceMethod:), (IMP)lc_as_resolveInstanceMethod, "B@::");
            
            Class asLayerClass = NSClassFromString(@"_ASDisplayLayer");
            if (asLayerClass) {
                lc_addMethodIfMissing(asLayerClass, @"asyncdisplaykit_currentAsyncTransaction", (IMP)lc_as_currentAsyncTransaction, "@@:");
                lc_addMethodIfMissing(asLayerClass, @"asyncdisplaykit_asyncTransaction", (IMP)lc_as_currentAsyncTransaction, "@@:");
                lc_addMethodIfMissing(asLayerClass, @"asyncdisplaykit_asyncLayerTransactions", (IMP)lc_as_asyncLayerTransactions, "@@:");
                lc_addMethodIfMissing(asLayerClass, @"asyncdisplaykit_setAsyncLayerTransactions:", (IMP)lc_as_setAsyncLayerTransactions, "v@:@");
            }
            LCGuestLog(@"🛡️ AsyncDisplayKit 事务容器兼容层已就绪 (含 asyncLayerTransactions 与动态兜底)");
        }
        
        Class uiViewClass = [UIView class];
        if (uiViewClass) {
            lc_addMethodIfMissing(uiViewClass, @"asyncdisplaykit_isAsyncTransactionContainer", (IMP)lc_as_viewIsAsyncTransactionContainer, "B@:");
            lc_addMethodIfMissing(uiViewClass, @"asyncdisplaykit_setAsyncTransactionContainer:", (IMP)lc_as_viewSetAsyncTransactionContainer, "v@:B");
            lc_addMethodIfMissing(uiViewClass, @"asyncdisplaykit_asyncTransactionContainerState", (IMP)lc_as_viewAsyncTransactionContainerState, "Q@:");
            lc_addMethodIfMissing(uiViewClass, @"asyncdisplaykit_cancelAsyncTransactions", (IMP)lc_as_viewCancelAsyncTransactions, "v@:");
            lc_addMethodIfMissing(uiViewClass, @"asyncdisplaykit_currentAsyncTransaction", (IMP)lc_as_viewCurrentAsyncTransaction, "@@:");
            lc_addMethodIfMissing(uiViewClass, @"asyncdisplaykit_setCurrentAsyncTransaction:", (IMP)lc_as_viewSetCurrentAsyncTransaction, "v@:@");
            
            Class uiViewMeta = object_getClass(uiViewClass);
            class_addMethod(uiViewMeta, @selector(resolveInstanceMethod:), (IMP)lc_as_resolveInstanceMethod, "B@::");
        }
    });
}

static void lc_swizzleMethod(Class cls, SEL origSel, SEL swizzledSel) {
    Method origMethod = class_getInstanceMethod(cls, origSel);
    Method swizzledMethod = class_getInstanceMethod(cls, swizzledSel);
    if (!origMethod || !swizzledMethod) return;
    
    BOOL didAdd = class_addMethod(cls, origSel, method_getImplementation(swizzledMethod), method_getTypeEncoding(swizzledMethod));
    if (didAdd) {
        class_replaceMethod(cls, swizzledSel, method_getImplementation(origMethod), method_getTypeEncoding(origMethod));
    } else {
        method_exchangeImplementations(origMethod, swizzledMethod);
    }
}

static void lc_swizzleClassMethod(Class cls, SEL origSel, SEL swizzledSel) {
    Class metaCls = object_getClass((id)cls);
    Method origMethod = class_getInstanceMethod(metaCls, origSel);
    Method swizzledMethod = class_getInstanceMethod(metaCls, swizzledSel);
    if (!origMethod || !swizzledMethod) return;
    
    BOOL didAdd = class_addMethod(metaCls, origSel, method_getImplementation(swizzledMethod), method_getTypeEncoding(swizzledMethod));
    if (didAdd) {
        class_replaceMethod(metaCls, swizzledSel, method_getImplementation(origMethod), method_getTypeEncoding(origMethod));
    } else {
        method_exchangeImplementations(origMethod, swizzledMethod);
    }
}

static void lc_recursivelySetContentScale(UIView *view, CGFloat scale) {
    if (!view) return;
    view.contentScaleFactor = scale;
    view.layer.contentsScale = scale;
    for (UIView *sub in view.subviews) {
        lc_recursivelySetContentScale(sub, scale);
    }
}

static void lc_reconcileWindowGeometry(UIWindow *win, UIWindowScene *targetScene) {
    static __thread BOOL t_isReconciling = NO;
    if (t_isReconciling) return;
    if (!win || !targetScene) return;
    if (![win isKindOfClass:[UIWindow class]] || ![targetScene isKindOfClass:[UIWindowScene class]]) return;

    NSString *className = NSStringFromClass(win.class);
    if ([className containsString:@"RemoteKeyboard"] || [className containsString:@"TextEffect"] || [win.accessibilityIdentifier isEqualToString:@"GuestLaunchOverlayWindow"]) {
        return;
    }

    t_isReconciling = YES;
    @try {
        BOOL didAttachScene = NO;
        if (!win.windowScene) {
            win.windowScene = targetScene;
            didAttachScene = YES;
        }

        UIScreen *sceneScreen = targetScene.screen ?: [UIScreen mainScreen];
        CGFloat targetScale = sceneScreen.scale;
        if (targetScale <= 0) targetScale = [UIScreen mainScreen].scale;
        if (targetScale <= 0) targetScale = 2.0;

        if (win.screen != sceneScreen) {
            win.screen = sceneScreen;
        }
        BOOL scaleChanged = NO;
        if (win.contentScaleFactor != targetScale) {
            win.contentScaleFactor = targetScale;
            scaleChanged = YES;
        }
        if (win.layer.contentsScale != targetScale) {
            win.layer.contentsScale = targetScale;
            scaleChanged = YES;
        }
        if (win.layer.rasterizationScale != targetScale) {
            win.layer.rasterizationScale = targetScale;
        }
        if (scaleChanged) {
            lc_recursivelySetContentScale(win, targetScale);
        }

        // iOS 26/27 SDK 下 -[UIWindow init] 不再默认使用 UIScreen.mainScreen.bounds，而是保留 CGRectZero (0,0,0,0)；
        // 若 TweakLoader 先赋予了 windowScene 但未赋尺寸，弹窗窗口 (如 WWKAlertController) 仍会停留在 (0,0,0,0)。
        // 仅在窗口初始 frame 为空 (0x0) 时赋一次 sceneBounds（旋转期间已有窗口永不为空，100% 不干扰旋转矩阵）。
        if (CGRectIsEmpty(win.frame)) {
            CGRect sceneBounds = targetScene.coordinateSpace.bounds;
            if (sceneBounds.size.width > 10.0 && sceneBounds.size.height > 10.0) {
                win.frame = sceneBounds;
            }
        }
    } @finally {
        t_isReconciling = NO;
    }
}

static NSString *lc_resolveEffectiveGuestAppPath(void) {
    NSString *appPath = [LCMachOHelper currentGuestAppPath];
    if (appPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:appPath]) {
        return appPath;
    }
    NSString *sel = [[NSUserDefaults standardUserDefaults] stringForKey:@"selected"];
    if (sel.length > 0 && ![sel isEqualToString:@"ui"]) {
        NSString *realDocs = [LCMachOHelper realHostDocumentsDirectory];
        if (realDocs.length > 0) {
            NSString *candidate = [[realDocs stringByAppendingPathComponent:@"Applications"] stringByAppendingPathComponent:sel];
            if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
                return candidate;
            }
        }
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        if (docs.length > 0) {
            NSString *candidate = [[docs stringByAppendingPathComponent:@"Applications"] stringByAppendingPathComponent:sel];
            if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
                return candidate;
            }
        }
    }
    return appPath.length > 0 ? appPath : nil;
}

static BOOL lc_isGuestLandscapeOnlyApp(void) {
    NSString *appPath = lc_resolveEffectiveGuestAppPath();
    if (!appPath.length) return NO;
    NSDictionary *infoPlist = [NSDictionary dictionaryWithContentsOfFile:[appPath stringByAppendingPathComponent:@"Info.plist"]];
    if (![infoPlist isKindOfClass:[NSDictionary class]]) return NO;
    NSArray *orientations = nil;
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) {
        orientations = infoPlist[@"UISupportedInterfaceOrientations~ipad"];
    }
    if (![orientations isKindOfClass:[NSArray class]] || orientations.count == 0) {
        orientations = infoPlist[@"UISupportedInterfaceOrientations~iphone"];
    }
    if (![orientations isKindOfClass:[NSArray class]] || orientations.count == 0) {
        orientations = infoPlist[@"UISupportedInterfaceOrientations"];
    }
    if (![orientations isKindOfClass:[NSArray class]] || orientations.count == 0) return NO;
    BOOL hasPortrait = [orientations containsObject:@"UIInterfaceOrientationPortrait"] ||
                       [orientations containsObject:@"UIInterfaceOrientationPortraitUpsideDown"];
    BOOL hasLandscape = [orientations containsObject:@"UIInterfaceOrientationLandscapeLeft"] ||
                        [orientations containsObject:@"UIInterfaceOrientationLandscapeRight"];
    return hasLandscape && !hasPortrait;
}

static BOOL lc_isSingleTaskFollowSystemOrientationEnabled(void) {
    if ([[NSBundle mainBundle].bundlePath hasSuffix:@".appex"]) return NO;
    NSString *docs = [LCMachOHelper realHostDocumentsDirectory];
    if (docs.length > 0) {
        NSString *cfgPath = [docs stringByAppendingPathComponent:@"MultitaskControl/single_task_quick_switcher.plist"];
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:cfgPath];
        if ([dict isKindOfClass:[NSDictionary class]] && dict[@"followSystemOrientation"] != nil) {
            return [dict[@"followSystemOrientation"] boolValue];
        }
    }
    return YES;
}

static UIInterfaceOrientationMask lc_systemFollowOrientationMask(void) {
    if ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        return UIInterfaceOrientationMaskAll;
    }
    CGSize screenSize = [UIScreen mainScreen].bounds.size;
    if (MIN(screenSize.width, screenSize.height) >= 600.0) {
        return UIInterfaceOrientationMaskAll;
    }
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

static void lc_patchClassFollowSystemOrientation(Class cls) {
    if (!cls) return;
    static NSMutableSet<NSString *> *s_patchedOrientClasses = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_patchedOrientClasses = [NSMutableSet set];
    });
    NSString *clsName = NSStringFromClass(cls);
    if (!clsName.length) return;
    @synchronized (s_patchedOrientClasses) {
        if ([s_patchedOrientClasses containsObject:clsName]) return;
        [s_patchedOrientClasses addObject:clsName];
    }

    // 放开 UIViewController 及其子类的方向限制（不调用 super，杜绝递归）
    if ([cls isSubclassOfClass:[UIViewController class]]) {
        SEL maskSel = @selector(supportedInterfaceOrientations);
        IMP maskImp = imp_implementationWithBlock(^UIInterfaceOrientationMask(__unused id selfObj) {
            return lc_systemFollowOrientationMask();
        });
        Method mMask = class_getInstanceMethod(cls, maskSel);
        if (mMask) {
            if (!class_addMethod(cls, maskSel, maskImp, method_getTypeEncoding(mMask))) {
                method_setImplementation(mMask, maskImp);
            }
        }
        SEL autoSel = @selector(shouldAutorotate);
        IMP autoImp = imp_implementationWithBlock(^BOOL(__unused id selfObj) {
            return YES;
        });
        Method mAuto = class_getInstanceMethod(cls, autoSel);
        if (mAuto) {
            if (!class_addMethod(cls, autoSel, autoImp, method_getTypeEncoding(mAuto))) {
                method_setImplementation(mAuto, autoImp);
            }
        }
    }

    // 若为客态 AppDelegate，放开 application:supportedInterfaceOrientationsForWindow:
    SEL appOrientSel = @selector(application:supportedInterfaceOrientationsForWindow:);
    if ([cls instancesRespondToSelector:appOrientSel]) {
        Method mAppOrient = class_getInstanceMethod(cls, appOrientSel);
        if (mAppOrient) {
            IMP appOrientImp = imp_implementationWithBlock(^UIInterfaceOrientationMask(__unused id selfObj, __unused UIApplication *app, __unused UIWindow *win) {
                return lc_systemFollowOrientationMask();
            });
            if (!class_addMethod(cls, appOrientSel, appOrientImp, method_getTypeEncoding(mAppOrient))) {
                method_setImplementation(mAppOrient, appOrientImp);
            }
        }
    }
}

static void lc_applySingleTaskFollowSystemOrientationIfNeeded(void) {
    if (![LCMachOHelper isContainerGuestRunning]) return;
    if (!lc_isSingleTaskFollowSystemOrientationEnabled()) return;

    lc_patchClassFollowSystemOrientation([UIViewController class]);
    id<UIApplicationDelegate> del = [UIApplication sharedApplication].delegate;
    if (del) {
        lc_patchClassFollowSystemOrientation([del class]);
    }
    UIWindow *guestWin = (UIWindow *)[LCMachOHelper findPrimaryGuestWindow];
    if (guestWin.rootViewController) {
        lc_patchClassFollowSystemOrientation([guestWin.rootViewController class]);
        if ([guestWin.rootViewController isKindOfClass:[UINavigationController class]]) {
            UIViewController *topVC = ((UINavigationController *)guestWin.rootViewController).topViewController;
            if (topVC) lc_patchClassFollowSystemOrientation([topVC class]);
        } else if ([guestWin.rootViewController isKindOfClass:[UITabBarController class]]) {
            UIViewController *selVC = ((UITabBarController *)guestWin.rootViewController).selectedViewController;
            if (selVC) lc_patchClassFollowSystemOrientation([selVC class]);
        }
    }
}

static UIInterfaceOrientation s_guestRequestedOrientation = UIInterfaceOrientationUnknown;

static void lc_restoreScenePortraitFreeRotationIfNeeded(void) {
    if (lc_isGuestLandscapeOnlyApp()) return;
    if (s_guestRequestedOrientation != UIInterfaceOrientationUnknown && s_guestRequestedOrientation != UIInterfaceOrientationPortrait) {
        s_guestRequestedOrientation = UIInterfaceOrientationUnknown;
        if (@available(iOS 16.0, *)) {
            UIWindowScene *scene = [LCMachOHelper activeWindowScene];
            if (!scene || ![scene isKindOfClass:[UIWindowScene class]]) {
                for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
                    if ([s isKindOfClass:[UIWindowScene class]]) {
                        scene = (UIWindowScene *)s;
                        break;
                    }
                }
            }
            if (scene) {
                UIWindowSceneGeometryPreferencesIOS *prefs = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:UIInterfaceOrientationMaskAllButUpsideDown];
                [scene requestGeometryUpdateWithPreferences:prefs errorHandler:nil];
            }
        }
        [UIViewController attemptRotationToDeviceOrientation];
        [LCMachOHelper reconcilePrimaryGuestWindowGeometry];
    }
}

@interface UIDevice (LCMachOHelperOrientationHook)
- (void)lc_hook_setOrientation:(UIInterfaceOrientation)orientation animated:(BOOL)animated;
- (void)lc_hook_setOrientation:(UIInterfaceOrientation)orientation;
- (UIDeviceOrientation)lc_hook_orientation;
@end

@implementation UIDevice (LCMachOHelperOrientationHook)
- (void)lc_notifyGuestOrientationChange:(UIInterfaceOrientation)orientation {
    if (orientation == UIInterfaceOrientationUnknown) return;
    s_guestRequestedOrientation = orientation;
    LCGuestLog(@"🔄 客态通过 UIDevice 请求转屏: orientation=%ld", (long)orientation);

    if (![LCMachOHelper isContainerGuestRunning]) return;

    void (^applyOrientation)(void) = ^{
        UIWindowScene *scene = [LCMachOHelper activeWindowScene];
        if (!scene || ![scene isKindOfClass:[UIWindowScene class]]) {
            for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    scene = (UIWindowScene *)s;
                    break;
                }
            }
        }
        if (scene) {
            if (@available(iOS 16.0, *)) {
                UIInterfaceOrientationMask mask = UIInterfaceOrientationMaskAll;
                if (orientation == UIInterfaceOrientationPortrait) {
                    mask = UIInterfaceOrientationMaskPortrait;
                } else if (orientation == UIInterfaceOrientationLandscapeLeft) {
                    mask = UIInterfaceOrientationMaskLandscapeLeft;
                } else if (orientation == UIInterfaceOrientationLandscapeRight) {
                    mask = UIInterfaceOrientationMaskLandscapeRight;
                } else if (UIInterfaceOrientationIsLandscape(orientation)) {
                    mask = UIInterfaceOrientationMaskLandscape;
                }
                UIWindowSceneGeometryPreferencesIOS *prefs = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:mask];
                [scene requestGeometryUpdateWithPreferences:prefs errorHandler:nil];
            }
            [UIViewController attemptRotationToDeviceOrientation];
            [LCMachOHelper reconcilePrimaryGuestWindowGeometry];
        }
    };

    if ([NSThread isMainThread]) {
        applyOrientation();
    } else {
        dispatch_async(dispatch_get_main_queue(), applyOrientation);
    }
}

- (void)lc_hook_setOrientation:(UIInterfaceOrientation)orientation animated:(BOOL)animated {
    [self lc_notifyGuestOrientationChange:orientation];
    if ([self respondsToSelector:@selector(lc_hook_setOrientation:animated:)]) {
        [self lc_hook_setOrientation:orientation animated:animated];
    }
}

- (void)lc_hook_setOrientation:(UIInterfaceOrientation)orientation {
    [self lc_notifyGuestOrientationChange:orientation];
    if ([self respondsToSelector:@selector(lc_hook_setOrientation:)]) {
        [self lc_hook_setOrientation:orientation];
    }
}

- (UIDeviceOrientation)lc_hook_orientation {
    UIDeviceOrientation realOrientation = UIDeviceOrientationUnknown;
    if ([self respondsToSelector:@selector(lc_hook_orientation)]) {
        realOrientation = [self lc_hook_orientation];
    }
    // 关键修复：当用户将物理设备旋转回竖屏时，立即清除客态先前请求的横屏锁定状态，解除转屏死锁
    if (realOrientation == UIDeviceOrientationPortrait || realOrientation == UIDeviceOrientationPortraitUpsideDown) {
        lc_restoreScenePortraitFreeRotationIfNeeded();
        return realOrientation;
    }
    if (s_guestRequestedOrientation != UIInterfaceOrientationUnknown) {
        return (UIDeviceOrientation)s_guestRequestedOrientation;
    }
    return realOrientation;
}
@end

@interface UIWindow (LCGuestWindowHooks)
- (instancetype)lc_initWithFrame:(CGRect)frame;
- (instancetype)lc_initWithWindowScene:(UIWindowScene *)windowScene;
- (instancetype)lc_init;
- (void)lc_updateWindowSceneIfNeeded;
- (void)lc_makeKeyAndVisible;
- (void)lc_makeKeyWindow;
- (void)lc_resignKeyWindow;
- (void)lc_setHidden:(BOOL)hidden;
- (void)lc_setRootViewController:(UIViewController *)rootViewController;
- (void)lc_layoutSubviews;
- (void)lc_didAddSubview:(UIView *)subview;
@end

@implementation UIWindow (LCGuestWindowHooks)

- (instancetype)lc_initWithFrame:(CGRect)frame {
    UIWindow *win = [self lc_initWithFrame:frame];
    if (win) {
        [win lc_updateWindowSceneIfNeeded];
    }
    return win;
}

- (instancetype)lc_initWithWindowScene:(UIWindowScene *)windowScene {
    if (!windowScene) {
        id active = [LCMachOHelper activeWindowScene];
        if (active && [active isKindOfClass:[UIWindowScene class]]) {
            windowScene = (UIWindowScene *)active;
        }
    }
    UIWindow *win = [self lc_initWithWindowScene:windowScene];
    if (win) {
        [win lc_updateWindowSceneIfNeeded];
    }
    return win;
}

- (instancetype)lc_init {
    UIWindow *win = [self lc_init];
    if (win) {
        [win lc_updateWindowSceneIfNeeded];
        if (CGRectIsEmpty(win.frame)) {
            CGRect screenBounds = win.windowScene ? win.windowScene.coordinateSpace.bounds : [UIScreen mainScreen].bounds;
            if (screenBounds.size.width > 10.0 && screenBounds.size.height > 10.0) {
                win.frame = screenBounds;
            }
        }
    }
    return win;
}

// 完全对齐官方 LiveContainer TweakLoader/UIKit+GuestHooks.m updateWindowScene:
// 仅在当前 windowScene 为空且屏幕匹配时赋予 windowScene，绝不破坏内部图层与可见性状态
- (void)lc_updateWindowSceneIfNeeded {
    static __thread BOOL t_isUpdating = NO;
    if (t_isUpdating) return;

    NSString *className = NSStringFromClass(self.class);
    if ([className containsString:@"RemoteKeyboard"] || [className containsString:@"TextEffect"] || [self.accessibilityIdentifier isEqualToString:@"GuestLaunchOverlayWindow"]) {
        return;
    }

    if (self.windowScene) {
        if (CGRectIsEmpty(self.frame)) {
            CGRect sceneBounds = self.windowScene.coordinateSpace.bounds;
            if (sceneBounds.size.width > 10.0 && sceneBounds.size.height > 10.0) {
                self.frame = sceneBounds;
            }
        }
        return;
    }

    t_isUpdating = YES;
    @try {
        UIWindowScene *targetScene = nil;
        id active = [LCMachOHelper activeWindowScene];
        if (active && [active isKindOfClass:[UIWindowScene class]]) {
            targetScene = (UIWindowScene *)active;
        } else {
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]]) {
                    targetScene = (UIWindowScene *)scene;
                    if (scene.activationState == UISceneActivationStateForegroundActive ||
                        scene.activationState == UISceneActivationStateForegroundInactive) {
                        break;
                    }
                }
            }
        }
        if (targetScene) {
            if (self.windowScene != targetScene) {
                self.windowScene = targetScene;
            }
            LCGuestLog(@"🪟 官方对齐：成功将客态窗口 [%@] 关联至匹配屏幕的 UIWindowScene: %@", className, targetScene);
            lc_reconcileWindowGeometry(self, targetScene);
        } else if (!targetScene) {
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                [weakSelf lc_updateWindowSceneIfNeeded];
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(300 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                [weakSelf lc_updateWindowSceneIfNeeded];
            });
        }
    } @catch (NSException *e) {
        LCGuestLog(@"⚠️ lc_updateWindowSceneIfNeeded 异常: %@", e);
    } @finally {
        t_isUpdating = NO;
    }
}

- (void)lc_makeKeyAndVisible {
    [self lc_updateWindowSceneIfNeeded];
    @try {
        [self lc_makeKeyAndVisible];
    } @catch (NSException *e) {
        LCGuestLog(@"🛡️ [makeKeyAndVisible] 拦截客态窗口异常: %@", e);
        self.hidden = NO;
    }
}

- (void)lc_makeKeyWindow {
    [self lc_updateWindowSceneIfNeeded];
    @try {
        [self lc_makeKeyWindow];
    } @catch (NSException *e) {
        LCGuestLog(@"🛡️ [makeKeyWindow] 拦截客态窗口异常: %@", e);
    }
}

- (void)lc_resignKeyWindow {
    [self lc_updateWindowSceneIfNeeded];
    [self lc_resignKeyWindow];
}

- (void)lc_setHidden:(BOOL)hidden {
    if (!hidden) {
        [self lc_updateWindowSceneIfNeeded];
    }
    @try {
        [self lc_setHidden:hidden];
    } @catch (NSException *e) {
        LCGuestLog(@"🛡️ [setHidden] 拦截客态窗口异常: %@", e);
    }
}

- (void)lc_setRootViewController:(UIViewController *)rootViewController {
    [self lc_updateWindowSceneIfNeeded];
    [self lc_setRootViewController:rootViewController];
}

- (void)lc_layoutSubviews {
    [self lc_layoutSubviews];
    if (!self.windowScene) {
        [self lc_updateWindowSceneIfNeeded];
    }
}

- (void)lc_didAddSubview:(UIView *)subview {
    [self lc_didAddSubview:subview];
    if (subview) {
        CGFloat scale = self.contentScaleFactor;
        if (scale > 0 && subview.contentScaleFactor != scale) {
            lc_recursivelySetContentScale(subview, scale);
        }
    }
}

@end

@interface UIApplication (LCGuestAppHooks)
- (void)lc_setDelegate:(id<UIApplicationDelegate>)delegate;
@end

// MARK: - iOS 27 SDK 状态栏与界面方向兼容桥接
// 原因：Gnoix 基于 iPhoneOS 27 SDK 编译，iOS 27 对 SDK >= 27.0 的主二进制将
// -[UIApplication statusBarFrame] / statusBarHeightForOrientation: / statusBarOrientation / isStatusBarHidden
// 全部置为硬编码 no-op（返回 0 / CGRectZero / UIInterfaceOrientationUnknown），导致企业微信、QMUI 等旧版 App
// 导航栏高度少算状态栏，且 UIInterfaceOrientationIsPortrait(0)==NO 宽高颠倒导致底部选择栏悬在屏幕中间。
// 官方 LiveContainer 用 iOS 18 SDK 编译因此不触发该限制；此处统一桥接至活跃 UIWindowScene 还原等价行为。

static CGRect (*g_lcOrigStatusBarManagerFrame)(id, SEL) = NULL;
static CGRect (*g_lcOrigAppStatusBarFrame)(id, SEL) = NULL;
static CGFloat (*g_lcOrigAppStatusBarHeightForOrient)(id, SEL, UIInterfaceOrientation) = NULL;
static UIInterfaceOrientation (*g_lcOrigAppStatusBarOrientation)(id, SEL) = NULL;
static BOOL (*g_lcOrigAppIsStatusBarHidden)(id, SEL) = NULL;
static UIStatusBarStyle (*g_lcOrigAppStatusBarStyle)(id, SEL) = NULL;

static UIWindowScene * _Nullable lc_resolveGuestWindowScene(void) {
    id active = [LCMachOHelper activeWindowScene];
    if ([active isKindOfClass:[UIWindowScene class]]) {
        return (UIWindowScene *)active;
    }
    UIWindowScene *fallback = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (ws.activationState == UISceneActivationStateForegroundActive ||
            ws.activationState == UISceneActivationStateForegroundInactive) {
            return ws;
        }
        if (!fallback) fallback = ws;
    }
    return fallback;
}

static CGRect lc_fallbackStatusBarFrameForScene(UIWindowScene * _Nullable ws) {
    if (ws) {
        for (UIWindow *win in ws.windows) {
            if (win.safeAreaInsets.top >= 1.0) {
                CGFloat w = win.bounds.size.width > 1.0 ? win.bounds.size.width : ws.coordinateSpace.bounds.size.width;
                return CGRectMake(0, 0, w, win.safeAreaInsets.top);
            }
        }
    } else {
        // Scene 尚未连接时的 didFinishLaunching 早期兜底（防 QMUI 首次启动缓存 0）
        CGRect sb = [UIScreen mainScreen].bounds;
        CGFloat maxDim = MAX(sb.size.width, sb.size.height);
        CGFloat w = sb.size.width > 1.0 ? sb.size.width : 393.0;
        if ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad) {
            return CGRectMake(0, 0, w, 24.0);
        }
        CGFloat h = (maxDim >= 852.0) ? 59.0 : ((maxDim >= 812.0) ? 47.0 : 20.0);
        return CGRectMake(0, 0, w, h);
    }
    return CGRectZero;
}

static CGRect lc_imp_statusBarManagerFrame(id selfObj, SEL _cmd) {
    CGRect rect = g_lcOrigStatusBarManagerFrame ? g_lcOrigStatusBarManagerFrame(selfObj, _cmd) : CGRectZero;
    if (rect.size.height < 1.0) {
        CGRect fb = lc_fallbackStatusBarFrameForScene(lc_resolveGuestWindowScene());
        if (fb.size.height >= 1.0) return fb;
    }
    return rect;
}

static CGRect lc_imp_appStatusBarFrame(id selfObj, SEL _cmd) {
    UIWindowScene *ws = lc_resolveGuestWindowScene();
    if (ws && ws.statusBarManager) {
        if (ws.statusBarManager.isStatusBarHidden) {
            return CGRectZero;
        }
        CGRect mgrRect = ws.statusBarManager.statusBarFrame;
        if (mgrRect.size.height >= 1.0) {
            return mgrRect;
        }
    }
    CGRect fb = lc_fallbackStatusBarFrameForScene(ws);
    if (fb.size.height >= 1.0) {
        return fb;
    }
    if (@available(iOS 26.0, *)) {
        return CGRectZero;
    }
    return g_lcOrigAppStatusBarFrame ? g_lcOrigAppStatusBarFrame(selfObj, _cmd) : CGRectZero;
}

static CGFloat lc_imp_appStatusBarHeightForOrient(id selfObj, SEL _cmd, UIInterfaceOrientation orientation) {
    CGRect rect = lc_imp_appStatusBarFrame(selfObj, @selector(statusBarFrame));
    if (rect.size.height >= 1.0) {
        return rect.size.height;
    }
    if (@available(iOS 26.0, *)) {
        return 0.0;
    }
    return g_lcOrigAppStatusBarHeightForOrient ? g_lcOrigAppStatusBarHeightForOrient(selfObj, _cmd, orientation) : 0.0;
}

static UIInterfaceOrientation lc_imp_appStatusBarOrientation(id selfObj, SEL _cmd) {
    UIWindowScene *ws = lc_resolveGuestWindowScene();
    if (ws && ws.interfaceOrientation != UIInterfaceOrientationUnknown) {
        return ws.interfaceOrientation;
    }
    if (@available(iOS 26.0, *)) {
        return UIInterfaceOrientationPortrait;
    }
    if (g_lcOrigAppStatusBarOrientation) {
        UIInterfaceOrientation orig = g_lcOrigAppStatusBarOrientation(selfObj, _cmd);
        if (orig != UIInterfaceOrientationUnknown) return orig;
    }
    return UIInterfaceOrientationPortrait;
}

static BOOL lc_imp_appIsStatusBarHidden(id selfObj, SEL _cmd) {
    UIWindowScene *ws = lc_resolveGuestWindowScene();
    if (ws && ws.statusBarManager) {
        return ws.statusBarManager.isStatusBarHidden;
    }
    if (@available(iOS 26.0, *)) {
        return NO;
    }
    return g_lcOrigAppIsStatusBarHidden ? g_lcOrigAppIsStatusBarHidden(selfObj, _cmd) : NO;
}

static UIStatusBarStyle lc_imp_appStatusBarStyle(id selfObj, SEL _cmd) {
    UIWindowScene *ws = lc_resolveGuestWindowScene();
    if (ws && ws.statusBarManager) {
        return ws.statusBarManager.statusBarStyle;
    }
    if (@available(iOS 26.0, *)) {
        return UIStatusBarStyleDefault;
    }
    return g_lcOrigAppStatusBarStyle ? g_lcOrigAppStatusBarStyle(selfObj, _cmd) : UIStatusBarStyleDefault;
}

static void lc_installStatusBarSDK27BridgeIfNeeded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class sbMgrCls = [UIStatusBarManager class];
        if (sbMgrCls) {
            Method mSB = class_getInstanceMethod(sbMgrCls, @selector(statusBarFrame));
            if (mSB) g_lcOrigStatusBarManagerFrame = (CGRect (*)(id, SEL))method_getImplementation(mSB);
        }
        Class appCls = [UIApplication class];
        if (appCls) {
            Method mFrame = class_getInstanceMethod(appCls, @selector(statusBarFrame));
            if (mFrame) g_lcOrigAppStatusBarFrame = (CGRect (*)(id, SEL))method_getImplementation(mFrame);
            Method mHeight = class_getInstanceMethod(appCls, NSSelectorFromString(@"statusBarHeightForOrientation:"));
            if (mHeight) g_lcOrigAppStatusBarHeightForOrient = (CGFloat (*)(id, SEL, UIInterfaceOrientation))method_getImplementation(mHeight);
            Method mOrient = class_getInstanceMethod(appCls, @selector(statusBarOrientation));
            if (mOrient) g_lcOrigAppStatusBarOrientation = (UIInterfaceOrientation (*)(id, SEL))method_getImplementation(mOrient);
            Method mHidden = class_getInstanceMethod(appCls, @selector(isStatusBarHidden));
            if (mHidden) g_lcOrigAppIsStatusBarHidden = (BOOL (*)(id, SEL))method_getImplementation(mHidden);
            Method mStyle = class_getInstanceMethod(appCls, @selector(statusBarStyle));
            if (mStyle) g_lcOrigAppStatusBarStyle = (UIStatusBarStyle (*)(id, SEL))method_getImplementation(mStyle);
        }
    });

    Class sbMgrCls = [UIStatusBarManager class];
    if (sbMgrCls && g_lcOrigStatusBarManagerFrame) {
        Method mSB = class_getInstanceMethod(sbMgrCls, @selector(statusBarFrame));
        if (mSB) method_setImplementation(mSB, (IMP)lc_imp_statusBarManagerFrame);
    }
    Class appCls = [UIApplication class];
    if (appCls) {
        Method mFrame = class_getInstanceMethod(appCls, @selector(statusBarFrame));
        if (mFrame) method_setImplementation(mFrame, (IMP)lc_imp_appStatusBarFrame);
        Method mHeight = class_getInstanceMethod(appCls, NSSelectorFromString(@"statusBarHeightForOrientation:"));
        if (mHeight) method_setImplementation(mHeight, (IMP)lc_imp_appStatusBarHeightForOrient);
        Method mOrient = class_getInstanceMethod(appCls, @selector(statusBarOrientation));
        if (mOrient) method_setImplementation(mOrient, (IMP)lc_imp_appStatusBarOrientation);
        Method mHidden = class_getInstanceMethod(appCls, @selector(isStatusBarHidden));
        if (mHidden) method_setImplementation(mHidden, (IMP)lc_imp_appIsStatusBarHidden);
        Method mStyle = class_getInstanceMethod(appCls, @selector(statusBarStyle));
        if (mStyle) method_setImplementation(mStyle, (IMP)lc_imp_appStatusBarStyle);
    }
}

@implementation UIApplication (LCGuestAppHooks)

static NSString *lc_normalizeAppName(NSString *name) {
    if (!name) return @"";
    if ([name.lowercaseString hasSuffix:@".app"]) {
        return [name substringToIndex:name.length - 4];
    }
    return name;
}

static void guest_handleShortcutItemAction(UIApplicationShortcutItem *shortcutItem, void (^completionHandler)(BOOL)) {
    if (!shortcutItem || ![shortcutItem.type hasPrefix:@"cn.oily.gnoix.container"]) {
        if (completionHandler) completionHandler(NO);
        return;
    }
    
    // 优先响应返回宿主操作
    if ([shortcutItem.type isEqualToString:@"cn.oily.gnoix.container.return_host"]) {
        NSLog(@"[GnoixContainer] 🏠 客态运行中捕获桌面快捷返回宿主，立即退出并重启进入宿主！");
        GnoixWriteContainerBootLog(@"🏠 客态运行中捕获桌面快捷返回宿主，立即退出并重启进入宿主！");
        
        Class switcherCls = NSClassFromString(@"GnoixSingleTaskSwitcherOverlay");
        if (switcherCls) {
            SEL sel = NSSelectorFromString(@"presentTransitionAndReturnHomeWithCompletion:");
            if ([switcherCls respondsToSelector:sel]) {
                void (*func)(id, SEL, void (^)(BOOL)) = (void (*)(id, SEL, void (^)(BOOL)))[switcherCls methodForSelector:sel];
                func(switcherCls, sel, completionHandler);
                return;
            }
        }
        
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults removeObjectForKey:@"selected"];
        [defaults removeObjectForKey:@"selectedContainer"];
        [defaults removeObjectForKey:@"lastLaunchDataUUID"];
        [defaults removeObjectForKey:@"GnoixContainerLaunchRequestID"];
        [defaults removeObjectForKey:@"GnoixContainerLaunchRequestTime"];
        [defaults synchronize];
        
        NSString *docs = [LCMachOHelper realHostDocumentsDirectory];
        if (docs.length > 0) {
            NSString *nextLaunchPath = [docs stringByAppendingPathComponent:@"next_launch_container.plist"];
            [[NSFileManager defaultManager] removeItemAtPath:nextLaunchPath error:nil];
            NSString *flagPath = [docs stringByAppendingPathComponent:@"container_launch_in_progress.flag"];
            [[NSFileManager defaultManager] removeItemAtPath:flagPath error:nil];
        }
        
        if (completionHandler) completionHandler(YES);
        [LCMachOHelper relaunchHostApp];
        return;
    }
    
    NSDictionary *userInfo = shortcutItem.userInfo;
    NSString *folderName = userInfo[@"folderName"];
    NSString *dataUUID = userInfo[@"dataUUID"];
    
    if (!folderName.length) {
        if (completionHandler) completionHandler(NO);
        return;
    }
    
    NSString *docs = [LCMachOHelper realHostDocumentsDirectory];
    
    NSString *runningGuest = [[LCMachOHelper currentGuestAppPath] lastPathComponent];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *currentContainer = [defaults stringForKey:@"selectedContainer"];
    
    BOOL isSameApp = runningGuest.length && [lc_normalizeAppName(runningGuest) isEqualToString:lc_normalizeAppName(folderName)];
    BOOL isSameDataUUID = YES;
    if (dataUUID.length > 0 && currentContainer.length > 0) {
        isSameDataUUID = [dataUUID isEqualToString:currentContainer];
    }
    
    if (isSameApp && isSameDataUUID && [LCMachOHelper isContainerGuestRunning]) {
        NSLog(@"[GnoixContainer] 目标沙盒应用已在前台活跃，保持当前会话: %@ (uuid=%@)", folderName, dataUUID ?: @"none");
        if (completionHandler) completionHandler(YES);
        return;
    }
    
    NSLog(@"[GnoixContainer] 🔄 沙盒客态运行中捕获桌面快捷切换: 当前=%@(%@) -> 目标=%@(%@)，立即交接切入！", 
          runningGuest ?: @"none", currentContainer ?: @"none", folderName, dataUUID ?: @"none");
    GnoixWriteContainerBootLog([NSString stringWithFormat:@"🔄 客态运行中捕获桌面快捷切换: 当前=%@(%@) -> 目标=%@(%@)",
                                runningGuest ?: @"none", currentContainer ?: @"none", folderName, dataUUID ?: @"none"]);
    
    // 优先采用无缝平滑过渡交接遮罩与切片预检
    Class switcherCls = NSClassFromString(@"GnoixSingleTaskSwitcherOverlay");
    if (switcherCls) {
        SEL sel = NSSelectorFromString(@"presentTransitionAndSwitchWithFolderName:dataUUID:completion:");
        if ([switcherCls respondsToSelector:sel]) {
            void (*func)(id, SEL, NSString *, NSString *, void (^)(BOOL)) = (void (*)(id, SEL, NSString *, NSString *, void (^)(BOOL)))[switcherCls methodForSelector:sel];
            func(switcherCls, sel, folderName, dataUUID, completionHandler);
            return;
        }
    }
    
    // 核心安全保障：如果 dataUUID 为空，从目标应用 LCAppInfo.plist 解析或生成，并预先确保数据目录存在
    NSString *resolvedUUID = dataUUID ?: @"";
    if (docs) {
        NSString *appsDir = [docs stringByAppendingPathComponent:@"Applications"];
        NSString *appPath = [appsDir stringByAppendingPathComponent:folderName];
        if (![[NSFileManager defaultManager] fileExistsAtPath:appPath] &&
            [[NSFileManager defaultManager] fileExistsAtPath:[appPath stringByAppendingPathExtension:@"app"]]) {
            appPath = [appPath stringByAppendingPathExtension:@"app"];
            folderName = [folderName stringByAppendingPathExtension:@"app"];
        }
        NSString *lcAppInfoPath = [appPath stringByAppendingPathComponent:@"LCAppInfo.plist"];
        NSDictionary *lcInfo = [NSDictionary dictionaryWithContentsOfFile:lcAppInfoPath];
        if (resolvedUUID.length == 0) {
            resolvedUUID = lcInfo[@"LCDataUUID"] ?: @"";
        }
        if (resolvedUUID.length == 0) {
            resolvedUUID = [[NSUUID UUID] UUIDString];
        }
        
        // 确保目标应用的数据目录 Documents/Data/Application/<UUID> 真实存在，防止 main.m 校验失败打回宿主
        NSString *targetDataDir = [[docs stringByAppendingPathComponent:@"Data/Application"] stringByAppendingPathComponent:resolvedUUID];
        [[NSFileManager defaultManager] createDirectoryAtPath:targetDataDir withIntermediateDirectories:YES attributes:nil error:nil];
        [[NSFileManager defaultManager] createDirectoryAtPath:[targetDataDir stringByAppendingPathComponent:@"Documents"] withIntermediateDirectories:YES attributes:nil error:nil];
        [[NSFileManager defaultManager] createDirectoryAtPath:[targetDataDir stringByAppendingPathComponent:@"Library/Preferences"] withIntermediateDirectories:YES attributes:nil error:nil];
        [[NSFileManager defaultManager] createDirectoryAtPath:[targetDataDir stringByAppendingPathComponent:@"tmp"] withIntermediateDirectories:YES attributes:nil error:nil];
    }
    
    NSString *requestID = [[NSUUID UUID] UUIDString];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    
    // 关键突破：写入绝对不会受客态沙盒重定向隔离影响的物理文件 Documents/next_launch_container.plist
    if (docs) {
        NSString *nextLaunchPath = [docs stringByAppendingPathComponent:@"next_launch_container.plist"];
        NSDictionary *launchPayload = @{
            @"selected": folderName,
            @"selectedContainer": resolvedUUID,
            @"lastLaunchDataUUID": resolvedUUID,
            @"GnoixContainerLaunchRequestID": requestID,
            @"GnoixContainerLaunchRequestTime": @(now)
        };
        [launchPayload writeToFile:nextLaunchPath atomically:YES];
    }
    
    // 同时写入 UserDefaults
    [defaults setObject:folderName forKey:@"selected"];
    if (resolvedUUID.length) {
        [defaults setObject:resolvedUUID forKey:@"selectedContainer"];
        [defaults setObject:resolvedUUID forKey:@"lastLaunchDataUUID"];
    }
    [defaults setObject:requestID forKey:@"GnoixContainerLaunchRequestID"];
    [defaults setDouble:now forKey:@"GnoixContainerLaunchRequestTime"];
    [defaults setBool:NO forKey:@"LCKeepSelectedWhenQuit"];
    [defaults setBool:YES forKey:@"LCIgnoreJITOnLaunch"];
    [defaults synchronize];
    
    if (completionHandler) {
        completionHandler(YES);
    }
    
    // 立即执行自启交接
    [LCMachOHelper relaunchHostApp];
}

static void guest_performActionForShortcutItem(id self, SEL _cmd, UIApplication *app, UIApplicationShortcutItem *shortcutItem, void (^completionHandler)(BOOL)) {
    guest_handleShortcutItemAction(shortcutItem, completionHandler);
}

static void guest_scenePerformActionForShortcutItem(id self, SEL _cmd, UIWindowScene *scene, UIApplicationShortcutItem *shortcutItem, void (^completionHandler)(BOOL)) {
    guest_handleShortcutItemAction(shortcutItem, completionHandler);
}

static void injectShortcutInterceptor(Class targetClass, SEL sel, BOOL isSceneAction) {
    if (!targetClass || !sel) return;
    
    // 使用静态集合按 "ClassName#selectorName" 去重（严禁用临时 NSString 指针做 associatedObject key）
    static NSMutableSet<NSString *> *s_swizzledShortcutKeys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_swizzledShortcutKeys = [NSMutableSet set];
    });
    NSString *key = [NSString stringWithFormat:@"%@#%@", NSStringFromClass(targetClass), NSStringFromSelector(sel)];
    @synchronized(s_swizzledShortcutKeys) {
        if ([s_swizzledShortcutKeys containsObject:key]) {
            return;
        }
        [s_swizzledShortcutKeys addObject:key];
    }
    
    Method origMethod = class_getInstanceMethod(targetClass, sel);
    if (!origMethod) {
        // 类本身没有实现，直接动态添加
        if (isSceneAction) {
            class_addMethod(targetClass, sel, (IMP)guest_scenePerformActionForShortcutItem, "v@:@@@?");
        } else {
            class_addMethod(targetClass, sel, (IMP)guest_performActionForShortcutItem, "v@:@@@?");
        }
        NSLog(@"[GnoixContainer] ✅ 动态添加快捷菜单拦截器至类 %@, selector: %@", NSStringFromClass(targetClass), NSStringFromSelector(sel));
    } else {
        // 类本身已实现，进行 Swizzle 包装拦截（优先 class_addMethod 避免污染父类实现）
        __block IMP origIMP = method_getImplementation(origMethod);
        IMP newIMP = NULL;
        if (isSceneAction) {
            id block = ^(id self, UIWindowScene *scene, UIApplicationShortcutItem *item, void (^completion)(BOOL)) {
                if (item && [item.type hasPrefix:@"cn.oily.gnoix.container"]) {
                    guest_handleShortcutItemAction(item, completion);
                } else if (origIMP) {
                    ((void (*)(id, SEL, UIWindowScene *, UIApplicationShortcutItem *, void (^)(BOOL)))origIMP)(self, sel, scene, item, completion);
                }
            };
            newIMP = imp_implementationWithBlock(block);
        } else {
            id block = ^(id self, UIApplication *app, UIApplicationShortcutItem *item, void (^completion)(BOOL)) {
                if (item && [item.type hasPrefix:@"cn.oily.gnoix.container"]) {
                    guest_handleShortcutItemAction(item, completion);
                } else if (origIMP) {
                    ((void (*)(id, SEL, UIApplication *, UIApplicationShortcutItem *, void (^)(BOOL)))origIMP)(self, sel, app, item, completion);
                }
            };
            newIMP = imp_implementationWithBlock(block);
        }
        if (!class_addMethod(targetClass, sel, newIMP, method_getTypeEncoding(origMethod))) {
            method_setImplementation(origMethod, newIMP);
        }
        NSLog(@"[GnoixContainer] ✅ 成功 Swizzle 快捷菜单拦截器至类 %@, selector: %@", NSStringFromClass(targetClass), NSStringFromSelector(sel));
    }
}

static void injectGuestShortcutHandlers(Class targetClass) {
    if (!targetClass) return;
    injectShortcutInterceptor(targetClass, @selector(application:performActionForShortcutItem:completionHandler:), NO);
    injectShortcutInterceptor(targetClass, NSSelectorFromString(@"windowScene:performActionForShortcutItem:completionHandler:"), YES);
    injectShortcutInterceptor(targetClass, NSSelectorFromString(@"scene:performActionForShortcutItem:completionHandler:"), YES);
}

static id lc_guest_configurationForConnectingSceneSession(id self, SEL _cmd, UIApplication *application, UISceneSession *connectingSceneSession, UISceneConnectionOptions *options) {
    Class configCls = NSClassFromString(@"UISceneConfiguration");
    if (!configCls) return nil;
    SEL initSel = NSSelectorFromString(@"initWithName:sessionRole:");
    id config = ((id (*)(id, SEL, NSString *, NSString *))objc_msgSend)([configCls alloc], initSel, @"Default Configuration", connectingSceneSession.role);
    Class sceneDelegateClass = NSClassFromString(@"GnoixSceneDelegate") ?: NSClassFromString(@"GnoixHostUI.SceneDelegate") ?: NSClassFromString(@"Gnoix.SceneDelegate");
    if (sceneDelegateClass && [config respondsToSelector:@selector(setDelegateClass:)]) {
        ((void (*)(id, SEL, Class))objc_msgSend)(config, @selector(setDelegateClass:), sceneDelegateClass);
    }
    LCGuestLog(@"🛡️ [SceneCompat] 成功向 FrontBoard 派发兼容 UISceneConfiguration: %@", config);
    return config;
}

static void lc_patchGuestAppDelegateForSceneCompatibility(Class delegateClass) {
    if (!delegateClass) return;
    SEL sceneConfigSel = NSSelectorFromString(@"application:configurationForConnectingSceneSession:options:");
    if (!class_getInstanceMethod(delegateClass, sceneConfigSel)) {
        class_addMethod(delegateClass, sceneConfigSel, (IMP)lc_guest_configurationForConnectingSceneSession, "@@:@@@");
        LCGuestLog(@"🛡️ 成功为客态 AppDelegate [%@] 注入 UISceneConfiguration 兼容桥接", NSStringFromClass(delegateClass));
    }
}

static BOOL (*orig_guest_didFinishLaunching)(id, SEL, UIApplication *, NSDictionary *) = NULL;

static void lc_assignWindowToDelegateIfNeeded(id targetDelegate, UIWindow *win) {
    if (!targetDelegate || !win) return;
    if ([targetDelegate respondsToSelector:@selector(setWindow:)]) {
        @try {
            [targetDelegate performSelector:@selector(setWindow:) withObject:win];
        } @catch (NSException *e) {}
    } else {
        @try {
            [targetDelegate setValue:win forKey:@"window"];
        } @catch (NSException *e) {}
    }
}

static void lc_hydrateGuestWindowPostFlight(id delegate) {
    if (!delegate) return;
    static BOOL s_isHydrating = NO;
    static BOOL s_hasHydrated = NO;
    if (s_isHydrating || s_hasHydrated) return;
    s_isHydrating = YES;

    @try {
        // 检查 delegate 是否已具备有效的 window 且带有 rootViewController
        UIWindow *currentWin = nil;
        if ([delegate respondsToSelector:@selector(window)]) {
            @try {
                currentWin = [delegate window];
            } @catch (NSException *e) {}
        }
        if (!currentWin) {
            @try {
                id val = [delegate valueForKey:@"window"];
                if ([val isKindOfClass:[UIWindow class]]) {
                    currentWin = (UIWindow *)val;
                }
            } @catch (NSException *e) {}
        }

        // 若客态原生 didFinishLaunchingWithOptions 已创建 window 且 rootViewController 就绪，无需兜底
        if (currentWin && currentWin.rootViewController != nil) {
            s_hasHydrated = YES;
            GnoixWriteContainerBootLog([NSString stringWithFormat:@"🪟 [PostLaunch] 客态原生窗口已就绪，跳过兜底水合: %@ -> %@", currentWin, NSStringFromClass([currentWin.rootViewController class])]);
            return;
        }

        // 解析当前客态应用根路径
        NSString *appPath = lc_resolveEffectiveGuestAppPath();
        NSBundle *guestBundle = nil;
        NSDictionary *infoPlist = nil;
        if (appPath.length && [[NSFileManager defaultManager] fileExistsAtPath:appPath]) {
            guestBundle = [NSBundle bundleWithPath:appPath];
            NSString *plistPath = [appPath stringByAppendingPathComponent:@"Info.plist"];
            infoPlist = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        }
        if (!guestBundle) {
            guestBundle = [NSBundle mainBundle];
        }

        // 若客态自带 UIApplicationSceneManifest（如 PiliPlus / 小果影视），其自身 SceneDelegate 会创建窗口，
        // 绝不在此处水合 Storyboard，避免多出重复的 FlutterViewController 窗口！
        if ([infoPlist[@"UIApplicationSceneManifest"] isKindOfClass:[NSDictionary class]]) {
            s_hasHydrated = YES;
            return;
        }

        // 尝试从客态 Info.plist 解析主 Storyboard
        BOOL isPad = (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad);
        NSString *storyboardName = nil;
        if (isPad) {
            storyboardName = infoPlist[@"UIMainStoryboardFile~ipad"] ?: infoPlist[@"NSMainStoryboardFile~ipad"];
        }
        if (!storyboardName.length) {
            storyboardName = infoPlist[@"UIMainStoryboardFile~iphone"] ?: infoPlist[@"NSMainStoryboardFile~iphone"] ?:
                             infoPlist[@"UIMainStoryboardFile"] ?: infoPlist[@"NSMainStoryboardFile"];
        }
        if (!storyboardName.length) {
            // 兜底：检测是否存在 Main.storyboardc
            if ([guestBundle pathForResource:@"Main" ofType:@"storyboardc"] != nil ||
                (appPath.length && [[NSFileManager defaultManager] fileExistsAtPath:[appPath stringByAppendingPathComponent:@"Main.storyboardc"]]) ||
                (appPath.length && [[NSFileManager defaultManager] fileExistsAtPath:[appPath stringByAppendingPathComponent:@"Base.lproj/Main.storyboardc"]])) {
                storyboardName = @"Main";
            }
        }

        UIViewController *initialVC = nil;
        if (storyboardName.length) {
            NSArray<NSBundle *> *bundles = @[guestBundle, [NSBundle mainBundle]];
            for (NSBundle *b in bundles) {
                BOOL exists = [b pathForResource:storyboardName ofType:@"storyboardc"] != nil ||
                              [[NSFileManager defaultManager] fileExistsAtPath:[b.bundlePath stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.storyboardc", storyboardName]]] ||
                              [[NSFileManager defaultManager] fileExistsAtPath:[b.bundlePath stringByAppendingPathComponent:[NSString stringWithFormat:@"Base.lproj/%@.storyboardc", storyboardName]]];
                if (exists) {
                    @try {
                        UIStoryboard *sb = [UIStoryboard storyboardWithName:storyboardName bundle:b];
                        initialVC = [sb instantiateInitialViewController];
                        if (initialVC) {
                            GnoixWriteContainerBootLog([NSString stringWithFormat:@"🎨 [PostLaunch] 成功在 didFinishLaunching 后从 Storyboard [%@] 实例化初始控制器: %@", storyboardName, NSStringFromClass([initialVC class])]);
                            break;
                        }
                    } @catch (NSException *e) {
                        GnoixWriteContainerBootLog([NSString stringWithFormat:@"⚠️ [PostLaunch] Storyboard 实例化异常: %@", e]);
                    }
                }
            }
        }

        if (initialVC) {
            if (!currentWin) {
                CGRect screenBounds = [UIScreen mainScreen].bounds;
                currentWin = [[UIWindow alloc] initWithFrame:screenBounds];
            }
            currentWin.rootViewController = initialVC;
            currentWin.hidden = NO;
            currentWin.alpha = 1.0;

            lc_assignWindowToDelegateIfNeeded(delegate, currentWin);
            id appDel = [UIApplication sharedApplication].delegate;
            if (appDel && appDel != delegate) {
                lc_assignWindowToDelegateIfNeeded(appDel, currentWin);
            }
            s_hasHydrated = YES;
            GnoixWriteContainerBootLog([NSString stringWithFormat:@"🪟 [PostLaunch] 成功在 didFinishLaunching 后兜底装载客态主窗口与 RootViewController: %@ -> %@", currentWin, NSStringFromClass([initialVC class])]);
        }
    } @finally {
        s_isHydrating = NO;
    }
}

static BOOL lc_guest_didFinishLaunchingWithOptions(id self, SEL _cmd, UIApplication *app, NSDictionary *opts) {
    // 对齐 iOS 原生无 SceneManifest 生命周期：
    // 对于无 SceneManifest 的 FlutterAppDelegate（如 AniCh / Lanerc），iOS 原生会先加载 Main.storyboard
    // 创建 FlutterViewController，再调用 didFinishLaunchingWithOptions 里的 GeneratedPluginRegistrant.register(with: self)；
    // 若拖到 didFinishLaunching 之后才创建 FlutterViewController，所有 Flutter 插件（含视频播放器）都会注册到 nil 导致 MissingPluginException！
    // 非 Flutter 应用（如全能浏览器）则保持后置水合，先让原生 SDK 完成初始化。
    Class flutterAppDelCls = NSClassFromString(@"FlutterAppDelegate");
    BOOL isFlutterApp = (flutterAppDelCls != nil && [self isKindOfClass:flutterAppDelCls]);
    if (isFlutterApp) {
        @try {
            lc_hydrateGuestWindowPostFlight(self);
        } @catch (NSException *e) {
            GnoixWriteContainerBootLog([NSString stringWithFormat:@"⚠️ [PreLaunch-Flutter] 水合异常: %@", e]);
        }
    }

    BOOL result = YES;
    if (orig_guest_didFinishLaunching && orig_guest_didFinishLaunching != (void *)lc_guest_didFinishLaunchingWithOptions) {
        @try {
            result = orig_guest_didFinishLaunching(self, _cmd, app, opts);
        } @catch (NSException *e) {
            GnoixWriteContainerBootLog([NSString stringWithFormat:@"🛡️ 拦截客态 didFinishLaunchingWithOptions 抛出的 OC 异常: %@", e]);
        }
    }

    // 非 Flutter 老应用：客态生命周期执行完毕后，仅在仍无 window / rootViewController 时后置兜底水合
    if (!isFlutterApp) {
        @try {
            lc_hydrateGuestWindowPostFlight(self);
        } @catch (NSException *e) {
            GnoixWriteContainerBootLog([NSString stringWithFormat:@"⚠️ [PostLaunch] 后置兜底水合异常: %@", e]);
        }
    }

    // 成功跑完启动生命周期，主动清理 container_launch_in_progress.flag，消除后续启动时的误报
    NSString *docs = [LCMachOHelper realHostDocumentsDirectory];
    if (docs.length > 0) {
        NSString *flagPath = [docs stringByAppendingPathComponent:@"container_launch_in_progress.flag"];
        [[NSFileManager defaultManager] removeItemAtPath:flagPath error:nil];
    }

    return result;
}

static void lc_patchGuestAppDelegateForLaunchPreFlight(Class delegateClass) {
    if (!delegateClass) return;
    SEL launchSel = @selector(application:didFinishLaunchingWithOptions:);
    Method m = class_getInstanceMethod(delegateClass, launchSel);
    if (!m) return;

    IMP currentIMP = method_getImplementation(m);
    if (!currentIMP || currentIMP == (IMP)lc_guest_didFinishLaunchingWithOptions) {
        return;
    }
    if (orig_guest_didFinishLaunching != NULL) {
        return;
    }

    orig_guest_didFinishLaunching = (BOOL (*)(id, SEL, UIApplication *, NSDictionary *))currentIMP;
    method_setImplementation(m, (IMP)lc_guest_didFinishLaunchingWithOptions);
    GnoixWriteContainerBootLog([NSString stringWithFormat:@"🛡️ 成功为客态 AppDelegate [%@] 挂载 didFinishLaunchingWithOptions 后置水合与生命周期守护钩子", NSStringFromClass(delegateClass)]);
}

- (void)lc_setDelegate:(id<UIApplicationDelegate>)delegate {
    static BOOL s_isSettingDelegate = NO;
    if (s_isSettingDelegate) {
        [self lc_setDelegate:delegate];
        return;
    }
    s_isSettingDelegate = YES;
    @try {
        if (delegate) {
            Class delegateClass = [delegate class];
            LCGuestLog(@"📱 沙盒应用 setDelegate: 被调用，目标 Delegate: %@", NSStringFromClass(delegateClass));
            injectGuestShortcutHandlers(delegateClass);
            lc_patchGuestAppDelegateForSceneCompatibility(delegateClass);
            lc_patchGuestAppDelegateForLaunchPreFlight(delegateClass);
        }
        [self lc_setDelegate:delegate];
    } @finally {
        s_isSettingDelegate = NO;
    }
}

@end

@interface UIScene (LCGuestSceneHooks)
- (void)lc_setSceneDelegate:(id<UISceneDelegate>)delegate;
@end

@implementation UIScene (LCGuestSceneHooks)
- (void)lc_setSceneDelegate:(id<UISceneDelegate>)delegate {
    if (delegate) {
        Class delegateClass = [delegate class];
        LCGuestLog(@"📱 沙盒应用 UIScene setDelegate: 被调用，目标 Delegate: %@", NSStringFromClass(delegateClass));
        injectGuestShortcutHandlers(delegateClass);
    }
    [self lc_setSceneDelegate:delegate];
}
@end


// MARK: - 客态原生崩溃黑匣子 (致命信号与未捕获异常全面捕获落盘)

static struct sigaction orig_sigaction_abrt;
static struct sigaction orig_sigaction_segv;
static struct sigaction orig_sigaction_bus;
static struct sigaction orig_sigaction_ill;
static struct sigaction orig_sigaction_fpe;
static struct sigaction orig_sigaction_trap;
static NSUncaughtExceptionHandler *orig_uncaught_exception_handler = NULL;

static void lc_uncaught_exception_handler(NSException *exception) {
    if (!exception) return;
    NSMutableString *crashLog = [NSMutableString stringWithFormat:@"💥 [Guest Uncaught Exception] %@: %@\n", exception.name, exception.reason];
    [crashLog appendFormat:@"PID: %d, Thread: %p\n", getpid(), (void *)pthread_self()];
    if (exception.userInfo) {
        [crashLog appendFormat:@"UserInfo: %@\n", exception.userInfo];
    }
    [crashLog appendString:@"Call Stack:\n"];
    for (NSString *symbol in exception.callStackSymbols) {
        [crashLog appendFormat:@"  %@\n", symbol];
    }

    NSString *docs = [LCMachOHelper realHostDocumentsDirectory];
    if (docs) {
        NSString *crashFile = [docs stringByAppendingPathComponent:@"GnoixGuestCrash.txt"];
        [crashLog writeToFile:crashFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    NSLog(@"%@", crashLog);
    GnoixWriteContainerBootLog(crashLog);

    if (orig_uncaught_exception_handler) {
        orig_uncaught_exception_handler(exception);
    }
}

static void lc_crash_signal_handler(int sig, siginfo_t *info, void *context) {
    void *callstack[128];
    int frames = backtrace(callstack, 128);
    char **strs = backtrace_symbols(callstack, frames);
    
    NSMutableString *crashLog = [NSMutableString stringWithFormat:@"💥 [Guest Crash] 捕获到客态致命信号 %d (%s) at address %p\n", sig, strsignal(sig), info ? info->si_addr : NULL];
    [crashLog appendFormat:@"PID: %d, Thread: %p\n", getpid(), (void *)pthread_self()];
    [crashLog appendString:@"Call Stack:\n"];
    if (strs) {
        for (int i = 0; i < frames; ++i) {
            [crashLog appendFormat:@"  [%02d] %s\n", i, strs[i]];
        }
        free(strs);
    }
    
    NSString *docs = [LCMachOHelper realHostDocumentsDirectory];
    if (docs) {
        NSString *crashFile = [docs stringByAppendingPathComponent:@"GnoixGuestCrash.txt"];
        [crashLog writeToFile:crashFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    NSLog(@"%@", crashLog);
    GnoixWriteContainerBootLog(crashLog);
    
    signal(sig, SIG_DFL);
    raise(sig);
}

static void LCInstallGuestCrashHandler(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        orig_uncaught_exception_handler = NSGetUncaughtExceptionHandler();
        NSSetUncaughtExceptionHandler(&lc_uncaught_exception_handler);

        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_sigaction = lc_crash_signal_handler;
        sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
        sigemptyset(&sa.sa_mask);
        
        sigaction(SIGABRT, &sa, &orig_sigaction_abrt);
        sigaction(SIGSEGV, &sa, &orig_sigaction_segv);
        sigaction(SIGBUS, &sa, &orig_sigaction_bus);
        sigaction(SIGILL, &sa, &orig_sigaction_ill);
        sigaction(SIGFPE, &sa, &orig_sigaction_fpe);
        sigaction(SIGTRAP, &sa, &orig_sigaction_trap);
        GnoixWriteContainerBootLog(@"🛡️ 成功部署客态进程崩溃黑匣子 (SIGABRT/SIGSEGV/SIGBUS/SIGILL/SIGTRAP & NSException 守护)");
    });
}

// MARK: - 客态安全断言防护拦截 (杜绝第三方库/UIKit 内部断言触发 SIGTRAP 闪退)

@interface NSAssertionHandler (LCGuestSafeAssertion)
- (void)lc_safe_handleFailureInMethod:(SEL)selector object:(id)object file:(NSString *)fileName lineNumber:(NSInteger)line description:(NSString *)format, ...;
- (void)lc_safe_handleFailureInFunction:(NSString *)functionName file:(NSString *)fileName lineNumber:(NSInteger)line description:(NSString *)format, ...;
@end

@implementation NSAssertionHandler (LCGuestSafeAssertion)

- (void)lc_safe_handleFailureInMethod:(SEL)selector object:(id)object file:(NSString *)fileName lineNumber:(NSInteger)line description:(NSString *)format, ... {
    NSString *desc = nil;
    if (format) {
        va_list args;
        va_start(args, format);
        desc = [[NSString alloc] initWithFormat:format arguments:args];
        va_end(args);
    }
    LCGuestLog(@"🛡️ [断言守护拦截] [%@ %@] - %@ (%@:%ld)",
               NSStringFromClass([object class]), NSStringFromSelector(selector), desc ?: @"(null)", fileName.lastPathComponent, (long)line);
}

- (void)lc_safe_handleFailureInFunction:(NSString *)functionName file:(NSString *)fileName lineNumber:(NSInteger)line description:(NSString *)format, ... {
    NSString *desc = nil;
    if (format) {
        va_list args;
        va_start(args, format);
        desc = [[NSString alloc] initWithFormat:format arguments:args];
        va_end(args);
    }
    LCGuestLog(@"🛡️ [断言守护拦截-C函数] %@ - %@ (%@:%ld)",
               functionName ?: @"unknown", desc ?: @"(null)", fileName.lastPathComponent, (long)line);
}

@end

// MARK: - iOS 18+ QMUI 导航栏精准定点适配

static UIView *lc_safe_qmui_contentView(UINavigationBar *selfBar, SEL _cmd) {
    if (!selfBar || ![selfBar isKindOfClass:[UIView class]]) return nil;
    for (UIView *subview in selfBar.subviews) {
        NSString *subCls = NSStringFromClass(subview.class);
        if ([subCls containsString:@"ContentView"] || [subCls containsString:@"BarContentView"]) {
            return subview;
        }
    }
    for (UIView *subview in selfBar.subviews) {
        for (UIView *nested in subview.subviews) {
            NSString *nestedCls = NSStringFromClass(nested.class);
            if ([nestedCls containsString:@"ContentView"] || [nestedCls containsString:@"BarContentView"]) {
                return nested;
            }
        }
    }
    // 严禁回退返回 selfBar.subviews.firstObject (_UIBarBackground 顶到 y=-59 状态栏区域，会导致企业微信导航栏顶入状态栏且布局高度错位)
    return nil;
}

@interface UINavigationBar (GnoixQMUIContentView)
- (UIView *)qmui_contentView;
@end

@implementation UINavigationBar (GnoixQMUIContentView)
- (UIView *)qmui_contentView {
    return lc_safe_qmui_contentView(self, @selector(qmui_contentView));
}
@end

static UIView *lc_safe_navBarVisualProvider_contentView(id self, SEL _cmd) {
    if (!self) return nil;
    UINavigationBar *bar = nil;
    if ([self respondsToSelector:@selector(navigationBar)]) {
        @try {
            bar = [self performSelector:@selector(navigationBar)];
        } @catch (id ex) {}
    }
    if (!bar) {
        Ivar ivar = class_getInstanceVariable([self class], "_navigationBar");
        if (ivar) {
            id val = object_getIvar(self, ivar);
            if ([val isKindOfClass:[UINavigationBar class]]) {
                bar = (UINavigationBar *)val;
            }
        }
    }
    if (bar && [bar isKindOfClass:[UIView class]]) {
        return lc_safe_qmui_contentView(bar, _cmd);
    }
    // 找不到关联的 navigationBar 时坚决返回 nil，绝对不跨 Window/Scene 抢占其他界面的视图，避免污染消息 Cell 层级！
    return nil;
}

static void lc_patchQMUICompatibilityIfNeeded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class navBarClass = [UINavigationBar class];
        
        // 1. 在 UINavigationBar 上注入/替换 qmui_contentView，从根源上阻止 QMUI 执行抛出异常的 KVC
        SEL qmuiSel = NSSelectorFromString(@"qmui_contentView");
        Method qmuiMethod = class_getInstanceMethod(navBarClass, qmuiSel);
        if (qmuiMethod) {
            method_setImplementation(qmuiMethod, (IMP)lc_safe_qmui_contentView);
            LCGuestLog(@"🛡️ 成功对齐客态 UINavigationBar.qmui_contentView 为 iOS 18+ 安全遍历实现");
        } else {
            class_addMethod(navBarClass, qmuiSel, (IMP)lc_safe_qmui_contentView, "@@:");
            LCGuestLog(@"🛡️ 成功预先注入 UINavigationBar.qmui_contentView 安全防线");
        }
        
        // 2. 静态加固 UINavigationBar 专用的 VisualProvider 类，严格杜绝实例化临时视图污染 UIKit 单例
        NSArray<NSString *> *targetVPs = @[
            @"UIKit._UINavigationBarVisualProviderModernIOSSwift",
            @"_UINavigationBarVisualProviderModernIOSSwift",
            @"_UINavigationBarVisualProviderModernIOS",
            @"_UINavigationBarVisualProvider",
            @"_UINavigationBarVisualProviderIOS"
        ];
        for (NSString *name in targetVPs) {
            Class c = NSClassFromString(name);
            if (c) {
                if (!class_getInstanceMethod(c, @selector(contentView))) {
                    class_addMethod(c, @selector(contentView), (IMP)lc_safe_navBarVisualProvider_contentView, "@@:");
                }
                if (!class_getInstanceMethod(c, @selector(_contentView))) {
                    class_addMethod(c, @selector(_contentView), (IMP)lc_safe_navBarVisualProvider_contentView, "@@:");
                }
                GnoixWriteContainerBootLog([NSString stringWithFormat:@"🛡️ 仅为导航栏专用 VisualProvider [%@] 安装安全 contentView 桥接", name]);
            }
        }
    });
}

// MARK: - UIDocumentPicker 安全桥接与文件跨沙盒打开兼容保护

@interface NSUserDefaults (GnoixLCMainBundleForward)
+ (NSBundle *)lcMainBundle;
@end

typedef struct __SecTask *SecTaskRef;
extern SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement, CFErrorRef *error);

static id (*g_orig_picker_initWithDocumentTypes)(id, SEL, NSArray *, NSUInteger) = NULL;
static id (*g_orig_picker_initForOpeningContentTypes)(id, SEL, NSArray *, BOOL) = NULL;
static id (*g_orig_picker_initForOpeningContentTypesSingle)(id, SEL, NSArray *) = NULL;
static void (*g_orig_picker_setAllowsMultipleSelection)(id, SEL, BOOL) = NULL;
static void (*g_orig_picker_setDelegate)(id, SEL, id) = NULL;
static NSUInteger (*g_orig_picker_documentPickerMode)(id, SEL) = NULL;
static void (*g_orig_picker_viewWillAppear)(id, SEL, BOOL) = NULL;
static id (*g_orig_browser_initForOpeningContentTypes)(id, SEL, NSArray *) = NULL;
static id (*g_orig_uttype_typeWithIdentifier)(id, SEL, NSString *) = NULL;
static BOOL (*g_orig_nsurl_startAccessingSecurityScopedResource)(id, SEL) = NULL;
static void (*g_orig_docConfig_setHostIdentifier)(id, SEL, NSString *) = NULL;

static const char *kLCOriginalPickerModeKey = "kLCOriginalPickerModeKey";
static const char *kLCPickerInPlaceKey = "kLCPickerInPlaceKey";

static void lc_captureAppleDocumentPickerIMPs(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class pickerClass = [UIDocumentPickerViewController class];
        if (pickerClass) {
            Method mDel = class_getInstanceMethod(pickerClass, @selector(setDelegate:));
            if (mDel) {
                g_orig_picker_setDelegate = (void (*)(id, SEL, id))method_getImplementation(mDel);
            }
            Method mMulti = class_getInstanceMethod(pickerClass, @selector(setAllowsMultipleSelection:));
            if (mMulti) {
                g_orig_picker_setAllowsMultipleSelection = (void (*)(id, SEL, BOOL))method_getImplementation(mMulti);
            }
            Method mMode = class_getInstanceMethod(pickerClass, NSSelectorFromString(@"documentPickerMode"));
            if (mMode) {
                g_orig_picker_documentPickerMode = (NSUInteger (*)(id, SEL))method_getImplementation(mMode);
            }
            Method mViewWillAppear = class_getInstanceMethod(pickerClass, @selector(viewWillAppear:));
            if (mViewWillAppear) {
                g_orig_picker_viewWillAppear = (void (*)(id, SEL, BOOL))method_getImplementation(mViewWillAppear);
            }
            Method mOldInit = class_getInstanceMethod(pickerClass, NSSelectorFromString(@"initWithDocumentTypes:inMode:"));
            if (mOldInit) {
                g_orig_picker_initWithDocumentTypes = (id (*)(id, SEL, NSArray *, NSUInteger))method_getImplementation(mOldInit);
            }
            if (@available(iOS 14.0, *)) {
                Method mNewInit = class_getInstanceMethod(pickerClass, @selector(initForOpeningContentTypes:asCopy:));
                if (mNewInit) {
                    g_orig_picker_initForOpeningContentTypes = (id (*)(id, SEL, NSArray *, BOOL))method_getImplementation(mNewInit);
                }
                Method mNewInitSingle = class_getInstanceMethod(pickerClass, @selector(initForOpeningContentTypes:));
                if (mNewInitSingle) {
                    g_orig_picker_initForOpeningContentTypesSingle = (id (*)(id, SEL, NSArray *))method_getImplementation(mNewInitSingle);
                }
            }
        }

        if (@available(iOS 14.0, *)) {
            Class browserCls = NSClassFromString(@"UIDocumentBrowserViewController");
            if (browserCls) {
                Method mBrowserInit = class_getInstanceMethod(browserCls, @selector(initForOpeningContentTypes:));
                if (mBrowserInit) {
                    g_orig_browser_initForOpeningContentTypes = (id (*)(id, SEL, NSArray *))method_getImplementation(mBrowserInit);
                }
            }
            Class utTypeCls = [UTType class];
            if (utTypeCls) {
                Method mTypeWithId = class_getClassMethod(utTypeCls, @selector(typeWithIdentifier:));
                if (mTypeWithId) {
                    g_orig_uttype_typeWithIdentifier = (id (*)(id, SEL, NSString *))method_getImplementation(mTypeWithId);
                }
            }
        }
        
        Method mURLScope = class_getInstanceMethod([NSURL class], @selector(startAccessingSecurityScopedResource));
        if (mURLScope) {
            g_orig_nsurl_startAccessingSecurityScopedResource = (BOOL (*)(id, SEL))method_getImplementation(mURLScope);
        }
        
        // 主动加载延迟框架，避免 NSClassFromString(@"DOCConfiguration") 返回 Nil 导致 setHostIdentifier: 未被 Hook
        dlopen("/System/Library/PrivateFrameworks/DocumentManagerCore.framework/DocumentManagerCore", RTLD_LAZY);
        dlopen("/System/Library/PrivateFrameworks/DocumentManager.framework/DocumentManager", RTLD_LAZY);
        Class docConfigCls = NSClassFromString(@"DOCConfiguration");
        if (!docConfigCls) {
            dlopen("/System/Library/PrivateFrameworks/DocumentManagerCore.framework/DocumentManagerCore", RTLD_LAZY);
            dlopen("/System/Library/PrivateFrameworks/DocumentManager.framework/DocumentManager", RTLD_LAZY);
            docConfigCls = NSClassFromString(@"DOCConfiguration");
        }
        if (docConfigCls) {
            Method mHostId = class_getInstanceMethod(docConfigCls, NSSelectorFromString(@"setHostIdentifier:"));
            if (mHostId) {
                g_orig_docConfig_setHostIdentifier = (void (*)(id, SEL, NSString *))method_getImplementation(mHostId);
            }
        }
        
        LCGuestLog(@"🛡️ 已捕获 UIKit 原生 UIDocumentPicker IMP (initOld=%p, initNew=%p, multi=%p, del=%p, mode=%p, urlScope=%p, docHost=%p)",
                   g_orig_picker_initWithDocumentTypes,
                   g_orig_picker_initForOpeningContentTypes,
                   g_orig_picker_setAllowsMultipleSelection,
                   g_orig_picker_setDelegate,
                   g_orig_picker_documentPickerMode,
                   g_orig_nsurl_startAccessingSecurityScopedResource,
                   g_orig_docConfig_setHostIdentifier);
    });
}

static BOOL lc_typesIncludeFolder(NSArray *types) {
    if (![types isKindOfClass:[NSArray class]] || types.count == 0) return NO;
    for (id item in types) {
        if (@available(iOS 14.0, *)) {
            if ([item isKindOfClass:[UTType class]]) {
                UTType *ut = (UTType *)item;
                if ([ut isEqual:UTTypeFolder] || [ut.identifier isEqualToString:@"public.directory"] || [ut.identifier isEqualToString:@"public.folder"]) {
                    return YES;
                }
            }
        }
        if ([item isKindOfClass:[NSString class]]) {
            NSString *str = (NSString *)item;
            if ([str isEqualToString:@"public.folder"] || [str isEqualToString:@"public.directory"]) {
                return YES;
            }
        }
    }
    return NO;
}

static NSArray<UTType *> *lc_convertTypesToUTTypes(NSArray *types) {
    if (@available(iOS 14.0, *)) {
        // 1:1 严格对齐官方 LiveContainer TweakLoader.dylib (_NSFMGuestHooksInit 0x41e0):
        // 统一使用 @[UTTypeItem, UTTypeFolder]（若明确仅选文件夹则使用 @[UTTypeFolder]），
        // 绝不将客态私有的未在宿主 Info.plist 注册的 UTType 传给 DocumentManager XPC 服务，彻底解决部分应用文件灰显无法选择的问题！
        if ([types isKindOfClass:[NSArray class]] && types.count == 1 && lc_typesIncludeFolder(types)) {
            return @[UTTypeFolder];
        }
        return @[UTTypeItem, UTTypeFolder];
    }
    return @[];
}

static NSArray<NSURL *> *lc_resolveAccessibleURLs(UIDocumentPickerViewController * _Nullable controller, NSArray<NSURL *> *urls) {
    if (!urls || urls.count == 0) return urls;
    NSMutableArray<NSURL *> *safeURLs = [NSMutableArray arrayWithCapacity:urls.count];
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!docs || docs.length == 0) {
        docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    }
    NSString *importedRoot = [docs stringByAppendingPathComponent:@"LCImportedFiles"];
    NSString *guestInbox = [docs stringByAppendingPathComponent:@"Inbox"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:importedRoot withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:guestInbox withIntermediateDirectories:YES attributes:nil error:nil];
    
    BOOL requestedInPlace = controller ? [objc_getAssociatedObject(controller, kLCPickerInPlaceKey) boolValue] : NO;
    static NSUInteger sImportCounter = 0;
    
    for (NSURL *origURL in urls) {
        if (![origURL isKindOfClass:[NSURL class]]) {
            [safeURLs addObject:origURL];
            continue;
        }
        
        NSString *origPath = origURL.path;
        if ([origPath hasPrefix:importedRoot] && [fm isReadableFileAtPath:origPath]) {
            // 已经是由我们持久化转存过的安全路径，避免二次重复拷贝
            [safeURLs addObject:origURL];
            continue;
        }
        
        BOOL didStartScope = NO;
        if ([origURL respondsToSelector:@selector(startAccessingSecurityScopedResource)]) {
            didStartScope = [origURL startAccessingSecurityScopedResource];
        }
        
        BOOL isInboxTempCopy = ([origPath containsString:@"-Inbox/"] || [origPath containsString:@"/tmp/"]);
        BOOL isDir = NO;
        BOOL fmExists = (origPath.length > 0) && [fm fileExistsAtPath:origPath isDirectory:&isDir];
        struct stat st;
        BOOL lstatExists = (origPath.length > 0) && (lstat([origPath fileSystemRepresentation], &st) == 0);
        if (!isDir && lstatExists && S_ISDIR(st.st_mode)) {
            isDir = YES;
        }
        
        // 关键兼容修复（针对 WQFiles / GestaltX / 文件管理器等原位访问工具）：
        // 若应用请求了原位访问 (asCopy=NO / UIDocumentPickerModeOpen) 或选中了目录/符号链接，且并非 UIKit -Inbox 临时副本，
        // 则保持 Security-Scoped 权限开启并直接返回原始原位 NSURL，避免拷贝到 LCImportedFiles 导致无法原位读写系统文件！
        if ((requestedInPlace || isDir) && !isInboxTempCopy && (fmExists || lstatExists)) {
            LCGuestLog(@"📂 [DocumentPickerSafeBridge] 保留原位 URL 引用 (inPlace=%d, isDir=%d, scope=%d): %@",
                       requestedInPlace, isDir, didStartScope, origPath);
            [safeURLs addObject:origURL];
            continue;
        }
        
        // 针对 asCopy=YES 或 UIKit -Inbox 临时副本，转存至沙盒 Documents/LCImportedFiles 防止回调返回后被 UIKit 自动清理：
        NSString *filename = origURL.lastPathComponent;
        if (!filename || filename.length == 0) {
            filename = @"imported_file";
        }
        sImportCounter++;
        NSString *slotFolder = [NSString stringWithFormat:@"%lld_%lu", (long long)([[NSDate date] timeIntervalSince1970] * 1000), (unsigned long)sImportCounter];
        NSString *slotDir = [importedRoot stringByAppendingPathComponent:slotFolder];
        [fm createDirectoryAtPath:slotDir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *destPath = [slotDir stringByAppendingPathComponent:filename];
        
        NSError *copyErr = nil;
        [fm removeItemAtPath:destPath error:nil];
        BOOL copied = NO;
        if (origPath.length > 0) {
            copied = [fm copyItemAtPath:origPath toPath:destPath error:&copyErr];
        }
        if (!copied) {
            NSData *data = [NSData dataWithContentsOfURL:origURL options:NSDataReadingMappedIfSafe error:&copyErr];
            if (data) {
                copied = [data writeToFile:destPath atomically:YES];
            }
        }
        if (!copied) {
            __block BOOL coordCopied = NO;
            NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
            NSError *coordErr = nil;
            [coordinator coordinateReadingItemAtURL:origURL options:NSFileCoordinatorReadingWithoutChanges error:&coordErr byAccessor:^(NSURL * _Nonnull newURL) {
                if (newURL.path.length > 0) {
                    coordCopied = [fm copyItemAtPath:newURL.path toPath:destPath error:nil];
                }
                if (!coordCopied) {
                    NSData *d = [NSData dataWithContentsOfURL:newURL];
                    if (d) {
                        coordCopied = [d writeToFile:destPath atomically:YES];
                    }
                }
            }];
            copied = coordCopied;
        }
        
        if (didStartScope && [origURL respondsToSelector:@selector(stopAccessingSecurityScopedResource)]) {
            [origURL stopAccessingSecurityScopedResource];
        }
        
        if (copied && [fm fileExistsAtPath:destPath]) {
            chmod([destPath fileSystemRepresentation], 0644);
            // 同步在 Documents/Inbox 下保留一份同名副本，兼容部分直接按文件名扫描 Documents/Inbox 的应用
            NSString *inboxCopyPath = [guestInbox stringByAppendingPathComponent:filename];
            if (![inboxCopyPath isEqualToString:origPath]) {
                [fm removeItemAtPath:inboxCopyPath error:nil];
                [fm copyItemAtPath:destPath toPath:inboxCopyPath error:nil];
            }
            unsigned long long fileSize = [[fm attributesOfItemAtPath:destPath error:nil] fileSize];
            LCGuestLog(@"📂 [DocumentPickerSafeBridge] 成功将所选文件持久化至客态沙盒 (%llu bytes): %@ -> %@", fileSize, origPath, destPath);
            [safeURLs addObject:[NSURL fileURLWithPath:destPath]];
        } else {
            LCGuestLog(@"⚠️ [DocumentPickerSafeBridge] 转存外部文件失败 (err=%@): %@", copyErr, origPath);
            [safeURLs addObject:origURL];
        }
    }
    return [safeURLs copy];
}

static Class lc_classDefiningInstanceMethod(Class cls, SEL sel) {
    if (!cls || !sel) return nil;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return nil;
    Class curr = cls;
    while (curr) {
        Class sup = class_getSuperclass(curr);
        if (!sup || class_getInstanceMethod(sup, sel) != m) {
            return curr;
        }
        curr = sup;
    }
    return cls;
}

static const char *kLCDocPickerDelegateMultiHookedKey = "kLCDocPickerDelegateMultiHookedKey";
static const char *kLCDocPickerDelegateSingleHookedKey = "kLCDocPickerDelegateSingleHookedKey";

static void lc_hookDocumentPickerDelegateClass(Class delClass) {
    if (!delClass) return;
    
    SEL selMultiple = @selector(documentPicker:didPickDocumentsAtURLs:);
    SEL selSingle = NSSelectorFromString(@"documentPicker:didPickDocumentAtURL:");
    
    Class defMultiCls = lc_classDefiningInstanceMethod(delClass, selMultiple);
    Class defSingleCls = lc_classDefiningInstanceMethod(delClass, selSingle);
    
    // 1. Hook didPickDocumentsAtURLs: (仅在真正定义该方法的类上 hook 唯一一次，杜绝父子类继承二次替换)
    if (defMultiCls && !objc_getAssociatedObject(defMultiCls, kLCDocPickerDelegateMultiHookedKey)) {
        objc_setAssociatedObject(defMultiCls, kLCDocPickerDelegateMultiHookedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        Method mMultiple = class_getInstanceMethod(defMultiCls, selMultiple);
        if (mMultiple) {
            void (*orig_impl)(id, SEL, id, id) = (void (*)(id, SEL, id, id))method_getImplementation(mMultiple);
            if (orig_impl) {
                IMP new_impl = imp_implementationWithBlock(^(id self, UIDocumentPickerViewController *controller, NSArray<NSURL *> *urls) {
                    NSArray<NSURL *> *safeURLs = lc_resolveAccessibleURLs(controller, urls);
                    LCGuestLog(@"📂 [UIDocumentPickerDelegate] 触发 didPickDocumentsAtURLs: target=%@ count=%lu url=%@",
                               NSStringFromClass([self class]), (unsigned long)safeURLs.count, safeURLs.firstObject.path);
                    orig_impl(self, selMultiple, controller, safeURLs);
                });
                method_setImplementation(mMultiple, new_impl);
                LCGuestLog(@"🛡️ 成功为客态代理类 [%@] 挂载 didPickDocumentsAtURLs: 安全访问桥", NSStringFromClass(defMultiCls));
            }
        }
    }
    
    // 2. Hook didPickDocumentAtURL: (iOS 8-11 经典单文件代理接口)
    if (defSingleCls && !objc_getAssociatedObject(defSingleCls, kLCDocPickerDelegateSingleHookedKey)) {
        objc_setAssociatedObject(defSingleCls, kLCDocPickerDelegateSingleHookedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        Method mSingle = class_getInstanceMethod(defSingleCls, selSingle);
        if (mSingle) {
            void (*orig_impl_single)(id, SEL, id, id) = (void (*)(id, SEL, id, id))method_getImplementation(mSingle);
            if (orig_impl_single) {
                IMP new_impl_single = imp_implementationWithBlock(^(id self, UIDocumentPickerViewController *controller, NSURL *url) {
                    NSArray<NSURL *> *safeURLs = lc_resolveAccessibleURLs(controller, url ? @[url] : @[]);
                    NSURL *safeURL = safeURLs.firstObject ?: url;
                    LCGuestLog(@"📂 [UIDocumentPickerDelegate] 触发 didPickDocumentAtURL: target=%@ url=%@",
                               NSStringFromClass([self class]), safeURL.path);
                    orig_impl_single(self, selSingle, controller, safeURL);
                });
                method_setImplementation(mSingle, new_impl_single);
                LCGuestLog(@"🛡️ 成功为客态代理类 [%@] 挂载 didPickDocumentAtURL: 安全访问桥", NSStringFromClass(defSingleCls));
            }
        }
    }
    
    // 3. 双向桥接：如果老应用（如企业微信部分旧模块）仅实现了单文件代理 didPickDocumentAtURL: 而未实现 didPickDocumentsAtURLs:，
    // 当我们底层升级为 iOS 14 initForOpeningContentTypes:asCopy: 后，UIKit 只会查找并调用 didPickDocumentsAtURLs:！
    // 因此必须动态补齐 didPickDocumentsAtURLs: 并自动转发给 didPickDocumentAtURL:！
    if (defSingleCls && !defMultiCls) {
        IMP bridgeToSingle = imp_implementationWithBlock(^(id self, UIDocumentPickerViewController *controller, NSArray<NSURL *> *urls) {
            NSArray<NSURL *> *safeURLs = lc_resolveAccessibleURLs(controller, urls);
            NSURL *firstURL = safeURLs.firstObject;
            LCGuestLog(@"📂 [UIDocumentPickerDelegate] 自动将 didPickDocumentsAtURLs: 桥接转发至老接口 didPickDocumentAtURL: (%@)", firstURL.path);
            if (firstURL && [self respondsToSelector:selSingle]) {
                ((void (*)(id, SEL, id, id))objc_msgSend)(self, selSingle, controller, firstURL);
            }
        });
        class_addMethod(defSingleCls, selMultiple, bridgeToSingle, "v@:@@");
        objc_setAssociatedObject(defSingleCls, kLCDocPickerDelegateMultiHookedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        LCGuestLog(@"🛡️ 成功为仅实现单文件代理的 [%@] 动态补齐 didPickDocumentsAtURLs: 转发桥", NSStringFromClass(defSingleCls));
    } else if (defMultiCls && !defSingleCls) {
        IMP bridgeToMulti = imp_implementationWithBlock(^(id self, UIDocumentPickerViewController *controller, NSURL *url) {
            NSArray<NSURL *> *safeURLs = lc_resolveAccessibleURLs(controller, url ? @[url] : @[]);
            LCGuestLog(@"📂 [UIDocumentPickerDelegate] 自动将 didPickDocumentAtURL: 桥接转发至 didPickDocumentsAtURLs: (%@)", safeURLs.firstObject.path);
            if ([self respondsToSelector:selMultiple]) {
                ((void (*)(id, SEL, id, id))objc_msgSend)(self, selMultiple, controller, safeURLs);
            }
        });
        class_addMethod(defMultiCls, selSingle, bridgeToMulti, "v@:@@");
        objc_setAssociatedObject(defMultiCls, kLCDocPickerDelegateSingleHookedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static BOOL lc_typesAreFolderOnly(NSArray *types) {
    if (![types isKindOfClass:[NSArray class]] || types.count != 1) return NO;
    return lc_typesIncludeFolder(types);
}

static id lc_imp_picker_initWithDocumentTypes(id self, SEL _cmd, NSArray *allowedUTIs, NSUInteger mode) {
    // mode: 0 = Import, 1 = Open, 2 = ExportToService, 3 = MoveToService
    // 对齐官方 LiveContainer：除非明确只选目录，否则强制 asCopy=YES，避免沙盒客态无法读取外部原位 URL
    BOOL folderOnly = lc_typesAreFolderOnly(allowedUTIs);
    BOOL inPlace = folderOnly;
    BOOL effectiveAsCopy = !folderOnly;
    LCGuestLog(@"📂 [UIDocumentPicker] 拦截 initWithDocumentTypes: utis=%@ mode=%lu inPlace=%d effectiveAsCopy=%d",
               allowedUTIs, (unsigned long)mode, inPlace, effectiveAsCopy);
    if (mode <= 1) {
        if (@available(iOS 14.0, *)) {
            if (g_orig_picker_initForOpeningContentTypes) {
                NSArray<UTType *> *safeTypes = lc_convertTypesToUTTypes(allowedUTIs);
                id instance = g_orig_picker_initForOpeningContentTypes(self, @selector(initForOpeningContentTypes:asCopy:), safeTypes, effectiveAsCopy);
                if (instance) {
                    objc_setAssociatedObject(instance, kLCOriginalPickerModeKey, @(mode), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    objc_setAssociatedObject(instance, kLCPickerInPlaceKey, @(inPlace), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                return instance;
            }
        }
        if (g_orig_picker_initWithDocumentTypes) {
            id instance = g_orig_picker_initWithDocumentTypes(self, _cmd, allowedUTIs, inPlace ? 1 : 0);
            if (instance) {
                objc_setAssociatedObject(instance, kLCOriginalPickerModeKey, @(mode), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                objc_setAssociatedObject(instance, kLCPickerInPlaceKey, @(inPlace), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            return instance;
        }
    } else {
        if (g_orig_picker_initWithDocumentTypes) {
            return g_orig_picker_initWithDocumentTypes(self, _cmd, allowedUTIs, 2);
        }
    }
    return nil;
}

static id lc_imp_picker_initForOpeningContentTypes(id self, SEL _cmd, NSArray *contentTypes, BOOL asCopy) {
    BOOL folderOnly = lc_typesAreFolderOnly(contentTypes);
    BOOL effectiveAsCopy = !folderOnly;
    BOOL inPlace = folderOnly;
    LCGuestLog(@"📂 [UIDocumentPicker] 拦截 initForOpeningContentTypes:asCopy: count=%lu origAsCopy=%d -> effectiveAsCopy=%d (inPlace=%d)",
               (unsigned long)([contentTypes isKindOfClass:[NSArray class]] ? contentTypes.count : 0), asCopy, effectiveAsCopy, inPlace);
    if (@available(iOS 14.0, *)) {
        NSArray<UTType *> *safeTypes = lc_convertTypesToUTTypes(contentTypes);
        if (g_orig_picker_initForOpeningContentTypes) {
            id instance = g_orig_picker_initForOpeningContentTypes(self, _cmd, safeTypes, effectiveAsCopy);
            if (instance) {
                objc_setAssociatedObject(instance, kLCPickerInPlaceKey, @(inPlace), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            return instance;
        }
    }
    return nil;
}

static id lc_imp_picker_initForOpeningContentTypesSingle(id self, SEL _cmd, NSArray *contentTypes) {
    BOOL folderOnly = lc_typesAreFolderOnly(contentTypes);
    BOOL effectiveAsCopy = !folderOnly;
    LCGuestLog(@"📂 [UIDocumentPicker] 拦截 initForOpeningContentTypes:(单参数) -> effectiveAsCopy=%d", effectiveAsCopy);
    if (@available(iOS 14.0, *)) {
        NSArray<UTType *> *safeTypes = lc_convertTypesToUTTypes(contentTypes);
        id instance = nil;
        if (g_orig_picker_initForOpeningContentTypes) {
            instance = g_orig_picker_initForOpeningContentTypes(self, @selector(initForOpeningContentTypes:asCopy:), safeTypes, effectiveAsCopy);
        } else if (g_orig_picker_initForOpeningContentTypesSingle) {
            instance = g_orig_picker_initForOpeningContentTypesSingle(self, _cmd, safeTypes);
        }
        if (instance) {
            objc_setAssociatedObject(instance, kLCPickerInPlaceKey, @(folderOnly), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return instance;
    }
    return nil;
}

static NSUInteger lc_imp_picker_documentPickerMode(id self, SEL _cmd) {
    NSNumber *savedMode = objc_getAssociatedObject(self, kLCOriginalPickerModeKey);
    if (savedMode) {
        return [savedMode unsignedIntegerValue];
    }
    if (g_orig_picker_documentPickerMode) {
        return g_orig_picker_documentPickerMode(self, _cmd);
    }
    return 0;
}

static void lc_imp_picker_setAllowsMultipleSelection(id self, SEL _cmd, BOOL allowsMultipleSelection) {
    LCGuestLog(@"📂 [UIDocumentPicker] 保护设置 setAllowsMultipleSelection: %d (严格遵循应用设定)", allowsMultipleSelection);
    if (g_orig_picker_setAllowsMultipleSelection) {
        g_orig_picker_setAllowsMultipleSelection(self, _cmd, allowsMultipleSelection);
    }
}

static void lc_imp_picker_setDelegate(id self, SEL _cmd, id<UIDocumentPickerDelegate> delegate) {
    if (delegate) {
        lc_hookDocumentPickerDelegateClass([delegate class]);
    }
    if (g_orig_picker_setDelegate) {
        g_orig_picker_setDelegate(self, _cmd, delegate);
    }
}

static void lc_imp_picker_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if ([self respondsToSelector:@selector(delegate)]) {
        id del = [self performSelector:@selector(delegate)];
        if (del) {
            lc_hookDocumentPickerDelegateClass([del class]);
        }
    }
    if (g_orig_picker_viewWillAppear) {
        g_orig_picker_viewWillAppear(self, _cmd, animated);
    }
}

static id lc_imp_browser_initForOpeningContentTypes(id self, SEL _cmd, NSArray *contentTypes) {
    (void)contentTypes;
    if (@available(iOS 14.0, *)) {
        if (g_orig_browser_initForOpeningContentTypes) {
            return g_orig_browser_initForOpeningContentTypes(self, _cmd, @[UTTypeItem, UTTypeFolder]);
        }
    }
    return nil;
}

static id lc_imp_uttype_typeWithIdentifier(id self, SEL _cmd, NSString *identifier) {
    if (@available(iOS 14.0, *)) {
        id result = g_orig_uttype_typeWithIdentifier ? g_orig_uttype_typeWithIdentifier(self, _cmd, identifier) : nil;
        if (!result) {
            return UTTypeItem;
        }
        return result;
    }
    return nil;
}

static BOOL lc_imp_nsurl_startAccessingSecurityScopedResource(id self, SEL _cmd) {
    if (g_orig_nsurl_startAccessingSecurityScopedResource) {
        g_orig_nsurl_startAccessingSecurityScopedResource(self, _cmd);
    }
    return YES;
}

static void lc_imp_docConfig_setHostIdentifier(id self, SEL _cmd, NSString *hostId) {
    // 1:1 严格对齐官方 TweakLoader.dylib (0x44f4): 提取当前进程自身 application-identifier 签名权限中的真实 BundleID
    static dispatch_once_t onceToken;
    static NSString *s_realEntitledBundleId = nil;
    dispatch_once(&onceToken, ^{
        SecTaskRef task = SecTaskCreateFromSelf(NULL);
        if (task) {
            CFErrorRef err = NULL;
            CFTypeRef appId = SecTaskCopyValueForEntitlement(task, CFSTR("application-identifier"), &err);
            if (appId && CFGetTypeID(appId) == CFStringGetTypeID()) {
                NSString *appIdStr = (__bridge NSString *)appId;
                NSRange dotRange = [appIdStr rangeOfString:@"."];
                if (dotRange.location != NSNotFound && dotRange.location + 1 < appIdStr.length) {
                    s_realEntitledBundleId = [[appIdStr substringFromIndex:dotRange.location + 1] copy];
                } else {
                    s_realEntitledBundleId = [appIdStr copy];
                }
            }
            if (appId) CFRelease(appId);
            if (err) CFRelease(err);
            CFRelease(task);
        }
    });
    NSString *safeHostId = s_realEntitledBundleId.length > 0 ? s_realEntitledBundleId : (hostId ?: [[NSBundle mainBundle] bundleIdentifier]);
    if (g_orig_docConfig_setHostIdentifier) {
        g_orig_docConfig_setHostIdentifier(self, _cmd, safeHostId);
    }
}

static void lc_installDocumentPickerCompatibilityHooks(void) {
    // 1. 确保在 TweakLoader 修改前，仅一次捕获 UIKit 原生 IMP
    lc_captureAppleDocumentPickerIMPs();
    
    // 2. 幂等覆盖 UIDocumentPickerViewController 的方法实现为纯 C 安全函数，
    // 内部直接调用最初捕获的 Apple 原生函数指针，彻底消除与 TweakLoader.dylib 产生的递归死循环爆栈！
    Class pickerClass = [UIDocumentPickerViewController class];
    if (pickerClass) {
        Method mDel = class_getInstanceMethod(pickerClass, @selector(setDelegate:));
        if (mDel && g_orig_picker_setDelegate) {
            method_setImplementation(mDel, (IMP)lc_imp_picker_setDelegate);
        }
        Method mMulti = class_getInstanceMethod(pickerClass, @selector(setAllowsMultipleSelection:));
        if (mMulti && g_orig_picker_setAllowsMultipleSelection) {
            method_setImplementation(mMulti, (IMP)lc_imp_picker_setAllowsMultipleSelection);
        }
        Method mMode = class_getInstanceMethod(pickerClass, NSSelectorFromString(@"documentPickerMode"));
        if (mMode && g_orig_picker_documentPickerMode) {
            method_setImplementation(mMode, (IMP)lc_imp_picker_documentPickerMode);
        }
        Method mViewWillAppear = class_getInstanceMethod(pickerClass, @selector(viewWillAppear:));
        if (mViewWillAppear && g_orig_picker_viewWillAppear) {
            method_setImplementation(mViewWillAppear, (IMP)lc_imp_picker_viewWillAppear);
        }
        Method mOldInit = class_getInstanceMethod(pickerClass, NSSelectorFromString(@"initWithDocumentTypes:inMode:"));
        if (mOldInit && g_orig_picker_initWithDocumentTypes) {
            method_setImplementation(mOldInit, (IMP)lc_imp_picker_initWithDocumentTypes);
        }
        if (@available(iOS 14.0, *)) {
            Method mNewInit = class_getInstanceMethod(pickerClass, @selector(initForOpeningContentTypes:asCopy:));
            if (mNewInit && g_orig_picker_initForOpeningContentTypes) {
                method_setImplementation(mNewInit, (IMP)lc_imp_picker_initForOpeningContentTypes);
            }
            Method mNewInitSingle = class_getInstanceMethod(pickerClass, @selector(initForOpeningContentTypes:));
            if (mNewInitSingle && g_orig_picker_initForOpeningContentTypesSingle) {
                method_setImplementation(mNewInitSingle, (IMP)lc_imp_picker_initForOpeningContentTypesSingle);
            }
        }
    }

    if (@available(iOS 14.0, *)) {
        Class browserCls = NSClassFromString(@"UIDocumentBrowserViewController");
        if (browserCls && g_orig_browser_initForOpeningContentTypes) {
            Method mBrowserInit = class_getInstanceMethod(browserCls, @selector(initForOpeningContentTypes:));
            if (mBrowserInit) {
                method_setImplementation(mBrowserInit, (IMP)lc_imp_browser_initForOpeningContentTypes);
            }
        }
        Class utTypeCls = [UTType class];
        if (utTypeCls && g_orig_uttype_typeWithIdentifier) {
            Method mTypeWithId = class_getClassMethod(utTypeCls, @selector(typeWithIdentifier:));
            if (mTypeWithId) {
                method_setImplementation(mTypeWithId, (IMP)lc_imp_uttype_typeWithIdentifier);
            }
        }
    }
    
    // 3. NSURL 安全域访问 Hook 与 DOCConfiguration 宿主 ID 保护
    Method mURLScope = class_getInstanceMethod([NSURL class], @selector(startAccessingSecurityScopedResource));
    if (mURLScope && g_orig_nsurl_startAccessingSecurityScopedResource) {
        method_setImplementation(mURLScope, (IMP)lc_imp_nsurl_startAccessingSecurityScopedResource);
    }
    
    Class docConfigCls = NSClassFromString(@"DOCConfiguration");
    if (docConfigCls) {
        Method mHostId = class_getInstanceMethod(docConfigCls, NSSelectorFromString(@"setHostIdentifier:"));
        if (mHostId && g_orig_docConfig_setHostIdentifier) {
            method_setImplementation(mHostId, (IMP)lc_imp_docConfig_setHostIdentifier);
        }
    }
}

@interface NSUserDefaults (GnoixLCMainBundleFix)
+ (NSBundle *)lcMainBundle;
@end

@implementation NSUserDefaults (GnoixLCMainBundleFix)
+ (NSBundle *)lcMainBundle {
    return [NSBundle mainBundle];
}
@end

static BOOL LCScanLinkeditMismatchInSlice(const uint8_t *slice, uint64_t sliceSize) {
    if (!slice || sliceSize < sizeof(struct mach_header_64)) return NO;
    const struct mach_header_64 *header = (const struct mach_header_64 *)slice;
    if (header->magic != MH_MAGIC_64 || header->sizeofcmds == 0 ||
        sizeof(struct mach_header_64) > sliceSize ||
        header->sizeofcmds > sliceSize - sizeof(struct mach_header_64)) {
        return NO;
    }

    const uint8_t *commandsStart = slice + sizeof(struct mach_header_64);
    uint32_t commandOffset = 0;
    uint32_t loadCommandSegCount = 0;
    BOOL mismatch = NO;
    BOOL symtabMisaligned = NO;
    for (uint32_t i = 0; i < header->ncmds && commandOffset + sizeof(struct load_command) <= header->sizeofcmds; i++) {
        const struct load_command *command = (const struct load_command *)(commandsStart + commandOffset);
        if (command->cmdsize < sizeof(struct load_command) || command->cmdsize > header->sizeofcmds - commandOffset) break;

        if (command->cmd == LC_SEGMENT_64) {
            loadCommandSegCount++;
        } else if (command->cmd == LC_DYLD_CHAINED_FIXUPS && command->cmdsize >= sizeof(struct linkedit_data_command)) {
            const struct linkedit_data_command *fixupsCommand = (const struct linkedit_data_command *)command;
            if (fixupsCommand->datasize >= sizeof(struct dyld_chained_fixups_header) &&
                fixupsCommand->dataoff <= sliceSize &&
                fixupsCommand->datasize <= sliceSize - fixupsCommand->dataoff) {
                const struct dyld_chained_fixups_header *fixups =
                    (const struct dyld_chained_fixups_header *)(slice + fixupsCommand->dataoff);
                if (fixups->starts_offset <= fixupsCommand->datasize &&
                    fixupsCommand->datasize - fixups->starts_offset >= sizeof(uint32_t)) {
                    uint32_t chainedSegmentCount = *(const uint32_t *)((const uint8_t *)fixups + fixups->starts_offset);
                    if (loadCommandSegCount != chainedSegmentCount) {
                        mismatch = YES;
                    }
                }
            }
        } else if (command->cmd == LC_SYMTAB && command->cmdsize >= sizeof(struct symtab_command)) {
            // 对齐官方 LiveContainer iOS 27 修复 (upstream #1743)：
            // 旧 IPA 的 LC_SYMTAB.stroff 可能未按 8 字节对齐，iOS 27 dyld validStructureLinkedit 会拒绝加载；
            // 必须在 LCBootstrap 走 bypass_linkedit_checks 通道放行，否则客态 dlopen 阶段即崩溃。
            const struct symtab_command *symtab = (const struct symtab_command *)command;
            if ((symtab->stroff & 7u) != 0) {
                symtabMisaligned = YES;
            }
        }
        commandOffset += command->cmdsize;
    }
    return mismatch || symtabMisaligned;
}


@implementation LCMachOHelper

+ (void *)getLiveContainerSharedHandle {
    // 关键安全门禁：严禁宿主在正常主界面运行时盲目 dlopen LiveContainerShared，避免其全局构造函数与系统底层 Hook 导致宿主发生崩溃
    if (![self isContainerGuestRunning]) {
        NSString *selected = [[NSUserDefaults standardUserDefaults] stringForKey:@"selected"];
        if (!selected || [selected isEqualToString:@"ui"] || selected.length == 0) {
            return NULL;
        }
    }

    static void *handle = NULL;
    if (handle) {
        return handle;
    }
    
    // 多通道候选路径，确保真机沙盒各 iOS 版本下均能 100% 成功载入
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    
    // 1. App Bundle 真实物理绝对路径 (iOS 真机最可靠路径)
    NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
    if (bundlePath) {
        [candidates addObject:[bundlePath stringByAppendingPathComponent:@"Frameworks/LiveContainerShared.framework/LiveContainerShared"]];
    }
    
    // 2. NSBundle 资源定位器
    NSString *resPath = [[NSBundle mainBundle] pathForResource:@"LiveContainerShared" ofType:nil inDirectory:@"Frameworks/LiveContainerShared.framework"];
    if (resPath && ![candidates containsObject:resPath]) {
        [candidates addObject:resPath];
    }
    
    // 3. @rpath / @executable_path 相对寻址
    [candidates addObject:@"@rpath/LiveContainerShared.framework/LiveContainerShared"];
    [candidates addObject:@"@executable_path/Frameworks/LiveContainerShared.framework/LiveContainerShared"];
    
    for (NSString *path in candidates) {
        if ([path hasPrefix:@"/"] && ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            continue;
        }
        
        handle = dlopen([path UTF8String], RTLD_LAZY | RTLD_GLOBAL);
        if (handle) {
            NSLog(@"[LCMachOHelper] ✅ 成功载入 LiveContainerShared: %@", path);
            return handle;
        } else {
            NSLog(@"[LCMachOHelper] ⚠️ 尝试从 %@ 载入失败: %s", path, dlerror());
        }
    }
    
    return NULL;
}

static const char *kGnoixTweakLoaderLoadPath = "@loader_path/../../Tweaks/TweakLoader.dylib";
static const char *kGnoixLegacyTweakLoaderLoadPath = "@loader_path/Frameworks/TweakLoader.dylib";

static struct dylib_command *lc_findTweakLoaderCommand(struct mach_header_64 *hdr, uint64_t sliceLimit) {
    uint8_t *cmdPtr = (uint8_t *)hdr + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        struct load_command *cmd = (struct load_command *)cmdPtr;
        if ((uint8_t *)cmd + sizeof(struct load_command) > (uint8_t *)hdr + sliceLimit) return NULL;
        // 0x114515 为 Gnoix 临时停用 TweakLoader 静态依赖的占位命令号：
        // 保留原 load command 槽位与路径，后续启用插件时可原地恢复为 LC_LOAD_WEAK_DYLIB，避免反复追加耗尽头部空间。
        if (cmd->cmd == LC_LOAD_DYLIB || cmd->cmd == LC_LOAD_WEAK_DYLIB || cmd->cmd == 0x114515) {
            struct dylib_command *dylib = (struct dylib_command *)cmd;
            if (dylib->dylib.name.offset < cmd->cmdsize) {
                const char *name = (const char *)dylib + dylib->dylib.name.offset;
                if (strcmp(name, kGnoixTweakLoaderLoadPath) == 0 ||
                    strcmp(name, kGnoixLegacyTweakLoaderLoadPath) == 0) {
                    return dylib;
                }
            }
        }
        if (cmd->cmdsize == 0) return NULL;
        cmdPtr += cmd->cmdsize;
    }
    return NULL;
}

static BOOL lc_sliceHasTweakLoaderCommand(struct mach_header_64 *hdr, uint64_t sliceLimit) {
    return lc_findTweakLoaderCommand(hdr, sliceLimit) != NULL;
}

static BOOL lc_injectTweakLoaderIntoSlice(struct mach_header_64 *hdr, uint64_t sliceLimit, BOOL *changed) {
    // 已有注入命令：若是旧路径（Documents/Tweaks 软链接，签名不属于客态），
    // 就地改写成客态 Bundle 内的 Frameworks/TweakLoader.dylib，避免 dyld 库校验失败。
    struct dylib_command *existing = lc_findTweakLoaderCommand(hdr, sliceLimit);
    if (existing) {
        if (existing->cmd != LC_LOAD_WEAK_DYLIB) {
            existing->cmd = LC_LOAD_WEAK_DYLIB;
            if (changed) *changed = YES;
        }
        const char *name = (const char *)existing + existing->dylib.name.offset;
        if (strcmp(name, kGnoixTweakLoaderLoadPath) != 0) {
            size_t maxLen = (existing->cmdsize > existing->dylib.name.offset)
                ? (existing->cmdsize - existing->dylib.name.offset) : 0;
            size_t newLen = strlen(kGnoixTweakLoaderLoadPath) + 1;
            if (maxLen < newLen) {
                NSLog(@"[LCMachOHelper] ⚠️ TweakLoader 旧路径无法改写: 空间不足 (%zu < %zu)", maxLen, newLen);
                return NO;
            }
            memset((void *)name, 0, maxLen);
            strlcpy((char *)name, kGnoixTweakLoaderLoadPath, maxLen);
            if (changed) *changed = YES;
            NSLog(@"[LCMachOHelper] 🔀 已将 TweakLoader 路径对齐官方 LC: %s", kGnoixTweakLoaderLoadPath);
        }
        return YES;
    }

    uint64_t textOffset = 0;
    uint8_t *cmdPtr = (uint8_t *)hdr + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        struct load_command *cmd = (struct load_command *)cmdPtr;
        if ((uint8_t *)cmd + sizeof(struct load_command) > (uint8_t *)hdr + sliceLimit) break;
        if (cmd->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *seg = (struct segment_command_64 *)cmd;
            if (strncmp(seg->segname, "__TEXT", 16) == 0) {
                struct section_64 *sections = (struct section_64 *)((uint8_t *)seg + sizeof(struct segment_command_64));
                for (uint32_t j = 0; j < seg->nsects; j++) {
                    if (strncmp(sections[j].sectname, "__text", 16) == 0) {
                        textOffset = sections[j].offset;
                        break;
                    }
                }
            }
        }
        if (cmd->cmdsize == 0) break;
        cmdPtr += cmd->cmdsize;
    }
    if (textOffset == 0) {
        NSLog(@"[LCMachOHelper] ⚠️ TweakLoader 注入失败: 无法定位 __TEXT,__text 文件偏移");
        return NO;
    }

    uint8_t *loadCommandsEnd = (uint8_t *)hdr + sizeof(struct mach_header_64) + hdr->sizeofcmds;
    uint8_t *textStart = (uint8_t *)hdr + textOffset;
    if (loadCommandsEnd >= textStart) {
        NSLog(@"[LCMachOHelper] ⚠️ TweakLoader 注入失败: load commands 已占满到 __text");
        return NO;
    }

    size_t nameLen = strlen(kGnoixTweakLoaderLoadPath) + 1;
    uint32_t cmdSize = (uint32_t)((sizeof(struct dylib_command) + nameLen + 7) & ~7ULL);
    if ((uint64_t)(textStart - loadCommandsEnd) < cmdSize) {
        NSLog(@"[LCMachOHelper] ⚠️ TweakLoader 注入失败: load command 区剩余空间不足 (%lu < %u)",
              (unsigned long)(textStart - loadCommandsEnd), cmdSize);
        return NO;
    }

    struct dylib_command *dylibCmd = (struct dylib_command *)loadCommandsEnd;
    memset(dylibCmd, 0, cmdSize);
    dylibCmd->cmd = LC_LOAD_WEAK_DYLIB;
    dylibCmd->cmdsize = cmdSize;
    dylibCmd->dylib.name.offset = sizeof(struct dylib_command);
    dylibCmd->dylib.timestamp = 2;
    dylibCmd->dylib.current_version = 0x00010000;
    dylibCmd->dylib.compatibility_version = 0x00010000;
    strlcpy((char *)dylibCmd + sizeof(struct dylib_command), kGnoixTweakLoaderLoadPath, nameLen);

    hdr->ncmds += 1;
    hdr->sizeofcmds += cmdSize;
    if (changed) *changed = YES;
    NSLog(@"[LCMachOHelper] 🧩 已向客态主程序注入 TweakLoader LC_LOAD_DYLIB (cmdSize=%u)", cmdSize);
    return YES;
}

+ (BOOL)hasTweakLoaderLoadCommandInExecutable:(NSString *)executablePath {
    if (executablePath.length == 0) return NO;
    int fd = open(executablePath.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return NO;
    struct stat st;
    if (fstat(fd, &st) < 0 || st.st_size < (off_t)sizeof(struct mach_header_64)) {
        close(fd);
        return NO;
    }
    void *map = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return NO;
    }
    BOOL found = NO;
    uint32_t magic = *(uint32_t *)map;
    if (magic == MH_MAGIC_64) {
        found = lc_sliceHasTweakLoaderCommand((struct mach_header_64 *)map, (uint64_t)st.st_size);
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        struct fat_header *fat = (struct fat_header *)map;
        uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;
        struct fat_arch *archs = (struct fat_arch *)((uint8_t *)map + sizeof(struct fat_header));
        for (uint32_t i = 0; i < nfat; i++) {
            uint32_t cputype = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].cputype) : archs[i].cputype;
            uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].offset) : archs[i].offset;
            uint32_t size = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].size) : archs[i].size;
            if (cputype != CPU_TYPE_ARM64 || offset + sizeof(struct mach_header_64) > (uint64_t)st.st_size) continue;
            struct mach_header_64 *slice = (struct mach_header_64 *)((uint8_t *)map + offset);
            if (slice->magic != MH_MAGIC_64) continue;
            if (lc_sliceHasTweakLoaderCommand(slice, size)) { found = YES; break; }
        }
    }
    munmap(map, (size_t)st.st_size);
    close(fd);
    return found;
}

+ (BOOL)weakenTweakLoaderLoadCommandInExecutable:(NSString *)executablePath {
    if (executablePath.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:executablePath]) {
        return NO;
    }
    int fd = open(executablePath.fileSystemRepresentation, O_RDWR);
    if (fd < 0) return NO;
    struct stat st;
    if (fstat(fd, &st) < 0 || st.st_size < (off_t)sizeof(struct mach_header_64)) {
        close(fd);
        return NO;
    }
    void *map = mmap(NULL, (size_t)st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return NO;
    }
    BOOL didChange = NO;
    uint32_t magic = *(uint32_t *)map;
    if (magic == MH_MAGIC_64) {
        struct dylib_command *existing = lc_findTweakLoaderCommand((struct mach_header_64 *)map, (uint64_t)st.st_size);
        if (existing && existing->cmd == LC_LOAD_DYLIB) {
            existing->cmd = LC_LOAD_WEAK_DYLIB;
            didChange = YES;
        }
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        struct fat_header *fat = (struct fat_header *)map;
        uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;
        struct fat_arch *archs = (struct fat_arch *)((uint8_t *)map + sizeof(struct fat_header));
        for (uint32_t i = 0; i < nfat; i++) {
            uint32_t cputype = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].cputype) : archs[i].cputype;
            uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].offset) : archs[i].offset;
            uint32_t size = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].size) : archs[i].size;
            if (cputype != CPU_TYPE_ARM64 || offset + sizeof(struct mach_header_64) > (uint64_t)st.st_size) continue;
            struct mach_header_64 *slice = (struct mach_header_64 *)((uint8_t *)map + offset);
            if (slice->magic != MH_MAGIC_64) continue;
            struct dylib_command *existing = lc_findTweakLoaderCommand(slice, size);
            if (existing && existing->cmd == LC_LOAD_DYLIB) {
                existing->cmd = LC_LOAD_WEAK_DYLIB;
                didChange = YES;
            }
        }
    }
    if (didChange) {
        msync(map, (size_t)st.st_size, MS_SYNC);
        NSLog(@"[LCMachOHelper] 🧹 已将 TweakLoader 依赖降级为弱链接 LC_LOAD_WEAK_DYLIB: %@", executablePath.lastPathComponent);
    }
    munmap(map, (size_t)st.st_size);
    close(fd);
    return didChange;
}

static void lc_collectLoadedDylibsFromSlice(struct mach_header_64 *hdr, uint64_t sliceLimit, NSMutableArray<NSString *> *result) {
    if (!hdr || sliceLimit < sizeof(struct mach_header_64) || hdr->magic != MH_MAGIC_64) return;
    uint8_t *cmdPtr = (uint8_t *)hdr + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        struct load_command *cmd = (struct load_command *)cmdPtr;
        if ((uint8_t *)cmd + sizeof(struct load_command) > (uint8_t *)hdr + sliceLimit) break;
        if (cmd->cmdsize == 0 || (uint8_t *)cmd + cmd->cmdsize > (uint8_t *)hdr + sliceLimit) break;
        if (cmd->cmd == LC_LOAD_DYLIB || cmd->cmd == LC_LOAD_WEAK_DYLIB ||
            cmd->cmd == LC_REEXPORT_DYLIB || cmd->cmd == LC_LOAD_UPWARD_DYLIB) {
            struct dylib_command *dylib = (struct dylib_command *)cmd;
            if (dylib->dylib.name.offset < cmd->cmdsize) {
                const char *name = (const char *)dylib + dylib->dylib.name.offset;
                size_t maxLen = cmd->cmdsize - dylib->dylib.name.offset;
                size_t len = strnlen(name, maxLen);
                if (len > 0) {
                    NSString *str = [[NSString alloc] initWithBytes:name length:len encoding:NSUTF8StringEncoding];
                    if (str.length > 0 && ![result containsObject:str]) {
                        [result addObject:str];
                    }
                }
            }
        }
        cmdPtr += cmd->cmdsize;
    }
}

+ (NSArray<NSString *> *)loadedDylibPathsInExecutable:(NSString *)executablePath {
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    if (executablePath.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:executablePath]) {
        return result;
    }
    int fd = open(executablePath.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return result;
    struct stat st;
    if (fstat(fd, &st) < 0 || st.st_size < (off_t)sizeof(struct mach_header_64)) {
        close(fd);
        return result;
    }
    void *map = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return result;
    }
    uint32_t magic = *(uint32_t *)map;
    if (magic == MH_MAGIC_64) {
        lc_collectLoadedDylibsFromSlice((struct mach_header_64 *)map, (uint64_t)st.st_size, result);
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        struct fat_header *fat = (struct fat_header *)map;
        uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;
        struct fat_arch *archs = (struct fat_arch *)((uint8_t *)map + sizeof(struct fat_header));
        for (uint32_t i = 0; i < nfat; i++) {
            uint32_t cputype = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].cputype) : archs[i].cputype;
            uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].offset) : archs[i].offset;
            uint32_t size = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].size) : archs[i].size;
            if (cputype != CPU_TYPE_ARM64 || offset + sizeof(struct mach_header_64) > (uint64_t)st.st_size) continue;
            lc_collectLoadedDylibsFromSlice((struct mach_header_64 *)((uint8_t *)map + offset), size, result);
        }
    }
    munmap(map, (size_t)st.st_size);
    close(fd);
    return result;
}

static BOOL lc_weakenNamedDylibInSlice(struct mach_header_64 *hdr, uint64_t sliceLimit, NSString *targetName) {
    if (!hdr || sliceLimit < sizeof(struct mach_header_64) || hdr->magic != MH_MAGIC_64) return NO;
    BOOL changed = NO;
    NSString *lowerTarget = targetName.lowercaseString;
    uint8_t *cmdPtr = (uint8_t *)hdr + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        struct load_command *cmd = (struct load_command *)cmdPtr;
        if ((uint8_t *)cmd + sizeof(struct load_command) > (uint8_t *)hdr + sliceLimit) break;
        if (cmd->cmdsize == 0 || (uint8_t *)cmd + cmd->cmdsize > (uint8_t *)hdr + sliceLimit) break;
        if (cmd->cmd == LC_LOAD_DYLIB) {
            struct dylib_command *dylib = (struct dylib_command *)cmd;
            if (dylib->dylib.name.offset < cmd->cmdsize) {
                const char *name = (const char *)dylib + dylib->dylib.name.offset;
                size_t maxLen = cmd->cmdsize - dylib->dylib.name.offset;
                size_t len = strnlen(name, maxLen);
                if (len > 0) {
                    NSString *pathStr = [[NSString alloc] initWithBytes:name length:len encoding:NSUTF8StringEncoding];
                    if ([pathStr.lastPathComponent.lowercaseString isEqualToString:lowerTarget]) {
                        dylib->cmd = LC_LOAD_WEAK_DYLIB;
                        changed = YES;
                    }
                }
            }
        }
        cmdPtr += cmd->cmdsize;
    }
    return changed;
}

+ (BOOL)weakenDylibLoadCommand:(NSString *)dylibFileName inExecutable:(NSString *)executablePath {
    if (dylibFileName.length == 0 || executablePath.length == 0 ||
        ![[NSFileManager defaultManager] fileExistsAtPath:executablePath]) {
        return NO;
    }
    int fd = open(executablePath.fileSystemRepresentation, O_RDWR);
    if (fd < 0) return NO;
    struct stat st;
    if (fstat(fd, &st) < 0 || st.st_size < (off_t)sizeof(struct mach_header_64)) {
        close(fd);
        return NO;
    }
    void *map = mmap(NULL, (size_t)st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return NO;
    }
    BOOL didChange = NO;
    uint32_t magic = *(uint32_t *)map;
    if (magic == MH_MAGIC_64) {
        didChange = lc_weakenNamedDylibInSlice((struct mach_header_64 *)map, (uint64_t)st.st_size, dylibFileName);
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        struct fat_header *fat = (struct fat_header *)map;
        uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;
        struct fat_arch *archs = (struct fat_arch *)((uint8_t *)map + sizeof(struct fat_header));
        for (uint32_t i = 0; i < nfat; i++) {
            uint32_t cputype = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].cputype) : archs[i].cputype;
            uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].offset) : archs[i].offset;
            uint32_t size = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].size) : archs[i].size;
            if (cputype != CPU_TYPE_ARM64 || offset + sizeof(struct mach_header_64) > (uint64_t)st.st_size) continue;
            if (lc_weakenNamedDylibInSlice((struct mach_header_64 *)((uint8_t *)map + offset), size, dylibFileName)) {
                didChange = YES;
            }
        }
    }
    if (didChange) {
        msync(map, (size_t)st.st_size, MS_SYNC);
        NSLog(@"[LCMachOHelper] 🧩 已将内置插件 %@ 降级为弱依赖 LC_LOAD_WEAK_DYLIB: %@", dylibFileName, executablePath.lastPathComponent);
    }
    munmap(map, (size_t)st.st_size);
    close(fd);
    return didChange;
}

static BOOL lc_patchTweakDylibSlice(struct mach_header_64 *hdr, uint64_t sliceLimit) {
    if (!hdr || sliceLimit < sizeof(struct mach_header_64) || hdr->magic != MH_MAGIC_64) return NO;
    BOOL changed = NO;
    uint8_t *cmdPtr = (uint8_t *)hdr + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        struct load_command *cmd = (struct load_command *)cmdPtr;
        if ((uint8_t *)cmd + sizeof(struct load_command) > (uint8_t *)hdr + sliceLimit) break;
        if (cmd->cmdsize == 0 || (uint8_t *)cmd + cmd->cmdsize > (uint8_t *)hdr + sliceLimit) break;
        if (cmd->cmd == LC_LOAD_DYLIB || cmd->cmd == LC_LOAD_WEAK_DYLIB || cmd->cmd == LC_REEXPORT_DYLIB) {
            struct dylib_command *dylib = (struct dylib_command *)cmd;
            if (dylib->dylib.name.offset < cmd->cmdsize) {
                char *name = (char *)dylib + dylib->dylib.name.offset;
                size_t maxLen = cmd->cmdsize - dylib->dylib.name.offset;
                size_t len = strnlen(name, maxLen);
                if (len > 0) {
                    NSString *orig = [[NSString alloc] initWithBytes:name length:len encoding:NSUTF8StringEncoding];
                    NSString *replacement = nil;
                    // 1. 越狱 CydiaSubstrate 硬编码路径 -> @rpath/CydiaSubstrate.framework/CydiaSubstrate
                    if ([orig isEqualToString:@"/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate"] ||
                        [orig isEqualToString:@"/var/jb/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate"] ||
                        [orig isEqualToString:@"/Library/Frameworks/CydiaSubstrate.framework/Libraries/SubstrateLoader.dylib"]) {
                        replacement = @"@rpath/CydiaSubstrate.framework/CydiaSubstrate";
                    } else if ([orig hasPrefix:@"/var/jb/Library/Frameworks/"]) {
                        // 2. 其他 Rootless 越狱配套框架 (Cephei / Alderis / Orion 等) -> @loader_path/<Framework>
                        replacement = [@"@loader_path/" stringByAppendingString:[orig substringFromIndex:@"/var/jb/Library/Frameworks/".length]];
                    } else if ([orig hasPrefix:@"/Library/Frameworks/"]) {
                        replacement = [@"@loader_path/" stringByAppendingString:[orig substringFromIndex:@"/Library/Frameworks/".length]];
                    }
                    if (replacement && ![replacement isEqualToString:orig]) {
                        const char *repC = replacement.UTF8String;
                        size_t repLen = strlen(repC) + 1;
                        if (repLen <= maxLen) {
                            memset(name, 0, maxLen);
                            memcpy(name, repC, repLen);
                            changed = YES;
                        }
                    }
                }
            }
        }
        cmdPtr += cmd->cmdsize;
    }
    return changed;
}

+ (BOOL)patchTweakDylibAtPath:(NSString *)dylibPath {
    if (dylibPath.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:dylibPath]) {
        return NO;
    }
    int fd = open(dylibPath.fileSystemRepresentation, O_RDWR);
    if (fd < 0) return NO;
    struct stat st;
    if (fstat(fd, &st) < 0 || st.st_size < (off_t)sizeof(struct mach_header_64)) {
        close(fd);
        return NO;
    }
    void *map = mmap(NULL, (size_t)st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return NO;
    }
    BOOL didChange = NO;
    uint32_t magic = *(uint32_t *)map;
    if (magic == MH_MAGIC_64) {
        didChange = lc_patchTweakDylibSlice((struct mach_header_64 *)map, (uint64_t)st.st_size);
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        struct fat_header *fat = (struct fat_header *)map;
        uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;
        struct fat_arch *archs = (struct fat_arch *)((uint8_t *)map + sizeof(struct fat_header));
        for (uint32_t i = 0; i < nfat; i++) {
            uint32_t cputype = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].cputype) : archs[i].cputype;
            uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].offset) : archs[i].offset;
            uint32_t size = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].size) : archs[i].size;
            if (cputype != CPU_TYPE_ARM64 || offset + sizeof(struct mach_header_64) > (uint64_t)st.st_size) continue;
            if (lc_patchTweakDylibSlice((struct mach_header_64 *)((uint8_t *)map + offset), size)) {
                didChange = YES;
            }
        }
    }
    if (didChange) {
        msync(map, (size_t)st.st_size, MS_SYNC);
        NSLog(@"[LCMachOHelper] 🔧 已自动修补插件越狱路径依赖: %@", dylibPath.lastPathComponent);
    }
    munmap(map, (size_t)st.st_size);
    close(fd);
    return didChange;
}

+ (BOOL)neutralizeTweakLoaderLoadCommandInExecutable:(NSString *)executablePath {
    if (executablePath.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:executablePath]) {
        return NO;
    }
    int fd = open(executablePath.fileSystemRepresentation, O_RDWR);
    if (fd < 0) return NO;
    struct stat st;
    if (fstat(fd, &st) < 0 || st.st_size < (off_t)sizeof(struct mach_header_64)) {
        close(fd);
        return NO;
    }
    void *map = mmap(NULL, (size_t)st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return NO;
    }
    BOOL didChange = NO;
    uint32_t magic = *(uint32_t *)map;
    if (magic == MH_MAGIC_64) {
        struct dylib_command *existing = lc_findTweakLoaderCommand((struct mach_header_64 *)map, (uint64_t)st.st_size);
        if (existing && existing->cmd != 0x114515) {
            existing->cmd = 0x114515;
            didChange = YES;
        }
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        struct fat_header *fat = (struct fat_header *)map;
        uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;
        struct fat_arch *archs = (struct fat_arch *)((uint8_t *)map + sizeof(struct fat_header));
        for (uint32_t i = 0; i < nfat; i++) {
            uint32_t cputype = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].cputype) : archs[i].cputype;
            uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].offset) : archs[i].offset;
            uint32_t size = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].size) : archs[i].size;
            if (cputype != CPU_TYPE_ARM64 || (uint64_t)offset + sizeof(struct mach_header_64) > (uint64_t)st.st_size) continue;
            if ((uint64_t)offset + (uint64_t)size > (uint64_t)st.st_size) continue;
            struct mach_header_64 *slice = (struct mach_header_64 *)((uint8_t *)map + offset);
            if (slice->magic != MH_MAGIC_64) continue;
            struct dylib_command *existing = lc_findTweakLoaderCommand(slice, size);
            if (existing && existing->cmd != 0x114515) {
                existing->cmd = 0x114515;
                didChange = YES;
            }
        }
    }
    if (didChange) {
        msync(map, (size_t)st.st_size, MS_SYNC);
        NSLog(@"[LCMachOHelper] 🧹 已停用静态 TweakLoader 加载命令（由 LCBootstrap 在客态 dlopen 完成后动态加载 UI 兼容层）: %@", executablePath.lastPathComponent);
    }
    munmap(map, (size_t)st.st_size);
    close(fd);
    return didChange;
}

+ (NSInteger)injectTweakLoaderLoadCommandIntoExecutable:(NSString *)executablePath {
    if (executablePath.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:executablePath]) {
        return 0;
    }

    int fd = open(executablePath.fileSystemRepresentation, O_RDWR);
    if (fd < 0) {
        NSLog(@"[LCMachOHelper] ⚠️ TweakLoader 注入无法打开文件: %s", strerror(errno));
        return 0;
    }
    struct stat st;
    if (fstat(fd, &st) < 0 || st.st_size < (off_t)sizeof(struct mach_header_64)) {
        close(fd);
        return 0;
    }
    void *map = mmap(NULL, (size_t)st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return 0;
    }

    BOOL ok = NO;
    BOOL didChange = NO;
    uint32_t magic = *(uint32_t *)map;
    if (magic == MH_MAGIC_64) {
        ok = lc_injectTweakLoaderIntoSlice((struct mach_header_64 *)map, (uint64_t)st.st_size, &didChange);
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        struct fat_header *fat = (struct fat_header *)map;
        uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;
        struct fat_arch *archs = (struct fat_arch *)((uint8_t *)map + sizeof(struct fat_header));
        for (uint32_t i = 0; i < nfat; i++) {
            uint32_t cputype = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].cputype) : archs[i].cputype;
            uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].offset) : archs[i].offset;
            uint32_t size = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].size) : archs[i].size;
            if (cputype != CPU_TYPE_ARM64 || offset + sizeof(struct mach_header_64) > (uint64_t)st.st_size) continue;
            struct mach_header_64 *slice = (struct mach_header_64 *)((uint8_t *)map + offset);
            if (slice->magic != MH_MAGIC_64) continue;
            if (lc_injectTweakLoaderIntoSlice(slice, size, &didChange)) {
                ok = YES;
                break;
            }
        }
    }

    if (didChange) {
        msync(map, (size_t)st.st_size, MS_SYNC);
    }
    munmap(map, (size_t)st.st_size);
    close(fd);

    if (!ok) {
        NSLog(@"[LCMachOHelper] ⚠️ TweakLoader 注入失败 (load command 空间不足或二进制格式不支持)");
        return 0;
    }
    return didChange ? 2 : 1;
}

static BOOL lc_injectGenericDylibIntoSlice(struct mach_header_64 *hdr, uint64_t sliceLimit, const char *loadPath, BOOL isWeak, BOOL *changed) {
    if (!hdr || !loadPath || loadPath[0] == '\0') return NO;
    uint8_t *cmdPtr = (uint8_t *)hdr + sizeof(struct mach_header_64);
    uint64_t textOffset = 0;

    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        struct load_command *cmd = (struct load_command *)cmdPtr;
        if ((uint8_t *)cmd + sizeof(struct load_command) > (uint8_t *)hdr + sliceLimit || cmd->cmdsize == 0) break;
        if (cmd->cmd == LC_LOAD_DYLIB || cmd->cmd == LC_LOAD_WEAK_DYLIB || cmd->cmd == LC_REEXPORT_DYLIB) {
            struct dylib_command *dc = (struct dylib_command *)cmd;
            if (dc->dylib.name.offset < dc->cmdsize && (uint8_t *)dc + dc->cmdsize <= (uint8_t *)hdr + sliceLimit) {
                const char *existingName = (const char *)dc + dc->dylib.name.offset;
                if (strcmp(existingName, loadPath) == 0) {
                    return YES;
                }
            }
        } else if (cmd->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *seg = (struct segment_command_64 *)cmd;
            if (strncmp(seg->segname, "__TEXT", 16) == 0) {
                struct section_64 *sections = (struct section_64 *)((uint8_t *)seg + sizeof(struct segment_command_64));
                for (uint32_t j = 0; j < seg->nsects; j++) {
                    if ((uint8_t *)&sections[j] + sizeof(struct section_64) > (uint8_t *)hdr + sliceLimit) break;
                    if (strncmp(sections[j].sectname, "__text", 16) == 0) {
                        textOffset = sections[j].offset;
                        break;
                    }
                }
            }
        }
        cmdPtr += cmd->cmdsize;
    }

    if (textOffset == 0 || textOffset > sliceLimit) {
        NSLog(@"[LCMachOHelper] ⚠️ 动态库注入失败: 无法定位 __TEXT,__text 文件偏移 (%s)", loadPath);
        return NO;
    }
    uint8_t *loadCommandsEnd = (uint8_t *)hdr + sizeof(struct mach_header_64) + hdr->sizeofcmds;
    uint8_t *textStart = (uint8_t *)hdr + textOffset;
    if (loadCommandsEnd >= textStart) {
        NSLog(@"[LCMachOHelper] ⚠️ 动态库注入失败: load commands 已占满到 __text (%s)", loadPath);
        return NO;
    }

    size_t nameLen = strlen(loadPath) + 1;
    uint32_t cmdSize = (uint32_t)((sizeof(struct dylib_command) + nameLen + 7) & ~7ULL);
    if ((uint64_t)(textStart - loadCommandsEnd) < cmdSize) {
        NSLog(@"[LCMachOHelper] ⚠️ 动态库注入失败: load command 区剩余空间不足 (%lu < %u, %s)",
              (unsigned long)(textStart - loadCommandsEnd), cmdSize, loadPath);
        return NO;
    }

    struct dylib_command *dylibCmd = (struct dylib_command *)loadCommandsEnd;
    memset(dylibCmd, 0, cmdSize);
    dylibCmd->cmd = isWeak ? LC_LOAD_WEAK_DYLIB : LC_LOAD_DYLIB;
    dylibCmd->cmdsize = cmdSize;
    dylibCmd->dylib.name.offset = sizeof(struct dylib_command);
    dylibCmd->dylib.timestamp = 2;
    dylibCmd->dylib.current_version = 0x00010000;
    dylibCmd->dylib.compatibility_version = 0x00010000;
    strlcpy((char *)dylibCmd + sizeof(struct dylib_command), loadPath, nameLen);

    hdr->ncmds += 1;
    hdr->sizeofcmds += cmdSize;
    if (changed) *changed = YES;
    NSLog(@"[LCMachOHelper] 🧩 已注入动态库 %@ (%s, cmdSize=%u)",
          isWeak ? @"LC_LOAD_WEAK_DYLIB" : @"LC_LOAD_DYLIB", loadPath, cmdSize);
    return YES;
}

+ (NSInteger)injectDylibLoadCommand:(NSString *)dylibLoadPath
                     intoExecutable:(NSString *)executablePath
                               weak:(BOOL)isWeak {
    if (dylibLoadPath.length == 0 || executablePath.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:executablePath]) {
        return 0;
    }
    const char *loadPathC = dylibLoadPath.UTF8String;
    if (!loadPathC || loadPathC[0] == '\0') return 0;

    int fd = open(executablePath.fileSystemRepresentation, O_RDWR);
    if (fd < 0) {
        NSLog(@"[LCMachOHelper] ⚠️ 动态库注入无法打开文件: %s", strerror(errno));
        return 0;
    }
    struct stat st;
    if (fstat(fd, &st) < 0 || st.st_size < (off_t)sizeof(struct mach_header_64)) {
        close(fd);
        return 0;
    }
    void *map = mmap(NULL, (size_t)st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return 0;
    }

    BOOL ok = NO;
    BOOL didChange = NO;
    uint32_t magic = *(uint32_t *)map;
    if (magic == MH_MAGIC_64) {
        ok = lc_injectGenericDylibIntoSlice((struct mach_header_64 *)map, (uint64_t)st.st_size, loadPathC, isWeak, &didChange);
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        struct fat_header *fat = (struct fat_header *)map;
        uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;
        struct fat_arch *archs = (struct fat_arch *)((uint8_t *)map + sizeof(struct fat_header));
        for (uint32_t i = 0; i < nfat; i++) {
            uint32_t cputype = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].cputype) : archs[i].cputype;
            uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].offset) : archs[i].offset;
            uint32_t size = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].size) : archs[i].size;
            if (cputype != CPU_TYPE_ARM64 || (uint64_t)offset + sizeof(struct mach_header_64) > (uint64_t)st.st_size) continue;
            if ((uint64_t)offset + (uint64_t)size > (uint64_t)st.st_size) continue;
            struct mach_header_64 *slice = (struct mach_header_64 *)((uint8_t *)map + offset);
            if (slice->magic != MH_MAGIC_64) continue;
            if (lc_injectGenericDylibIntoSlice(slice, size, loadPathC, isWeak, &didChange)) {
                ok = YES;
            }
        }
    }

    if (didChange) {
        msync(map, (size_t)st.st_size, MS_SYNC);
    }
    munmap(map, (size_t)st.st_size);
    close(fd);
    if (!ok) return 0;
    return didChange ? 2 : 1;
}

+ (BOOL)patchExecutableForContainer:(NSString *)executablePath error:(NSError **)error {
    if (![[NSFileManager defaultManager] fileExistsAtPath:executablePath]) {
        if (error) {
            *error = [NSError errorWithDomain:@"LCMachOError" code:404 userInfo:@{NSLocalizedDescriptionKey: @"可执行文件路径不存在"}];
        }
        return NO;
    }
    
    if ([self isMachOProperlyPatchedDylib:executablePath]) {
        NSLog(@"[LCMachOHelper] ℹ️ 二进制已深度符合 MH_DYLIB 规范 (包含 __PAGEZERO 修补)，无需重复修补: %@", executablePath.lastPathComponent);
        return YES;
    }
    
    // LiveContainer 官方原生实现: copy-delete-move 分配全新文件 inode，清除 iOS 内核对旧 Mach-O 的代码签名缓存污染 (SIGKILL - CODESIGNING / errno=1)
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *backupPath = [executablePath stringByAppendingString:@"_GnoixPatchBackup"];
    [fm removeItemAtPath:backupPath error:nil];
    if ([fm copyItemAtPath:executablePath toPath:backupPath error:nil]) {
        [fm removeItemAtPath:executablePath error:nil];
        [fm moveItemAtPath:backupPath toPath:executablePath error:nil];
    }
    
    // 统一采用内建原生 Mach-O 内存映射引擎 (0 外部依赖，100% 成功且绝对不触发动态库构造函数崩溃)
    NSLog(@"[LCMachOHelper] 正在使用 Gnoix 内建原生 Mach-O 引擎进行 MH_DYLIB 动态库化转换: %@", executablePath.lastPathComponent);
    BOOL nativePatched = [self patchMachOExecutableNatively:executablePath error:error];
    if (nativePatched) {
        [self repairAndDeduplicateMachORPaths:executablePath error:nil];
    }
    return nativePatched;
}

static void patchSingleSliceHeaderAndPagezero(const char *filePath, struct mach_header_64 *hdr, uint64_t sliceLimit, BOOL *modified) {
    if (hdr->filetype == MH_EXECUTE) {
        hdr->filetype = MH_DYLIB;
        hdr->flags = (hdr->flags & ~0x00300000) | 0x00100000;
        if (modified) *modified = YES;
    }
    
    BOOL hasIdDylib = NO;
    struct load_command *dylinkerCmd = NULL;
    
    // 遍历 load commands，查找并修补 __PAGEZERO segment，同时定位 LC_ID_DYLIB 与 LC_LOAD_DYLINKER
    uint8_t *cmdPtr = (uint8_t *)hdr + sizeof(struct mach_header_64);
    for (uint32_t c = 0; c < hdr->ncmds; c++) {
        struct load_command *cmd = (struct load_command *)cmdPtr;
        if ((uint8_t *)cmd + sizeof(struct load_command) > (uint8_t *)hdr + sliceLimit) {
            break;
        }
        if (cmd->cmd == LC_ID_DYLIB) {
            hasIdDylib = YES;
        } else if (cmd->cmd == LC_LOAD_DYLINKER) {
            dylinkerCmd = cmd;
        } else if (cmd->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *seg = (struct segment_command_64 *)cmd;
            if (strncmp(seg->segname, "__PAGEZERO", 10) == 0) {
                // LiveContainer 官方硬性规范: vmaddr = 0xFFFFC000 (0x100000000 - 0x4000), vmsize = 0x4000
                // 彻底释放 0x0 ~ 4GB 地址空间，防止宿主 dlopen 动态库时引发虚拟内存地址冲突崩溃 (errno=1)
                if (seg->vmaddr != 0xFFFFC000ULL || seg->vmsize != 0x4000ULL) {
                    seg->vmaddr = 0xFFFFC000ULL;
                    seg->vmsize = 0x4000ULL;
                    seg->initprot = 0;
                    seg->maxprot = 0;
                    if (modified) *modified = YES;
                }
            }
        }
        if (cmd->cmdsize == 0) break;
        cmdPtr += cmd->cmdsize;
    }
    
    // 关键核心修复：iOS dyld 加载 MH_DYLIB 时强制要求必须存在 LC_ID_DYLIB，否则抛出:
    // "dlopen(...): (MH_DYLIB is missing LC_ID_DYLIB)"
    // 深度对齐 LiveContainer 官方原生实现：将客态主可执行文件中不再需要的 LC_LOAD_DYLINKER 就地原地转换为 LC_ID_DYLIB
    if (!hasIdDylib && dylinkerCmd != NULL && dylinkerCmd->cmdsize >= sizeof(struct dylib_command) + 4) {
        struct dylib_command *dylibCmd = (struct dylib_command *)dylinkerCmd;
        uint32_t origCmdSize = dylinkerCmd->cmdsize;
        
        dylibCmd->cmd = LC_ID_DYLIB;
        dylibCmd->dylib.name.offset = sizeof(struct dylib_command); // 24 (0x18)
        dylibCmd->dylib.timestamp = 2;
        dylibCmd->dylib.current_version = 0x00010000;
        dylibCmd->dylib.compatibility_version = 0x00010000;
        
        char *destName = (char *)dylibCmd + sizeof(struct dylib_command);
        size_t maxLen = origCmdSize - sizeof(struct dylib_command);
        memset(destName, 0, maxLen);
        
        const char *base = (filePath && strlen(filePath) > 0) ? strrchr(filePath, '/') : NULL;
        base = base ? (base + 1) : (filePath ?: "guestApp");
        strncpy(destName, base, maxLen - 1);
        
        if (modified) *modified = YES;
        NSLog(@"[LCMachOHelper] 🔀 成功就地将 LC_LOAD_DYLINKER 转换为 LC_ID_DYLIB (name: %s, size: %u)", destName, origCmdSize);
    }
}

+ (BOOL)patchMachOExecutableNatively:(NSString *)executablePath error:(NSError **)error {
    int fd = open([executablePath UTF8String], O_RDWR);
    if (fd < 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"LCMachOError" code:404 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"无法打开二进制文件: %s", strerror(errno)]}];
        }
        return NO;
    }
    
    struct stat st;
    if (fstat(fd, &st) < 0 || st.st_size < sizeof(struct mach_header_64)) {
        close(fd);
        if (error) {
            *error = [NSError errorWithDomain:@"LCMachOError" code:400 userInfo:@{NSLocalizedDescriptionKey: @"二进制文件大小无效"}];
        }
        return NO;
    }
    
    void *map = mmap(NULL, st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        if (error) {
            *error = [NSError errorWithDomain:@"LCMachOError" code:500 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"内存映射失败: %s", strerror(errno)]}];
        }
        return NO;
    }
    
    BOOL patched = NO;
    uint32_t magic = *(uint32_t *)map;
    
    const char *cPath = [executablePath UTF8String];
    
    // 1. Thin Mach-O 64-bit (标准 arm64 单架构)
    if (magic == MH_MAGIC_64) {
        struct mach_header_64 *hdr = (struct mach_header_64 *)map;
        patchSingleSliceHeaderAndPagezero(cPath, hdr, (uint64_t)st.st_size, &patched);
    }
    // 2. Fat / Universal Mach-O (通用胖二进制)
    else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        struct fat_header *fat = (struct fat_header *)map;
        uint32_t nfat_arch = (magic == FAT_CIGAM) ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;
        struct fat_arch *archs = (struct fat_arch *)(map + sizeof(struct fat_header));
        
        for (uint32_t i = 0; i < nfat_arch; i++) {
            uint32_t cputype = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].cputype) : archs[i].cputype;
            uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].offset) : archs[i].offset;
            uint32_t size = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].size) : archs[i].size;
            
            if ((cputype == CPU_TYPE_ARM64 || cputype == (CPU_TYPE_ARM64 | CPU_ARCH_ABI64)) && (offset + sizeof(struct mach_header_64) <= (uint64_t)st.st_size)) {
                struct mach_header_64 *sliceHdr = (struct mach_header_64 *)(map + offset);
                if (sliceHdr->magic == MH_MAGIC_64) {
                    patchSingleSliceHeaderAndPagezero(cPath, sliceHdr, (uint64_t)size, &patched);
                }
            }
        }
    }
    
    msync(map, st.st_size, MS_SYNC);
    munmap(map, st.st_size);
    close(fd);
    
    NSLog(@"[LCMachOHelper] 🎉 原生内建引擎成功完成 Mach-O 动态库化与 __PAGEZERO 4GB 地址冲突段重定向 (patched: %d)", patched);
    return YES;
}

static void unpatchSingleSliceHeaderAndPagezero(const char *filePath, struct mach_header_64 *hdr, uint64_t sliceLimit, BOOL *modified) {
    if (hdr->filetype == MH_DYLIB) {
        hdr->filetype = MH_EXECUTE;
        // 恢复 MH_PIE (0x00200000) 标志，移除 MH_NO_REEXPORTED_DYLIBS 等 dylib 专有标志
        hdr->flags = (hdr->flags & ~0x00100000) | 0x00200000;
        if (modified) *modified = YES;
        NSLog(@"[LCMachOHelper] 🔀 已将 Mach-O 文件类型从 MH_DYLIB 还原为 MH_EXECUTE");
    }
    
    // 遍历 load commands，恢复 __PAGEZERO 与将 LC_ID_DYLIB 转回 LC_LOAD_DYLINKER
    uint8_t *cmdPtr = (uint8_t *)hdr + sizeof(struct mach_header_64);
    for (uint32_t c = 0; c < hdr->ncmds; c++) {
        struct load_command *cmd = (struct load_command *)cmdPtr;
        if ((uint8_t *)cmd + sizeof(struct load_command) > (uint8_t *)hdr + sliceLimit) {
            break;
        }
        if (cmd->cmd == LC_ID_DYLIB && cmd->cmdsize >= sizeof(struct dylinker_command) + 14) {
            // 将 LC_ID_DYLIB 还原为 LC_LOAD_DYLINKER ("/usr/lib/dyld")
            struct dylinker_command *dyCmd = (struct dylinker_command *)cmd;
            uint32_t origCmdSize = cmd->cmdsize;
            dyCmd->cmd = LC_LOAD_DYLINKER;
            dyCmd->name.offset = sizeof(struct dylinker_command);
            char *destName = (char *)dyCmd + sizeof(struct dylinker_command);
            size_t maxLen = origCmdSize - sizeof(struct dylinker_command);
            memset(destName, 0, maxLen);
            strncpy(destName, "/usr/lib/dyld", maxLen - 1);
            if (modified) *modified = YES;
            NSLog(@"[LCMachOHelper] 🔀 成功就地将 LC_ID_DYLIB 还原为 LC_LOAD_DYLINKER (/usr/lib/dyld)");
        } else if (cmd->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *seg = (struct segment_command_64 *)cmd;
            if (strncmp(seg->segname, "__PAGEZERO", 10) == 0) {
                // 恢复 64 位标准 __PAGEZERO 空间: vmaddr = 0x0, vmsize = 0x100000000 (4GB)
                if (seg->vmaddr != 0ULL || seg->vmsize != 0x100000000ULL) {
                    seg->vmaddr = 0ULL;
                    seg->vmsize = 0x100000000ULL;
                    seg->initprot = 0;
                    seg->maxprot = 0;
                    if (modified) *modified = YES;
                    NSLog(@"[LCMachOHelper] 恢复 __PAGEZERO vmaddr=0x0, vmsize=0x100000000 (4GB)");
                }
            }
        }
        if (cmd->cmdsize == 0) break;
        cmdPtr += cmd->cmdsize;
    }
}

+ (BOOL)restoreExecutableForNativeLaunch:(NSString *)executablePath error:(NSError **)error {
    int fd = open([executablePath UTF8String], O_RDWR);
    if (fd < 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"LCMachOError" code:404 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"无法打开二进制文件: %s", strerror(errno)]}];
        }
        return NO;
    }
    
    struct stat st;
    if (fstat(fd, &st) < 0 || st.st_size < sizeof(struct mach_header_64)) {
        close(fd);
        if (error) {
            *error = [NSError errorWithDomain:@"LCMachOError" code:400 userInfo:@{NSLocalizedDescriptionKey: @"二进制文件大小无效"}];
        }
        return NO;
    }
    
    void *map = mmap(NULL, st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        if (error) {
            *error = [NSError errorWithDomain:@"LCMachOError" code:500 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"内存映射失败: %s", strerror(errno)]}];
        }
        return NO;
    }
    
    BOOL modified = NO;
    uint32_t magic = *(uint32_t *)map;
    const char *cPath = [executablePath UTF8String];
    
    // 1. Thin Mach-O 64-bit
    if (magic == MH_MAGIC_64) {
        struct mach_header_64 *hdr = (struct mach_header_64 *)map;
        unpatchSingleSliceHeaderAndPagezero(cPath, hdr, (uint64_t)st.st_size, &modified);
    }
    // 2. Fat / Universal Mach-O
    else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        struct fat_header *fat = (struct fat_header *)map;
        uint32_t nfat_arch = (magic == FAT_CIGAM) ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;
        struct fat_arch *archs = (struct fat_arch *)(map + sizeof(struct fat_header));
        
        for (uint32_t i = 0; i < nfat_arch; i++) {
            uint32_t cputype = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].cputype) : archs[i].cputype;
            uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].offset) : archs[i].offset;
            uint32_t size = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].size) : archs[i].size;
            
            if ((cputype == CPU_TYPE_ARM64 || cputype == (CPU_TYPE_ARM64 | CPU_ARCH_ABI64)) && (offset + sizeof(struct mach_header_64) <= (uint64_t)st.st_size)) {
                struct mach_header_64 *sliceHdr = (struct mach_header_64 *)(map + offset);
                if (sliceHdr->magic == MH_MAGIC_64) {
                    unpatchSingleSliceHeaderAndPagezero(cPath, sliceHdr, (uint64_t)size, &modified);
                }
            }
        }
    }
    
    msync(map, st.st_size, MS_SYNC);
    munmap(map, st.st_size);
    close(fd);
    
    NSLog(@"[LCMachOHelper] 🎉 成功将二进制还原为原生 MH_EXECUTE 独立启动结构 (modified: %d): %@", modified, executablePath.lastPathComponent);
    return YES;
}

+ (BOOL)repairAndDeduplicateMachORPaths:(NSString *)executablePath error:(NSError **)error {
    int fd = open([executablePath UTF8String], O_RDWR);
    if (fd < 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"LCMachOError" code:404 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"无法打开二进制文件: %s", strerror(errno)]}];
        }
        return NO;
    }
    
    struct stat st;
    if (fstat(fd, &st) < 0 || st.st_size < sizeof(struct mach_header_64)) {
        close(fd);
        return NO;
    }
    
    void *map = mmap(NULL, st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        if (error) {
            *error = [NSError errorWithDomain:@"LCMachOError" code:500 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"内存映射失败: %s", strerror(errno)]}];
        }
        return NO;
    }
    
    __block BOOL modified = NO;
    __block int removedCount = 0;
    
    void (^processHeader)(struct mach_header_64 *) = ^(struct mach_header_64 *header) {
        if (header->magic != MH_MAGIC_64) return;
        
        NSMutableSet<NSString *> *seenRpaths = [NSMutableSet set];
        uint8_t *cmdStart = (uint8_t *)header + sizeof(struct mach_header_64);
        uint8_t *curr = cmdStart;
        
        uint32_t ncmds = header->ncmds;
        for (uint32_t i = 0; i < ncmds; ) {
            struct load_command *lc = (struct load_command *)curr;
            if (lc->cmdsize == 0 || (curr + lc->cmdsize > cmdStart + header->sizeofcmds)) {
                break;
            }
            
            if (lc->cmd == LC_RPATH) {
                struct rpath_command *rc = (struct rpath_command *)lc;
                if (rc->path.offset < rc->cmdsize) {
                    char *rpathStr = (char *)rc + rc->path.offset;
                    NSString *path = [NSString stringWithUTF8String:rpathStr];
                    if (path) {
                        if ([seenRpaths containsObject:path]) {
                            // 发现重复的 LC_RPATH！执行安全的原地平移移除
                            uint32_t cmdsize = lc->cmdsize;
                            uint8_t *nextCmd = curr + cmdsize;
                            uint32_t remainingBytes = (uint32_t)((cmdStart + header->sizeofcmds) - nextCmd);
                            if (remainingBytes > 0) {
                                memmove(curr, nextCmd, remainingBytes);
                            }
                            memset((cmdStart + header->sizeofcmds) - cmdsize, 0, cmdsize);
                            header->ncmds -= 1;
                            header->sizeofcmds -= cmdsize;
                            ncmds -= 1;
                            removedCount++;
                            modified = YES;
                            NSLog(@"[LCMachOHelper] 🧹 成功修剪并消除重复的 LC_RPATH: %@", path);
                            continue; // 保持当前 curr 游标，继续检查挪移过来的下一个 load command
                        } else {
                            [seenRpaths addObject:path];
                        }
                    }
                }
            }
            
            curr += lc->cmdsize;
            i++;
        }
    };
    
    uint32_t magic = *(uint32_t *)map;
    if (magic == MH_MAGIC_64) {
        processHeader((struct mach_header_64 *)map);
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        struct fat_header *fat = (struct fat_header *)map;
        uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;
        struct fat_arch *archs = (struct fat_arch *)(map + sizeof(struct fat_header));
        for (uint32_t i = 0; i < nfat; i++) {
            uint32_t cputype = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].cputype) : archs[i].cputype;
            uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].offset) : archs[i].offset;
            if ((cputype == CPU_TYPE_ARM64 || cputype == (CPU_TYPE_ARM64 | CPU_ARCH_ABI64)) && offset + sizeof(struct mach_header_64) <= st.st_size) {
                processHeader((struct mach_header_64 *)(map + offset));
            }
        }
    }
    
    if (modified) {
        msync(map, st.st_size, MS_SYNC);
        NSLog(@"[LCMachOHelper] ✅ Mach-O 头部清理完毕，共移除 %d 个重复的 LC_RPATH 加载命令", removedCount);
    }
    munmap(map, st.st_size);
    close(fd);
    return YES;
}

+ (void)fixupAppBundleSlices:(NSURL *)bundleURL {
    void *lcHandle = [self getLiveContainerSharedHandle];
    if (lcHandle) {
        LCPatchAppBundleFixupARM64eSliceFunc fnFixup = (LCPatchAppBundleFixupARM64eSliceFunc)dlsym(lcHandle, "LCPatchAppBundleFixupARM64eSlice");
        if (fnFixup) {
            fnFixup(bundleURL);
        }
    }
}


static NSBundle *s_realHostBundle = nil;
static NSString *s_realHostBundleID = nil;

+ (void)setHostRealBundle:(NSBundle *)bundle {
    if (bundle) {
        s_realHostBundle = bundle;
        NSString *bid = bundle.bundleIdentifier;
        if (bid.length > 0) {
            s_realHostBundleID = [bid copy];
        }
    }
}

+ (nullable NSBundle *)hostRealBundle {
    return s_realHostBundle;
}

+ (NSString *)hostBundleIdentifier {
    if (s_realHostBundleID && s_realHostBundleID.length > 0) {
        return s_realHostBundleID;
    }
    
    // 方案 1：从 UserDefaults 中读取（宿主启动初期在 main.m 未被 hook 前保存）
    NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:@"GnoixHostRealBundleIdentifier"];
    if (saved.length > 0) {
        s_realHostBundleID = [saved copy];
        return s_realHostBundleID;
    }
    
    // 方案 2：如果客态还未运行，直接从 mainBundle 获取
    if (![self isContainerGuestRunning]) {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        if (bid.length > 0) {
            s_realHostBundleID = [bid copy];
            return s_realHostBundleID;
        }
    }
    
    return @"cn.oily.Gnoix";
}

+ (NSString *)realHostDocumentsDirectory {
    // 1. 优先读取宿主 main.m 预埋的纯正环境变量
    const char *envRealDocs = getenv("GNOIX_REAL_DOCUMENTS");
    if (envRealDocs && strlen(envRealDocs) > 0) {
        NSString *path = [NSString stringWithUTF8String:envRealDocs];
        struct stat st;
        if (stat(path.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
            return path;
        }
    }
    
    // 2. 从 LC_HOME_PATH 推导 (宿主 HOME/Documents)
    const char *lcHome = getenv("LC_HOME_PATH");
    if (lcHome && strlen(lcHome) > 0) {
        NSString *path = [[NSString stringWithUTF8String:lcHome] stringByAppendingPathComponent:@"Documents"];
        struct stat st;
        if (stat(path.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
            return path;
        }
    }
    
    // 3. 从 HOME 环境变量推导 (客态运行时 HOME 可能包含客态私有子路径 Documents/Data/Application/<UUID>)
    const char *home = getenv("HOME");
    if (home && strlen(home) > 0) {
        NSString *homeStr = [NSString stringWithUTF8String:home];
        NSRange r = [homeStr rangeOfString:@"/Documents/Data/Application/"];
        if (r.location != NSNotFound) {
            NSString *docs = [homeStr substringToIndex:r.location + @"/Documents".length];
            struct stat st;
            if (stat(docs.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
                return docs;
            }
        }
        NSRange rData = [homeStr rangeOfString:@"/Data/Application/"];
        if (rData.location != NSNotFound) {
            NSString *hostHome = [homeStr substringToIndex:rData.location];
            NSString *docs = [hostHome stringByAppendingPathComponent:@"Documents"];
            struct stat st;
            if (stat(docs.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
                return docs;
            }
        }
        NSString *docs = [homeStr stringByAppendingPathComponent:@"Documents"];
        struct stat st;
        if (stat(docs.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
            return docs;
        }
    }
    
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
}

+ (void)writeLaunchHandoffToHost:(NSString *)folderName
                        dataUUID:(NSString *)dataUUID
                       requestID:(NSString *)requestID
                       timestamp:(NSTimeInterval)timestamp
                 needInternalJIT:(BOOL)needInternalJIT
                       ignoreJIT:(BOOL)ignoreJIT {
    if (folderName.length == 0) return;
    NSString *uuid = dataUUID ?: @"";
    NSString *rid = requestID.length > 0 ? requestID : [[NSUUID UUID] UUIDString];

    void (^apply)(NSUserDefaults *) = ^(NSUserDefaults *ud) {
        if (!ud) return;
        [ud setObject:folderName forKey:@"selected"];
        [ud setObject:uuid forKey:@"selectedContainer"];
        [ud setObject:uuid forKey:@"lastLaunchDataUUID"];
        [ud setObject:rid forKey:@"GnoixContainerLaunchRequestID"];
        [ud setDouble:timestamp forKey:@"GnoixContainerLaunchRequestTime"];
        [ud setBool:NO forKey:@"LCKeepSelectedWhenQuit"];
        [ud setBool:ignoreJIT forKey:@"LCIgnoreJITOnLaunch"];
        [ud setBool:needInternalJIT forKey:@"GnoixNeedInternalJIT"];
        // 桌面快捷方式切换应用时跳过 LiveContainer 的「确认切换」弹窗
        [ud setBool:YES forKey:@"LCSwitchAppWithoutAsking"];
        [ud setBool:[self isContainerGuestRunning] forKey:@"GnoixSkipGuestLaunchOverlay"];
        [ud synchronize];
    };

    // 1. 宿主标准域（未开启数据隔离时生效）
    apply([NSUserDefaults standardUserDefaults]);

    // 2. LiveContainer 官方识别域（客态运行时的关键读取来源）
    SEL lcSel = NSSelectorFromString(@"lcUserDefaults");
    if ([NSUserDefaults respondsToSelector:lcSel]) {
        apply((NSUserDefaults *)[NSUserDefaults performSelector:lcSel]);
    }
    SEL sharedSel = NSSelectorFromString(@"lcSharedDefaults");
    if ([NSUserDefaults respondsToSelector:sharedSel]) {
        apply((NSUserDefaults *)[NSUserDefaults performSelector:sharedSel]);
    }

    // 3. App Group 共享套件
    NSMutableArray<NSString *> *suites = [NSMutableArray arrayWithObjects:
        @"group.com.kdt.livecontainer.shared",
        @"group.cn.oily.gnoix.lcdata", nil];
    Class sharedUtils = NSClassFromString(@"LCSharedUtils");
    SEL gidSel = NSSelectorFromString(@"appGroupID");
    if (sharedUtils && [sharedUtils respondsToSelector:gidSel]) {
        NSString *gid = [sharedUtils performSelector:gidSel];
        if (gid.length && ![suites containsObject:gid]) {
            [suites addObject:gid];
        }
    }
    for (NSString *suite in suites) {
        apply([[NSUserDefaults alloc] initWithSuiteName:suite]);
    }

    // 4. 物理凭据文件必须落在真实宿主 Documents（客态下 documentDirectory 会被重定向）
    NSString *docs = [self realHostDocumentsDirectory];
    if (docs.length == 0) {
        docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    }
    if (docs.length > 0) {
        NSDictionary *payload = @{
            @"selected": folderName,
            @"selectedContainer": uuid,
            @"lastLaunchDataUUID": uuid,
            @"GnoixContainerLaunchRequestID": rid,
            @"GnoixContainerLaunchRequestTime": @(timestamp),
            @"GnoixNeedInternalJIT": @(needInternalJIT),
            @"LCIgnoreJITOnLaunch": @(ignoreJIT),
            @"GnoixSkipGuestLaunchOverlay": @([self isContainerGuestRunning])
        };
        [payload writeToFile:[docs stringByAppendingPathComponent:@"next_launch_container.plist"] atomically:YES];
        // 清掉崩溃守卫标记，避免新进程被误判为上次异常退出
        [[NSFileManager defaultManager] removeItemAtPath:[docs stringByAppendingPathComponent:@"container_launch_in_progress.flag"] error:nil];
    }
    NSLog(@"[GnoixContainer] 📝 已写入启动交接凭据: selected=%@ reqID=%@ needJIT=%d ignoreJIT=%d docs=%@", folderName, rid, needInternalJIT, ignoreJIT, docs);
}

+ (void)relaunchHostApp {
    NSString *bundleId = [self hostBundleIdentifier];
    NSString *requestID = [[NSUserDefaults standardUserDefaults] stringForKey:@"GnoixContainerLaunchRequestID"];
    NSString *selectedApp = [[NSUserDefaults standardUserDefaults] stringForKey:@"selected"];
    NSLog(@"[GnoixContainer] 🚀 正在重启交接, bundleId=%@, requestID=%@, app=%@", bundleId, requestID, selectedApp ?: @"unknown");
    GnoixWriteContainerBootLog([NSString stringWithFormat:@"🚀 正在重启交接唤醒宿主, bundleId=%@, requestID=%@, app=%@", bundleId, requestID, selectedApp ?: @"unknown"]);

    void (^terminateSelf)(void) = ^{
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            NSLog(@"[GnoixContainer] 🔄 自启请求已被系统接受，正在退出当前进程以完成交接...");
            GnoixWriteContainerBootLog(@"🔄 自启请求已被系统接受，正在退出当前进程以完成交接...");
            
            // 关键安全清理：主动自启交接退出前，清理 container_launch_in_progress.flag，防止新进程被误判为上次崩溃
            NSString *docs = [LCMachOHelper realHostDocumentsDirectory];
            if (docs.length > 0) {
                NSString *flag = [docs stringByAppendingPathComponent:@"container_launch_in_progress.flag"];
                [[NSFileManager defaultManager] removeItemAtPath:flag error:nil];
            }
#if defined(__arm64__)
            __asm__ __volatile__ (
                "mov x0, #31\n"
                "mov x16, #26\n"
                "svc #0x80"
            );
#endif
            kill(getpid(), SIGKILL);
        });
    };

    // 核心对齐：向 LiveContainerShared 设置全局 lcMainBundle 指针，确保其指向宿主真实 Bundle
    NSBundle *realHost = [self hostRealBundle] ?: [NSBundle mainBundle];
    void *lcHandle = [self getLiveContainerSharedHandle];
    if (lcHandle) {
        NSBundle * __strong *pMainBundle = (NSBundle * __strong *)dlsym(lcHandle, "lcMainBundle");
        if (pMainBundle) {
            *pMainBundle = realHost;
        }
    }

extern void GnoixLCContainerSetInternalRelaunch(bool active);

    // 方案 1：调用 LiveContainer 官方原生自启唤醒实现 (LCSharedUtils launchToGuestAppWithClassicMode:)
    // 关键保障：通过上面锁定 lcMainBundle 为宿主真实 Bundle，彻底杜绝唤醒外部 LiveContainer
    Class sharedUtils = NSClassFromString(@"LCSharedUtils");
    SEL launchSel = NSSelectorFromString(@"launchToGuestAppWithClassicMode:");
    if (sharedUtils && [sharedUtils respondsToSelector:launchSel]) {
        NSLog(@"[GnoixContainer] 🚀 正在通过 LCSharedUtils 官方通道重启唤醒宿主...");
        GnoixLCContainerSetInternalRelaunch(true);
        BOOL ok = ((BOOL (*)(id, SEL, NSUInteger))[sharedUtils methodForSelector:launchSel])(sharedUtils, launchSel, 0);
        GnoixLCContainerSetInternalRelaunch(false);
        if (ok) {
            NSLog(@"[GnoixContainer] ✅ LCSharedUtils 官方通道调度成功");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(200 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                terminateSelf();
            });
            return;
        }
    }

    // 方案 2：LSApplicationWorkspace 唤醒宿主 Gnoix 本身
    Class wsClass = NSClassFromString(@"LSApplicationWorkspace") ?: objc_lookUpClass("LSApplicationWorkspace");
    id workspace = (wsClass && [wsClass respondsToSelector:@selector(defaultWorkspace)]) ? [wsClass performSelector:@selector(defaultWorkspace)] : nil;

    if (workspace) {
        Class configClass = NSClassFromString(@"_LSOpenConfiguration") ?: objc_lookUpClass("_LSOpenConfiguration");
        id config = configClass ? [[configClass alloc] init] : nil;
        SEL selector = @selector(openApplicationWithBundleIdentifier:configuration:completionHandler:);
        if (![workspace respondsToSelector:selector]) {
            selector = NSSelectorFromString(@"openApplicationWithBundleIdentifier:usingConfiguration:completionHandler:");
        }
        if ([workspace respondsToSelector:selector]) {
            typedef void (*OpenAppFunc)(id, SEL, NSString *, id, void (^)(BOOL, NSError *));
            OpenAppFunc openApp = (OpenAppFunc)[workspace methodForSelector:selector];
            openApp(workspace, selector, bundleId, config, ^(BOOL ok, NSError *error) {
                NSLog(@"[GnoixContainer] LSApplicationWorkspace 唤醒结果: success=%d, error=%@", ok, error);
                if (ok) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                        terminateSelf();
                    });
                }
            });
        } else {
            SEL openBundleIDSel = @selector(openApplicationWithBundleID:);
            if ([workspace respondsToSelector:openBundleIDSel]) {
                ((BOOL (*)(id, SEL, NSString *))[workspace methodForSelector:openBundleIDSel])(workspace, openBundleIDSel, bundleId);
            }
        }
    }

    // 方案 2：UIApplication openURL 打开 Gnoix 原生独占 Scheme (gnoix://livecontainer-relaunch)
    NSURL *relaunchURL = [NSURL URLWithString:@"gnoix://livecontainer-relaunch"];
    UIApplication *app = [UIApplication sharedApplication];
    if (relaunchURL && [app respondsToSelector:@selector(openURL:options:completionHandler:)]) {
        [app openURL:relaunchURL options:@{} completionHandler:^(BOOL ok) {
            NSLog(@"[GnoixContainer] openURL (gnoix://) 调度回调: success=%d", ok);
            if (ok) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    terminateSelf();
                });
            }
        }];
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(500 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        terminateSelf();
    });
}

+ (BOOL)isMachODylib:(NSString *)path {
    int fd = open([path UTF8String], O_RDONLY);
    if (fd < 0) return NO;
    uint32_t magic = 0;
    if (read(fd, &magic, sizeof(magic)) != sizeof(magic)) {
        close(fd);
        return NO;
    }
    if (magic == MH_MAGIC_64) {
        struct mach_header_64 hdr;
        lseek(fd, 0, SEEK_SET);
        if (read(fd, &hdr, sizeof(hdr)) == sizeof(hdr)) {
            close(fd);
            return (hdr.filetype == MH_DYLIB);
        }
    }
    close(fd);
    return NO;
}

+ (BOOL)isMachOProperlyPatchedDylib:(NSString *)path {
    if (!path.length || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        return NO;
    }
    int fd = open([path UTF8String], O_RDONLY);
    if (fd < 0) return NO;
    
    struct stat st;
    if (fstat(fd, &st) < 0 || st.st_size < sizeof(struct mach_header_64)) {
        close(fd);
        return NO;
    }
    
    uint32_t magic = 0;
    if (read(fd, &magic, sizeof(magic)) != sizeof(magic)) {
        close(fd);
        return NO;
    }
    
    uint64_t sliceOffset = 0;
    if (magic == MH_MAGIC_64) {
        sliceOffset = 0;
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        struct fat_header fat;
        lseek(fd, 0, SEEK_SET);
        if (read(fd, &fat, sizeof(fat)) == sizeof(fat)) {
            uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fat.nfat_arch) : fat.nfat_arch;
            for (uint32_t i = 0; i < nfat; i++) {
                struct fat_arch arch;
                if (read(fd, &arch, sizeof(arch)) != sizeof(arch)) break;
                uint32_t cputype = (magic == FAT_CIGAM) ? OSSwapInt32(arch.cputype) : arch.cputype;
                uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(arch.offset) : arch.offset;
                if (cputype == CPU_TYPE_ARM64 || cputype == (CPU_TYPE_ARM64 | CPU_ARCH_ABI64)) {
                    sliceOffset = offset;
                    break;
                }
            }
        }
    } else {
        close(fd);
        return NO;
    }
    
    lseek(fd, sliceOffset, SEEK_SET);
    struct mach_header_64 hdr;
    if (read(fd, &hdr, sizeof(hdr)) != sizeof(hdr)) {
        close(fd);
        return NO;
    }
    
    if (hdr.magic != MH_MAGIC_64 || hdr.filetype != MH_DYLIB) {
        close(fd);
        return NO;
    }
    
    BOOL hasIdDylib = NO;
    BOOL pagezeroValid = YES;
    
    if (hdr.sizeofcmds > 0 && hdr.sizeofcmds < (uint64_t)st.st_size) {
        uint8_t *cmds = malloc(hdr.sizeofcmds);
        if (cmds) {
            if (read(fd, cmds, hdr.sizeofcmds) == hdr.sizeofcmds) {
                uint8_t *p = cmds;
                for (uint32_t i = 0; i < hdr.ncmds; i++) {
                    struct load_command *lc = (struct load_command *)p;
                    if (p + sizeof(struct load_command) > cmds + hdr.sizeofcmds) break;
                    if (lc->cmd == LC_ID_DYLIB) {
                        hasIdDylib = YES;
                    } else if (lc->cmd == LC_SEGMENT_64) {
                        struct segment_command_64 *seg = (struct segment_command_64 *)lc;
                        if (strncmp(seg->segname, "__PAGEZERO", 10) == 0) {
                            // 若 __PAGEZERO 的 vmaddr 仍为 0 或 vmsize > 0x4000，说明未完成 LiveContainer 规范修补
                            if (seg->vmaddr == 0 || seg->vmsize > 0x4000) {
                                pagezeroValid = NO;
                            }
                        }
                    }
                    if (lc->cmdsize == 0) break;
                    p += lc->cmdsize;
                }
            }
            free(cmds);
        }
    }
    close(fd);
    return (hasIdDylib && pagezeroValid);
}

+ (BOOL)hasChainedFixupsSegmentCountMismatch:(NSString *)path {
    // 方法名保留兼容：实际同时检测 chained fixups 段数不匹配与 LC_SYMTAB 字符串池未 8 字节对齐，
    // 二者任一命中都需要 LCBootstrap 在 iOS 27 上启用 bypass_linkedit_checks。
    if (path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        return NO;
    }

    int fd = open([path UTF8String], O_RDONLY);
    if (fd < 0) return NO;

    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < sizeof(struct mach_header_64)) {
        close(fd);
        return NO;
    }

    const uint8_t *map = (const uint8_t *)mmap(NULL, st.st_size, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (map == MAP_FAILED) return NO;

    BOOL mismatch = NO;
    uint32_t magic = *(const uint32_t *)map;
    if (magic == MH_MAGIC_64) {
        mismatch = LCScanLinkeditMismatchInSlice(map, (uint64_t)st.st_size);
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        const struct fat_header *fat = (const struct fat_header *)map;
        uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;
        uint64_t archsEnd = sizeof(struct fat_header) + (uint64_t)nfat * sizeof(struct fat_arch);
        if (archsEnd <= (uint64_t)st.st_size) {
            const struct fat_arch *archs = (const struct fat_arch *)(map + sizeof(struct fat_header));
            for (uint32_t i = 0; i < nfat && !mismatch; i++) {
                uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].offset) : archs[i].offset;
                uint32_t size = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].size) : archs[i].size;
                if (offset > (uint64_t)st.st_size || size > (uint64_t)st.st_size - offset) continue;
                if (LCScanLinkeditMismatchInSlice(map + offset, size)) {
                    mismatch = YES;
                }
            }
        }
    }

    munmap((void *)map, st.st_size);
    return mismatch;
}

static uint32_t LCSDKVersionInMachOSlice(const uint8_t *slice, uint64_t limit) {
    if (!slice || limit < sizeof(struct mach_header_64)) return 0;
    const struct mach_header_64 *hdr = (const struct mach_header_64 *)slice;
    if (hdr->magic != MH_MAGIC_64) return 0;
    const uint8_t *end = slice + limit;
    const struct load_command *cmd = (const struct load_command *)(hdr + 1);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        if ((const uint8_t *)cmd + sizeof(struct load_command) > end) break;
        if (cmd->cmdsize < sizeof(struct load_command) || (const uint8_t *)cmd + cmd->cmdsize > end) break;
        if (cmd->cmd == LC_BUILD_VERSION && cmd->cmdsize >= sizeof(struct build_version_command)) {
            const struct build_version_command *bv = (const struct build_version_command *)cmd;
            if (bv->sdk != 0) return bv->sdk;
        } else if (cmd->cmd == LC_VERSION_MIN_IPHONEOS && cmd->cmdsize >= sizeof(struct version_min_command)) {
            const struct version_min_command *vm = (const struct version_min_command *)cmd;
            if (vm->sdk != 0) return vm->sdk;
            if (vm->version != 0) return vm->version;
        }
        cmd = (const struct load_command *)((const uint8_t *)cmd + cmd->cmdsize);
    }
    return 0;
}

+ (uint32_t)guestSDKVersionForExecutable:(NSString *)path {
    if (path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) return 0;
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return 0;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < (off_t)sizeof(struct mach_header_64)) {
        close(fd);
        return 0;
    }
    const uint8_t *map = (const uint8_t *)mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (map == MAP_FAILED) return 0;

    uint32_t sdk = 0;
    uint32_t magic = *(const uint32_t *)map;
    if (magic == MH_MAGIC_64) {
        sdk = LCSDKVersionInMachOSlice(map, (uint64_t)st.st_size);
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        const struct fat_header *fat = (const struct fat_header *)map;
        uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;
        uint64_t archsEnd = sizeof(struct fat_header) + (uint64_t)nfat * sizeof(struct fat_arch);
        if (archsEnd <= (uint64_t)st.st_size) {
            const struct fat_arch *archs = (const struct fat_arch *)(map + sizeof(struct fat_header));
            for (uint32_t i = 0; i < nfat && sdk == 0; i++) {
                uint32_t cputype = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].cputype) : archs[i].cputype;
                uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].offset) : archs[i].offset;
                uint32_t size = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].size) : archs[i].size;
                if (cputype != CPU_TYPE_ARM64) continue;
                if (offset > (uint64_t)st.st_size || size > (uint64_t)st.st_size - offset) continue;
                sdk = LCSDKVersionInMachOSlice(map + offset, size);
            }
        }
    } else if (magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64) {
        const struct fat_header *fat = (const struct fat_header *)map;
        uint32_t nfat = (magic == FAT_CIGAM_64) ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;
        uint64_t archsEnd = sizeof(struct fat_header) + (uint64_t)nfat * sizeof(struct fat_arch_64);
        if (archsEnd <= (uint64_t)st.st_size) {
            const struct fat_arch_64 *archs = (const struct fat_arch_64 *)(map + sizeof(struct fat_header));
            for (uint32_t i = 0; i < nfat && sdk == 0; i++) {
                uint32_t cputype = (magic == FAT_CIGAM_64) ? OSSwapInt32(archs[i].cputype) : archs[i].cputype;
                uint64_t offset = (magic == FAT_CIGAM_64) ? OSSwapInt64(archs[i].offset) : archs[i].offset;
                uint64_t size = (magic == FAT_CIGAM_64) ? OSSwapInt64(archs[i].size) : archs[i].size;
                if (cputype != CPU_TYPE_ARM64) continue;
                if (offset > (uint64_t)st.st_size || size > (uint64_t)st.st_size - offset) continue;
                sdk = LCSDKVersionInMachOSlice(map + offset, size);
            }
        }
    }
    munmap((void *)map, (size_t)st.st_size);

    // 对齐官方 LiveContainer：低于 iOS 11 SDK 的 32 位/极老 App 统一抬升到 0xb0000
    if (sdk != 0 && sdk < 0xb0000) {
        sdk = 0xb0000;
    }
    return sdk;
}

+ (BOOL)isMachOFile:(NSString *)path {
    int fd = open([path UTF8String], O_RDONLY);
    if (fd < 0) return NO;
    uint32_t magic = 0;
    if (read(fd, &magic, sizeof(magic)) != sizeof(magic)) {
        close(fd);
        return NO;
    }
    close(fd);
    return (magic == MH_MAGIC_64 || magic == MH_CIGAM_64 ||
            magic == MH_MAGIC || magic == MH_CIGAM ||
            magic == FAT_MAGIC || magic == FAT_CIGAM ||
            magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64);
}

static BOOL _isContainerGuestRunning = NO;
static __weak id _lcActiveWindowScene = nil;

+ (BOOL)isContainerGuestRunning {
    return _isContainerGuestRunning;
}

+ (void)setContainerGuestRunning:(BOOL)running {
    _isContainerGuestRunning = running;
}

+ (void)setActiveWindowScene:(nullable id)scene {
    _lcActiveWindowScene = scene;
}

+ (nullable id)activeWindowScene {
    if (_lcActiveWindowScene) {
        return _lcActiveWindowScene;
    }
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]] &&
                (scene.activationState == UISceneActivationStateForegroundActive ||
                 scene.activationState == UISceneActivationStateForegroundInactive)) {
                return scene;
            }
        }
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                return scene;
            }
        }
    }
    return nil;
}

+ (nullable id)findPrimaryGuestWindow {
    UIWindow *bestWindow = nil;
    UIApplication *application = [UIApplication sharedApplication];
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in application.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
                NSString *className = NSStringFromClass(candidate.class);
                if ([className hasPrefix:@"_"] ||
                    [className containsString:@"RemoteKeyboard"] ||
                    [className containsString:@"TextEffects"] ||
                    [className containsString:@"SingleTask"] ||
                    [className containsString:@"OverlayWindow"] ||
                    [candidate.accessibilityIdentifier isEqualToString:@"GuestLaunchOverlayWindow"] ||
                    [candidate.accessibilityIdentifier isEqualToString:@"GnoixSingleTaskOverlayWindow"]) continue;
                if (candidate.rootViewController && !candidate.hidden && candidate.alpha > 0.01) {
                    bestWindow = candidate;
                    break;
                }
            }
            if (bestWindow) break;
            
            // 宽容模式：如果尚未完成可见性或控制器挂载，但已有客态创建的真实 UIWindow
            for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
                NSString *className = NSStringFromClass(candidate.class);
                if ([className hasPrefix:@"_"] ||
                    [className containsString:@"RemoteKeyboard"] ||
                    [className containsString:@"TextEffects"] ||
                    [className containsString:@"SingleTask"] ||
                    [className containsString:@"OverlayWindow"] ||
                    [candidate.accessibilityIdentifier isEqualToString:@"GuestLaunchOverlayWindow"] ||
                    [candidate.accessibilityIdentifier isEqualToString:@"GnoixSingleTaskOverlayWindow"]) continue;
                bestWindow = candidate;
                break;
            }
            if (bestWindow) break;
        }
    }
    if (!bestWindow) {
        NSArray *windows = application.windows;
        for (UIWindow *candidate in windows) {
            NSString *className = NSStringFromClass(candidate.class);
            if ([className hasPrefix:@"_"] ||
                [className containsString:@"RemoteKeyboard"] ||
                [className containsString:@"TextEffects"] ||
                [className containsString:@"SingleTask"] ||
                [className containsString:@"OverlayWindow"] ||
                [candidate.accessibilityIdentifier isEqualToString:@"GuestLaunchOverlayWindow"] ||
                [candidate.accessibilityIdentifier isEqualToString:@"GnoixSingleTaskOverlayWindow"]) continue;
            if (candidate.rootViewController && !candidate.hidden && candidate.alpha > 0.01) {
                bestWindow = candidate;
                break;
            }
        }
    }
    if (!bestWindow) {
        NSArray *windows = application.windows;
        for (UIWindow *candidate in windows) {
            NSString *className = NSStringFromClass(candidate.class);
            if ([className hasPrefix:@"_"] ||
                [className containsString:@"RemoteKeyboard"] ||
                [className containsString:@"TextEffects"] ||
                [className containsString:@"SingleTask"] ||
                [className containsString:@"OverlayWindow"] ||
                [candidate.accessibilityIdentifier isEqualToString:@"GuestLaunchOverlayWindow"] ||
                [candidate.accessibilityIdentifier isEqualToString:@"GnoixSingleTaskOverlayWindow"]) continue;
            bestWindow = candidate;
            break;
        }
    }
    if (!bestWindow) {
        id<UIApplicationDelegate> delegate = [UIApplication sharedApplication].delegate;
        if ([delegate respondsToSelector:@selector(window)]) {
            bestWindow = [delegate window];
        }
        if (!bestWindow && delegate) {
            @try {
                id val = [(id)delegate valueForKey:@"window"];
                if ([val isKindOfClass:[UIWindow class]]) {
                    bestWindow = (UIWindow *)val;
                }
            } @catch (NSException *e) {}
        }
    }
    if (!bestWindow) {
        bestWindow = application.keyWindow;
    }
    if ([bestWindow.accessibilityIdentifier isEqualToString:@"GuestLaunchOverlayWindow"]) {
        bestWindow = nil;
    }
    if (bestWindow && bestWindow.windowScene == nil) {
        UIWindowScene *activeScene = (UIWindowScene *)[self activeWindowScene];
        if (activeScene && [activeScene isKindOfClass:[UIWindowScene class]]) {
            bestWindow.windowScene = activeScene;
        }
    }
    return bestWindow;
}

+ (void)bindAllDanglingWindowsToScene:(nullable id)scene {
    if (!scene || ![scene isKindOfClass:[UIWindowScene class]]) {
        scene = [self activeWindowScene];
    }
    if (!scene || ![scene isKindOfClass:[UIWindowScene class]]) {
        return;
    }
    UIWindowScene *windowScene = (UIWindowScene *)scene;

    void (^doBind)(void) = ^{
        @try {
            id<UIApplicationDelegate> delegate = [UIApplication sharedApplication].delegate;

            NSMutableArray<UIWindow *> *candidateWindows = [NSMutableArray array];

            NSArray *windows = [UIApplication sharedApplication].windows;
            if (windows) {
                for (UIWindow *win in windows) {
                    if (![candidateWindows containsObject:win]) {
                        [candidateWindows addObject:win];
                    }
                }
            }

            if ([delegate respondsToSelector:@selector(window)]) {
                UIWindow *delWin = [delegate window];
                if (delWin && ![candidateWindows containsObject:delWin]) {
                    [candidateWindows addObject:delWin];
                }
            }
            if (delegate) {
                @try {
                    id val = [(id)delegate valueForKey:@"window"];
                    if ([val isKindOfClass:[UIWindow class]] && ![candidateWindows containsObject:val]) {
                        [candidateWindows addObject:(UIWindow *)val];
                    }
                } @catch (NSException *e) {}
            }

            UIWindow *keyWin = [UIApplication sharedApplication].keyWindow;
            if (keyWin && ![candidateWindows containsObject:keyWin]) {
                [candidateWindows addObject:keyWin];
            }

            for (UIWindow *win in candidateWindows) {
                NSString *className = NSStringFromClass([win class]);
                if ([className containsString:@"RemoteKeyboard"] || [className containsString:@"TextEffect"] || [win.accessibilityIdentifier isEqualToString:@"GuestLaunchOverlayWindow"]) {
                    continue;
                }

                if (win.windowScene == nil) {
                    win.windowScene = windowScene;
                    LCGuestLog(@"🪟 官方对齐：将客态悬空窗口 [%@] 安全关联至活动 UIWindowScene: %@", className, windowScene);
                }
                lc_reconcileWindowGeometry(win, windowScene);
            }
        } @catch (NSException *e) {
            LCGuestLog(@"⚠️ bindAllDanglingWindowsToScene 异常: %@", e);
        }
    };

    if ([NSThread isMainThread]) {
        doBind();
    } else {
        dispatch_async(dispatch_get_main_queue(), doBind);
    }
}

+ (void)reconcilePrimaryGuestWindowGeometry {
    void (^doReconcile)(void) = ^{
        UIWindowScene *scene = [self activeWindowScene];
        if (!scene || ![scene isKindOfClass:[UIWindowScene class]]) {
            for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    scene = (UIWindowScene *)s;
                    break;
                }
            }
        }
        if (!scene) return;
        
        id primary = [self findPrimaryGuestWindow];
        if (primary && [primary isKindOfClass:[UIWindow class]]) {
            lc_reconcileWindowGeometry((UIWindow *)primary, scene);
        }
        [self bindAllDanglingWindowsToScene:scene];
    };
    if ([NSThread isMainThread]) {
        doReconcile();
    } else {
        dispatch_async(dispatch_get_main_queue(), doReconcile);
    }
}

+ (void)setCurrentGuestAppPath:(nullable NSString *)path {
    _currentGuestAppPath = [path copy];
}

+ (nullable NSString *)currentGuestAppPath {
    return _currentGuestAppPath;
}

+ (nullable NSString *)currentGuestSceneDelegateClassName {
    NSString *appPath = [self currentGuestAppPath];
    if (!appPath || appPath.length == 0) {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSString *selected = [defaults stringForKey:@"selected"];
        if (selected.length > 0 && ![selected isEqualToString:@"ui"]) {
            NSString *docs = [self realHostDocumentsDirectory];
            NSString *candidate = [[docs stringByAppendingPathComponent:@"Applications"] stringByAppendingPathComponent:selected];
            if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
                appPath = candidate;
            }
        }
    }
    if (!appPath || ![[NSFileManager defaultManager] fileExistsAtPath:appPath]) {
        return nil;
    }
    
    NSString *plistPath = [appPath stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:plistPath];
    if (!plist) return nil;
    
    NSDictionary *sceneManifest = plist[@"UIApplicationSceneManifest"];
    if (![sceneManifest isKindOfClass:[NSDictionary class]]) return nil;
    
    NSDictionary *sceneConfigs = sceneManifest[@"UISceneConfigurations"];
    if (![sceneConfigs isKindOfClass:[NSDictionary class]]) return nil;
    
    NSArray *appConfigs = sceneConfigs[@"UIWindowSceneSessionRoleApplication"];
    if (![appConfigs isKindOfClass:[NSArray class]] || appConfigs.count == 0) return nil;
    
    for (id item in appConfigs) {
        if ([item isKindOfClass:[NSDictionary class]]) {
            NSString *className = item[@"UISceneDelegateClassName"];
            if (className.length > 0) {
                return className;
            }
        }
    }
    return nil;
}

+ (void)ensureExecutablePermissionsForBundle:(NSURL *)bundleURL {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtURL:bundleURL
                                 includingPropertiesForKeys:@[NSURLIsRegularFileKey]
                                                    options:NSDirectoryEnumerationSkipsHiddenFiles
                                               errorHandler:nil];
    for (NSURL *fileURL in enumerator) {
        NSNumber *isRegular = nil;
        if ([fileURL getResourceValue:&isRegular forKey:NSURLIsRegularFileKey error:nil] && [isRegular boolValue]) {
            NSString *filePath = fileURL.path;
            if ([self isMachOFile:filePath]) {
                chmod([filePath UTF8String], 0755);
            }
        }
    }
    NSLog(@"[LCMachOHelper] 🛡️ 已完成 %@ 内所有 Mach-O 与 Framework 二进制 0755 执行权限校准", bundleURL.lastPathComponent);
}

+ (void)patchVisualProviderCompatibility {
    lc_patchQMUICompatibilityIfNeeded();
}

+ (void)installWindowSceneFix {
    [self installGuestCompatibilityHooks];
}

+ (void)installGuestCompatibilityHooks {
    // 幂等执行：首次在 TweakLoader 加载前捕获 UIKit 原生 IMP，TweakLoader 加载后再次调用以锁定安全 IMP
    lc_installDocumentPickerCompatibilityHooks();
    lc_installStatusBarSDK27BridgeIfNeeded();
    
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        LCGuestLog(@"🚀 正在安装官方规范客态应用防崩与兼容内核...");
        lc_installNavigationTransitionCompatIfNeeded();
        
        // 1. 安装客态崩溃黑匣子 (致命信号全面捕获落盘)
        LCInstallGuestCrashHandler();
        
        // 2. 安装断言处理器全局防护，杜绝任何第三方库/系统组件断言引发客态闪退 (SIGTRAP 5)
        lc_swizzleMethod([NSAssertionHandler class],
                         @selector(handleFailureInMethod:object:file:lineNumber:description:),
                         @selector(lc_safe_handleFailureInMethod:object:file:lineNumber:description:));
        lc_swizzleMethod([NSAssertionHandler class],
                         @selector(handleFailureInFunction:file:lineNumber:description:),
                         @selector(lc_safe_handleFailureInFunction:file:lineNumber:description:));
        
        // 3. 安装私有 KVC 与导航栏兼容兜底，彻底解决企业微信等老 App 在 iOS 26/27 上的导航栏崩溃
        lc_installNavigationBarKVCShield();
        lc_installGlobalPrivateKVCNets();
        lc_swizzleMethod([UIApplication class], @selector(setDelegate:), @selector(lc_setDelegate:));

        // 4. 在经典单开模式下，客态启动完成后加载全部沙盒插件（全局/专属/公共插件并生成诊断报告）
        static void (^lc_loadAllTweaksDirectly)(void) = ^{
            static dispatch_once_t gnoixTLOnce;
            dispatch_once(&gnoixTLOnce, ^{
                NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
                NSDictionary *guestInfo = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                if ([NSUserDefaults respondsToSelector:NSSelectorFromString(@"guestAppInfo")]) {
                    guestInfo = [NSUserDefaults performSelector:NSSelectorFromString(@"guestAppInfo")];
                }
#pragma clang diagnostic pop
                NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
                if (!guestInfo) {
                    NSString *selected = [ud stringForKey:@"selected"];
                    if (selected.length > 0) {
                        NSString *plistPath = [docs stringByAppendingPathComponent:[NSString stringWithFormat:@"Applications/%@/LCAppInfo.plist", selected]];
                        guestInfo = [NSDictionary dictionaryWithContentsOfFile:plistPath];
                    }
                }
                if ([guestInfo[@"dontLoadTweakLoader"] boolValue]) {
                    NSLog(@"[LCMachOHelper] 🛡️ 客态启用 dontLoadTweakLoader=YES，跳过插件加载");
                    return;
                }

                NSFileManager *fm = [NSFileManager defaultManager];
                NSString *bundlePath = [[NSBundle mainBundle] bundlePath];

                // 4.0 统一优先加载与多任务同源的 GnoixTweakLoader.dylib（100% 单/多任务同源）
                NSString *gnoixTweakLoader = [bundlePath stringByAppendingPathComponent:@"Frameworks/GnoixTweakLoader.dylib"];
                if ([fm fileExistsAtPath:gnoixTweakLoader]) {
                    void *gtl = dlopen(gnoixTweakLoader.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
                    if (gtl) {
                        NSLog(@"[LCMachOHelper] ✅ 已通过统一 GnoixTweakLoader.dylib 加载单任务沙盒插件");
                        return;
                    }
                    NSLog(@"[LCMachOHelper] ⚠️ GnoixTweakLoader.dylib 加载失败 (%s)，回退内置加载", dlerror() ?: "unknown");
                }

                // 4.1 CydiaSubstrate 优先加载（Debug 直跑无独立 GnoixTweakLoader.dylib 时的等价回退）
                NSString *substrateHost = [bundlePath stringByAppendingPathComponent:@"Frameworks/CydiaSubstrate.framework/CydiaSubstrate"];
                NSString *substrateDocs = [docs stringByAppendingPathComponent:@"Tweaks/CydiaSubstrate.framework/CydiaSubstrate"];
                for (NSString *sub in @[substrateHost ?: @"", substrateDocs ?: @""]) {
                    if (sub.length > 0 && [fm fileExistsAtPath:sub]) {
                        void *sh = dlopen(sub.fileSystemRepresentation, RTLD_LAZY | RTLD_GLOBAL);
                        NSLog(@"[LCMachOHelper] %@ CydiaSubstrate 基础运行环境: %@", sh ? @"✅ 已加载" : @"⚠️ 加载失败", sub);
                        if (sh) break;
                    }
                }

                NSMutableArray<NSDictionary<NSString *, NSString *> *> *loadReports = [NSMutableArray array];
                void (^loadOneTweak)(NSString *, NSString *) = ^(NSString *path, NSString *sourceLabel) {
                    if (path.length == 0) return;
                    if (![fm fileExistsAtPath:path]) {
                        NSString *altShared = [docs stringByAppendingPathComponent:[@"SharedTweaks" stringByAppendingPathComponent:path.lastPathComponent]];
                        NSString *altTweaks = [docs stringByAppendingPathComponent:[@"Tweaks" stringByAppendingPathComponent:path.lastPathComponent]];
                        if ([fm fileExistsAtPath:altShared]) {
                            path = altShared;
                        } else if ([fm fileExistsAtPath:altTweaks]) {
                            path = altTweaks;
                        } else {
                            return;
                        }
                    }
                    BOOL isDir = NO;
                    [fm fileExistsAtPath:path isDirectory:&isDir];
                    NSString *targetPath = path;
                    NSString *name = path.lastPathComponent;
                    if ([name isEqualToString:@"TweakLoader.dylib"] || [name hasSuffix:@".disabled"]) return;
                    if ([name containsString:@"左滑返回"]) {
                        NSLog(@"[LCMachOHelper] ⏭️ 自动跳过已知引发 iOS 18/26/27 闪退的插件: %@", name);
                        [loadReports addObject:@{@"name": name, @"status": @"skipped", @"error": @"已自动跳过：与当前 iOS 系统不兼容"}];
                        return;
                    }

                    if (isDir) {
                        if ([name hasSuffix:@".framework"]) {
                            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Info.plist"]];
                            NSString *bin = info[@"CFBundleExecutable"] ?: name.stringByDeletingPathExtension;
                            targetPath = [path stringByAppendingPathComponent:bin];
                        } else {
                            NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:path error:nil];
                            for (NSString *file in files) {
                                if ([file hasSuffix:@".dylib"] && ![file isEqualToString:@"TweakLoader.dylib"] && ![file hasSuffix:@".disabled"]) {
                                    if ([file containsString:@"左滑返回"]) {
                                        NSLog(@"[LCMachOHelper] ⏭️ 自动跳过已知引发 iOS 18/26/27 闪退的插件: %@", file);
                                        [loadReports addObject:@{@"name": file, @"status": @"skipped", @"error": @"已自动跳过：与当前 iOS 系统不兼容"}];
                                        continue;
                                    }
                                    NSString *subDylib = [path stringByAppendingPathComponent:file];
                                    void *h = dlopen(subDylib.fileSystemRepresentation, RTLD_LAZY | RTLD_GLOBAL);
                                    const char *err = h ? NULL : dlerror();
                                    NSLog(@"[LCMachOHelper] %@ [%@] 沙盒插件 [%@]: %@", h ? @"✅ 成功加载" : @"❌ 加载失败", sourceLabel, file, h ? subDylib : @(err ?: "unknown"));
                                    [loadReports addObject:@{@"name": file, @"status": h ? @"ok" : @"failed", @"error": err ? @(err) : @""}];
                                }
                            }
                            return;
                        }
                    }

                    if ([targetPath.lastPathComponent hasSuffix:@".dylib"] || isDir) {
                        void *h = dlopen(targetPath.fileSystemRepresentation, RTLD_LAZY | RTLD_GLOBAL);
                        const char *err = h ? NULL : dlerror();
                        NSLog(@"[LCMachOHelper] %@ [%@] 沙盒插件 [%@]: %@", h ? @"✅ 成功加载" : @"❌ 加载失败", sourceLabel, name, h ? targetPath : @(err ?: "unknown"));
                        [loadReports addObject:@{@"name": name, @"status": h ? @"ok" : @"failed", @"error": err ? @(err) : @""}];
                    }
                };

                // 4.2 加载全局插件 (Documents/Tweaks)
                loadOneTweak([docs stringByAppendingPathComponent:@"Tweaks"], @"全局插件");
                loadOneTweak([docs stringByAppendingPathComponent:@"LiveContainer/Tweaks"], @"全局插件");

                // 4.3 加载应用专属插件 (LCTweakFolder，兼容相对 Tweaks 子目录名与绝对路径)
                NSString *appTweakFolder = guestInfo[@"LCTweakFolder"];
                if ([appTweakFolder isKindOfClass:[NSString class]] && appTweakFolder.length > 0) {
                    NSString *resolvedFolder = appTweakFolder.isAbsolutePath
                        ? appTweakFolder
                        : [docs stringByAppendingPathComponent:[@"Tweaks" stringByAppendingPathComponent:appTweakFolder]];
                    loadOneTweak(resolvedFolder, @"专属插件");
                }

                // 4.4 加载公共共享插件 (GnoixSharedTweaks)
                id sharedList = guestInfo[@"GnoixSharedTweaks"];
                if ([sharedList isKindOfClass:[NSArray class]]) {
                    for (NSString *shPath in (NSArray *)sharedList) {
                        if ([shPath isKindOfClass:[NSString class]]) {
                            loadOneTweak(shPath, @"公共插件");
                        }
                    }
                }

                // 4.5 写入报告
                NSString *dataUUID = guestInfo[@"LCDataUUID"];
                if (dataUUID.length > 0) {
                    NSString *reportPath = [docs stringByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@/.gnoix_tweak_load_report.plist", dataUUID]];
                    [loadReports writeToFile:reportPath atomically:YES];
                }
            });
        };

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            lc_loadAllTweaksDirectly();
        }];
        
        id<UIApplicationDelegate> currentDel = [UIApplication sharedApplication].delegate;
        if (currentDel) {
            lc_patchGuestAppDelegateForSceneCompatibility([currentDel class]);
        }
        
        // 对齐官方 LiveContainer 极简原则：
        // 仅保留 3 个悬空窗口展示兜底（windowScene 非空时零开销直接 return），
        // 彻底移除 init/layoutSubviews/didAddSubview 与 UIDevice.orientation 侵入式 Swizzle，
        // 将窗口创建、缩放与横竖屏旋转完全交还给 UIKit 原生管线。
        Class winCls = [UIWindow class];
        lc_swizzleMethod(winCls, @selector(init), @selector(lc_init));
        lc_swizzleMethod(winCls, @selector(makeKeyAndVisible), @selector(lc_makeKeyAndVisible));
        lc_swizzleMethod(winCls, @selector(setHidden:), @selector(lc_setHidden:));
        lc_swizzleMethod(winCls, @selector(setRootViewController:), @selector(lc_setRootViewController:));
        
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            lc_installNavigationBarKVCShield();
            id<UIApplicationDelegate> finishDel = [UIApplication sharedApplication].delegate;
            if (finishDel) {
                lc_patchGuestAppDelegateForSceneCompatibility([finishDel class]);
            }
        }];
        
        // 注意：UIKit 类实例化（如 QMUI UINavigationBar 探测）及 AsyncDisplayKit 分类兜底均延后至 Scene/App 生命周期触发，
        // 避免在 LiveContainerMain 执行 dlopen 加载客态二进制及注册其 ObjC 分类之前提前初始化 UIKit / CALayer。
        
        // 注意：UIWindow 与 UIApplicationDelegate 的生命周期及 setDelegate: 由 TweakLoader.dylib 原生接管，
        // 绝不在此处重复执行 Method Swizzling，以彻底杜绝与 TweakLoader 产生递归死循环爆栈 (EXC_BAD_ACCESS)
        
        // 针对客态应用在 didFinishLaunching 后的 Scene 激活做守护连接
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        if (@available(iOS 13.0, *)) {
            [nc addObserverForName:UISceneDidActivateNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
                lc_installDocumentPickerCompatibilityHooks();
                lc_installStatusBarSDK27BridgeIfNeeded();
                lc_applySingleTaskFollowSystemOrientationIfNeeded();
                UIScene *s = note.object;
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    [LCMachOHelper setActiveWindowScene:s];
                    [LCMachOHelper bindAllDanglingWindowsToScene:s];
                    if (s.delegate) {
                        injectGuestShortcutHandlers([s.delegate class]);
                    }
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        Class switcherCls = NSClassFromString(@"GnoixSingleTaskSwitcherOverlay");
                        if (switcherCls) {
                            SEL sel = NSSelectorFromString(@"setupIfNeeded");
                            if ([switcherCls respondsToSelector:sel]) {
                                void (*func)(id, SEL) = (void (*)(id, SEL))[switcherCls methodForSelector:sel];
                                func(switcherCls, sel);
                            }
                        }
                    });
                }
            }];
            
            [nc addObserverForName:UISceneWillConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
                lc_installDocumentPickerCompatibilityHooks();
                lc_patchQMUICompatibilityIfNeeded();
                UIScene *s = note.object;
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    [LCMachOHelper setActiveWindowScene:s];
                    if (s.delegate) {
                        injectGuestShortcutHandlers([s.delegate class]);
                    }
                }
            }];
        }
        
        [nc addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
            lc_installDocumentPickerCompatibilityHooks();
            lc_patchQMUICompatibilityIfNeeded();
            lc_applySingleTaskFollowSystemOrientationIfNeeded();
            [LCMachOHelper bindAllDanglingWindowsToScene:nil];
            id<UIApplicationDelegate> del = [UIApplication sharedApplication].delegate;
            if (del) {
                injectGuestShortcutHandlers([del class]);
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                Class switcherCls = NSClassFromString(@"GnoixSingleTaskSwitcherOverlay");
                if (switcherCls) {
                    SEL sel = NSSelectorFromString(@"setupIfNeeded");
                    if ([switcherCls respondsToSelector:sel]) {
                        void (*func)(id, SEL) = (void (*)(id, SEL))[switcherCls methodForSelector:sel];
                        func(switcherCls, sel);
                    }
                }
            });
        }];
        
        // 监听真机物理方向旋转：当单任务客态（非纯横屏应用）在设备转回竖屏时，主动解除先前请求的横屏锁定
        dispatch_async(dispatch_get_main_queue(), ^{
            [[UIDevice currentDevice] beginGeneratingDeviceOrientationNotifications];
        });
        [nc addObserverForName:UIDeviceOrientationDidChangeNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(__unused NSNotification *note) {
            if (![LCMachOHelper isContainerGuestRunning]) return;
            if (lc_isGuestLandscapeOnlyApp()) return;
            if (UIInterfaceOrientationIsLandscape(s_guestRequestedOrientation)) {
                UIDeviceOrientation orient = [UIDevice currentDevice].orientation;
                if (orient == UIDeviceOrientationPortrait) {
                    lc_restoreScenePortraitFreeRotationIfNeeded();
                }
            }
        }];
        
        LCGuestLog(@"✅ 官方规范客态应用防崩与兼容内核已就绪");
    });
}

+ (BOOL)changeMachOUUID:(NSString *)filePath error:(NSError **)error {
    if (!filePath || filePath.length == 0) return NO;
    int fd = open([filePath UTF8String], O_RDWR);
    if (fd < 0) {
        if (error) *error = [NSError errorWithDomain:@"LCMachOError" code:errno userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"无法打开文件: %s", strerror(errno)]}];
        return NO;
    }
    
    struct stat s;
    if (fstat(fd, &s) != 0 || s.st_size < sizeof(struct mach_header_64)) {
        close(fd);
        return NO;
    }
    
    void *map = mmap(NULL, s.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return NO;
    }
    
    uint32_t magic = *(uint32_t *)map;
    struct mach_header_64 *header = NULL;
    if (magic == MH_MAGIC_64) {
        header = (struct mach_header_64 *)map;
    } else if (magic == FAT_CIGAM || magic == FAT_MAGIC) {
        struct fat_header *fatHeader = (struct fat_header *)map;
        int nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fatHeader->nfat_arch) : fatHeader->nfat_arch;
        if (nfat > 0 && sizeof(struct fat_header) + nfat * sizeof(struct fat_arch) <= s.st_size) {
            struct fat_arch *arch = (struct fat_arch *)(map + sizeof(struct fat_header));
            for (int i = 0; i < nfat; i++) {
                int cputype = (magic == FAT_CIGAM) ? OSSwapInt32(arch->cputype) : arch->cputype;
                uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(arch->offset) : arch->offset;
                if ((cputype == CPU_TYPE_ARM64 || cputype == (CPU_TYPE_ARM64 | CPU_ARCH_ABI64)) && offset + sizeof(struct mach_header_64) <= s.st_size) {
                    header = (struct mach_header_64 *)(map + offset);
                    break;
                }
                arch = (struct fat_arch *)((void *)arch + sizeof(struct fat_arch));
            }
        }
    }
    
    BOOL changed = NO;
    if (header && (header->magic == MH_MAGIC_64 || header->magic == MH_CIGAM_64)) {
        uint8_t *cmdStart = (uint8_t *)(header + 1);
        uint8_t *curr = cmdStart;
        uint8_t *maxEnd = (uint8_t *)map + s.st_size;
        uint32_t ncmds = (header->magic == MH_CIGAM_64) ? OSSwapInt32(header->ncmds) : header->ncmds;
        uint32_t sizeofcmds = (header->magic == MH_CIGAM_64) ? OSSwapInt32(header->sizeofcmds) : header->sizeofcmds;
        
        for (uint32_t i = 0; i < ncmds; i++) {
            if (curr + sizeof(struct load_command) > maxEnd || curr + sizeof(struct load_command) > cmdStart + sizeofcmds) {
                break;
            }
            struct load_command *command = (struct load_command *)curr;
            uint32_t cmdsize = (header->magic == MH_CIGAM_64) ? OSSwapInt32(command->cmdsize) : command->cmdsize;
            uint32_t cmd = (header->magic == MH_CIGAM_64) ? OSSwapInt32(command->cmd) : command->cmd;
            
            if (cmdsize < sizeof(struct load_command) || curr + cmdsize > maxEnd) {
                break;
            }
            if (cmd == LC_UUID && cmdsize >= sizeof(struct uuid_command)) {
                struct uuid_command *uuidCmd = (struct uuid_command *)command;
                uuidCmd->uuid[0] += 1;
                changed = YES;
                NSLog(@"[LCMachOHelper] 🔀 成功更新 Mach-O UUID 首字节 (+1)，清除内核旧签名缓存污染");
                break;
            }
            curr += cmdsize;
        }
    }
    
    if (changed) {
        msync(map, s.st_size, MS_SYNC);
    }
    munmap(map, s.st_size);
    close(fd);
    return changed;
}

+ (void)refreshFileInode:(NSString *)filePath {
    if (!filePath || filePath.length == 0) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:filePath]) return;
    
    NSString *tmp = [filePath stringByAppendingString:@".tmp_inode_refresh"];
    [fm removeItemAtPath:tmp error:nil];
    if ([fm copyItemAtPath:filePath toPath:tmp error:nil]) {
        [fm removeItemAtPath:filePath error:nil];
        [fm moveItemAtPath:tmp toPath:filePath error:nil];
    }
}

+ (BOOL)checkCodeSignature:(NSString *)filePath {
    if (!filePath || filePath.length == 0) return NO;
    void *lcHandle = [self getLiveContainerSharedHandle];
    typedef bool (*CheckCodeSigFunc)(const char *path);
    CheckCodeSigFunc fnCheck = lcHandle ? (CheckCodeSigFunc)dlsym(lcHandle, "checkCodeSignature") : NULL;
    if (fnCheck) {
        return fnCheck(filePath.fileSystemRepresentation) ? YES : NO;
    }
    return NO;
}

#ifndef CS_OPS_STATUS
#define CS_OPS_STATUS 0
#endif
#ifndef CS_DEBUGGED
#define CS_DEBUGGED 0x10000000
#endif

extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

typedef struct __SecTask *GnoixSecTaskRef;
extern GnoixSecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(GnoixSecTaskRef task, CFStringRef entitlement, CFErrorRef *error);

+ (NSArray<NSString *> *)currentProcessAppGroups {
    GnoixSecTaskRef task = SecTaskCreateFromSelf(NULL);
    if (!task) return @[];
    CFTypeRef value = SecTaskCopyValueForEntitlement(task, CFSTR("com.apple.security.application-groups"), NULL);
    CFRelease(task);
    if (!value) return @[];
    id bridged = CFBridgingRelease(value);
    if (![bridged isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray<NSString *> *groups = [NSMutableArray array];
    for (id item in (NSArray *)bridged) {
        if ([item isKindOfClass:[NSString class]] && [(NSString *)item length] > 0) {
            [groups addObject:item];
        }
    }
    return [groups copy];
}

+ (BOOL)isCodeSignatureValidForCurrentTeamAtPath:(NSString *)executablePath {
    if (executablePath.length == 0) return NO;
    const char *path = executablePath.fileSystemRepresentation;
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        NSLog(@"[LCMachOHelper] ⚠️ 签名校验无法打开文件: %@", executablePath);
        return NO;
    }

    // 读取 Mach-O 头，定位真正的 sliceOffset（fat 包取第一个 arm64 切片）
    uint64_t sliceOffset = 0;
    uint32_t magic = 0;
    if (read(fd, &magic, sizeof(magic)) != sizeof(magic)) {
        close(fd);
        return NO;
    }
    if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        struct fat_header fat;
        lseek(fd, 0, SEEK_SET);
        if (read(fd, &fat, sizeof(fat)) == sizeof(fat)) {
            uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapBigToHostInt32(fat.nfat_arch) : fat.nfat_arch;
            for (uint32_t i = 0; i < nfat && i < 16; i++) {
                struct fat_arch arch;
                if (read(fd, &arch, sizeof(arch)) != sizeof(arch)) break;
                uint32_t cputype = (magic == FAT_CIGAM) ? OSSwapBigToHostInt32(arch.cputype) : arch.cputype;
                uint32_t offset = (magic == FAT_CIGAM) ? OSSwapBigToHostInt32(arch.offset) : arch.offset;
                if (cputype == CPU_TYPE_ARM64) {
                    sliceOffset = (uint64_t)offset;
                    break;
                }
            }
        }
    } else if (magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64) {
        struct fat_header fat;
        lseek(fd, 0, SEEK_SET);
        if (read(fd, &fat, sizeof(fat)) == sizeof(fat)) {
            uint32_t nfat = (magic == FAT_CIGAM_64) ? OSSwapBigToHostInt32(fat.nfat_arch) : fat.nfat_arch;
            for (uint32_t i = 0; i < nfat && i < 16; i++) {
                struct fat_arch_64 arch;
                if (read(fd, &arch, sizeof(arch)) != sizeof(arch)) break;
                uint32_t cputype = (magic == FAT_CIGAM_64) ? OSSwapBigToHostInt32(arch.cputype) : arch.cputype;
                uint64_t offset = (magic == FAT_CIGAM_64) ? OSSwapBigToHostInt64(arch.offset) : arch.offset;
                if (cputype == CPU_TYPE_ARM64) {
                    sliceOffset = offset;
                    break;
                }
            }
        }
    }

    fsignatures_t siginfo;
    memset(&siginfo, 0, sizeof(siginfo));
    siginfo.fs_file_start = (off_t)sliceOffset;
    siginfo.fs_blob_start = NULL;
    siginfo.fs_blob_size = 0;
    if (fcntl(fd, F_ADDFILESIGS_RETURN, &siginfo) == -1) {
        close(fd);
        NSLog(@"[LCMachOHelper] ⚠️ F_ADDFILESIGS_RETURN 失败，签名不可信: %@ (errno=%d)", executablePath, errno);
        return NO;
    }

    fchecklv_t checkInfo;
    memset(&checkInfo, 0, sizeof(checkInfo));
    char messageBuffer[512];
    messageBuffer[0] = '\0';
    checkInfo.lv_error_message_size = sizeof(messageBuffer);
    checkInfo.lv_error_message = messageBuffer;
    checkInfo.lv_file_start = (off_t)sliceOffset;
    int result = fcntl(fd, F_CHECK_LV, &checkInfo);
    close(fd);

    if (result != 0) {
        NSLog(@"[LCMachOHelper] ❌ 代码签名与当前宿主信任域不一致 (F_CHECK_LV): %s | %@", messageBuffer, executablePath);
        return NO;
    }
    return YES;
}

+ (BOOL)isJITEnabled {
    // 权威内核检测：对齐 Husk、UTM、Dolphin 及 LiveContainer 原生逻辑
    // 严密检查当前进程内核状态是否具备 CS_DEBUGGED (0x10000000)，即外部调试器 (LLDB/SideStore) 是否已真正挂载
    int flags = 0;
    if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) == 0) {
        return (flags & CS_DEBUGGED) != 0;
    }
    return NO;
}

+ (void)collectUnsupportedJailbreakDepsInMachO:(NSString *)machOPath
                                    bundlePath:(NSString *)bundlePath
                                          into:(NSMutableOrderedSet<NSString *> *)results {
    int fd = open(machOPath.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return;
    
    struct stat s;
    if (fstat(fd, &s) != 0 || s.st_size < (off_t)sizeof(struct mach_header_64)) {
        close(fd);
        return;
    }
    
    void *map = mmap(NULL, (size_t)s.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return;
    }
    
    const struct mach_header_64 *header = NULL;
    uint32_t magic = *(const uint32_t *)map;
    if (magic == MH_MAGIC_64 || magic == MH_CIGAM_64) {
        header = (const struct mach_header_64 *)map;
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        if ((size_t)s.st_size >= sizeof(struct fat_header)) {
            const struct fat_header *fh = (const struct fat_header *)map;
            uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fh->nfat_arch) : fh->nfat_arch;
            const struct fat_arch *arch = (const struct fat_arch *)((const uint8_t *)map + sizeof(struct fat_header));
            if (nfat > 32) nfat = 32;
            const struct mach_header_64 *fallbackHeader = NULL;
            for (uint32_t i = 0; i < nfat; i++) {
                if ((const uint8_t *)(arch + 1) > (const uint8_t *)map + s.st_size) break;
                cpu_type_t cputype = (magic == FAT_CIGAM) ? (cpu_type_t)OSSwapInt32(arch->cputype) : arch->cputype;
                uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(arch->offset) : arch->offset;
                if ((uint64_t)offset + sizeof(struct mach_header_64) <= (uint64_t)s.st_size) {
                    const struct mach_header_64 *cand = (const struct mach_header_64 *)((const uint8_t *)map + offset);
                    if (cand->magic == MH_MAGIC_64 || cand->magic == MH_CIGAM_64) {
                        if (cputype == CPU_TYPE_ARM64 || cputype == (CPU_TYPE_ARM64 | CPU_ARCH_ABI64)) {
                            header = cand;
                            break;
                        }
                        if (!fallbackHeader) {
                            fallbackHeader = cand;
                        }
                    }
                }
                arch++;
            }
            if (!header) header = fallbackHeader;
        }
    }
    
    if (header && (header->magic == MH_MAGIC_64 || header->magic == MH_CIGAM_64)) {
        BOOL swap = (header->magic == MH_CIGAM_64);
        const uint8_t *cmdStart = (const uint8_t *)(header + 1);
        const uint8_t *curr = cmdStart;
        const uint8_t *maxEnd = (const uint8_t *)map + s.st_size;
        uint32_t ncmds = swap ? OSSwapInt32(header->ncmds) : header->ncmds;
        uint32_t sizeofcmds = swap ? OSSwapInt32(header->sizeofcmds) : header->sizeofcmds;
        
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *binaryDir = [machOPath stringByDeletingLastPathComponent];
        
        for (uint32_t i = 0; i < ncmds; i++) {
            if (curr + sizeof(struct load_command) > maxEnd || curr + sizeof(struct load_command) > cmdStart + sizeofcmds) {
                break;
            }
            const struct load_command *command = (const struct load_command *)curr;
            uint32_t cmd = swap ? OSSwapInt32(command->cmd) : command->cmd;
            uint32_t cmdsize = swap ? OSSwapInt32(command->cmdsize) : command->cmdsize;
            if (cmdsize < sizeof(struct load_command) || curr + cmdsize > maxEnd) {
                break;
            }
            
            // 仅拦截强依赖 (LC_LOAD_DYLIB / LC_REEXPORT_DYLIB)，放行弱依赖 LC_LOAD_WEAK_DYLIB
            if ((cmd == LC_LOAD_DYLIB || cmd == LC_REEXPORT_DYLIB) && cmdsize >= sizeof(struct dylib_command)) {
                const struct dylib_command *dylibCmd = (const struct dylib_command *)command;
                uint32_t strOffset = swap ? OSSwapInt32(dylibCmd->dylib.name.offset) : dylibCmd->dylib.name.offset;
                if (strOffset < cmdsize) {
                    const char *rawStr = (const char *)(curr + strOffset);
                    size_t maxLen = cmdsize - strOffset;
                    size_t len = strnlen(rawStr, maxLen);
                    NSString *dep = [[NSString alloc] initWithBytes:rawStr length:len encoding:NSUTF8StringEncoding];
                    if (dep.length > 0) {
                        BOOL isJBOnly = NO;
                        if ([dep containsString:@".jbroot"] || [dep containsString:@"libroothide.dylib"]) {
                            isJBOnly = YES;
                        } else if ([dep hasPrefix:@"/var/jb/"] ||
                                   [dep hasPrefix:@"/private/var/jb/"] ||
                                   [dep hasPrefix:@"/Library/MobileSubstrate/"] ||
                                   [dep hasPrefix:@"/usr/lib/libellekit"] ||
                                   [dep hasPrefix:@"/usr/lib/libsubstitute"] ||
                                   [dep hasPrefix:@"/usr/lib/TweakInject"]) {
                            isJBOnly = YES;
                        }
                        
                        if (isJBOnly) {
                            BOOL existsLocally = NO;
                            if ([dep hasPrefix:@"@loader_path/"]) {
                                NSString *rel = [dep substringFromIndex:[@"@loader_path/" length]];
                                existsLocally = [fm fileExistsAtPath:[binaryDir stringByAppendingPathComponent:rel]];
                            } else if ([dep hasPrefix:@"@executable_path/"]) {
                                NSString *rel = [dep substringFromIndex:[@"@executable_path/" length]];
                                existsLocally = [fm fileExistsAtPath:[bundlePath stringByAppendingPathComponent:rel]];
                            }
                            if (!existsLocally) {
                                // 缩小误杀（existsLocally 豁免扩展）：按文件名在包内常见位置找同名库
                                // (roothide / 注入包常把库自带在包内别的位置)，绝对越狱路径再额外
                                // 把 /var/jb 前缀映射回包内 .jbroot 目录核对，命中任一即不算缺失
                                NSString *depFileName = dep.lastPathComponent;
                                if (depFileName.length > 0) {
                                    NSArray<NSString *> *candidates = @[
                                        [bundlePath stringByAppendingPathComponent:[@"Frameworks" stringByAppendingPathComponent:depFileName]],
                                        [bundlePath stringByAppendingPathComponent:depFileName],
                                        [binaryDir stringByAppendingPathComponent:depFileName],
                                    ];
                                    for (NSString *candidate in candidates) {
                                        if ([fm fileExistsAtPath:candidate]) { existsLocally = YES; break; }
                                    }
                                    if (!existsLocally) {
                                        NSString *frameworksDir = [bundlePath stringByAppendingPathComponent:@"Frameworks"];
                                        for (NSString *item in [fm contentsOfDirectoryAtPath:frameworksDir error:nil] ?: @[]) {
                                            if ([item.lastPathComponent isEqualToString:depFileName]) { existsLocally = YES; break; }
                                        }
                                    }
                                    if (!existsLocally && [dep hasPrefix:@"/"]) {
                                        NSString *jbRel = dep;
                                        for (NSString *jbPrefix in @[@"/private/var/jb", @"/var/jb"]) {
                                            if ([jbRel hasPrefix:jbPrefix]) {
                                                jbRel = [jbRel substringFromIndex:jbPrefix.length];
                                                break;
                                            }
                                        }
                                        if ([fm fileExistsAtPath:[bundlePath stringByAppendingPathComponent:[@".jbroot" stringByAppendingString:jbRel]]]) {
                                            existsLocally = YES;
                                        }
                                    }
                                }
                            }
                            if (!existsLocally) {
                                [results addObject:dep];
                            }
                        }
                    }
                }
            }
            curr += cmdsize;
        }
    }
    
    munmap(map, (size_t)s.st_size);
    close(fd);
}

+ (NSArray<NSString *> *)unsupportedJailbreakDependenciesInBundle:(NSString *)bundlePath {
    if (!bundlePath || bundlePath.length == 0) return @[];
    static NSCache<NSString *, NSArray<NSString *> *> *sJailbreakDepCache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sJailbreakDepCache = [[NSCache alloc] init];
        sJailbreakDepCache.countLimit = 128;
    });
    NSArray<NSString *> *cached = [sJailbreakDepCache objectForKey:bundlePath];
    if (cached) {
        return cached;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:bundlePath isDirectory:&isDir] || !isDir) return @[];
    
    NSMutableOrderedSet<NSString *> *results = [NSMutableOrderedSet orderedSet];
    
    NSString *infoPlistPath = [bundlePath stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPlistPath];
    NSString *execName = info[@"CFBundleExecutable"];
    if ([execName isKindOfClass:[NSString class]] && execName.length > 0) {
        NSString *execPath = [bundlePath stringByAppendingPathComponent:execName];
        if ([fm fileExistsAtPath:execPath]) {
            [self collectUnsupportedJailbreakDepsInMachO:execPath bundlePath:bundlePath into:results];
        }
    }
    
    NSDirectoryEnumerator<NSString *> *enumerator = [fm enumeratorAtPath:bundlePath];
    for (NSString *relPath in enumerator) {
        if ([relPath hasPrefix:@"_CodeSignature"] || [relPath containsString:@"/_CodeSignature"]) {
            continue;
        }
        NSString *ext = relPath.pathExtension.lowercaseString;
        BOOL isDylib = [ext isEqualToString:@"dylib"];
        BOOL isFrameworkExec = ([relPath containsString:@".framework/"] && ext.length == 0);
        if (!isDylib && !isFrameworkExec) continue;
        
        NSString *fullPath = [bundlePath stringByAppendingPathComponent:relPath];
        BOOL subIsDir = NO;
        if ([fm fileExistsAtPath:fullPath isDirectory:&subIsDir] && !subIsDir && [self isMachOFile:fullPath]) {
            [self collectUnsupportedJailbreakDepsInMachO:fullPath bundlePath:bundlePath into:results];
        }
    }
    
    NSArray<NSString *> *finalResult = results.array ?: @[];
    [sJailbreakDepCache setObject:finalResult forKey:bundlePath];
    return finalResult;
}

/// 读取单个 64 位 Mach-O 切片的 LC_ENCRYPTION_INFO / LC_ENCRYPTION_INFO_64，判断 cryptid 是否非 0 (FairPlay 加密)
static BOOL LCMachOSliceHasEncryption(const struct mach_header_64 *header, const uint8_t *mapEnd) {
    BOOL swap = (header->magic == MH_CIGAM_64);
    const uint8_t *curr = (const uint8_t *)(header + 1);
    uint32_t ncmds = swap ? OSSwapInt32(header->ncmds) : header->ncmds;
    for (uint32_t i = 0; i < ncmds; i++) {
        if (curr + sizeof(struct load_command) > mapEnd) break;
        const struct load_command *command = (const struct load_command *)curr;
        uint32_t cmd = swap ? OSSwapInt32(command->cmd) : command->cmd;
        uint32_t cmdsize = swap ? OSSwapInt32(command->cmdsize) : command->cmdsize;
        if (cmdsize < sizeof(struct load_command) || curr + cmdsize > mapEnd) break;
        if ((cmd == LC_ENCRYPTION_INFO || cmd == LC_ENCRYPTION_INFO_64) &&
            cmdsize >= sizeof(struct encryption_info_command)) {
            const struct encryption_info_command *encInfo = (const struct encryption_info_command *)command;
            uint32_t cryptid = swap ? OSSwapInt32(encInfo->cryptid) : encInfo->cryptid;
            if (cryptid != 0) return YES;
        }
        curr += cmdsize;
    }
    return NO;
}

+ (LCContainerPreflightStatus)containerPreflightStatusForExecutable:(NSString *)executablePath {
    if (!executablePath || executablePath.length == 0) return LCContainerPreflightStatusOK;
    int fd = open(executablePath.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return LCContainerPreflightStatusOK;
    struct stat s;
    if (fstat(fd, &s) != 0 || s.st_size < (off_t)sizeof(struct mach_header)) {
        close(fd);
        return LCContainerPreflightStatusOK;
    }
    void *map = mmap(NULL, (size_t)s.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return LCContainerPreflightStatusOK;
    }
    const uint8_t *mapEnd = (const uint8_t *)map + s.st_size;
    BOOL recognized = NO;
    BOOL hasARM64Slice = NO;
    BOOL hasUnencryptedARM64Slice = NO;
    uint32_t magic = *(const uint32_t *)map;
    if (magic == MH_MAGIC_64 || magic == MH_CIGAM_64) {
        recognized = YES;
        const struct mach_header_64 *header = (const struct mach_header_64 *)map;
        cpu_type_t cputype = (magic == MH_CIGAM_64) ? (cpu_type_t)OSSwapInt32(header->cputype) : header->cputype;
        if (cputype == CPU_TYPE_ARM64 || cputype == (CPU_TYPE_ARM64 | CPU_ARCH_ABI64)) {
            hasARM64Slice = YES;
            if (!LCMachOSliceHasEncryption(header, mapEnd)) {
                hasUnencryptedARM64Slice = YES;
            }
        }
    } else if (magic == MH_MAGIC || magic == MH_CIGAM) {
        recognized = YES;
        const struct mach_header *header = (const struct mach_header *)map;
        cpu_type_t cputype = (magic == MH_CIGAM) ? (cpu_type_t)OSSwapInt32(header->cputype) : header->cputype;
        if (cputype == CPU_TYPE_ARM64 || cputype == (CPU_TYPE_ARM64 | CPU_ARCH_ABI64)) {
            // 32 位头声明 arm64 属异常组合：只记架构存在，不做加密判定
            hasARM64Slice = YES;
            hasUnencryptedARM64Slice = YES;
        }
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        recognized = YES;
        if ((size_t)s.st_size >= sizeof(struct fat_header)) {
            const struct fat_header *fh = (const struct fat_header *)map;
            uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fh->nfat_arch) : fh->nfat_arch;
            if (nfat > 32) nfat = 32;
            const struct fat_arch *arch = (const struct fat_arch *)((const uint8_t *)map + sizeof(struct fat_header));
            for (uint32_t i = 0; i < nfat; i++) {
                if ((const uint8_t *)(arch + 1) > mapEnd) break;
                cpu_type_t cputype = (magic == FAT_CIGAM) ? (cpu_type_t)OSSwapInt32(arch->cputype) : arch->cputype;
                uint32_t offset = (magic == FAT_CIGAM) ? OSSwapInt32(arch->offset) : arch->offset;
                if ((cputype == CPU_TYPE_ARM64 || cputype == (CPU_TYPE_ARM64 | CPU_ARCH_ABI64)) &&
                    (uint64_t)offset + sizeof(struct mach_header_64) <= (uint64_t)s.st_size) {
                    const struct mach_header_64 *cand = (const struct mach_header_64 *)((const uint8_t *)map + offset);
                    if (cand->magic == MH_MAGIC_64 || cand->magic == MH_CIGAM_64) {
                        hasARM64Slice = YES;
                        if (!LCMachOSliceHasEncryption(cand, mapEnd)) {
                            hasUnencryptedARM64Slice = YES;
                        }
                    }
                }
                arch++;
            }
        }
    }
    munmap(map, (size_t)s.st_size);
    close(fd);
    // 非 Mach-O / 无法识别的文件不在此拦截，交由后续动态库化与签名环节按原有逻辑报错
    if (!recognized) return LCContainerPreflightStatusOK;
    if (!hasARM64Slice) return LCContainerPreflightStatusNoARM64Slice;
    // Fat 包若存在至少一个已脱壳的 arm64 切片则放行，所有 arm64 切片均加密才判为加密
    if (!hasUnencryptedARM64Slice) return LCContainerPreflightStatusEncrypted;
    return LCContainerPreflightStatusOK;
}

#pragma mark - 深度应用图标提取引擎 (LiveContainer / IconServices / Assets.car / Info.plist)

static NSCache<NSString *, UIImage *> *_lcAppIconCache = nil;

+ (void)invalidateAppIconCacheForBundleURL:(nullable NSURL *)bundleURL {
    if (!bundleURL) {
        [_lcAppIconCache removeAllObjects];
        return;
    }
    NSString *prefix = bundleURL.path;
    if (prefix) {
        [_lcAppIconCache removeObjectForKey:[NSString stringWithFormat:@"%@#0#1", prefix]];
        [_lcAppIconCache removeObjectForKey:[NSString stringWithFormat:@"%@#0#0", prefix]];
        [_lcAppIconCache removeObjectForKey:[NSString stringWithFormat:@"%@#1#1", prefix]];
        [_lcAppIconCache removeObjectForKey:[NSString stringWithFormat:@"%@#1#0", prefix]];
    }
}

+ (nullable UIImage *)extractAppIconForBundleURL:(NSURL *)bundleURL {
    return [self extractAppIconForBundleURL:bundleURL preferredStyle:0 hasBorder:YES];
}

+ (nullable UIImage *)extractAppIconForBundleURL:(NSURL *)bundleURL preferredStyle:(NSInteger)style hasBorder:(BOOL)hasBorder {
    if (!bundleURL || !bundleURL.path || bundleURL.path.length == 0) {
        return nil;
    }
    
    static dispatch_once_t cacheOnce;
    dispatch_once(&cacheOnce, ^{
        _lcAppIconCache = [[NSCache alloc] init];
        _lcAppIconCache.countLimit = 256;
    });
    
    NSString *cacheKey = [NSString stringWithFormat:@"%@#%ld#%d", bundleURL.path, (long)style, hasBorder ? 1 : 0];
    UIImage *cached = [_lcAppIconCache objectForKey:cacheKey];
    if (cached) {
        return cached;
    }
    
    // 优先尝试内置 LCContainerModule 提供的 +[UIImage(LiveContainer) generateIconForBundleURL:style:hasBorder:]
    SEL lcSel = NSSelectorFromString(@"generateIconForBundleURL:style:hasBorder:");
    if ([UIImage respondsToSelector:lcSel]) {
        @try {
            typedef UIImage * (*LCGenIconFunc)(id, SEL, NSURL *, NSInteger, BOOL);
            Method method = class_getClassMethod([UIImage class], lcSel);
            if (method) {
                LCGenIconFunc func = (LCGenIconFunc)method_getImplementation(method);
                UIImage *icon = func([UIImage class], lcSel, bundleURL, style, hasBorder);
                if (icon && [icon isKindOfClass:[UIImage class]] && icon.size.width > 0) {
                    [_lcAppIconCache setObject:icon forKey:cacheKey];
                    return icon;
                }
            }
        } @catch (NSException *e) {
            NSLog(@"[AppIcon] LiveContainer 图标提取异常: %@", e);
        }
    }
    
    // 阶段 2: 尝试直接通过私有系统框架 IconServices.framework 动态生成
    static dispatch_once_t iconServicesToken;
    static BOOL iconServicesAvailable = NO;
    dispatch_once(&iconServicesToken, ^{
        void *handle = dlopen("/System/Library/PrivateFrameworks/IconServices.framework/IconServices", RTLD_NOW);
        if (handle) {
            iconServicesAvailable = YES;
        }
    });
    
    if (iconServicesAvailable) {
        Class ISBundleIconCls = NSClassFromString(@"ISBundleIcon");
        Class ISImageDescriptorCls = NSClassFromString(@"ISImageDescriptor");
        Class ISGenRequestCls = NSClassFromString(@"ISGenerationRequest");
        
        if (ISBundleIconCls && ISImageDescriptorCls && ISGenRequestCls) {
            @try {
                id bundleIcon = [[ISBundleIconCls alloc] performSelector:NSSelectorFromString(@"initWithBundleURL:") withObject:bundleURL];
                id descriptor = [ISImageDescriptorCls performSelector:NSSelectorFromString(@"imageDescriptorNamed:") withObject:@"com.apple.IconServices.ImageDescriptor.HomeScreen"];
                if (bundleIcon && descriptor) {
                    CGFloat scale = [UIScreen mainScreen].scale;
                    if ([descriptor respondsToSelector:NSSelectorFromString(@"setScale:")]) {
                        ((void (*)(id, SEL, CGFloat))objc_msgSend)(descriptor, NSSelectorFromString(@"setScale:"), scale);
                    }
                    if ([descriptor respondsToSelector:NSSelectorFromString(@"setAppearance:")]) {
                        ((void (*)(id, SEL, NSInteger))objc_msgSend)(descriptor, NSSelectorFromString(@"setAppearance:"), style);
                    }
                    if ([descriptor respondsToSelector:NSSelectorFromString(@"setDrawBorder:")]) {
                        ((void (*)(id, SEL, BOOL))objc_msgSend)(descriptor, NSSelectorFromString(@"setDrawBorder:"), hasBorder);
                    }
                    if ([descriptor respondsToSelector:NSSelectorFromString(@"setShouldApplyMask:")]) {
                        ((void (*)(id, SEL, BOOL))objc_msgSend)(descriptor, NSSelectorFromString(@"setShouldApplyMask:"), hasBorder);
                    }
                    
                    id genRequest = [[ISGenRequestCls alloc] init];
                    if ([genRequest respondsToSelector:NSSelectorFromString(@"setIcon:")]) {
                        [genRequest performSelector:NSSelectorFromString(@"setIcon:") withObject:bundleIcon];
                    }
                    if ([genRequest respondsToSelector:NSSelectorFromString(@"setImageDescriptor:")]) {
                        [genRequest performSelector:NSSelectorFromString(@"setImageDescriptor:") withObject:descriptor];
                    }
                    if ([genRequest respondsToSelector:NSSelectorFromString(@"setIgnoreCache:")]) {
                        ((void (*)(id, SEL, BOOL))objc_msgSend)(genRequest, NSSelectorFromString(@"setIgnoreCache:"), YES);
                    }
                    
                    if ([genRequest respondsToSelector:NSSelectorFromString(@"generateImageReturningRecordIdentifiers:")]) {
                        id isImage = ((id (*)(id, SEL, id))objc_msgSend)(genRequest, NSSelectorFromString(@"generateImageReturningRecordIdentifiers:"), nil);
                        if (isImage && [isImage respondsToSelector:NSSelectorFromString(@"CGImage")]) {
                            CGImageRef cgImage = ((CGImageRef (*)(id, SEL))objc_msgSend)(isImage, NSSelectorFromString(@"CGImage"));
                            if (cgImage) {
                                UIImage *icon = [UIImage imageWithCGImage:cgImage scale:scale orientation:UIImageOrientationUp];
                                if (icon && icon.size.width > 0) {
                                    [_lcAppIconCache setObject:icon forKey:cacheKey];
                                    return icon;
                                }
                            }
                        }
                    }
                }
            } @catch (NSException *e) {
                // 忽略异常，降级至后续策略
            }
        }
    }
    
    // 阶段 3: 读取 Info.plist 并收集所有声明的图标候选名称
    NSURL *infoPlistURL = [bundleURL URLByAppendingPathComponent:@"Info.plist"];
    NSDictionary *plist = [NSDictionary dictionaryWithContentsOfURL:infoPlistURL];
    NSMutableArray<NSString *> *declaredNames = [NSMutableArray array];
    
    if (plist) {
        // 3.1 CFBundleIcons 与 CFBundleIcons~ipad
        for (NSString *iconsKey in @[@"CFBundleIcons", @"CFBundleIcons~ipad"]) {
            id iconsDict = plist[iconsKey];
            if ([iconsDict isKindOfClass:[NSDictionary class]]) {
                id primary = iconsDict[@"CFBundlePrimaryIcon"];
                if ([primary isKindOfClass:[NSDictionary class]]) {
                    id files = primary[@"CFBundleIconFiles"];
                    if ([files isKindOfClass:[NSArray class]]) {
                        for (id f in files) {
                            if ([f isKindOfClass:[NSString class]] && [f length] > 0) {
                                [declaredNames addObject:f];
                            }
                        }
                    }
                    id iconName = primary[@"CFBundleIconName"];
                    if ([iconName isKindOfClass:[NSString class]] && [iconName length] > 0) {
                        [declaredNames addObject:iconName];
                    }
                }
            }
        }
        
        // 3.2 根节点 CFBundleIconFiles 数组
        id rootFiles = plist[@"CFBundleIconFiles"];
        if ([rootFiles isKindOfClass:[NSArray class]]) {
            for (id f in rootFiles) {
                if ([f isKindOfClass:[NSString class]] && [f length] > 0) {
                    [declaredNames addObject:f];
                }
            }
        }
        
        // 3.3 根节点 CFBundleIconFile 字符串
        id rootFile = plist[@"CFBundleIconFile"];
        if ([rootFile isKindOfClass:[NSString class]] && [rootFile length] > 0) {
            [declaredNames addObject:rootFile];
        }
    }
    
    // 3.4 常用默认图标命名标准候选
    NSArray<NSString *> *commonNames = @[@"AppIcon", @"AppIcon60x60", @"AppIcon76x76", @"AppIcon83.5x83.5", @"AppIcon40x40", @"icon", @"Icon"];
    for (NSString *cn in commonNames) {
        if (![declaredNames containsObject:cn]) {
            [declaredNames addObject:cn];
        }
    }
    
    // 阶段 4: 从客态应用 Bundle 动态加载 (直读 Assets.car 资源，适用于 Flutter / Lanerc 等现代构建产物)
    NSBundle *guestBundle = [NSBundle bundleWithURL:bundleURL];
    if (guestBundle) {
        for (NSString *name in [declaredNames reverseObjectEnumerator]) {
            UIImage *img = [UIImage imageNamed:name inBundle:guestBundle compatibleWithTraitCollection:nil];
            if (img && img.size.width > 0) {
                [_lcAppIconCache setObject:img forKey:cacheKey];
                return img;
            }
        }
    }
    
    // 阶段 5: 检索客态应用物理目录散落 PNG (兼容 Apple CgBI 专有压缩)
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *suffixes = @[@"@3x.png", @"@2x.png", @"@2x~ipad.png", @"~ipad.png", @".png", @""];
    for (NSString *base in [declaredNames reverseObjectEnumerator]) {
        for (NSString *sfx in suffixes) {
            NSString *fullName = [base hasSuffix:@".png"] ? base : [base stringByAppendingString:sfx];
            NSURL *fileURL = [bundleURL URLByAppendingPathComponent:fullName];
            if ([fm fileExistsAtPath:fileURL.path]) {
                UIImage *img = [UIImage imageWithContentsOfFile:fileURL.path];
                if (img && img.size.width > 0) {
                    [_lcAppIconCache setObject:img forKey:cacheKey];
                    return img;
                }
            }
        }
    }
    
    // 阶段 6: 磁盘文件模糊枚举兜底 (应对极端非标命名)
    NSArray<NSString *> *subpaths = [fm contentsOfDirectoryAtPath:bundleURL.path error:nil];
    if (subpaths) {
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        for (NSString *sub in subpaths) {
            NSString *lower = [sub lowercaseString];
            if ([lower containsString:@"icon"] && [lower hasSuffix:@".png"]) {
                [candidates addObject:sub];
            } else if ([lower isEqualToString:@"itunesartwork"] || [lower isEqualToString:@"itunesartwork@2x"]) {
                [candidates addObject:sub];
            }
        }
        
        [candidates sortUsingComparator:^NSComparisonResult(NSString *f1, NSString *f2) {
            NSString *p1 = [bundleURL.path stringByAppendingPathComponent:f1];
            NSString *p2 = [bundleURL.path stringByAppendingPathComponent:f2];
            NSDictionary *a1 = [fm attributesOfItemAtPath:p1 error:nil];
            NSDictionary *a2 = [fm attributesOfItemAtPath:p2 error:nil];
            NSNumber *s1 = a1[NSFileSize] ?: @0;
            NSNumber *s2 = a2[NSFileSize] ?: @0;
            return [s2 compare:s1];
        }];
        
        for (NSString *cand in candidates) {
            NSString *candPath = [bundleURL.path stringByAppendingPathComponent:cand];
            UIImage *img = [UIImage imageWithContentsOfFile:candPath];
            if (img && img.size.width > 0) {
                [_lcAppIconCache setObject:img forKey:cacheKey];
                return img;
            }
        }
    }
    
    return nil;
}

@end
