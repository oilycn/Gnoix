//
//  GnoixDecompressor.h
//  Gnoix
//
//  万能流解压引擎 (支持 Gzip, XZ, LZMA Alone, Bzip2)
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface GnoixDecompressor : NSObject

/// 自动检测并解压数据 (根据条目名 hint 与数据头魔数自动分流 Gzip, XZ, LZMA 或 Bzip2)
+ (nullable NSData *)decompressData:(NSData *)data hintName:(nullable NSString *)hintName error:(NSError * _Nullable * _Nullable)error;

/// 兼容老接口
+ (nullable NSData *)decompressData:(NSData *)data error:(NSError * _Nullable * _Nullable)error;

/// 使用 zlib 解压 Gzip 数据流
+ (nullable NSData *)gunzip:(NSData *)data error:(NSError * _Nullable * _Nullable)error;

/// 使用系统 liblzma 解压 XZ / LZMA / LZMA-Alone 数据流 (支持现代与无根 deb 的 data.tar.xz / data.tar.lzma)
+ (nullable NSData *)unxz:(NSData *)data error:(NSError * _Nullable * _Nullable)error;

/// 使用系统 libbz2 解压 Bzip2 数据流
+ (nullable NSData *)unbzip2:(NSData *)data error:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
