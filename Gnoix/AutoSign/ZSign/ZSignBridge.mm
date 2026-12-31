#import "ZSignBridge.h"
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#include "bundle.h"
#include "macho.h"
#include "openssl.h"
#import "../../Container/LCMachOHelper.h"
#include <string>
#include <vector>
#include <set>
#include <algorithm>
#include <openssl/pkcs12.h>
#include <openssl/evp.h>
#include <openssl/x509.h>
#include <openssl/pem.h>
#include <openssl/cms.h>
#include <openssl/pkcs7.h>
#include <openssl/provider.h>
#include <openssl/err.h>
#include <fcntl.h>
#include <unistd.h>
#include <libkern/OSByteOrder.h>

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
        if (!initOk) {
            // #29：严禁在提供了 P12/描述文件但初始化失败时静默降级 Ad-Hoc，
            // Ad-Hoc 签名安装后打开会直接报「无法验证完整性」，必须把真实失败原因返回给上层。
            if (error) {
                *error = [NSError errorWithDomain:@"ZSignError" code:1 userInfo:@{NSLocalizedDescriptionKey: @"签名证书或描述文件初始化失败（P12 密码错误、描述文件损坏或不匹配），已取消签名"}];
            }
            return NO;
        }
    } else if (hasP12 || hasProv) {
        if (error) {
            *error = [NSError errorWithDomain:@"ZSignError" code:1 userInfo:@{NSLocalizedDescriptionKey: @"缺少 P12 证书或描述文件，无法完成签名"}];
        }
        return NO;
    } else {
        initOk = zSignAsset.Init("", "", "", "", "", true, false, false);
        if (!initOk) {
            if (error) {
                *error = [NSError errorWithDomain:@"ZSignError" code:1 userInfo:@{NSLocalizedDescriptionKey: @"初始化签名资产失败"}];
            }
            return NO;
        }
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

/// 读取 Mach-O 文件头判断是否为 MH_OBJECT 目标文件 (包内散装 .o 等中间产物)：
/// 这类文件不是可加载镜像，签名时直接跳过且不计失败 (字节序处理与本文件既有代码一致)
static uint32_t GnoixMachOReadU32(int fd, uint64_t offset) {
    uint32_t value = 0;
    if (pread(fd, &value, sizeof(value), (off_t)offset) != (ssize_t)sizeof(value)) {
        return 0;
    }
    return value;
}

static uint64_t GnoixMachOReadU64(int fd, uint64_t offset) {
    uint64_t value = 0;
    if (pread(fd, &value, sizeof(value), (off_t)offset) != (ssize_t)sizeof(value)) {
        return 0;
    }
    return value;
}

static BOOL GnoixMachOIsObjectFile(NSString *path) {
    static const uint32_t kMHMagic = 0xfeedface;
    static const uint32_t kMHMagic64 = 0xfeedfacf;
    static const uint32_t kMHCigam = 0xcefaedfe;
    static const uint32_t kMHCigam64 = 0xcffaedfe;
    static const uint32_t kFatMagic = 0xcafebabe;
    static const uint32_t kFatCigam = 0xbebafeca;
    static const uint32_t kFatMagic64 = 0xcafebabf;
    static const uint32_t kFatCigam64 = 0xbfbafeca;
    static const uint32_t kMHObjectFileType = 0x1; // MH_OBJECT

    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return NO;
    uint32_t magic = GnoixMachOReadU32(fd, 0);
    BOOL result = NO;
    if (magic == kMHMagic || magic == kMHMagic64 || magic == kMHCigam || magic == kMHCigam64) {
        // thin 文件: mach_header 的 filetype 位于偏移 12
        uint32_t filetype = GnoixMachOReadU32(fd, 12);
        if (magic == kMHCigam || magic == kMHCigam64) {
            filetype = OSSwapInt32(filetype);
        }
        result = (filetype == kMHObjectFileType);
    } else if (magic == kFatMagic || magic == kFatCigam || magic == kFatMagic64 || magic == kFatCigam64) {
        // fat / fat64 文件: 全部切片都是 MH_OBJECT 才判定为目标文件
        BOOL isFat64 = (magic == kFatMagic64 || magic == kFatCigam64);
        BOOL swap = (magic == kFatCigam || magic == kFatCigam64);
        uint32_t nfat = GnoixMachOReadU32(fd, 4);
        if (swap) nfat = OSSwapInt32(nfat);
        if (nfat > 0 && nfat <= 64) {
            result = YES;
            for (uint32_t i = 0; i < nfat; i++) {
                uint64_t sliceOffset = 0;
                if (isFat64) {
                    uint64_t archOffset = 8 + (uint64_t)i * 32; // fat_arch_64 (32 字节)，offset 位于偏移 8
                    sliceOffset = GnoixMachOReadU64(fd, archOffset + 8);
                    if (swap) sliceOffset = OSSwapInt64(sliceOffset);
                } else {
                    uint64_t archOffset = 8 + (uint64_t)i * 20; // fat_arch (20 字节)，offset 位于偏移 8
                    uint32_t off32 = GnoixMachOReadU32(fd, archOffset + 8);
                    if (swap) off32 = OSSwapInt32(off32);
                    sliceOffset = off32;
                }
                uint32_t sliceMagic = GnoixMachOReadU32(fd, sliceOffset);
                uint32_t filetype = GnoixMachOReadU32(fd, sliceOffset + 12);
                if (sliceMagic == kMHCigam || sliceMagic == kMHCigam64) {
                    filetype = OSSwapInt32(filetype);
                }
                if (filetype != kMHObjectFileType) {
                    result = NO;
                    break;
                }
            }
        }
    }
    close(fd);
    return result;
}


#pragma mark - 签名结构校验（防止半签名/旧版 CDHashes2 被缓存复用）

static uint32_t GnoixReadLE32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static uint32_t GnoixReadBE32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}
static uint64_t GnoixReadBE64(const uint8_t *p) {
    return ((uint64_t)GnoixReadBE32(p) << 32) | (uint64_t)GnoixReadBE32(p + 4);
}
static NSString *GnoixHexString(const uint8_t *bytes, size_t len) {
    static const char hex[] = "0123456789abcdef";
    std::string out;
    out.reserve(len * 2);
    for (size_t i = 0; i < len; i++) {
        out.push_back(hex[bytes[i] >> 4]);
        out.push_back(hex[bytes[i] & 0x0F]);
    }
    return [NSString stringWithUTF8String:out.c_str()];
}

