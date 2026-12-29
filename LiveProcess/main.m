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
#import <Security/Security.h>
#import <fcntl.h>
#import <unistd.h>
#import <dlfcn.h>
#import <execinfo.h>
#import <signal.h>
#import <mach/mach.h>
#import <sys/ucontext.h>
#import <mach-o/dyld.h>
#import <pthread.h>
#include <stdbool.h>
#include <sys/clonefile.h>
#include <sys/stat.h>

// MARK: - 客态主线程同步派发主队列兼容保护
// 部分大型 App（如美图秀秀）在 dyld 执行静态初始化器期间会在主线程同步派发到主队列；
// 在 LiveProcess 扩展里主线程已由扩展回调持有主队列，libdispatch 会直接触发
// “BUG IN CLIENT OF LIBDISPATCH: dispatch_sync called on queue already owned by current thread”
// 的 SIGTRAP 闪退（经典单开在部分场景也会遇到）。
// 主线程同步投递到主队列的语义本就是“立即在当前线程执行 block”，这里改为就地执行；
// 其他队列/线程保持原生派发。使用 litehook 全局重绑定，确保后续 dlopen 的客态主程序
// （MTXX 等）在 dyld 初始化阶段也能命中此保护，而不是依赖对主可执行文件无效的 __interpose。
typedef void (*GnoixLitehookRebindSymbolFn)(const void *targetHeader, void *replacee, void *replacement, bool (*exceptionFilter)(const void *header));

static void gnoix_guest_dispatch_invoke_block(void *context) {
    dispatch_block_t block = (__bridge dispatch_block_t)context;
    if (block) block();
}

static BOOL gnoix_guest_should_inline_main_queue(dispatch_queue_t queue) {
    return queue == dispatch_get_main_queue() && pthread_main_np() != 0;
}

static void gnoix_guest_dispatch_sync(dispatch_queue_t queue, dispatch_block_t block) {
    if (!block) return;
    if (gnoix_guest_should_inline_main_queue(queue)) {
        block();
        return;
    }
    dispatch_sync_f(queue, (__bridge void *)block, gnoix_guest_dispatch_invoke_block);
}

static void gnoix_guest_dispatch_sync_f(dispatch_queue_t queue, void *context, dispatch_function_t work) {
    if (!work) return;
    if (gnoix_guest_should_inline_main_queue(queue)) {
        work(context);
        return;
    }
    dispatch_sync_f(queue, context, work);
}

static void gnoix_guest_dispatch_barrier_sync(dispatch_queue_t queue, dispatch_block_t block) {
    if (!block) return;
    if (gnoix_guest_should_inline_main_queue(queue)) {
        block();
        return;
    }
    dispatch_barrier_sync_f(queue, (__bridge void *)block, gnoix_guest_dispatch_invoke_block);
}

static void gnoix_guest_dispatch_barrier_sync_f(dispatch_queue_t queue, void *context, dispatch_function_t work) {
    if (!work) return;
    if (gnoix_guest_should_inline_main_queue(queue)) {
        work(context);
        return;
    }
    dispatch_barrier_sync_f(queue, context, work);
}

static void gnoix_guest_dispatch_async_and_wait(dispatch_queue_t queue, dispatch_block_t block) {
    if (!block) return;
    if (gnoix_guest_should_inline_main_queue(queue)) {
        block();
        return;
    }
    dispatch_async_and_wait_f(queue, (__bridge void *)block, gnoix_guest_dispatch_invoke_block);
}

static void gnoix_guest_dispatch_async_and_wait_f(dispatch_queue_t queue, void *context, dispatch_function_t work) {
    if (!work) return;
    if (gnoix_guest_should_inline_main_queue(queue)) {
        work(context);
        return;
    }
    dispatch_async_and_wait_f(queue, context, work);
}

static BOOL gnoix_guest_install_dispatch_sync_guard(GnoixLitehookRebindSymbolFn rebind) {
    static BOOL sInstalled = NO;
    if (sInstalled) return YES;
    if (!rebind) return NO;
    sInstalled = YES;
    rebind(NULL, (void *)dispatch_sync, (void *)gnoix_guest_dispatch_sync, NULL);
    rebind(NULL, (void *)dispatch_sync_f, (void *)gnoix_guest_dispatch_sync_f, NULL);
    rebind(NULL, (void *)dispatch_barrier_sync, (void *)gnoix_guest_dispatch_barrier_sync, NULL);
    rebind(NULL, (void *)dispatch_barrier_sync_f, (void *)gnoix_guest_dispatch_barrier_sync_f, NULL);
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 140000
    rebind(NULL, (void *)dispatch_async_and_wait, (void *)gnoix_guest_dispatch_async_and_wait, NULL);
    rebind(NULL, (void *)dispatch_async_and_wait_f, (void *)gnoix_guest_dispatch_async_and_wait_f, NULL);
#endif
    return YES;
}


extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#ifndef CS_OPS_STATUS
#define CS_OPS_STATUS 0
#endif
#ifndef CS_DEBUGGED
#define CS_DEBUGGED 0x10000000
#endif

static BOOL g_lpHasTXM = NO;

__attribute__((used, visibility("default")))
bool DeviceHasTXM(void) {
    return g_lpHasTXM ? true : false;
}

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

static BOOL GnoixGuestFolderHasTweak(NSString *folder, BOOL recursive) {
    if (![folder isKindOfClass:[NSString class]] || folder.length == 0) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:folder isDirectory:&isDir] || !isDir) return NO;
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:folder error:nil];
    for (NSString *name in items) {
        if (name.length == 0 || [name hasPrefix:@"."]) continue;
        NSString *lower = name.lowercaseString;
        if ([lower hasSuffix:@".disabled"]) continue;
        NSString *full = [folder stringByAppendingPathComponent:name];
        BOOL childIsDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&childIsDir]) continue;
        if (childIsDir) {
            if ([lower hasSuffix:@".framework"]) {
                if ([lower isEqualToString:@"cydiasubstrate.framework"] || [lower isEqualToString:@"tweakloader.framework"]) continue;
                return YES;
            }
            if (recursive && GnoixGuestFolderHasTweak(full, YES)) return YES;
            continue;
        }
        if ([lower isEqualToString:@"tweakloader.dylib"] || [lower isEqualToString:@"gnoixtweakloader.dylib"] ||
            [lower isEqualToString:@"lcswitcher.dylib"] || [lower isEqualToString:@"testjitless.dylib"] ||
            [lower isEqualToString:@"zsign.dylib"]) continue;
        if ([lower hasSuffix:@".dylib"]) return YES;
    }
    return NO;
}

