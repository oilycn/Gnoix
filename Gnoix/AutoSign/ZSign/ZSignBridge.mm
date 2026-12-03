#import "ZSignBridge.h"
#import <CommonCrypto/CommonDigest.h>
#include "bundle.h"
#include "macho.h"
#include "openssl.h"
#import "../../Container/LCMachOHelper.h"
#include <string>
#include <vector>
#include <openssl/pkcs12.h>
#include <openssl/evp.h>
#include <openssl/x509.h>
#include <openssl/pem.h>
#include <openssl/provider.h>
#include <openssl/err.h>

@implementation ZSignBridge

+ (BOOL)signAppFolder:(NSString *)appFolderPath
              p12Path:(NSString *)p12Path
             password:(NSString *)password
        provisionPath:(NSString *)provisionPath
                error:(NSError **)error
{
    return [self signAppFolder:appFolderPath
                       p12Path:p12Path
                      password:password
                 provisionPath:provisionPath
                      bundleId:nil
                         error:error];
}

+ (BOOL)signAppFolder:(NSString *)appFolderPath
              p12Path:(NSString *)p12Path
             password:(NSString *)password
        provisionPath:(NSString *)provisionPath
             bundleId:(NSString *)bundleId
                error:(NSError **)error
{
    std::string strFolder = [appFolderPath UTF8String];
    std::string strP12 = p12Path ? [p12Path UTF8String] : "";
    std::string strPass = password ? [password UTF8String] : "";
    std::string strProv = provisionPath ? [provisionPath UTF8String] : "";
    
    BOOL hasP12 = p12Path && p12Path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:p12Path];
    BOOL hasProv = provisionPath && provisionPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:provisionPath];
    
    ZSignAsset zSignAsset;
    bool initOk = false;
    
    if (hasP12 && hasProv) {
        initOk = zSignAsset.Init("", strP12, strProv, "", strPass, false, false, false);
    }
    
    if (!initOk) {
        NSLog(@"[ZSignBridge] 未提供或加载有效 P12 凭证，自动采用 Ad-Hoc 模式对 Mach-O 重新计算签名哈希...");
        initOk = zSignAsset.Init("", "", "", "", "", true, false, false);
    }
    
    if (!initOk) {
        if (error) {
            *error = [NSError errorWithDomain:@"ZSignError" code:1 userInfo:@{NSLocalizedDescriptionKey: @"初始化签名资产失败"}];
        }
        return NO;
    }
    
    ZBundle bundle;
    bundle.m_bEnableDocuments = false; // 严禁随意开启重写 Info.plist，防止损坏 CFBundleIcons 图标
    std::vector<std::string> emptyArr;
    
    // 关键修复：绝不能强行把所有 App 的 Bundle ID 改为宿主的 Bundle ID！
    // 只有当调用方显式指定了新的 bundleId 时才修改；否则传入空字符串 ""，保留原 App 的原生 Bundle ID 与完整配置不变！
    std::string strBundleId = (bundleId && bundleId.length > 0) ? [bundleId UTF8String] : "";

    std::list<ZSignAsset> signAssets;
    if (hasP12 && hasProv) {
        signAssets.push_back(zSignAsset);
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *subDir in @[@"PlugIns", @"Extensions"]) {
            NSString *extRoot = [appFolderPath stringByAppendingPathComponent:subDir];
            NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:extRoot error:nil];
            for (NSString *item in items) {
                if (![item.pathExtension.lowercaseString isEqualToString:@"appex"]) continue;
                NSString *extProv = [[extRoot stringByAppendingPathComponent:item] stringByAppendingPathComponent:@"embedded.mobileprovision"];
                if (![fm fileExistsAtPath:extProv]) continue;
                signAssets.emplace_back();
                if (!signAssets.back().Init("", strP12, [extProv UTF8String], "", strPass, false, false, false)) {
                    signAssets.pop_back();
                } else {
                    NSLog(@"[ZSignBridge] 🧩 检测到扩展独立描述文件，纳入联合签名资产: %@/%@", subDir, item);
                }
            }
        }
    }

    bool signOk = false;
    if (signAssets.size() > 1) {
        signOk = bundle.SignFolder(&signAssets, strFolder, strBundleId, "", "", emptyArr, emptyArr, true, false, false, false);
    } else {
        signOk = bundle.SignFolder(&zSignAsset, strFolder, strBundleId, "", "", emptyArr, emptyArr, true, false, false, false);
    }
    if (!signOk) {
        if (error) {
            *error = [NSError errorWithDomain:@"ZSignError" code:2 userInfo:@{NSLocalizedDescriptionKey: @"对 App 内二进制与动态库写入代码签名失败"}];
        }
        return NO;
    }
    
    // 如果是无 P12 的 Ad-Hoc 签名但存在宿主描述文件，自动补齐 embedded.mobileprovision 确保符合 iOS 沙盒校验
    if (!hasP12 && hasProv) {
        NSString *destProv = [appFolderPath stringByAppendingPathComponent:@"embedded.mobileprovision"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:destProv]) {
            [[NSFileManager defaultManager] copyItemAtPath:provisionPath toPath:destProv error:nil];
        }
    }
    
    NSLog(@"[ZSignBridge] 🎉 成功完成 App 代码签名写入: %@", appFolderPath.lastPathComponent);
    return YES;
}

