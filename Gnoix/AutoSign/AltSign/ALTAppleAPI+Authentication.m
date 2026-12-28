//
//  ALTAppleAPI+Authentication.m
//  AltSign
//
//  Created by Riley Testut on 11/16/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//
//  Heavily based on sample code provided by Kabir Oberai (https://github.com/kabiroberai)
//

#import "ALTAppleAPI+Authentication.h"
#import "ALTAppleAPI_Private.h"

#import "ALTModel+Internal.h"

// Core Crypto
#import <corecrypto/ccsrp.h>
#import <corecrypto/ccdrbg.h>
#import <corecrypto/ccsrp_gp.h>
#import <corecrypto/ccdigest.h>
#import <corecrypto/ccsha2.h>
#import <corecrypto/ccpbkdf2.h>
#import <corecrypto/cchmac.h>
#import <corecrypto/ccaes.h>
#import <string.h>
#import <corecrypto/ccpad.h>

static const char ALTHexCharacters[] = "0123456789abcdef";
// GrandSlam 客户端自报标识（init / complete / 2FA / apptokens 共用，避免缺少客户端命名触发 -20970）
static NSString * const kGnoixGSAClientAppName = @"Gnoix";
static NSString * const kGnoixGSAClientBundleID = @"cn.oily.gnoix";

static BOOL ALTIsValidMacSerial(NSString * _Nullable value)
{
    if (value.length == 0 || [value isEqualToString:@"0"]) { return NO; }
    if ([value isEqualToString:@"C02Z1234MD6R"] || [value isEqualToString:@"FVFF70E1Q6LR"]) { return NO; }
    return YES;
}

static NSString *ALTFallbackMacSerialNumber(void)
{
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *saved = [defaults stringForKey:@"custom_mac_serial_no"];
    if (ALTIsValidMacSerial(saved)) {
        return saved;
    }
    static const char kAlphabet[] = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
    char buf[11];
    for (int i = 0; i < 10; i++) {
        buf[i] = kAlphabet[arc4random_uniform(32)];
    }
    buf[10] = '\0';
    NSString *generated = [NSString stringWithUTF8String:buf];
    [defaults setObject:generated forKey:@"custom_mac_serial_no"];
    return generated;
}

static void ALTSetPlatformLocaleHeader(NSMutableDictionary<NSString *, id> *headers, NSString * _Nullable clientDesc, NSString * _Nullable localeIdentifier)
{
    NSString *effectiveLocale = (localeIdentifier.length > 0) ? localeIdentifier : @"en_US";
    BOOL isIOS = (clientDesc.length > 0) && ([clientDesc containsString:@"<iPhone"] || [clientDesc containsString:@"<iPad"] || [clientDesc containsString:@"<iOS;"]);
    if (isIOS) {
        headers[@"X-Apple-I-Locale"] = effectiveLocale;
    } else {
        headers[@"X-Apple-Locale"] = effectiveLocale;
    }
}

static void ALTWipeBuffer(void *buf, size_t len)
{
    if (buf != NULL && len > 0) {
        (void)memset_s(buf, len, 0, len);
    }
}

static void ALTWipeMutableData(NSMutableData *data)
{
    if ([data isKindOfClass:[NSMutableData class]] && data.length > 0) {
        ALTWipeBuffer(data.mutableBytes, data.length);
    }
}

static void ALTClearActive2FAContext(void);

struct ccrng_state *ccDRBGGetRngState(void);

void ALTDigestUpdateString(const struct ccdigest_info *di_info, struct ccdigest_ctx *di_ctx, NSString *string)
{
    ccdigest_update(di_info, di_ctx, string.length, string.UTF8String);
}

void ALTDigestUpdateData(const struct ccdigest_info *di_info, struct ccdigest_ctx *di_ctx, NSData *data)
{
    uint32_t data_len = (uint32_t)data.length; // 4 bytes for length
    ccdigest_update(di_info, di_ctx, sizeof(data_len), &data_len);
    ccdigest_update(di_info, di_ctx, data_len, data.bytes);
}

NSData *ALTPBKDF2SRP(const struct ccdigest_info *di_info, BOOL isS2k, NSString *password, NSData *salt, int iterations)
{
    const struct ccdigest_info *password_di_info = ccsha256_di();
    char *digest_raw = (char *)malloc(password_di_info->output_size);
    const char *passwordUTF8 = password.UTF8String;
    ccdigest(password_di_info, strlen(passwordUTF8), passwordUTF8, digest_raw);

    size_t final_digest_len = password_di_info->output_size * (isS2k ? 1 : 2);
    char *digest = (char *)malloc(final_digest_len);

    if (isS2k)
    {
        memcpy(digest, digest_raw, final_digest_len);
    }
    else
    {
        for (int i = 0; i < password_di_info->output_size; i++)
        {
            char byte = digest_raw[i];
            digest[i * 2 + 0] = ALTHexCharacters[(byte >> 4) & 0x0F];
            digest[i * 2 + 1] = ALTHexCharacters[(byte >> 0) & 0x0F];
        }
    }

    NSMutableData *data = [NSMutableData dataWithLength:di_info->output_size];
    
    int status = ccpbkdf2_hmac(di_info, final_digest_len, digest, salt.length, salt.bytes, iterations, di_info->output_size, data.mutableBytes);
    ALTWipeBuffer(digest_raw, password_di_info->output_size);
    free(digest_raw);
    ALTWipeBuffer(digest, final_digest_len);
    free(digest);
    if (status != 0)
    {
        ALTWipeMutableData(data);
        return nil;
    }
    
    return data;
}

NSData *ALTCreateSessionKey(ccsrp_ctx_t srp_ctx, const char *key_name)
{
    size_t key_len;
    const void *session_key = ccsrp_get_session_key(srp_ctx, &key_len);
    
    const struct ccdigest_info *di_info = ccsha256_di();
    
    size_t hmac_len = di_info->output_size;
    unsigned char *hmac_bytes = (unsigned char *)malloc(hmac_len);
    if (!hmac_bytes) return nil;
    cchmac(di_info, key_len, session_key, strlen(key_name), key_name, hmac_bytes);
    
    NSMutableData *sessionKey = [NSMutableData dataWithBytes:hmac_bytes length:hmac_len];
    ALTWipeBuffer(hmac_bytes, hmac_len);
    free(hmac_bytes);
    return sessionKey;
}

NSData *ALTDecryptDataCBC(ccsrp_ctx_t srp_ctx, NSData *spd)
{
    NSData *extraDataKey = ALTCreateSessionKey(srp_ctx, "extra data key:");
    NSData *extraDataIV = ALTCreateSessionKey(srp_ctx, "extra data iv:");

    NSMutableData *decryptedData = [NSMutableData dataWithLength:spd.length];

    const struct ccmode_cbc *decrypt_mode = ccaes_cbc_decrypt_mode();
    
    cccbc_iv *iv = (cccbc_iv *)malloc(decrypt_mode->block_size);
    if (!iv) {
        if ([extraDataKey isKindOfClass:[NSMutableData class]]) ALTWipeMutableData((NSMutableData *)extraDataKey);
        if ([extraDataIV isKindOfClass:[NSMutableData class]]) ALTWipeMutableData((NSMutableData *)extraDataIV);
        return nil;
    }
    if (extraDataIV.bytes)
    {
        memcpy(iv, extraDataIV.bytes, decrypt_mode->block_size);
    }
    else
    {
        bzero(iv, decrypt_mode->block_size);
    }

    cccbc_ctx *ctx_buf = (cccbc_ctx *)malloc(decrypt_mode->size);
    if (!ctx_buf) {
        ALTWipeBuffer(iv, decrypt_mode->block_size);
        free(iv);
        if ([extraDataKey isKindOfClass:[NSMutableData class]]) ALTWipeMutableData((NSMutableData *)extraDataKey);
        if ([extraDataIV isKindOfClass:[NSMutableData class]]) ALTWipeMutableData((NSMutableData *)extraDataIV);
        return nil;
    }
    decrypt_mode->init(decrypt_mode, ctx_buf, extraDataKey.length, extraDataKey.bytes);

    size_t length = ccpad_pkcs7_decrypt(decrypt_mode, ctx_buf, iv, spd.length, spd.bytes, decryptedData.mutableBytes);
    ALTWipeBuffer(iv, decrypt_mode->block_size);
    free(iv);
    ALTWipeBuffer(ctx_buf, decrypt_mode->size);
    free(ctx_buf);
    if ([extraDataKey isKindOfClass:[NSMutableData class]]) ALTWipeMutableData((NSMutableData *)extraDataKey);
    if ([extraDataIV isKindOfClass:[NSMutableData class]]) ALTWipeMutableData((NSMutableData *)extraDataIV);
    if (length > spd.length)
    {
        ALTWipeMutableData(decryptedData);
        return nil;
    }

    return decryptedData;
}

