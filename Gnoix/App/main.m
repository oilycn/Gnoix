#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <sys/utsname.h>
#import <dlfcn.h>
#import <sys/stat.h>
#import <unistd.h>
#import <fcntl.h>
#import <stdio.h>
#import <string.h>
#import <time.h>
#import <limits.h>
#import <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/fat.h>
#include <sys/mman.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <execinfo.h>
#import <signal.h>
#import <mach/mach.h>
#import <sys/ucontext.h>
#import <pthread.h>
#include <stdbool.h>

// MARK: - 从 Keychain 私有组读取免 JIT 证书密码（停用 UserDefaults / AppGroup 明文密码）
static NSString *gnoix_readJITLessCertPasswordFromKeychain(void) {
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

// MARK: - 客态 Keychain 命名空间隔离（同步安装 + 宿主防误删 + 返回值剥离后缀）
typedef void (*GnoixKCRebindSymbolFn)(const void *targetHeader, void *replacee, void *replacement, bool (*exceptionFilter)(const void *header));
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
            NSLog(@"[GnoixKC] 🛡️ 已拦截无条件通配删除（非密码类）");
            return errSecItemNotFound;
        }
        mapped[@"alis"] = gGnoixKCContainerUUID;
    }
    return gOrigSecItemDelete((__bridge CFDictionaryRef)mapped);
}