static void refreshFile(NSString *path) {
    if (!path || path.length == 0) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) return;
    
    NSString *newPath = [path stringByAppendingString:@".tmp_macho_refresh"];
    [fm removeItemAtPath:newPath error:nil];
    NSError *error = nil;
    if ([fm copyItemAtPath:path toPath:newPath error:&error]) {
        [fm removeItemAtPath:path error:nil];
        if (![fm moveItemAtPath:newPath toPath:path error:&error]) {
            NSLog(@"[ZSignBridge] ❌ refreshFile 恢复原路径失败: %@", error.localizedDescription);
        }
    } else {
        NSLog(@"[ZSignBridge] ⚠️ refreshFile 临时拷贝失败: %@", error.localizedDescription);
    }
    chmod([path UTF8String], 0755);
    
    // 强制 APFS 将新 inode 及元数据立即同步至持久化存储，杜绝 dyld 读取到脏缓存或竞争锁
    int fd = open([path UTF8String], O_RDONLY);
    if (fd >= 0) {
        fsync(fd);
        close(fd);
    }
}

+ (BOOL)signContainerMachOFiles:(NSString *)appFolderPath
                        p12Path:(NSString *)p12Path
                       password:(NSString *)password
                  provisionPath:(NSString *)provisionPath
                       bundleId:(nullable NSString *)bundleId
                          error:(NSError **)error
{
    NSData *p12Data = nil;
    if (p12Path && p12Path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:p12Path]) {
        p12Data = [NSData dataWithContentsOfFile:p12Path];
    }
    return [self signContainerMachOFiles:appFolderPath
                                 p12Data:p12Data
                                password:password
                           provisionPath:provisionPath
                                bundleId:bundleId
                                   error:error];
}

static NSString *getMachOBundleID(NSString *machoPath, NSString *appFolderPath, NSString *defaultBundleId) {
    NSString *dir = [machoPath stringByDeletingLastPathComponent];
    while ([dir hasPrefix:appFolderPath]) {
        NSString *plistPath = [dir stringByAppendingPathComponent:@"Info.plist"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:plistPath]) {
            NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:plistPath];
            if (dict[@"CFBundleIdentifier"]) {
                return dict[@"CFBundleIdentifier"];
            }
        }
        if ([dir isEqualToString:appFolderPath]) break;
        dir = [dir stringByDeletingLastPathComponent];
    }
    return machoPath.lastPathComponent ?: defaultBundleId;
}