static void GnoixGuestLoadAllTweaks(NSDictionary *appInfo) {
    static BOOL sLoaded = NO;
    if (sLoaded) return;
    sLoaded = YES;

    // 安全模式下不加载任何第三方插件，与单开模式保持一致
    if ([appInfo[@"dontLoadTweakLoader"] boolValue] || [appInfo[@"GnoixUserSafeMode"] boolValue]) {
        GnoixGuestBootLog(@"ℹ️ 安全模式已开启，跳过多任务插件加载");
        return;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSDictionary *> *report = [NSMutableArray array];

    const char *homeC = getenv("LC_HOME_PATH");
    NSString *home = homeC ? @(homeC) : nil;
    NSString *docs = home.length > 0 ? [home stringByAppendingPathComponent:@"Documents"] : nil;

    // 先快速判断本应用是否存在任何实际启用的插件；零插件时直接返回，
    // 避免无条件预载 CydiaSubstrate 污染 Swift/ObjC 运行时（对齐官方 TweakLoader 的行为）。
    BOOL hasAnyTweak = NO;
    if (docs.length > 0) {
        hasAnyTweak = GnoixGuestFolderHasTweak([docs stringByAppendingPathComponent:@"Tweaks"], NO) ||
                      GnoixGuestFolderHasTweak([docs stringByAppendingPathComponent:@"LiveContainer/Tweaks"], NO);
    }
    if (!hasAnyTweak) {
        id rawFolder = appInfo[@"LCTweakFolder"];
        if ([rawFolder isKindOfClass:[NSString class]] && [(NSString *)rawFolder length] > 0) {
            NSString *folder = (NSString *)rawFolder;
            if (!folder.isAbsolutePath && docs.length > 0) {
                folder = [docs stringByAppendingPathComponent:[@"Tweaks" stringByAppendingPathComponent:folder]];
            }
            if (GnoixGuestFolderHasTweak(folder, YES)) hasAnyTweak = YES;
        }
    }
    if (!hasAnyTweak) {
        id sharedListCheck = appInfo[@"GnoixSharedTweaks"];
        if ([sharedListCheck isKindOfClass:[NSArray class]] && [(NSArray *)sharedListCheck count] > 0) {
            hasAnyTweak = YES;
        }
    }
    if (!hasAnyTweak) {
        GnoixGuestBootLog(@"ℹ️ 未发现已启用插件，跳过 CydiaSubstrate/插件加载");
        return;
    }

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
                                stringByAppendingPathComponent:[dataUUID stringByAppendingPathComponent:@".gnoix_tweak_load_report.plist"]];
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

// MARK: - 多任务客态转屏请求桥接（客态 UI 请求 → 宿主统一旋转状态机）
//
// 多任务子进程是远端 FBScene，宿主 UIWindowScene 才拥有真实屏幕方向。
// 视频 App 点全屏时可能通过以下任一方式请求横竖屏：
//   1. UIViewController -setNeedsUpdateOfSupportedInterfaceOrientations / present / dismiss
//   2. +[UIViewController attemptRotationToDeviceOrientation]
//   3. -[UIWindowScene requestGeometryUpdateWithPreferences:errorHandler:]
//   4. 旧 API：-[UIDevice setValue:forKey:@"orientation"] / setOrientation: / UIApplication setStatusBarOrientation:
// 这里统一捕获后写入宿主 Documents/MultitaskControl/<dataUUID>.orientation，
// 再以 Darwin 通知唤醒宿主 LCMultitaskSceneViewController 交给现有旋转状态机处理。

static NSString *g_guestOrientationControlDirectory = nil;
static NSString *g_guestOrientationControlKey = nil;
static UIInterfaceOrientation g_guestLastRequestedOrientation = UIInterfaceOrientationUnknown;
static CFAbsoluteTime g_guestLastOrientationRequestTime = 0;
static BOOL g_guestOrientationHooksInstalled = NO;

static BOOL gnoix_guest_is_valid_orientation(UIInterfaceOrientation orientation) {
    return orientation == UIInterfaceOrientationPortrait ||
           orientation == UIInterfaceOrientationPortraitUpsideDown ||
           orientation == UIInterfaceOrientationLandscapeLeft ||
           orientation == UIInterfaceOrientationLandscapeRight;
}

static void gnoix_guest_send_orientation_request(UIInterfaceOrientation orientation, NSString *source) {
    if (!gnoix_guest_is_valid_orientation(orientation)) return;
    if (orientation == UIInterfaceOrientationPortraitUpsideDown) orientation = UIInterfaceOrientationPortrait;
    if (g_guestOrientationControlDirectory.length == 0 || g_guestOrientationControlKey.length == 0) return;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    // 同方向 0.9 秒内去重：全屏切换时 UIKit 常会连续上报多次相同请求。
    if (orientation == g_guestLastRequestedOrientation &&
        now - g_guestLastOrientationRequestTime < 0.9) {
        return;
    }
    g_guestLastRequestedOrientation = orientation;
    g_guestLastOrientationRequestTime = now;

    NSDictionary *payload = @{
        @"orientation": @((NSInteger)orientation),
        @"timestamp": @(now),
        @"source": source ?: @"guest"
    };
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:payload
                                                               format:NSPropertyListXMLFormat_v1_0
                                                              options:0
                                                                error:nil];
    if (!data) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:g_guestOrientationControlDirectory
  withIntermediateDirectories:YES
                   attributes:nil
                        error:nil];
    NSString *fileName = [g_guestOrientationControlKey stringByAppendingString:@".orientation"];
    NSString *path = [g_guestOrientationControlDirectory stringByAppendingPathComponent:fileName];
    if (![data writeToFile:path atomically:YES]) return;

    NSString *notifyName = [@"cn.oily.gnoix.multitask.sysctrl." stringByAppendingString:g_guestOrientationControlKey];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)notifyName,
                                         NULL,
                                         NULL,
                                         true);
    GnoixGuestBootLog(@"🧭 [多任务方向] 客态请求 %@ (orientation=%ld, source=%@)",
                      UIInterfaceOrientationIsLandscape(orientation) ? @"横屏" : @"竖屏",
                      (long)orientation, source ?: @"guest");
}

static BOOL gnoix_guest_is_system_overlay_vc(UIViewController *vc) {
    if (!vc) return YES;
    NSString *className = NSStringFromClass([vc class]);
    NSArray<NSString *> *blocked = @[
        @"UIAlertController", @"_UIAlert", @"UIInputWindowController", @"UIKeyboard",
        @"UISystemInputAssistant", @"_UIContextMenu", @"UIActivityViewController",
        @"UIDocumentPicker", @"UISystemAlert", @"UITextEffectsWindow"
    ];
    for (NSString *fragment in blocked) {
        if ([className containsString:fragment]) return YES;
    }
    return NO;
}

static UIViewController *gnoix_guest_top_view_controller(void) {
    @try {
        UIWindow *window = GnoixSnapshotBestWindow();
        UIViewController *vc = window.rootViewController;
        if (!vc) return nil;
        while (vc.presentedViewController) {
            if (gnoix_guest_is_system_overlay_vc(vc.presentedViewController)) return nil;
            vc = vc.presentedViewController;
        }
        if (gnoix_guest_is_system_overlay_vc(vc)) return nil;
        return vc;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static void gnoix_guest_handle_vc_orientation_mask(UIInterfaceOrientationMask mask, NSString *source) {
    if (mask == 0) return;
    BOOL hasLandscape = (mask & (UIInterfaceOrientationMaskLandscapeLeft | UIInterfaceOrientationMaskLandscapeRight)) != 0;
    BOOL hasPortrait = (mask & (UIInterfaceOrientationMaskPortrait | UIInterfaceOrientationMaskPortraitUpsideDown)) != 0;
    if (hasLandscape && !hasPortrait) {
        UIInterfaceOrientation target = (mask & UIInterfaceOrientationMaskLandscapeRight)
            ? UIInterfaceOrientationLandscapeRight
            : UIInterfaceOrientationLandscapeLeft;
        gnoix_guest_send_orientation_request(target, source);
    } else if (hasPortrait && UIInterfaceOrientationIsLandscape(g_guestLastRequestedOrientation)) {
        // 退出全屏横屏：纯竖屏掩码，或 dismiss / 显式几何更新 / 旧 UIDevice 竖屏请求，才收回横屏。
        // 关键：setNeedsUpdate/present/attemptRotation 遇到混合掩码（允许横竖屏的根控制器）不抢转，
        // 防止视频仍处于横屏全屏时，被根容器一次普通刷新误打回竖屏。
        BOOL explicitPortraitReturn = !hasLandscape ||
            [source isEqualToString:@"dismiss"] ||
            [source isEqualToString:@"requestGeometry"] ||
            [source hasPrefix:@"UIDevice"] ||
            [source isEqualToString:@"UIApplication.statusBarOrientation"];
        if (explicitPortraitReturn) {
            gnoix_guest_send_orientation_request(UIInterfaceOrientationPortrait, source);
        }
    }
}

static void gnoix_guest_schedule_vc_orientation_eval(NSTimeInterval delay,
                                                     UIViewController *hint,
                                                     NSString *source) {
    __weak UIViewController *weakHint = hint;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0.0, delay) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            UIViewController *vc = weakHint;
            if (!vc) vc = gnoix_guest_top_view_controller();
            if (!vc) return;
            while (vc.presentedViewController) {
                if (gnoix_guest_is_system_overlay_vc(vc.presentedViewController)) return;
                vc = vc.presentedViewController;
            }
            if (gnoix_guest_is_system_overlay_vc(vc)) return;
            UIInterfaceOrientationMask mask = [vc supportedInterfaceOrientations];
            gnoix_guest_handle_vc_orientation_mask(mask, source);
        } @catch (__unused NSException *e) {}
    });
}

static BOOL gnoix_override_method(Class cls, SEL sel, IMP replacement, IMP *outOriginal) {
    if (!cls || !sel || !replacement) return NO;
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return NO;
    IMP original = method_getImplementation(method);
    const char *types = method_getTypeEncoding(method);
    if (!class_addMethod(cls, sel, replacement, types)) {
        method_setImplementation(method, replacement);
    }
    if (outOriginal) *outOriginal = original;
    return YES;
}

static void (*g_origVCSetNeedsOrientationUpdate)(id, SEL);
static void gnoix_hook_vc_setNeedsUpdate(id self, SEL _cmd) {
    if (g_origVCSetNeedsOrientationUpdate) g_origVCSetNeedsOrientationUpdate(self, _cmd);
    gnoix_guest_schedule_vc_orientation_eval(0.02, (UIViewController *)self, @"setNeedsUpdate");
}

static void (*g_origVCAttemptRotation)(id, SEL);
static void gnoix_hook_class_attemptRotation(id self, SEL _cmd) {
    if (g_origVCAttemptRotation) g_origVCAttemptRotation(self, _cmd);
    gnoix_guest_schedule_vc_orientation_eval(0.04, nil, @"attemptRotation");
}

static void (*g_origVCPresent)(id, SEL, UIViewController *, BOOL, void (^)(void));
static void gnoix_hook_vc_present(id self, SEL _cmd, UIViewController *vcToPresent, BOOL animated, void (^completion)(void)) {
    void (^wrapped)(void) = ^{
        if (completion) completion();
        gnoix_guest_schedule_vc_orientation_eval(0.04, vcToPresent ?: (UIViewController *)self, @"present");
    };
    if (g_origVCPresent) g_origVCPresent(self, _cmd, vcToPresent, animated, wrapped);
}

