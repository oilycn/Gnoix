//
//  GnoixOpenSSLConnection.h
//  Gnoix
//
//  基于 BSD Socket + OpenSSL.framework 的原生 Lockdown 双向 TLS 流式连接。
//  彻底替代苹果已废弃的 CFStream，杜绝 iOS 16/17 上的 OSStatus -9807 证书链校验拦截。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface GnoixOpenSSLConnection : NSObject

@property (nonatomic, readonly) BOOL isConnected;
@property (nonatomic, readonly) BOOL isTLSActive;

/// 建立到 host:port 的纯 TCP 连接（带连接超时与 SO_NOSIGPIPE 保护）
- (nullable instancetype)initWithHost:(NSString *)host
                                 port:(uint16_t)port
                              timeout:(NSTimeInterval)timeoutSeconds
                                error:(NSError * _Nullable * _Nullable)error;

/// 将当前 TCP 连接升级为双向 TLS（自动识别 PEM 与 DER 格式的 HostCertificate / HostPrivateKey）
- (BOOL)upgradeToTLSWithHostCertificate:(NSData *)hostCertData
                         hostPrivateKey:(NSData *)hostKeyData
                                  error:(NSError * _Nullable * _Nullable)error;

/// 发送完整字节流
- (BOOL)sendData:(NSData *)data error:(NSError * _Nullable * _Nullable)error;

/// 精确读取 exactLength 字节（未读满或断开时返回 nil 并填充 error）
- (nullable NSData *)receiveExactLength:(NSUInteger)length
                                timeout:(NSTimeInterval)timeoutSeconds
                                  error:(NSError * _Nullable * _Nullable)error;

/// 关闭 TLS 与底层 Socket
- (void)close;

@end

NS_ASSUME_NONNULL_END
