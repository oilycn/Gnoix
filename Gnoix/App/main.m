#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <sys/stat.h>
#import <unistd.h>
#import <fcntl.h>
#import <stdio.h>
#import <string.h>
#import <time.h>
#import <limits.h>
#import <mach-o/dyld.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <execinfo.h>
#import <signal.h>

extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

static BOOL gnoix_isJITEnabled(void) {
    uint32_t flags = 0;
    if (csops(getpid(), 0 /* CS_OPS_STATUS */, &flags, sizeof(flags)) != 0) {
        return NO;
    }
    return (flags & 0x10000000 /* CS_DEBUGGED */) != 0;
}

typedef struct __SecTask *GnoixSecTaskRef;
extern GnoixSecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(GnoixSecTaskRef task, CFStringRef entitlement, CFErrorRef *error);

static NSString *g_hostBootLogPath = nil;
static NSString *g_hostBundlePathForGuest = nil;
static NSString *g_globalTweaksFolderForGuest = nil;
static NSDictionary *g_guestLCInfoForGuest = nil;
static BOOL g_guestUIKitHooksArmed = NO;
static BOOL g_singleTaskSwitcherEnabled = YES;
static void writeBootLog(NSString *format, ...);

static NSMutableArray<NSDictionary<NSString *, NSString *> *> *g_singleTaskTweakReport = nil;

static void gnoix_recordSingleTaskTweak(NSString *name, BOOL ok, NSString *errMsg) {
    if (!g_singleTaskTweakReport) g_singleTaskTweakReport = [NSMutableArray array];
    [g_singleTaskTweakReport addObject:@{
        @"name": name ?: @"unknown",
        @"status": ok ? @"ok" : @"failed",
        @"error": errMsg ?: @""
    }];
}

static void gnoix_loadSingleTweakFallback(NSString *path) {
    if (path.length == 0) return;
    NSString *name = path.lastPathComponent;
    if ([name isEqualToString:@"TweakLoader.dylib"] ||
        [name isEqualToString:@"GnoixTweakLoader.dylib"] ||
        [name isEqualToString:@"CydiaSubstrate.framework"] ||
        [name hasSuffix:@".disabled"]) {
        return;
    }
    if (@available(iOS 26.0, *)) {
        if ([name containsString:@"左滑返回"]) {
            gnoix_recordSingleTaskTweak(name, NO, @"已自动跳过：与当前 iOS 版本不兼容");
            return;
        }
    }
    BOOL isDir = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir]) {
        if (g_globalTweaksFolderForGuest.length > 0) {
            NSString *docs = [g_globalTweaksFolderForGuest stringByDeletingLastPathComponent];
            NSString *altShared = [docs stringByAppendingPathComponent:[@"SharedTweaks" stringByAppendingPathComponent:name]];
            NSString *altTweaks = [docs stringByAppendingPathComponent:[@"Tweaks" stringByAppendingPathComponent:name]];
            if ([[NSFileManager defaultManager] fileExistsAtPath:altShared isDirectory:&isDir]) {
                path = altShared;
            } else if ([[NSFileManager defaultManager] fileExistsAtPath:altTweaks isDirectory:&isDir]) {
                path = altTweaks;
            } else {
                writeBootLog(@"⚠️ 单开插件文件不存在: %@", name);
                gnoix_recordSingleTaskTweak(name, NO, @"插件文件不存在");
                return;
            }
        } else {
            return;
        }
    }
    if (isDir) {
        if (![name hasSuffix:@".framework"]) return;
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Info.plist"]];
        NSString *bin = info[@"CFBundleExecutable"];
        if (![bin isKindOfClass:[NSString class]] || bin.length == 0) return;
        path = [path stringByAppendingPathComponent:bin];
    } else if (![name hasSuffix:@".dylib"]) {
        return;
    }
    void *h = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
    if (!h) {
        h = dlopen(path.fileSystemRepresentation, RTLD_LAZY | RTLD_GLOBAL);
    }
    if (h) {
        writeBootLog(@"🧩 单开已加载插件: %@", name);
        gnoix_recordSingleTaskTweak(name, YES, @"");
    } else {
        const char *errC = dlerror();
        NSString *errStr = errC ? @(errC) : @"unknown";
        writeBootLog(@"⚠️ 单开插件加载失败: %@ (%@)", name, errStr);
        gnoix_recordSingleTaskTweak(name, NO, errStr);
    }
}

static void gnoix_loadTweaksInFolderFallback(NSString *folder, BOOL recursive) {
    if (folder.length == 0) return;
    BOOL isDir = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:folder isDirectory:&isDir] || !isDir) return;
    NSArray<NSString *> *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:folder error:nil];
    for (NSString *child in [items sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
        NSString *full = [folder stringByAppendingPathComponent:child];
        BOOL childIsDir = NO;
        if (![[NSFileManager defaultManager] fileExistsAtPath:full isDirectory:&childIsDir]) continue;
        if (childIsDir && ![child hasSuffix:@".framework"]) {
            if (recursive) gnoix_loadTweaksInFolderFallback(full, YES);
        } else {
            gnoix_loadSingleTweakFallback(full);
        }
    }
}

static void gnoix_loadGuestTweaksOnce(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 注意：官方 LCBootstrap.m 已在 dlopen 客态主程序后自动载入官方 Frameworks/TweakLoader.dylib
        // （挂载了全部官方 LC 客态兼容层：DocumentPicker / UIKit+GuestHooks / BackgroundTasks / Notification）。
        // 此处仅恢复被官方 TweakLoader.m unsetenv 的 LC_GLOBAL_TWEAKS_FOLDER，并按需加载 GnoixTweakLoader.dylib。
        if (g_globalTweaksFolderForGuest.length > 0) {
            setenv("LC_GLOBAL_TWEAKS_FOLDER", g_globalTweaksFolderForGuest.fileSystemRepresentation, 1);
        }
        if ([g_guestLCInfoForGuest[@"dontLoadTweakLoader"] boolValue]) {
            writeBootLog(@"ℹ️ dontLoadTweakLoader=YES，跳过单开第三方插件加载（已保留官方 LC 兼容层）");
            return;
        }
        // 0. 保障 CydiaSubstrate 全局符号可用
        NSString *subHost = g_hostBundlePathForGuest.length > 0 ? [g_hostBundlePathForGuest stringByAppendingPathComponent:@"Frameworks/CydiaSubstrate.framework/CydiaSubstrate"] : nil;
        NSString *subDocs = g_globalTweaksFolderForGuest.length > 0 ? [g_globalTweaksFolderForGuest stringByAppendingPathComponent:@"CydiaSubstrate.framework/CydiaSubstrate"] : nil;
        for (NSString *subPath in @[subHost ?: @"", subDocs ?: @""]) {
            if (subPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:subPath]) {
                if (dlopen(subPath.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL)) {
                    break;
                }
            }
        }
        // 1. 加载 GnoixTweakLoader.dylib（负责应用独立插件、GnoixSharedTweaks 公共插件库、两轮依赖重试与加载诊断报告）
        if (g_hostBundlePathForGuest.length > 0) {
            NSString *gnoixLoader = [g_hostBundlePathForGuest stringByAppendingPathComponent:@"Frameworks/GnoixTweakLoader.dylib"];
            if ([[NSFileManager defaultManager] fileExistsAtPath:gnoixLoader]) {
                void *h = dlopen(gnoixLoader.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
                if (h) {
                    writeBootLog(@"🧩 纯净单开模式已通过 GnoixTweakLoader.dylib 加载插件");
                    return;
                }
                writeBootLog(@"⚠️ GnoixTweakLoader.dylib 加载失败 (%s)，回退内置加载", dlerror() ?: "unknown");
            }
        }
        // 2. 无独立 GnoixTweakLoader.dylib 时，走等价内置加载
        g_singleTaskTweakReport = [NSMutableArray array];
        gnoix_loadTweaksInFolderFallback(g_globalTweaksFolderForGuest, NO);
        NSString *rawFolder = [g_guestLCInfoForGuest[@"LCTweakFolder"] isKindOfClass:[NSString class]] ? g_guestLCInfoForGuest[@"LCTweakFolder"] : nil;
        if (rawFolder.length > 0) {
            NSString *resolved = [rawFolder isAbsolutePath] ? rawFolder : [g_globalTweaksFolderForGuest stringByAppendingPathComponent:rawFolder];
            gnoix_loadTweaksInFolderFallback(resolved, YES);
        }
        id shared = g_guestLCInfoForGuest[@"GnoixSharedTweaks"];
        if ([shared isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)shared) {
                if (![item isKindOfClass:[NSString class]]) continue;
                NSString *path = (NSString *)item;
                BOOL isDir = NO;
                if (![[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir] && g_globalTweaksFolderForGuest.length > 0) {
                    NSString *docs = [g_globalTweaksFolderForGuest stringByDeletingLastPathComponent];
                    NSString *altShared = [docs stringByAppendingPathComponent:[@"SharedTweaks" stringByAppendingPathComponent:path.lastPathComponent]];
                    if ([[NSFileManager defaultManager] fileExistsAtPath:altShared isDirectory:&isDir]) {
                        path = altShared;
                    }
                }
                if (isDir && ![path.lastPathComponent hasSuffix:@".framework"]) {
                    gnoix_loadTweaksInFolderFallback(path, YES);
                } else {
                    gnoix_loadSingleTweakFallback(path);
                }
            }
        }
        // 写入单开插件加载报告，供宿主「高级兼容与诊断」实时查看
        NSString *dataUUID = [g_guestLCInfoForGuest[@"LCDataUUID"] isKindOfClass:[NSString class]] ? g_guestLCInfoForGuest[@"LCDataUUID"] : nil;
        const char *realDocsC = getenv("GNOIX_REAL_DOCUMENTS");
        if (realDocsC && dataUUID.length > 0) {
            NSString *reportPath = [[@(realDocsC) stringByAppendingPathComponent:@"Data/Application"]
                                    stringByAppendingPathComponent:[dataUUID stringByAppendingPathComponent:@".gnoix_tweak_load_report.plist"]];
            [g_singleTaskTweakReport writeToFile:reportPath atomically:YES];
        }
    });
}