+ (BOOL)signContainerMachOFiles:(NSString *)appFolderPath
                        p12Data:(nullable NSData *)p12Data
                       password:(nullable NSString *)password
                  provisionPath:(nullable NSString *)provisionPath
                       bundleId:(nullable NSString *)bundleId
                          error:(NSError **)error
{
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL usedDefaultCert = NO;
    if (!p12Data || p12Data.length < 500) {
        p12Data = [defaults dataForKey:@"LCCertificateData"];
        usedDefaultCert = YES;
    }
    // 仅在回退使用默认 LCCertificateData 且未提供密码时才补默认密码；
    // 外部显式传入企业/分发 P12（常见空密码 ""）时绝不覆盖调用方密码！
    if (password == nil || (usedDefaultCert && password.length == 0)) {
        password = [defaults stringForKey:@"LCCertificatePassword"] ?: @"";
    }
    
    NSData *provData = nil;
    if (provisionPath && provisionPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:provisionPath]) {
        provData = [NSData dataWithContentsOfFile:provisionPath];
    }
    if (!provData) {
        NSString *embeddedProv = [[NSBundle mainBundle] pathForResource:@"embedded" ofType:@"mobileprovision"];
        if (embeddedProv && [[NSFileManager defaultManager] fileExistsAtPath:embeddedProv]) {
            provData = [NSData dataWithContentsOfFile:embeddedProv];
            provisionPath = embeddedProv;
        }
    }
    
    ZSignAsset zSignAsset;
    bool initOk = false;
    
    if (p12Data && p12Data.length >= 500) {
        // 关键对齐 LiveContainer 官方规范 (zsign.mm: pSignAsset->InitSimple(strPKeyFileData, (int)[key length], nil, 0, strPassword))：
        // 绝对不能传入 provisionData！若传入，ZSign 会将描述文件中的 application-identifier、keychain 等主程序专有权限
        // 打入动态库和切片中，导致 iOS 内核 AMFI 在 dlopen 时判定为非法代码签名，报 code signature invalid (errno=1)！
        initOk = zSignAsset.InitSimple(p12Data.bytes, (int)p12Data.length, NULL, 0, password ? [password UTF8String] : "");
    }
    
    if (!initOk) {
        NSLog(@"[ZSignBridge] ❌ 初始化 P12 开发者签名凭证失败 (p12Data=%lu 字节)", (unsigned long)(p12Data ? p12Data.length : 0));
        if (error) {
            *error = [NSError errorWithDomain:@"ZSignError" code:1 userInfo:@{NSLocalizedDescriptionKey: @"未找到有效的免 JIT 签名证书(P12)或密码错误！请先在【自动签名】中登录 Apple ID，或导入 P12 证书后再启动容器。"}];
        }
        return NO;
    }
    
    // 关键对齐：LiveContainer 官方规范中，所有动态库切片代码签名的 Bundle ID 必须使用宿主 App 的 Bundle ID！
    // 如此 iOS 内核 (AMFI) 在宿主 dlopen 切片时才能确认属于当前同一信任域与 Team ID
    NSString *effectiveBundleId = (bundleId && bundleId.length > 0) ? bundleId : NSBundle.mainBundle.bundleIdentifier;
    if (!effectiveBundleId || effectiveBundleId.length == 0) {
        effectiveBundleId = @"cn.oily.Gnoix";
    }
    std::string strBundleId = [effectiveBundleId UTF8String];
    
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *infoPlistPath = [appFolderPath stringByAppendingPathComponent:@"Info.plist"];
    NSMutableDictionary *guestInfo = [NSMutableDictionary dictionaryWithContentsOfFile:infoPlistPath];
    if (guestInfo) {
        NSString *origBundleId = guestInfo[@"CFBundleIdentifier"];
        NSString *savedOrigId = guestInfo[@"LCOrignalBundleIdentifier"];
        // 如果之前被错误覆盖为宿主 ID，优先从备份的 LCOrignalBundleIdentifier 恢复真正的客态原始包名
        if (savedOrigId && savedOrigId.length > 0 && ![savedOrigId isEqualToString:effectiveBundleId]) {
            guestInfo[@"CFBundleIdentifier"] = savedOrigId;
            [guestInfo writeToFile:infoPlistPath atomically:YES];
        } else if (origBundleId && origBundleId.length > 0 && ![origBundleId isEqualToString:effectiveBundleId]) {
            guestInfo[@"LCOrignalBundleIdentifier"] = origBundleId;
            [guestInfo writeToFile:infoPlistPath atomically:YES];
        }
    }
    
    NSURL *bundleURL = [NSURL fileURLWithPath:appFolderPath];
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtURL:bundleURL
                                 includingPropertiesForKeys:@[NSURLIsRegularFileKey]
                                                    options:NSDirectoryEnumerationSkipsHiddenFiles
                                               errorHandler:nil];
    
    NSMutableArray<NSString *> *machOPaths = [NSMutableArray array];
    for (NSURL *fileURL in enumerator) {
        NSNumber *isRegularFile = nil;
        if (![fileURL getResourceValue:&isRegularFile forKey:NSURLIsRegularFileKey error:nil] || ![isRegularFile boolValue]) {
            continue;
        }
        NSString *path = fileURL.path;
        NSString *lastComp = path.lastPathComponent;
        // 关键过滤：跳过备份文件、临时文件、符号表及旧代码签名，杜绝为数百兆无用备份重复签名引发耗时与膨胀
        if ([lastComp hasSuffix:@".bak"] || [lastComp hasSuffix:@".orig"] || [lastComp containsString:@"troll-fools"] || [path containsString:@"_CodeSignature"] || [lastComp hasSuffix:@".dSYM"]) {
            continue;
        }
        if ([LCMachOHelper isMachOFile:path]) {
            [machOPaths addObject:path];
        }
    }
    
    NSLog(@"[ZSignBridge] 🔍 检测到 %lu 个 Mach-O 二进制文件需执行切片独立签名 (有效宿主 ID: %@)", (unsigned long)machOPaths.count, effectiveBundleId);
    if (machOPaths.count == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"ZSignError" code:5 userInfo:@{NSLocalizedDescriptionKey: @"应用包中未找到可签名的 Mach-O 文件"}];
        }
        return NO;
    }

    NSUInteger failedCount = 0;
    NSUInteger skippedCount = 0;
    NSMutableArray<NSString *> *failedFiles = [NSMutableArray array];
    
    NSString *mainExecName = guestInfo[@"CFBundleExecutable"];
    NSString *mainExecPath = (mainExecName && mainExecName.length > 0) ? [appFolderPath stringByAppendingPathComponent:mainExecName] : nil;

    // 文件级增量切片签名缓存 v2：使用 P12 与描述文件真实 SHA-256 + 宿主可执行文件 mtime/size + effectiveBundleId，
    // 任何换证、重装宿主或切片改动均自动失效；且规范化路径比对主程序，主可执行文件始终强制重签。
    NSString *cachePath = [appFolderPath stringByAppendingPathComponent:@".gnoix_slice_sign_cache.plist"];
    NSData *provDataForHash = (provisionPath.length > 0) ? [NSData dataWithContentsOfFile:provisionPath] : nil;
    CC_SHA256_CTX shaCtx;
    CC_SHA256_Init(&shaCtx);
    if (p12Data.length > 0) {
        CC_SHA256_Update(&shaCtx, p12Data.bytes, (CC_LONG)p12Data.length);
    }
    if (provDataForHash.length > 0) {
        CC_SHA256_Update(&shaCtx, provDataForHash.bytes, (CC_LONG)provDataForHash.length);
    }
    NSString *hostExecPath = [NSBundle mainBundle].executablePath;
    if (hostExecPath.length > 0) {
        NSDictionary *hostAttrs = [fm attributesOfItemAtPath:hostExecPath error:nil];
        NSString *hostStamp = [NSString stringWithFormat:@"%llu:%lld",
                               [hostAttrs fileSize],
                               (long long)[[hostAttrs fileModificationDate] timeIntervalSince1970]];
        const char *hs = hostStamp.UTF8String;
        if (hs) CC_SHA256_Update(&shaCtx, hs, (CC_LONG)strlen(hs));
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &shaCtx);
    NSMutableString *shaHex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [shaHex appendFormat:@"%02x", digest[i]];
    }
    NSString *certSigKey = [NSString stringWithFormat:@"v2|%@|%@", effectiveBundleId, shaHex];
    NSDictionary *diskCache = [NSDictionary dictionaryWithContentsOfFile:cachePath];
    NSDictionary<NSString *, NSString *> *cachedEntries = ([diskCache isKindOfClass:[NSDictionary class]] &&
                                                           [diskCache[@"key"] isEqualToString:certSigKey] &&
                                                           [diskCache[@"entries"] isKindOfClass:[NSDictionary class]])
        ? diskCache[@"entries"]
        : @{};
    NSMutableDictionary<NSString *, NSString *> *nextEntries = [NSMutableDictionary dictionaryWithCapacity:machOPaths.count];
    NSString *stdAppFolderPath = [appFolderPath stringByResolvingSymlinksInPath];
    NSString *stdMainExecPath = mainExecPath ? [mainExecPath stringByResolvingSymlinksInPath] : nil;

    for (NSString *machoPath in machOPaths) {
        NSString *stdMachoPath = [machoPath stringByResolvingSymlinksInPath];
        BOOL isMainExec = (stdMainExecPath != nil && [stdMachoPath isEqualToString:stdMainExecPath]);
        NSString *relKey = [stdMachoPath hasPrefix:stdAppFolderPath]
            ? [stdMachoPath substringFromIndex:stdAppFolderPath.length]
            : stdMachoPath.lastPathComponent;
        NSDictionary *attrs = [fm attributesOfItemAtPath:machoPath error:nil];
        unsigned long long fileSize = [attrs fileSize];
        long long mtimeSec = (long long)[[attrs fileModificationDate] timeIntervalSince1970];
        NSString *curStamp = [NSString stringWithFormat:@"%llu:%lld", fileSize, mtimeSec];

        if (!isMainExec && cachedEntries[relKey] && [cachedEntries[relKey] isEqualToString:curStamp]) {
            nextEntries[relKey] = curStamp;
            skippedCount++;
            continue;
        }

        // 1. 签名之前调用 refreshFile，强制释放内核对该 inode 的旧代码签名映射缓存 (对齐官方 zsign.mm)
        refreshFile(machoPath);
        
        ZMachO macho;
        if (!macho.Init(machoPath.UTF8String)) {
            NSLog(@"[ZSignBridge] ⚠️ 无法初始化 Mach-O: %@", machoPath);
            failedCount++;
            if (failedFiles.count < 8) [failedFiles addObject:machoPath.lastPathComponent];
            continue;
        }
        
        // 2. 严格对齐官方 zsign.mm 第 226 行：所有切片统一以宿主 Bundle ID 写入代码签名，不带额外 Entitlements 与 CodeResources
        bool bRet = macho.Sign(&zSignAsset, true, strBundleId, "", "", "");
        macho.Free();
        
        if (!bRet) {
            NSLog(@"[ZSignBridge] ⚠️ Mach-O 切片签名失败: %@", machoPath.lastPathComponent);
            failedCount++;
            if (failedFiles.count < 8) [failedFiles addObject:machoPath.lastPathComponent];
        } else {
            // 3. 签名成功后立即调用 refreshFile，使系统内核建立全新的 vnode 页面映射 (对齐官方 zsign.mm 第 230 行)
            refreshFile(machoPath);
            NSDictionary *postAttrs = [fm attributesOfItemAtPath:machoPath error:nil];
            unsigned long long postSize = [postAttrs fileSize];
            long long postMtime = (long long)[[postAttrs fileModificationDate] timeIntervalSince1970];
            nextEntries[relKey] = [NSString stringWithFormat:@"%llu:%lld", postSize, postMtime];
            NSLog(@"[ZSignBridge] ✅ 成功写入切片代码签名: %@", machoPath.lastPathComponent);
        }
    }

    if (failedCount == 0) {
        NSDictionary *cacheOut = @{ @"key": certSigKey, @"entries": nextEntries };
        [cacheOut writeToFile:cachePath atomically:YES];
        if (skippedCount > 0) {
            NSLog(@"[ZSignBridge] ⚡️ 文件级增量签名生效：复用 %lu 个未变更切片，仅重签 %lu 个文件",
                  (unsigned long)skippedCount, (unsigned long)(machOPaths.count - skippedCount));
        }
    }

    if (failedCount > 0) {
        NSString *failedSummary = [failedFiles componentsJoinedByString:@", "];
        NSString *message = [NSString stringWithFormat:@"%lu 个 Mach-O 未能完成签名。失败文件: %@%@",
                             (unsigned long)failedCount,
                             failedSummary,
                             failedCount > failedFiles.count ? @" …" : @""];
        NSLog(@"[ZSignBridge] ❌ %@", message);
        if (error) {
            *error = [NSError errorWithDomain:@"ZSignError" code:4 userInfo:@{NSLocalizedDescriptionKey: message}];
        }
        return NO;
    }
    
    // 递归清除沙盒应用包及其 Frameworks 内部旧的 _CodeSignature 目录，避免 dyld 尝试加载失效的 CodeResources 导致 code signature invalid (errno=1)
    NSDirectoryEnumerator *cleanEnum = [fm enumeratorAtPath:appFolderPath];
    NSString *relPath = nil;
    NSMutableArray<NSString *> *codeSigPaths = [NSMutableArray array];
    while ((relPath = [cleanEnum nextObject])) {
        if ([relPath.lastPathComponent isEqualToString:@"_CodeSignature"]) {
            [codeSigPaths addObject:[appFolderPath stringByAppendingPathComponent:relPath]];
            [cleanEnum skipDescendants];
        }
    }
    for (NSString *sigPath in codeSigPaths) {
        [fm removeItemAtPath:sigPath error:nil];
    }
    
    // 确保包含有效的 embedded.mobileprovision 供 iOS 沙盒安全系统校验 Team ID 与开发者授权
    if (provisionPath && [fm fileExistsAtPath:provisionPath]) {
        NSString *destProv = [appFolderPath stringByAppendingPathComponent:@"embedded.mobileprovision"];
        [fm removeItemAtPath:destProv error:nil];
        [fm copyItemAtPath:provisionPath toPath:destProv error:nil];
    }
    
    // 主程序与所有动态库切片签名均已由 ZSign 逐一完成校验与写入
    NSLog(@"[ZSignBridge] 🎉 成功完成容器应用切片代码签名 (宿主 Bundle ID 授信，保留客态原始 Info.plist): %@", appFolderPath.lastPathComponent);
    return YES;
}