NSData *ALTDecryptDataGCM(NSData *sk, NSData *encryptedData)
{
    const struct ccmode_gcm *decrypt_mode = ccaes_gcm_decrypt_mode();
    
    if (encryptedData.length < 35)
    {
        NSLog(@"ERROR: Encrypted token too short.");
        return nil;
    }
    
    if (cc_cmp_safe(3, encryptedData.bytes, "XYZ"))
    {
        NSLog(@"ERROR: Encrypted token wrong version!");
        return nil;
    }
    
    ccgcm_ctx *gcm_ctx = (ccgcm_ctx *)malloc(decrypt_mode->size);
    if (!gcm_ctx) return nil;
    decrypt_mode->init(decrypt_mode, gcm_ctx, sk.length, sk.bytes);
    
    decrypt_mode->set_iv(gcm_ctx, 16, encryptedData.bytes + 3);
    decrypt_mode->gmac(gcm_ctx, 3, encryptedData.bytes);

    size_t decrypted_len = encryptedData.length - 35;
    NSMutableData *decryptedData = [NSMutableData dataWithLength:decrypted_len];
    
    decrypt_mode->gcm(gcm_ctx, decrypted_len, encryptedData.bytes + 16 + 3, decryptedData.mutableBytes);

    char tag[16];
    decrypt_mode->finalize(gcm_ctx, 16, tag);
    
    ALTWipeBuffer(gcm_ctx, decrypt_mode->size);
    free(gcm_ctx);
    
    int tagMismatch = cc_cmp_safe(16, encryptedData.bytes + decrypted_len + 19, tag);
    ALTWipeBuffer(tag, sizeof(tag));
    if (tagMismatch)
    {
        NSLog(@"Invalid tag version");
        ALTWipeMutableData(decryptedData);
        return nil;
    }

    return decryptedData;
}

NSData *ALTCreateAppTokensChecksum(NSData *sk, NSString *adsid, NSArray<NSString *> *apps)
{
    const struct ccdigest_info *di_info = ccsha256_di();
    size_t hmac_size = cchmac_di_size(di_info);
    struct cchmac_ctx *hmac_ctx = (struct cchmac_ctx *)malloc(hmac_size);
    if (!hmac_ctx) return nil;
    cchmac_init(di_info, hmac_ctx, sk.length, sk.bytes);

    const char *key = "apptokens";
    cchmac_update(di_info, hmac_ctx, strlen(key), key);

    const char *adsidUTF8 = adsid.UTF8String;
    cchmac_update(di_info, hmac_ctx, strlen(adsidUTF8), adsidUTF8);

    for (NSString *app in apps)
    {
        cchmac_update(di_info, hmac_ctx, app.length, app.UTF8String);
    }
    
    NSMutableData *checksum = [NSMutableData dataWithLength:di_info->output_size];
    cchmac_final(di_info, hmac_ctx, checksum.mutableBytes);
    ALTWipeBuffer(hmac_ctx, hmac_size);
    free(hmac_ctx);

    return checksum;
}

static NSString * const kNativeMacClientInfo = @"<Mac15,7> <Mac OS X;15.3.1;24D70> <com.apple.AuthKit/1 (com.apple.akd/1.0)>";
static NSString * const kNativeUserAgent = @"AuthKit/1 (Macintosh; Mac OS X 15.3.1) (com.apple.dt.Xcode/16.2)";

@implementation ALTAppleAPI (Authentication)