// 检测客态是否安装了第三方侧边栏（LCFloatingMenu / LCOrbit），避免与内置 LCSwitcher 出现两个微珠
static BOOL gnoix_guestHasExternalSidebar(void) {
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    if (g_globalTweaksFolderForGuest.length > 0) {
        id raw = g_guestLCInfoForGuest[@"LCTweakFolder"];
        if ([raw isKindOfClass:[NSString class]] && [(NSString *)raw length] > 0) {
            NSString *folder = (NSString *)raw;
            if (!folder.isAbsolutePath) {
                folder = [g_globalTweaksFolderForGuest stringByAppendingPathComponent:folder];
            }
            [dirs addObject:folder];
        }
        [dirs addObject:g_globalTweaksFolderForGuest];
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in dirs) {
        for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[]) {
            NSString *lower = name.lowercaseString;
            if ([lower containsString:@"lcfloatingmenu"] || [lower containsString:@"lcorbit"]) {
                return YES;
            }
        }
    }
    return NO;
}

static IMP g_origLaunchToGuestAppWithURLIMP = NULL;
static IMP g_origLaunchToGuestAppWithClassicModeIMP = NULL;
static IMP g_origLCAppUrlSchemeIMP = NULL;

static NSString *gnoix_guestHostDocsDir(void) {
    const char *lcHomeEnv = getenv("LC_HOME_PATH");
    if (lcHomeEnv && lcHomeEnv[0] != '\0') {
        return [[NSString stringWithUTF8String:lcHomeEnv] stringByAppendingPathComponent:@"Documents"];
    }
    return nil;
}

static void gnoix_writeGuestHandoffPlist(NSString *selected, NSString *dataUUID) {
    NSString *realDocs = gnoix_guestHostDocsDir();
    if (realDocs.length == 0) return;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *nextLaunchPath = [realDocs stringByAppendingPathComponent:@"next_launch_container.plist"];
    NSString *flagPath = [realDocs stringByAppendingPathComponent:@"container_launch_in_progress.flag"];
    [fm removeItemAtPath:flagPath error:nil];

    if (selected.length == 0 || [selected caseInsensitiveCompare:@"ui"] == NSOrderedSame) {
        [fm removeItemAtPath:nextLaunchPath error:nil];
        writeBootLog(@"📦 [GuestHandoff] 检测到返回宿主 UI 请求，已清理交接凭据与 CrashGuard 标记");
        return;
    }

    // 若调用方未提供容器 UUID，自动从 LCAppInfo.plist 补齐
    NSString *resolvedUUID = dataUUID;
    if (resolvedUUID.length == 0) {
        NSString *plistPath = [[realDocs stringByAppendingPathComponent:@"Applications"]
            stringByAppendingPathComponent:[selected stringByAppendingPathComponent:@"LCAppInfo.plist"]];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        if ([info[@"LCDataUUID"] isKindOfClass:[NSString class]]) {
            resolvedUUID = info[@"LCDataUUID"];
        }
    }

    // 若外部（例如 LCSwitcher）在 3 秒内已写入同一目标的有效交接凭据，直接沿用，避免重复覆盖
    if ([fm fileExistsAtPath:nextLaunchPath]) {
        NSDictionary *existing = [NSDictionary dictionaryWithContentsOfFile:nextLaunchPath];
        NSString *exSelected = existing[@"selected"];
        NSString *exReqID = existing[@"GnoixContainerLaunchRequestID"];
        NSTimeInterval exTime = [existing[@"GnoixContainerLaunchRequestTime"] doubleValue];
        if ([exSelected isEqualToString:selected] && exReqID.length > 0 &&
            fabs([[NSDate date] timeIntervalSince1970] - exTime) < 3.0) {
            return;
        }
    }

    NSString *reqID = [NSUUID UUID].UUIDString;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSDictionary *payload = @{
        @"selected": selected,
        @"selectedContainer": resolvedUUID ?: @"",
        @"GnoixContainerLaunchRequestID": reqID,
        @"GnoixContainerLaunchRequestTime": @(now),
        @"GnoixNeedInternalJIT": @NO,
        @"GnoixAutoTriggerStikDebugAfterLaunch": @NO,
        @"GnoixSkipGuestLaunchOverlay": @NO,
    };
    [payload writeToFile:nextLaunchPath atomically:YES];
    writeBootLog(@"📦 [GuestHandoff] 已为第三方插件/URL 切换补齐交接凭据: selected=%@ container=%@ reqID=%@", selected, resolvedUUID ?: @"", reqID);
}

static BOOL gnoix_hookLaunchToGuestAppWithURL(id self, SEL _cmd, NSURL *url) {
    if ([url isKindOfClass:[NSURL class]]) {
        NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
        NSString *bundleName = nil;
        NSString *containerUUID = nil;
        for (NSURLQueryItem *item in components.queryItems) {
            NSString *name = item.name.lowercaseString;
            if (([name isEqualToString:@"bundle-name"] || [name isEqualToString:@"folder-name"] || [name isEqualToString:@"folder"]) && bundleName.length == 0) {
                bundleName = item.value;
            } else if (([name isEqualToString:@"container-folder-name"] || [name isEqualToString:@"selected-container"]) && containerUUID.length == 0) {
                containerUUID = item.value;
            }
        }
        if (bundleName.length > 0) {
            gnoix_writeGuestHandoffPlist(bundleName, containerUUID);
        }
    }
    if (g_origLaunchToGuestAppWithURLIMP) {
        return ((BOOL (*)(id, SEL, NSURL *))g_origLaunchToGuestAppWithURLIMP)(self, _cmd, url);
    }
    return NO;
}

static BOOL gnoix_hookLaunchToGuestAppWithClassicMode(id self, SEL _cmd, NSUInteger mode) {
    NSUserDefaults *ud = nil;
    SEL lcUD = NSSelectorFromString(@"lcUserDefaults");
    if ([NSUserDefaults respondsToSelector:lcUD]) {
        ud = ((id (*)(id, SEL))objc_msgSend)([NSUserDefaults class], lcUD);
    }
    if (![ud isKindOfClass:[NSUserDefaults class]]) {
        ud = [NSUserDefaults standardUserDefaults];
    }
    NSString *selected = [ud stringForKey:@"selected"];
    NSString *containerUUID = [ud stringForKey:@"selectedContainer"];
    gnoix_writeGuestHandoffPlist(selected, containerUUID);
    if (g_origLaunchToGuestAppWithClassicModeIMP) {
        return ((BOOL (*)(id, SEL, NSUInteger))g_origLaunchToGuestAppWithClassicModeIMP)(self, _cmd, mode);
    }
    return NO;
}

static NSString *gnoix_hookLCAppUrlScheme(id self, SEL _cmd) {
    NSString *scheme = nil;
    if (g_origLCAppUrlSchemeIMP) {
        scheme = ((NSString *(*)(id, SEL))g_origLCAppUrlSchemeIMP)(self, _cmd);
    }
    return scheme.length > 0 ? scheme : @"gnoix";
}

static void gnoix_installGuestLauncherHandoffHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class utilsCls = NSClassFromString(@"LCSharedUtils");
        if (utilsCls) {
            Method urlMethod = class_getClassMethod(utilsCls, NSSelectorFromString(@"launchToGuestAppWithURL:"));
            if (urlMethod) {
                g_origLaunchToGuestAppWithURLIMP = method_setImplementation(urlMethod, (IMP)gnoix_hookLaunchToGuestAppWithURL);
            }
            Method classicMethod = class_getClassMethod(utilsCls, NSSelectorFromString(@"launchToGuestAppWithClassicMode:"));
            if (classicMethod) {
                g_origLaunchToGuestAppWithClassicModeIMP = method_setImplementation(classicMethod, (IMP)gnoix_hookLaunchToGuestAppWithClassicMode);
            }
        }
        Method schemeMethod = class_getClassMethod([NSUserDefaults class], NSSelectorFromString(@"lcAppUrlScheme"));
        if (schemeMethod) {
            g_origLCAppUrlSchemeIMP = method_setImplementation(schemeMethod, (IMP)gnoix_hookLCAppUrlScheme);
        }
        writeBootLog(@"🔗 [GuestHandoff] 已挂载通用客态切应用交接桥接（兼容 LCFloatingMenu / LCOrbit / 快捷方式）");
    });
}

static void gnoix_dyldImageAddedForGuest(const struct mach_header *mh, intptr_t vmaddr_slide) {
    (void)mh; (void)vmaddr_slide;
    if (!g_guestUIKitHooksArmed || g_hostBundlePathForGuest.length == 0) return;
    if (!objc_lookUpClass("UIApplication")) return;
    g_guestUIKitHooksArmed = NO;

    dispatch_async(dispatch_get_main_queue(), ^{
        gnoix_installGuestLauncherHandoffHooks();
    });

    // 全部插件/模块已 100% 交由官方 LC TweakLoader.dylib 早期自动加载；
    // 此处仅按需挂载侧边栏插件（优先用户替换的 Documents/SwitcherPlugin/CustomSwitcher.dylib，回退内置 LCSwitcher.dylib）。
    if (g_singleTaskSwitcherEnabled && gnoix_guestHasExternalSidebar()) {
        writeBootLog(@"🧩 检测到第三方侧边栏 (LCFloatingMenu/LCOrbit)，已跳过内置 LCSwitcher 避免重复微珠");
    } else if (g_singleTaskSwitcherEnabled) {
        const char *lcHomeEnv = getenv("LC_HOME_PATH");
        NSString *realDocs = (lcHomeEnv && lcHomeEnv[0] != '\0')
            ? [[NSString stringWithUTF8String:lcHomeEnv] stringByAppendingPathComponent:@"Documents"]
            : nil;
        NSString *customDylibPath = realDocs.length > 0
            ? [realDocs stringByAppendingPathComponent:@"SwitcherPlugin/CustomSwitcher.dylib"]
            : nil;
        NSString *builtinDylibPath = [g_hostBundlePathForGuest stringByAppendingPathComponent:@"Frameworks/LCSwitcher.dylib"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (objc_lookUpClass("LCSwitcher") || objc_lookUpClass("LCSingleTaskSwitcher")) return;
            NSFileManager *fm = [NSFileManager defaultManager];
            if (customDylibPath.length > 0 && [fm fileExistsAtPath:customDylibPath]) {
                void *ch = dlopen([customDylibPath UTF8String], RTLD_LAZY | RTLD_GLOBAL);
                if (ch) {
                    writeBootLog(@"🫧 纯净单开模式已挂载用户自定义侧边栏插件: CustomSwitcher.dylib");
                    return;
                } else {
                    writeBootLog(@"⚠️ 挂载自定义侧边栏插件失败 (%s)，回退内置 LCSwitcher.dylib", dlerror() ?: "unknown");
                }
            }
            if ([fm fileExistsAtPath:builtinDylibPath]) {
                void *h = dlopen([builtinDylibPath UTF8String], RTLD_LAZY | RTLD_GLOBAL);
                if (h) {
                    writeBootLog(@"🫧 纯净单开模式已按需挂载内置 LCSwitcher.dylib 悬浮微珠");
                } else {
                    writeBootLog(@"⚠️ 挂载 LCSwitcher.dylib 失败: %s", dlerror() ?: "unknown");
                }
            }
        });
    }
}

