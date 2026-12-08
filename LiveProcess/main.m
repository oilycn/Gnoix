//
//  main.m
//  LiveProcess
//
//  100% 官方原版 LiveContainer/LiveProcess/main.m 内核：
//  单开、多任务、插件/模块（TweakLoader.dylib）全部由官方 LiveContainerShared + 官方 TweakLoader 统一接管。
//

#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <fcntl.h>
#import <unistd.h>

extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#ifndef CS_OPS_STATUS
#define CS_OPS_STATUS 0
#endif
#ifndef CS_DEBUGGED
#define CS_DEBUGGED 0x10000000
#endif

static BOOL GnoixGuestIsJITEnabled(void) {
    uint32_t flags = 0;
    if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) == 0) {
        return (flags & CS_DEBUGGED) != 0;
    }
    return NO;
}

/// 客态启动黑匣子：同时写 NSLog 与宿主的 container_boot.log，
/// 便于在“场景已就绪但白屏”时定位客态到底走到哪一步。
static void GnoixGuestBootLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSLog(@"[GnoixGuest] %@", message);

    const char *home = getenv("LC_HOME_PATH");
    if (!home) { return; }
    NSString *path = [[NSString stringWithUTF8String:home] stringByAppendingPathComponent:@"Documents/container_boot.log"];
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
    NSString *line = [NSString stringWithFormat:@"[%@] [Guest] %@\n", [fmt stringFromDate:[NSDate date]], message];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) { return; }

    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        write(fd, data.bytes, data.length);
        close(fd);
    }
}

extern int LiveContainerMain(int argc, char *argv[]);
extern void GnoixGuestStartSidecar(void);   // loopback HTTP sidecar: tree / taps / screenshot / OCR
extern void performHookDyldApi(const char *functionName, uint32_t adrpCount, void **origFunction, void *hookFunction);

static void hook_do_nothing(void) {}

static id lp_nilContainerLock(id self, SEL _cmd, NSString *folderName) {
    (void)self; (void)_cmd; (void)folderName;
    return nil;
}

// MARK: - 多任务客态插件加载（全局 / 应用专属 / 公共插件库）

/// 多任务模式下宿主为了绕过老应用黑屏，会把 LCAppInfo 的 dontInjectTweakLoader 强制写成 YES，
/// 官方 TweakLoader 的构造器看到该标记会直接 return，导致全局插件、专属插件、公共插件库全部不加载。
/// 单开模式走的是宿主内联加载逻辑，所以只有多任务失效。这里在客态进程内补一遍等价加载：
/// dlopen 对已加载镜像幂等，即使官方加载器也执行了也不会重复运行构造器。

static void GnoixGuestLoadTweakPath(NSString *path, NSMutableArray<NSDictionary *> *report);

static void GnoixGuestLoadTweakFolder(NSString *folder, BOOL recursive, NSMutableArray<NSDictionary *> *report) {
    if (![folder isKindOfClass:[NSString class]] || folder.length == 0) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:folder isDirectory:&isDir] || !isDir) return;

    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:folder error:nil];
    for (NSString *child in [items sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
        if ([child hasPrefix:@"."]) continue;
        NSString *full = [folder stringByAppendingPathComponent:child];
        BOOL childIsDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&childIsDir]) continue;
        if (childIsDir && ![child hasSuffix:@".framework"]) {
            // 仅在加载应用专属目录/公共插件目录时递归；加载全局 Tweaks 根目录时严禁递归，
            // 否则会把 Documents/Tweaks/<其他应用>/ 下的专属插件全部串载到当前应用！
            if (recursive) {
                GnoixGuestLoadTweakFolder(full, YES, report);
            }
        } else {
            GnoixGuestLoadTweakPath(full, report);
        }
    }
}