- (void)authenticateWithAppleID:(NSString *)appleID
                       password:(NSString *)password
                   anisetteData:(ALTAnisetteData *)anisetteData
            verificationHandler:(void (^)(void (^ _Nonnull)(NSString * _Nullable)))verificationHandler
              completionHandler:(void (^)(ALTAccount * _Nullable, ALTAppleAPISession * _Nullable, NSError * _Nullable))completionHandler
{
    NSString *clientDesc = self.customClientInfo.length > 0 ? self.customClientInfo : (anisetteData.deviceDescription ?: kNativeMacClientInfo);
    if ([clientDesc containsString:@"<macOS;"]) {
        clientDesc = [clientDesc stringByReplacingOccurrencesOfString:@"<macOS;" withString:@"<Mac OS X;"];
    }
    if ([clientDesc containsString:@"27.0;26A5378j"]) {
        clientDesc = [clientDesc stringByReplacingOccurrencesOfString:@"27.0;26A5378j" withString:@"15.3.1;24D70"];
    }
    // 兜底升级远程 Anisette V3 默认返回的 10.12.6（低于 10.13 会触发 -23782）
    if ([clientDesc containsString:@"<Mac OS X;10.12"] || [clientDesc containsString:@"<Mac OS X;10.11"] || [clientDesc containsString:@"<Mac OS X;10.10"]) {
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"<Mac OS X;10\\.([0-9]|1[0-2])(\\.[0-9]+)?;[^<>]+>" options:0 error:nil];
        if (re) {
            clientDesc = [re stringByReplacingMatchesInString:clientDesc options:0 range:NSMakeRange(0, clientDesc.length) withTemplate:@"<Mac OS X;15.3.1;24D70>"];
        }
    }
    
    NSString *deviceSerial = (anisetteData.deviceSerialNumber.length > 0) ? anisetteData.deviceSerialNumber : @"0";
    if (!ALTIsValidMacSerial(deviceSerial) && [clientDesc containsString:@"Mac"]) {
        deviceSerial = ALTFallbackMacSerialNumber();
    }
    
    NSString *clientTime = [self.dateFormatter stringFromDate:[NSDate date]];
    NSInteger routingInfo = (anisetteData.routingInfo != 0) ? anisetteData.routingInfo : 17106176;
    
    NSMutableDictionary *clientDictionary = [@{
        @"bootstrap": @YES,
        @"capp": kGnoixGSAClientAppName,
        @"cbid": kGnoixGSAClientBundleID,
        @"icscrec": @YES,
        @"loc": @"en_US",
        @"pbe": @NO,
        @"prkgen": @YES,
        @"svct": @"iCloud",
        @"X-Apple-I-MD": (anisetteData.oneTimePassword ?: @""),
        @"X-Apple-I-MD-M": (anisetteData.machineID ?: @""),
        @"X-Apple-I-MD-LU": (anisetteData.localUserID ?: @""),
        @"X-Apple-I-MD-RINFO": @(routingInfo),
        @"X-Mme-Device-Id": (anisetteData.deviceUniqueIdentifier ?: @""),
        @"X-Apple-I-SRL-NO": (deviceSerial ?: @"0"),
        @"X-MMe-Client-Info": clientDesc,
        @"X-Apple-I-Client-Time": clientTime,
        @"X-Apple-I-TimeZone": (anisetteData.timeZone.abbreviation ?: @"CST")
    } mutableCopy];
    ALTSetPlatformLocaleHeader(clientDictionary, clientDesc, anisetteData.locale.localeIdentifier);
    
    /* Begin CoreCrypto Logic */
    ccsrp_const_gp_t gp = ccsrp_gp_rfc5054_2048();
    
    const struct ccdigest_info *di_info = ccsha256_di();
    size_t di_size = ccdigest_di_size(di_info);
    struct ccdigest_ctx *di_ctx = (struct ccdigest_ctx *)malloc(di_size);
    ccdigest_init(di_info, di_ctx);
    
    const struct ccdigest_info *srp_di = ccsha256_di();
    size_t srp_size = ccsrp_sizeof_srp(di_info, gp);
    struct ccsrp_ctx *srp_ctx = (struct ccsrp_ctx *)malloc(srp_size);
    ccsrp_ctx_init(srp_ctx, srp_di, gp);
    ccsrp_client_set_noUsernameInX(srp_ctx, true);
    SRP_RNG(srp_ctx) = ccrng(NULL);
    
    __block BOOL cryptoCleaned = NO;
    void (^cleanupCrypto)(void) = ^{
        if (cryptoCleaned) return;
        cryptoCleaned = YES;
        ALTWipeBuffer(di_ctx, di_size);
        free(di_ctx);
        ALTWipeBuffer(srp_ctx, srp_size);
        free(srp_ctx);
    };
    
    NSArray<NSString *> *ps = @[@"s2k", @"s2k_fo"];
    ALTDigestUpdateString(di_info, di_ctx, ps[0]);
    ALTDigestUpdateString(di_info, di_ctx, @",");
    ALTDigestUpdateString(di_info, di_ctx, ps[1]);
    
    size_t A_size = ccsrp_exchange_size(srp_ctx);
    char *A_bytes = (char *)malloc(A_size);
    ccsrp_client_start_authentication(srp_ctx, ccDRBGGetRngState(), A_bytes);
    
    NSData *A_data = [NSData dataWithBytes:A_bytes length:A_size];
    ALTWipeBuffer(A_bytes, A_size);
    free(A_bytes);
    
    ALTDigestUpdateString(di_info, di_ctx, @"|");
    
    NSDictionary *parameters = @{
        @"A2k": A_data,
        @"ps": ps,
        @"cpd": clientDictionary,
        @"u": appleID,
        @"o": @"init"
    };
    
    // 1st Request
    [self sendAuthenticationRequestWithParameters:parameters anisetteData:anisetteData completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil)
        {
            cleanupCrypto();
            completionHandler(nil, nil, requestError);
            return;
        }
        
        size_t M_size = ccsrp_get_session_key_length(srp_ctx);
        NSMutableData *M_data = [NSMutableData dataWithLength:M_size];
        
        NSString *sp = responseDictionary[@"sp"];
        BOOL isS2K = [sp isEqualToString:@"s2k"];
        
        ALTDigestUpdateString(di_info, di_ctx, @"|");
        
        if (sp)
        {
            ALTDigestUpdateString(di_info, di_ctx, sp);
        }

        NSString *c = responseDictionary[@"c"];
        NSData *salt = responseDictionary[@"s"];
        NSNumber *iterations = responseDictionary[@"i"];
        NSData *B_data = responseDictionary[@"B"];
        
        if (c == nil || salt == nil || iterations == nil || B_data == nil)
        {
            cleanupCrypto();
            completionHandler(nil, nil, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil]);
            return;
        }
        
        NSData *passwordKey = ALTPBKDF2SRP(di_info, isS2K, password, salt, [iterations intValue]);
        if (passwordKey == nil)
        {
            cleanupCrypto();
            completionHandler(nil, nil, [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorAuthenticationHandshakeFailed userInfo:nil]);
            return;
        }
        
        int result = ccsrp_client_process_challenge(srp_ctx, appleID.UTF8String, passwordKey.length, passwordKey.bytes,
                                                    salt.length, salt.bytes, B_data.bytes, M_data.mutableBytes);
        if ([passwordKey isKindOfClass:[NSMutableData class]])
        {
            ALTWipeMutableData((NSMutableData *)passwordKey);
        }
        if (result != 0)
        {
            ALTWipeMutableData(M_data);
            cleanupCrypto();
            completionHandler(nil, nil, [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorAuthenticationHandshakeFailed userInfo:nil]);
            return;
        }
        
        NSDictionary *parameters = @{
            @"c": c,
            @"M1": M_data,
            @"cpd": clientDictionary,
            @"u": appleID,
            @"o": @"complete"
        };
        
        // 2nd Request
        [self sendAuthenticationRequestWithParameters:parameters anisetteData:anisetteData completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
            ALTWipeMutableData(M_data);
            if (responseDictionary == nil)
            {
                cleanupCrypto();
                completionHandler(nil, nil, requestError);
                return;
            }
            
            NSData *M2_data = responseDictionary[@"M2"];
            if (M2_data == nil)
            {
                NSLog(@"ERROR: M2 data not found!");
                cleanupCrypto();
                completionHandler(nil, nil,  [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil]);
                return;
            }
            
            if (!ccsrp_client_verify_session(srp_ctx, M2_data.bytes))
            {
                NSLog(@"ERROR: Failed to verify session.");
                cleanupCrypto();
                completionHandler(nil, nil, [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorAuthenticationHandshakeFailed userInfo:nil]);
                return;
            }

            ALTDigestUpdateString(di_info, di_ctx, @"|");
            
            NSData *spd = responseDictionary[@"spd"];
            if (spd)
            {
                ALTDigestUpdateData(di_info, di_ctx, spd);
            }
            
            ALTDigestUpdateString(di_info, di_ctx, @"|");
            
            NSData *sc = responseDictionary[@"sc"];
            if (sc)
            {
                ALTDigestUpdateData(di_info, di_ctx, sc);
            }
            
            ALTDigestUpdateString(di_info, di_ctx, @"|");
            
            NSData *np = responseDictionary[@"np"];
            if (np == nil)
            {
                NSLog(@"ERROR: Missing np dictionary.");
                cleanupCrypto();
                completionHandler(nil, nil, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil]);
                return;
            }
            
            size_t digest_len = di_info->output_size;
            if (np.length != digest_len)
            {
                NSLog(@"ERROR: Neg proto hash is too short.");
                cleanupCrypto();
                completionHandler(nil, nil, [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorAuthenticationHandshakeFailed userInfo:nil]);
                return;
            }
            
            unsigned char *digest = (unsigned char *)malloc(digest_len);
            di_info->final(di_info, di_ctx, digest);

            NSData *hmacKey = ALTCreateSessionKey(srp_ctx, "HMAC key:");
            unsigned char *hmac_out = (unsigned char *)malloc(digest_len);
            cchmac(di_info, hmacKey.length, hmacKey.bytes, digest_len, digest, hmac_out);
            if ([hmacKey isKindOfClass:[NSMutableData class]])
            {
                ALTWipeMutableData((NSMutableData *)hmacKey);
            }
            int npMismatch = cc_cmp_safe(digest_len, hmac_out, np.bytes);
            ALTWipeBuffer(digest, digest_len);
            free(digest);
            ALTWipeBuffer(hmac_out, digest_len);
            free(hmac_out);
            
            if (npMismatch)
            {
                NSLog(@"ERROR: Invalid neg prot hmac.");
                cleanupCrypto();
                completionHandler(nil, nil, [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorAuthenticationHandshakeFailed userInfo:nil]);
                return;
            }
            
            NSData *decryptedData = ALTDecryptDataCBC(srp_ctx, spd);
            cleanupCrypto();
            if (decryptedData == nil)
            {
                NSLog(@"ERROR: Could not decrypt login response.");
                completionHandler(nil, nil, [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorAuthenticationHandshakeFailed userInfo:nil]);
                return;
            }
            
            NSError *parseError = nil;
            NSDictionary *decryptedDictionary = [NSPropertyListSerialization propertyListWithData:decryptedData options:0 format:nil error:&parseError];
            if ([decryptedData isKindOfClass:[NSMutableData class]])
            {
                ALTWipeMutableData((NSMutableData *)decryptedData);
            }
            if (decryptedDictionary == nil)
            {
                NSLog(@"ERROR: Could not parse decrypted login response plist!");
                
                completionHandler(nil, nil, parseError);
                return;
            }
                        
            NSString *adsid = decryptedDictionary[@"adsid"];
            NSString *idmsToken = decryptedDictionary[@"GsIdmsToken"];
            
            if (adsid == nil || idmsToken == nil)
            {
                NSLog(@"ERROR: adsid and/or idmsToken is nil. adsid: %@. idmsToken: %@", adsid ? @"<present>" : @"nil", idmsToken ? @"<present>" : @"nil");
                
                completionHandler(nil, nil, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil]);
                return;
            }
            
            NSDictionary *statusDictionary = responseDictionary[@"Status"];
            
            NSString *authType = statusDictionary[@"au"];
            NSInteger hscCode = [statusDictionary[@"hsc"] integerValue];
            if ([authType isEqualToString:@"trustedDeviceSecondaryAuth"] || [authType containsString:@"SecondaryAuth"] || statusDictionary[@"trustedDevices"] != nil || hscCode == 409)
            {
                // Handle Two-Factor
                
                // 自 2026-10 起，苹果在密码握手成功后经常「自行」把验证码推送到受信任设备，
                // 此时响应为 hsc=409 且 au 为空（不再返回 trustedDeviceSecondaryAuth）。
                // 这种情况下若再请求一次 /auth/verify/trusteddevice，会把刚推下来的验证码作废：
                // 用户会看到第二条验证码弹窗（甚至一条都收不到）。必须据此跳过重复推送。
                BOOL isCodeAlreadySent = (authType.length == 0) && (hscCode == 409);
                NSLog(@"[AltSign 2FA] 检测到双重认证挑战: au=%@, hsc=%ld, 苹果是否已自动下发验证码=%@",
                      authType ?: @"(空)", (long)hscCode, isCodeAlreadySent ? @"是" : @"否");
                
                if (verificationHandler != nil)
                {
                    [self requestTwoFactorCodeForDSID:adsid
                                            idmsToken:idmsToken
                                         anisetteData:anisetteData
                                    isCodeAlreadySent:isCodeAlreadySent
                                 verificationHandler:verificationHandler
                                   completionHandler:^(BOOL success, NSError *error) {
                        if (success)
                        {
                            NSLog(@"[AltSign 2FA] ✅ 验证码校验成功！正在刷新 Anisette 指纹后重新握手以换取 Xcode 开发者凭据...");
                            // 🌟 二次握手必须继续传递 verificationHandler：
                            //    苹果可能在新会话里再次要求验证码（自动重推），传 nil 会直接抛 RequiresTwoFactor，
                            //    App 端提示“已发送新验证码”却既无弹窗也无法再提交 —— 这就是之前修重复弹窗时引入的回归。
                            // 🌟 同时必须换一份全新的 Anisette 指纹：苹果会拒绝已经用过的一次性口令 (OTP)，
                            //    复用旧指纹会让二次握手反复被判为 2FA，从而陷入“验证码永远输不完”的循环。
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                                [self refreshAnisetteDataIfNeeded:anisetteData completionHandler:^(ALTAnisetteData * _Nonnull refreshedData) {
                                    [self authenticateWithAppleID:appleID password:password anisetteData:refreshedData verificationHandler:verificationHandler completionHandler:completionHandler];
                                }];
                            });
                        }
                        else
                        {
                            completionHandler(nil, nil, error);
                        }
                    }];
                }
                else
                {
                    completionHandler(nil, nil, [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorRequiresTwoFactorAuthentication userInfo:nil]);
                }
            }
            else
            {
                ALTClearActive2FAContext();
                // Fetch Auth Token
                
                NSData *sk = decryptedDictionary[@"sk"];
                NSData *c = decryptedDictionary[@"c"];
                
                if (sk == nil || c == nil)
                {
                    NSLog(@"ERROR: No ak and/or c data.");
                    
                    completionHandler(nil, nil, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil]);
                    return;
                }
                
                NSArray *apps = @[@"com.apple.gs.xcode.auth"];
                NSData *checksum = ALTCreateAppTokensChecksum(sk, adsid, apps);
                
                NSDictionary *parameters = @{
                    @"u": adsid,
                    @"app": apps,
                    @"c": c,
                    @"t": idmsToken,
                    @"checksum": checksum,
                    @"cpd": clientDictionary,
                    @"o": @"apptokens"
                };
                
                [self fetchAuthTokenWithParameters:parameters sk:sk anisetteData:anisetteData completionHandler:^(NSString *authToken, NSError *error) {
                    if (authToken == nil)
                    {
                        completionHandler(nil, nil, error);
                        return;
                    }
                    
                    ALTAppleAPISession *session = [[ALTAppleAPISession alloc] initWithDSID:adsid authToken:authToken anisetteData:anisetteData];
                    session.idmsToken = idmsToken;
                    session.sessionKey = sk;
                    session.identityCookie = c;
                    [self fetchAccountForSession:session completionHandler:^(ALTAccount *account, NSError *error) {
                        if (account == nil)
                        {
                            completionHandler(nil, nil, error);
                        }
                        else
                        {
                            completionHandler(account, session, nil);
                        }
                    }];
                }];
            }
        }];
    }];
}