static int GnoixLaunchHostUI(int argc, char *argv[]) {
    NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
    NSString *fwPath = [bundlePath stringByAppendingPathComponent:@"Frameworks/GnoixHostUI.framework/GnoixHostUI"];
    void *handle = dlopen([fwPath UTF8String], RTLD_NOW | RTLD_GLOBAL);
    if (!handle) {
        handle = dlopen("@executable_path/Frameworks/GnoixHostUI.framework/GnoixHostUI", RTLD_NOW | RTLD_GLOBAL);
    }
    if (!handle) {
        writeBootLog(@"💥 无法加载 GnoixHostUI.framework: %s", dlerror() ?: "unknown");
        return 1;
    }
    typedef int (*GnoixHostMainFunc)(int, char **);
    GnoixHostMainFunc hostMain = (GnoixHostMainFunc)dlsym(handle, "GnoixHostMain");
    if (!hostMain) {
        writeBootLog(@"💥 无法在 GnoixHostUI.framework 中定位 GnoixHostMain: %s", dlerror() ?: "unknown");
        return 1;
    }
    return hostMain(argc, argv);
}

static void GnoixMergeDirectoryContents(NSString *sourcePath, NSString *destinationPath) {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDirectory = NO;
    if (![fm fileExistsAtPath:sourcePath isDirectory:&isDirectory] || !isDirectory) return;

    NSError *createError = nil;
    if (![fm createDirectoryAtPath:destinationPath withIntermediateDirectories:YES attributes:nil error:&createError]) {
        writeBootLog(@"⚠️ AppGroup 迁移无法创建目录 %@: %@", destinationPath, createError);
        return;
    }

    NSError *listError = nil;
    NSArray<NSString *> *children = [fm contentsOfDirectoryAtPath:sourcePath error:&listError];
    if (!children) {
        writeBootLog(@"⚠️ AppGroup 迁移无法读取旧目录 %@: %@", sourcePath, listError);
        return;
    }
    for (NSString *child in children) {
        NSString *sourceChild = [sourcePath stringByAppendingPathComponent:child];
        NSString *destinationChild = [destinationPath stringByAppendingPathComponent:child];
        NSDictionary *attributes = [fm attributesOfItemAtPath:sourceChild error:nil];
        if ([attributes[NSFileType] isEqualToString:NSFileTypeDirectory]) {
            GnoixMergeDirectoryContents(sourceChild, destinationChild);
        } else if ([attributes[NSFileType] isEqualToString:NSFileTypeSymbolicLink]) {
            // Do not copy links from the old writable Documents tree into the
            // system shared container.
            continue;
        } else if (![fm fileExistsAtPath:destinationChild]) {
            NSError *copyError = nil;
            if (![fm copyItemAtPath:sourceChild toPath:destinationChild error:&copyError]) {
                writeBootLog(@"⚠️ AppGroup 迁移保留旧文件 %@，复制失败: %@", sourceChild, copyError);
            }
        }
    }
}