static void (*g_origVCDismiss)(id, SEL, BOOL, void (^)(void));
static void gnoix_hook_vc_dismiss(id self, SEL _cmd, BOOL animated, void (^completion)(void)) {
    void (^wrapped)(void) = ^{
        if (completion) completion();
        gnoix_guest_schedule_vc_orientation_eval(0.06, nil, @"dismiss");
    };
    if (g_origVCDismiss) g_origVCDismiss(self, _cmd, animated, wrapped);
}

static void (*g_origSceneRequestGeometry)(id, SEL, id, void (^)(NSError *));
static void gnoix_hook_scene_requestGeometry(id self, SEL _cmd, id preferences, void (^errorHandler)(NSError *)) {
    UIInterfaceOrientationMask mask = 0;
    @try {
        if (preferences && [preferences respondsToSelector:@selector(interfaceOrientations)]) {
            mask = ((UIInterfaceOrientationMask (*)(id, SEL))objc_msgSend)(preferences, @selector(interfaceOrientations));
        }
    } @catch (__unused NSException *e) { mask = 0; }
    if (g_origSceneRequestGeometry) g_origSceneRequestGeometry(self, _cmd, preferences, errorHandler);
    if (mask != 0) gnoix_guest_handle_vc_orientation_mask(mask, @"requestGeometry");
}