- (void)refreshAuthTokenWithDSID:(NSString *)adsid
                       idmsToken:(NSString *)idmsToken
                      sessionKey:(NSData *)sessionKey
                  identityCookie:(NSData *)identityCookie
                    anisetteData:(ALTAnisetteData *)anisetteData
               completionHandler:(void (^)(NSString * _Nullable authToken, NSError * _Nullable error))completionHandler
{
    if (adsid.length == 0 || idmsToken.length == 0 || sessionKey.length == 0 || identityCookie.length == 0) {
        NSError *err = [NSError errorWithDomain:ALTAppleAPIErrorDomain
                                           code:ALTAppleAPIErrorUnknown
                                       userInfo:@{NSLocalizedDescriptionKey: @"缺少长效会话票据 (idmsToken/sk/c)，无法静默刷新 App Token"}];
        completionHandler(nil, err);
        return;
    }

    NSString *clientDesc = (self.customClientInfo.length > 0) ? self.customClientInfo : (anisetteData.deviceDescription ?: @"");
    NSString *deviceSerial = anisetteData.deviceSerialNumber;
    if (deviceSerial.length == 0) { deviceSerial = @"0"; }
    NSString *clientTime = [self.dateFormatter stringFromDate:[NSDate date]];
    NSInteger routingInfo = (anisetteData.routingInfo != 0) ? anisetteData.routingInfo : 17106176;

    NSMutableDictionary *clientDictionary = [@{
        @"bootstrap": @YES,
        @"capp": kGnoixGSAClientAppName,
        @"cbid": kGnoixGSAClientBundleID,
        @"icscrec": @YES,
        @"loc": @"en_US",
        @"pbe": @NO,
        @"prkgen": @YES,
        @"svct": @"iCloud",
        @"X-Apple-I-MD": (anisetteData.oneTimePassword ?: @""),
        @"X-Apple-I-MD-M": (anisetteData.machineID ?: @""),
        @"X-Apple-I-MD-LU": (anisetteData.localUserID ?: @""),
        @"X-Apple-I-MD-RINFO": @(routingInfo),
        @"X-Mme-Device-Id": (anisetteData.deviceUniqueIdentifier ?: @""),
        @"X-Apple-I-SRL-NO": (deviceSerial ?: @"0"),
        @"X-MMe-Client-Info": clientDesc,
        @"X-Apple-I-Client-Time": clientTime,
        @"X-Apple-I-TimeZone": (anisetteData.timeZone.abbreviation ?: @"CST")
    } mutableCopy];
    ALTSetPlatformLocaleHeader(clientDictionary, clientDesc, anisetteData.locale.localeIdentifier);

    NSArray *apps = @[@"com.apple.gs.xcode.auth"];
    NSData *checksum = ALTCreateAppTokensChecksum(sessionKey, adsid, apps);
    NSDictionary *parameters = @{
        @"u": adsid,
        @"app": apps,
        @"c": identityCookie,
        @"t": idmsToken,
        @"checksum": checksum,
        @"cpd": clientDictionary,
        @"o": @"apptokens"
    };

    [self fetchAuthTokenWithParameters:parameters sk:sessionKey anisetteData:anisetteData completionHandler:completionHandler];
}

- (void)fetchAuthTokenWithParameters:(NSDictionary *)parameters sk:(NSData *)sk anisetteData:(ALTAnisetteData *)anisetteData completionHandler:(void (^)(NSString *authToken, NSError *error))completionHandler
{
    [self sendAuthenticationRequestWithParameters:parameters anisetteData:anisetteData completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil)
        {
            completionHandler(nil, requestError);
            return;
        }
        
        NSData *encryptedToken = responseDictionary[@"et"];
        NSData *decryptedToken = ALTDecryptDataGCM(sk, encryptedToken);
        
        if (decryptedToken == nil)
        {
            NSLog(@"ERROR: Failed to decrypt apptoken.");
            
            completionHandler(nil, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil]);
            return;
        }
        
        NSError *parseError = nil;
        NSDictionary *decryptedTokenDictionary = [NSPropertyListSerialization propertyListWithData:decryptedToken options:0 format:nil error:&parseError];
        if (decryptedTokenDictionary == nil)
        {
            NSLog(@"ERROR: Could not parse decrypted apptoken plist.");
            
            completionHandler(nil, parseError);
            return;
        }
                
        NSString *app = [parameters[@"app"] firstObject];
        
        NSDictionary *tokenDictionary = decryptedTokenDictionary[@"t"][app];
        NSString *token = tokenDictionary[@"token"];
        NSNumber *expirationDataMS = tokenDictionary[@"expiry"];
        
        if (token == nil)
        {
            completionHandler(nil, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil]);
            return;
        }
        
        NSDate *expirationDate = [NSDate dateWithTimeIntervalSince1970:(double)expirationDataMS.integerValue / 1000];
        NSLog(@"Got token for %@!\nExpires: %@\nValue: %@\n", app, expirationDate, token);
        
        completionHandler(token, nil);
    }];
}

/// 二次握手 / 验证码校验前刷新 Anisette 指纹。
/// 苹果会拒绝已被使用过的一次性口令 (OTP)：从发起挑战、等待用户输入到重新握手，
/// 若始终复用同一份旧指纹，苹果会把后续请求继续判为 2FA 挑战，形成“验证码输不完”的死循环。
- (void)refreshAnisetteDataIfNeeded:(ALTAnisetteData *)anisetteData
                  completionHandler:(void (^)(ALTAnisetteData * _Nonnull))completionHandler
{
    if (self.anisetteDataAsyncProvider == nil)
    {
        completionHandler(anisetteData);
        return;
    }
    
    __block BOOL finished = NO;
    self.anisetteDataAsyncProvider(^(ALTAnisetteData * _Nullable refreshedData) {
        if (finished) { return; }
        finished = YES;
        if (refreshedData == nil) {
            NSLog(@"[AltSign 2FA] ⚠️ 刷新 Anisette 指纹失败，回退使用当前指纹继续");
        }
        completionHandler(refreshedData ?: anisetteData);
    });
}

/// 构建 2FA 推送 / 验证码校验共用的请求头（含身份令牌与 Anisette 指纹）
- (NSMutableDictionary<NSString *, NSString *> *)twoFactorHeadersForDSID:(NSString *)dsid
                                                              idmsToken:(NSString *)idmsToken
                                                           anisetteData:(ALTAnisetteData *)anisetteData
{
    NSString *identityToken = [NSString stringWithFormat:@"%@:%@", dsid, idmsToken];
    NSData *identityTokenData = [identityToken dataUsingEncoding:NSUTF8StringEncoding];
    NSString *encodedIdentityToken = [identityTokenData base64EncodedStringWithOptions:0];
    
    NSString *desc = self.customClientInfo.length > 0 ? self.customClientInfo : (anisetteData.deviceDescription ?: kNativeMacClientInfo);
    if ([desc containsString:@"<macOS;"]) {
        desc = [desc stringByReplacingOccurrencesOfString:@"<macOS;" withString:@"<Mac OS X;"];
    }
    if ([desc containsString:@"27.0;26A5378j"]) {
        desc = [desc stringByReplacingOccurrencesOfString:@"27.0;26A5378j" withString:@"15.3.1;24D70"];
    }
    NSString *ua = self.customUserAgent.length > 0 ? self.customUserAgent : kNativeUserAgent;
    
    NSString *serial = (anisetteData.deviceSerialNumber.length > 0) ? anisetteData.deviceSerialNumber : @"0";
    if (!ALTIsValidMacSerial(serial) && [desc containsString:@"Mac"]) {
        serial = ALTFallbackMacSerialNumber();
    }
    
    NSInteger routingInfo = (anisetteData.routingInfo != 0) ? anisetteData.routingInfo : 17106176;
    
    NSMutableDictionary<NSString *, NSString *> *headers = [@{
        @"Content-Type": @"text/x-xml-plist",
        @"User-Agent": ua,
        @"Accept": @"text/x-xml-plist",
        @"X-Xcode-Version": @"27.0 (27A5218g)",
        @"Connection": @"close",
        @"Accept-Language": @"en-us",
        @"X-Apple-App-Info": @"com.apple.gs.xcode.auth",
        @"X-Apple-Client-App-Name": kGnoixGSAClientAppName,
        @"X-Apple-I-Client-Bundle-Id": kGnoixGSAClientBundleID,
        @"X-Apple-Identity-Token": encodedIdentityToken,
        @"X-Apple-I-MD-M": (anisetteData.machineID ?: @""),
        @"X-Apple-I-MD": (anisetteData.oneTimePassword ?: @""),
        @"X-Apple-I-MD-LU": (anisetteData.localUserID ?: @""),
        @"X-Apple-I-MD-RINFO": [@(routingInfo) description],
        @"X-Mme-Device-Id": (anisetteData.deviceUniqueIdentifier ?: @""),
        @"X-MMe-Client-Info": desc,
        @"X-Apple-I-SRL-NO": serial,
        @"X-Apple-I-Client-Time": [self.dateFormatter stringFromDate:[NSDate date]],
        @"X-Apple-I-TimeZone": (anisetteData.timeZone.abbreviation ?: @"CST")
    } mutableCopy];
    ALTSetPlatformLocaleHeader(headers, desc, anisetteData.locale.localeIdentifier);
    return headers;
}

