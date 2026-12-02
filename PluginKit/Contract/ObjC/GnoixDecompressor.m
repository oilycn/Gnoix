//
//  GnoixDecompressor.m
//  Gnoix
//
//  万能流解压引擎 (支持 Gzip, XZ, LZMA Alone, Bzip2)
//

#import "GnoixDecompressor.h"
#import <zlib.h>
#import <dlfcn.h>

// 标准 liblzma (XZ Utils) 结构体定义 (与 arm64 / x86_64 ABI 严格对齐)
typedef struct {
    const uint8_t *next_in;
    size_t avail_in;
    uint64_t total_in;

    uint8_t *next_out;
    size_t avail_out;
    uint64_t total_out;

    const void *allocator;
    void *internal;

    void *reserved_ptr1;
    void *reserved_ptr2;
    void *reserved_ptr3;
    void *reserved_ptr4;
    uint64_t reserved_int1;
    uint64_t reserved_int2;
    size_t reserved_int3;
    size_t reserved_int4;
    int reserved_enum1;
    int reserved_enum2;
} gnoix_lzma_stream;

typedef int (*fn_lzma_auto_decoder)(gnoix_lzma_stream *strm, uint64_t memlimit, uint32_t flags);
typedef int (*fn_lzma_alone_decoder)(gnoix_lzma_stream *strm, uint64_t memlimit);
typedef int (*fn_lzma_code)(gnoix_lzma_stream *strm, int action);
typedef void (*fn_lzma_end)(gnoix_lzma_stream *strm);

#define GNOIX_LZMA_RUN 0
#define GNOIX_LZMA_FINISH 3
#define GNOIX_LZMA_OK 0
#define GNOIX_LZMA_STREAM_END 1

// 标准 libbz2 结构体定义
typedef struct {
    char *next_in;
    unsigned int avail_in;
    unsigned int total_in_lo32;
    unsigned int total_in_hi32;

    char *next_out;
    unsigned int avail_out;
    unsigned int total_out_lo32;
    unsigned int total_out_hi32;

    void *state;

    void *(*bzalloc)(void *, int, int);
    void (*bzfree)(void *, void *);
    void *opaque;
} gnoix_bz_stream;

typedef int (*fn_bzDecompressInit)(gnoix_bz_stream *strm, int verbosity, int small);
typedef int (*fn_bzDecompress)(gnoix_bz_stream *strm);
typedef int (*fn_bzDecompressEnd)(gnoix_bz_stream *strm);

#define GNOIX_BZ_OK 0
#define GNOIX_BZ_STREAM_END 4

@implementation GnoixDecompressor

+ (nullable NSData *)decompressData:(NSData *)data error:(NSError * _Nullable * _Nullable)error {
    return [self decompressData:data hintName:nil error:error];
}

+ (nullable NSData *)decompressData:(NSData *)data hintName:(nullable NSString *)hintName error:(NSError * _Nullable * _Nullable)error {
    if (data.length < 2) {
        return data;
    }
    
    NSString *lowerHint = [hintName lowercaseString] ?: @"";
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    
    NSLog(@"[GnoixDecompressor] 收到待解压数据: %lu 字节, 提示名称: '%@'", (unsigned long)data.length, lowerHint);
    
    // 1. 如果提示名称包含 lzma 或 xz，或者数据头符合 XZ (0xFD7zXZ) / LZMA (0x5D...)
    BOOL isXZMagic = (data.length >= 6 &&
                      bytes[0] == 0xFD && bytes[1] == 0x37 && bytes[2] == 0x7A &&
                      bytes[3] == 0x58 && bytes[4] == 0x5A && bytes[5] == 0x00);
    BOOL isLzmaHint = ([lowerHint containsString:@"lzma"] || [lowerHint containsString:@"xz"]);
    BOOL isLzmaMagic = (bytes[0] == 0x5D && data.length >= 13);
    
    if (isXZMagic || isLzmaHint || isLzmaMagic) {
        NSLog(@"[GnoixDecompressor] 🎯 分流至 XZ/LZMA 解压器 (isXZMagic=%d, isLzmaHint=%d, isLzmaMagic=%d)", isXZMagic, isLzmaHint, isLzmaMagic);
        return [self unxz:data error:error];
    }
    
    // 2. Gzip 检测: 0x1F, 0x8B 或名称包含 gz
    if ((bytes[0] == 0x1F && bytes[1] == 0x8B) || [lowerHint containsString:@"gz"]) {
        NSLog(@"[GnoixDecompressor] 🎯 分流至 Gzip 解压器");
        return [self gunzip:data error:error];
    }
    
    // 3. Bzip2 检测: 'B', 'Z' (0x42, 0x5A) 或名称包含 bz2
    if ((bytes[0] == 0x42 && bytes[1] == 0x5A) || [lowerHint containsString:@"bz2"]) {
        NSLog(@"[GnoixDecompressor] 🎯 分流至 Bzip2 解压器");
        return [self unbzip2:data error:error];
    }
    
    // 4. 检查是否本身就是未压缩的原始 Tar 数据流 (Tar 的偏移 257 处通常有 "ustar")
    if (data.length >= 262 && memcmp(bytes + 257, "ustar", 5) == 0) {
        NSLog(@"[GnoixDecompressor] 检测到原始未压缩 Tar 归档头 (ustar)，直接返回");
        return data;
    }
    
    // 5. 兜底探测: 尝试用 lzma_auto_decoder 解压，若失败再原样返回
    NSLog(@"[GnoixDecompressor] 未匹配已知特征，尝试使用 liblzma 智能探测解压...");
    NSError *probeErr = nil;
    NSData *probed = [self unxz:data error:&probeErr];
    if (probed && probed.length > data.length) {
        NSLog(@"[GnoixDecompressor] 🎉 智能探测成功，解压出 %lu 字节", (unsigned long)probed.length);
        return probed;
    }
    
    NSLog(@"[GnoixDecompressor] 最终判定为未压缩原始数据，原样返回 (%lu 字节)", (unsigned long)data.length);
    return data;
}