+ (nullable NSString *)getTeamIdFromP12Data:(NSData *)p12Data password:(nullable NSString *)password {
    if (!p12Data || p12Data.length < 500) {
        return nil;
    }
    
    ZSignAsset zSignAsset;
    const char *pass = password ? [password UTF8String] : "";
    
    if (!zSignAsset.InitSimple(p12Data.bytes, (int)p12Data.length, NULL, 0, pass)) {
        return nil;
    }
    
    if (zSignAsset.m_strTeamId.empty()) {
        return nil;
    }
    
    return [NSString stringWithUTF8String:zSignAsset.m_strTeamId.c_str()];
}

+ (nullable NSString *)getCertSHA1FromP12Data:(NSData *)p12Data password:(nullable NSString *)password {
    if (!p12Data || p12Data.length < 500) {
        return nil;
    }
    OSSL_PROVIDER_load(NULL, "legacy");
    OSSL_PROVIDER_load(NULL, "default");
    
    BIO *bio = BIO_new_mem_buf(p12Data.bytes, (int)p12Data.length);
    if (!bio) return nil;
    PKCS12 *p12 = d2i_PKCS12_bio(bio, NULL);
    BIO_free(bio);
    if (!p12) return nil;
    
    EVP_PKEY *pkey = NULL;
    X509 *cert = NULL;
    STACK_OF(X509) *ca = NULL;
    const char *passStr = password ? [password UTF8String] : "";
    int parseOk = PKCS12_parse(p12, passStr, &pkey, &cert, &ca);
    if (parseOk == 0) {
        ERR_clear_error();
        parseOk = PKCS12_parse(p12, "", &pkey, &cert, &ca);
    }
    if (parseOk == 0) {
        ERR_clear_error();
        parseOk = PKCS12_parse(p12, "password", &pkey, &cert, &ca);
    }
    if (parseOk == 0) {
        ERR_clear_error();
        parseOk = PKCS12_parse(p12, "123456", &pkey, &cert, &ca);
    }
    PKCS12_free(p12);
    
    NSString *sha1Hex = nil;
    if (parseOk != 0 && cert != NULL) {
        unsigned char md[EVP_MAX_MD_SIZE];
        unsigned int mdLen = 0;
        if (X509_digest(cert, EVP_sha1(), md, &mdLen) == 1 && mdLen == 20) {
            NSMutableString *hex = [NSMutableString stringWithCapacity:40];
            for (unsigned int i = 0; i < mdLen; i++) {
                [hex appendFormat:@"%02x", md[i]];
            }
            sha1Hex = [hex copy];
        }
    }
    
    if (pkey) EVP_PKEY_free(pkey);
    if (cert) X509_free(cert);
    if (ca) sk_X509_pop_free(ca, X509_free);
    return sha1Hex;
}