// 活跃 2FA 上下文（支持在受信任设备弹窗与短信验证之间实时切换）
static NSString *s_active2FADSID = nil;
static NSString *s_active2FAIdmsToken = nil;
static ALTAnisetteData *s_active2FAAnisette = nil;
static NSString *s_active2FAMode = @"trusteddevice";
static NSInteger s_active2FAPhoneID = 1;
static NSInteger s_active2FASMSAttemptCount = 0;
static NSInteger s_active2FASMSAlreadySentPhoneID = 0;
static BOOL s_active2FASMSAllowsTrustedDevice = YES;

static void ALTClearActive2FAContext(void)
{
    s_active2FADSID = nil;
    s_active2FAIdmsToken = nil;
    s_active2FAAnisette = nil;
    s_active2FAMode = @"trusteddevice";
    s_active2FAPhoneID = 1;
    s_active2FASMSAttemptCount = 0;
    s_active2FASMSAlreadySentPhoneID = 0;
    s_active2FASMSAllowsTrustedDevice = YES;
}

- (void)fetchTrustedPhoneNumbersWithCompletionHandler:(void (^)(NSArray<NSDictionary<NSString *, id> *> *_Nullable phones, NSError *_Nullable error))completionHandler
{
    NSString *dsid = s_active2FADSID;
    NSString *idmsToken = s_active2FAIdmsToken;
    ALTAnisetteData *anisette = s_active2FAAnisette;
    if (!dsid.length || !idmsToken.length || !anisette) {
        if (completionHandler) {
            completionHandler(@[@{@"id": @(1), @"numberWithDialCode": @"默认受信任手机号", @"allowsTrustedDevice": @YES}], nil);
        }
        return;
    }

    [self refreshAnisetteDataIfNeeded:anisette completionHandler:^(ALTAnisetteData * _Nonnull refreshedData) {
        s_active2FAAnisette = refreshedData;
        NSMutableDictionary<NSString *, NSString *> *headers = [self twoFactorHeadersForDSID:dsid idmsToken:idmsToken anisetteData:refreshedData];
        headers[@"Accept"] = @"application/json";
        headers[@"Content-Type"] = @"application/json";

        NSURL *url = [NSURL URLWithString:@"https://gsa.apple.com/auth"];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
        req.HTTPMethod = @"GET";
        req.timeoutInterval = 15.0;
        [headers enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
            [req setValue:value forHTTPHeaderField:key];
        }];

        [[self.session dataTaskWithRequest:req completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
            NSMutableArray<NSDictionary<NSString *, id> *> *result = [NSMutableArray array];
            BOOL noTrustedDevices = NO;
            BOOL allowsTrustedDevice = YES;
            NSHTTPURLResponse *httpResp = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
            NSInteger status = httpResp ? httpResp.statusCode : 0;
            NSInteger alreadySentPhoneID = 0;
            if (data.length > 0 && !error) {
                id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if ([obj isKindOfClass:[NSDictionary class]]) {
                    NSDictionary *outer = (NSDictionary *)obj;
                    NSDictionary *config = [outer[@"phoneNumberVerification"] isKindOfClass:[NSDictionary class]] ? outer[@"phoneNumberVerification"] : outer;
                    NSNumber *outerNoTrusted = [outer[@"noTrustedDevices"] isKindOfClass:[NSNumber class]] ? outer[@"noTrustedDevices"] : nil;
                    NSNumber *configNoTrusted = [config[@"noTrustedDevices"] isKindOfClass:[NSNumber class]] ? config[@"noTrustedDevices"] : nil;
                    noTrustedDevices = (outerNoTrusted ? [outerNoTrusted boolValue] : NO) || (configNoTrusted ? [configNoTrusted boolValue] : NO);
                    NSArray *phones = [config[@"trustedPhoneNumbers"] isKindOfClass:[NSArray class]] ? config[@"trustedPhoneNumbers"] : ([outer[@"trustedPhoneNumbers"] isKindOfClass:[NSArray class]] ? outer[@"trustedPhoneNumbers"] : nil);
                    void (^appendPhone)(NSDictionary *) = ^(NSDictionary *item) {
                        if (![item isKindOfClass:[NSDictionary class]]) return;
                        NSNumber *pid = [item[@"id"] isKindOfClass:[NSNumber class]] ? item[@"id"] : @(1);
                        NSString *num = nil;
                        for (NSString *key in @[@"numberWithDialCode", @"obfuscatedNumber", @"lastTwoDigits"]) {
                            id value = item[key];
                            if ([value isKindOfClass:[NSString class]] && [(NSString *)value length] > 0) {
                                num = (NSString *)value;
                                if ([key isEqualToString:@"lastTwoDigits"]) {
                                    num = [@"**" stringByAppendingString:num];
                                }
                                break;
                            }
                        }
                        if (num.length == 0) num = @"受信任手机号";
                        NSMutableDictionary *entry = [@{@"id": pid, @"numberWithDialCode": num, @"noTrustedDevices": @(noTrustedDevices)} mutableCopy];
                        if (item[@"smsDeliveryStatus"] != nil) entry[@"smsDeliveryStatus"] = item[@"smsDeliveryStatus"];
                        if (item[@"allowsTrustedDevice"] != nil) entry[@"allowsTrustedDevice"] = item[@"allowsTrustedDevice"];
                        [result addObject:entry];
                    };
                    if ([phones isKindOfClass:[NSArray class]]) {
                        for (id item in phones) appendPhone(item);
                    }
                    NSDictionary *selectedPhone = [config[@"phoneNumber"] isKindOfClass:[NSDictionary class]] ? config[@"phoneNumber"] : ([outer[@"phoneNumber"] isKindOfClass:[NSDictionary class]] ? outer[@"phoneNumber"] : nil);
                    if (result.count == 0 && selectedPhone) appendPhone(selectedPhone);
                    if (status == 201) {
                        NSNumber *selectedId = [selectedPhone[@"id"] isKindOfClass:[NSNumber class]] ? selectedPhone[@"id"] : nil;
                        NSInteger candidate = selectedId ? [selectedId integerValue] : (result.count == 1 ? [[result.firstObject objectForKey:@"id"] integerValue] : 0);
                        if (candidate > 0) {
                            for (NSDictionary *entry in result) {
                                if ([entry[@"id"] integerValue] == candidate) {
                                    alreadySentPhoneID = candidate;
                                    break;
                                }
                            }
                        }
                    }
                    NSNumber *allowValue = [config[@"allowsTrustedDevice"] isKindOfClass:[NSNumber class]] ? config[@"allowsTrustedDevice"] : ([outer[@"allowsTrustedDevice"] isKindOfClass:[NSNumber class]] ? outer[@"allowsTrustedDevice"] : nil);
                    if (allowValue) allowsTrustedDevice = [allowValue boolValue];
                }
            }
            allowsTrustedDevice = allowsTrustedDevice && !noTrustedDevices;
            s_active2FASMSAllowsTrustedDevice = allowsTrustedDevice;
            s_active2FASMSAlreadySentPhoneID = alreadySentPhoneID;
            if (noTrustedDevices) {
                // 账号无受信任设备：苹果登录时已自动下发短信，直接切换校验通道为 sms，绝不重复发送第二条短信
                s_active2FAMode = @"sms";
                if (result.count > 0) {
                    s_active2FAPhoneID = [result.firstObject[@"id"] integerValue] ?: 1;
                }
            }
            if (result.count == 0) {
                [result addObject:@{@"id": @(1), @"numberWithDialCode": @"默认受信任手机号", @"noTrustedDevices": @(noTrustedDevices), @"allowsTrustedDevice": @(allowsTrustedDevice), @"alreadySentPhoneID": @(alreadySentPhoneID)}];
            } else {
                for (NSMutableDictionary *entry in result) {
                    entry[@"allowsTrustedDevice"] = @(allowsTrustedDevice);
                    entry[@"alreadySentPhoneID"] = @(alreadySentPhoneID);
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completionHandler) completionHandler(result, nil);
            });
        }] resume];
    }];
}

