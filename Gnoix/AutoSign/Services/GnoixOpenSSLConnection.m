//
//  GnoixOpenSSLConnection.m
//  Gnoix
//
//  严格对齐 libimobiledevice/src/idevice.c 的 OpenSSL Lockdown 双向 TLS 握手规范：
//  - SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, NULL)：不经系统根证书库校验，杜绝 OSStatus -9807
//  - SSL_CTX_set_security_level(ctx, 0) + TLS1_VERSION：完整兼容 iOS 16/17 设备自签证书
//  - 直接从配对文件加载 HostCertificate / HostPrivateKey（PEM & DER 双兼容），零 Keychain 依赖
//

#import "GnoixOpenSSLConnection.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>

static NSError *GnoixMakeOpenSSLError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"GnoixOpenSSLConnection"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"OpenSSL 连接异常"}];
}

static NSString *GnoixLastOpenSSLErrorString(void) {
    unsigned long errCode = ERR_get_error();
    if (errCode == 0) {
        return @"unknown OpenSSL error";
    }
    char buf[256] = {0};
    ERR_error_string_n(errCode, buf, sizeof(buf));
    return [NSString stringWithUTF8String:buf] ?: @"OpenSSL error";
}

static BOOL GnoixDataLooksLikePEM(NSData *data) {
    if (data.length < 16) return NO;
    NSString *prefix = [[NSString alloc] initWithBytes:data.bytes
                                                length:MIN(data.length, (NSUInteger)64)
                                              encoding:NSASCIIStringEncoding];
    return prefix != nil && [prefix containsString:@"-----BEGIN"];
}

@implementation GnoixOpenSSLConnection {
    int _fd;
    SSL_CTX *_ctx;
    SSL *_ssl;
}

- (BOOL)isConnected {
    return _fd >= 0;
}

- (BOOL)isTLSActive {
    return _ssl != NULL;
}

- (nullable instancetype)initWithHost:(NSString *)host
                                 port:(uint16_t)port
                              timeout:(NSTimeInterval)timeoutSeconds
                                error:(NSError * _Nullable * _Nullable)error {
    self = [super init];
    if (!self) return nil;

    _fd = -1;
    _ctx = NULL;
    _ssl = NULL;

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    char portStr[16] = {0};
    snprintf(portStr, sizeof(portStr), "%u", (unsigned int)port);

    struct addrinfo *res = NULL;
    int gai = getaddrinfo(host.UTF8String, portStr, &hints, &res);
    if (gai != 0 || res == NULL) {
        if (error) {
            *error = GnoixMakeOpenSSLError(-1, [NSString stringWithFormat:@"无法解析目标地址 %@:%u (%s)", host, (unsigned)port, gai_strerror(gai)]);
        }
        return nil;
    }

    int sock = -1;
    int lastErrno = 0;
    for (struct addrinfo *p = res; p != NULL; p = p->ai_next) {
        sock = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (sock < 0) {
            lastErrno = errno;
            continue;
        }

        int noSigPipe = 1;
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));

        int flags = fcntl(sock, F_GETFL, 0);
        fcntl(sock, F_SETFL, flags | O_NONBLOCK);

        int rc = connect(sock, p->ai_addr, p->ai_addrlen);
        if (rc < 0 && errno == EINPROGRESS) {
            struct pollfd pfd;
            pfd.fd = sock;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, (int)(MAX(1.0, timeoutSeconds) * 1000.0));
            if (pr > 0 && (pfd.revents & POLLOUT)) {
                int soErr = 0;
                socklen_t soLen = sizeof(soErr);
                if (getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0 && soErr == 0) {
                    rc = 0;
                } else {
                    lastErrno = soErr != 0 ? soErr : ECONNREFUSED;
                }
            } else if (pr == 0) {
                lastErrno = ETIMEDOUT;
            } else {
                lastErrno = errno;
            }
        } else if (rc < 0) {
            lastErrno = errno;
        }

        if (rc == 0) {
            // 恢复阻塞模式并设置合理的收发超时（避免无限挂死）
            fcntl(sock, F_SETFL, flags);
            struct timeval tv;
            tv.tv_sec = 45;
            tv.tv_usec = 0;
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
            setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
            break;
        }

        close(sock);
        sock = -1;
    }

    freeaddrinfo(res);

    if (sock < 0) {
        if (error) {
            *error = GnoixMakeOpenSSLError(lastErrno, [NSString stringWithFormat:@"连接 %@:%u 失败 (%s, errno=%d)", host, (unsigned)port, strerror(lastErrno), lastErrno]);
        }
        return nil;
    }

    _fd = sock;
    return self;
}