static void GnoixGuestLoadTweakPath(NSString *path, NSMutableArray<NSDictionary *> *report) {
    if (![path isKindOfClass:[NSString class]] || path.length == 0) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:path isDirectory:&isDir]) return;

    NSString *target = path;
    if (isDir) {
        if (![path.lastPathComponent hasSuffix:@".framework"]) return;
        if ([path.lastPathComponent isEqualToString:@"CydiaSubstrate.framework"]) return;
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Info.plist"]];
        NSString *binary = info[@"CFBundleExecutable"] ?: path.lastPathComponent.stringByDeletingPathExtension;
        target = [path stringByAppendingPathComponent:binary];
    }

    NSString *name = target.lastPathComponent;
    if ([name hasSuffix:@".disabled"]) return;
    if (!isDir && ![name hasSuffix:@".dylib"]) return;
    if ([name isEqualToString:@"TweakLoader.dylib"] || [name isEqualToString:@"GnoixTweakLoader.dylib"]) return;
    // 与单开模式保持一致：跳过已知在 iOS 18+ 会闪退的插件
    if ([name containsString:@"左滑返回"]) {
        [report addObject:@{@"name": name, @"status": @"skipped", @"error": @"已自动跳过：与当前 iOS 系统不兼容"}];
        return;
    }

    void *handle = dlopen(target.fileSystemRepresentation, RTLD_LAZY | RTLD_GLOBAL);
    const char *errC = handle ? NULL : dlerror();
    NSString *error = errC ? @(errC) : @"";
    [report addObject:@{@"name": name, @"status": handle ? @"ok" : @"failed", @"error": error}];
    GnoixGuestBootLog(@"%@ [多任务插件] %@%@", handle ? @"✅" : @"❌", name,
                      handle ? @"" : [NSString stringWithFormat:@" (%@)", error]);
}