+ (BOOL)verifyP12Data:(NSData *)p12Data password:(nullable NSString *)password {
    if (!p12Data || p12Data.length < 500) {
        return NO;
    }
    ZSignAsset zSignAsset;
    const char *pass = password ? [password UTF8String] : "";
    return zSignAsset.InitSimple(p12Data.bytes, (int)p12Data.length, NULL, 0, pass);
}

+ (nullable NSData *)convertToLegacyP12Data:(NSData *)p12Data password:(nullable NSString *)password error:(NSError * _Nullable * _Nullable)error {
    return [self repackP12Data:p12Data oldPassword:password newPassword:password error:error];
}

+ (nullable NSData *)repackP12Data:(NSData *)p12Data
                       oldPassword:(nullable NSString *)oldPassword
                       newPassword:(nullable NSString *)newPassword
                             error:(NSError * _Nullable * _Nullable)error {
    if (!p12Data || p12Data.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"ZSignBridge" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"P12 数据为空"}];
        }
        return nil;
    }
    
    // 加载 OpenSSL 3 providers (default + legacy) 以支持解析现代 AES-256-CBC PBES2 等加密算法
    OSSL_PROVIDER_load(NULL, "legacy");
    OSSL_PROVIDER_load(NULL, "default");
    
    BIO *bio = BIO_new_mem_buf(p12Data.bytes, (int)p12Data.length);
    if (!bio) {
        if (error) {
            *error = [NSError errorWithDomain:@"ZSignBridge" code:-2 userInfo:@{NSLocalizedDescriptionKey: @"创建 OpenSSL BIO 失败"}];
        }
        return nil;
    }
    
    PKCS12 *p12 = d2i_PKCS12_bio(bio, NULL);
    BIO_free(bio);
    if (!p12) {
        if (error) {
            *error = [NSError errorWithDomain:@"ZSignBridge" code:-3 userInfo:@{NSLocalizedDescriptionKey: @"PKCS12 结构反序列化失败，可能不是标准的 P12 格式"}];
        }
        return nil;
    }
    
    EVP_PKEY *pkey = NULL;
    X509 *cert = NULL;
    STACK_OF(X509) *ca = NULL;
    const char *passStr = oldPassword ? [oldPassword UTF8String] : "";
    
    // 优先用传入旧密码解析
    int parseOk = PKCS12_parse(p12, passStr, &pkey, &cert, &ca);
    if (parseOk == 0 && (!oldPassword || oldPassword.length == 0)) {
        // 若旧密码为空解析失败，尝试空字符串密码或 "password" 容错
        ERR_clear_error();
        parseOk = PKCS12_parse(p12, "", &pkey, &cert, &ca);
        if (parseOk == 0) {
            ERR_clear_error();
            parseOk = PKCS12_parse(p12, "password", &pkey, &cert, &ca);
            if (parseOk != 0) {
                passStr = "password";
            }
        }
    }
    
    PKCS12_free(p12);
    
    if (parseOk == 0 || !pkey) {
        if (pkey) EVP_PKEY_free(pkey);
        if (cert) X509_free(cert);
        if (ca) sk_X509_pop_free(ca, X509_free);
        
        unsigned long errCode = ERR_get_error();
        char errBuf[256] = {0};
        ERR_error_string_n(errCode, errBuf, sizeof(errBuf));
        NSString *errMsg = [NSString stringWithFormat:@"P12 解析失败，请确认原证书密码是否正确 (%s)", errBuf];
        if (error) {
            *error = [NSError errorWithDomain:@"ZSignBridge" code:-25264 userInfo:@{NSLocalizedDescriptionKey: errMsg}];
        }
        return nil;
    }
    
    const char *outPassStr = newPassword ? [newPassword UTF8String] : passStr;
    
    // 🌟 核心转换：使用 iOS 系统底层原生 SecPKCS12Import 与 OpenSSL 3 default provider 均 100% 支持的
    // 标准 3DES (NID_pbe_WithSHA1And3_Key_TripleDES_CBC) 及 SHA-1 MAC 进行重新封装
    PKCS12 *legacyP12 = PKCS12_create(
        (char *)outPassStr,
        cert ? (char *)"Gnoix Apple Developer Certificate" : NULL,
        pkey,
        cert,
        ca,
        NID_pbe_WithSHA1And3_Key_TripleDES_CBC,
        NID_pbe_WithSHA1And3_Key_TripleDES_CBC,
        2048,
        -1,
        0
    );
    if (legacyP12) {
        PKCS12_set_mac(legacyP12, outPassStr, -1, NULL, 0, 2048, EVP_sha1());
    }
    
    EVP_PKEY_free(pkey);
    if (cert) X509_free(cert);
    if (ca) sk_X509_pop_free(ca, X509_free);
    
    if (!legacyP12) {
        if (error) {
            *error = [NSError errorWithDomain:@"ZSignBridge" code:-5 userInfo:@{NSLocalizedDescriptionKey: @"重新封装 Apple 标准兼容 PKCS#12 失败"}];
        }
        return nil;
    }
    
    BIO *outBio = BIO_new(BIO_s_mem());
    i2d_PKCS12_bio(outBio, legacyP12);
    PKCS12_free(legacyP12);
    
    BUF_MEM *bptr = NULL;
    BIO_get_mem_ptr(outBio, &bptr);
    NSData *legacyData = [NSData dataWithBytes:bptr->data length:bptr->length];
    BIO_free(outBio);
    
    NSLog(@"[ZSignBridge] 🎉 成功导出 Apple 标准 3DES Legacy P12 (大小: %lu 字节)", (unsigned long)legacyData.length);
    return legacyData;
}