- (BOOL)upgradeToTLSWithHostCertificate:(NSData *)hostCertData
                         hostPrivateKey:(NSData *)hostKeyData
                                  error:(NSError * _Nullable * _Nullable)error {
    if (_fd < 0) {
        if (error) *error = GnoixMakeOpenSSLError(-2, @"底层 Socket 未连接");
        return NO;
    }
    if (hostCertData.length == 0 || hostKeyData.length == 0) {
        if (error) *error = GnoixMakeOpenSSLError(-3, @"配对文件缺少 HostCertificate 或 HostPrivateKey");
        return NO;
    }

    ERR_clear_error();

    SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
    if (!ctx) {
        if (error) *error = GnoixMakeOpenSSLError(-4, [NSString stringWithFormat:@"SSL_CTX_new 失败: %@", GnoixLastOpenSSLErrorString()]);
        return NO;
    }

    // 关键兼容设置（对齐 libimobiledevice）：
    // 1. 允许 TLS 1.0 ~ 1.3
    // 2. security_level = 0 兼容 OpenSSL 3.x 下设备自签证书
    // 3. SSL_VERIFY_NONE 跳过系统根证书链检查（杜绝 -9807）
    SSL_CTX_set_min_proto_version(ctx, TLS1_VERSION);
    SSL_CTX_set_security_level(ctx, 0);
    SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, NULL);

    // 解析 HostCertificate (支持 PEM 与 DER)
    X509 *cert = NULL;
    if (GnoixDataLooksLikePEM(hostCertData)) {
        BIO *certBio = BIO_new_mem_buf(hostCertData.bytes, (int)hostCertData.length);
        if (certBio) {
            cert = PEM_read_bio_X509(certBio, NULL, NULL, NULL);
            BIO_free(certBio);
        }
    } else {
        const unsigned char *p = (const unsigned char *)hostCertData.bytes;
        cert = d2i_X509(NULL, &p, (long)hostCertData.length);
    }

    if (!cert) {
        NSString *detail = GnoixLastOpenSSLErrorString();
        SSL_CTX_free(ctx);
        if (error) *error = GnoixMakeOpenSSLError(-5, [NSString stringWithFormat:@"解析 HostCertificate 失败: %@", detail]);
        return NO;
    }

    // 解析 HostPrivateKey (支持 PEM 与 DER)
    EVP_PKEY *pkey = NULL;
    if (GnoixDataLooksLikePEM(hostKeyData)) {
        BIO *keyBio = BIO_new_mem_buf(hostKeyData.bytes, (int)hostKeyData.length);
        if (keyBio) {
            pkey = PEM_read_bio_PrivateKey(keyBio, NULL, NULL, NULL);
            BIO_free(keyBio);
        }
    } else {
        const unsigned char *p = (const unsigned char *)hostKeyData.bytes;
        pkey = d2i_AutoPrivateKey(NULL, &p, (long)hostKeyData.length);
    }

    if (!pkey) {
        NSString *detail = GnoixLastOpenSSLErrorString();
        X509_free(cert);
        SSL_CTX_free(ctx);
        if (error) *error = GnoixMakeOpenSSLError(-6, [NSString stringWithFormat:@"解析 HostPrivateKey 失败: %@", detail]);
        return NO;
    }

    if (SSL_CTX_use_certificate(ctx, cert) != 1) {
        NSString *detail = GnoixLastOpenSSLErrorString();
        EVP_PKEY_free(pkey);
        X509_free(cert);
        SSL_CTX_free(ctx);
        if (error) *error = GnoixMakeOpenSSLError(-7, [NSString stringWithFormat:@"加载 HostCertificate 失败: %@", detail]);
        return NO;
    }

    if (SSL_CTX_use_PrivateKey(ctx, pkey) != 1) {
        NSString *detail = GnoixLastOpenSSLErrorString();
        EVP_PKEY_free(pkey);
        X509_free(cert);
        SSL_CTX_free(ctx);
        if (error) *error = GnoixMakeOpenSSLError(-8, [NSString stringWithFormat:@"加载 HostPrivateKey 失败: %@", detail]);
        return NO;
    }

    EVP_PKEY_free(pkey);
    X509_free(cert);

    SSL *ssl = SSL_new(ctx);
    if (!ssl) {
        NSString *detail = GnoixLastOpenSSLErrorString();
        SSL_CTX_free(ctx);
        if (error) *error = GnoixMakeOpenSSLError(-9, [NSString stringWithFormat:@"SSL_new 失败: %@", detail]);
        return NO;
    }

    SSL_set_fd(ssl, _fd);
    int rc = SSL_connect(ssl);
    if (rc != 1) {
        int sslErr = SSL_get_error(ssl, rc);
        NSString *detail = GnoixLastOpenSSLErrorString();
        SSL_free(ssl);
        SSL_CTX_free(ctx);
        if (error) {
            *error = GnoixMakeOpenSSLError(-10, [NSString stringWithFormat:@"OpenSSL TLS 握手失败 (sslErr=%d, errno=%d): %@", sslErr, errno, detail]);
        }
        return NO;
    }

    _ctx = ctx;
    _ssl = ssl;
    return YES;
}