static void GnoixGuestLoadAllTweaks(NSDictionary *appInfo) {
    static BOOL sLoaded = NO;
    if (sLoaded) return;
    sLoaded = YES;

    // 安全模式（dontLoadTweakLoader）下不加载任何第三方插件，与单开模式保持一致
    if ([appInfo[@"dontLoadTweakLoader"] boolValue]) {
        GnoixGuestBootLog(@"ℹ️ 安全模式已开启，跳过多任务插件加载");
        return;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSDictionary *> *report = [NSMutableArray array];

    const char *homeC = getenv("LC_HOME_PATH");
    NSString *home = homeC ? @(homeC) : nil;
    NSString *docs = home.length > 0 ? [home stringByAppendingPathComponent:@"Documents"] : nil;

    // 0. CydiaSubstrate（插件 Hook 依赖）
    NSString *hostAppPath = [[[NSBundle mainBundle].bundlePath stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    for (NSString *substrate in @[
        [hostAppPath stringByAppendingPathComponent:@"Frameworks/CydiaSubstrate.framework/CydiaSubstrate"],
        [docs ?: @"" stringByAppendingPathComponent:@"Tweaks/CydiaSubstrate.framework/CydiaSubstrate"]
    ]) {
        if (substrate.length > 0 && [fm fileExistsAtPath:substrate]) {
            if (dlopen(substrate.fileSystemRepresentation, RTLD_LAZY | RTLD_GLOBAL)) break;
        }
    }

    // 1. 全局插件（仅加载根目录直属 .dylib/.framework，严禁递归进入各应用的专属子目录）
    if (docs.length > 0) {
        GnoixGuestLoadTweakFolder([docs stringByAppendingPathComponent:@"Tweaks"], NO, report);
        GnoixGuestLoadTweakFolder([docs stringByAppendingPathComponent:@"LiveContainer/Tweaks"], NO, report);
    }

    // 2. 应用专属插件（LCTweakFolder，可能是相对 Tweaks 的目录名或绝对路径）
    id appTweakFolder = appInfo[@"LCTweakFolder"];
    if ([appTweakFolder isKindOfClass:[NSString class]] && [(NSString *)appTweakFolder length] > 0) {
        NSString *folder = (NSString *)appTweakFolder;
        if (!folder.isAbsolutePath && docs.length > 0) {
            NSString *relative = [docs stringByAppendingPathComponent:[@"Tweaks" stringByAppendingPathComponent:folder]];
            BOOL dir = NO;
            if ([fm fileExistsAtPath:relative isDirectory:&dir] && dir) {
                folder = relative;
            }
        }
        GnoixGuestLoadTweakFolder(folder, YES, report);
    }

    // 3. 公共插件库（GnoixSharedTweaks，宿主写入的绝对路径）
    id sharedList = appInfo[@"GnoixSharedTweaks"];
    if ([sharedList isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)sharedList) {
            if (![item isKindOfClass:[NSString class]]) continue;
            NSString *path = (NSString *)item;
            BOOL exists = [fm fileExistsAtPath:path isDirectory:NULL];
            if (!exists && docs.length > 0) {
                // 兼容仅存文件名/相对路径的历史数据
                NSString *alt = [docs stringByAppendingPathComponent:[@"SharedTweaks" stringByAppendingPathComponent:path.lastPathComponent]];
                if ([fm fileExistsAtPath:alt]) path = alt;
            }
            BOOL dir = NO;
            if ([fm fileExistsAtPath:path isDirectory:&dir] && dir) {
                GnoixGuestLoadTweakFolder(path, YES, report);
            } else {
                GnoixGuestLoadTweakPath(path, report);
            }
        }
    }

    // 4. 写回插件加载报告，供宿主「高级兼容与诊断」显示
    NSString *dataUUID = appInfo[@"LCDataUUID"];
    if (docs.length > 0 && dataUUID.length > 0) {
        NSString *reportPath = [[docs stringByAppendingPathComponent:@"Data/Application"]
                                stringByAppendingPathComponent:[dataUUID stringByAppendingString:@".gnoix_tweak_load_report.plist"]];
        [[NSFileManager defaultManager] createDirectoryAtPath:[reportPath stringByDeletingLastPathComponent]
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        [report writeToFile:reportPath atomically:YES];
    }

    NSUInteger okCount = 0;
    for (NSDictionary *item in report) {
        if ([item[@"status"] isEqualToString:@"ok"]) okCount++;
    }
    GnoixGuestBootLog(@"🧩 多任务插件加载完成: 成功 %lu / 共 %lu 项", (unsigned long)okCount, (unsigned long)report.count);
}

/// 官方 TweakLoader 在多任务下会因 dontInjectTweakLoader=YES 直接跳过插件加载，
/// 这里在客态 didFinishLaunching 后补一遍（与单开模式 LCMachOHelper 的时机一致）。
static void GnoixGuestInstallTweakLoader(NSDictionary *appInfo) {
    [[NSNotificationCenter defaultCenter] addObserverForName:@"UIApplicationDidFinishLaunchingNotification"
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *note) {
        GnoixGuestLoadAllTweaks(appInfo);
    }];
    GnoixGuestBootLog(@"🧩 多任务插件加载器已就绪（didFinishLaunching 后执行）");
}

// MARK: - 客态静态快照响应（宿主多任务卡片切换器）

/// 宿主卡片切换器打开时会通过 Darwin 通知点名请求某个会话的静态画面。
/// 远程 Scene 在宿主侧只能拿到投影视图（drawHierarchy 得到黑图），
/// 因此必须由客态进程自己截取本进程的窗口，再写回共享文件供宿主读取。

static NSString *const kGnoixSnapshotRequestPrefix = @"cn.oily.gnoix.multitask.snapshot.req.";
static NSString *const kGnoixSnapshotDonePrefix = @"cn.oily.gnoix.multitask.snapshot.done.";

static NSString *gGnoixSnapshotKey = nil;
static NSString *gGnoixSnapshotDirectory = nil;
static NSString *gGnoixSnapshotRequestFilePath = nil;
static CFAbsoluteTime gGnoixSnapshotBusyUntil = 0;
static CFAbsoluteTime gGnoixSnapshotLastCaptureTime = 0;
static dispatch_source_t gGnoixSnapshotTimer = nil;

static void GnoixSnapshotPostDarwinNotification(NSString *name) {
    if (name.length == 0) return;
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)name,
                                         NULL,
                                         NULL,
                                         true);
}