/// 校验单个 thin Mach-O 切片：LC_CODE_SIGNATURE -> SuperBlob -> CodeDirectory 页哈希 -> CMS CDHashes2 与所有 CD 哈希一一匹配
static BOOL GnoixVerifyThinMachOSignature(const uint8_t *base, size_t sliceLen, NSString **outReason) {
    if (!base || sliceLen < 32 || GnoixReadLE32(base) != 0xfeedfacf) {
        if (outReason) *outReason = @"非 arm64 MH_MAGIC_64 Mach-O";
        return NO;
    }
    uint32_t ncmds = GnoixReadLE32(base + 16);
    uint32_t sizeofcmds = GnoixReadLE32(base + 20);
    if (ncmds == 0 || ncmds > 4096 || (uint64_t)32 + sizeofcmds > sliceLen) {
        if (outReason) *outReason = @"Mach-O 头/加载命令越界";
        return NO;
    }
    uint64_t codesigOff = 0, codesigSize = 0;
    size_t lcOff = 32;
    for (uint32_t i = 0; i < ncmds; i++) {
        if (lcOff + 8 > sliceLen) break;
        uint32_t cmd = GnoixReadLE32(base + lcOff);
        uint32_t cmdsize = GnoixReadLE32(base + lcOff + 4);
        if (cmdsize < 8 || lcOff + cmdsize > sliceLen) break;
        if (cmd == 0x1d /* LC_CODE_SIGNATURE */ && cmdsize >= 16) {
            codesigOff = GnoixReadLE32(base + lcOff + 8);
            codesigSize = GnoixReadLE32(base + lcOff + 12);
            break;
        }
        lcOff += cmdsize;
    }
    if (codesigOff == 0 || codesigSize < 12 || codesigOff + codesigSize > sliceLen) {
        if (outReason) *outReason = @"缺少有效 LC_CODE_SIGNATURE";
        return NO;
    }
    const uint8_t *sb = base + codesigOff;
    if (GnoixReadBE32(sb) != 0xfade0cc0) {
        if (outReason) *outReason = @"SuperBlob magic 异常";
        return NO;
    }
    uint32_t sbLen = GnoixReadBE32(sb + 4);
    uint32_t sbCount = GnoixReadBE32(sb + 8);
    if (sbLen < 12 || sbLen > codesigSize || sbCount == 0 || sbCount > 32 || sbLen < 12 + sbCount * 8) {
        if (outReason) *outReason = @"SuperBlob 长度/槽位数量异常";
        return NO;
    }
    std::set<std::string> expectedCDHashes;
    const uint8_t *cmsDER = NULL;
    uint32_t cmsDERLen = 0;
    NSUInteger cdCount = 0;
    for (uint32_t i = 0; i < sbCount; i++) {
        uint32_t typ = GnoixReadBE32(sb + 12 + i * 8);
        uint32_t off = GnoixReadBE32(sb + 12 + i * 8 + 4);
        if (off < 12 + sbCount * 8 || off + 8 > sbLen) {
            if (outReason) *outReason = @"签名槽位移越界";
            return NO;
        }
        const uint8_t *blob = sb + off;
        uint32_t blobMagic = GnoixReadBE32(blob);
        uint32_t blobLen = GnoixReadBE32(blob + 4);
        if (blobLen < 8 || off + blobLen > sbLen) {
            if (outReason) *outReason = @"签名槽长度越界";
            return NO;
        }
        if (typ == 0x0 || typ == 0x1000) { // CodeDirectory / alternate CodeDirectory
            if (blobMagic != 0xfade0c02 || blobLen < 44) {
                if (outReason) *outReason = @"CodeDirectory magic/长度异常";
                return NO;
            }
            uint32_t hashOffset = GnoixReadBE32(blob + 16);
            uint32_t nSpecialSlots = GnoixReadBE32(blob + 24);
            uint32_t nCodeSlots = GnoixReadBE32(blob + 28);
            uint32_t codeLimit = GnoixReadBE32(blob + 32);
            uint8_t hashSize = blob[36];
            uint8_t hashType = blob[37];
            uint8_t pageSizePower = blob[39];
            uint32_t pageSize = (pageSizePower <= 20) ? (1u << pageSizePower) : 0;
            if (pageSize == 0 || pageSize < 4096 || hashType == 0 || hashType > 2 ||
                hashSize != (hashType == 1 ? 20 : 32) ||
                codeLimit == 0 || codeLimit > codesigOff ||
                (uint64_t)hashOffset + (uint64_t)nCodeSlots * hashSize > blobLen ||
                (uint64_t)nSpecialSlots * hashSize > hashOffset) {
                if (outReason) *outReason = @"CodeDirectory 字段异常";
                return NO;
            }
            uint32_t pages = (codeLimit + pageSize - 1) / pageSize;
            if (pages != nCodeSlots) {
                if (outReason) *outReason = @"CodeDirectory 页数不匹配";
                return NO;
            }
            uint8_t digest[32];
            unsigned int digestLen = 0;
            for (uint32_t p = 0; p < nCodeSlots; p++) {
                size_t start = (size_t)p * pageSize;
                size_t remain = (size_t)codeLimit - start;
                size_t chunkLen = remain < pageSize ? remain : pageSize;
                if (hashType == 1) {
                    CC_SHA1(base + start, (CC_LONG)chunkLen, digest);
                    digestLen = 20;
                } else {
                    CC_SHA256(base + start, (CC_LONG)chunkLen, digest);
                    digestLen = 32;
                }
                const uint8_t *stored = blob + hashOffset + (size_t)p * hashSize;
                if (memcmp(digest, stored, digestLen) != 0) {
                    if (outReason) *outReason = [NSString stringWithFormat:@"CodeDirectory 第 %u 页哈希不匹配", p];
                    return NO;
                }
            }
            if (hashType == 1) {
                CC_SHA1(blob, (CC_LONG)blobLen, digest);
                digestLen = 20;
            } else {
                CC_SHA256(blob, (CC_LONG)blobLen, digest);
                digestLen = 32;
            }
            NSString *cdHash = GnoixHexString(digest, digestLen);
            expectedCDHashes.insert(std::string(cdHash.UTF8String));
            cdCount++;
        } else if (typ == 0x10000) { // CMS signature slot
            if (blobMagic != 0xfade0b01 || blobLen <= 8) {
                if (outReason) *outReason = @"CMS 签名槽异常";
                return NO;
            }
            cmsDER = blob + 8;
            cmsDERLen = blobLen - 8;
        }
    }
    if (cdCount == 0 || cmsDER == NULL || cmsDERLen == 0) {
        if (outReason) *outReason = @"缺少 CodeDirectory 或 CMS 签名";
        return NO;
    }
    jvalue jvInfo;
    if (!ZSignAsset::GetCMSInfo((uint8_t *)cmsDER, cmsDERLen, jvInfo) ||
        !jvInfo["attrs"].has("CDHashes2") || jvInfo["attrs"]["CDHashes2"]["data"].size() == 0) {
        if (outReason) *outReason = @"CMS CDHashes2 属性缺失或无法解析";
        return NO;
    }
    std::set<std::string> actualCDHashes;
    size_t nHashes = jvInfo["attrs"]["CDHashes2"]["data"].size();
    for (size_t i = 0; i < nHashes; i++) {
        std::string h = jvInfo["attrs"]["CDHashes2"]["data"][(int)i].as_cstr();
        std::transform(h.begin(), h.end(), h.begin(), ::tolower);
        actualCDHashes.insert(h);
    }
    if (actualCDHashes.size() != expectedCDHashes.size()) {
        if (outReason) *outReason = [NSString stringWithFormat:@"CMS CDHashes2 数量不匹配 (%zu != %zu)", actualCDHashes.size(), expectedCDHashes.size()];
        return NO;
    }
    for (std::set<std::string>::const_iterator it = expectedCDHashes.begin(); it != expectedCDHashes.end(); ++it) {
        if (actualCDHashes.find(*it) == actualCDHashes.end()) {
            if (outReason) *outReason = @"CMS CDHashes2 缺少主/备选 CodeDirectory 哈希项";
            return NO;
        }
    }
    return YES;
}