- (void)requestTwoFactorSMSForPhoneID:(NSInteger)phoneID
                                 mode:(NSString *)mode
                    completionHandler:(void (^)(BOOL success, NSError *_Nullable error))completionHandler
{
    NSString *dsid = s_active2FADSID;
    NSString *idmsToken = s_active2FAIdmsToken;
    ALTAnisetteData *anisette = s_active2FAAnisette;
    if (!dsid.length || !idmsToken.length || !anisette) {
        NSError *err = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorRequiresTwoFactorAuthentication userInfo:@{NSLocalizedDescriptionKey: @"验证上下文已过期，请返回重新登录"}];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completionHandler) completionHandler(NO, err);
        });
        return;
    }

    NSString *targetMode = mode.length > 0 ? mode : @"sms";
    NSInteger targetPhoneID = phoneID > 0 ? phoneID : 1;

    // 若 GET /auth 返回 201 表明苹果已自动向该手机号下发短信，直接复用避免重复 PUT 作废验证码触发限流
    if (s_active2FASMSAlreadySentPhoneID > 0 &&
        s_active2FASMSAlreadySentPhoneID == targetPhoneID &&
        [targetMode isEqualToString:@"sms"]) {
        s_active2FASMSAlreadySentPhoneID = 0;
        s_active2FASMSAttemptCount = 0;
        s_active2FAMode = targetMode;
        s_active2FAPhoneID = targetPhoneID;
        NSLog(@"[AltSign 2FA] ✅ 苹果已自动向 phoneID=%ld 下发短信，跳过重复发送", (long)targetPhoneID);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completionHandler) completionHandler(YES, nil);
        });
        return;
    }

    [self refreshAnisetteDataIfNeeded:anisette completionHandler:^(ALTAnisetteData * _Nonnull refreshedData) {
        s_active2FAAnisette = refreshedData;
        NSMutableDictionary<NSString *, NSString *> *headers = [self twoFactorHeadersForDSID:dsid idmsToken:idmsToken anisetteData:refreshedData];
        headers[@"Accept"] = @"application/json";
        headers[@"Content-Type"] = @"application/json";

        NSDictionary *bodyDict = @{
            @"phoneNumber": @{@"id": @(targetPhoneID)},
            @"mode": targetMode
        };
        NSData *bodyData = [NSJSONSerialization dataWithJSONObject:bodyDict options:0 error:nil];

        NSURL *url = [NSURL URLWithString:@"https://gsa.apple.com/auth/verify/phone"];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
        req.HTTPMethod = @"PUT";
        req.HTTPBody = bodyData;
        req.timeoutInterval = 15.0;
        [headers enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
            [req setValue:value forHTTPHeaderField:key];
        }];

        NSLog(@"[AltSign 2FA] 📩 正在向 Apple 请求发送短信验证码 (phoneID=%ld, mode=%@)...", (long)targetPhoneID, targetMode);
        [[self.session dataTaskWithRequest:req completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
            NSHTTPURLResponse *httpResp = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
            NSInteger status = httpResp ? httpResp.statusCode : 0;
            if (error || status < 200 || status >= 300) {
                NSString *msg = error.localizedDescription ?: [NSString stringWithFormat:@"短信验证码发送失败 (HTTP %ld)", (long)status];
                if (data.length > 0) {
                    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                    if ([obj isKindOfClass:[NSDictionary class]]) {
                        NSArray *errs = obj[@"serviceErrors"];
                        if ([errs isKindOfClass:[NSArray class]] && errs.count > 0 && [errs.firstObject isKindOfClass:[NSDictionary class]]) {
                            NSString *em = errs.firstObject[@"message"];
                            if (em.length > 0) msg = em;
                        }
                    }
                }
                // 对齐 apple-auth v0.1.5 的短信投递失败恢复：423/429/5xx 最多允许重新选择 3 次，
                // 并告知上层当前账号是否允许切回受信任设备验证。
                BOOL recoverableStatus = !error && (status == 423 || status == 429 || (status >= 500 && status < 600));
                if (recoverableStatus) {
                    s_active2FASMSAttemptCount += 1;
                }
                NSInteger remaining = MAX(0, 3 - s_active2FASMSAttemptCount);
                BOOL recoverable = recoverableStatus && (s_active2FASMSAttemptCount <= 3 || s_active2FASMSAllowsTrustedDevice);
                NSMutableDictionary *userInfo = [@{NSLocalizedDescriptionKey: msg} mutableCopy];
                userInfo[@"ALTAppleAPISMSRecoverable"] = @(recoverable);
                userInfo[@"ALTAppleAPISMSHTTPStatus"] = @(status);
                userInfo[@"ALTAppleAPISMSAllowsTrustedDevice"] = @(s_active2FASMSAllowsTrustedDevice);
                userInfo[@"ALTAppleAPISMSAttemptsRemaining"] = @(remaining);
                NSError *err = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorUnknown userInfo:userInfo];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completionHandler) completionHandler(NO, err);
                });
                return;
            }
            s_active2FASMSAttemptCount = 0;
            s_active2FAMode = targetMode;
            s_active2FAPhoneID = targetPhoneID;
            NSLog(@"[AltSign 2FA] ✅ 短信验证码发送成功 (HTTP %ld)", (long)status);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completionHandler) completionHandler(YES, nil);
            });
        }] resume];
    }];
}

- (void)resendTrustedDeviceTwoFactorCodeWithCompletionHandler:(void (^)(BOOL success, NSError *_Nullable error))completionHandler
{
    NSString *dsid = s_active2FADSID;
    NSString *idmsToken = s_active2FAIdmsToken;
    ALTAnisetteData *anisette = s_active2FAAnisette;
    if (!dsid.length || !idmsToken.length || !anisette) {
        NSError *err = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorRequiresTwoFactorAuthentication userInfo:@{NSLocalizedDescriptionKey: @"验证上下文已过期，请返回重新登录"}];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completionHandler) completionHandler(NO, err);
        });
        return;
    }

    [self refreshAnisetteDataIfNeeded:anisette completionHandler:^(ALTAnisetteData * _Nonnull refreshedData) {
        s_active2FAAnisette = refreshedData;
        NSMutableDictionary<NSString *, NSString *> *headers = [self twoFactorHeadersForDSID:dsid idmsToken:idmsToken anisetteData:refreshedData];
        NSURL *pushURL = [NSURL URLWithString:@"https://gsa.apple.com/auth/verify/trusteddevice"];
        NSMutableURLRequest *pushReq = [NSMutableURLRequest requestWithURL:pushURL];
        pushReq.HTTPMethod = @"GET";
        pushReq.timeoutInterval = 15.0;
        [headers enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
            [pushReq setValue:value forHTTPHeaderField:key];
        }];

        [[self.session dataTaskWithRequest:pushReq completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
            NSHTTPURLResponse *httpResp = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
            NSInteger status = httpResp ? httpResp.statusCode : 0;
            BOOL ok = !error && status >= 200 && status < 300;
            NSError *finalErr = error;
            if (ok) {
                s_active2FAMode = @"trusteddevice";
                s_active2FASMSAttemptCount = 0;
            } else if (!finalErr) {
                NSString *msg = [NSString stringWithFormat:@"受信任设备弹窗推送失败 (HTTP %ld)", (long)status];
                finalErr = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorUnknown userInfo:@{NSLocalizedDescriptionKey: msg}];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completionHandler) completionHandler(ok, ok ? nil : finalErr);
            });
        }] resume];
    }];
}