+ (nullable NSData *)gunzip:(NSData *)data error:(NSError * _Nullable * _Nullable)error {
    if (data.length == 0) return [NSData data];
    
    z_stream strm;
    memset(&strm, 0, sizeof(strm));
    
    int status = inflateInit2(&strm, 16 + MAX_WBITS);
    if (status != Z_OK) {
        if (error) {
            *error = [NSError errorWithDomain:@"GnoixDecompressor" code:status userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"zlib 初始化失败: %d", status]}];
        }
        return nil;
    }
    
    NSMutableData *decompressed = [NSMutableData dataWithCapacity:MAX(data.length * 2, 65536)];
    uint8_t buffer[65536];
    
    strm.next_in = (Bytef *)data.bytes;
    strm.avail_in = (uInt)data.length;
    
    do {
        strm.next_out = buffer;
        strm.avail_out = sizeof(buffer);
        status = inflate(&strm, Z_NO_FLUSH);
        
        if (status == Z_OK || status == Z_STREAM_END) {
            size_t bytesRead = sizeof(buffer) - strm.avail_out;
            if (bytesRead > 0) {
                [decompressed appendBytes:buffer length:bytesRead];
            }
        }
    } while (status == Z_OK);
    
    inflateEnd(&strm);
    
    if (status != Z_STREAM_END) {
        if (error) {
            *error = [NSError errorWithDomain:@"GnoixDecompressor" code:status userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"gzip 解码未完全结束: %d", status]}];
        }
        return nil;
    }
    
    return decompressed;
}

+ (nullable NSData *)unxz:(NSData *)data error:(NSError * _Nullable * _Nullable)error {
    if (data.length == 0) return [NSData data];
    
    void *lzmaLib = dlopen("/usr/lib/liblzma.5.dylib", RTLD_NOW);
    if (!lzmaLib) {
        if (error) {
            *error = [NSError errorWithDomain:@"GnoixDecompressor" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"系统缺少 liblzma.5.dylib 支持"}];
        }
        return nil;
    }
    
    fn_lzma_auto_decoder lzma_auto_decoder = (fn_lzma_auto_decoder)dlsym(lzmaLib, "lzma_auto_decoder");
    fn_lzma_alone_decoder lzma_alone_decoder = (fn_lzma_alone_decoder)dlsym(lzmaLib, "lzma_alone_decoder");
    fn_lzma_code lzma_code = (fn_lzma_code)dlsym(lzmaLib, "lzma_code");
    fn_lzma_end lzma_end = (fn_lzma_end)dlsym(lzmaLib, "lzma_end");
    
    if (!lzma_auto_decoder || !lzma_code || !lzma_end) {
        dlclose(lzmaLib);
        if (error) {
            *error = [NSError errorWithDomain:@"GnoixDecompressor" code:-2 userInfo:@{NSLocalizedDescriptionKey: @"liblzma 动态链接符号缺失"}];
        }
        return nil;
    }
    
    // 方案 A: 优先使用 lzma_auto_decoder (自动支持 XZ 和 LZMA 流)
    NSData *result = [self runLzmaDecodeWithData:data
                                         initBlock:^int(gnoix_lzma_stream *strm) {
        return lzma_auto_decoder(strm, UINT64_MAX, 0);
    }
                                           codeFn:lzma_code
                                            endFn:lzma_end];
    
    if (result && result.length > 0) {
        dlclose(lzmaLib);
        return result;
    }
    
    // 方案 B: 若 auto_decoder 失败且存在 alone_decoder，尝试以传统 LZMA Alone 模式解码 (专用于 data.tar.lzma)
    if (lzma_alone_decoder) {
        NSLog(@"[GnoixDecompressor] 🔄 auto_decoder 未成功，尝试切换至 lzma_alone_decoder 解码 (针对传统 data.tar.lzma)...");
        result = [self runLzmaDecodeWithData:data
                                     initBlock:^int(gnoix_lzma_stream *strm) {
            return lzma_alone_decoder(strm, UINT64_MAX);
        }
                                       codeFn:lzma_code
                                        endFn:lzma_end];
        if (result && result.length > 0) {
            NSLog(@"[GnoixDecompressor] 🎉 lzma_alone_decoder 解压成功: %lu -> %lu 字节", (unsigned long)data.length, (unsigned long)result.length);
            dlclose(lzmaLib);
            return result;
        }
    }
    
    dlclose(lzmaLib);
    if (error) {
        *error = [NSError errorWithDomain:@"GnoixDecompressor" code:-3 userInfo:@{NSLocalizedDescriptionKey: @"XZ/LZMA 数据流解码失败 (数据可能损坏或采用了未兼容的参数)"}];
    }
    return nil;
}