static void (*g_origDeviceSetValueForKey)(id, SEL, id, NSString *);
static void gnoix_hook_device_setValueForKey(id self, SEL _cmd, id value, NSString *key) {
    if ([key isKindOfClass:[NSString class]] && [key isEqualToString:@"orientation"]) {
        NSInteger raw = [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0;
        UIInterfaceOrientation orientation = (UIInterfaceOrientation)raw;
        if (gnoix_guest_is_valid_orientation(orientation)) {
            gnoix_guest_send_orientation_request(orientation, @"UIDevice.setValue");
        }
    }
    if (g_origDeviceSetValueForKey) g_origDeviceSetValueForKey(self, _cmd, value, key);
}

static void (*g_origDeviceSetOrientation)(id, SEL, UIInterfaceOrientation);
static void gnoix_hook_device_setOrientation(id self, SEL _cmd, UIInterfaceOrientation orientation) {
    if (gnoix_guest_is_valid_orientation(orientation)) {
        gnoix_guest_send_orientation_request(orientation, @"UIDevice.setOrientation");
    }
    if (g_origDeviceSetOrientation) g_origDeviceSetOrientation(self, _cmd, orientation);
}

static void (*g_origDeviceSetOrientationAnimated)(id, SEL, UIInterfaceOrientation, BOOL);
static void gnoix_hook_device_setOrientationAnimated(id self, SEL _cmd, UIInterfaceOrientation orientation, BOOL animated) {
    if (gnoix_guest_is_valid_orientation(orientation)) {
        gnoix_guest_send_orientation_request(orientation, @"UIDevice.setOrientationAnimated");
    }
    if (g_origDeviceSetOrientationAnimated) g_origDeviceSetOrientationAnimated(self, _cmd, orientation, animated);
}

static void (*g_origApplicationSetStatusBarOrientation)(id, SEL, UIInterfaceOrientation, BOOL);
static void gnoix_hook_application_setStatusBarOrientation(id self, SEL _cmd, UIInterfaceOrientation orientation, BOOL animated) {
    if (gnoix_guest_is_valid_orientation(orientation)) {
        gnoix_guest_send_orientation_request(orientation, @"UIApplication.statusBarOrientation");
    }
    if (g_origApplicationSetStatusBarOrientation) g_origApplicationSetStatusBarOrientation(self, _cmd, orientation, animated);
}

static void gnoix_guest_install_orientation_hooks(NSDictionary *appInfo, NSString *lcHomePath) {
    if (g_guestOrientationHooksInstalled) return;
    NSString *key = appInfo[@"selectedContainer"];
    if (![key isKindOfClass:[NSString class]] || key.length == 0) key = appInfo[@"LCDataUUID"];
    if (![key isKindOfClass:[NSString class]] || key.length == 0) return;
    NSString *home = lcHomePath.length > 0 ? lcHomePath : getenv("LC_HOME_PATH") ? [NSString stringWithUTF8String:getenv("LC_HOME_PATH")] : nil;
    if (home.length == 0) return;
    g_guestOrientationControlKey = [key stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    g_guestOrientationControlDirectory = [[home stringByAppendingPathComponent:@"Documents"]
                                          stringByAppendingPathComponent:@"MultitaskControl"];
    [[NSFileManager defaultManager] createDirectoryAtPath:g_guestOrientationControlDirectory
                              withIntermediateDirectories:YES attributes:nil error:nil];

    Class vcCls = NSClassFromString(@"UIViewController");
    if (vcCls) {
        gnoix_override_method(vcCls,
                              NSSelectorFromString(@"setNeedsUpdateOfSupportedInterfaceOrientations"),
                              (IMP)gnoix_hook_vc_setNeedsUpdate,
                              &g_origVCSetNeedsOrientationUpdate);
        gnoix_override_method(vcCls,
                              NSSelectorFromString(@"presentViewController:animated:completion:"),
                              (IMP)gnoix_hook_vc_present,
                              &g_origVCPresent);
        gnoix_override_method(vcCls,
                              NSSelectorFromString(@"dismissViewControllerAnimated:completion:"),
                              (IMP)gnoix_hook_vc_dismiss,
                              &g_origVCDismiss);
        Class vcMeta = object_getClass(vcCls);
        gnoix_override_method(vcMeta,
                              NSSelectorFromString(@"attemptRotationToDeviceOrientation"),
                              (IMP)gnoix_hook_class_attemptRotation,
                              &g_origVCAttemptRotation);
    }
    Class windowSceneCls = NSClassFromString(@"UIWindowScene");
    if (windowSceneCls) {
        gnoix_override_method(windowSceneCls,
                              NSSelectorFromString(@"requestGeometryUpdateWithPreferences:errorHandler:"),
                              (IMP)gnoix_hook_scene_requestGeometry,
                              &g_origSceneRequestGeometry);
    }
    Class deviceCls = NSClassFromString(@"UIDevice");
    if (deviceCls) {
        gnoix_override_method(deviceCls,
                              NSSelectorFromString(@"setValue:forKey:"),
                              (IMP)gnoix_hook_device_setValueForKey,
                              &g_origDeviceSetValueForKey);
        gnoix_override_method(deviceCls,
                              NSSelectorFromString(@"setOrientation:"),
                              (IMP)gnoix_hook_device_setOrientation,
                              &g_origDeviceSetOrientation);
        gnoix_override_method(deviceCls,
                              NSSelectorFromString(@"setOrientation:animated:"),
                              (IMP)gnoix_hook_device_setOrientationAnimated,
                              &g_origDeviceSetOrientationAnimated);
    }
    Class appCls = NSClassFromString(@"UIApplication");
    if (appCls) {
        gnoix_override_method(appCls,
                              NSSelectorFromString(@"setStatusBarOrientation:animated:"),
                              (IMP)gnoix_hook_application_setStatusBarOrientation,
                              &g_origApplicationSetStatusBarOrientation);
    }
    g_guestOrientationHooksInstalled = YES;
    GnoixGuestBootLog(@"🧭 [多任务方向] 客态转屏桥接已安装 key=%@", g_guestOrientationControlKey);
}

static NSString *g_lpCrashReportPath = nil;

static void lp_crash_signal_handler(int sig, siginfo_t *info, void *context) {
    void *callstack[64];
    int frames = backtrace(callstack, 64);
    char **strs = backtrace_symbols(callstack, frames);
    NSMutableString *out = [NSMutableString stringWithFormat:@"💥 [CRASH] signal %d (%s), addr: %p\n", sig, strsignal(sig), info ? info->si_addr : NULL];
#if defined(__arm64__)
    if (context) {
        ucontext_t *uc = (ucontext_t *)context;
        uint64_t pc = uc->uc_mcontext->__ss.__pc;
        uint64_t lr = uc->uc_mcontext->__ss.__lr;
        uint64_t sp = uc->uc_mcontext->__ss.__sp;
        uint64_t x0 = uc->uc_mcontext->__ss.__x[0];
        uint64_t x1 = uc->uc_mcontext->__ss.__x[1];
        uint64_t x19 = uc->uc_mcontext->__ss.__x[19];
        uint64_t x20 = uc->uc_mcontext->__ss.__x[20];
        uint64_t x21 = uc->uc_mcontext->__ss.__x[21];
        [out appendFormat:@"🧪 [CRASH-CTX] pc=%p lr=%p sp=%p x0=%p x1=%p x19=%p x20=%p x21=%p\n",
            (void *)(uintptr_t)pc, (void *)(uintptr_t)lr, (void *)(uintptr_t)sp,
            (void *)(uintptr_t)x0, (void *)(uintptr_t)x1, (void *)(uintptr_t)x19,
            (void *)(uintptr_t)x20, (void *)(uintptr_t)x21];
        if (sp != 0) {
            uint64_t saved_x20 = 0;
            vm_size_t readOut = 0;
            kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)sp,
                sizeof(saved_x20), (vm_address_t)&saved_x20, &readOut);
            if (kr == KERN_SUCCESS && readOut == sizeof(saved_x20)) {
                uint64_t mainQ = (uint64_t)(uintptr_t)dispatch_get_main_queue();
                [out appendFormat:@"🧪 [CRASH-DQ] x20=%p x1=%p mainQ=%p isMainQueue=%d\n",
                    (void *)(uintptr_t)x20, (void *)(uintptr_t)x1, (void *)(uintptr_t)mainQ,
                    (x20 == mainQ || x1 == mainQ)];
            }
        }
    }
#endif
    int imgCount = _dyld_image_count();
    for (int i = 0; i < imgCount; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        if (strstr(name, "CydiaSubstrate") || strstr(name, "TweakLoader") ||
            strstr(name, "LiveContainerShared") || strstr(name, "MTXX")) {
            [out appendFormat:@"🧪 [CRASH-IMG] %s base=%p\n", name, (void *)_dyld_get_image_header(i)];
        }
    }
    if (strs) {
        for (int i = 0; i < frames; ++i) {
            [out appendFormat:@"#%02d %s\n", i, strs[i]];
        }
        free(strs);
    }
    for (int i = 0; i < frames && i < 16; ++i) {
        Dl_info dli;
        if (dladdr(callstack[i], &dli) && dli.dli_fbase && dli.dli_fname) {
            const char *slash = strrchr(dli.dli_fname, '/');
            const char *shortName = slash ? slash + 1 : dli.dli_fname;
            unsigned long long off = (unsigned long long)((uintptr_t)callstack[i] - (uintptr_t)dli.dli_fbase);
            long long symOff = dli.dli_saddr ? (long long)((uintptr_t)callstack[i] - (uintptr_t)dli.dli_saddr) : -1;
            [out appendFormat:@"#%02d img=%s base=%p off=0x%llx sym=%s symoff=%lld\n",
                i, shortName, dli.dli_fbase, off, dli.dli_sname ? dli.dli_sname : "?", symOff];
        }
    }
    if (g_lpCrashReportPath.length > 0) {
        [out writeToFile:g_lpCrashReportPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    NSLog(@"[LP-Crash] %@", out);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = SIG_DFL;
    sigemptyset(&sa.sa_mask);
    sigaction(sig, &sa, NULL);
    raise(sig);
}

static void lp_install_crash_handler(NSString *crashPath) {
    if (crashPath.length > 0) g_lpCrashReportPath = [crashPath copy];
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = lp_crash_signal_handler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGBUS, &sa, NULL);
    sigaction(SIGABRT, &sa, NULL);
    sigaction(SIGILL, &sa, NULL);
    sigaction(SIGTRAP, &sa, NULL);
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

static void GnoixWorkerAppendStatus(NSString *statusPath, NSString *stage);

static BOOL GnoixStageMachOFile(NSString *srcPath, NSString *dstPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    struct stat srcStat;
    if (stat(srcPath.fileSystemRepresentation, &srcStat) != 0) {
        return NO;
    }
    // 不再按 size/mtime 复用 LP 容器内旧暂存文件：宿主重签后文件大小不变且 copyItem 可能保留秒级 mtime，
    // 旧缓存会导致 Worker 仍加载旧签名/半签名 dylib。dylib 数量少，直接重新 APFS clonefile 成本极低。
    NSString *parent = [dstPath stringByDeletingLastPathComponent];
    if (parent.length > 0 && ![fm fileExistsAtPath:parent]) {
        [fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:nil];
    }
    unlink(dstPath.fileSystemRepresentation);
    if (clonefile(srcPath.fileSystemRepresentation, dstPath.fileSystemRepresentation, 0) == 0) {
        return YES;
    }
    NSError *copyErr = nil;
    if ([fm copyItemAtPath:srcPath toPath:dstPath error:&copyErr]) {
        return YES;
    }
    NSLog(@"[GnoixGuest] ⚠️ [WorkerStage] 复制 Mach-O 失败 (%@ -> %@): %@", srcPath.lastPathComponent, dstPath, copyErr.localizedDescription ?: @"unknown");
    return NO;
}

static BOOL GnoixEnsureSymlink(NSString *targetPath, NSString *linkPath) {
    char buf[PATH_MAX];
    ssize_t n = readlink(linkPath.fileSystemRepresentation, buf, sizeof(buf) - 1);
    if (n > 0) {
        buf[n] = '\0';
        if (strcmp(buf, targetPath.fileSystemRepresentation) == 0) {
            return YES;
        }
    }
    [[NSFileManager defaultManager] removeItemAtPath:linkPath error:nil];
    return symlink(targetPath.fileSystemRepresentation, linkPath.fileSystemRepresentation) == 0;
}

static int64_t GnoixCalculateDirBytesDedup(NSString *dirPath, NSMutableSet<NSString *> *seenInodes) {
    if (dirPath.length == 0) return 0;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *dirURL = [NSURL fileURLWithPath:dirPath isDirectory:YES];
    NSArray<NSURLResourceKey> *keys = @[NSURLIsRegularFileKey, NSURLIsSymbolicLinkKey, NSURLTotalFileAllocatedSizeKey, NSURLFileSizeKey];
    NSDirectoryEnumerator<NSURL *> *enumerator = [fm enumeratorAtURL:dirURL
                                          includingPropertiesForKeys:keys
                                                             options:0
                                                        errorHandler:nil];
    int64_t total = 0;
    for (NSURL *fileURL in enumerator) {
        @autoreleasepool {
            NSDictionary<NSURLResourceKey, id> *vals = [fileURL resourceValuesForKeys:keys error:nil];
            if ([vals[NSURLIsSymbolicLinkKey] boolValue] || ![vals[NSURLIsRegularFileKey] boolValue]) {
                continue;
            }
            struct stat st;
            if (lstat(fileURL.fileSystemRepresentation, &st) != 0) continue;
            NSString *inodeKey = [NSString stringWithFormat:@"%d:%llu", st.st_dev, (unsigned long long)st.st_ino];
            if ([seenInodes containsObject:inodeKey]) continue;
            [seenInodes addObject:inodeKey];
            NSNumber *allocNum = vals[NSURLTotalFileAllocatedSizeKey];
            if (allocNum) {
                total += allocNum.longLongValue;
            } else if (st.st_blocks > 0) {
                total += (int64_t)st.st_blocks * 512;
            } else {
                total += [vals[NSURLFileSizeKey] longLongValue];
            }
        }
    }
    return total;
}

static void GnoixReportLPContainerStorageAsync(NSString *lcHomePath, BOOL isHeadlessWorker) {
    const char *lpHomeC = getenv("LP_HOME_PATH");
    if (!lpHomeC || lpHomeC[0] == '\0') return;
    NSString *lpHome = [NSString stringWithUTF8String:lpHomeC];
    NSString *hostHome = [lcHomePath isKindOfClass:[NSString class]] ? [lcHomePath copy] : nil;

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        @autoreleasepool {
            NSFileManager *fm = [NSFileManager defaultManager];
            NSMutableArray<NSString *> *reportDirs = [NSMutableArray array];
            if (hostHome.length > 0) {
                [reportDirs addObject:[hostHome stringByAppendingPathComponent:@"Documents/.gnoix_ext_storage"]];
            }

            // 按宿主清理标记清空 LiveProcess 扩展缓存
            if (hostHome.length > 0) {
                NSString *flagPath = [[hostHome stringByAppendingPathComponent:@"Documents/.gnoix_ext_storage"]
                                      stringByAppendingPathComponent:@"clean_liveprocess.flag"];
                if ([fm fileExistsAtPath:flagPath]) {
                    NSArray<NSString *> *cacheRelPaths = isHeadlessWorker
                        ? @[@"Library/Caches", @"tmp"]
                        : @[@"Library/Caches", @"tmp", @"Documents/GnoixWorkerStage"];
                    for (NSString *rel in cacheRelPaths) {
                        NSString *dir = [lpHome stringByAppendingPathComponent:rel];
                        NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:dir error:nil];
                        for (NSString *name in entries) {
                            [fm removeItemAtPath:[dir stringByAppendingPathComponent:name] error:nil];
                        }
                    }
                    [fm removeItemAtPath:flagPath error:nil];
                }
            }

            NSMutableSet<NSString *> *seen = [NSMutableSet set];
            int64_t totalBytes = GnoixCalculateDirBytesDedup(lpHome, seen);
            NSMutableSet<NSString *> *cacheSeen = [NSMutableSet set];
            int64_t cacheBytes = GnoixCalculateDirBytesDedup([lpHome stringByAppendingPathComponent:@"Library/Caches"], cacheSeen)
                + GnoixCalculateDirBytesDedup([lpHome stringByAppendingPathComponent:@"tmp"], cacheSeen);

            NSDictionary *payload = @{
                @"id": @"liveprocess",
                @"name": @"LiveProcess 多任务扩展",
                @"bytes": @(totalBytes),
                @"cacheBytes": @(cacheBytes),
                @"updatedAt": @((long long)([[NSDate date] timeIntervalSince1970]))
            };
            NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
            if (!jsonData) return;

            for (NSString *dir in reportDirs) {
                [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
                [jsonData writeToFile:[dir stringByAppendingPathComponent:@"liveprocess.json"] atomically:YES];
            }
        }
    });
}