static BOOL GnoixInstallKeychainIsolation(GnoixKCRebindSymbolFn rebind, NSString *containerUUID) {
    static BOOL sInstalled = NO;
    if (sInstalled) return YES;
    if (!rebind || ![containerUUID isKindOfClass:[NSString class]] || containerUUID.length == 0) {
        NSLog(@"[GnoixKC] ⚠️ containerUUID 为空，跳过命名空间隔离安装（客态 Keychain 将不隔离）");
        return NO;
    }
    void *sec = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW);
    if (!sec) {
        NSLog(@"[GnoixKC] ⚠️ dlopen Security.framework 失败，跳过命名空间隔离");
        return NO;
    }
    gOrigSecItemAdd = (OSStatus (*)(CFDictionaryRef, CFTypeRef *))dlsym(sec, "SecItemAdd");
    gOrigSecItemCopyMatching = (OSStatus (*)(CFDictionaryRef, CFTypeRef *))dlsym(sec, "SecItemCopyMatching");
    gOrigSecItemUpdate = (OSStatus (*)(CFDictionaryRef, CFDictionaryRef))dlsym(sec, "SecItemUpdate");
    gOrigSecItemDelete = (OSStatus (*)(CFDictionaryRef))dlsym(sec, "SecItemDelete");
    if (!gOrigSecItemAdd || !gOrigSecItemCopyMatching || !gOrigSecItemUpdate || !gOrigSecItemDelete) {
        NSLog(@"[GnoixKC] ⚠️ dlsym SecItem* 符号不全，跳过命名空间隔离");
        return NO;
    }
    gGnoixKCContainerUUID = [containerUUID copy];
    rebind(NULL, (void *)gOrigSecItemAdd, (void *)GnoixHookSecItemAdd, GnoixKCExceptionFilter);
    rebind(NULL, (void *)gOrigSecItemCopyMatching, (void *)GnoixHookSecItemCopyMatching, GnoixKCExceptionFilter);
    rebind(NULL, (void *)gOrigSecItemUpdate, (void *)GnoixHookSecItemUpdate, GnoixKCExceptionFilter);
    rebind(NULL, (void *)gOrigSecItemDelete, (void *)GnoixHookSecItemDelete, GnoixKCExceptionFilter);
    sInstalled = YES;
    NSLog(@"[GnoixKC] 🔐 命名空间隔离已同步安装 container=%@", gGnoixKCContainerUUID);
    return YES;
}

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
        // 此处仅恢复被官方 TweakLoader.m unsetenv 的环境变量（同时兼容 LC_TWEAKS_FOLDER_ROOT 与旧版 LC_GLOBAL_TWEAKS_FOLDER），并按需加载 GnoixTweakLoader.dylib。
        if (g_globalTweaksFolderForGuest.length > 0) {
            setenv("LC_TWEAKS_FOLDER_ROOT", g_globalTweaksFolderForGuest.fileSystemRepresentation, 1);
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
            // 宿主上次加载 CustomSwitcher.dylib 期间闪退时跳过自定义插件，优先回退内置 LCSwitcher 保证可启动
            BOOL skipCustomSwitcherForCrashGuard = [[NSUserDefaults standardUserDefaults] boolForKey:@"GnoixSwitcherPlugin_CustomLoadAttemptInProgress"];
            if (skipCustomSwitcherForCrashGuard) {
                writeBootLog(@"🛡️ 检测到自定义侧边栏插件上次加载闪退记录，单开模式跳过 CustomSwitcher.dylib 并回退内置 LCSwitcher");
            }
            if (!skipCustomSwitcherForCrashGuard && customDylibPath.length > 0 && [fm fileExistsAtPath:customDylibPath]) {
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

static NSArray<NSString *> *gnoixShareCandidateAppGroupIDs(void) {
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    void (^add)(NSString *) = ^(NSString *gid) {
        if (gid.length == 0) return;
        if (![ids containsObject:gid]) [ids addObject:gid];
    };

    // 1. 宿主内嵌描述文件声明的 App Group
    NSBundle *b = [NSBundle mainBundle];
    NSArray<NSURL *> *provURLs = @[
        [b URLForResource:@"embedded" withExtension:@"mobileprovision"] ?: [NSURL fileURLWithPath:@"/nonexistent"],
        [[b bundleURL] URLByAppendingPathComponent:@"embedded.mobileprovision"],
        [[[b bundleURL] URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"embedded.mobileprovision"]
    ];
    for (NSURL *url in provURLs) {
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (!data.length) continue;
        NSRange start = [data rangeOfData:[@"<?xml" dataUsingEncoding:NSUTF8StringEncoding] options:0 range:NSMakeRange(0, data.length)];
        if (start.location == NSNotFound) continue;
        NSRange end = [data rangeOfData:[@"</plist>" dataUsingEncoding:NSUTF8StringEncoding] options:NSDataSearchBackwards range:NSMakeRange(start.location, data.length - start.location)];
        if (end.location == NSNotFound) continue;
        NSData *plistData = [data subdataWithRange:NSMakeRange(start.location, NSMaxRange(end) - start.location)];
        id plist = [NSPropertyListSerialization propertyListWithData:plistData options:0 format:nil error:nil];
        if (![plist isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *ent = plist[@"Entitlements"];
        if (![ent isKindOfClass:[NSDictionary class]]) continue;
        NSArray *groups = ent[@"com.apple.security.application-groups"];
        if ([groups isKindOfClass:[NSArray class]]) {
            for (id g in groups) {
                if ([g isKindOfClass:[NSString class]]) add(g);
            }
        }
    }

    // 2. SecTask 当前授权
    GnoixSecTaskRef task = SecTaskCreateFromSelf(NULL);
    if (task) {
        CFTypeRef value = SecTaskCopyValueForEntitlement(task, CFSTR("com.apple.security.application-groups"), NULL);
        if (value && CFGetTypeID(value) == CFArrayGetTypeID()) {
            for (id g in (__bridge NSArray *)value) {
                if ([g isKindOfClass:[NSString class]]) add(g);
            }
        }
        if (value) CFRelease(value);
        CFRelease(task);
    }

    // 3. 已知命名规则兜底
    NSString *hostID = [[NSBundle mainBundle] bundleIdentifier] ?: @"cn.oily.gnoix";
    if (hostID.length > 0) {
        add([@"group." stringByAppendingString:hostID]);
        NSArray<NSString *> *parts = [hostID componentsSeparatedByString:@"."];
        if (parts.count >= 2) {
            NSString *last = parts.lastObject;
            NSString *base = [[parts subarrayWithRange:NSMakeRange(0, parts.count - 1)] componentsJoinedByString:@"."];
            add([@"group." stringByAppendingString:base]);
            if (last.length == 10) {
                add([NSString stringWithFormat:@"group.%@.%@", base, last.lowercaseString]);
            }
        }
    }
    for (NSString *g in @[@"group.cn.oily.gnoix.lcdata", @"group.cn.oily.gnoix", @"group.cn.oily.Gnoix", @"group.com.kdt.livecontainer.shared"]) {
        add(g);
    }
    return ids;
}

static NSArray<NSURL *> *gnoixShareAccessibleGroupContainers(void) {
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *gid in gnoixShareCandidateAppGroupIDs()) {
        NSURL *url = [[NSFileManager defaultManager] containerURLForSecurityApplicationGroupIdentifier:gid];
        if (!url.path.length) continue;
        NSString *key = [url standardizedURL].path;
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        [urls addObject:url];
    }
    return urls;
}

static void gnoixShareRemoveRequestFiles(NSArray<NSURL *> *files) {
    for (NSURL *f in files) {
        [[NSFileManager defaultManager] removeItemAtURL:f error:nil];
    }
}

static NSDictionary *gnoixShareLoadFreshLaunchRequest(NSArray<NSURL *> **outFiles) {
    NSMutableArray<NSURL *> *existingFiles = [NSMutableArray array];
    NSDictionary *result = nil;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    for (NSURL *container in gnoixShareAccessibleGroupContainers()) {
        NSURL *reqURL = [container URLByAppendingPathComponent:@"GnoixLaunchRequest.json"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:reqURL.path]) continue;
        [existingFiles addObject:reqURL];
        NSData *data = [NSData dataWithContentsOfURL:reqURL];
        if (!data.length) continue;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *dict = obj;
        NSTimeInterval ts = [dict[@"timestamp"] doubleValue];
        if (ts <= 0 || now - ts > 8.0 || ts > now + 5.0) continue;
        NSString *folder = dict[@"folderName"];
        NSString *uuid = dict[@"dataUUID"];
        if (![folder isKindOfClass:[NSString class]] || folder.length == 0) continue;
        if (![uuid isKindOfClass:[NSString class]] || uuid.length == 0) continue;
        if (!result) result = dict;
    }
    if (outFiles) *outFiles = existingFiles;
    return result;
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

static void lc_log_crash_diagnostics(int sig, siginfo_t *info, void *context) {
    (void)sig; (void)info;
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
        writeBootLog(@"🧪 [CRASH-CTX] pc=%p lr=%p sp=%p x0=%p x1=%p x19=%p x20=%p x21=%p", (void *)(uintptr_t)pc, (void *)(uintptr_t)lr, (void *)(uintptr_t)sp, (void *)(uintptr_t)x0, (void *)(uintptr_t)x1, (void *)(uintptr_t)x19, (void *)(uintptr_t)x20, (void *)(uintptr_t)x21);
        // libdispatch 在 ___DISPATCH_WAIT_FOR_QUEUE__+0x26c 触发 brk 前执行 stp x20,x21,[sp,#-0x10]!，
        // 因此 [sp] 保存的是出错时 dispatch_sync 的目标队列 dq。安全读取并判断是否为 main queue。
        if (sp != 0) {
            uint64_t saved_x20 = 0;
            vm_size_t readOut = 0;
            kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)sp,
                sizeof(saved_x20), (vm_address_t)&saved_x20, &readOut);
            if (kr == KERN_SUCCESS && readOut == sizeof(saved_x20)) {
                uint64_t mainQ = (uint64_t)(uintptr_t)dispatch_get_main_queue();
                writeBootLog(@"🧪 [CRASH-DQ] x20=%p x1=%p mainQ=%p isMainQueue=%d", (void *)(uintptr_t)x20, (void *)(uintptr_t)x1, (void *)(uintptr_t)mainQ, (x20 == mainQ || x1 == mainQ));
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
            writeBootLog(@"🧪 [CRASH-IMG] %s base=%p", name, (void *)_dyld_get_image_header(i));
        }
    }
}

static void lc_crash_signal_handler(int sig, siginfo_t *info, void *context) {
    void *callstack[128];
    int frames = backtrace(callstack, 128);
    char **strs = backtrace_symbols(callstack, frames);
    
    writeBootLog(@"💥 [CRASH] 捕获到致命信号 %d (%s), 发生地址: %p", sig, strsignal(sig), info ? info->si_addr : NULL);
    lc_log_crash_diagnostics(sig, info, context);
    if (strs) {
        for (int i = 0; i < frames; ++i) {
            writeBootLog(@"   #%02d %s", i, strs[i]);
        }
        free(strs);
    }
    if (frames > 0) {
        for (int i = 0; i < frames && i < 16; ++i) {
            Dl_info dli;
            if (dladdr(callstack[i], &dli) && dli.dli_fbase && dli.dli_fname) {
                const char *slash = strrchr(dli.dli_fname, '/');
                const char *shortName = slash ? slash + 1 : dli.dli_fname;
                unsigned long long off = (unsigned long long)((uintptr_t)callstack[i] - (uintptr_t)dli.dli_fbase);
                long long symOff = dli.dli_saddr ? (long long)((uintptr_t)callstack[i] - (uintptr_t)dli.dli_saddr) : -1;
                writeBootLog(@"   #%02d img=%s base=%p off=0x%llx sym=%s symoff=%lld",
                             i, shortName, dli.dli_fbase, off, dli.dli_sname ? dli.dli_sname : "?", symOff);
            }
        }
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

static uint32_t gnoix_sdk_version_in_macho_slice(const uint8_t *slice, uint64_t limit) {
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

static uint32_t gnoix_guest_sdk_version_for_executable(NSString *path) {
    if (path.length == 0) return 0;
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
        sdk = gnoix_sdk_version_in_macho_slice(map, (uint64_t)st.st_size);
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
                sdk = gnoix_sdk_version_in_macho_slice(map + offset, size);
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
                sdk = gnoix_sdk_version_in_macho_slice(map + offset, size);
            }
        }
    }
    munmap((void *)map, (size_t)st.st_size);
    if (sdk != 0 && sdk < 0xb0000) sdk = 0xb0000;
    return sdk;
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

// MARK: - 单开内置 TXM / JIT 辅助调试器（纯 ObjC，避免在客态进程加载 GnoixHostUI.framework）

@interface GnoixSingleOpenNSExtension : NSObject
+ (nullable instancetype)extensionWithIdentifier:(NSString *)identifier error:(NSError **)error;
@property (nonatomic, copy, nullable) NSArray<NSString *> *preferredLanguages;
@property (nonatomic, copy, nullable) void (^requestCancellationBlock)(NSUUID *uuid, NSError * _Nullable error);
@property (nonatomic, copy, nullable) void (^requestInterruptionBlock)(NSUUID *uuid);
- (void)beginExtensionRequestWithInputItems:(nullable NSArray *)inputItems
                                 completion:(void (^)(NSUUID * _Nullable requestIdentifier))completion;
- (int)pidForRequestIdentifier:(NSUUID *)requestIdentifier;
- (void)_kill:(int)signal;
@end

static id g_singleOpenTXMHelperExtension = nil;
static NSUUID *g_singleOpenTXMHelperRequestID = nil;

static BOOL gnoix_deviceHasTXM(void) {
    NSOperatingSystemVersion ver = [NSProcessInfo processInfo].operatingSystemVersion;
    if (ver.majorVersion < 26) {
        return NO;
    }
    struct utsname systemInfo;
    uname(&systemInfo);
    NSString *hardware = [NSString stringWithUTF8String:systemInfo.machine] ?: @"";
    if (ver.majorVersion >= 27) {
        return ![hardware isEqualToString:@"iPad8,11"] && ![hardware isEqualToString:@"iPad8,12"];
    }
    NSString *prefix = nil;
    NSInteger minMajor = 0;
    NSInteger minMinor = 0;
    if ([hardware hasPrefix:@"iPad"]) {
        prefix = @"iPad";
        minMajor = 14;
        minMinor = 5;
    } else if ([hardware hasPrefix:@"iPhone"]) {
        prefix = @"iPhone";
        minMajor = 14;
        minMinor = 2;
    } else {
        return NO;
    }
    NSString *rest = [hardware substringFromIndex:prefix.length];
    NSArray<NSString *> *parts = [rest componentsSeparatedByString:@","];
    if (parts.count != 2) return NO;
    NSInteger hwMajor = parts[0].integerValue;
    NSInteger hwMinor = parts[1].integerValue;
    return (hwMajor > minMajor) || (hwMajor == minMajor && hwMinor >= minMinor);
}

static void gnoix_appendUniqueGroup(NSMutableArray *groups, id candidate) {
    if (![candidate isKindOfClass:[NSString class]]) return;
    NSString *str = (NSString *)candidate;
    if (str.length == 0 || [str containsString:@"*"] || [str isEqualToString:@"com.apple.token"]) return;
    if (![groups containsObject:str]) {
        [groups addObject:str];
    }
}

static NSData *gnoix_queryKeychainData(NSString *service, NSString *account, NSString *accessGroup) {
    NSMutableDictionary *query = [NSMutableDictionary dictionaryWithDictionary:@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: service,
        (__bridge id)kSecAttrAccount: account,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    }];
    if (accessGroup.length > 0) {
        query[(__bridge id)kSecAttrAccessGroup] = accessGroup;
    }
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status == errSecSuccess && result != NULL) {
        return CFBridgingRelease(result);
    }
    if (result != NULL) {
        CFRelease(result);
    }
    return nil;
}

static NSData *gnoix_decodePairingJSONFromRawData(NSData *rawData, BOOL expectBase64String) {
    if (rawData.length == 0) return nil;
    NSData *jsonData = rawData;
    if (expectBase64String) {
        NSString *b64 = [[NSString alloc] initWithData:rawData encoding:NSUTF8StringEncoding];
        if (b64.length == 0) return nil;
        jsonData = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
        if (jsonData.length == 0) return nil;
    }
    NSError *err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:&err];
    if (err || ![obj isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    return jsonData;
}

static NSData *gnoix_loadPairingJSONDataFromKeychain(void) {
    NSMutableArray *candidateGroups = [NSMutableArray array];

    // 1. 解析 embedded.mobileprovision
    NSString *profileTeamID = nil;
    NSString *profileAppID = nil;
    NSArray *profileGroups = @[];
    NSString *provPath = [[NSBundle mainBundle] pathForResource:@"embedded" ofType:@"mobileprovision"];
    if (!provPath) {
        provPath = [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"embedded.mobileprovision"];
    }
    if (provPath && [[NSFileManager defaultManager] fileExistsAtPath:provPath]) {
        NSData *provData = [NSData dataWithContentsOfFile:provPath];
        NSData *xmlStart = [@"<?xml" dataUsingEncoding:NSUTF8StringEncoding];
        NSData *xmlEnd = [@"</plist>" dataUsingEncoding:NSUTF8StringEncoding];
        if (provData.length > 0) {
            NSRange startRange = [provData rangeOfData:xmlStart options:0 range:NSMakeRange(0, provData.length)];
            if (startRange.location != NSNotFound) {
                NSRange searchEnd = NSMakeRange(startRange.location, provData.length - startRange.location);
                NSRange endRange = [provData rangeOfData:xmlEnd options:NSDataSearchBackwards range:searchEnd];
                if (endRange.location != NSNotFound && endRange.location >= startRange.location) {
                    NSData *plistData = [provData subdataWithRange:NSMakeRange(startRange.location, NSMaxRange(endRange) - startRange.location)];
                    NSDictionary *plist = [NSPropertyListSerialization propertyListWithData:plistData options:0 format:nil error:nil];
                    if ([plist isKindOfClass:[NSDictionary class]]) {
                        NSArray *teams = plist[@"TeamIdentifier"];
                        if ([teams isKindOfClass:[NSArray class]]) {
                            for (id t in teams) {
                                if ([t isKindOfClass:[NSString class]] && [(NSString *)t length] > 0) {
                                    profileTeamID = (NSString *)t;
                                    break;
                                }
                            }
                        }
                        NSDictionary *ent = plist[@"Entitlements"];
                        if ([ent isKindOfClass:[NSDictionary class]]) {
                            if ([ent[@"application-identifier"] isKindOfClass:[NSString class]]) {
                                profileAppID = ent[@"application-identifier"];
                            }
                            if ([ent[@"keychain-access-groups"] isKindOfClass:[NSArray class]]) {
                                profileGroups = ent[@"keychain-access-groups"];
                            }
                        }
                    }
                }
            }
        }
    }

    // 2. 读取运行时 Entitlements
    NSString *runtimeAppID = nil;
    NSArray *runtimeGroups = @[];
    GnoixSecTaskRef task = SecTaskCreateFromSelf(NULL);
    if (task) {
        CFErrorRef err = NULL;
        CFTypeRef appIDRef = SecTaskCopyValueForEntitlement(task, CFSTR("application-identifier"), &err);
        if (err) { CFRelease(err); err = NULL; }
        if (appIDRef) {
            id obj = CFBridgingRelease(appIDRef);
            if ([obj isKindOfClass:[NSString class]]) runtimeAppID = obj;
        }
        CFTypeRef groupsRef = SecTaskCopyValueForEntitlement(task, CFSTR("keychain-access-groups"), &err);
        if (err) { CFRelease(err); err = NULL; }
        if (groupsRef) {
            id obj = CFBridgingRelease(groupsRef);
            if ([obj isKindOfClass:[NSArray class]]) runtimeGroups = obj;
        }
        CFRelease((CFTypeRef)task);
    }

    // 3. 按与 SecureStore 一致的顺序组装候选 Keychain 组
    if (profileTeamID.length > 0) {
        gnoix_appendUniqueGroup(candidateGroups, [NSString stringWithFormat:@"%@.cn.oily.gnoix.private", profileTeamID]);
    }
    gnoix_appendUniqueGroup(candidateGroups, runtimeAppID);
    for (id g in runtimeGroups) gnoix_appendUniqueGroup(candidateGroups, g);
    gnoix_appendUniqueGroup(candidateGroups, profileAppID);
    for (id g in profileGroups) gnoix_appendUniqueGroup(candidateGroups, g);
    [candidateGroups addObject:[NSNull null]]; // default access group

    NSString *service = [NSBundle mainBundle].bundleIdentifier ?: @"cn.oily.Gnoix";
    NSArray<NSString *> *accounts = @[@"gnoix_pairing_backup_v1", @"gnoix_pairing_backup_prev_v1"];
    for (NSString *account in accounts) {
        for (id groupObj in candidateGroups) {
            NSString *group = (groupObj == [NSNull null]) ? nil : (NSString *)groupObj;
            NSData *raw = gnoix_queryKeychainData(service, account, group);
            NSData *decoded = gnoix_decodePairingJSONFromRawData(raw, YES);
            if (decoded.length > 0) {
                return decoded;
            }
        }
    }

    // 4. 兼容旧版默认组 Keychain 备份
    NSData *legacyRaw = gnoix_queryKeychainData(@"cn.oily.gnoix.pairing.backup", @"primary_device_pairing_v1", nil);
    return gnoix_decodePairingJSONFromRawData(legacyRaw, NO);
}

static NSString *gnoix_findLiveProcessBundleID(void) {
    NSString *plugInsPath = [NSBundle mainBundle].builtInPlugInsPath;
    if (plugInsPath.length == 0) return nil;
    NSString *hostID = [NSBundle mainBundle].bundleIdentifier ?: @"";
    NSFileManager *fm = [NSFileManager defaultManager];

    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    [candidates addObject:[plugInsPath stringByAppendingPathComponent:@"LiveProcess.appex"]];
    [candidates addObject:[plugInsPath stringByAppendingPathComponent:@"GnoixProcess.appex"]];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:plugInsPath error:nil];
    for (NSString *name in items) {
        if (![name.lowercaseString hasSuffix:@".appex"]) continue;
        NSString *full = [plugInsPath stringByAppendingPathComponent:name];
        if (![candidates containsObject:full]) {
            [candidates addObject:full];
        }
    }

    for (NSString *extPath in candidates) {
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:extPath isDirectory:&isDir] || !isDir) continue;
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[extPath stringByAppendingPathComponent:@"Info.plist"]];
        if (![info isKindOfClass:[NSDictionary class]]) continue;
        BOOL isPrimaryName = ([extPath.lastPathComponent isEqualToString:@"LiveProcess.appex"] ||
                              [extPath.lastPathComponent isEqualToString:@"GnoixProcess.appex"]);
        if (!isPrimaryName) {
            NSDictionary *nsExt = info[@"NSExtension"];
            NSString *principal = [nsExt isKindOfClass:[NSDictionary class]] ? nsExt[@"NSExtensionPrincipalClass"] : nil;
            if (![principal isKindOfClass:[NSString class]] || ![principal isEqualToString:@"LiveProcessHandler"]) {
                continue;
            }
        }
        NSString *exeName = info[@"CFBundleExecutable"] ?: @"LiveProcess";
        NSString *exePath = [extPath stringByAppendingPathComponent:exeName];
        if (![fm fileExistsAtPath:exePath]) continue;
        NSString *extID = info[@"CFBundleIdentifier"];
        if (![extID isKindOfClass:[NSString class]] || extID.length == 0) continue;
        if (hostID.length > 0 && ![extID hasPrefix:hostID]) continue;
        return extID;
    }
    return nil;
}