- (void)requestTwoFactorCodeForDSID:(NSString *)dsid idmsToken:(NSString *)idmsToken anisetteData:(ALTAnisetteData *)anisetteData
                 isCodeAlreadySent:(BOOL)isCodeAlreadySent
                verificationHandler:(nonnull void (^)(void (^ _Nonnull)(NSString * _Nonnull)))verificationHandler
                  completionHandler:(void (^)(BOOL success, NSError *error))completionHandler
{
    s_active2FADSID = [dsid copy];
    s_active2FAIdmsToken = [idmsToken copy];
    s_active2FAAnisette = anisetteData;
    s_active2FAMode = @"trusteddevice";
    s_active2FAPhoneID = 1;
    s_active2FASMSAttemptCount = 0;
    s_active2FASMSAlreadySentPhoneID = 0;
    s_active2FASMSAllowsTrustedDevice = YES;

    // 构建输入回调：根据当前模式（受信任设备弹窗 / 短信验证）向对应苹果接口校验 6 位验证码
    void (^responseHandler)(NSString *) = ^(NSString *_Nullable verificationCode) {
        if (verificationCode == nil || verificationCode.length == 0)
        {
            ALTClearActive2FAContext();
            completionHandler(NO, [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorRequiresTwoFactorAuthentication userInfo:@{NSLocalizedDescriptionKey: @"用户取消了验证码输入"}]);
            return;
        }
        
        NSString *cleanCode = [verificationCode stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *currentMode = s_active2FAMode ?: @"trusteddevice";
        NSInteger currentPhoneID = s_active2FAPhoneID > 0 ? s_active2FAPhoneID : 1;

        // 输入验证码可能耗时数十秒，原指纹的一次性口令可能已过期，先换取新指纹再提交校验
        [self refreshAnisetteDataIfNeeded:(s_active2FAAnisette ?: anisetteData) completionHandler:^(ALTAnisetteData * _Nonnull refreshedData) {
            NSMutableDictionary<NSString *, NSString *> *headers = [self twoFactorHeadersForDSID:dsid idmsToken:idmsToken anisetteData:refreshedData];

            if ([currentMode isEqualToString:@"sms"] || [currentMode isEqualToString:@"voice"]) {
                headers[@"Accept"] = @"application/json";
                headers[@"Content-Type"] = @"application/json";
                NSDictionary *bodyDict = @{
                    @"phoneNumber": @{@"id": @(currentPhoneID)},
                    @"securityCode": @{@"code": cleanCode},
                    @"mode": currentMode
                };
                NSData *encodedBody = [NSJSONSerialization dataWithJSONObject:bodyDict options:0 error:nil];
                NSMutableData *bodyData = [NSMutableData dataWithData:encodedBody ?: [NSData data]];
                NSURL *smsVerifyURL = [NSURL URLWithString:@"https://gsa.apple.com/auth/verify/phone/securitycode"];
                NSMutableURLRequest *smsReq = [NSMutableURLRequest requestWithURL:smsVerifyURL];
                smsReq.HTTPMethod = @"POST";
                smsReq.HTTPBody = bodyData;
                smsReq.timeoutInterval = 20.0;
                [headers enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
                    [smsReq setValue:value forHTTPHeaderField:key];
                }];

                NSLog(@"[AltSign 2FA] 📩 正在向 Apple 校验短信验证码 (phoneID=%ld)...", (long)currentPhoneID);
                [[self.session dataTaskWithRequest:smsReq completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
                    ALTWipeMutableData(bodyData);
                    if (error != nil) {
                        completionHandler(NO, error);
                        return;
                    }
                    NSHTTPURLResponse *httpResp = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
                    NSInteger status = httpResp ? httpResp.statusCode : 0;
                    if (status == 200 || status == 204) {
                        ALTClearActive2FAContext();
                        NSLog(@"[AltSign 2FA] ✅ 短信验证码校验成功！准备重新拉取 Xcode 开发者 Token");
                        completionHandler(YES, nil);
                        return;
                    }
                    NSInteger errCode = ALTAppleAPIErrorUnknown;
                    NSString *errMsg = [NSString stringWithFormat:@"短信验证码校验失败 (HTTP %ld)", (long)status];
                    if (data.length > 0) {
                        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                        if ([obj isKindOfClass:[NSDictionary class]]) {
                            NSArray *errs = obj[@"serviceErrors"];
                            if ([errs isKindOfClass:[NSArray class]] && errs.count > 0 && [errs.firstObject isKindOfClass:[NSDictionary class]]) {
                                NSString *codeStr = [NSString stringWithFormat:@"%@", errs.firstObject[@"code"] ?: @""];
                                NSString *msgStr = errs.firstObject[@"message"];
                                if ([codeStr containsString:@"-21669"] || status == 400) {
                                    errCode = ALTAppleAPIErrorIncorrectVerificationCode;
                                    errMsg = @"验证码不正确，请重新获取并输入";
                                } else if (msgStr.length > 0) {
                                    errMsg = msgStr;
                                }
                            }
                        }
                    }
                    completionHandler(NO, [NSError errorWithDomain:ALTAppleAPIErrorDomain code:errCode userInfo:@{NSLocalizedDescriptionKey: errMsg}]);
                }] resume];
                return;
            }

            headers[@"security-code"] = cleanCode;
            
            NSURL *validateURL = [NSURL URLWithString:@"https://gsa.apple.com/grandslam/GsService2/validate"];
            NSMutableURLRequest *validateReq = [NSMutableURLRequest requestWithURL:validateURL];
            validateReq.HTTPMethod = @"GET";
            validateReq.timeoutInterval = 20.0;
            
            [headers enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
                [validateReq setValue:value forHTTPHeaderField:key];
            }];
            
            NSURLSessionDataTask *verifyCodeTask = [self.session dataTaskWithRequest:validateReq completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
                if (data == nil || error != nil)
                {
                    completionHandler(NO, error ?: [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:@{NSLocalizedDescriptionKey: @"验证码提交失败，请检查网络"}]);
                    return;
                }
                
                NSError *parseError = nil;
                NSDictionary *responseDictionary = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:&parseError];
                
                if (responseDictionary == nil)
                {
                    NSError *err = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:@{NSLocalizedDescriptionKey: @"Apple 验证响应解析异常", NSUnderlyingErrorKey: parseError}];
                    completionHandler(NO, err);
                    return;
                }
                
                NSInteger errorCode = [responseDictionary[@"ec"] integerValue];
                if (errorCode != 0)
                {
                    NSError *err = nil;
                    if (errorCode == -21669) {
                        err = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorIncorrectVerificationCode userInfo:@{NSLocalizedDescriptionKey: @"验证码不正确，请重新获取并输入"}];
                    } else {
                        NSString *errorDescription = responseDictionary[@"em"] ?: @"验证码校验失败";
                        NSString *localizedDescription = [NSString stringWithFormat:@"%@ (%ld)", errorDescription, (long)errorCode];
                        err = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorUnknown userInfo:@{NSLocalizedDescriptionKey: localizedDescription}];
                    }
                    completionHandler(NO, err);
                }
                else
                {
                    ALTClearActive2FAContext();
                    NSLog(@"[AltSign 2FA] ✅ 验证码校验成功！准备重新拉取 Xcode 开发者 Token");
                    completionHandler(YES, nil);
                }
            }];
            
            [verifyCodeTask resume];
        }];
    };
    
    if (isCodeAlreadySent)
    {
        // 苹果已经自行把验证码推送到受信任设备：此时再调 /auth/verify/trusteddevice
        // 会让刚下发的验证码立即失效（用户侧表现即“重复弹窗”或收到码后一直提示错误）。
        // 直接唤起端内输入框，让用户输入设备上已经收到的验证码。
        NSLog(@"[AltSign 2FA] 📲 苹果已自动下发验证码，跳过二次推送，直接弹出端内验证码输入框");
        dispatch_async(dispatch_get_main_queue(), ^{
            verificationHandler(responseHandler);
        });
        return;
    }
    
    NSMutableDictionary<NSString *, NSString *> *httpHeaders = [self twoFactorHeadersForDSID:dsid idmsToken:idmsToken anisetteData:anisetteData];
    
    // 🌟 发送请求触发 Apple 向受信任设备（Mac、iPad、iPhone）推送 2FA 验证码弹窗
    NSURL *pushURL = [NSURL URLWithString:@"https://gsa.apple.com/auth/verify/trusteddevice"];
    NSMutableURLRequest *pushReq = [NSMutableURLRequest requestWithURL:pushURL];
    pushReq.HTTPMethod = @"GET";
    pushReq.timeoutInterval = 15.0;
    [httpHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
        [pushReq setValue:value forHTTPHeaderField:key];
    }];
    
    NSLog(@"[AltSign 2FA] 📡 正在向 Apple 触发受信任设备 2FA 验证码推送...");
    NSURLSessionDataTask *pushTask = [self.session dataTaskWithRequest:pushReq completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
        NSHTTPURLResponse *httpResp = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
        if (error) {
            NSLog(@"[AltSign 2FA] ⚠️ Apple 2FA 推送指令响应失败: HTTP %ld, error: %@", (long)(httpResp ? httpResp.statusCode : 0), error);
        } else {
            NSLog(@"[AltSign 2FA] ✅ Apple 2FA 推送指令响应成功: HTTP %ld (已成功下发至受信任设备)", (long)(httpResp ? httpResp.statusCode : 0));
        }
        
        // 无论推送指令是否成功，都要唤起端内输入框：用户可能已从其他受信任设备取到验证码
        dispatch_async(dispatch_get_main_queue(), ^{
            verificationHandler(responseHandler);
        });
    }];
    [pushTask resume];
}

- (void)fetchAccountForSession:(ALTAppleAPISession *)session completionHandler:(void (^)(ALTAccount *account, NSError *error))completionHandler
{
    NSURL *URL = [NSURL URLWithString:@"viewDeveloper.action" relativeToURL:self.baseURL];
    
    [self sendRequestWithURL:URL additionalParameters:nil session:session team:nil completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil)
        {
            completionHandler(nil, requestError);
            return;
        }

        NSError *error = nil;
        ALTAccount *account = [self processResponse:responseDictionary parseHandler:^id _Nullable{
            NSDictionary *dictionary = responseDictionary[@"developer"];
            if (dictionary == nil)
            {
                return nil;
            }
            
            ALTAccount *account = [[ALTAccount alloc] initWithResponseDictionary:dictionary];
            return account;
        } resultCodeHandler:nil error:&error];
        
        completionHandler(account, error);
    }];
}