+ (nullable NSData *)createLegacyP12FromCertPEM:(NSString *)certPEM
                                          caPEM:(nullable NSString *)caPEM
                                         keyPEM:(NSString *)keyPEM
                                       password:(NSString *)password
{
    if (!certPEM.length || !keyPEM.length) return nil;
    OSSL_PROVIDER_load(NULL, "default");
    
    NSData *certData = [certPEM dataUsingEncoding:NSUTF8StringEncoding];
    BIO *certBio = BIO_new_mem_buf(certData.bytes, (int)certData.length);
    if (!certBio) return nil;
    X509 *cert = PEM_read_bio_X509(certBio, NULL, NULL, NULL);
    BIO_free(certBio);
    if (!cert) return nil;
    
    NSData *keyData = [keyPEM dataUsingEncoding:NSUTF8StringEncoding];
    BIO *keyBio = BIO_new_mem_buf(keyData.bytes, (int)keyData.length);
    if (!keyBio) {
        X509_free(cert);
        return nil;
    }
    EVP_PKEY *pkey = PEM_read_bio_PrivateKey(keyBio, NULL, NULL, NULL);
    BIO_free(keyBio);
    if (!pkey) {
        X509_free(cert);
        return nil;
    }
    
    STACK_OF(X509) *caStack = NULL;
    if (caPEM && caPEM.length > 0) {
        NSData *caData = [caPEM dataUsingEncoding:NSUTF8StringEncoding];
        BIO *caBio = BIO_new_mem_buf(caData.bytes, (int)caData.length);
        if (caBio) {
            X509 *caCert = NULL;
            while ((caCert = PEM_read_bio_X509(caBio, NULL, NULL, NULL)) != NULL) {
                if (!caStack) caStack = sk_X509_new_null();
                sk_X509_push(caStack, caCert);
            }
            BIO_free(caBio);
        }
    }
    
    const char *passStr = password ? [password UTF8String] : "1";
    PKCS12 *p12 = PKCS12_create(
        (char *)passStr,
        (char *)"Gnoix OTA TLS Certificate",
        pkey,
        cert,
        caStack,
        NID_pbe_WithSHA1And3_Key_TripleDES_CBC,
        NID_pbe_WithSHA1And3_Key_TripleDES_CBC,
        2048,
        -1,
        0
    );
    if (p12) {
        PKCS12_set_mac(p12, passStr, -1, NULL, 0, 2048, EVP_sha1());
    }
    
    EVP_PKEY_free(pkey);
    X509_free(cert);
    if (caStack) sk_X509_pop_free(caStack, X509_free);
    if (!p12) return nil;
    
    BIO *outBio = BIO_new(BIO_s_mem());
    i2d_PKCS12_bio(outBio, p12);
    PKCS12_free(p12);
    
    BUF_MEM *bptr = NULL;
    BIO_get_mem_ptr(outBio, &bptr);
    NSData *outData = [NSData dataWithBytes:bptr->data length:bptr->length];
    BIO_free(outBio);
    return outData;
}