static BOOL GnoixVerifyMachOSignature(NSString *path, NSString **outReason) {
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (!data || data.length < 32) {
        if (outReason) *outReason = @"无法读取或文件过短";
        return FALSE;
    }
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    size_t len = data.length;
    uint32_t magicBE = GnoixReadBE32(bytes);
    if (magicBE == 0xcafebabe || magicBE == 0xcafebabf) {
        bool is64 = (magicBE == 0xcafebabf);
        uint32_t nfat = GnoixReadBE32(bytes + 4);
        if (nfat == 0 || nfat > 64) {
            if (outReason) *outReason = @"fat 头异常";
            return NO;
        }
        size_t entrySize = is64 ? 32 : 20;
        if (8 + (size_t)nfat * entrySize > len) {
            if (outReason) *outReason = @"fat 头越界";
            return NO;
        }
        for (uint32_t i = 0; i < nfat; i++) {
            const uint8_t *entry = bytes + 8 + (size_t)i * entrySize;
            uint64_t off = is64 ? GnoixReadBE64(entry + 8) : GnoixReadBE32(entry + 8);
            uint64_t sz = is64 ? GnoixReadBE64(entry + 16) : GnoixReadBE32(entry + 12);
            if (off + sz > len) {
                if (outReason) *outReason = @"fat 切片越界";
                return NO;
            }
            NSString *sliceReason = nil;
            if (!GnoixVerifyThinMachOSignature(bytes + off, (size_t)sz, &sliceReason)) {
                if (outReason) *outReason = sliceReason ?: @"fat 切片签名校验失败";
                return NO;
            }
        }
        return YES;
    }
    return GnoixVerifyThinMachOSignature(bytes, len, outReason);
}