/// iOS Seatbelt 只允许 App Extension 对自身容器 (LP_HOME_PATH/Documents) 内的 Mach-O 执行 mmap(PROT_EXEC)。
/// 将需要 dlopen 的 dylib（以及 HotSpot21 目录下的所有 .dylib）APFS clonefile 零拷贝暂存到 LP 容器内，
/// 对非可执行大文件（如 94MB lib/modules）建立符号链接以避免双倍磁盘占用。
static NSString *GnoixWorkerStageDylibIntoLPContainer(NSString *dylibPath, NSString *statusPath, NSString **outStagedHotSpotDir) {
    if (outStagedHotSpotDir) *outStagedHotSpotDir = nil;
    const char *lpHomeC = getenv("LP_HOME_PATH");
    if (!lpHomeC || lpHomeC[0] == '\0' || dylibPath.length == 0) {
        return dylibPath;
    }
    NSString *lpDocs = [[NSString stringWithUTF8String:lpHomeC] stringByAppendingPathComponent:@"Documents"];
    NSString *stageRoot = [lpDocs stringByAppendingPathComponent:@"GnoixWorkerStage"];
    NSFileManager *fm = [NSFileManager defaultManager];

    NSString *parentDir = [dylibPath stringByDeletingLastPathComponent];
    if ([parentDir.lastPathComponent isEqualToString:@"HotSpot21"]) {
        NSString *stagedHS = [stageRoot stringByAppendingPathComponent:@"HotSpot21"];
        NSString *stagedLib = [stagedHS stringByAppendingPathComponent:@"lib"];
        NSString *stagedServer = [stagedLib stringByAppendingPathComponent:@"server"];
        [fm createDirectoryAtPath:stagedServer withIntermediateDirectories:YES attributes:nil error:nil];

        // 1. 暂存 HotSpot21 根目录下所有条目（dylib 走 clonefile/copy，数据目录/文件走 symlink）
        NSArray<NSString *> *topEntries = [fm contentsOfDirectoryAtPath:parentDir error:nil];
        for (NSString *name in topEntries) {
            if ([name isEqualToString:@"lib"]) continue;
            NSString *src = [parentDir stringByAppendingPathComponent:name];
            NSString *dst = [stagedHS stringByAppendingPathComponent:name];
            if ([name hasSuffix:@".dylib"]) {
                if (!GnoixStageMachOFile(src, dst)) {
                    GnoixWorkerAppendStatus(statusPath, [NSString stringWithFormat:@"stage_failed:%@", name]);
                    return nil;
                }
            } else {
                GnoixEnsureSymlink(src, dst);
            }
        }

        // 2. 暂存 HotSpot21/lib 下所有条目（*.dylib 走 clonefile/copy，94MB modules 等走 symlink）
        NSString *srcLib = [parentDir stringByAppendingPathComponent:@"lib"];
        NSArray<NSString *> *libEntries = [fm contentsOfDirectoryAtPath:srcLib error:nil];
        for (NSString *name in libEntries) {
            if ([name isEqualToString:@"server"]) continue;
            NSString *src = [srcLib stringByAppendingPathComponent:name];
            NSString *dst = [stagedLib stringByAppendingPathComponent:name];
            if ([name hasSuffix:@".dylib"]) {
                if (!GnoixStageMachOFile(src, dst)) {
                    GnoixWorkerAppendStatus(statusPath, [NSString stringWithFormat:@"stage_failed:lib/%@", name]);
                    return nil;
                }
            } else {
                GnoixEnsureSymlink(src, dst);
            }
        }

        // 3. 暂存 HotSpot21/lib/server 下所有条目（libjvm.dylib 等）
        NSString *srcServer = [srcLib stringByAppendingPathComponent:@"server"];
        NSArray<NSString *> *serverEntries = [fm contentsOfDirectoryAtPath:srcServer error:nil];
        for (NSString *name in serverEntries) {
            NSString *src = [srcServer stringByAppendingPathComponent:name];
            NSString *dst = [stagedServer stringByAppendingPathComponent:name];
            if ([name hasSuffix:@".dylib"]) {
                if (!GnoixStageMachOFile(src, dst)) {
                    GnoixWorkerAppendStatus(statusPath, [NSString stringWithFormat:@"stage_failed:lib/server/%@", name]);
                    return nil;
                }
            } else {
                GnoixEnsureSymlink(src, dst);
            }
        }

        if (outStagedHotSpotDir) *outStagedHotSpotDir = stagedHS;
        return [stagedHS stringByAppendingPathComponent:dylibPath.lastPathComponent];
    }

    NSString *singleDir = [stageRoot stringByAppendingPathComponent:@"Single"];
    [fm createDirectoryAtPath:singleDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *dstSingle = [singleDir stringByAppendingPathComponent:dylibPath.lastPathComponent];
    if (!GnoixStageMachOFile(dylibPath, dstSingle)) {
        GnoixWorkerAppendStatus(statusPath, [NSString stringWithFormat:@"stage_failed:%@", dylibPath.lastPathComponent]);
        return nil;
    }
    return dstSingle;
}

static void GnoixWorkerAppendStatus(NSString *statusPath, NSString *stage) {
    if (!stage) return;
    GnoixGuestBootLog(@"[WorkerStage] %@", stage);
    if (![statusPath isKindOfClass:[NSString class]] || statusPath.length == 0) return;
    NSString *line = [NSString stringWithFormat:@"[%.3f] %@\n", [[NSDate date] timeIntervalSince1970], stage];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;
    int fd = open(statusPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        write(fd, data.bytes, data.length);
        close(fd);
    }
}

extern void litehook_rebind_symbol(const void *targetHeader, void *replacee, void *replacement, bool (*exceptionFilter)(const void *header));

// MARK: - 客态 Keychain 命名空间隔离（同步安装 + 宿主防误删 + 返回值剥离后缀）
static NSString *gGnoixKCContainerUUID = nil;
static OSStatus (*gOrigSecItemAdd)(CFDictionaryRef, CFTypeRef *) = NULL;
static OSStatus (*gOrigSecItemCopyMatching)(CFDictionaryRef, CFTypeRef *) = NULL;
static OSStatus (*gOrigSecItemUpdate)(CFDictionaryRef, CFDictionaryRef) = NULL;
static OSStatus (*gOrigSecItemDelete)(CFDictionaryRef) = NULL;

// litehook exceptionFilter 语义（见 litehook.c）：返回 true = 允许对该镜像 rebind，false = 跳过。
// 宿主/LC 自身镜像必须返回 false 跳过（避免宿主自己的 Keychain 被命名空间化）；
// 客态 App 主镜像及其 Frameworks/Tweaks 返回 true 才会命中 SecItem* 钩子。
static bool GnoixKCExceptionFilter(const void *header) {
    if (!header) return false;
    Dl_info info;
    if (dladdr(header, &info) && info.dli_fname) {
        if (strstr(info.dli_fname, "LiveContainerShared") != NULL ||
            strstr(info.dli_fname, "LiveProcess") != NULL ||
            strstr(info.dli_fname, "/Gnoix.app/") != NULL) {
            return false;
        }
    }
    return true;
}

static NSString *GnoixKCSuffix(void) {
    return [NSString stringWithFormat:@".gnoix.%@", gGnoixKCContainerUUID ?: @""];
}

static NSArray *GnoixKCStringAttrKeys(void) {
    return @[
        (__bridge id)kSecAttrService,
        (__bridge id)kSecAttrAccount,
        (__bridge id)kSecAttrLabel,
        (__bridge id)kSecAttrServer
    ];
}

static BOOL GnoixKCIsNonPasswordClass(NSDictionary *dict) {
    id cls = dict[(__bridge id)kSecClass];
    if (!cls) return NO;
    return [cls isEqual:(__bridge id)kSecClassKey] ||
           [cls isEqual:(__bridge id)kSecClassCertificate] ||
           [cls isEqual:(__bridge id)kSecClassIdentity];
}

static NSMutableDictionary *GnoixKCNamespaceDict(NSDictionary *inDict, BOOL injectAlis, BOOL *didNamespaceOut) {
    NSMutableDictionary *d = inDict ? [inDict mutableCopy] : [NSMutableDictionary dictionary];
    BOOL didNamespace = NO;
    if (gGnoixKCContainerUUID.length == 0) {
        if (didNamespaceOut) *didNamespaceOut = NO;
        return d;
    }
    NSString *suffix = GnoixKCSuffix();
    for (id key in GnoixKCStringAttrKeys()) {
        id v = d[key];
        if ([v isKindOfClass:[NSString class]]) {
            didNamespace = YES;
            if (![(NSString *)v hasSuffix:suffix]) {
                d[key] = [(NSString *)v stringByAppendingString:suffix];
            }
        }
    }
    id tagKey = (__bridge id)kSecAttrApplicationTag;
    id tagVal = d[tagKey];
    if ([tagVal isKindOfClass:[NSString class]]) {
        didNamespace = YES;
        if (![(NSString *)tagVal hasSuffix:suffix]) {
            d[tagKey] = [(NSString *)tagVal stringByAppendingString:suffix];
        }
    } else if ([tagVal isKindOfClass:[NSData class]]) {
        didNamespace = YES;
        NSData *suffixData = [suffix dataUsingEncoding:NSUTF8StringEncoding];
        NSData *dataVal = (NSData *)tagVal;
        BOOL hasSuffix = (suffixData.length > 0 && dataVal.length >= suffixData.length &&
                          memcmp((const uint8_t *)dataVal.bytes + (dataVal.length - suffixData.length),
                                 suffixData.bytes, suffixData.length) == 0);
        if (!hasSuffix && suffixData.length > 0) {
            NSMutableData *combined = [dataVal mutableCopy];
            [combined appendData:suffixData];
            d[tagKey] = combined;
        }
    }
    if (injectAlis && !GnoixKCIsNonPasswordClass(d) && d[(__bridge id)kSecValuePersistentRef] == nil && d[@"alis"] == nil) {
        d[@"alis"] = gGnoixKCContainerUUID;
    }
    if (didNamespaceOut) *didNamespaceOut = didNamespace;
    return d;
}

static id GnoixKCStripResultObject(id obj) {
    if (!obj || gGnoixKCContainerUUID.length == 0) return obj;
    NSString *suffix = GnoixKCSuffix();
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *d = [(NSDictionary *)obj mutableCopy];
        for (id key in GnoixKCStringAttrKeys()) {
            id v = d[key];
            if ([v isKindOfClass:[NSString class]] && [(NSString *)v hasSuffix:suffix]) {
                NSString *s = (NSString *)v;
                d[key] = [s substringToIndex:s.length - suffix.length];
            }
        }
        id tagKey = (__bridge id)kSecAttrApplicationTag;
        id tagVal = d[tagKey];
        if ([tagVal isKindOfClass:[NSString class]] && [(NSString *)tagVal hasSuffix:suffix]) {
            NSString *s = (NSString *)tagVal;
            d[tagKey] = [s substringToIndex:s.length - suffix.length];
        } else if ([tagVal isKindOfClass:[NSData class]]) {
            NSData *suffixData = [suffix dataUsingEncoding:NSUTF8StringEncoding];
            NSData *dataVal = (NSData *)tagVal;
            if (suffixData.length > 0 && dataVal.length >= suffixData.length &&
                memcmp((const uint8_t *)dataVal.bytes + (dataVal.length - suffixData.length),
                       suffixData.bytes, suffixData.length) == 0) {
                d[tagKey] = [dataVal subdataWithRange:NSMakeRange(0, dataVal.length - suffixData.length)];
            }
        }
        return d;
    }
    if ([obj isKindOfClass:[NSArray class]]) {
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:[(NSArray *)obj count]];
        for (id item in (NSArray *)obj) {
            id cleaned = GnoixKCStripResultObject(item);
            if (cleaned) [arr addObject:cleaned];
        }
        return arr;
    }
    return obj;
}