static NSDate *DateFromX509Time(const ASN1_TIME *tm) {
    if (!tm) return nil;
    struct tm t;
    memset(&t, 0, sizeof(struct tm));
    if (ASN1_TIME_to_tm(tm, &t) != 1) return nil;
    time_t timeSinceEpoch = timegm(&t);
    return [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)timeSinceEpoch];
}

+ (nullable NSDate *)getCertExpirationDateFromDERData:(NSData *)derData {
    if (!derData || derData.length < 64) return nil;
    const unsigned char *p = (const unsigned char *)derData.bytes;
    X509 *cert = d2i_X509(NULL, &p, (long)derData.length);
    if (!cert) return nil;
    const ASN1_TIME *tm = X509_get0_notAfter(cert);
    NSDate *date = DateFromX509Time(tm);
    X509_free(cert);
    return date;
}

+ (nullable NSDate *)getCertExpirationDateFromP12Data:(NSData *)p12Data password:(nullable NSString *)password {
    if (!p12Data || p12Data.length < 500) return nil;
    OSSL_PROVIDER_load(NULL, "legacy");
    OSSL_PROVIDER_load(NULL, "default");
    
    BIO *bio = BIO_new_mem_buf(p12Data.bytes, (int)p12Data.length);
    if (!bio) return nil;
    PKCS12 *p12 = d2i_PKCS12_bio(bio, NULL);
    BIO_free(bio);
    if (!p12) return nil;
    
    EVP_PKEY *pkey = NULL;
    X509 *cert = NULL;
    STACK_OF(X509) *ca = NULL;
    const char *passStr = password ? [password UTF8String] : "";
    int parseOk = PKCS12_parse(p12, passStr, &pkey, &cert, &ca);
    if (parseOk == 0) {
        ERR_clear_error();
        parseOk = PKCS12_parse(p12, "", &pkey, &cert, &ca);
    }
    if (parseOk == 0) {
        ERR_clear_error();
        parseOk = PKCS12_parse(p12, "password", &pkey, &cert, &ca);
    }
    if (parseOk == 0) {
        ERR_clear_error();
        parseOk = PKCS12_parse(p12, "123456", &pkey, &cert, &ca);
    }
    PKCS12_free(p12);
    
    NSDate *resDate = nil;
    if (parseOk != 0 && cert != NULL) {
        const ASN1_TIME *tm = X509_get0_notAfter(cert);
        resDate = DateFromX509Time(tm);
    }
    if (pkey) EVP_PKEY_free(pkey);
    if (cert) X509_free(cert);
    if (ca) sk_X509_pop_free(ca, X509_free);
    return resDate;
}