/// 选出客态当前真正承载应用画面的窗口：
/// 面积最大、层级接近 UIWindowLevelNormal、且可见的窗口，避免截到宿主/系统浮层。
static UIWindow *GnoixSnapshotBestWindow(void) {
    NSMutableArray<UIWindow *> *candidates = [NSMutableArray array];
    // 扩展进程里 UIApplication.sharedApplication 被标记为不可用，这里用动态派发绕过编译期限制
    Class appCls = NSClassFromString(@"UIApplication");
    SEL sharedSel = sel_registerName("sharedApplication");
    id app = (appCls && [appCls respondsToSelector:sharedSel])
        ? ((id (*)(id, SEL))objc_msgSend)(appCls, sharedSel)
        : nil;
    NSSet<UIScene *> *scenes = [app valueForKey:@"connectedScenes"];
    for (UIScene *scene in scenes) {
        if (![scene isKindOfClass:NSClassFromString(@"UIWindowScene")]) continue;
        NSArray<UIWindow *> *sceneWindows = [scene valueForKey:@"windows"];
        if ([sceneWindows isKindOfClass:[NSArray class]]) {
            [candidates addObjectsFromArray:sceneWindows];
        }
    }
    if (candidates.count == 0) {
        NSArray<UIWindow *> *appWindows = [app valueForKey:@"windows"];
        if ([appWindows isKindOfClass:[NSArray class]]) {
            [candidates addObjectsFromArray:appWindows];
        }
    }

    UIWindow *best = nil;
    CGFloat bestScore = 0;
    for (UIWindow *window in candidates) {
        if (window.isHidden || window.alpha < 0.05) continue;
        CGSize size = window.bounds.size;
        if (size.width < 40 || size.height < 40) continue;
        CGFloat levelPenalty = fabs(window.windowLevel) > 1.0 ? 0.35 : 1.0;
        CGFloat score = size.width * size.height * levelPenalty;
        if (score > bestScore) {
            bestScore = score;
            best = window;
        }
    }
    return best;
}

static UIImage *GnoixSnapshotRenderWindow(UIWindow *window) {
    CGSize size = window.bounds.size;
    if (size.width < 8 || size.height < 8) return nil;

    // LiveProcess 扩展没有链接 UIKit（由 LiveContainer 在运行时动态加载），
    // 因此这里全部走 dlsym 动态调用，避免给扩展引入新的链接依赖。
    void (*beginContext)(CGSize, BOOL, CGFloat) =
        (void (*)(CGSize, BOOL, CGFloat))dlsym(RTLD_DEFAULT, "UIGraphicsBeginImageContextWithOptions");
    void *(*currentContext)(void) = (void *(*)(void))dlsym(RTLD_DEFAULT, "UIGraphicsGetCurrentContext");
    id (*currentImage)(void) = (id (*)(void))dlsym(RTLD_DEFAULT, "UIGraphicsGetImageFromCurrentImageContext");
    void (*endContext)(void) = (void (*)(void))dlsym(RTLD_DEFAULT, "UIGraphicsEndImageContext");
    if (!beginContext || !currentImage || !endContext) return nil;

    beginContext(size, NO, 1.0);
    CGRect rect = CGRectMake(0, 0, size.width, size.height);
    // 客态窗口在本进程内是真实图层树，drawHierarchy 可以拿到真实画面
    BOOL drew = [window drawViewHierarchyInRect:rect afterScreenUpdates:NO];
    if (!drew && currentContext) {
        CGContextRef cg = (CGContextRef)currentContext();
        if (cg) {
            [window.layer renderInContext:cg];
        }
    }
    id image = currentImage();
    endContext();
    return image;
}