- (BOOL)sendData:(NSData *)data error:(NSError * _Nullable * _Nullable)error {
    if (_fd < 0) {
        if (error) *error = GnoixMakeOpenSSLError(-11, @"Socket 已关闭");
        return NO;
    }
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger total = data.length;
    NSUInteger sent = 0;

    while (sent < total) {
        NSUInteger remaining = total - sent;
        int chunk = (int)MIN(remaining, (NSUInteger)65536);
        ssize_t n = 0;
        if (_ssl) {
            n = SSL_write(_ssl, bytes + sent, chunk);
            if (n <= 0) {
                int sslErr = SSL_get_error(_ssl, (int)n);
                if (sslErr == SSL_ERROR_WANT_WRITE || sslErr == SSL_ERROR_WANT_READ) {
                    continue;
                }
                if (error) {
                    *error = GnoixMakeOpenSSLError(-12, [NSString stringWithFormat:@"TLS 写入失败 (sslErr=%d, errno=%d): %@", sslErr, errno, GnoixLastOpenSSLErrorString()]);
                }
                return NO;
            }
        } else {
            n = send(_fd, bytes + sent, (size_t)chunk, 0);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) {
                if (error) {
                    *error = GnoixMakeOpenSSLError(errno, [NSString stringWithFormat:@"TCP 写入失败 (%s, errno=%d)", strerror(errno), errno]);
                }
                return NO;
            }
        }
        sent += (NSUInteger)n;
    }

    return YES;
}

- (nullable NSData *)receiveExactLength:(NSUInteger)length
                                timeout:(NSTimeInterval)timeoutSeconds
                                  error:(NSError * _Nullable * _Nullable)error {
    if (_fd < 0) {
        if (error) *error = GnoixMakeOpenSSLError(-13, @"Socket 已关闭");
        return nil;
    }
    if (length == 0) {
        return [NSData data];
    }

    struct timeval tv;
    tv.tv_sec = (time_t)MAX(5.0, timeoutSeconds);
    tv.tv_usec = 0;
    setsockopt(_fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    NSMutableData *buffer = [NSMutableData dataWithLength:length];
    uint8_t *dst = (uint8_t *)buffer.mutableBytes;
    NSUInteger received = 0;

    while (received < length) {
        NSUInteger remaining = length - received;
        int chunk = (int)MIN(remaining, (NSUInteger)65536);
        ssize_t n = 0;
        if (_ssl) {
            n = SSL_read(_ssl, dst + received, chunk);
            if (n <= 0) {
                int sslErr = SSL_get_error(_ssl, (int)n);
                if (sslErr == SSL_ERROR_WANT_READ || sslErr == SSL_ERROR_WANT_WRITE) {
                    continue;
                }
                if (error) {
                    *error = GnoixMakeOpenSSLError(-14, [NSString stringWithFormat:@"TLS 读取失败/连接中断 (已读 %lu/%lu, sslErr=%d, errno=%d): %@",
                                                         (unsigned long)received, (unsigned long)length, sslErr, errno, GnoixLastOpenSSLErrorString()]);
                }
                return nil;
            }
        } else {
            n = recv(_fd, dst + received, (size_t)chunk, 0);
            if (n < 0 && errno == EINTR) continue;
            if (n == 0) {
                if (error) {
                    *error = GnoixMakeOpenSSLError(-15, [NSString stringWithFormat:@"对端已关闭连接 (已读 %lu/%lu)", (unsigned long)received, (unsigned long)length]);
                }
                return nil;
            }
            if (n < 0) {
                if (error) {
                    *error = GnoixMakeOpenSSLError(errno, [NSString stringWithFormat:@"TCP 读取失败 (%s, errno=%d)", strerror(errno), errno]);
                }
                return nil;
            }
        }
        received += (NSUInteger)n;
    }

    return buffer;
}

- (void)close {
    if (_ssl) {
        SSL_shutdown(_ssl);
        SSL_free(_ssl);
        _ssl = NULL;
    }
    if (_ctx) {
        SSL_CTX_free(_ctx);
        _ctx = NULL;
    }
    if (_fd >= 0) {
        close(_fd);
        _fd = -1;
    }
}

- (void)dealloc {
    [self close];
}

@end