static void writeBootLog(NSString *format, ...) {
    @autoreleasepool {
        va_list args;
        va_start(args, format);
        NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
        va_end(args);
        
        NSLog(@"[GnoixContainer] %@", msg);
        
        NSString *logPath = g_hostBootLogPath;
        if (!logPath) {
            NSArray *docPaths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
            NSString *docs = docPaths.firstObject;
            if (docs) {
                logPath = [docs stringByAppendingPathComponent:@"container_boot.log"];
                g_hostBootLogPath = [logPath copy];
            }
        }
        if (!logPath) return;
        
        static NSDateFormatter *s_bootDateFormatter = nil;
        static dispatch_once_t s_onceToken;
        dispatch_once(&s_onceToken, ^{
            s_bootDateFormatter = [[NSDateFormatter alloc] init];
            [s_bootDateFormatter setDateFormat:@"yyyy-MM-dd HH:mm:ss.SSS"];
        });
        NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [s_bootDateFormatter stringFromDate:[NSDate date]], msg];
        
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:logPath];
        if (handle) {
            [handle seekToEndOfFile];
            [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [handle synchronizeFile];
            [handle closeFile];
        } else {
            [line writeToFile:logPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
    }
}

static void lc_crash_signal_handler(int sig, siginfo_t *info, void *context) {
    (void)context;
    void *callstack[128];
    int frames = backtrace(callstack, 128);
    char **strs = backtrace_symbols(callstack, frames);
    
    writeBootLog(@"💥 [CRASH] 捕获到致命信号 %d (%s), 发生地址: %p", sig, strsignal(sig), info ? info->si_addr : NULL);
    if (strs) {
        for (int i = 0; i < frames; ++i) {
            writeBootLog(@"   #%02d %s", i, strs[i]);
        }
        free(strs);
    }
    
    // 恢复默认处理并重新触发，让系统生成标准 crash log
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = SIG_DFL;
    sigemptyset(&sa.sa_mask);
    sigaction(sig, &sa, NULL);
    raise(sig);
}

static void lc_uncaught_exception_handler(NSException *exception) {
    writeBootLog(@"💥 [CRASH] 捕获到未处理 ObjC 异常: %@, 原因: %@", exception.name, exception.reason);
    NSArray *symbols = [exception callStackSymbols];
    for (NSString *sym in symbols) {
        writeBootLog(@"   %@", sym);
    }
}

static void guestAtExitHandler(void) {
    writeBootLog(@"ℹ️ 进程正在通过 exit() 正常或主动退出");
}

static void setupGuestCrashReporter(void) {
    NSSetUncaughtExceptionHandler(&lc_uncaught_exception_handler);
    atexit(guestAtExitHandler);
    
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = lc_crash_signal_handler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGBUS, &sa, NULL);
    sigaction(SIGABRT, &sa, NULL);
    sigaction(SIGILL, &sa, NULL);
    sigaction(SIGTRAP, &sa, NULL);
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        
        // 关键持久化：在任何沙盒 Hook/动态库覆写生效前，捕获并保存宿主在 SpringBoard 注册的真实 Bundle 与 Identifier
        NSBundle *realBundle = [NSBundle mainBundle];
        NSString *initialBundleID = [realBundle bundleIdentifier];
        if (initialBundleID.length > 0) {
            [defaults setObject:initialBundleID forKey:@"GnoixHostRealBundleIdentifier"];
            [defaults synchronize];
        }
        
        NSArray *docPaths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *docs = docPaths.firstObject;
        if (docs && docs.length > 0) {
            setenv("GNOIX_REAL_DOCUMENTS", [docs UTF8String], 1);
            // 预先建立宿主 Library/Cookies 目录与二进制 Cookie 占位，消除底层 CFNetwork/WebKit 的 errno 17 / errno 2 探查阻塞
            NSString *libDir = [[docs stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"Library"];
            NSString *cookiesDir = [libDir stringByAppendingPathComponent:@"Cookies"];
            [[NSFileManager defaultManager] createDirectoryAtPath:cookiesDir withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *cookiesFile = [cookiesDir stringByAppendingPathComponent:@"Cookies.binarycookies"];
            if (![[NSFileManager defaultManager] fileExistsAtPath:cookiesFile]) {
                [[NSData data] writeToFile:cookiesFile atomically:YES];
            }
        }
        
        NSString *selected = nil;
        NSString *selectedContainer = nil;
        NSString *launchRequestID = nil;
        BOOL needInternalJIT = NO;
        
        // 核心突破：优先从不受沙盒客态 UserDefaults 隔离影响的物理文件 next_launch_container.plist 恢复快捷切换启动凭据
        NSString *realDocs = docs;
        
        if (realDocs.length > 0) {
            NSString *nextLaunchPath = [realDocs stringByAppendingPathComponent:@"next_launch_container.plist"];
            if ([[NSFileManager defaultManager] fileExistsAtPath:nextLaunchPath]) {
                NSDictionary *payload = [NSDictionary dictionaryWithContentsOfFile:nextLaunchPath];
                [[NSFileManager defaultManager] removeItemAtPath:nextLaunchPath error:nil];
                if (payload) {
                    NSTimeInterval fileTime = [payload[@"GnoixContainerLaunchRequestTime"] doubleValue];
                    if (fabs([[NSDate date] timeIntervalSince1970] - fileTime) < 300) { // 5分钟内有效
                        NSString *pSelected = payload[@"selected"];
                        NSString *pContainer = payload[@"selectedContainer"];
                        NSString *pReqID = payload[@"GnoixContainerLaunchRequestID"];
                        BOOL pNeedJIT = [payload[@"GnoixNeedInternalJIT"] boolValue];
                        BOOL pAutoStikDebug = [payload[@"GnoixAutoTriggerStikDebugAfterLaunch"] boolValue];
                        if (pSelected.length > 0) {
                            selected = pSelected;
                            selectedContainer = pContainer ?: @"";
                            launchRequestID = pReqID ?: @"";
                            needInternalJIT = pNeedJIT;
                            BOOL pSkipOverlay = [payload[@"GnoixSkipGuestLaunchOverlay"] boolValue];
                            [defaults setObject:pSelected forKey:@"selected"];
                            [defaults setObject:pContainer ?: @"" forKey:@"selectedContainer"];
                            [defaults setObject:pContainer ?: @"" forKey:@"lastLaunchDataUUID"];
                            [defaults setObject:pReqID ?: @"" forKey:@"GnoixContainerLaunchRequestID"];
                            [defaults setBool:pNeedJIT forKey:@"GnoixNeedInternalJIT"];
                            [defaults setBool:pAutoStikDebug forKey:@"GnoixAutoTriggerStikDebugAfterLaunch"];
                            [defaults setBool:pSkipOverlay forKey:@"GnoixSkipGuestLaunchOverlay"];
                            [defaults setDouble:fileTime forKey:@"GnoixContainerLaunchRequestTime"];
                            [defaults synchronize];
                            writeBootLog(@"📦 成功从物理文件恢复快捷切换凭据: selected=%@ container=%@ reqID=%@ needJIT=%d autoStik=%d", pSelected, pContainer, pReqID, pNeedJIT, pAutoStikDebug);
                        }
                    }
                }
            }
        }
        
        if (!selected) {
            selected = [defaults stringForKey:@"selected"];
        }
        if (!selectedContainer) {
            selectedContainer = [defaults stringForKey:@"selectedContainer"];
        }
        if (!launchRequestID) {
            launchRequestID = [defaults stringForKey:@"GnoixContainerLaunchRequestID"];
        }
        if (!needInternalJIT) {
            needInternalJIT = [defaults boolForKey:@"GnoixNeedInternalJIT"];
        }
        writeBootLog(@"main() 启动 pid=%d requestID=%@ selected=%@ selectedContainer=%@", getpid(), launchRequestID, selected, selectedContainer);
        
        NSString *crashGuardPath = docs ? [docs stringByAppendingPathComponent:@"container_launch_in_progress.flag"] : nil;
        NSString *guestCrashFile = docs ? [docs stringByAppendingPathComponent:@"GnoixGuestCrash.txt"] : nil;
        
        // 关键安全防御 0：检测客态进程是否在上一次运行时捕获到致命崩溃堆栈 (SIGABRT/SIGSEGV/SIGBUS等)
        if (guestCrashFile && [[NSFileManager defaultManager] fileExistsAtPath:guestCrashFile]) {
            NSString *crashContent = [NSString stringWithContentsOfFile:guestCrashFile encoding:NSUTF8StringEncoding error:nil];
            if (crashContent.length > 0) {
                writeBootLog([NSString stringWithFormat:@"⚠️ [崩溃黑匣子捕获] 发现客态应用上次严重崩溃堆栈:\n%@", crashContent]);
                [defaults setObject:crashContent forKey:@"lastGuestCrashStack"];
                [defaults synchronize];
            }
            [[NSFileManager defaultManager] removeItemAtPath:guestCrashFile error:nil];
        }
        
        // 关键安全防御 1：检测上次启动容器是否发生崩溃/被系统强杀
        // 核心规则：如果本次存在有效的新鲜启动请求 (launchRequestID != nil)，说明这是用户主动点击（快捷方式或应用内拉起）的合法启动，绝不是崩溃重启！
        if (crashGuardPath && [[NSFileManager defaultManager] fileExistsAtPath:crashGuardPath]) {
            [[NSFileManager defaultManager] removeItemAtPath:crashGuardPath error:nil];
            if (launchRequestID && launchRequestID.length > 0) {
                writeBootLog(@"🛡️ [CrashGuard] 检测到存在残余标记，但本次存在新鲜用户启动请求 (%@)，安全放行，不抹除配置！", launchRequestID);
            } else {
                writeBootLog(@"🚨 [CrashGuard] 检测到上次尝试启动沙盒容器时发生致命异常或强杀！立即重置容器标记并强制安全进入宿主 UI");
                [defaults removeObjectForKey:@"selected"];
                [defaults removeObjectForKey:@"selectedContainer"];
                [defaults removeObjectForKey:@"lastLaunchDataUUID"];
                [defaults removeObjectForKey:@"GnoixContainerLaunchRequestID"];
                [defaults removeObjectForKey:@"GnoixContainerLaunchRequestTime"];
                [defaults synchronize];
                selected = nil;
                selectedContainer = nil;
                launchRequestID = nil;
            }
        }
        
        // 关键安全防御 2：SpringBoard 交接时效放宽为 120 秒，为外部 JIT 工具 (StikDebug/SideStore) 挂载与唤回预留充足时间
        if (launchRequestID) {
            NSTimeInterval createdAt = [defaults doubleForKey:@"GnoixContainerLaunchRequestTime"];
            if (createdAt > 0 && [[NSDate date] timeIntervalSince1970] - createdAt > 120) {
                writeBootLog(@"⚠️ 丢弃超过120秒的过期容器启动请求 (属于用户冷启动) requestID=%@ age=%.1fs", launchRequestID, [[NSDate date] timeIntervalSince1970] - createdAt);
                [defaults removeObjectForKey:@"selected"];
                [defaults removeObjectForKey:@"selectedContainer"];
                [defaults removeObjectForKey:@"GnoixContainerLaunchRequestID"];
                [defaults removeObjectForKey:@"GnoixContainerLaunchRequestTime"];
                [defaults synchronize];
                selected = nil;
                selectedContainer = nil;
                launchRequestID = nil;
            }
        }
        
        if (selected != nil && ![selected isEqualToString:@"ui"] && selected.length > 0) {
            // 🌟 单启动端内原生 JIT 自动激活（免 StikDebug）：在加载客态二进制前为当前新进程 PID 开启 CS_DEBUGGED
            [defaults removeObjectForKey:@"GnoixNeedInternalJIT"];
            [defaults removeObjectForKey:@"GnoixAutoTriggerStikDebugAfterLaunch"];
            NSString *pendingOpenURLStr = [defaults stringForKey:@"GnoixPendingGuestOpenURL"];
            if (pendingOpenURLStr.length > 0) {
                [defaults removeObjectForKey:@"GnoixPendingGuestOpenURL"];
            }
            [defaults synchronize];

            // 🌟 若由 GnoixShareExtension / gnoix://open-url 携链接拉起单开客态，待客态 UI 就绪后投递给其 delegate
            if (pendingOpenURLStr.length > 0) {
                NSURL *pendingURL = [NSURL URLWithString:pendingOpenURLStr];
                if (pendingURL) {
                    writeBootLog(@"🔗 [单开URL投递] 已注册客态就绪后投递链接: %@", pendingOpenURLStr);
                    __block id urlObsToken = nil;
                    urlObsToken = [[NSNotificationCenter defaultCenter] addObserverForName:@"UIApplicationDidBecomeActiveNotification"
                                                                                    object:nil
                                                                                     queue:[NSOperationQueue mainQueue]
                                                                                usingBlock:^(__unused NSNotification *note) {
                        if (urlObsToken) {
                            [[NSNotificationCenter defaultCenter] removeObserver:urlObsToken];
                            urlObsToken = nil;
                        }
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(550 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                            Class uiAppCls = NSClassFromString(@"UIApplication");
                            SEL sharedSel = sel_registerName("sharedApplication");
                            if (!uiAppCls || ![uiAppCls respondsToSelector:sharedSel]) return;
                            id sharedApp = ((id (*)(id, SEL))objc_msgSend)(uiAppCls, sharedSel);
                            if (!sharedApp) return;
                            id appDel = ((id (*)(id, SEL))objc_msgSend)(sharedApp, sel_registerName("delegate"));
                            SEL openOptSel = sel_registerName("application:openURL:options:");
                            SEL openOldSel = sel_registerName("application:openURL:sourceApplication:annotation:");
                            if (appDel && [appDel respondsToSelector:openOptSel]) {
                                writeBootLog(@"🔗 [单开URL投递] 正在投递至 application:openURL:options:");
                                ((BOOL (*)(id, SEL, id, NSURL *, NSDictionary *))objc_msgSend)(appDel, openOptSel, sharedApp, pendingURL, @{});
                            } else if (appDel && [appDel respondsToSelector:openOldSel]) {
                                writeBootLog(@"🔗 [单开URL投递] 正在投递至 application:openURL:sourceApplication:annotation:");
                                ((BOOL (*)(id, SEL, id, NSURL *, NSString *, id))objc_msgSend)(appDel, openOldSel, sharedApp, pendingURL, @"com.apple.mobilesafari", nil);
                            }
                        });
                    }];
                }
            }
            if (needInternalJIT && !gnoix_isJITEnabled()) {
                Class jitBridge = NSClassFromString(@"GnoixMultitaskJITBridge");
                SEL enableSel = NSSelectorFromString(@"enableJITForPID:completion:");
                if (jitBridge && [jitBridge respondsToSelector:enableSel]) {
                    writeBootLog(@"⚡️ [单启动端内JIT] 正在为新进程 pid=%d 通过本地 debugserver 激活原生 JIT...", getpid());
                    __block BOOL jitFinished = NO;
                    __block BOOL jitOK = NO;
                    __block NSString *jitErr = nil;
                    void (*invokeFn)(id, SEL, pid_t, void (^)(BOOL, NSString *)) =
                        (void (*)(id, SEL, pid_t, void (^)(BOOL, NSString *)))objc_msgSend;
                    invokeFn(jitBridge, enableSel, getpid(), ^(BOOL ok, NSString *errMsg) {
                        jitOK = ok;
                        jitErr = errMsg;
                        jitFinished = YES;
                    });
                    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10.0];
                    while (!jitFinished && !gnoix_isJITEnabled() && [deadline timeIntervalSinceNow] > 0) {
                        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
                    }
                    if (jitOK || gnoix_isJITEnabled()) {
                        writeBootLog(@"✅ [单启动端内JIT] 已成功为 pid=%d 激活原生 JIT (CS_DEBUGGED=YES)", getpid());
                    } else {
                        writeBootLog(@"⚠️ [单启动端内JIT] 激活未完成 (finished=%d, err=%@)，继续启动客态应用", jitFinished, jitErr ?: @"timeout");
                    }
                }
            }
            if (!launchRequestID || launchRequestID.length == 0) {
                // 没有来自 UI 的有效 launchRequestID，说明上次容器应用已退出或崩溃，本次属于用户点击桌面图标或冷启动
                writeBootLog(@"检测到无有效 launchRequestID (属于冷启动或崩溃后重启)，自动清理残余并直接进入宿主 UI");
                [defaults removeObjectForKey:@"selected"];
                [defaults removeObjectForKey:@"selectedContainer"];
                [defaults removeObjectForKey:@"lastLaunchDataUUID"];
                [defaults synchronize];
                return GnoixLaunchHostUI(argc, argv);
            }
            
            writeBootLog(@"🚀 检测到沙盒容器应用启动请求: %@ requestID=%@", selected, launchRequestID);
            
            // 关键：立即消耗 launchRequestID，杜绝死循环重启。但保留 selected 和 selectedContainer 供 LiveContainerMain 读取！
            [defaults removeObjectForKey:@"GnoixContainerLaunchRequestID"];
            [defaults removeObjectForKey:@"GnoixContainerLaunchRequestTime"];
            [defaults synchronize];
            
            // 关键：LC_HOME_PATH 必须指向 HOME 根目录 (如 /var/mobile/Containers/Data/Application/<UUID>)
            // LiveContainerShared 内部会基于 LC_HOME_PATH/Documents 进行寻址拼接
            const char *home = getenv("HOME");
            
            if (home) {
                setenv("LC_HOME_PATH", home, 1);
            } else if (docs) {
                setenv("LC_HOME_PATH", [[docs stringByDeletingLastPathComponent] UTF8String], 1);
            }
            
            // 确保沙盒必需的 Tweaks 目录存在，避免符号链接失败
            if (docs) {
                NSString *tweaksDir = [docs stringByAppendingPathComponent:@"Tweaks"];
                [[NSFileManager defaultManager] createDirectoryAtPath:tweaksDir withIntermediateDirectories:YES attributes:nil error:nil];
                setenv("LC_GLOBAL_TWEAKS_FOLDER", [tweaksDir UTF8String], 1);
            }
            
            // 确保证书密码存在，使 LiveContainer 顺利启用 JITLess 模式
            if (![defaults objectForKey:@"LCCertificatePassword"]) {
                [defaults setObject:@"password" forKey:@"LCCertificatePassword"];
                [defaults synchronize];
            }
            if (selectedContainer.length) {
                [defaults setObject:selectedContainer forKey:@"lastLaunchDataUUID"];
                [defaults synchronize];
            }
            
            NSString *appsDir = [docs stringByAppendingPathComponent:@"Applications"];
            NSString *expectedAppPath = [appsDir stringByAppendingPathComponent:selected];
            
            // 自动容错修复与平铺迁移 (兼容历史 UUID 目录)
            if (![[NSFileManager defaultManager] fileExistsAtPath:expectedAppPath]) {
                if ([[NSFileManager defaultManager] fileExistsAtPath:[expectedAppPath stringByAppendingPathExtension:@"app"]]) {
                    selected = [selected stringByAppendingPathExtension:@"app"];
                    [defaults setObject:selected forKey:@"selected"];
                    [defaults synchronize];
                    expectedAppPath = [appsDir stringByAppendingPathComponent:selected];
                } else {
                    NSArray *subitems = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:expectedAppPath error:nil];
                    for (NSString *sub in subitems) {
                        if ([sub.pathExtension.lowercaseString isEqualToString:@"app"]) {
                            NSString *src = [expectedAppPath stringByAppendingPathComponent:sub];
                            NSString *dst = [appsDir stringByAppendingPathComponent:sub];
                            [[NSFileManager defaultManager] removeItemAtPath:dst error:nil];
                            [[NSFileManager defaultManager] moveItemAtPath:src toPath:dst error:nil];
                            [[NSFileManager defaultManager] removeItemAtPath:expectedAppPath error:nil];
                            selected = sub;
                            [defaults setObject:selected forKey:@"selected"];
                            [defaults synchronize];
                            expectedAppPath = dst;
                            NSLog(@"[GnoixContainer] 🚚 main.m 成功就地迁移嵌套应用: %@", selected);
                            break;
                        }
                    }
                }
            }
            
            NSString *dataPath = [[docs stringByAppendingPathComponent:@"Data/Application"] stringByAppendingPathComponent:selectedContainer ?: @""];
            if (![[NSFileManager defaultManager] fileExistsAtPath:expectedAppPath] ||
                !selectedContainer.length ||
                ![[NSFileManager defaultManager] fileExistsAtPath:dataPath]) {
                writeBootLog(@"⚠️ 启动目标校验失败 requestID=%@ pid=%d selected=%@ selectedContainer=%@ appExists=%d dataExists=%d app=%@ data=%@，恢复宿主界面", launchRequestID, getpid(), selected, selectedContainer, [[NSFileManager defaultManager] fileExistsAtPath:expectedAppPath], [[NSFileManager defaultManager] fileExistsAtPath:dataPath], expectedAppPath, dataPath);
                [defaults removeObjectForKey:@"selected"];
                [defaults removeObjectForKey:@"selectedContainer"];
                [defaults removeObjectForKey:@"GnoixContainerLaunchRequestID"];
                [defaults removeObjectForKey:@"GnoixContainerLaunchRequestTime"];
                [defaults synchronize];
                return GnoixLaunchHostUI(argc, argv);
            }
            
            // 记录当前子应用路径环境变量
            setenv("GNOIX_CURRENT_GUEST_APP_PATH", [expectedAppPath UTF8String], 1);
            
            // 预先确保沙盒全套标准目录完备，消除客态应用冷启动时 WebKit/CFNetwork/WCDB 的 errno 2 重试等待
            NSArray<NSString *> *standardDirs = @[
                @"Documents", @"Documents/Inbox",
                @"Library/Preferences", @"Library/Caches",
                @"Library/Application Support", @"Library/Cookies",
                @"Library/WebKit", @"SystemData", @"tmp"
            ];
            for (NSString *sub in standardDirs) {
                NSString *p = [dataPath stringByAppendingPathComponent:sub];
                [[NSFileManager defaultManager] createDirectoryAtPath:p withIntermediateDirectories:YES attributes:nil error:nil];
            }
            
            // 确保加载动态库与预加载依赖
            if (home) {
                char preloadPath[1024];
                snprintf(preloadPath, sizeof(preloadPath), "%s/Library/preloadLibraries.txt", home);
                FILE *file = fopen(preloadPath, "r");
                if (file) {
                    char line[1024];
                    while (fgets(line, sizeof(line), file)) {
                        size_t len = strlen(line);
                        if (len > 0 && line[len - 1] == '\n') {
                            line[len - 1] = '\0';
                        }
                        dlopen(line, RTLD_LAZY | RTLD_GLOBAL);
                    }
                    fclose(file);
                    remove(preloadPath);
                }
            }
            
            NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
            // 预先载入 CydiaSubstrate 基础运行时
            if (bundlePath) {
                NSString *substratePath = [bundlePath stringByAppendingPathComponent:@"Frameworks/CydiaSubstrate.framework/CydiaSubstrate"];
                if ([[NSFileManager defaultManager] fileExistsAtPath:substratePath]) {
                    dlopen([substratePath UTF8String], RTLD_NOW | RTLD_GLOBAL);
                }
            }
            
            NSString *lcPath = bundlePath ? [bundlePath stringByAppendingPathComponent:@"Frameworks/LiveContainerShared.framework/LiveContainerShared"] : nil;
            void *lcShared = NULL;
            if (lcPath && [[NSFileManager defaultManager] fileExistsAtPath:lcPath]) {
                lcShared = dlopen([lcPath UTF8String], RTLD_LAZY | RTLD_GLOBAL);
            }
            if (!lcShared) {
                lcShared = dlopen("@rpath/LiveContainerShared.framework/LiveContainerShared", RTLD_LAZY | RTLD_GLOBAL);
            }
            if (!lcShared) {
                lcShared = dlopen("@executable_path/Frameworks/LiveContainerShared.framework/LiveContainerShared", RTLD_LAZY | RTLD_GLOBAL);
            }
            
            if (lcShared) {
                // 保持 isLiveProcess 为 0 (宿主应用模式)，绝不将其设为 1 (1 仅供 LiveProcess 插件进程在特定扩展沙盒使用)
                uint8_t *isLiveProc = (uint8_t *)dlsym(lcShared, "isLiveProcess");
                if (isLiveProc) {
                    *isLiveProc = 0;
                }

                // LiveContainer derives its app-group root directly from
                // -containerURLForSecurityApplicationGroupIdentifier: before it
                // installs the guest hooks. Resolve the real host group below;
                // Documents remains the fallback for builds without one.
                __block NSString *gnoixAppGroupPath = docs;
                __block NSString *realSystemAppGroupID = nil;
                NSError *appGroupDirectoryError = nil;
                NSString *guestAppGroupsPath = [docs stringByAppendingPathComponent:@"LiveContainer/Data/AppGroup"];
                [[NSFileManager defaultManager] createDirectoryAtPath:guestAppGroupsPath
                                          withIntermediateDirectories:YES
                                                           attributes:nil
                                                                error:&appGroupDirectoryError];
                if (appGroupDirectoryError) {
                    writeBootLog(@"⚠️ 创建 AppGroup 兼容目录失败 path=%@ error=%@", guestAppGroupsPath, appGroupDirectoryError);
                } else {
                    writeBootLog(@"AppGroup 兼容目录已就绪 path=%@", guestAppGroupsPath);
                }

                // 0. 同步宿主 embedded.mobileprovision 到沙盒 Guest App（如未携带），使沙盒内依赖检测描述文件/App Group 的应用正常识别
                NSString *hostProvisionPath = [[NSBundle mainBundle] pathForResource:@"embedded" ofType:@"mobileprovision"];
                NSString *guestProvisionPath = [expectedAppPath stringByAppendingPathComponent:@"embedded.mobileprovision"];
                if (hostProvisionPath && [[NSFileManager defaultManager] fileExistsAtPath:hostProvisionPath] &&
                    ![[NSFileManager defaultManager] fileExistsAtPath:guestProvisionPath]) {
                    NSError *provCopyErr = nil;
                    if ([[NSFileManager defaultManager] copyItemAtPath:hostProvisionPath toPath:guestProvisionPath error:&provCopyErr]) {
                        writeBootLog(@"✅ 已同步宿主 embedded.mobileprovision 至沙盒应用包，保留原生应用组权限");
                    }
                }

                // 提取宿主真实已授权的系统级 App Group（如 group.cn.oily.Gnoix.<TEAMID>），并在 Hook NSFileManager 前获取系统级共享容器路径
                NSMutableArray<NSString *> *hostEntitledAppGroups = [NSMutableArray array];
                GnoixSecTaskRef selfTask = SecTaskCreateFromSelf(NULL);
                if (selfTask) {
                    CFTypeRef groupsVal = SecTaskCopyValueForEntitlement(selfTask, CFSTR("com.apple.security.application-groups"), NULL);
                    if (groupsVal && CFGetTypeID(groupsVal) == CFArrayGetTypeID()) {
                        for (id item in (__bridge NSArray *)groupsVal) {
                            if ([item isKindOfClass:[NSString class]] && [(NSString *)item length] > 0) {
                                [hostEntitledAppGroups addObject:(NSString *)item];
                            }
                        }
                    }
                    if (groupsVal) CFRelease(groupsVal);
                    CFRelease(selfTask);
                }

                // LiveContainer calls this before NSFMGuestHooksInit. Redirect
                // only Gnoix's synthetic group to the real host group root; the
                // later guest hook maps each guest app group below the isolated
                // LiveContainer data directory. Returning nil leaves lcAppGroupPath unset.
                // 注意：这里只允许伪造「Gnoix 自己的内部数据组」，绝不能与真实系统组同名。
                // worse_query（WQ Files 等沙盒逃逸应用）依赖真实的系统 App Group 容器，
                // 一旦把 group.cn.oily.Gnoix 这种真实组也重定向到宿主 Documents 假目录，
                // 它会拿不到 /var/mobile/Containers/Shared/AppGroup/<uuid> 而判定"需要沙盒访问权限"。
                NSString *gnoixAppGroupID = @"group.cn.oily.gnoix.lcdata";
                Method groupContainerMethod = class_getInstanceMethod(NSFileManager.class,
                    @selector(containerURLForSecurityApplicationGroupIdentifier:));
                if (groupContainerMethod) {
                    IMP originalGroupContainer = method_getImplementation(groupContainerMethod);
                    NSString *selfBundleIDForGroup = [NSBundle mainBundle].bundleIdentifier;
                    if (selfBundleIDForGroup.length > 0) {
                        NSString *preferredGroup = [@"group." stringByAppendingString:selfBundleIDForGroup];
                        if ([hostEntitledAppGroups containsObject:preferredGroup]) {
                            [hostEntitledAppGroups removeObject:preferredGroup];
                        }
                        [hostEntitledAppGroups insertObject:preferredGroup atIndex:0];
                    }
                    for (NSString *fallbackGroup in @[@"group.cn.oily.gnoix", @"group.cn.oily.Gnoix", @"group.com.kdt.livecontainer.shared"]) {
                        if (![hostEntitledAppGroups containsObject:fallbackGroup]) {
                            [hostEntitledAppGroups addObject:fallbackGroup];
                        }
                    }
                    NSURL *realSystemAppGroupURL = nil;
                    for (NSString *entitledGroup in hostEntitledAppGroups) {
                        NSURL *candidate = ((NSURL *(*)(id, SEL, NSString *))originalGroupContainer)([NSFileManager defaultManager],
                            @selector(containerURLForSecurityApplicationGroupIdentifier:), entitledGroup);
                        if (candidate && candidate.path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:candidate.path]) {
                            realSystemAppGroupURL = candidate;
                            realSystemAppGroupID = [entitledGroup copy];
                            writeBootLog(@"✅ 解析到宿主真实系统 App Group 容器: %@ -> %@", entitledGroup, candidate.path);
                            break;
                        }
                    }
                    if (realSystemAppGroupURL.path.length > 0) {
                        // LiveContainer 从 [LCSharedUtils appGroupID] 解析真实系统 App Group 根目录作为 lcAppGroupPath，
                        // 并在此下创建 LiveContainer/Data/AppGroup/<guest-group-id>，供 WQ Files (worse_query) 访问系统共享容器。
                        gnoixAppGroupPath = realSystemAppGroupURL.path;
                        NSString *legacyGuestAppGroupsPath = [docs stringByAppendingPathComponent:@"LiveContainer/Data/AppGroup"];
                        NSString *authorizedGuestAppGroupsPath = [[realSystemAppGroupURL.path
                            stringByAppendingPathComponent:@"LiveContainer/Data"] stringByAppendingPathComponent:@"AppGroup"];
                        GnoixMergeDirectoryContents(legacyGuestAppGroupsPath, authorizedGuestAppGroupsPath);
                        NSError *authorizedDirectoryError = nil;
                        [[NSFileManager defaultManager] createDirectoryAtPath:authorizedGuestAppGroupsPath
                                                  withIntermediateDirectories:YES
                                                                   attributes:nil
                                                                        error:&authorizedDirectoryError];
                        if (authorizedDirectoryError) {
                            writeBootLog(@"⚠️ 创建真实 AppGroup 客态目录失败 path=%@ error=%@", authorizedGuestAppGroupsPath, authorizedDirectoryError);
                        }
                        writeBootLog(@"✅ LiveContainer AppGroup 根目录使用系统授权容器: %@", gnoixAppGroupPath);
                    } else {
                        writeBootLog(@"⚠️ 未找到可用的真实 AppGroup 容器，LiveContainer 暂时回退至 Documents: %@", gnoixAppGroupPath);
                    }

                    IMP redirectedGroupContainer = imp_implementationWithBlock(^NSURL *(NSFileManager *self, NSString *groupIdentifier) {
                        if (!groupIdentifier || groupIdentifier.length == 0) return nil;
                        if ([groupIdentifier isEqualToString:gnoixAppGroupID]) {
                            return [NSURL fileURLWithPath:gnoixAppGroupPath isDirectory:YES];
                        }
                        NSURL *nativeURL = ((NSURL *(*)(id, SEL, NSString *))originalGroupContainer)(self,
                            @selector(containerURLForSecurityApplicationGroupIdentifier:), groupIdentifier);
                        if (nativeURL) {
                            return nativeURL;
                        }
                        if (realSystemAppGroupURL) {
                            return realSystemAppGroupURL;
                        }
                        return nil;
                    });
                    method_setImplementation(groupContainerMethod, redirectedGroupContainer);
                }

                // 1. Hook LiveContainerShared methods for Gnoix's JIT-less and App Group setup.
                Class sharedUtilsClass = NSClassFromString(@"LCSharedUtils");
                if (sharedUtilsClass) {
                    // Hook certificatePassword: 提供证书密码供 JITLess 模式签名校验
                    Method origCertPass = class_getClassMethod(sharedUtilsClass, @selector(certificatePassword));
                    if (origCertPass) {
                        method_setImplementation(origCertPass, imp_implementationWithBlock(^id(id self) {
                            NSString *pass = [[NSUserDefaults standardUserDefaults] stringForKey:@"LCCertificatePassword"];
                            if (!pass || pass.length == 0) {
                                pass = @"password";
                            }
                            return pass;
                        }));
                        BOOL isJITActive = gnoix_isJITEnabled();
                        BOOL ignoreJIT = [[NSUserDefaults standardUserDefaults] boolForKey:@"LCIgnoreJITOnLaunch"];
                        if (!ignoreJIT && isJITActive) {
                            NSLog(@"[GnoixContainer] ⚡️ 检测到已持有真 JIT 权限，LiveContainer 将以 JIT 极速模式执行");
                        } else {
                            NSLog(@"[GnoixContainer] ✅ 启用 JITLess 免 JIT 容器模式");
                        }
                    }
                    
                    // 优先返回宿主真实已授权的系统 App Group ID（与 SecTaskCopyValueForEntitlement 一致），
                    // 这样 LiveContainer 的 NSFileManager+GuestHooks 在比对
                    // [groupIdentifier isEqualToString:[LCSharedUtils appGroupID]] 时才会命中并返回真实系统容器根路径，
                    // 而不会误重定向到 LiveContainer/Data/AppGroup/<groupID> 假子目录。
                    // 若当前包未签出真实系统 App Group，再退回合成组 ID。
                    NSString *effectiveLCAppGroupID = realSystemAppGroupID ?: gnoixAppGroupID;
                    Method origAppGroupId = class_getClassMethod(sharedUtilsClass, @selector(appGroupID));
                    if (origAppGroupId) {
                        method_setImplementation(origAppGroupId, imp_implementationWithBlock(^NSString *(id self) {
                            return effectiveLCAppGroupID;
                        }));
                    }
                    
                    Method origAppGroupPath = class_getClassMethod(sharedUtilsClass, @selector(appGroupPath));
                    if (origAppGroupPath) {
                        method_setImplementation(origAppGroupPath, imp_implementationWithBlock(^NSURL *(id self) {
                            return [NSURL fileURLWithPath:gnoixAppGroupPath isDirectory:YES];
                        }));
                    }

                    // 关键根因修复 (BUG-20261126-200620-614AC4)：
                    // 屏蔽 containerLock.plist 跨进程误锁（与 LiveProcess/main.m 一致），防止此前多任务或异常退出残留的锁
                    // 导致 LiveContainerMain 误判容器仍被占用而跳过 invokeAppMain 直接闪退。
                    SEL getLockSel = sel_registerName("getContainerUsingLCSchemeWithFolderName:");
                    Method origGetLock = class_getClassMethod(sharedUtilsClass, getLockSel);
                    if (origGetLock) {
                        method_setImplementation(origGetLock, imp_implementationWithBlock(^id(id self, NSString *folderName) {
                            (void)self; (void)folderName;
                            return nil;
                        }));
                    }
                }
                
                // 2. 将 LiveContainer 的共享 UserDefaults 强制重定向至标准 standardUserDefaults
                Class nudClass = [NSUserDefaults class];
                Method origSharedDefaults = class_getClassMethod(nudClass, @selector(lcSharedDefaults));
                if (origSharedDefaults) {
                    method_setImplementation(origSharedDefaults, imp_implementationWithBlock(^NSUserDefaults *(id self) {
                        return [NSUserDefaults standardUserDefaults];
                    }));
                    NSLog(@"[GnoixContainer] ✅ 成功重定向 [NSUserDefaults lcSharedDefaults] -> standardUserDefaults");
                }
                
                NSString *lcAppInfoPath = [expectedAppPath stringByAppendingPathComponent:@"LCAppInfo.plist"];
                NSMutableDictionary *mutableGuestLCInfo = [([NSDictionary dictionaryWithContentsOfFile:lcAppInfoPath] ?: @{}) mutableCopy];
                NSDictionary *earlyGuestInfoPlist = [NSDictionary dictionaryWithContentsOfFile:[expectedAppPath stringByAppendingPathComponent:@"Info.plist"]] ?: @{};
                BOOL guestHasSceneManifest = (earlyGuestInfoPlist[@"UIApplicationSceneManifest"] != nil);
                BOOL lcInfoDirty = NO;
                if (![mutableGuestLCInfo[@"fixFilePicker"] boolValue] ||
                    ![mutableGuestLCInfo[@"fixFilePickerNew"] boolValue] ||
                    ![mutableGuestLCInfo[@"doSymlinkInbox"] boolValue]) {
                    mutableGuestLCInfo[@"fixFilePicker"] = @YES;
                    mutableGuestLCInfo[@"fixFilePickerNew"] = @YES;
                    mutableGuestLCInfo[@"doSymlinkInbox"] = @YES;
                    lcInfoDirty = YES;
                }
                // 对齐官方 LiveContainer (Dyld.m spoofSDKVersion)：
                // 主二进制保留原生 sdk 27.2（宿主界面完整保持 iOS 27 液态玻璃风格），
                // 对无 UIApplicationSceneManifest 的客态 App（如 AniCh / Lanerc / 企业微信等），
                // 自动启用官方 LiveContainerShared 的 dyld_program_sdk_at_least 伪装为 iOS 18.5 (0x00120500)，
                // 彻底避免 iOS 27 UIKitCore 强制校验 UIScene 触发 SIGTRAP(5) 秒退！
                if (!guestHasSceneManifest && [mutableGuestLCInfo[@"spoofSDKVersion"] unsignedIntValue] == 0) {
                    mutableGuestLCInfo[@"spoofSDKVersion"] = @(0x00120500);
                    lcInfoDirty = YES;
                    writeBootLog(@"🛡️ 检测到客态无 UIApplicationSceneManifest，自动启用官方 spoofSDKVersion=18.5 (0x00120500) 避免 iOS 27 SIGTRAP");
                }
                if (lcInfoDirty) {
                    [mutableGuestLCInfo writeToFile:lcAppInfoPath atomically:YES];
                }
                NSDictionary *guestLCInfo = [mutableGuestLCInfo copy];
                NSString *earlyGuestBundleId = guestLCInfo[@"LCOrignalBundleIdentifier"] ?: earlyGuestInfoPlist[@"CFBundleIdentifier"] ?: selected;
                
                // 核心闭环：向 LiveContainerShared 强制注入全局 lcMainBundle、lcGuestAppId 与 guestAppInfo，
                // 彻底解决 TweakLoader 预载时因 lcGuestAppId 为 nil 而提前退出 _NSFMGuestHooksInit / _UIKitGuestHooksInit 的问题！
                NSBundle *realHostBundle = [NSBundle mainBundle];
                NSBundle * __strong *pMainBundle = (NSBundle * __strong *)dlsym(lcShared, "lcMainBundle");
                if (pMainBundle) {
                    *pMainBundle = realHostBundle;
                    NSLog(@"[GnoixContainer] ✅ 成功锁定 LiveContainerShared lcMainBundle 为宿主: %@", realHostBundle.bundlePath);
                }
                NSString * __strong *pMainBundlePath = (NSString * __strong *)dlsym(lcShared, "lcMainBundlePath");
                if (pMainBundlePath) {
                    *pMainBundlePath = realHostBundle.bundlePath;
                }
                NSDictionary * __strong *pGuestAppInfo = (NSDictionary * __strong *)dlsym(lcShared, "guestAppInfo");
                if (pGuestAppInfo) {
                    *pGuestAppInfo = guestLCInfo;
                }
                NSString * __strong *pGuestAppId = (NSString * __strong *)dlsym(lcShared, "lcGuestAppId");
                if (pGuestAppId && earlyGuestBundleId.length > 0) {
                    *pGuestAppId = earlyGuestBundleId;
                }

                // 在 NSUserDefaults 上挂载兜底防线，确保无论任何动态库在任何阶段调用 +lcMainBundle / +lcGuestAppId 均绝对返回正确值
                NSBundle *capturedHostBundle = realHostBundle;
                Method origLcMain = class_getClassMethod(nudClass, @selector(lcMainBundle));
                if (origLcMain) {
                    method_setImplementation(origLcMain, imp_implementationWithBlock(^NSBundle *(id self) {
                        return capturedHostBundle;
                    }));
                } else {
                    class_addMethod(object_getClass(nudClass), @selector(lcMainBundle), imp_implementationWithBlock(^NSBundle *(id self) {
                        return capturedHostBundle;
                    }), "@16@0:8");
                }
                Method origGuestInfo = class_getClassMethod(nudClass, @selector(guestAppInfo));
                if (origGuestInfo) {
                    method_setImplementation(origGuestInfo, imp_implementationWithBlock(^NSDictionary *(id self) {
                        return guestLCInfo;
                    }));
                }
                NSString *capturedGuestBundleId = earlyGuestBundleId;
                Method origGuestAppIdMethod = class_getClassMethod(nudClass, NSSelectorFromString(@"lcGuestAppId"));
                if (origGuestAppIdMethod && capturedGuestBundleId.length > 0) {
                    method_setImplementation(origGuestAppIdMethod, imp_implementationWithBlock(^NSString *(id self) {
                        return capturedGuestBundleId;
                    }));
                }
                
                // 多重防御：同时向各种潜在 AppGroup Suite 及标准 Defaults 写入证书密码，确保 LiveContainer JITLess 全链路通过
                NSString *certPass = [[NSUserDefaults standardUserDefaults] stringForKey:@"LCCertificatePassword"];
                if (!certPass || certPass.length == 0) {
                    certPass = @"password";
                }
                [[NSUserDefaults standardUserDefaults] setObject:certPass forKey:@"LCCertificatePassword"];
                NSArray<NSString *> *targetSuites = @[
                    @"Unknown",
                    gnoixAppGroupID ?: @"group.cn.oily.gnoix.lcdata",
                    @"group.cn.oily.gnoix.lcdata",
                    @"group.com.kdt.livecontainer.shared"
                ];
                for (NSString *sName in targetSuites) {
                    [[[NSUserDefaults alloc] initWithSuiteName:sName] setObject:certPass forKey:@"LCCertificatePassword"];
                }
                for (NSString *entitledGroup in hostEntitledAppGroups) {
                    [[[NSUserDefaults alloc] initWithSuiteName:entitledGroup] setObject:certPass forKey:@"LCCertificatePassword"];
                }
                
                int (*lcMain)(int argc, char *argv[]) = (int (*)(int, char*[]))dlsym(lcShared, "LiveContainerMain");
                if (lcMain) {
                    NSDictionary *guestInfoPlist = [NSDictionary dictionaryWithContentsOfFile:[expectedAppPath stringByAppendingPathComponent:@"Info.plist"]] ?: @{};
                    NSString *bundleTweakLoader = [bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"];
                    
                    BOOL isJITActive = gnoix_isJITEnabled();
                    BOOL ignoreJIT = [[NSUserDefaults standardUserDefaults] boolForKey:@"LCIgnoreJITOnLaunch"];
                    writeBootLog(@"Guest 启动配置 requestID=%@ app=%@ JITActive=%d ignoreJIT=%d patchRevision=%@ segCountMismatch=%@ dontInjectTweakLoader=%@ dontLoadTweakLoader=%@ tweakLoaderExists=%d hasSceneManifest=%d",
                                 launchRequestID,
                                 selected,
                                 isJITActive,
                                 ignoreJIT,
                                 guestLCInfo[@"LCPatchRevision"] ?: @"nil",
                                 guestLCInfo[@"segCountMismatch"] ?: @"nil",
                                 guestLCInfo[@"dontInjectTweakLoader"] ?: @"nil",
                                 guestLCInfo[@"dontLoadTweakLoader"] ?: @"nil",
                                 [[NSFileManager defaultManager] fileExistsAtPath:bundleTweakLoader],
                                 (guestInfoPlist[@"UIApplicationSceneManifest"] != nil));
                    writeBootLog(@"成功载入 LiveContainerMain (纯净空壳模式，零宿主业务库污染)，requestID=%@ pid=%d，正在进入容器 Guest App 沙盒环境...", launchRequestID, getpid());

                    // 确保客态应用自身与 Frameworks 目录下存在 TweakLoader 与 CydiaSubstrate 软链接，
                    // 彻底解决内置插件 (如 libsbustrawe.dylib) 寻找 @executable_path/Frameworks/CydiaSubstrate.framework 报 Library not loaded 闪退！
                    NSString *appFwDir = [expectedAppPath stringByAppendingPathComponent:@"Frameworks"];
                    [[NSFileManager defaultManager] createDirectoryAtPath:appFwDir withIntermediateDirectories:YES attributes:nil error:nil];
                    
                    // 1. TweakLoader.dylib 依赖保障：
                    // 注意：客态 Frameworks/TweakLoader.dylib 必须是独立的物理副本，并由切片独立代码签名保护，
                    // 严禁在此创建指向宿主的软链接！若为软链接，多任务独立扩展进程加载时会因签名信任域隔离直接报
                    // "Library not loaded: @loader_path/Frameworks/TweakLoader.dylib (code signature invalid, errno=1)" 闪退。
                    NSString *linkTweakFw = [appFwDir stringByAppendingPathComponent:@"TweakLoader.dylib"];
                    NSString *linkTweakApp = [expectedAppPath stringByAppendingPathComponent:@"TweakLoader.dylib"];
                    NSDictionary *fwAttrs = [[NSFileManager defaultManager] attributesOfItemAtPath:linkTweakFw error:nil];
                    if ([fwAttrs[NSFileType] isEqualToString:NSFileTypeSymbolicLink]) {
                        [[NSFileManager defaultManager] removeItemAtPath:linkTweakFw error:nil];
                    }
                    NSDictionary *appAttrs = [[NSFileManager defaultManager] attributesOfItemAtPath:linkTweakApp error:nil];
                    if ([appAttrs[NSFileType] isEqualToString:NSFileTypeSymbolicLink]) {
                        [[NSFileManager defaultManager] removeItemAtPath:linkTweakApp error:nil];
                    }

                    // 2. CydiaSubstrate.framework 依赖保障 (优先确保真实物理文件存在，彻底消除 broken symlink 导致的 Library not loaded 闪退)
                    NSString *bundleSubstrate = [bundlePath stringByAppendingPathComponent:@"Frameworks/CydiaSubstrate.framework"];
                    NSString *bundleSubstrateDylib = [bundleSubstrate stringByAppendingPathComponent:@"CydiaSubstrate"];
                    NSString *linkSubstrateFw = [appFwDir stringByAppendingPathComponent:@"CydiaSubstrate.framework"];
                    NSString *linkSubstrateApp = [expectedAppPath stringByAppendingPathComponent:@"CydiaSubstrate.framework"];
                    if ([[NSFileManager defaultManager] fileExistsAtPath:bundleSubstrate]) {
                        NSString *targetDylib = [linkSubstrateFw stringByAppendingPathComponent:@"CydiaSubstrate"];
                        if (![[NSFileManager defaultManager] fileExistsAtPath:targetDylib]) {
                            [[NSFileManager defaultManager] removeItemAtPath:linkSubstrateFw error:nil];
                            NSError *cpErr = nil;
                            if (![[NSFileManager defaultManager] copyItemAtPath:bundleSubstrate toPath:linkSubstrateFw error:&cpErr]) {
                                [[NSFileManager defaultManager] createSymbolicLinkAtPath:linkSubstrateFw withDestinationPath:bundleSubstrate error:nil];
                            }
                        }
                        [[NSFileManager defaultManager] removeItemAtPath:linkSubstrateApp error:nil];
                        [[NSFileManager defaultManager] createSymbolicLinkAtPath:linkSubstrateApp withDestinationPath:bundleSubstrate error:nil];
                        
                        // 预先全局锁定 CydiaSubstrate 句柄，向系统暴露 Substrate 基础符号
                        if ([[NSFileManager defaultManager] fileExistsAtPath:bundleSubstrateDylib]) {
                            void *csHandle = dlopen([bundleSubstrateDylib UTF8String], RTLD_NOW | RTLD_GLOBAL);
                            NSLog(@"[GnoixContainer] 🛡️ 提前全局锁定 CydiaSubstrate 句柄: %p", csHandle);
                        }
                    }

                    // 对齐官方 LiveContainer：确保 Documents/Tweaks 与 Documents/LiveContainer/Tweaks 双路径 TweakLoader.dylib 软链接就绪
                    if ([[NSFileManager defaultManager] fileExistsAtPath:bundleTweakLoader]) {
                        NSString *tweaksDir1 = [docs stringByAppendingPathComponent:@"Tweaks"];
                        NSString *tweaksDir2 = [docs stringByAppendingPathComponent:@"LiveContainer/Tweaks"];
                        [[NSFileManager defaultManager] createDirectoryAtPath:tweaksDir1 withIntermediateDirectories:YES attributes:nil error:nil];
                        [[NSFileManager defaultManager] createDirectoryAtPath:tweaksDir2 withIntermediateDirectories:YES attributes:nil error:nil];

                        NSString *link1 = [tweaksDir1 stringByAppendingPathComponent:@"TweakLoader.dylib"];
                        NSString *link2 = [tweaksDir2 stringByAppendingPathComponent:@"TweakLoader.dylib"];
                        [[NSFileManager defaultManager] removeItemAtPath:link1 error:nil];
                        [[NSFileManager defaultManager] removeItemAtPath:link2 error:nil];
                        [[NSFileManager defaultManager] createSymbolicLinkAtPath:link1 withDestinationPath:bundleTweakLoader error:nil];
                        [[NSFileManager defaultManager] createSymbolicLinkAtPath:link2 withDestinationPath:bundleTweakLoader error:nil];
                    }
                    
                    // 对齐官方 LiveContainer 与 LiveProcess：LC_GLOBAL_TWEAKS_FOLDER 指向全局 Documents/Tweaks，LCTweakFolder 指向应用独立插件目录
                    NSString *globalTweaksDir = docs.length > 0 ? [docs stringByAppendingPathComponent:@"Tweaks"] : @"";
                    if (globalTweaksDir.length > 0) {
                        setenv("LC_GLOBAL_TWEAKS_FOLDER", [globalTweaksDir UTF8String], 1);
                    }
                    NSString *tweaksFolder = guestLCInfo[@"LCTweakFolder"];
                    if ([tweaksFolder isKindOfClass:[NSString class]] && tweaksFolder.length > 0) {
                        setenv("LCTweakFolder", [tweaksFolder UTF8String], 1);
                    }

                    // 防止 Tweaks 目录内残留失效或缺少 Info.plist 的 CydiaSubstrate.framework 导致 TweakLoader 弹窗报错
                    // （宿主 Frameworks/CydiaSubstrate.framework 已在上方全局预载，Tweaks 目录绝不需要重复放它）
                    NSMutableArray<NSString *> *tweakDirsToSanitize = [NSMutableArray array];
                    if (docs.length > 0) {
                        [tweakDirsToSanitize addObject:[docs stringByAppendingPathComponent:@"Tweaks"]];
                        [tweakDirsToSanitize addObject:[docs stringByAppendingPathComponent:@"LiveContainer/Tweaks"]];
                    }
                    if ([tweaksFolder isKindOfClass:[NSString class]] && tweaksFolder.length > 0) {
                        [tweakDirsToSanitize addObject:tweaksFolder];
                    }
                    for (NSString *tDir in tweakDirsToSanitize) {
                        NSString *straySubstrate = [tDir stringByAppendingPathComponent:@"CydiaSubstrate.framework"];
                        if ([[NSFileManager defaultManager] attributesOfItemAtPath:straySubstrate error:nil] != nil) {
                            [[NSFileManager defaultManager] removeItemAtPath:straySubstrate error:nil];
                            NSLog(@"[GnoixContainer] 🧹 已清理插件目录冗余的 CydiaSubstrate.framework: %@", straySubstrate);
                        }
                    }
                    
                    // 官方对齐 doSymlinkInbox：确保客态沙盒 Documents/Inbox 存在，并将宿主根 Documents/Inbox 软链接互通
                    if (docs.length > 0 && selectedContainer.length > 0) {
                        NSString *guestDocsDir = [docs stringByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@/Documents", selectedContainer]];
                        NSString *guestInboxDir = [guestDocsDir stringByAppendingPathComponent:@"Inbox"];
                        NSString *hostInboxDir = [docs stringByAppendingPathComponent:@"Inbox"];
                        [[NSFileManager defaultManager] createDirectoryAtPath:guestInboxDir withIntermediateDirectories:YES attributes:nil error:nil];
                        
                        BOOL isDir = NO;
                        if ([[NSFileManager defaultManager] fileExistsAtPath:hostInboxDir isDirectory:&isDir]) {
                            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:hostInboxDir error:nil];
                            if (![attrs[NSFileType] isEqualToString:NSFileTypeSymbolicLink]) {
                                NSArray *oldFiles = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:hostInboxDir error:nil];
                                for (NSString *sub in oldFiles) {
                                    NSString *src = [hostInboxDir stringByAppendingPathComponent:sub];
                                    NSString *dst = [guestInboxDir stringByAppendingPathComponent:sub];
                                    [[NSFileManager defaultManager] moveItemAtPath:src toPath:dst error:nil];
                                }
                                [[NSFileManager defaultManager] removeItemAtPath:hostInboxDir error:nil];
                            } else {
                                [[NSFileManager defaultManager] removeItemAtPath:hostInboxDir error:nil];
                            }
                        }
                        [[NSFileManager defaultManager] createSymbolicLinkAtPath:hostInboxDir withDestinationPath:guestInboxDir error:nil];
                        writeBootLog(@"📂 成功建立宿主 Documents/Inbox -> 客态沙盒 Inbox 软链接互通: %@", guestInboxDir);
                    }

                    if (crashGuardPath) {
                        [@"running" writeToFile:crashGuardPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                            [[NSFileManager defaultManager] removeItemAtPath:crashGuardPath error:nil];
                        });
                    }

                    setupGuestCrashReporter();
                    id switcherPref = [defaults objectForKey:@"GnoixContainer_SingleTaskQuickSwitcher"];
                    g_singleTaskSwitcherEnabled = (switcherPref == nil) ? YES : [switcherPref boolValue];
                    g_hostBundlePathForGuest = [bundlePath copy];
                    g_globalTweaksFolderForGuest = [globalTweaksDir copy];
                    g_guestLCInfoForGuest = [guestLCInfo copy];
                    if (bundlePath.length > 0) {
                        g_guestUIKitHooksArmed = YES;
                        _dyld_register_func_for_add_image(gnoix_dyldImageAddedForGuest);
                    }
                    int exitCode = lcMain(argc, argv);
                    if (crashGuardPath) {
                        [[NSFileManager defaultManager] removeItemAtPath:crashGuardPath error:nil];
                    }
                    NSString *err = [defaults stringForKey:@"error"];
                    writeBootLog(@"⚠️ LiveContainerMain 退出 requestID=%@ pid=%d 返回码: %d, 错误详情: %@", launchRequestID, getpid(), exitCode, err);
                    // 容器应用退出了，清理环境并正常退出进程，保证下次由 SpringBoard 冷启动正常进入宿主
                    [defaults removeObjectForKey:@"selected"];
                    [defaults removeObjectForKey:@"selectedContainer"];
                    [defaults removeObjectForKey:@"lastLaunchDataUUID"];
                    [defaults removeObjectForKey:@"GnoixContainerLaunchRequestID"];
                    [defaults removeObjectForKey:@"GnoixContainerLaunchRequestTime"];
                    [defaults synchronize];
                    exit(exitCode);
                } else {
                    writeBootLog(@"⚠️ 无法在 LiveContainerShared 中定位 LiveContainerMain 符号");
                    [defaults removeObjectForKey:@"selected"];
                    [defaults removeObjectForKey:@"selectedContainer"];
                    [defaults removeObjectForKey:@"GnoixContainerLaunchRequestID"];
                    [defaults removeObjectForKey:@"GnoixContainerLaunchRequestTime"];
                    [defaults synchronize];
                }
            } else {
                writeBootLog(@"⚠️ 无法加载 LiveContainerShared.framework: %s", dlerror());
                [defaults removeObjectForKey:@"selected"];
                [defaults removeObjectForKey:@"selectedContainer"];
                [defaults removeObjectForKey:@"GnoixContainerLaunchRequestID"];
                [defaults removeObjectForKey:@"GnoixContainerLaunchRequestTime"];
                [defaults synchronize];
            }
        }

        // 2. 检查是否有容器崩溃/退出后的错误记录
        NSString *lastError = [defaults stringForKey:@"error"];
        if (lastError && lastError.length > 0) {
            writeBootLog(@"⚠️ 检测到上次容器运行异常记录: %@", lastError);
            if ([lastError containsString:@"code signature invalid"] || [lastError containsString:@"errno=1"]) {
                [defaults setBool:YES forKey:@"GnoixContainer_PendingCodeSignInvalidation"];
            }
            // 转移至 lastReportedContainerError 供容器管理界面读取，并清理原生 error 避免污染下次启动
            [defaults setObject:lastError forKey:@"lastReportedContainerError"];
            [defaults removeObjectForKey:@"error"];
            [defaults synchronize];
        } else {
            if ([defaults boolForKey:@"Gnoix_HostResignCompletedPendingRestart"]) {
            writeBootLog(@"🎉 全新重签的 Gnoix 宿主实例已成功启动，已全面加载新证书与描述文件！");
            [defaults removeObjectForKey:@"Gnoix_HostResignCompletedPendingRestart"];
            [defaults synchronize];
        }
        writeBootLog(@"正常进入 Gnoix 原生主界面");
        }
        
        // 3. 正常启动 Gnoix 原生主程序 (按需 dlopen GnoixHostUI.framework，客态模式下永不加载)
        return GnoixLaunchHostUI(argc, argv);
    }
}