static void GnoixSnapshotHandleRequest(void) {
    if (gGnoixSnapshotKey.length == 0 || gGnoixSnapshotDirectory.length == 0) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            GnoixSnapshotHandleRequest();
        });
        return;
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now < gGnoixSnapshotBusyUntil) return;
    gGnoixSnapshotBusyUntil = now + 0.25;
    gGnoixSnapshotLastCaptureTime = now;

    UIWindow *window = GnoixSnapshotBestWindow();
    UIImage *image = window ? GnoixSnapshotRenderWindow(window) : nil;
    NSString *path = [gGnoixSnapshotDirectory stringByAppendingPathComponent:
                      [gGnoixSnapshotKey stringByAppendingString:@".snapshot.jpg"]];

    if (image) {
        id (*jpegData)(id, CGFloat) = (id (*)(id, CGFloat))dlsym(RTLD_DEFAULT, "UIImageJPEGRepresentation");
        NSData *data = jpegData ? jpegData(image, 0.82) : nil;
        if (data.length > 0) {
            [[NSFileManager defaultManager] createDirectoryAtPath:gGnoixSnapshotDirectory
                                     withIntermediateDirectories:YES
                                                      attributes:nil
                                                           error:nil];
            [data writeToFile:path atomically:YES];
        }
    }

    GnoixGuestBootLog(@"📸 静态快照 %@: %@", gGnoixSnapshotKey, image ? @"已写回" : @"无窗口");
    GnoixSnapshotPostDarwinNotification([kGnoixSnapshotDonePrefix stringByAppendingString:gGnoixSnapshotKey]);
}

/// 通知偶发丢失时的兜底：低频检查请求文件是否被宿主刷新（1.5s 一次，开销可忽略）
static void GnoixSnapshotCheckRequestFile(void) {
    if (gGnoixSnapshotRequestFilePath.length == 0) return;
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:gGnoixSnapshotRequestFilePath error:nil];
    NSDate *modified = attrs[NSFileModificationDate];
    if (!modified) return;
    if (modified.timeIntervalSinceReferenceDate <= gGnoixSnapshotLastCaptureTime + 0.02) return;
    GnoixSnapshotHandleRequest();
}

static void GnoixSnapshotDarwinCallback(CFNotificationCenterRef center,
                                        void *observer,
                                        CFStringRef name,
                                        const void *object,
                                        CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)object; (void)userInfo;
    if (!name) return;
    if (![(__bridge NSString *)name hasPrefix:kGnoixSnapshotRequestPrefix]) return;
    GnoixSnapshotHandleRequest();
}

/// 注册快照响应通道：key 使用宿主下发 dataUUID，通知名按会话隔离，
/// 多个客态子进程互不干扰，宿主也能精确定位是哪一张卡片。
static void GnoixSnapshotInstallResponder(NSDictionary *appInfo, NSString *lcHomePath) {
    NSString *key = appInfo[@"LCDataUUID"];
    if (![key isKindOfClass:[NSString class]] || key.length == 0) return;

    NSString *home = lcHomePath;
    if (![home isKindOfClass:[NSString class]] || home.length == 0) {
        const char *envHome = getenv("LC_HOME_PATH");
        if (envHome) home = [NSString stringWithUTF8String:envHome];
    }
    if (home.length == 0) return;

    gGnoixSnapshotKey = [key copy];
    gGnoixSnapshotDirectory = [[home stringByAppendingPathComponent:@"Documents"]
                               stringByAppendingPathComponent:@"MultitaskControl"];
    // 以当前时间为基线，避免把上一次运行遗留的请求文件当成新请求
    gGnoixSnapshotLastCaptureTime = CFAbsoluteTimeGetCurrent();

    [[NSFileManager defaultManager] createDirectoryAtPath:gGnoixSnapshotDirectory
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];
    gGnoixSnapshotRequestFilePath = [gGnoixSnapshotDirectory stringByAppendingPathComponent:
                                     [gGnoixSnapshotKey stringByAppendingString:@".snapshot.req"]];

    NSString *requestName = [kGnoixSnapshotRequestPrefix stringByAppendingString:gGnoixSnapshotKey];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge const void *)gGnoixSnapshotKey,
                                    GnoixSnapshotDarwinCallback,
                                    (__bridge CFStringRef)requestName,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                              (uint64_t)(1.5 * NSEC_PER_SEC),
                              (uint64_t)(0.25 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(timer, ^{
        GnoixSnapshotCheckRequestFile();
    });
    dispatch_resume(timer);
    gGnoixSnapshotTimer = timer;

    GnoixGuestBootLog(@"📸 静态快照响应已就绪 key=%@", gGnoixSnapshotKey);
}