- (void)sendAuthenticationRequestWithParameters:(NSDictionary *)requestDictionary anisetteData:(ALTAnisetteData *)anisetteData completionHandler:(void (^)(NSDictionary *responseDictionary, NSError *error))completionHandler
{
    NSURL *requestURL = [NSURL URLWithString:@"https://gsa.apple.com/grandslam/GsService2"];
    
    NSDictionary<NSString *, NSDictionary<NSString *, id> *> *parameters = @{
        @"Header": @{ @"Version": @"1.0.1" },
        @"Request": requestDictionary
    };
    
    NSError *serializationError = nil;
    NSData *bodyData = [NSPropertyListSerialization dataWithPropertyList:parameters format:NSPropertyListXMLFormat_v1_0 options:0 error:&serializationError];
    if (bodyData == nil)
    {
        NSError *error = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorInvalidParameters userInfo:@{NSUnderlyingErrorKey: serializationError}];
        completionHandler(nil, error);
        return;
    }
    
    NSString *clientDesc = self.customClientInfo ?: (anisetteData.deviceDescription ?: kNativeMacClientInfo);
    if ([clientDesc containsString:@"<macOS;"]) {
        clientDesc = [clientDesc stringByReplacingOccurrencesOfString:@"<macOS;" withString:@"<Mac OS X;"];
    }
    if ([clientDesc containsString:@"27.0;26A5378j"]) {
        clientDesc = [clientDesc stringByReplacingOccurrencesOfString:@"27.0;26A5378j" withString:@"15.3.1;24D70"];
    }
    // 兜底升级远程 Anisette V3 默认返回的 10.12.6（低于 10.13 会触发 -23782）
    if ([clientDesc containsString:@"<Mac OS X;10.12"] || [clientDesc containsString:@"<Mac OS X;10.11"] || [clientDesc containsString:@"<Mac OS X;10.10"]) {
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"<Mac OS X;10\\.([0-9]|1[0-2])(\\.[0-9]+)?;[^<>]+>" options:0 error:nil];
        if (re) {
            clientDesc = [re stringByReplacingMatchesInString:clientDesc options:0 range:NSMakeRange(0, clientDesc.length) withTemplate:@"<Mac OS X;15.3.1;24D70>"];
        }
    }
    NSString *ua = self.customUserAgent ?: kNativeUserAgent;
    
    NSMutableDictionary<NSString *, NSString *> *httpHeaders = [@{
        @"Content-Type": @"text/x-xml-plist",
        @"Accept": @"text/x-xml-plist",
        @"X-Xcode-Version": @"27.0 (27A5218g)",
        @"X-Apple-App-Info": @"com.apple.gs.xcode.auth",
        @"X-Apple-Client-App-Name": kGnoixGSAClientAppName,
        @"X-Apple-I-Client-Bundle-Id": kGnoixGSAClientBundleID,
        @"Connection": @"close",
        @"User-Agent": ua,
        @"X-MMe-Client-Info": clientDesc,
        @"X-Apple-I-Client-Time": [self.dateFormatter stringFromDate:[NSDate date]],
        @"X-Apple-I-TimeZone": (anisetteData.timeZone.abbreviation ?: @"CST")
    } mutableCopy];
    ALTSetPlatformLocaleHeader(httpHeaders, clientDesc, anisetteData.locale.localeIdentifier);
    
    if (anisetteData.oneTimePassword) {
        httpHeaders[@"X-Apple-I-MD"] = anisetteData.oneTimePassword;
    }
    if (anisetteData.machineID) {
        httpHeaders[@"X-Apple-I-MD-M"] = anisetteData.machineID;
    }
    if (anisetteData.localUserID) {
        httpHeaders[@"X-Apple-I-MD-LU"] = anisetteData.localUserID;
    }
    NSInteger routingInfo = (anisetteData.routingInfo != 0) ? anisetteData.routingInfo : 17106176;
    httpHeaders[@"X-Apple-I-MD-RINFO"] = [@(routingInfo) stringValue];
    if (anisetteData.deviceUniqueIdentifier) {
        httpHeaders[@"X-Mme-Device-Id"] = anisetteData.deviceUniqueIdentifier;
    }
    NSString *serial = (anisetteData.deviceSerialNumber.length > 0) ? anisetteData.deviceSerialNumber : @"0";
    if (!ALTIsValidMacSerial(serial) && [clientDesc containsString:@"Mac"]) {
        serial = ALTFallbackMacSerialNumber();
    }
    httpHeaders[@"X-Apple-I-SRL-NO"] = serial;
    
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:requestURL];
    request.HTTPMethod = @"POST";
    request.HTTPBody = bodyData;
    request.timeoutInterval = 30.0;
    [httpHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
        [request setValue:value forHTTPHeaderField:key];
    }];
    
    NSURLSessionDataTask *dataTask = [self.session dataTaskWithRequest:request completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
        if (data == nil)
        {
            completionHandler(nil, error);
            return;
        }
        
        NSHTTPURLResponse *httpResponse = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
        if (httpResponse && (httpResponse.statusCode < 200 || (httpResponse.statusCode >= 300 && httpResponse.statusCode != 409)))
        {
            NSString *respStr = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            NSLog(@"[AltSign GsService2] HTTP Error: %ld, body: %@", (long)httpResponse.statusCode, respStr);
            NSString *msg = nil;
            if (httpResponse.statusCode == 503) {
                msg = @"苹果网关返回 503 (服务暂时受限): 当前网络或指纹特征被苹果临时风控，建议：1. 切换蜂窝数据网络或开关飞行模式后重试；2. 检查自建 Anisette 容器状态";
            } else {
                msg = [NSString stringWithFormat:@"苹果认证网关返回 HTTP %ld (请检查自建 Anisette 服务或网络)", (long)httpResponse.statusCode];
            }
            NSError *httpError = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:httpResponse.statusCode userInfo:@{NSLocalizedDescriptionKey: msg}];
            completionHandler(nil, httpError);
            return;
        }
        
        NSError *parseError = nil;
        NSDictionary *responseDictionary = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:&parseError];
        
        if (responseDictionary == nil)
        {
            if (httpResponse && httpResponse.statusCode == 409)
            {
                NSLog(@"[AltSign GsService2] 捕获 HTTP 409 (新版 2FA 挑战)，直接放行触发 6 位验证码输入");
                NSDictionary *syntheticResponse = @{
                    @"Status": @{
                        @"ec": @(0),
                        @"hsc": @(409),
                        @"au": @"trustedDeviceSecondaryAuth"
                    }
                };
                completionHandler(syntheticResponse, nil);
                return;
            }
            
            NSString *respStr = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            NSLog(@"[AltSign GsService2] Plist Parse Error: %@, body: %@", parseError, respStr);
            NSString *msg = [NSString stringWithFormat:@"苹果服务器响应解析失败 (HTTP %ld)", (long)(httpResponse ? httpResponse.statusCode : 0)];
            NSError *error = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorUnknown userInfo:@{NSLocalizedDescriptionKey: msg, NSUnderlyingErrorKey: parseError ?: [NSError errorWithDomain:@"Unknown" code:0 userInfo:nil]}];
            completionHandler(nil, error);
            return;
        }
        
        NSDictionary *dictionary = responseDictionary[@"Response"] ?: responseDictionary;
        
        NSDictionary *status = dictionary[@"Status"];
        
        NSInteger errorCode = [status[@"ec"] integerValue];
        NSString *authType = status[@"au"];
        NSInteger hscCode = [status[@"hsc"] integerValue];
        if (hscCode == 0 && httpResponse && httpResponse.statusCode == 409) {
            hscCode = 409;
        }
        
        NSLog(@"[AltSign GsService2] 收到苹果响应: HTTP=%ld, ec=%ld, hsc=%ld, em=%@, au=%@", (long)(httpResponse ? httpResponse.statusCode : 0), (long)errorCode, (long)hscCode, status[@"em"], authType);
        
        BOOL isAccountLocked = (errorCode == -20209 || [authType isEqualToString:@"iForgotAppleIdLocked"]);
        // 🌟 核心防拦截 (iloader / isideload 同步)：如果苹果返回需要双重认证（2FA）挑战，或者响应中包含加密 payload (spd)，或者 hsc 为 409，即使 ec 为非零（如 -22411、-80045 等），也绝不可直接报错中断！
        // 但若明确返回账号被锁定 (ec=-20209 / au=iForgotAppleIdLocked)，即使 hsc=409 也必须立即中断并提示解锁，不能误当成 2FA 放行。
        BOOL isTwoFactorChallenge = !isAccountLocked && ([authType containsString:@"SecondaryAuth"] || 
                                     [authType isEqualToString:@"trustedDeviceSecondaryAuth"] || 
                                     status[@"trustedDevices"] != nil ||
                                     dictionary[@"spd"] != nil ||
                                     hscCode == 409);
        
        if ((errorCode != 0 || isAccountLocked) && !isTwoFactorChallenge)
        {
            NSError *error = nil;
            switch (errorCode)
            {
                case -20209: {
                    NSString *msg = @"该 Apple ID 因安全原因已被锁定 (-20209)，请前往 iforgot.apple.com 解锁或重置密码后再试。";
                    error = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorUnknown userInfo:@{NSLocalizedDescriptionKey: msg}];
                    break;
                }
                case -20970: {
                    NSString *msg = @"Apple 拒绝了此次登录 (-20970)：请先核对 Apple ID 邮箱是否拼写正确，或稍后重试。";
                    error = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorUnknown userInfo:@{NSLocalizedDescriptionKey: msg}];
                    break;
                }
                case -22406: {
                    NSString *rawEm = [status[@"em"] isKindOfClass:[NSString class]] ? status[@"em"] : @"";
                    NSString *msg = rawEm.length > 0
                        ? [NSString stringWithFormat:@"Apple 认证被拒 (-22406)：%@（常见于公共 Anisette 节点风控或密码不匹配，建议先切换 Anisette 节点/网络后再核对密码）", rawEm]
                        : @"Apple 认证被拒 (-22406)：当前 Anisette 节点触发风控或账号密码不匹配，建议先切换 Anisette 节点或网络后重试。";
                    error = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorUnknown userInfo:@{NSLocalizedDescriptionKey: msg}];
                    break;
                }
                    
                case -29004: {
                    NSString *msg = @"Apple 暂时拒绝了当前设备身份 (-29004)，请稍后重试或切换 Anisette 节点。";
                    error = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorUnknown userInfo:@{NSLocalizedDescriptionKey: msg}];
                    break;
                }
                
                case -80045: {
                    NSString *msg = @"Apple 触发 -80045 边缘风控：Client-Info 与 Anisette 节点特征不匹配。\n建议点击「从当前节点自动获取特征」或「重置 Anisette 缓存」，切勿频繁重试以免 IP 被锁。";
                    error = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorUnknown userInfo:@{NSLocalizedDescriptionKey: msg}];
                    break;
                }
                
                case -80046: {
                    NSString *msg = @"Apple 触发 -80046 凭据状态不同步：当前 Anisette 硬件指纹或会话已过期/失效。\n已为您自动重置指纹缓存，请稍候片刻重试；或切换为「智能双轨」/专有服务器。";
                    error = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorUnknown userInfo:@{NSLocalizedDescriptionKey: msg}];
                    break;
                }
                    
                case -22421: {
                    NSString *msg = @"Apple 触发 -22421 错误：请求被苹果边缘网关拒收。这通常是因为当前 IP 被风控限制或频繁重试，建议：1. 切换 WiFi / 蜂窝网络；2. 稍等片刻重试。";
                    error = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorUnknown userInfo:@{NSLocalizedDescriptionKey: msg}];
                    break;
                }
                    
                default:
                    break;
            }
            
            if (error == nil)
            {
                NSString *errorDescription = status[@"em"];
                NSString *localizedDescription = [NSString stringWithFormat:@"%@ (%@)", errorDescription, @(errorCode)];
                
                error = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorUnknown userInfo:@{NSLocalizedDescriptionKey: localizedDescription}];
            }
            
            completionHandler(nil, error);
        }
        else
        {
            completionHandler(dictionary, nil);
        }
    }];
    
    [dataTask resume];
}

@end