+ (nullable NSData *)runLzmaDecodeWithData:(NSData *)data
                                 initBlock:(int (^)(gnoix_lzma_stream *strm))initBlock
                                    codeFn:(fn_lzma_code)codeFn
                                     endFn:(fn_lzma_end)endFn {
    gnoix_lzma_stream strm;
    memset(&strm, 0, sizeof(strm));
    
    int status = initBlock(&strm);
    if (status != GNOIX_LZMA_OK) {
        NSLog(@"[GnoixDecompressor] lzma 初始化失败: %d", status);
        return nil;
    }
    
    NSMutableData *decompressed = [NSMutableData dataWithCapacity:MAX(data.length * 3, 65536)];
    uint8_t buffer[65536];
    
    strm.next_in = (const uint8_t *)data.bytes;
    strm.avail_in = data.length;
    
    do {
        strm.next_out = buffer;
        strm.avail_out = sizeof(buffer);
        
        status = codeFn(&strm, (strm.avail_in == 0) ? GNOIX_LZMA_FINISH : GNOIX_LZMA_RUN);
        
        if (status == GNOIX_LZMA_OK || status == GNOIX_LZMA_STREAM_END) {
            size_t bytesRead = sizeof(buffer) - strm.avail_out;
            if (bytesRead > 0) {
                [decompressed appendBytes:buffer length:bytesRead];
            }
        }
    } while (status == GNOIX_LZMA_OK);
    
    endFn(&strm);
    
    if (status != GNOIX_LZMA_STREAM_END && decompressed.length == 0) {
        NSLog(@"[GnoixDecompressor] lzma 解码未正常完成: %d", status);
        return nil;
    }
    
    return decompressed;
}

+ (nullable NSData *)unbzip2:(NSData *)data error:(NSError * _Nullable * _Nullable)error {
    if (data.length == 0) return [NSData data];
    
    void *bzLib = dlopen("/usr/lib/libbz2.1.0.dylib", RTLD_NOW);
    if (!bzLib) {
        if (error) {
            *error = [NSError errorWithDomain:@"GnoixDecompressor" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"系统缺少 libbz2.1.0.dylib 支持"}];
        }
        return nil;
    }
    
    fn_bzDecompressInit bzDecompressInit = (fn_bzDecompressInit)dlsym(bzLib, "BZ2_bzDecompressInit");
    fn_bzDecompress bzDecompress = (fn_bzDecompress)dlsym(bzLib, "BZ2_bzDecompress");
    fn_bzDecompressEnd bzDecompressEnd = (fn_bzDecompressEnd)dlsym(bzLib, "BZ2_bzDecompressEnd");
    
    if (!bzDecompressInit || !bzDecompress || !bzDecompressEnd) {
        dlclose(bzLib);
        if (error) {
            *error = [NSError errorWithDomain:@"GnoixDecompressor" code:-2 userInfo:@{NSLocalizedDescriptionKey: @"libbz2 动态链接符号缺失"}];
        }
        return nil;
    }
    
    gnoix_bz_stream strm;
    memset(&strm, 0, sizeof(strm));
    
    int status = bzDecompressInit(&strm, 0, 0);
    if (status != GNOIX_BZ_OK) {
        dlclose(bzLib);
        if (error) {
            *error = [NSError errorWithDomain:@"GnoixDecompressor" code:status userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"bzDecompressInit 初始化失败: %d", status]}];
        }
        return nil;
    }
    
    NSMutableData *decompressed = [NSMutableData dataWithCapacity:MAX(data.length * 2, 65536)];
    char buffer[65536];
    
    strm.next_in = (char *)data.bytes;
    strm.avail_in = (unsigned int)data.length;
    
    do {
        strm.next_out = buffer;
        strm.avail_out = sizeof(buffer);
        
        status = bzDecompress(&strm);
        
        if (status == GNOIX_BZ_OK || status == GNOIX_BZ_STREAM_END) {
            size_t bytesRead = sizeof(buffer) - strm.avail_out;
            if (bytesRead > 0) {
                [decompressed appendBytes:buffer length:bytesRead];
            }
        }
    } while (status == GNOIX_BZ_OK);
    
    bzDecompressEnd(&strm);
    dlclose(bzLib);
    
    if (status != GNOIX_BZ_STREAM_END) {
        if (error) {
            *error = [NSError errorWithDomain:@"GnoixDecompressor" code:status userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"bzip2 数据流解压失败: %d", status]}];
        }
        return nil;
    }
    
    return decompressed;
}

@end