static OSStatus GnoixHookSecItemAdd(CFDictionaryRef attrs, CFTypeRef *result) {
    NSMutableDictionary *mapped = GnoixKCNamespaceDict((__bridge NSDictionary *)attrs, YES, NULL);
    return gOrigSecItemAdd((__bridge CFDictionaryRef)mapped, result);
}

static OSStatus GnoixHookSecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    BOOL didNS = NO;
    // 有属性键时靠后缀命名空间匹配（避免旧条目匹配不到或 kSecClassKey 报 errSecParam）；
    // 无任何属性键的通配查询对密码类补 alis 限定本容器。
    NSMutableDictionary *mapped = GnoixKCNamespaceDict((__bridge NSDictionary *)query, NO, &didNS);
    if (!didNS && mapped[(__bridge id)kSecValuePersistentRef] == nil &&
        mapped[@"alis"] == nil && !GnoixKCIsNonPasswordClass(mapped)) {
        mapped[@"alis"] = gGnoixKCContainerUUID;
    }
    OSStatus status = gOrigSecItemCopyMatching((__bridge CFDictionaryRef)mapped, result);
    if (status == errSecSuccess && result && *result) {
        id obj = CFBridgingRelease(*result);
        id cleaned = GnoixKCStripResultObject(obj);
        *result = (__bridge_retained CFTypeRef)cleaned;
    }
    return status;
}

static OSStatus GnoixHookSecItemUpdate(CFDictionaryRef query, CFDictionaryRef attrsToUpdate) {
    BOOL didNS = NO;
    NSMutableDictionary *mappedQuery = GnoixKCNamespaceDict((__bridge NSDictionary *)query, NO, &didNS);
    if (!didNS && mappedQuery[(__bridge id)kSecValuePersistentRef] == nil &&
        mappedQuery[@"alis"] == nil && !GnoixKCIsNonPasswordClass(mappedQuery)) {
        mappedQuery[@"alis"] = gGnoixKCContainerUUID;
    }
    NSMutableDictionary *mappedAttrs = GnoixKCNamespaceDict((__bridge NSDictionary *)attrsToUpdate, NO, NULL);
    return gOrigSecItemUpdate((__bridge CFDictionaryRef)mappedQuery, (__bridge CFDictionaryRef)mappedAttrs);
}

static OSStatus GnoixHookSecItemDelete(CFDictionaryRef query) {
    BOOL didNS = NO;
    NSMutableDictionary *mapped = GnoixKCNamespaceDict((__bridge NSDictionary *)query, NO, &didNS);
    if (!didNS && mapped[(__bridge id)kSecValuePersistentRef] == nil && mapped[@"alis"] == nil) {
        // 拦截针对 Key / Certificate / Identity 的无条件通配删除，防止误清宿主或其它容器
        if (GnoixKCIsNonPasswordClass(mapped)) {
            GnoixGuestBootLog(@"🛡️ [Keychain] 已拦截无条件通配删除（非密码类）");
            return errSecItemNotFound;
        }
        mapped[@"alis"] = gGnoixKCContainerUUID;
    }
    return gOrigSecItemDelete((__bridge CFDictionaryRef)mapped);
}

static BOOL GnoixInstallKeychainIsolation(GnoixLitehookRebindSymbolFn rebind, NSString *containerUUID) {
    static BOOL sInstalled = NO;
    if (sInstalled) return YES;
    if (!rebind || ![containerUUID isKindOfClass:[NSString class]] || containerUUID.length == 0) {
        GnoixGuestBootLog(@"⚠️ [Keychain] containerUUID 为空，跳过命名空间隔离安装（客态 Keychain 将不隔离）");
        return NO;
    }
    void *sec = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW);
    if (!sec) {
        GnoixGuestBootLog(@"⚠️ [Keychain] dlopen Security.framework 失败，跳过命名空间隔离");
        return NO;
    }
    gOrigSecItemAdd = (OSStatus (*)(CFDictionaryRef, CFTypeRef *))dlsym(sec, "SecItemAdd");
    gOrigSecItemCopyMatching = (OSStatus (*)(CFDictionaryRef, CFTypeRef *))dlsym(sec, "SecItemCopyMatching");
    gOrigSecItemUpdate = (OSStatus (*)(CFDictionaryRef, CFDictionaryRef))dlsym(sec, "SecItemUpdate");
    gOrigSecItemDelete = (OSStatus (*)(CFDictionaryRef))dlsym(sec, "SecItemDelete");
    if (!gOrigSecItemAdd || !gOrigSecItemCopyMatching || !gOrigSecItemUpdate || !gOrigSecItemDelete) {
        GnoixGuestBootLog(@"⚠️ [Keychain] dlsym SecItem* 符号不全，跳过命名空间隔离");
        return NO;
    }
    gGnoixKCContainerUUID = [containerUUID copy];
    rebind(NULL, (void *)gOrigSecItemAdd, (void *)GnoixHookSecItemAdd, GnoixKCExceptionFilter);
    rebind(NULL, (void *)gOrigSecItemCopyMatching, (void *)GnoixHookSecItemCopyMatching, GnoixKCExceptionFilter);
    rebind(NULL, (void *)gOrigSecItemUpdate, (void *)GnoixHookSecItemUpdate, GnoixKCExceptionFilter);
    rebind(NULL, (void *)gOrigSecItemDelete, (void *)GnoixHookSecItemDelete, GnoixKCExceptionFilter);
    sInstalled = YES;
    GnoixGuestBootLog(@"🔐 [Keychain] 命名空间隔离已同步安装 container=%@", gGnoixKCContainerUUID);
    return YES;
}