static NSArray<NSString *> *GnoixCollectMachOFilesForVerify(NSString *appFolderPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *bundleURL = [NSURL fileURLWithPath:appFolderPath];
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtURL:bundleURL
                                 includingPropertiesForKeys:@[NSURLIsRegularFileKey]
                                                    options:NSDirectoryEnumerationSkipsHiddenFiles
                                               errorHandler:nil];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSURL *fileURL in enumerator) {
        NSNumber *isRegularFile = nil;
        if (![fileURL getResourceValue:&isRegularFile forKey:NSURLIsRegularFileKey error:nil] || ![isRegularFile boolValue]) {
            continue;
        }
        NSString *path = fileURL.path;
        NSString *lastComp = path.lastPathComponent;
        if ([lastComp hasSuffix:@".bak"] || [lastComp hasSuffix:@".orig"] || [lastComp containsString:@"troll-fools"] ||
            [path containsString:@"_CodeSignature"] || [lastComp hasSuffix:@".dSYM"]) {
            continue;
        }
        if ([LCMachOHelper isMachOFile:path] && !GnoixMachOIsObjectFile(path)) {
            [paths addObject:path];
        }
    }
    return paths;
}

+ (BOOL)verifyContainerMachOFiles:(NSString *)appFolderPath error:(NSError * _Nullable * _Nullable)error
{
    NSArray<NSString *> *paths = GnoixCollectMachOFilesForVerify(appFolderPath);
    if (paths.count == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"ZSignError" code:7 userInfo:@{NSLocalizedDescriptionKey: @"插件/容器中未找到可校验的 Mach-O 文件"}];
        }
        return NO;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *rootStd = [appFolderPath stringByResolvingSymlinksInPath];
    NSMutableArray<NSString *> *failures = [NSMutableArray array];
    for (NSString *path in paths) {
        NSString *reason = nil;
        if (!GnoixVerifyMachOSignature(path, &reason)) {
            NSString *stdPath = [path stringByResolvingSymlinksInPath];
            NSString *rel = [stdPath hasPrefix:rootStd] ? [stdPath substringFromIndex:rootStd.length] : path.lastPathComponent;
            if (rel.length == 0) rel = path.lastPathComponent;
            [failures addObject:[NSString stringWithFormat:@"%@ (%@)", rel, reason ?: @"未知错误"]];
        }
    }
    if (failures.count > 0) {
        NSString *summary = [[failures subarrayWithRange:NSMakeRange(0, MIN(failures.count, (NSUInteger)4))] componentsJoinedByString:@"; "];
        NSString *msg = [NSString stringWithFormat:@"签名校验失败（%lu 个文件）：%@%@",
                         (unsigned long)failures.count, summary,
                         failures.count > 4 ? @" ..." : @""];
        NSLog(@"[ZSignBridge] ❌ %@", msg);
        if (error) {
            *error = [NSError errorWithDomain:@"ZSignError" code:6 userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
        return NO;
    }
    NSLog(@"[ZSignBridge] ✅ 已完成 %lu 个 Mach-O 的 CodeDirectory / CMS 签名结构校验", (unsigned long)paths.count);
    return YES;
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
    // 仅在回退使用默认 LCCertificateData 且未提供密码时才补默认密码（优先从 Keychain 读取）；
    // 外部显式传入企业/分发 P12（常见空密码 ""）时绝不覆盖调用方密码！
    if (password == nil || (usedDefaultCert && password.length == 0)) {
        NSString *kcPass = nil;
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
        NSData *provFileData = provURL ? [NSData dataWithContentsOfURL:provURL] : nil;
        if (provFileData.length > 0) {
            NSData *xmlStart = [@"<?xml" dataUsingEncoding:NSUTF8StringEncoding];
            NSData *xmlEnd = [@"</plist>" dataUsingEncoding:NSUTF8StringEncoding];
            NSRange startR = [provFileData rangeOfData:xmlStart options:0 range:NSMakeRange(0, provFileData.length)];
            NSRange endR = (startR.location != NSNotFound)
                ? [provFileData rangeOfData:xmlEnd options:NSDataSearchBackwards range:NSMakeRange(startR.location, provFileData.length - startR.location)]
                : NSMakeRange(NSNotFound, 0);
            if (startR.location != NSNotFound && endR.location != NSNotFound) {
                NSData *plistData = [provFileData subdataWithRange:NSMakeRange(startR.location, NSMaxRange(endR) - startR.location)];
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
            if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) == errSecSuccess && result) {
                NSData *data = (__bridge_transfer NSData *)result;
                NSString *str = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                if (str.length > 0) {
                    kcPass = str;
                    break;
                }
            }
        }
        password = kcPass ?: ([defaults stringForKey:@"LCCertificatePassword"] ?: @"");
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
            *error = [NSError errorWithDomain:@"ZSignError" code:1 userInfo:@{NSLocalizedDescriptionKey: @"未找到有效的免 JIT 签名证书 (P12) 或密码错误，请前往「容器 → 设置」登录 Apple ID 或导入独立 P12 证书后再启动容器。"}];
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
    
    NSString *mainExecName = guestInfo[@"CFBundleExecutable"];
    NSString *mainExecPath = (mainExecName && mainExecName.length > 0) ? [appFolderPath stringByAppendingPathComponent:mainExecName] : nil;
    BOOL hasInfoPlist = [[NSFileManager defaultManager] fileExistsAtPath:infoPlistPath];

    NSURL *bundleURL = [NSURL fileURLWithPath:appFolderPath];
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtURL:bundleURL
                                 includingPropertiesForKeys:@[NSURLIsRegularFileKey]
                                                    options:NSDirectoryEnumerationSkipsHiddenFiles
                                               errorHandler:nil];
    
    NSMutableArray<NSString *> *machOPaths = [NSMutableArray array];
    NSUInteger objectFileCount = 0;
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
            // MH_OBJECT 目标文件不是可加载镜像：跳过签名且不计失败，避免一个散装 .o 拖垮整包签名
            if (GnoixMachOIsObjectFile(path)) {
                objectFileCount++;
                continue;
            }
            [machOPaths addObject:path];
        }
    }
    
    NSLog(@"[ZSignBridge] 🔍 检测到 %lu 个 Mach-O 二进制文件需执行切片独立签名 (有效宿主 ID: %@)，另跳过 %lu 个 MH_OBJECT 目标文件", (unsigned long)machOPaths.count, effectiveBundleId, (unsigned long)objectFileCount);
    // code 5 语义收紧：对 .app 包仅当主可执行文件缺失 / 不是可签名 Mach-O 时触发；
    // 无 Info.plist 的普通目录 (如插件目录) 维持"零 Mach-O 才触发"的旧语义
    if (hasInfoPlist) {
        BOOL mainExecValid = (mainExecPath && [[NSFileManager defaultManager] fileExistsAtPath:mainExecPath]
                              && [LCMachOHelper isMachOFile:mainExecPath] && !GnoixMachOIsObjectFile(mainExecPath));
        if (!mainExecValid) {
            if (error) {
                *error = [NSError errorWithDomain:@"ZSignError" code:5 userInfo:@{NSLocalizedDescriptionKey: @"未找到应用主可执行文件，或主程序不是有效的 Mach-O 二进制"}];
            }
            return NO;
        }
    }
    if (machOPaths.count == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"ZSignError" code:5 userInfo:@{NSLocalizedDescriptionKey: @"应用包中未找到可签名的 Mach-O 文件"}];
        }
        return NO;
    }

    NSUInteger failedCount = 0;
    NSUInteger skippedCount = 0;
    BOOL mainExecFailed = NO;
    NSMutableArray<NSString *> *failedRelPaths = [NSMutableArray array];

    // 文件级增量切片签名缓存 v3：使用 P12 与描述文件真实 SHA-256 + 宿主可执行文件 mtime/size + effectiveBundleId，
    // v3 同时强制废弃旧版 ZSign（CDHashes2 缺少主 CodeDirectory 哈希项）产出的签名缓存；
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
    NSString *certSigKey = [NSString stringWithFormat:@"v3|%@|%@", effectiveBundleId, shaHex];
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
            if (isMainExec) {
                mainExecFailed = YES;
            } else {
                failedCount++;
            }
            [failedRelPaths addObject:relKey];
            continue;
        }
        
        // 2. 严格对齐官方 zsign.mm 第 226 行：所有切片统一以宿主 Bundle ID 写入代码签名，不带额外 Entitlements 与 CodeResources
        bool bRet = macho.Sign(&zSignAsset, true, strBundleId, "", "", "");
        macho.Free();
        
        if (!bRet) {
            NSLog(@"[ZSignBridge] ⚠️ Mach-O 切片签名失败: %@", machoPath.lastPathComponent);
            if (isMainExec) {
                mainExecFailed = YES;
            } else {
                failedCount++;
            }
            [failedRelPaths addObject:relKey];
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

    if (!mainExecFailed) {
        // 主程序签名成功即整体成功：写入增量缓存 (失败的非关键文件不在缓存内，下次自动重试)
        NSDictionary *cacheOut = @{ @"key": certSigKey, @"entries": nextEntries };
        [cacheOut writeToFile:cachePath atomically:YES];
        if (skippedCount > 0) {
            NSLog(@"[ZSignBridge] ⚡️ 文件级增量签名生效：复用 %lu 个未变更切片，仅重签 %lu 个文件",
                  (unsigned long)skippedCount, (unsigned long)(machOPaths.count - skippedCount));
        }
    }

    if (mainExecFailed) {
        NSString *message = [NSString stringWithFormat:@"主可执行文件 %@ 签名失败，应用无法完成签名", mainExecName.length > 0 ? mainExecName : @"(未知)"];
        NSLog(@"[ZSignBridge] ❌ %@", message);
        if (error) {
            *error = [NSError errorWithDomain:@"ZSignError" code:4 userInfo:@{NSLocalizedDescriptionKey: message}];
        }
        return NO;
    }

    if (failedCount > 0) {
        NSString *failedList = [failedRelPaths componentsJoinedByString:@", "];
        if (!hasInfoPlist) {
            // 插件/无 Info.plist 目录模式：任一 Mach-O 签名失败必须直接返回 NO，避免静默掩盖真实失败原因
            NSString *message = [NSString stringWithFormat:@"%lu 个 Mach-O 签名失败：%@",
                                 (unsigned long)failedCount, failedList];
            NSLog(@"[ZSignBridge] ❌ %@", message);
            if (error) {
                *error = [NSError errorWithDomain:@"ZSignError" code:4 userInfo:@{NSLocalizedDescriptionKey: message}];
            }
            return NO;
        }
        // 逐文件容错：非关键 Mach-O (次要 dylib / 资源型二进制) 签名失败只跳过并记录相对路径清单，不再拖垮整包
        NSLog(@"[ZSignBridge] ⚠️ %lu 个非关键 Mach-O 签名失败已跳过 (主程序不受影响): %@",
              (unsigned long)failedCount, failedList);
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

static NSString * _Nullable GnoixExtractThinMachOLeafCertSHA1(const uint8_t *base, size_t sliceLen) {
    if (!base || sliceLen < 32 || GnoixReadLE32(base) != 0xfeedfacf) {
        return nil;
    }
    uint32_t ncmds = GnoixReadLE32(base + 16);
    uint32_t sizeofcmds = GnoixReadLE32(base + 20);
    if (ncmds == 0 || ncmds > 4096 || (uint64_t)32 + sizeofcmds > sliceLen) {
        return nil;
    }
    uint64_t codesigOff = 0, codesigSize = 0;
    size_t lcOff = 32;
    for (uint32_t i = 0; i < ncmds; i++) {
        if (lcOff + 8 > sliceLen) break;
        uint32_t cmd = GnoixReadLE32(base + lcOff);
        uint32_t cmdsize = GnoixReadLE32(base + lcOff + 4);
        if (cmdsize < 8 || lcOff + cmdsize > sliceLen) break;
        if (cmd == 0x1d /* LC_CODE_SIGNATURE */ && cmdsize >= 16) {
            codesigOff = GnoixReadLE32(base + lcOff + 8);
            codesigSize = GnoixReadLE32(base + lcOff + 12);
            break;
        }
        lcOff += cmdsize;
    }
    if (codesigOff == 0 || codesigSize < 12 || codesigOff + codesigSize > sliceLen) {
        return nil;
    }
    const uint8_t *sb = base + codesigOff;
    if (GnoixReadBE32(sb) != 0xfade0cc0) {
        return nil;
    }
    uint32_t sbLen = GnoixReadBE32(sb + 4);
    uint32_t sbCount = GnoixReadBE32(sb + 8);
    if (sbLen < 12 || sbLen > codesigSize || sbCount == 0 || sbCount > 32 || sbLen < 12 + sbCount * 8) {
        return nil;
    }
    const uint8_t *cmsDER = NULL;
    uint32_t cmsDERLen = 0;
    for (uint32_t i = 0; i < sbCount; i++) {
        uint32_t typ = GnoixReadBE32(sb + 12 + i * 8);
        uint32_t off = GnoixReadBE32(sb + 12 + i * 8 + 4);
        if (typ != 0x10000) continue;
        if (off < 12 + sbCount * 8 || off + 8 > sbLen) continue;
        const uint8_t *blob = sb + off;
        uint32_t blobMagic = GnoixReadBE32(blob);
        uint32_t blobLen = GnoixReadBE32(blob + 4);
        if (blobMagic == 0xfade0b01 && blobLen > 8 && off + blobLen <= sbLen) {
            cmsDER = blob + 8;
            cmsDERLen = blobLen - 8;
            break;
        }
    }
    if (cmsDER == NULL || cmsDERLen == 0) {
        return nil;
    }

    NSString *result = nil;
    const unsigned char *p = cmsDER;
    CMS_ContentInfo *cms = d2i_CMS_ContentInfo(NULL, &p, (long)cmsDERLen);
    if (cms) {
        STACK_OF(X509) *signers = CMS_get0_signers(cms);
        if (signers && sk_X509_num(signers) > 0) {
            X509 *leaf = sk_X509_value(signers, 0);
            if (leaf) {
                unsigned char md[EVP_MAX_MD_SIZE];
                unsigned int mdLen = 0;
                if (X509_digest(leaf, EVP_sha1(), md, &mdLen) == 1 && mdLen == 20) {
                    result = GnoixHexString(md, mdLen);
                }
            }
        }
        if (signers) {
            // CMS_get0_signers 返回非持有栈，仅释放容器避免 double-free
            sk_X509_free(signers);
        }
        CMS_ContentInfo_free(cms);
    }

    if (!result) {
        ERR_clear_error();
        const unsigned char *p7Ptr = cmsDER;
        PKCS7 *p7 = d2i_PKCS7(NULL, &p7Ptr, (long)cmsDERLen);
        if (p7) {
            STACK_OF(X509) *signers = PKCS7_get0_signers(p7, NULL, 0);
            if (signers && sk_X509_num(signers) > 0) {
                X509 *leaf = sk_X509_value(signers, 0);
                if (leaf) {
                    unsigned char md[EVP_MAX_MD_SIZE];
                    unsigned int mdLen = 0;
                    if (X509_digest(leaf, EVP_sha1(), md, &mdLen) == 1 && mdLen == 20) {
                        result = GnoixHexString(md, mdLen);
                    }
                }
            }
            if (signers) {
                // PKCS7_get0_signers 返回非持有栈，仅释放容器避免 double-free
                sk_X509_free(signers);
            }
            PKCS7_free(p7);
        }
        ERR_clear_error();
    }

    return result;
}

+ (nullable NSString *)getMachOLeafCertSHA1AtPath:(NSString *)machoPath {
    if (!machoPath || machoPath.length == 0) return nil;
    NSData *data = [NSData dataWithContentsOfFile:machoPath options:NSDataReadingMappedIfSafe error:nil];
    if (!data || data.length < 32) return nil;
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    size_t len = data.length;
    uint32_t magicBE = GnoixReadBE32(bytes);
    if (magicBE == 0xcafebabe || magicBE == 0xcafebabf) {
        bool is64 = (magicBE == 0xcafebabf);
        uint32_t nfat = GnoixReadBE32(bytes + 4);
        if (nfat == 0 || nfat > 64) return nil;
        size_t entrySize = is64 ? 32 : 20;
        if (8 + (size_t)nfat * entrySize > len) return nil;

        const uint8_t *fallbackSlice = NULL;
        size_t fallbackLen = 0;
        for (uint32_t i = 0; i < nfat; i++) {
            const uint8_t *entry = bytes + 8 + (size_t)i * entrySize;
            uint32_t cputype = GnoixReadBE32(entry);
            uint64_t off = is64 ? GnoixReadBE64(entry + 8) : GnoixReadBE32(entry + 8);
            uint64_t sz = is64 ? GnoixReadBE64(entry + 16) : GnoixReadBE32(entry + 12);
            if (off + sz > len || sz < 32) continue;
            if (GnoixReadLE32(bytes + off) != 0xfeedfacf) continue;
            if (cputype == 0x0100000c /* CPU_TYPE_ARM64 */) {
                return GnoixExtractThinMachOLeafCertSHA1(bytes + off, (size_t)sz);
            }
            if (!fallbackSlice) {
                fallbackSlice = bytes + off;
                fallbackLen = (size_t)sz;
            }
        }
        if (fallbackSlice) {
            return GnoixExtractThinMachOLeafCertSHA1(fallbackSlice, fallbackLen);
        }
        return nil;
    }
    return GnoixExtractThinMachOLeafCertSHA1(bytes, len);
}

@end