static void gnoix_installRBSTargetHookIfNeeded(void) {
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

static void gnoix_dumpHelperStatusLog(NSString *statusPath) {
    if (statusPath.length == 0) return;
    NSString *content = [NSString stringWithContentsOfFile:statusPath encoding:NSUTF8StringEncoding error:nil];
    if (content.length == 0) return;
    NSString *trimmed = [content stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length > 0) {
        NSString *compact = [trimmed stringByReplacingOccurrencesOfString:@"\n" withString:@" | "];
        writeBootLog(@"🧾 [单开TXM辅助日志] %@", compact);
    }
}

static BOOL gnoix_spawnSingleOpenJITHelper(NSString *docs, BOOL requiresResident) {
    if (docs.length == 0) {
        writeBootLog(@"⚠️ [单启动端内JIT] 缺少 Documents 路径，跳过内置辅助进程");
        return NO;
    }

    NSData *pairingData = gnoix_loadPairingJSONDataFromKeychain();
    if (pairingData.length == 0) {
        writeBootLog(@"⚠️ [单启动端内JIT] 未能从 Keychain 读取有效配对凭证，跳过内置辅助进程");
        return NO;
    }

    NSString *liveProcessID = gnoix_findLiveProcessBundleID();
    if (liveProcessID.length == 0) {
        writeBootLog(@"⚠️ [单启动端内JIT] 未找到可用的 LiveProcess.appex，跳过内置辅助进程");
        return NO;
    }

    Class extCls = NSClassFromString(@"NSExtension");
    if (!extCls) {
        writeBootLog(@"⚠️ [单启动端内JIT] 当前运行时缺少 NSExtension 类");
        return NO;
    }

    gnoix_installRBSTargetHookIfNeeded();

    NSString *statusPath = [docs stringByAppendingPathComponent:@"GnoixTXMHelperStatus.log"];
    [[NSFileManager defaultManager] removeItemAtPath:statusPath error:nil];

    NSURL *docsURL = [NSURL fileURLWithPath:docs isDirectory:YES];
    NSError *bmErr = nil;
    NSData *docsBookmark = [docsURL bookmarkDataWithOptions:(NSURLBookmarkCreationOptions)0x800
                             includingResourceValuesForKeys:nil
                                              relativeToURL:nil
                                                      error:&bmErr];
    if (!docsBookmark) {
        bmErr = nil;
        docsBookmark = [docsURL bookmarkDataWithOptions:NSURLBookmarkCreationMinimalBookmark
                         includingResourceValuesForKeys:nil
                                          relativeToURL:nil
                                                  error:&bmErr];
    }
    NSArray *bookmarks = docsBookmark ? @[docsBookmark] : @[];

    NSString *lcHomePath = [docs stringByDeletingLastPathComponent];
    NSDictionary *userInfo = @{
        @"GnoixTXMHelperMode": @YES,
        @"txmTargetPID": @(getpid()),
        @"txmRequiresResident": @(requiresResident),
        @"txmPairingJSONData": pairingData,
        @"lcHomePath": lcHomePath ?: @"",
        @"txmStatusPath": statusPath,
        @"workerBookmarks": bookmarks,
    };

    NSError *extErr = nil;
    GnoixSingleOpenNSExtension *ext = [extCls extensionWithIdentifier:liveProcessID error:&extErr];
    if (!ext) {
        writeBootLog(@"⚠️ [单启动端内JIT] 创建 NSExtension (%@) 失败: %@", liveProcessID, extErr.localizedDescription ?: @"unknown");
        return NO;
    }
    ext.preferredLanguages = @[];

    __block int helperPID = 0;
    __block BOOL helperTerminated = NO;
    __block BOOL jitAlreadyActivated = NO;
    __block NSString *termReason = nil;
    ext.requestCancellationBlock = ^(NSUUID *uuid, NSError * _Nullable error) {
        (void)uuid;
        NSString *msg = [NSString stringWithFormat:@"cancelled(pid=%d,err=%@)", helperPID, error.localizedDescription ?: @"none"];
        if (jitAlreadyActivated) {
            writeBootLog(@"ℹ️ [单启动端内JIT] 辅助进程已收尾退出: %@", msg);
        } else {
            writeBootLog(@"⚠️ [单启动端内JIT] 辅助进程取消: %@", msg);
        }
        helperTerminated = YES;
        termReason = msg;
    };
    ext.requestInterruptionBlock = ^(NSUUID *uuid) {
        (void)uuid;
        NSString *msg = [NSString stringWithFormat:@"interrupted(pid=%d)", helperPID];
        if (jitAlreadyActivated) {
            writeBootLog(@"ℹ️ [单启动端内JIT] 辅助进程已收尾退出: %@", msg);
        } else {
            writeBootLog(@"⚠️ [单启动端内JIT] 辅助进程中断: %@", msg);
        }
        helperTerminated = YES;
        termReason = msg;
    };

    NSExtensionItem *item = [[NSExtensionItem alloc] init];
    item.userInfo = userInfo;

    writeBootLog(@"⚡️ [单启动端内JIT] 正在拉起内置辅助调试进程 (%@, targetPID=%d, resident=%d, pairingBytes=%lu, bookmarks=%lu)...",
                 liveProcessID, getpid(), requiresResident ? 1 : 0, (unsigned long)pairingData.length, (unsigned long)bookmarks.count);

    __block BOOL reqDone = NO;
    __block NSUUID *reqID = nil;
    [ext beginExtensionRequestWithInputItems:@[item]
                                  completion:^(NSUUID * _Nullable requestIdentifier) {
        reqID = requestIdentifier;
        if (requestIdentifier) {
            helperPID = [ext pidForRequestIdentifier:requestIdentifier];
        }
        reqDone = YES;
    }];

    NSDate *spawnDeadline = [NSDate dateWithTimeIntervalSinceNow:8.0];
    while (!reqDone && [spawnDeadline timeIntervalSinceNow] > 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }

    if (!reqDone || !reqID || helperPID <= 0) {
        writeBootLog(@"⚠️ [单启动端内JIT] 拉起 LiveProcess 辅助进程超时或无有效 PID (done=%d, pid=%d)", reqDone, helperPID);
        if ([ext respondsToSelector:@selector(_kill:)]) {
            [ext _kill:SIGKILL];
        }
        return NO;
    }

    // 静态持有扩展句柄，防止 ARC 释放导致 runningboardd 提前回收常驻 TXM 调试进程
    g_singleOpenTXMHelperExtension = ext;
    g_singleOpenTXMHelperRequestID = reqID;
    writeBootLog(@"✅ [单启动端内JIT] 辅助进程已启动 helperPID=%d reqID=%@", helperPID, reqID.UUIDString);

    NSDate *waitDeadline = [NSDate dateWithTimeIntervalSinceNow:35.0];
    NSString *finalStatus = nil;
    BOOL jitEnabledAtDetect = NO;
    NSDate *postJITGraceDeadline = nil;
    off_t lastStatusSize = -1;
    while ([waitDeadline timeIntervalSinceNow] > 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        if (!jitEnabledAtDetect && gnoix_isJITEnabled()) {
            jitEnabledAtDetect = YES;
            jitAlreadyActivated = YES;
            postJITGraceDeadline = [NSDate dateWithTimeIntervalSinceNow:0.06];
        }
        struct stat statusSt;
        if (stat(statusPath.fileSystemRepresentation, &statusSt) == 0 && statusSt.st_size != lastStatusSize) {
            lastStatusSize = statusSt.st_size;
            NSString *statusText = [NSString stringWithContentsOfFile:statusPath encoding:NSUTF8StringEncoding error:nil];
            if (statusText.length > 0) {
                if ([statusText containsString:@"txm_attached:"]) {
                    finalStatus = @"txm_attached";
                    break;
                }
                if ([statusText containsString:@"jit_detached_ok:"]) {
                    finalStatus = @"jit_detached_ok";
                    break;
                }
                if ([statusText containsString:@"txm_failed:"]) {
                    finalStatus = @"txm_failed";
                    break;
                }
            }
        }
        if (jitEnabledAtDetect && postJITGraceDeadline && [postJITGraceDeadline timeIntervalSinceNow] <= 0) {
            finalStatus = @"cs_debugged";
            break;
        }
        if (helperTerminated) {
            finalStatus = termReason ?: @"terminated";
            break;
        }
    }

    gnoix_dumpHelperStatusLog(statusPath);
    BOOL enabled = gnoix_isJITEnabled();
    if (enabled) {
        writeBootLog(@"✅ [单启动端内JIT] 已成功为 pid=%d 激活原生 JIT (CS_DEBUGGED=YES, status=%@, resident=%d)",
                     getpid(), finalStatus ?: @"ok", requiresResident ? 1 : 0);
    } else {
        writeBootLog(@"⚠️ [单启动端内JIT] 激活未完成 (status=%@, termReason=%@)，继续启动客态应用",
                     finalStatus ?: @"timeout", termReason ?: @"none");
    }

    if (!requiresResident && (finalStatus != nil || !enabled)) {
        g_singleOpenTXMHelperExtension = nil;
        g_singleOpenTXMHelperRequestID = nil;
    }
    return enabled;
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
        
        // Share Extension 冷启动直达：扩展通过 App Group 写入请求文件，宿主在加载 UI 前直接切入客态应用
        NSArray<NSURL *> *shareReqFiles = nil;
        NSDictionary *shareReq = gnoixShareLoadFreshLaunchRequest(&shareReqFiles);
        if (shareReq) {
            NSString *reqFolder = shareReq[@"folderName"] ?: @"";
            NSString *reqDataUUID = shareReq[@"dataUUID"] ?: @"";
            NSMutableString *reqOpenURL = [shareReq[@"openURL"] isKindOfClass:[NSString class]] ? [shareReq[@"openURL"] mutableCopy] : nil;
            NSString *reqAppPath = [[docs stringByAppendingPathComponent:@"Applications"] stringByAppendingPathComponent:reqFolder];
            NSString *reqDataPath = [[docs stringByAppendingPathComponent:@"Data/Application"] stringByAppendingPathComponent:reqDataUUID];
            NSString *reqSignTag = [reqAppPath stringByAppendingPathComponent:@".gnoix_signed_tag"];
            BOOL reqAppsOK = (reqFolder.length > 0 && reqDataUUID.length > 0 &&
                              [[NSFileManager defaultManager] fileExistsAtPath:reqAppPath] &&
                              [[NSFileManager defaultManager] fileExistsAtPath:reqDataPath] &&
                              [[NSFileManager defaultManager] fileExistsAtPath:reqSignTag]);
            if (reqAppsOK) {
                selected = [reqFolder copy];
                selectedContainer = [reqDataUUID copy];
                launchRequestID = [[NSUUID UUID] UUIDString];
                needInternalJIT = NO;
                NSTimeInterval reqNow = [[NSDate date] timeIntervalSince1970];
                [defaults setObject:selected forKey:@"selected"];
                [defaults setObject:selectedContainer forKey:@"selectedContainer"];
                [defaults setObject:selectedContainer forKey:@"lastLaunchDataUUID"];
                [defaults setObject:launchRequestID forKey:@"GnoixContainerLaunchRequestID"];
                [defaults setDouble:reqNow forKey:@"GnoixContainerLaunchRequestTime"];
                [defaults setBool:NO forKey:@"LCKeepSelectedWhenQuit"];
                [defaults setBool:YES forKey:@"LCIgnoreJITOnLaunch"];
                [defaults setBool:NO forKey:@"GnoixNeedInternalJIT"];
                [defaults removeObjectForKey:@"GnoixAutoTriggerStikDebugAfterLaunch"];
                // 分享文件：把扩展暂存到 App Group 的文件复制到客态自己的 Documents/Inbox，确保多任务/经典子进程均可读
                if (reqOpenURL.length > 0) {
                    NSURL *reqFileURL = [NSURL URLWithString:reqOpenURL];
                    if (reqFileURL.isFileURL && [[NSFileManager defaultManager] fileExistsAtPath:reqFileURL.path]) {
                        NSString *guestInbox = [[reqDataPath stringByAppendingPathComponent:@"Documents"] stringByAppendingPathComponent:@"Inbox"];
                        [[NSFileManager defaultManager] createDirectoryAtPath:guestInbox withIntermediateDirectories:YES attributes:nil error:nil];
                        NSString *origName = reqFileURL.lastPathComponent;
                        if (origName.length > 9) {
                            NSString *prefix = [origName substringToIndex:8];
                            NSString *rest = [origName substringFromIndex:8];
                            NSCharacterSet *nonHex = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"] invertedSet];
                            if ([prefix rangeOfCharacterFromSet:nonHex].location == NSNotFound && [rest hasPrefix:@"-"]) {
                                origName = [rest substringFromIndex:1];
                            }
                        }
                        if (origName.length == 0) origName = @"shared-file";
                        NSString *destPath = [guestInbox stringByAppendingPathComponent:origName];
                        [[NSFileManager defaultManager] removeItemAtPath:destPath error:nil];
                        NSError *copyErr = nil;
                        if ([[NSFileManager defaultManager] copyItemAtPath:reqFileURL.path toPath:destPath error:&copyErr]) {
                            reqOpenURL = [[[NSURL fileURLWithPath:destPath] absoluteString] mutableCopy];
                            writeBootLog(@"📎 [ShareExtension] 分享文件已复制到客态 Inbox: %@", destPath);
                        } else {
                            writeBootLog(@"⚠️ [ShareExtension] 分享文件复制到客态 Inbox 失败: %@", copyErr.localizedDescription ?: @"unknown");
                        }
                    }
                }
                if ([reqOpenURL isKindOfClass:[NSString class]] && reqOpenURL.length > 0) {
                    [defaults setObject:reqOpenURL forKey:@"GnoixPendingGuestOpenURL"];
                } else {
                    [defaults removeObjectForKey:@"GnoixPendingGuestOpenURL"];
                }
                // 分享文件：扩展把 security-scoped bookmark 随请求传入；写入 LC 官方 defaults 键并预先解析授权本进程访问文件
                id reqBookmarkB64 = shareReq[@"fileBookmark"];
                if ([reqBookmarkB64 isKindOfClass:[NSString class]] && [(NSString *)reqBookmarkB64 length] > 0) {
                    NSData *reqBookmark = [[NSData alloc] initWithBase64EncodedString:(NSString *)reqBookmarkB64 options:0];
                    if (reqBookmark.length > 0) {
                        [defaults setObject:reqBookmark forKey:@"LCLaunchExtensionFileBookmark"];
                        BOOL isStale = NO;
                        NSError *bmErr = nil;
                        NSURL *resolved = [NSURL URLByResolvingBookmarkData:reqBookmark
                                                                   options:(1UL << 10)
                                                             relativeToURL:nil
                                                       bookmarkDataIsStale:&isStale
                                                                     error:&bmErr];
                        if (resolved) {
                            static NSMutableArray<NSURL *> *s_retainedShareBookmarkURLs = nil;
                            if (!s_retainedShareBookmarkURLs) {
                                s_retainedShareBookmarkURLs = [NSMutableArray array];
                            }
                            [resolved startAccessingSecurityScopedResource];
                            [s_retainedShareBookmarkURLs addObject:resolved];
                            writeBootLog(@"📎 [ShareExtension] 已解析分享文件书签: %@ -> %@", resolved.lastPathComponent, resolved.path);
                        } else {
                            writeBootLog(@"⚠️ [ShareExtension] 分享文件书签解析失败: %@", bmErr.localizedDescription ?: @"unknown");
                        }
                    }
                } else {
                    [defaults removeObjectForKey:@"LCLaunchExtensionFileBookmark"];
                }
                [defaults synchronize];
                gnoixShareRemoveRequestFiles(shareReqFiles);
                writeBootLog(@"📤 [ShareExtension] 冷启动直达容器应用 app=%@ uuid=%@ openURL=%@", selected, selectedContainer, reqOpenURL ?: @"(none)");
            } else {
                writeBootLog(@"⚠️ [ShareExtension] 启动请求校验未通过 app=%@ uuid=%@，回退宿主界面处理", reqFolder, reqDataUUID);
            }
        }

        if (realDocs.length > 0) {
            NSString *nextLaunchPath = [realDocs stringByAppendingPathComponent:@"next_launch_container.plist"];
            if ([[NSFileManager defaultManager] fileExistsAtPath:nextLaunchPath]) {
                NSDictionary *payload = [NSDictionary dictionaryWithContentsOfFile:nextLaunchPath];
                [[NSFileManager defaultManager] removeItemAtPath:nextLaunchPath error:nil];
                if (payload && selected.length == 0) {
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
            // 先删除原文件，防止日志记录或归档异常导致下次冷启动陷入永久崩溃循环
            [[NSFileManager defaultManager] removeItemAtPath:guestCrashFile error:nil];
            if (crashContent.length > 0) {
                writeBootLog(@"⚠️ [崩溃黑匣子捕获] 发现客态应用上次严重崩溃堆栈:\n%@", crashContent);
                [defaults setObject:crashContent forKey:@"lastGuestCrashStack"];
                [defaults synchronize];
                // 归档副本供「文件」App 导出，原文件已清理避免重复提示
                NSString *archivePath = [docs stringByAppendingPathComponent:@"GnoixGuestCrash_Last.txt"];
                [crashContent writeToFile:archivePath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            }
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
                    if (pendingURL.isFileURL) {
                        NSData *pendingBookmark = [defaults dataForKey:@"LCLaunchExtensionFileBookmark"];
                        if (pendingBookmark.length > 0) {
                            BOOL pendingStale = NO;
                            NSError *pendingErr = nil;
                            NSURL *resolvedFile = [NSURL URLByResolvingBookmarkData:pendingBookmark
                                                                           options:(1UL << 10)
                                                                     relativeToURL:nil
                                                               bookmarkDataIsStale:&pendingStale
                                                                             error:&pendingErr];
                            if (resolvedFile) {
                                [resolvedFile startAccessingSecurityScopedResource];
                                writeBootLog(@"📎 [单开文件投递] 已解析书签授予文件访问: %@", resolvedFile.lastPathComponent);
                            } else {
                                writeBootLog(@"⚠️ [单开文件投递] 书签解析失败: %@", pendingErr.localizedDescription ?: @"unknown");
                            }
                            [defaults removeObjectForKey:@"LCLaunchExtensionFileBookmark"];
                            [defaults synchronize];
                        }
                    }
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

            if (needInternalJIT && !gnoix_isJITEnabled()) {
                (void)gnoix_spawnSingleOpenJITHelper(docs, gnoix_deviceHasTXM());
            }
            
            // 确保沙盒必需的 Tweaks 目录存在，避免符号链接失败（同步设置新版 LC_TWEAKS_FOLDER_ROOT 与旧版 LC_GLOBAL_TWEAKS_FOLDER）
            if (docs) {
                NSString *tweaksDir = [docs stringByAppendingPathComponent:@"Tweaks"];
                [[NSFileManager defaultManager] createDirectoryAtPath:tweaksDir withIntermediateDirectories:YES attributes:nil error:nil];
                setenv("LC_TWEAKS_FOLDER_ROOT", [tweaksDir UTF8String], 1);
                setenv("LC_GLOBAL_TWEAKS_FOLDER", [tweaksDir UTF8String], 1);
            }
            
            // 第 3 批 hotd0g：优先从 Keychain 私有组读取证书密码，不再写入硬编码 "password" 默认值
            NSString *existingCertPassword = gnoix_readJITLessCertPasswordFromKeychain();
            if (!existingCertPassword || existingCertPassword.length == 0) {
                existingCertPassword = [defaults stringForKey:@"LCCertificatePassword"];
            }
            if (!existingCertPassword || existingCertPassword.length == 0) {
                writeBootLog(@"⚠️ LCCertificatePassword 为空，跳过硬编码默认密码注入");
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
            // 注意：不在客态启动前无条件预载 CydiaSubstrate.framework。
            // 未启用任何插件时预载 ElleKit/Substrate 会提前挂载 Swift/ObjC 运行时 Hook，既污染客态进程，
            // 又可能叠加宿主自动链接的 SwiftUI/Kingfisher 等库触发 dyld 初始化阶段异常；
            // 仅在真实启用插件时由官方 TweakLoader.dylib 构造器按需加载。
            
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
                // 客态加载前先安装主队列同步派发保护（litehook 全局重绑定，覆盖后续 dlopen 的 MTXX 等客态初始化器）
                GnoixLitehookRebindSymbolFn rebindFn = (GnoixLitehookRebindSymbolFn)dlsym(lcShared, "litehook_rebind_symbol");
                BOOL syncGuardOK = gnoix_guest_install_dispatch_sync_guard(rebindFn);
                writeBootLog(@"🛡️ 主队列同步派发兼容保护: %@ (classic, pid=%d)", syncGuardOK ? @"已通过 litehook 安装" : @"安装失败(缺少 litehook)", getpid());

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
                    // Hook certificatePassword: 在 NUDGuestHooksInit 重定向 standardUserDefaults 前快照密码值；
                    // 优先从 Keychain 私有组读取，仅回退兼容旧 UD，绝不依赖明文 plist 传播。
                    NSData *snapshotCertData = [defaults dataForKey:@"LCCertificateData"];
                    NSString *rawCertPass = gnoix_readJITLessCertPasswordFromKeychain();
                    if (!rawCertPass || rawCertPass.length == 0) {
                        rawCertPass = [defaults stringForKey:@"LCCertificatePassword"];
                    }
                    NSString *snapshotCertPassword = (snapshotCertData.length > 0)
                        ? [(rawCertPass ?: @"") copy]
                        : (rawCertPass.length > 0 ? [rawCertPass copy] : nil);
                    Method origCertPass = class_getClassMethod(sharedUtilsClass, @selector(certificatePassword));
                    if (origCertPass) {
                        method_setImplementation(origCertPass, imp_implementationWithBlock(^id(id self) {
                            (void)self;
                            return snapshotCertPassword;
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
                
                // 2. 将 LiveContainer 的共享 UserDefaults 固定到宿主域 defaults 对象（对齐官方 App Group 共享域，
                //    不能动态返回 [NSUserDefaults standardUserDefaults]，否则 NUDGuestHooksInit 后会被替换成客态域导致证书密码丢失）
                Class nudClass = [NSUserDefaults class];
                Method origSharedDefaults = class_getClassMethod(nudClass, @selector(lcSharedDefaults));
                if (origSharedDefaults) {
                    // 暖启动经典客态收到分享文件时，从 App Group 桥接文件取出扩展写入的 security-scoped bookmark（一次性同步）
                    if ([defaults objectForKey:@"LCLaunchExtensionFileBookmark"] == nil) {
                        BOOL syncedBookmark = NO;
                        for (NSURL *container in gnoixShareAccessibleGroupContainers()) {
                            NSURL *bmURL = [container URLByAppendingPathComponent:@"GnoixShareFileBookmark.data"];
                            if (![[NSFileManager defaultManager] fileExistsAtPath:bmURL.path]) continue;
                            if (!syncedBookmark) {
                                NSData *bmData = [NSData dataWithContentsOfURL:bmURL];
                                if (bmData.length > 0) {
                                    [defaults setObject:bmData forKey:@"LCLaunchExtensionFileBookmark"];
                                    [defaults synchronize];
                                    syncedBookmark = YES;
                                }
                            }
                            [[NSFileManager defaultManager] removeItemAtURL:bmURL error:nil];
                        }
                    }
                    method_setImplementation(origSharedDefaults, imp_implementationWithBlock(^NSUserDefaults *(id self) {
                        return defaults;
                    }));
                    NSLog(@"[GnoixContainer] ✅ 成功固定 [NSUserDefaults lcSharedDefaults] -> 宿主域 defaults");
                }
                
                NSString *lcAppInfoPath = [expectedAppPath stringByAppendingPathComponent:@"LCAppInfo.plist"];
                NSMutableDictionary *mutableGuestLCInfo = [([NSDictionary dictionaryWithContentsOfFile:lcAppInfoPath] ?: @{}) mutableCopy];
                NSDictionary *earlyGuestInfoPlist = [NSDictionary dictionaryWithContentsOfFile:[expectedAppPath stringByAppendingPathComponent:@"Info.plist"]] ?: @{};
                BOOL userCustomCompat = [mutableGuestLCInfo[@"GnoixUserCustomCompat"] boolValue];
                BOOL lcInfoDirty = NO;
                // 已有应用保留历史文件选择器兼容开关与已设置的 spoofSDKVersion，不对存量配置做强制迁移，
                // 仅对尚未设置 spoofSDKVersion 的客态（例如有 SceneManifest 的新装应用）补齐。
                // 对齐官方 LiveContainer (LCAppInfo.spoofSDKVersion)：默认按客态主二进制原始 SDK 版本伪装。
                if (!userCustomCompat) {
                    NSString *guestExecName = earlyGuestInfoPlist[@"CFBundleExecutable"] ?: @"";
                    if (guestExecName.length > 0) {
                        NSString *guestExecPath = [expectedAppPath stringByAppendingPathComponent:guestExecName];
                        uint32_t currentSdk = [mutableGuestLCInfo[@"spoofSDKVersion"] unsignedIntValue];
                        if (currentSdk == 0) {
                            uint32_t guestSdk = gnoix_guest_sdk_version_for_executable(guestExecPath);
                            if (guestSdk > 0) {
                                mutableGuestLCInfo[@"spoofSDKVersion"] = @(guestSdk);
                                lcInfoDirty = YES;
                                writeBootLog(@"🛡️ 已按客态原始 SDK 版本设置 spoofSDKVersion=0x%08x（对齐官方 LiveContainer）", guestSdk);
                            } else if (earlyGuestInfoPlist[@"UIApplicationSceneManifest"] == nil) {
                                mutableGuestLCInfo[@"spoofSDKVersion"] = @(0x00120500);
                                lcInfoDirty = YES;
                                writeBootLog(@"🛡️ 无法读取客态 SDK，已为无 SceneManifest 的客态兜底设置 spoofSDKVersion=18.5 (0x00120500)");
                            }
                        }
                    }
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
                
                // 彻底停写 UserDefaults 与 App Group plist 明文 LCCertificatePassword：
                // 密码已通过 Keychain + 上方 LCSharedUtils.certificatePassword 内存 hook 提供，顺手清理历史明文残留。
                [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"LCCertificatePassword"];
                NSArray<NSString *> *legacySuites = @[
                    @"Unknown",
                    gnoixAppGroupID ?: @"group.cn.oily.gnoix.lcdata",
                    @"group.cn.oily.gnoix.lcdata",
                    @"group.com.kdt.livecontainer.shared"
                ];
                for (NSString *sName in legacySuites) {
                    [[[NSUserDefaults alloc] initWithSuiteName:sName] removeObjectForKey:@"LCCertificatePassword"];
                }
                for (NSString *entitledGroup in hostEntitledAppGroups) {
                    [[[NSUserDefaults alloc] initWithSuiteName:entitledGroup] removeObjectForKey:@"LCCertificatePassword"];
                }
                
                int (*lcMain)(int argc, char *argv[]) = (int (*)(int, char*[]))dlsym(lcShared, "LiveContainerMain");
                if (lcMain) {
                    // 仅在客态启动分支内同步安装 Keychain 命名空间隔离，绝不污染宿主 UI 进程
                    if (rebindFn && selectedContainer.length > 0) {
                        BOOL kcOK = GnoixInstallKeychainIsolation((GnoixKCRebindSymbolFn)rebindFn, selectedContainer);
                        writeBootLog(@"🔐 Keychain 命名空间隔离: %@ (classic, container=%@)", kcOK ? @"已同步安装" : @"跳过/失败", selectedContainer);
                    }
                    NSDictionary *guestInfoPlist = [NSDictionary dictionaryWithContentsOfFile:[expectedAppPath stringByAppendingPathComponent:@"Info.plist"]] ?: @{};
                    NSString *bundleTweakLoader = [bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"];
                    
                    BOOL isJITActive = gnoix_isJITEnabled();
                    BOOL ignoreJIT = [[NSUserDefaults standardUserDefaults] boolForKey:@"LCIgnoreJITOnLaunch"];
                    NSArray<NSString *> *gnoixTweakEntries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[docs stringByAppendingPathComponent:@"Tweaks"] error:nil];
                    writeBootLog(@"🧪 Tweaks 目录条目数=%lu [%@]", (unsigned long)gnoixTweakEntries.count, [gnoixTweakEntries componentsJoinedByString:@","]);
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

                    // 2. CydiaSubstrate.framework 依赖路径保障 (仅准备物理副本/软链接，不在此提前 dlopen)：
                    // 真实启用插件时由官方 TweakLoader.dylib 构造器按需加载 CydiaSubstrate 并复用宿主已核验镜像；
                    // 未启用插件时不预载，避免在客态 dlopen 之前污染 Swift/ObjC 运行时与 dyld 加载状态。
                    NSString *bundleSubstrate = [bundlePath stringByAppendingPathComponent:@"Frameworks/CydiaSubstrate.framework"];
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
                    
                    // 对齐官方 LiveContainer 与 LiveProcess：LC_TWEAKS_FOLDER_ROOT（及旧版 LC_GLOBAL_TWEAKS_FOLDER）指向全局 Documents/Tweaks，LCTweakFolder 指向应用独立插件目录
                    NSString *globalTweaksDir = docs.length > 0 ? [docs stringByAppendingPathComponent:@"Tweaks"] : @"";
                    if (globalTweaksDir.length > 0) {
                        setenv("LC_TWEAKS_FOLDER_ROOT", [globalTweaksDir UTF8String], 1);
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