+ (NSDictionary *)checkCertRevocationWithDERData:(NSData *)derData {
    if (!derData || derData.length < 64) {
        return @{@"isRevoked": @(NO), @"statusText": @"未知数据"};
    }
    SecCertificateRef cert = SecCertificateCreateWithData(kCFAllocatorDefault, (__bridge CFDataRef)derData);
    if (!cert) {
        return @{@"isRevoked": @(NO), @"statusText": @"解析失败"};
    }
    
    SecPolicyRef basicPolicy = SecPolicyCreateBasicX509();
    SecPolicyRef revocationPolicy = SecPolicyCreateRevocation(kSecRevocationOCSPMethod | kSecRevocationCRLMethod);
    NSArray *policies = @[(__bridge id)basicPolicy, (__bridge id)revocationPolicy];
    
    SecTrustRef trust = NULL;
    OSStatus status = SecTrustCreateWithCertificates(cert, (__bridge CFTypeRef)policies, &trust);
    
    BOOL isRevoked = NO;
    NSString *statusText = @"未吊销 (正常生效)";
    
    if (status == errSecSuccess && trust != NULL) {
        CFErrorRef evalError = NULL;
        BOOL trusted = SecTrustEvaluateWithError(trust, &evalError);
        if (!trusted && evalError != NULL) {
            NSError *nsError = (__bridge NSError *)evalError;
            if (nsError.code == -67820 ||
                ([nsError.domain isEqualToString:@"NSOSStatusErrorDomain"] && nsError.code == -67820) ||
                [nsError.localizedDescription localizedCaseInsensitiveContainsString:@"revoked"]) {
                isRevoked = YES;
                statusText = @"已吊销 (Revoked)";
            }
        }
        CFRelease(trust);
    }
    if (basicPolicy) CFRelease(basicPolicy);
    if (revocationPolicy) CFRelease(revocationPolicy);
    CFRelease(cert);
    
    return @{@"isRevoked": @(isRevoked), @"statusText": statusText};
}

@end