@interface LiveProcessHandler : NSObject <NSExtensionRequestHandling>
@end

@implementation LiveProcessHandler
static NSExtensionContext *extensionContext;
static NSDictionary *retrievedAppInfo;

+ (NSExtensionContext *)extensionContext {
    return extensionContext;
}

+ (NSDictionary *)retrievedAppInfo {
    return retrievedAppInfo;
}

- (void)beginRequestWithExtensionContext:(NSExtensionContext *)context {
    extensionContext = context;
    retrievedAppInfo = [context.inputItems.firstObject userInfo];
    CFRunLoopStop(CFRunLoopGetMain());
}
@end

int LiveProcessMain(int argc, char *argv[]) {
    GnoixGuestBootLog(@"LiveProcessMain 进入，等待宿主握手");
    // 1. 等待 NSExtensionContext 投递宿主参数（官方标准握手）
    CFRunLoopRun();

    NSDictionary *appInfo = LiveProcessHandler.retrievedAppInfo;
    if (!appInfo) {
        GnoixGuestBootLog(@"❌ 未收到 appInfo，握手失败");
        return 1;
    }
    GnoixGuestBootLog(@"✅ 握手完成 selected=%@ container=%@", appInfo[@"selected"], appInfo[@"selectedContainer"]);

    // 2. 设置官方标准环境变量 LP_HOME_PATH / LC_HOME_PATH
    setenv("LP_HOME_PATH", getenv("HOME") ?: "", 1);
    NSString *lcHomePath = appInfo[@"lcHomePath"];
    if ([lcHomePath isKindOfClass:[NSString class]] && lcHomePath.length > 0) {
        setenv("LC_HOME_PATH", lcHomePath.fileSystemRepresentation, 1);
    }

    GnoixGuestBootLog(@"环境变量就绪 LC_HOME_PATH=%@", lcHomePath);

    // 2.1 注册客态静态快照响应（宿主卡片切换器打开时按会话点名请求）
    GnoixSnapshotInstallResponder(appInfo, lcHomePath);

    // 2.2 多任务客态插件加载（官方 TweakLoader 在 dontInjectTweakLoader=YES 时会跳过）
    GnoixGuestInstallTweakLoader(appInfo);

    // 2.3 远程控制侧车：在客态里开 127.0.0.1:8850，宿主 MCP 通过它读取控件树、点击、截图、OCR
    GnoixGuestStartSidecar();

    // 3. 写入官方标准启动凭据至 NSUserDefaults（同时同步到 App Group 的 lcSharedDefaults，
    //    因为官方 LCSharedUtils.certificatePassword 优先读 lcSharedDefaults，新装首次未走过单开时该库为空，
    //    会导致 iOS 26+ 误报 "JITLess mode is required since iOS 26"）
    NSUserDefaults *lcUserDefaults = NSUserDefaults.standardUserDefaults;
    if (appInfo[@"hostUrlScheme"])         [lcUserDefaults setObject:appInfo[@"hostUrlScheme"] forKey:@"hostUrlScheme"];
    if (appInfo[@"launchAppUrlScheme"])    [lcUserDefaults setObject:appInfo[@"launchAppUrlScheme"] forKey:@"launchAppUrlScheme"];
    if (appInfo[@"selected"])              [lcUserDefaults setObject:appInfo[@"selected"] forKey:@"selected"];
    if (appInfo[@"selectedContainer"])     [lcUserDefaults setObject:appInfo[@"selectedContainer"] forKey:@"selectedContainer"];
    if (appInfo[@"LCCertificateData"])     [lcUserDefaults setObject:appInfo[@"LCCertificateData"] forKey:@"LCCertificateData"];
    if (appInfo[@"LCCertificatePassword"]) [lcUserDefaults setObject:appInfo[@"LCCertificatePassword"] forKey:@"LCCertificatePassword"];
    if (appInfo[@"LCIgnoreJITOnLaunch"])   [lcUserDefaults setObject:appInfo[@"LCIgnoreJITOnLaunch"] forKey:@"LCIgnoreJITOnLaunch"];
    [lcUserDefaults synchronize];

    SEL sharedDefaultsSel = sel_registerName("lcSharedDefaults");
    if ([NSUserDefaults respondsToSelector:sharedDefaultsSel]) {
        NSUserDefaults *sharedDefaults = ((NSUserDefaults *(*)(id, SEL))objc_msgSend)([NSUserDefaults class], sharedDefaultsSel);
        if (sharedDefaults && sharedDefaults != lcUserDefaults) {
            if (appInfo[@"LCCertificateData"])     [sharedDefaults setObject:appInfo[@"LCCertificateData"] forKey:@"LCCertificateData"];
            if (appInfo[@"LCCertificatePassword"]) [sharedDefaults setObject:appInfo[@"LCCertificatePassword"] forKey:@"LCCertificatePassword"];
            [sharedDefaults synchronize];
        }
    }

    // 4. 激活宿主下发的安全作用域书签，并用静态数组永久持有 NSURL，
    //    防止 ARC 在循环结束时释放 NSURL 导致安全作用域沙盒授权立即失效（对齐官方 LiveContainer）
    static NSMutableArray<NSURL *> *gRetainedBookmarkedURLs = nil;
    if (!gRetainedBookmarkedURLs) {
        gRetainedBookmarkedURLs = [NSMutableArray array];
    }
    NSArray *bookmarks = appInfo[@"bookmarks"];
    if ([bookmarks isKindOfClass:[NSArray class]]) {
        for (NSData *bm in bookmarks) {
            if (![bm isKindOfClass:[NSData class]]) continue;
            BOOL isStale = NO;
            NSError *error = nil;
            NSURL *url = [NSURL URLByResolvingBookmarkData:bm options:0 relativeToURL:nil bookmarkDataIsStale:&isStale error:&error];
            if (url) {
                [url startAccessingSecurityScopedResource];
                [gRetainedBookmarkedURLs addObject:url];
            }
        }
    }

    // 5. 屏蔽 containerLock.plist 跨会话残留锁误杀
    Class lcSharedUtilsCls = objc_lookUpClass("LCSharedUtils");
    if (lcSharedUtilsCls) {
        Method lockMethod = class_getClassMethod(lcSharedUtilsCls, sel_registerName("getContainerUsingLCSchemeWithFolderName:"));
        if (lockMethod) {
            method_setImplementation(lockMethod, (IMP)lp_nilContainerLock);
        }
    }

    // 5.5 多任务 JIT 握手等待：宿主拿到本子进程 PID 后会通过本地 debug_proxy 异步挂载 JIT/TXM 调试器，
    //     必须等待 CS_DEBUGGED 置位后再进入 LiveContainerMain，否则 LCBootstrap.checkJITEnabled() 会抢跑判为 NO。
    if ([appInfo[@"GnoixWaitForJIT"] boolValue] && !GnoixGuestIsJITEnabled()) {
        NSString *containerUUID = [appInfo[@"selectedContainer"] isKindOfClass:[NSString class]] ? appInfo[@"selectedContainer"] : @"";
        NSString *abortPath = nil;
        if ([lcHomePath isKindOfClass:[NSString class]] && lcHomePath.length > 0 && containerUUID.length > 0) {
            abortPath = [[[lcHomePath stringByAppendingPathComponent:@"Documents/Data/Application"]
                          stringByAppendingPathComponent:containerUUID]
                         stringByAppendingPathComponent:@".gnoix_jit_abort"];
        }
        GnoixGuestBootLog(@"⚡️ [多任务JIT] 等待宿主挂载 debug_proxy / TXM 调试器 (pid=%d)...", getpid());
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:8.0];
        BOOL aborted = NO;
        while (!GnoixGuestIsJITEnabled() && [deadline timeIntervalSinceNow] > 0) {
            if (abortPath && access(abortPath.fileSystemRepresentation, F_OK) == 0) {
                aborted = YES;
                break;
            }
            usleep(25000); // 25ms 轮询
        }
        if (GnoixGuestIsJITEnabled()) {
            GnoixGuestBootLog(@"✅ [多任务JIT] 宿主 JIT 挂载就绪 (pid=%d, CS_DEBUGGED=1)", getpid());
        } else if (aborted) {
            GnoixGuestBootLog(@"⚠️ [多任务JIT] 收到宿主挂载失败中止信号 (.gnoix_jit_abort)，继续按降级路径启动");
        } else {
            GnoixGuestBootLog(@"⚠️ [多任务JIT] 等待宿主 JIT 挂载超时 (8s)，继续启动客态应用");
        }
    }

    // 6. 100% 移交官方 LiveContainerMain 执行
    GnoixGuestBootLog(@"移交 LiveContainerMain (selected=%@)", appInfo[@"selected"]);
    int result = LiveContainerMain(argc, argv);
    GnoixGuestBootLog(@"LiveContainerMain 返回 %d", result);
    return result;
}

