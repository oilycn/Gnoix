#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ZSignBridge : NSObject

/// 使用指定的 P12 和 mobileprovision 描述文件对解压后的 .app 目录执行真正的 Mach-O 代码签名 (默认保持原 App 的 Bundle ID 与所有配置)
+ (BOOL)signAppFolder:(NSString *)appFolderPath
              p12Path:(NSString *)p12Path
             password:(NSString *)password
        provisionPath:(NSString *)provisionPath
                error:(NSError * _Nullable * _Nullable)error;

/// 支持指定特定 bundleId 的重载方法 (若传入 nil 或空字符串，则保持原 App 的 Bundle ID 不变)
+ (BOOL)signAppFolder:(NSString *)appFolderPath
              p12Path:(NSString *)p12Path
             password:(NSString *)password
        provisionPath:(NSString *)provisionPath
             bundleId:(nullable NSString *)bundleId
                error:(NSError * _Nullable * _Nullable)error;

/// LiveContainer 专属 Mach-O 独立切片签名机制 (完全对齐官方 LiveContainer ZSigner 实现)
/// 递归遍历 appFolderPath 内所有 64 位 Mach-O 文件，独立写入切片签名，绝不调用 bundle.SignFolder，绝不生成 CodeResources，以符合 iOS 动态库加载规范
+ (BOOL)signContainerMachOFiles:(NSString *)appFolderPath
                        p12Path:(NSString *)p12Path
                       password:(NSString *)password
                  provisionPath:(NSString *)provisionPath
                       bundleId:(nullable NSString *)bundleId
                          error:(NSError * _Nullable * _Nullable)error;

+ (BOOL)signContainerMachOFiles:(NSString *)appFolderPath
                        p12Data:(nullable NSData *)p12Data
                       password:(nullable NSString *)password
                  provisionPath:(nullable NSString *)provisionPath
                       bundleId:(nullable NSString *)bundleId
                          error:(NSError * _Nullable * _Nullable)error;

/// 严格校验目录内全部非 MH_OBJECT Mach-O 的代码签名结构与内容：
/// 校验 LC_CODE_SIGNATURE / SuperBlob / CodeDirectory 页哈希 / CMS CDHashes2 与所有 CodeDirectory 哈希一一对应，
/// 防止半签名、旧版 ZSign 缺少主 CodeDirectory 哈希项或缓存脏文件被误认为签名成功。
+ (BOOL)verifyContainerMachOFiles:(NSString *)appFolderPath error:(NSError * _Nullable * _Nullable)error;

/// 从 P12 证书的 X.509 Subject OU (Organizational Unit) 提取真实的 Apple Developer Team ID
+ (nullable NSString *)getTeamIdFromP12Data:(NSData *)p12Data password:(nullable NSString *)password;

/// 从 P12 证书直接通过 OpenSSL 提取 X.509 证书的 40 位小写十六进制 SHA1 指纹 (兼容现代 OpenSSL 3 P12 格式)
+ (nullable NSString *)getCertSHA1FromP12Data:(NSData *)p12Data password:(nullable NSString *)password;

/// 使用 OpenSSL 真实验证 P12 数据与密码是否匹配有效 (杜绝 PKCS12_parse:mac verify failure 导致的空私钥签名)
+ (BOOL)verifyP12Data:(NSData *)p12Data password:(nullable NSString *)password;

/// 将任意格式的 P12 (包括现代 OpenSSL 3 AES-256-CBC PBES2 等格式) 自动无损转换为 iOS 系统底层 SecPKCS12Import 兼容的标准 3DES Legacy 格式
+ (nullable NSData *)convertToLegacyP12Data:(NSData *)p12Data password:(nullable NSString *)password error:(NSError * _Nullable * _Nullable)error NS_SWIFT_NAME(convertToLegacyP12Data(_:password:));

/// 使用新密码重新封装 P12 证书数据为 Apple 标准 3DES Legacy 格式 (支持用户自定义导出密码)
+ (nullable NSData *)repackP12Data:(NSData *)p12Data
                       oldPassword:(nullable NSString *)oldPassword
                       newPassword:(nullable NSString *)newPassword
                             error:(NSError * _Nullable * _Nullable)error NS_SWIFT_NAME(repackP12Data(_:oldPassword:newPassword:));

/// 从 PEM 格式的证书、CA 链与私钥直接构建 iOS SecPKCS12Import 100% 兼容的 3DES + SHA1-MAC PKCS#12 数据
+ (nullable NSData *)createLegacyP12FromCertPEM:(NSString *)certPEM
                                          caPEM:(nullable NSString *)caPEM
                                         keyPEM:(NSString *)keyPEM
                                       password:(NSString *)password;

/// 从 DER 格式证书直接解析过期时间 NotAfter (使用 OpenSSL)
+ (nullable NSDate *)getCertExpirationDateFromDERData:(NSData *)derData NS_SWIFT_NAME(getCertExpirationDate(fromDERData:));

/// 从 P12 数据中直接解析主证书的过期时间 NotAfter (使用 OpenSSL)
+ (nullable NSDate *)getCertExpirationDateFromP12Data:(NSData *)p12Data password:(nullable NSString *)password NS_SWIFT_NAME(getCertExpirationDate(fromP12Data:password:));

/// 使用 iOS 原生 Security 评估证书的信任与吊销状态 (调用系统 OCSP/CRL 吊销链)
+ (NSDictionary *)checkCertRevocationWithDERData:(NSData *)derData NS_SWIFT_NAME(checkCertRevocation(withDERData:));

/// 从 Mach-O 二进制的 LC_CODE_SIGNATURE CMS 签名槽中提取实际签名叶证书的 40 位小写十六进制 SHA1 指纹
+ (nullable NSString *)getMachOLeafCertSHA1AtPath:(NSString *)machoPath;

@end

NS_ASSUME_NONNULL_END
