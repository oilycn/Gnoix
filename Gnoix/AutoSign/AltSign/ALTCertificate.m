//
//  ALTCertificate.m
//  AltSign
//
//  Created by Riley Testut on 5/10/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

#import "ALTCertificate.h"
#import <Security/Security.h>
#import <openssl/x509.h>
#import <openssl/pem.h>
#import <openssl/pkcs12.h>
#import <openssl/evp.h>
#import <openssl/provider.h>

@implementation ALTCertificate

- (instancetype)initWithName:(NSString *)name serialNumber:(NSString *)serialNumber data:(nullable NSData *)data
{
    self = [super init];
    if (self)
    {
        _name = [name copy];
        _serialNumber = [serialNumber copy];
        _data = [data copy];
    }
    return self;
}

static NSData *ExtractCertificateData(id obj)
{
    if (obj == nil) return nil;
    
    if ([obj isKindOfClass:[NSData class]])
    {
        NSData *d = (NSData *)obj;
        if (d.length >= 256)
        {
            const uint8_t *bytes = (const uint8_t *)d.bytes;
            // DER 格式以 0x30 开头
            if (bytes[0] == 0x30)
            {
                NSLog(@"[ALTCertificate] ✅ 成功识别 DER 二进制证书数据 (长度: %lu 字节)", (unsigned long)d.length);
                return d;
            }
            // 尝试 Base64 解码
            NSData *decoded = [[NSData alloc] initWithBase64EncodedData:d options:NSDataBase64DecodingIgnoreUnknownCharacters];
            if (decoded != nil && decoded.length >= 256 && ((const uint8_t *)decoded.bytes)[0] == 0x30)
            {
                NSLog(@"[ALTCertificate] ✅ 成功从 Base64 NSData 解码出 DER 证书 (长度: %lu 字节)", (unsigned long)decoded.length);
                return decoded;
            }
            NSString *str = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
            if (str != nil)
            {
                NSString *clean = [str stringByReplacingOccurrencesOfString:@"-----BEGIN CERTIFICATE-----" withString:@""];
                clean = [clean stringByReplacingOccurrencesOfString:@"-----END CERTIFICATE-----" withString:@""];
                clean = [clean stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                NSData *pemDecoded = [[NSData alloc] initWithBase64EncodedString:clean options:NSDataBase64DecodingIgnoreUnknownCharacters];
                if (pemDecoded != nil && pemDecoded.length >= 256 && ((const uint8_t *)pemDecoded.bytes)[0] == 0x30)
                {
                    NSLog(@"[ALTCertificate] ✅ 成功从 PEM 文本解码出 DER 证书 (长度: %lu 字节)", (unsigned long)pemDecoded.length);
                    return pemDecoded;
                }
            }
        }
    }
    else if ([obj isKindOfClass:[NSString class]])
    {
        NSString *str = (NSString *)obj;
        if (str.length >= 300)
        {
            NSString *clean = [str stringByReplacingOccurrencesOfString:@"-----BEGIN CERTIFICATE-----" withString:@""];
            clean = [clean stringByReplacingOccurrencesOfString:@"-----END CERTIFICATE-----" withString:@""];
            clean = [clean stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            NSData *decoded = [[NSData alloc] initWithBase64EncodedString:clean options:NSDataBase64DecodingIgnoreUnknownCharacters];
            if (decoded != nil && decoded.length >= 256 && ((const uint8_t *)decoded.bytes)[0] == 0x30)
            {
                NSLog(@"[ALTCertificate] ✅ 成功从 Base64 字符串解码出 DER 证书 (长度: %lu 字节)", (unsigned long)decoded.length);
                return decoded;
            }
        }
    }
    else if ([obj isKindOfClass:[NSDictionary class]])
    {
        NSDictionary *dict = (NSDictionary *)obj;
        NSArray *preferredKeys = @[@"certContent", @"certificate", @"certificateContent", @"certData", @"encodedCertificate", @"data", @"content"];
        for (NSString *key in preferredKeys)
        {
            if (dict[key] != nil)
            {
                NSData *found = ExtractCertificateData(dict[key]);
                if (found != nil) return found;
            }
        }
        for (id key in dict)
        {
            NSData *found = ExtractCertificateData(dict[key]);
            if (found != nil) return found;
        }
    }
    else if ([obj isKindOfClass:[NSArray class]])
    {
        for (id item in (NSArray *)obj)
        {
            NSData *found = ExtractCertificateData(item);
            if (found != nil) return found;
        }
    }
    
    return nil;
}

- (instancetype)initWithResponseDictionary:(NSDictionary *)responseDictionary
{
    NSString *identifier = responseDictionary[@"certificateId"] ?: responseDictionary[@"id"] ?: responseDictionary[@"certRequestId"] ?: responseDictionary[@"serialNum"] ?: responseDictionary[@"serialNumber"];
    
    NSDictionary *attributesDictionary = responseDictionary[@"attributes"] ?: responseDictionary;
    if (identifier == nil)
    {
        identifier = attributesDictionary[@"certificateId"] ?: attributesDictionary[@"id"] ?: attributesDictionary[@"certRequestId"] ?: attributesDictionary[@"serialNum"] ?: attributesDictionary[@"serialNumber"];
    }
    
    NSData *data = ExtractCertificateData(responseDictionary);
    if (data == nil && attributesDictionary != responseDictionary)
    {
        data = ExtractCertificateData(attributesDictionary);
    }
    
    NSString *machineName = attributesDictionary[@"machineName"] ?: responseDictionary[@"machineName"];
    NSString *machineIdentifier = attributesDictionary[@"machineId"] ?: responseDictionary[@"machineId"];
    NSString *portalSerialNumber = attributesDictionary[@"serialNumber"] ?: attributesDictionary[@"serialNum"] ?: responseDictionary[@"serialNumber"] ?: responseDictionary[@"serialNum"];
    
    if (data != nil && data.length > 0)
    {
        self = [self initWithData:data];
    }
    else
    {
        NSString *name = attributesDictionary[@"name"] ?: responseDictionary[@"name"];
        self = [self initWithName:name serialNumber:portalSerialNumber data:nil];
    }
    
    if (self)
    {
        // Apple 门户返回的 serialNumber 是撤销接口的权威值；存在时覆盖按 DER 解析出的序列号，避免前导零/格式差异导致找不到证书
        if (portalSerialNumber.length > 0)
        {
            _serialNumber = [portalSerialNumber copy];
        }
        _identifier = [identifier copy];
        _machineName = [machineName copy];
        _machineIdentifier = [machineIdentifier copy];
        NSString *explicitStatus = [attributesDictionary[@"status"] isKindOfClass:[NSString class]] ? attributesDictionary[@"status"]
            : ([responseDictionary[@"status"] isKindOfClass:[NSString class]] ? responseDictionary[@"status"] : nil);
        NSString *statusString = [attributesDictionary[@"statusString"] isKindOfClass:[NSString class]] ? attributesDictionary[@"statusString"]
            : ([responseDictionary[@"statusString"] isKindOfClass:[NSString class]] ? responseDictionary[@"statusString"] : nil);
        id statusCodeObj = responseDictionary[@"statusCode"] ?: attributesDictionary[@"statusCode"];
        if (explicitStatus.length > 0)
        {
            _status = [explicitStatus copy];
        }
        else if (statusString.length > 0)
        {
            _status = ([statusString caseInsensitiveCompare:@"Revoked"] == NSOrderedSame) ? @"REVOKED" : @"ACTIVE";
        }
        else if ([statusCodeObj respondsToSelector:@selector(integerValue)] && [statusCodeObj integerValue] == 1)
        {
            _status = @"REVOKED";
        }
        else
        {
            _status = @"ACTIVE";
        }
    }
    
    return self;
}

- (nullable instancetype)initWithData:(NSData *)data
{
    self = [super init];
    if (self)
    {
        _data = [data copy];
        
        SecCertificateRef cert = SecCertificateCreateWithData(kCFAllocatorDefault, (__bridge CFDataRef)data);
        if (cert)
        {
            CFStringRef summary = SecCertificateCopySubjectSummary(cert);
            _name = summary ? (__bridge_transfer NSString *)summary : @"Apple Development Certificate";
            
            CFErrorRef error = NULL;
            CFDataRef serial = SecCertificateCopySerialNumberData(cert, &error);
            if (serial)
            {
                const uint8_t *bytes = CFDataGetBytePtr(serial);
                CFIndex length = CFDataGetLength(serial);
                NSMutableString *hex = [NSMutableString stringWithCapacity:length * 2];
                for (CFIndex i = 0; i < length; i++)
                {
                    [hex appendFormat:@"%02X", bytes[i]];
                }
                _serialNumber = [hex copy];
                CFRelease(serial);
            }
            else
            {
                _serialNumber = [[NSUUID UUID] UUIDString];
            }
            
            CFRelease(cert);
        }
        else
        {
            _name = @"Apple Development Certificate";
            _serialNumber = [[NSUUID UUID] UUIDString];
        }
    }
    return self;
}

- (nullable instancetype)initWithP12Data:(NSData *)p12Data password:(nullable NSString *)password
{
    self = [super init];
    if (self)
    {
        NSDictionary *options = password ? @{(__bridge id)kSecImportExportPassphrase: password} : @{};
        CFArrayRef items = NULL;
        OSStatus status = SecPKCS12Import((__bridge CFDataRef)p12Data, (__bridge CFDictionaryRef)options, &items);
        if (status == errSecSuccess && items && CFArrayGetCount(items) > 0)
        {
            NSDictionary *item = (__bridge id)CFArrayGetValueAtIndex(items, 0);
            SecIdentityRef identity = (__bridge SecIdentityRef)item[(__bridge id)kSecImportItemIdentity];
            SecCertificateRef cert = NULL;
            if (identity && SecIdentityCopyCertificate(identity, &cert) == errSecSuccess)
            {
                CFDataRef certData = SecCertificateCopyData(cert);
                _data = (__bridge_transfer NSData *)certData;
                CFStringRef summary = SecCertificateCopySubjectSummary(cert);
                _name = summary ? (__bridge_transfer NSString *)summary : @"Imported Certificate";
                CFRelease(cert);
            }
            _serialNumber = [[NSUUID UUID] UUIDString];
            CFRelease(items);
        }
        else
        {
            return nil;
        }
    }
    return self;
}

- (nullable NSData *)p12Data
{
    return [self encryptedP12DataWithPassword:@""];
}

- (nullable NSData *)encryptedP12DataWithPassword:(NSString *)password
{
    if (self.data == nil || self.privateKey == nil)
    {
        NSLog(@"[ALTCertificate] ❌ data or privateKey is nil (data: %lu bytes, privKey: %lu bytes)",
              (unsigned long)self.data.length, (unsigned long)self.privateKey.length);
        return nil;
    }
    
    OSSL_PROVIDER_load(NULL, "legacy");
    OSSL_PROVIDER_load(NULL, "default");
    OpenSSL_add_all_algorithms();
    
    // Parse X509 Certificate from DER data (Apple returns DER certificate)
    const unsigned char *certBytes = (const unsigned char *)self.data.bytes;
    X509 *cert = d2i_X509(NULL, &certBytes, (long)self.data.length);
    if (cert == NULL)
    {
        // Try parsing as PEM if DER failed
        BIO *certBio = BIO_new_mem_buf(self.data.bytes, (int)self.data.length);
        cert = PEM_read_bio_X509(certBio, NULL, NULL, NULL);
        BIO_free(certBio);
    }
    if (cert == NULL)
    {
        NSLog(@"[ALTCertificate] ❌ Failed to parse X509 certificate from data (%lu bytes)", (unsigned long)self.data.length);
        return nil;
    }
    
    // Parse Private Key from PEM data
    BIO *keyBio = BIO_new_mem_buf(self.privateKey.bytes, (int)self.privateKey.length);
    EVP_PKEY *pkey = PEM_read_bio_PrivateKey(keyBio, NULL, NULL, NULL);
    BIO_free(keyBio);
    if (pkey == NULL)
    {
        NSLog(@"[ALTCertificate] ❌ Failed to parse PrivateKey from PEM (%lu bytes)", (unsigned long)self.privateKey.length);
        X509_free(cert);
        return nil;
    }
    
    // Create PKCS12
    const char *pass = [password UTF8String] ?: "";
    const char *name = [self.name UTF8String] ?: "Apple Development";
    
    PKCS12 *p12 = PKCS12_create(
        (char *)pass,
        (char *)name,
        pkey,
        cert,
        NULL, // ca certs stack
        0, 0, 0, 0, 0
    );
    
    EVP_PKEY_free(pkey);
    X509_free(cert);
    
    if (p12 == NULL)
    {
        NSLog(@"[ALTCertificate] ❌ PKCS12_create returned NULL");
        return nil;
    }
    
    BIO *p12Bio = BIO_new(BIO_s_mem());
    i2d_PKCS12_bio(p12Bio, p12);
    PKCS12_free(p12);
    
    char *p12Buffer = NULL;
    long p12Len = BIO_get_mem_data(p12Bio, &p12Buffer);
    NSData *p12Data = [NSData dataWithBytes:p12Buffer length:p12Len];
    BIO_free(p12Bio);
    
    NSLog(@"[ALTCertificate] ✅ 成功打包 PKCS#12 (大小: %lu 字节)", (unsigned long)p12Data.length);
    return p12Data;
}

@end