__attribute__((visibility("default")))
int UIApplicationMain(int argc, char *argv[], NSString *principalClassName, NSString *delegateClassName) {
    (void)principalClassName;
    (void)delegateClassName;
    return LiveProcessMain(argc, argv);
}

static void *(*orig_dlopen)(void *dyldApiInstancePtr, const char *path, int mode);
static void *hook_dlopen(void *dyldApiInstancePtr, const char *path, int mode) {
    const char *UIKitFrameworkPath = "/System/Library/Frameworks/UIKit.framework/UIKit";
    if (path && !strncmp(path, UIKitFrameworkPath, strlen(UIKitFrameworkPath))) {
        performHookDyldApi("dlopen", 2, (void **)&orig_dlopen, orig_dlopen);
        return RTLD_MAIN_ONLY;
    } else {
        __attribute__((musttail)) return orig_dlopen(dyldApiInstancePtr, path, mode);
    }
}

int NSExtensionMain(int argc, char *argv[], char *envp[], char *apple[]) {
    (void)envp;
    (void)apple;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
    Class xpcDecoderCls = NSClassFromString(@"NSXPCDecoder");
    if (xpcDecoderCls) {
        Method m = class_getInstanceMethod(xpcDecoderCls, @selector(_validateAllowedClass:forKey:allowingInvocations:));
        if (m) {
            method_setImplementation(m, (IMP)hook_do_nothing);
        }
    }
#pragma clang diagnostic pop
    performHookDyldApi("dlopen", 2, (void **)&orig_dlopen, hook_dlopen);
    int (*orig_NSExtensionMain)(int argc, char *argv[]) = dlsym(RTLD_NEXT, "NSExtensionMain");
    return orig_NSExtensionMain(argc, argv);
}