int LiveProcessMain(int argc, char *argv[]) {
    BOOL syncGuardOK = gnoix_guest_install_dispatch_sync_guard((GnoixLitehookRebindSymbolFn)litehook_rebind_symbol);
    NSString *extBuild = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?";
    GnoixGuestBootLog(@"🛡️ 主队列同步派发兼容保护: %@ (build=%@, pid=%d)", syncGuardOK ? @"已通过 litehook 安装" : @"安装失败(缺少 litehook)", extBuild, getpid());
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

    // 1.9 单开内置 TXM / JIT 辅助调试器模式（零额外扩展 Target，复用 LiveProcess.appex 附加回宿主 PID）
    if ([appInfo[@"GnoixTXMHelperMode"] boolValue]) {
        if ([lcHomePath isKindOfClass:[NSString class]] && lcHomePath.length > 0) {
            NSString *txmCrashPath = [[lcHomePath stringByAppendingPathComponent:@"Documents"]
                                      stringByAppendingPathComponent:@"GnoixTXMHelperCrash.txt"];
            lp_install_crash_handler(txmCrashPath);
        }

        NSString *txmStatusPath = [appInfo[@"txmStatusPath"] isKindOfClass:[NSString class]]
            ? appInfo[@"txmStatusPath"]
            : nil;
        pid_t targetPID = (pid_t)[appInfo[@"txmTargetPID"] intValue];
        BOOL requiresResident = [appInfo[@"txmRequiresResident"] boolValue];
        NSData *pairingData = [appInfo[@"txmPairingJSONData"] isKindOfClass:[NSData class]]
            ? appInfo[@"txmPairingJSONData"]
            : nil;

        static NSMutableArray<NSURL *> *sTXMRetainedURLs = nil;
        sTXMRetainedURLs = [NSMutableArray array];
        NSArray *workerBookmarks = appInfo[@"workerBookmarks"];
        NSUInteger totalBookmarks = 0;
        NSUInteger okBookmarks = 0;
        if ([workerBookmarks isKindOfClass:[NSArray class]]) {
            for (NSData *bm in workerBookmarks) {
                if (![bm isKindOfClass:[NSData class]]) continue;
                totalBookmarks++;
                BOOL isStale = NO;
                NSError *bmErr = nil;
                NSURL *url = [NSURL URLByResolvingBookmarkData:bm
                                                       options:0
                                                 relativeToURL:nil
                                           bookmarkDataIsStale:&isStale
                                                         error:&bmErr];
                if (url) {
                    if ([url startAccessingSecurityScopedResource]) {
                        okBookmarks++;
                    }
                    [sTXMRetainedURLs addObject:url];
                } else {
                    NSLog(@"[GnoixGuest] ⚠️ [TXMHelper] 解析书签失败: %@", bmErr.localizedDescription ?: @"unknown");
                }
            }
        }

        GnoixWorkerAppendStatus(txmStatusPath, [NSString stringWithFormat:@"helper_entered:pid=%d,target=%d,resident=%d,bookmarks=%lu/%lu",
                                                getpid(), (int)targetPID, requiresResident ? 1 : 0,
                                                (unsigned long)okBookmarks, (unsigned long)totalBookmarks]);

        if (targetPID <= 0 || targetPID == getpid() || pairingData.length == 0) {
            GnoixWorkerAppendStatus(txmStatusPath, @"txm_failed:invalid_args");
            usleep(100000);
            _exit(2);
        }

        NSURL *hostAppURL = [[[NSBundle mainBundle].bundleURL URLByDeletingLastPathComponent] URLByDeletingLastPathComponent];
        NSString *hostUIPath = [hostAppURL.path stringByAppendingPathComponent:@"Frameworks/GnoixHostUI.framework/GnoixHostUI"];
        void *hostUIHandle = dlopen(hostUIPath.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
        if (!hostUIHandle) {
            hostUIHandle = dlopen("@rpath/GnoixHostUI.framework/GnoixHostUI", RTLD_NOW | RTLD_GLOBAL);
        }
        if (!hostUIHandle) {
            const char *dlErr = dlerror();
            GnoixWorkerAppendStatus(txmStatusPath, [NSString stringWithFormat:@"txm_failed:dlopen_hostui:%s", dlErr ?: "unknown"]);
            usleep(100000);
            _exit(3);
        }

        Class entryCls = NSClassFromString(@"GnoixTXMHelperEntry");
        SEL startSel = NSSelectorFromString(@"startWithTargetPID:requiresResident:pairingJSONData:statusPath:");
        if (!entryCls || ![entryCls respondsToSelector:startSel]) {
            GnoixWorkerAppendStatus(txmStatusPath, @"txm_failed:missing_entry_class");
            usleep(100000);
            _exit(4);
        }

        GnoixWorkerAppendStatus(txmStatusPath, @"hostui_loaded");
        void (*startFn)(id, SEL, pid_t, BOOL, NSData *, NSString *) =
            (void (*)(id, SEL, pid_t, BOOL, NSData *, NSString *))objc_msgSend;
        startFn(entryCls, startSel, targetPID, requiresResident, pairingData, txmStatusPath);

        CFRunLoopRun();
        return 0;
    }

    // 2.0 通用无界面后台插件子进程模式（不加载客态 App UI，支持可选端内真 JIT + TXM）
    if ([appInfo[@"GnoixHeadlessWorkerMode"] boolValue]) {
        if ([lcHomePath isKindOfClass:[NSString class]] && lcHomePath.length > 0) {
            NSString *workerCrashPath = [[lcHomePath stringByAppendingPathComponent:@"Documents"]
                                         stringByAppendingPathComponent:@"GnoixWorkerCrash.txt"];
            lp_install_crash_handler(workerCrashPath);
        }

        NSString *workerStatusPath = [appInfo[@"workerStatusPath"] isKindOfClass:[NSString class]]
            ? appInfo[@"workerStatusPath"]
            : nil;

        static NSMutableArray<NSURL *> *sWorkerRetainedURLs = nil;
        sWorkerRetainedURLs = [NSMutableArray array];
        NSArray *workerBookmarks = appInfo[@"workerBookmarks"];
        NSUInteger totalBookmarks = 0;
        NSUInteger okBookmarks = 0;
        if ([workerBookmarks isKindOfClass:[NSArray class]]) {
            for (NSData *bm in workerBookmarks) {
                if (![bm isKindOfClass:[NSData class]]) continue;
                totalBookmarks++;
                BOOL isStale = NO;
                NSError *bmErr = nil;
                // 与多任务主链路保持一致使用 options:0，避免 iOS 26/27 下 WithoutUI 触发书签解析失败
                NSURL *url = [NSURL URLByResolvingBookmarkData:bm
                                                       options:0
                                                 relativeToURL:nil
                                           bookmarkDataIsStale:&isStale
                                                         error:&bmErr];
                if (url) {
                    if ([url startAccessingSecurityScopedResource]) {
                        okBookmarks++;
                    }
                    [sWorkerRetainedURLs addObject:url];
                } else {
                    NSLog(@"[GnoixGuest] ⚠️ [Worker] 解析书签失败: %@", bmErr.localizedDescription ?: @"unknown");
                }
            }
        }

        GnoixWorkerAppendStatus(workerStatusPath, [NSString stringWithFormat:@"liveprocess_entered:pid=%d", getpid()]);
        GnoixWorkerAppendStatus(workerStatusPath, [NSString stringWithFormat:@"bookmarks_ok:%lu/%lu", (unsigned long)okBookmarks, (unsigned long)totalBookmarks]);
        GnoixReportLPContainerStorageAsync(lcHomePath, YES);

        BOOL hasTXM = [appInfo[@"GnoixHasTXM"] boolValue];
        g_lpHasTXM = hasTXM;
        setenv("XNU_HAS_TXM", hasTXM ? "1" : "0", 1);

        NSString *abortPath = [appInfo[@"jitAbortPath"] isKindOfClass:[NSString class]] ? appInfo[@"jitAbortPath"] : nil;
        if ([appInfo[@"GnoixWaitForJIT"] boolValue] && !GnoixGuestIsJITEnabled()) {
            GnoixWorkerAppendStatus(workerStatusPath, @"waiting_jit");
            GnoixGuestBootLog(@"⚡️ [WorkerJIT] 等待宿主挂载 debug_proxy / TXM 调试器 (pid=%d, hasTXM=%d)...", getpid(), hasTXM);
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:60.0];
            BOOL aborted = NO;
            while (!GnoixGuestIsJITEnabled() && [deadline timeIntervalSinceNow] > 0) {
                if (abortPath && abortPath.length > 0 && access(abortPath.fileSystemRepresentation, F_OK) == 0) {
                    aborted = YES;
                    break;
                }
                usleep(25000);
            }
            if (GnoixGuestIsJITEnabled()) {
                GnoixWorkerAppendStatus(workerStatusPath, @"jit_ready");
                GnoixGuestBootLog(@"✅ [WorkerJIT] JIT 挂载就绪 (pid=%d, CS_DEBUGGED=1, hasTXM=%d)", getpid(), hasTXM);
            } else if (aborted) {
                GnoixWorkerAppendStatus(workerStatusPath, @"jit_aborted");
                GnoixGuestBootLog(@"⚠️ [WorkerJIT] 收到宿主挂载失败信号，以 jitEnabled=0 通知 Worker");
            } else {
                GnoixWorkerAppendStatus(workerStatusPath, @"jit_wait_timeout");
                GnoixGuestBootLog(@"⚠️ [WorkerJIT] 等待宿主 JIT 挂载超时 (60s)，以 jitEnabled=0 通知 Worker");
            }
        }

        NSString *dylibPath = [appInfo[@"workerDylibPath"] isKindOfClass:[NSString class]] ? appInfo[@"workerDylibPath"] : nil;
        NSString *entrySym = [appInfo[@"workerEntrySymbol"] isKindOfClass:[NSString class]] ? appInfo[@"workerEntrySymbol"] : nil;
        NSString *configJSON = [appInfo[@"workerConfigJSON"] isKindOfClass:[NSString class]] ? appInfo[@"workerConfigJSON"] : @"{}";
        if (dylibPath.length == 0 || entrySym.length == 0) {
            GnoixWorkerAppendStatus(workerStatusPath, @"missing_dylib_or_entry");
            GnoixGuestBootLog(@"❌ [Worker] 缺少 workerDylibPath 或 workerEntrySymbol");
            _exit(2);
        }
        NSString *stagedHotSpotDir = nil;
        NSString *stagedDylibPath = GnoixWorkerStageDylibIntoLPContainer(dylibPath, workerStatusPath, &stagedHotSpotDir);
        if (stagedDylibPath.length == 0) {
            GnoixWorkerAppendStatus(workerStatusPath, @"stage_failed");
            GnoixGuestBootLog(@"❌ [Worker] 暂存 dylib 到 LP 容器失败: %@", dylibPath);
            _exit(5);
        }
        if (stagedHotSpotDir.length > 0) {
            setenv("GNOIX_WORKER_HOTSPOT_DIR", stagedHotSpotDir.fileSystemRepresentation, 1);
        }
        GnoixWorkerAppendStatus(workerStatusPath, [NSString stringWithFormat:@"stage_ok:%@", stagedDylibPath.lastPathComponent]);
        GnoixWorkerAppendStatus(workerStatusPath, [NSString stringWithFormat:@"dlopen_begin:%@", stagedDylibPath.lastPathComponent]);
        void *handle = dlopen(stagedDylibPath.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
        if (!handle) {
            const char *dlErr = dlerror();
            NSString *errMsg = dlErr ? @(dlErr) : @"unknown";
            GnoixWorkerAppendStatus(workerStatusPath, [NSString stringWithFormat:@"dlopen_failed:%@", errMsg]);
            GnoixGuestBootLog(@"❌ [Worker] dlopen 失败: %@", errMsg);
            _exit(3);
        }
        typedef int (*GnoixWorkerEntryFn)(const char *configJSON, int jitEnabled, int hasTXM);
        GnoixWorkerEntryFn entry = (GnoixWorkerEntryFn)dlsym(handle, entrySym.UTF8String);
        if (!entry) {
            GnoixWorkerAppendStatus(workerStatusPath, [NSString stringWithFormat:@"dlsym_failed:%@", entrySym]);
            GnoixGuestBootLog(@"❌ [Worker] dlsym 找不到入口符号: %@", entrySym);
            _exit(4);
        }
        int jitReady = GnoixGuestIsJITEnabled() ? 1 : 0;
        GnoixWorkerAppendStatus(workerStatusPath, [NSString stringWithFormat:@"entry_begin:jit=%d,txm=%d", jitReady, hasTXM ? 1 : 0]);
        int rc = entry(configJSON.UTF8String ?: "{}", jitReady, hasTXM ? 1 : 0);
        GnoixWorkerAppendStatus(workerStatusPath, [NSString stringWithFormat:@"entry_exit:%d", rc]);
        GnoixGuestBootLog(@"🏁 [Worker] 入口函数返回 %d", rc);
        _exit(rc);
    }

    GnoixGuestBootLog(@"环境变量就绪 LC_HOME_PATH=%@", lcHomePath);
    if ([lcHomePath isKindOfClass:[NSString class]] && lcHomePath.length > 0) {
        NSString *lpCrashPath = [[lcHomePath stringByAppendingPathComponent:@"Documents"] stringByAppendingPathComponent:@"GnoixLiveProcessCrash.txt"];
        lp_install_crash_handler(lpCrashPath);
        NSArray<NSString *> *tweakEntries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[lcHomePath stringByAppendingPathComponent:@"Documents/Tweaks"] error:nil];
        GnoixGuestBootLog(@"🧪 多任务 Tweaks 目录条目数=%lu [%@]", (unsigned long)tweakEntries.count, [tweakEntries componentsJoinedByString:@","]);
    }

    // 2.1 注册客态静态快照响应（宿主卡片切换器打开时按会话点名请求）
    GnoixSnapshotInstallResponder(appInfo, lcHomePath);

    // 2.2 多任务客态插件加载（官方 TweakLoader 在 dontInjectTweakLoader=YES 时会跳过）
    GnoixGuestInstallTweakLoader(appInfo);

    // 3. 写入官方标准启动凭据至宿主域 defaults，并把 lcSharedDefaults / certificatePassword 固定到该对象。
    //    原因：NUDGuestHooksInit 会替换 [NSUserDefaults standardUserDefaults] 为客态域；
    //    若 lcSharedDefaults 动态返回 standardUserDefaults 或无 App Group 时落到空 suite，
    //    官方 LCSharedUtils.certificatePassword 会读不到密码，iOS 26+ 误报 "JITLess mode is required since iOS 26"。
    static NSUserDefaults *gLPHostDefaults = nil;
    if (!gLPHostDefaults) {
        gLPHostDefaults = [NSUserDefaults standardUserDefaults];
    }
    NSUserDefaults *lcUserDefaults = gLPHostDefaults;
    if (appInfo[@"hostUrlScheme"])         [lcUserDefaults setObject:appInfo[@"hostUrlScheme"] forKey:@"hostUrlScheme"];
    if (appInfo[@"launchAppUrlScheme"])    [lcUserDefaults setObject:appInfo[@"launchAppUrlScheme"] forKey:@"launchAppUrlScheme"];
    if (appInfo[@"selected"])              [lcUserDefaults setObject:appInfo[@"selected"] forKey:@"selected"];
    if (appInfo[@"selectedContainer"])     [lcUserDefaults setObject:appInfo[@"selectedContainer"] forKey:@"selectedContainer"];
    if (appInfo[@"LCCertificateData"])     [lcUserDefaults setObject:appInfo[@"LCCertificateData"] forKey:@"LCCertificateData"];
    // 密码绝不落盘至 plist，仅通过内存快照注入 LCSharedUtils.certificatePassword hook，顺手清理历史残留
    [lcUserDefaults removeObjectForKey:@"LCCertificatePassword"];
    if (appInfo[@"LCIgnoreJITOnLaunch"])   [lcUserDefaults setObject:appInfo[@"LCIgnoreJITOnLaunch"] forKey:@"LCIgnoreJITOnLaunch"];
    [lcUserDefaults synchronize];

    SEL sharedDefaultsSel = sel_registerName("lcSharedDefaults");
    Method sharedDefaultsMethod = class_getClassMethod([NSUserDefaults class], sharedDefaultsSel);
    if (sharedDefaultsMethod) {
        method_setImplementation(sharedDefaultsMethod, imp_implementationWithBlock(^NSUserDefaults *(id self) {
            return gLPHostDefaults;
        }));
    }
    NSData *lpSnapshotCertData = appInfo[@"LCCertificateData"] ?: [gLPHostDefaults dataForKey:@"LCCertificateData"];
    NSString *lpRawCertPass = appInfo[@"LCCertificatePassword"];
    NSString *lpSnapshotCertPassword = (lpSnapshotCertData.length > 0)
        ? [(lpRawCertPass ?: @"") copy]
        : (lpRawCertPass.length > 0 ? [lpRawCertPass copy] : nil);
    Class certSharedUtilsCls = objc_lookUpClass("LCSharedUtils");
    if (certSharedUtilsCls) {
        Method certPassMethod = class_getClassMethod(certSharedUtilsCls, sel_registerName("certificatePassword"));
        if (certPassMethod) {
            method_setImplementation(certPassMethod, imp_implementationWithBlock(^NSString *(id self) {
                (void)self;
                return lpSnapshotCertPassword;
            }));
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
    GnoixReportLPContainerStorageAsync(lcHomePath, NO);

    // 4.5 安装多任务客态转屏请求桥接（必须在 LiveContainerMain 启动客态 UI 前完成）
    gnoix_guest_install_orientation_hooks(appInfo, lcHomePath);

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
        // 首次运行可能触发宿主自动下载并挂载 DDI（约 20MB），放宽到 60s；失败时宿主会写 abort 标记立即中止
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:60.0];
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
            GnoixGuestBootLog(@"⚠️ [多任务JIT] 等待宿主 JIT 挂载超时 (60s)，继续启动客态应用");
        }
    }

    // 5.8 同步安装 Keychain 命名空间隔离（必须在进入 LiveContainerMain 前完成，杜绝启动竞态与串号）
    NSString *kcContainerUUID = ([appInfo[@"selectedContainer"] isKindOfClass:[NSString class]] && [appInfo[@"selectedContainer"] length] > 0)
        ? appInfo[@"selectedContainer"]
        : ([appInfo[@"LCDataUUID"] isKindOfClass:[NSString class]] ? appInfo[@"LCDataUUID"] : nil);
    GnoixInstallKeychainIsolation((GnoixLitehookRebindSymbolFn)litehook_rebind_symbol, kcContainerUUID);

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
