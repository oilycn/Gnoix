//
//  ALTAppleAPI.m
//  AltSign
//
//  Created by Riley Testut on 5/22/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

#import "ALTAppleAPI_Private.h"
#import "ALTAppleAPISession.h"

#import "ALTAnisetteData.h"

#import "ALTModel+Internal.h"

#import "NSError+ALTErrors.h"

NS_ASSUME_NONNULL_BEGIN

NSString *const ALTAuthenticationProtocolVersion = @"A1234";
NSString *const ALTProtocolVersion = @"QH65B2";
NSString *const ALTAppIDKey = @"ba2ec180e6ca6e6c6a542255453b24d6e6e5b2be0cc48bc1b0d8ad64cfe0228f";
NSString *const ALTClientID = @"XABBG36SBA";

NS_ASSUME_NONNULL_END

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

@implementation ALTAppleAPI

@synthesize customClientInfo = _customClientInfo;
@synthesize customUserAgent = _customUserAgent;
@synthesize anisetteDataAsyncProvider = _anisetteDataAsyncProvider;

+ (instancetype)sharedAPI
{
    static ALTAppleAPI *_appleAPI = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        _appleAPI = [[self alloc] init];
    });
    
    return _appleAPI;
}

- (instancetype)init
{
    self = [super init];
    if (self)
    {
        _session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]];
        _dateFormatter = [[NSISO8601DateFormatter alloc] init];
        
        _baseURL = [[NSURL URLWithString:[NSString stringWithFormat:@"https://developerservices2.apple.com/services/%@/", ALTProtocolVersion]] copy];
        _servicesBaseURL = [[NSURL URLWithString:@"https://developerservices2.apple.com/services/v1/"] copy];
    }
    
    return self;
}

- (void)clearAuthenticationCookies
{
    NSHTTPCookieStorage *storage = self.session.configuration.HTTPCookieStorage;
    if (storage != nil) {
        [storage removeCookiesSinceDate:[NSDate distantPast]];
    }
}

#pragma mark - Teams -

- (void)fetchTeamsForAccount:(ALTAccount *)account session:(ALTAppleAPISession *)session completionHandler:(void (^)(NSArray<ALTTeam *> *teams, NSError *error))completionHandler
{
    NSURL *URL = [NSURL URLWithString:@"listTeams.action" relativeToURL:self.baseURL];
    
    [self sendRequestWithURL:URL additionalParameters:nil session:session team:nil completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil)
        {
            completionHandler(nil, requestError);
            return;
        }
        
        NSError *error = nil;
        NSArray *teams = [self processResponse:responseDictionary parseHandler:^id _Nullable{
            NSArray *array = responseDictionary[@"teams"];
            if (array == nil)
            {
                return nil;
            }
            
            NSMutableArray *teams = [NSMutableArray array];
            for (NSDictionary *dictionary in array)
            {
                ALTTeam *team = [[ALTTeam alloc] initWithAccount:account responseDictionary:dictionary];
                if (team == nil)
                {
                    return nil;
                }
                
                [teams addObject:team];
            }
            return teams;
        } resultCodeHandler:nil error:&error];
        
        if (teams != nil && teams.count == 0)
        {
            completionHandler(nil, [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorNoTeams userInfo:nil]);
        }
        else
        {
            completionHandler(teams, error);
        }        
    }];
}

#pragma mark - Devices -

- (void)fetchDevicesForTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session completionHandler:(void (^)(NSArray<ALTDevice *> * _Nullable, NSError * _Nullable))completionHandler
{
    NSURL *URL = [NSURL URLWithString:@"ios/listDevices.action" relativeToURL:self.baseURL];
    
    [self sendRequestWithURL:URL additionalParameters:nil session:session team:team completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil)
        {
            completionHandler(nil, requestError);
            return;
        }
        
        NSError *error = nil;
        NSArray *devices = [self processResponse:responseDictionary parseHandler:^id _Nullable{
            NSArray *array = responseDictionary[@"devices"];
            if (array == nil)
            {
                return nil;
            }
            
            NSMutableArray *devices = [NSMutableArray array];
            for (NSDictionary *dictionary in array)
            {
                ALTDevice *device = [[ALTDevice alloc] initWithResponseDictionary:dictionary];
                if (device == nil)
                {
                    return nil;
                }
                
                [devices addObject:device];
            }
            return devices;
        } resultCodeHandler:nil error:&error];
        
        completionHandler(devices, error);
    }];
}

- (void)registerDeviceWithName:(NSString *)name identifier:(NSString *)identifier team:(ALTTeam *)team session:(ALTAppleAPISession *)session completionHandler:(void (^)(ALTDevice * _Nullable, NSError * _Nullable))completionHandler
{
    NSURL *URL = [NSURL URLWithString:@"ios/addDevice.action" relativeToURL:self.baseURL];
    
    [self sendRequestWithURL:URL additionalParameters:@{@"deviceNumber": identifier, @"name": name} session:session team:team completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil)
        {
            completionHandler(nil, requestError);
            return;
        }
        
        NSError *error = nil;
        ALTDevice *device = [self processResponse:responseDictionary parseHandler:^id () {
            NSDictionary *dictionary = responseDictionary[@"device"];
            if (dictionary == nil)
            {
                return nil;
            }
            
            ALTDevice *device = [[ALTDevice alloc] initWithResponseDictionary:dictionary];
            return device;
        } resultCodeHandler:^NSError * _Nullable(NSInteger resultCode) {
            switch (resultCode)
            {
                case 35:
                    if ([[[responseDictionary objectForKey:@"userString"] lowercaseString] containsString:@"already exists"])
                    {
                        return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorDeviceAlreadyRegistered userInfo:nil];
                    }
                    else
                    {
                        return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorInvalidDeviceID userInfo:nil];
                    }
                    
                default: return nil;
            }
        } error:&error];
        
        completionHandler(device, error);
    }];
}

#pragma mark - Certificates -

static NSString *GnoixNormalizeCertSerial(NSString * _Nullable serial)
{
    if (serial.length == 0) return @"";
    NSString *upper = [[serial stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] uppercaseString];
    NSUInteger idx = 0;
    while (idx + 1 < upper.length && [upper characterAtIndex:idx] == '0') {
        idx++;
    }
    return idx > 0 ? [upper substringFromIndex:idx] : upper;
}

- (void)fetchCertificatesForTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session completionHandler:(void (^)(NSArray<ALTCertificate *> * _Nullable, NSError * _Nullable))completionHandler
{
    // 双接口合并查询：
    // A) 传统门户 ios/listAllDevelopmentCerts.action（返回权威 serialNumber、machineName、statusString）
    // B) Portal v1 services/v1/certificates（返回 10 位 v1 identifier 供 DELETE 撤销与兜底）
    NSURL *legacyURL = [NSURL URLWithString:@"ios/listAllDevelopmentCerts.action" relativeToURL:self.baseURL];
    NSURL *v1URL = [NSURL URLWithString:@"certificates" relativeToURL:self.servicesBaseURL];
    NSURLRequest *v1Request = [NSURLRequest requestWithURL:v1URL];

    __weak typeof(self) weakSelf = self;
    [self sendRequestWithURL:legacyURL additionalParameters:nil session:session team:team completionHandler:^(NSDictionary *legacyDict, NSError *legacyError) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            completionHandler(nil, legacyError);
            return;
        }

        NSMutableArray<ALTCertificate *> *legacyCerts = [NSMutableArray array];
        if (legacyDict != nil) {
            NSArray *rawCerts = [legacyDict[@"certificates"] isKindOfClass:[NSArray class]] ? legacyDict[@"certificates"] : @[];
            for (NSDictionary *dictionary in rawCerts) {
                if (![dictionary isKindOfClass:[NSDictionary class]]) continue;
                ALTCertificate *certificate = [[ALTCertificate alloc] initWithResponseDictionary:dictionary];
                if (certificate != nil) {
                    [legacyCerts addObject:certificate];
                }
            }
        }

        [strongSelf sendServicesRequest:v1Request additionalParameters:@{@"filter[certificateType]": @"IOS_DEVELOPMENT"} session:session team:team completionHandler:^(NSDictionary *v1Dict, NSError *v1Error) {
            NSMutableArray<ALTCertificate *> *v1Certs = [NSMutableArray array];
            if (v1Dict != nil) {
                NSArray *array = [v1Dict[@"data"] isKindOfClass:[NSArray class]] ? v1Dict[@"data"] : @[];
                for (NSDictionary *dictionary in array) {
                    if (![dictionary isKindOfClass:[NSDictionary class]]) continue;
                    ALTCertificate *certificate = [[ALTCertificate alloc] initWithResponseDictionary:dictionary];
                    if (certificate != nil) {
                        [v1Certs addObject:certificate];
                    }
                }
            }

            if (legacyCerts.count == 0 && v1Certs.count == 0) {
                if (legacyDict == nil && v1Dict == nil) {
                    completionHandler(nil, legacyError ?: v1Error);
                } else {
                    completionHandler(@[], nil);
                }
                return;
            }

            NSMutableArray<ALTCertificate *> *merged = [NSMutableArray array];
            NSMutableSet<NSNumber *> *matchedV1Indices = [NSMutableSet set];

            if (legacyCerts.count > 0) {
                for (ALTCertificate *legacyCert in legacyCerts) {
                    NSString *legacyNormSerial = GnoixNormalizeCertSerial(legacyCert.serialNumber);
                    ALTCertificate *matchedV1 = nil;
                    NSUInteger matchedIdx = NSNotFound;
                    for (NSUInteger i = 0; i < v1Certs.count; i++) {
                        if ([matchedV1Indices containsObject:@(i)]) continue;
                        ALTCertificate *cand = v1Certs[i];
                        BOOL dataMatch = (legacyCert.data.length > 0 && cand.data.length > 0 && [legacyCert.data isEqualToData:cand.data]);
                        BOOL serialMatch = (legacyNormSerial.length > 0 && [legacyNormSerial isEqualToString:GnoixNormalizeCertSerial(cand.serialNumber)]);
                        if (dataMatch || serialMatch) {
                            matchedV1 = cand;
                            matchedIdx = i;
                            break;
                        }
                    }
                    if (matchedV1 != nil) {
                        [matchedV1Indices addObject:@(matchedIdx)];
                        // 保留传统门户的 machineName/status/权威 serialNumber，同时补齐 v1 10 位 identifier 供 DELETE 使用
                        if (matchedV1.identifier.length > 0 && (legacyCert.identifier.length == 0 || ![legacyCert.identifier isEqualToString:matchedV1.identifier])) {
                            legacyCert.identifier = matchedV1.identifier;
                        }
                        if (legacyCert.data.length == 0 && matchedV1.data.length > 0) {
                            legacyCert.data = matchedV1.data;
                        }
                    }
                    [merged addObject:legacyCert];
                }
                // 追加仅存在于 v1 的记录
                for (NSUInteger i = 0; i < v1Certs.count; i++) {
                    if (![matchedV1Indices containsObject:@(i)]) {
                        [merged addObject:v1Certs[i]];
                    }
                }
            } else {
                [merged addObjectsFromArray:v1Certs];
            }

            for (NSUInteger i = 0; i < merged.count; i++) {
                ALTCertificate *c = merged[i];
                NSLog(@"[ALTAppleAPI] 云端证书[%lu]: name=%@, machine=%@, id=%@, serial=%@, status=%@",
                      (unsigned long)i, c.name ?: @"-", c.machineName ?: @"-", c.identifier ?: @"-", c.serialNumber ?: @"-", c.status ?: @"-");
            }
            completionHandler(merged, nil);
        }];
    }];
}

- (void)addCertificateWithMachineName:(NSString *)machineName toTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session completionHandler:(void (^)(ALTCertificate * _Nullable, NSError * _Nullable))completionHandler
{
    ALTCertificateRequest *request = [[ALTCertificateRequest alloc] init];
    if (request == nil)
    {
        NSError *error = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorInvalidCertificateRequest userInfo:nil];
        completionHandler(nil, error);
        return;
    }
    
    NSURL *URL = [NSURL URLWithString:@"ios/submitDevelopmentCSR.action" relativeToURL:self.baseURL];
    NSString *encodedCSR = [[NSString alloc] initWithData:request.data encoding:NSUTF8StringEncoding];
    
    [self sendRequestWithURL:URL additionalParameters:@{@"csrContent": encodedCSR,
                                                        @"machineId": [[NSUUID UUID] UUIDString],
                                                        @"machineName": machineName}
                     session:session team:team completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
                         if (responseDictionary == nil)
                         {
                             completionHandler(nil, requestError);
                             return;
                         }
                         
                          NSLog(@"[ALTAppleAPI] submitDevelopmentCSR 响应所有键: %@, resultCode: %@", responseDictionary.allKeys, responseDictionary[@"resultCode"]);
                          
                          id resultCodeObj = responseDictionary[@"resultCode"];
                          NSInteger resultCode = resultCodeObj ? [resultCodeObj integerValue] : 0;
                          if (resultCode != 0)
                          {
                              NSString *userStr = responseDictionary[@"userString"] ?: responseDictionary[@"resultString"] ?: @"Apple 证书申请失败";
                              NSError *error = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:resultCode userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"%@ (%ld)", userStr, (long)resultCode]}];
                              completionHandler(nil, error);
                              return;
                          }
                          
                          // 1. 若响应中已经直接附带了证书数据，直接绑定私钥返回
                          ALTCertificate *certificate = [[ALTCertificate alloc] initWithResponseDictionary:responseDictionary];
                          if (certificate.data != nil && certificate.data.length > 0)
                          {
                              certificate.privateKey = request.privateKey;
                              completionHandler(certificate, nil);
                              return;
                          }
                          
                          // 2. 苹果 submitDevelopmentCSR 审批成功后，在开发者账户中已创建证书，立即通过 fetchCertificates 获取刚签发的证书并绑定本地私钥
                          NSLog(@"[ALTAppleAPI] submitDevelopmentCSR 审批成功，正在拉取最新已签发证书数据并与本地私钥绑定...");
                          [self fetchCertificatesForTeam:team session:session completionHandler:^(NSArray<ALTCertificate *> * _Nullable certificates, NSError * _Nullable fetchError) {
                              if (certificates == nil || certificates.count == 0)
                              {
                                  NSError *err = fetchError ?: [NSError errorWithDomain:ALTAppleAPIErrorDomain code:-1 userInfo:@{NSLocalizedDescriptionKey: @"未能在开发者账户中找到新签发的开发证书"}];
                                  completionHandler(nil, err);
                                  return;
                              }
                              
                              // 寻找匹配本地私钥的证书（仅用随机探针密码做加密匹配校验，不落盘、不作为证书密码）
                              ALTCertificate *matchedCert = nil;
                              NSString *probePassword = [[NSUUID UUID] UUIDString];
                              for (ALTCertificate *cert in certificates)
                              {
                                  if (cert.data != nil && cert.data.length > 0)
                                  {
                                      cert.privateKey = request.privateKey;
                                      if ([cert encryptedP12DataWithPassword:probePassword] != nil)
                                      {
                                          matchedCert = cert;
                                          NSLog(@"[ALTAppleAPI] 🎉 成功匹配并验证新签发证书 (%@, 序列号: %@, 大小: %lu 字节)", cert.name, cert.serialNumber, (unsigned long)cert.data.length);
                                          break;
                                      }
                                  }
                              }
                              
                              if (matchedCert != nil)
                              {
                                  completionHandler(matchedCert, nil);
                              }
                              else
                              {
                                  ALTCertificate *firstCert = certificates.firstObject;
                                  firstCert.privateKey = request.privateKey;
                                  completionHandler(firstCert, nil);
                              }
                          }];
                     }];
}

- (void)revokeCertificate:(ALTCertificate *)certificate forTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session completionHandler:(void (^)(BOOL, NSError * _Nullable))completionHandler
{
    [self revokeCertificateWithSerialNumber:certificate.serialNumber forTeam:team session:session completionHandler:completionHandler];
}

- (void)revokeCertificateWithSerialNumber:(NSString *)serialNumber forTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session completionHandler:(void (^)(BOOL, NSError * _Nullable))completionHandler
{
    if (serialNumber.length == 0) {
        NSError *missingErr = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorCertificateDoesNotExist userInfo:@{NSLocalizedDescriptionKey: @"待撤销证书缺少门户序列号"}];
        completionHandler(NO, missingErr);
        return;
    }
    NSURL *URL = [NSURL URLWithString:@"ios/revokeDevelopmentCert.action" relativeToURL:self.baseURL];
    [self sendRequestWithURL:URL additionalParameters:@{@"serialNumber": serialNumber}
                     session:session team:team completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil) {
            NSLog(@"[ALTAppleAPI] revokeDevelopmentCert(serial=%@) 请求失败: %@", serialNumber, requestError.localizedDescription);
            completionHandler(NO, requestError);
            return;
        }
        id codeObj = responseDictionary[@"resultCode"];
        NSInteger resultCode = [codeObj respondsToSelector:@selector(integerValue)] ? [codeObj integerValue] : -1;
        NSLog(@"[ALTAppleAPI] revokeDevelopmentCert(serial=%@) resultCode=%ld userString=%@ resultString=%@ keys=%@",
              serialNumber, (long)resultCode, responseDictionary[@"userString"] ?: @"-", responseDictionary[@"resultString"] ?: @"-", responseDictionary.allKeys);
        if (codeObj != nil && resultCode == 0) {
            completionHandler(YES, nil);
            return;
        }
        NSString *message = responseDictionary[@"userString"] ?: responseDictionary[@"resultString"];
        if (![message isKindOfClass:[NSString class]] || message.length == 0) {
            message = codeObj == nil
                ? @"撤销接口未返回 resultCode"
                : [NSString stringWithFormat:@"撤销证书失败 (%ld)", (long)resultCode];
        }
        NSError *error = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:resultCode userInfo:@{NSLocalizedDescriptionKey: message}];
        completionHandler(NO, error);
    }];
}

- (void)revokeCertificateWithV1Identifier:(NSString *)certificateID forTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session completionHandler:(void (^)(BOOL, NSError * _Nullable))completionHandler
{
    if (certificateID.length == 0) {
        NSError *missingErr = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorCertificateDoesNotExist userInfo:@{NSLocalizedDescriptionKey: @"待撤销证书缺少 v1 证书 ID"}];
        completionHandler(NO, missingErr);
        return;
    }

    NSURL *URL = [NSURL URLWithString:[NSString stringWithFormat:@"certificates/%@", certificateID] relativeToURL:self.servicesBaseURL];
    NSURLComponents *components = [[NSURLComponents alloc] init];
    components.queryItems = @[[NSURLQueryItem queryItemWithName:@"teamId" value:team.identifier ?: @""]];
    NSString *queryString = components.query ?: @"";

    NSError *jsonErr = nil;
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:@{@"urlEncodedQueryParams": queryString} options:0 error:&jsonErr];
    if (bodyData == nil) {
        completionHandler(NO, jsonErr);
        return;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:URL];
    request.HTTPMethod = @"POST";
    request.HTTPBody = bodyData;

    NSInteger routingInfo = (session.anisetteData.routingInfo != 0) ? session.anisetteData.routingInfo : 17106176;
    NSString *serial = (session.anisetteData.deviceSerialNumber.length > 0) ? session.anisetteData.deviceSerialNumber : @"0";
    NSMutableDictionary<NSString *, NSString *> *httpHeaders = [@{
        @"Content-Type": @"application/vnd.api+json",
        @"User-Agent": (self.customUserAgent.length > 0 ? self.customUserAgent : @"Xcode"),
        @"Accept": @"application/vnd.api+json",
        @"Accept-Language": @"en-us",
        @"X-Apple-App-Info": @"com.apple.gs.xcode.auth",
        @"X-Xcode-Version": @"14.2 (14C18)",
        @"X-HTTP-Method-Override": @"DELETE",
        @"X-Apple-I-Identity-Id": (session.dsid ? [NSString stringWithFormat:@"%@", session.dsid] : @""),
        @"X-Apple-GS-Token": (session.authToken ? [NSString stringWithFormat:@"%@", session.authToken] : @""),
        @"X-Apple-I-MD-M": (session.anisetteData.machineID ?: @""),
        @"X-Apple-I-MD": (session.anisetteData.oneTimePassword ?: @""),
        @"X-Apple-I-MD-LU": (session.anisetteData.localUserID ?: @""),
        @"X-Apple-I-MD-RINFO": [@(routingInfo) description],
        @"X-Mme-Device-Id": (session.anisetteData.deviceUniqueIdentifier ?: @""),
        @"X-MMe-Client-Info": (self.customClientInfo ?: session.anisetteData.deviceDescription),
        @"X-Apple-I-SRL-NO": serial,
        @"X-Apple-I-Client-Time": [self.dateFormatter stringFromDate:[NSDate date]],
        @"X-Apple-I-TimeZone": (session.anisetteData.timeZone.abbreviation ?: @"CST")
    } mutableCopy];
    ALTSetPlatformLocaleHeader(httpHeaders, (self.customClientInfo ?: session.anisetteData.deviceDescription), session.anisetteData.locale.localeIdentifier);
    [httpHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
        [request setValue:value forHTTPHeaderField:key];
    }];

    NSURLSessionDataTask *dataTask = [self.session dataTaskWithRequest:request completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
        if (error != nil) {
            NSLog(@"[ALTAppleAPI] v1-DELETE-certificates(%@) 网络错误: %@", certificateID, error.localizedDescription);
            completionHandler(NO, error);
            return;
        }
        NSInteger statusCode = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        NSString *rawText = data.length > 0 ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
        NSString *flatText = [[rawText stringByReplacingOccurrencesOfString:@"\r" withString:@" "] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        NSString *shortResp = flatText.length > 360 ? [flatText substringToIndex:360] : flatText;
        NSLog(@"[ALTAppleAPI] v1-DELETE-certificates(%@) HTTP=%ld resp=%@", certificateID, (long)statusCode, shortResp);

        BOOL hasErrors = NO;
        NSString *detailMsg = nil;
        if (data.length > 0) {
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([json isKindOfClass:[NSDictionary class]] && [json[@"errors"] isKindOfClass:[NSArray class]]) {
                NSArray *errs = json[@"errors"];
                if (errs.count > 0) {
                    hasErrors = YES;
                    NSDictionary *first = [errs.firstObject isKindOfClass:[NSDictionary class]] ? errs.firstObject : nil;
                    detailMsg = first[@"detail"] ?: first[@"title"] ?: shortResp;
                }
            }
        }

        if ((statusCode == 200 || statusCode == 204) && !hasErrors) {
            completionHandler(YES, nil);
            return;
        }
        NSString *msg = detailMsg.length > 0
            ? [NSString stringWithFormat:@"v1 撤销失败 (HTTP %ld): %@", (long)statusCode, detailMsg]
            : [NSString stringWithFormat:@"v1 撤销失败 (HTTP %ld)", (long)statusCode];
        NSError *apiErr = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:statusCode userInfo:@{NSLocalizedDescriptionKey: msg}];
        completionHandler(NO, apiErr);
    }];
    [dataTask resume];
}

#pragma mark - App IDs -

- (void)fetchAppIDsForTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session completionHandler:(void (^)(NSArray<ALTAppID *> * _Nullable, NSError * _Nullable))completionHandler
{
    NSURL *URL = [NSURL URLWithString:@"ios/listAppIds.action" relativeToURL:self.baseURL];
    
    [self sendRequestWithURL:URL additionalParameters:nil session:session team:team completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil)
        {
            completionHandler(nil, requestError);
            return;
        }
        
        NSNumber *availQty = [responseDictionary[@"availableQuantity"] isKindOfClass:[NSNumber class]] ? responseDictionary[@"availableQuantity"] : nil;
        NSNumber *maxQty = [responseDictionary[@"maxQuantity"] isKindOfClass:[NSNumber class]] ? responseDictionary[@"maxQuantity"] : nil;
        NSNumber *totalRec = [responseDictionary[@"totalRecords"] isKindOfClass:[NSNumber class]] ? responseDictionary[@"totalRecords"] : nil;
        if (availQty != nil) {
            self.lastAvailableAppIDQuantity = availQty;
        }
        if (maxQty != nil && [maxQty integerValue] > 0) {
            self.lastMaxAppIDQuantity = maxQty;
        }

        NSMutableArray<NSString *> *idSummaryList = [NSMutableArray array];
        NSArray *rawAppIDs = [responseDictionary[@"appIds"] isKindOfClass:[NSArray class]] ? responseDictionary[@"appIds"] : @[];
        for (NSDictionary *dict in rawAppIDs) {
            if (![dict isKindOfClass:[NSDictionary class]]) continue;
            NSString *bid = [dict[@"identifier"] isKindOfClass:[NSString class]] ? dict[@"identifier"] : @"";
            NSString *aid = [dict[@"appIdId"] isKindOfClass:[NSString class]] ? dict[@"appIdId"] : @"";
            [idSummaryList addObject:[NSString stringWithFormat:@"%@(%@)", bid, aid]];
        }
        NSLog(@"[ALTAppleAPI] 📊 苹果真实周配额: 现存=%lu (totalRecords=%@), maxQuantity=%@, availableQuantity=%@, 明细=[%@]",
              (unsigned long)idSummaryList.count, totalRec, maxQty, availQty, [idSummaryList componentsJoinedByString:@", "]);

        NSError *error = nil;
        NSArray *appIDs = [self processResponse:responseDictionary parseHandler:^id _Nullable{
            NSArray *array = responseDictionary[@"appIds"];
            if (array == nil)
            {
                return nil;
            }
            
            NSMutableArray *appIDs = [NSMutableArray array];
            for (NSDictionary *dictionary in array)
            {
                ALTAppID *appID = [[ALTAppID alloc] initWithResponseDictionary:dictionary];
                if (appID == nil)
                {
                    return nil;
                }
                
                [appIDs addObject:appID];
            }
            return appIDs;
        } resultCodeHandler:nil error:&error];
        
        completionHandler(appIDs, error);
    }];
}

- (void)addAppIDWithName:(NSString *)name bundleIdentifier:(NSString *)bundleIdentifier team:(ALTTeam *)team session:(ALTAppleAPISession *)session
       completionHandler:(void (^)(ALTAppID *_Nullable appID, NSError *_Nullable error))completionHandler
{
    NSURL *URL = [NSURL URLWithString:@"ios/addAppId.action" relativeToURL:self.baseURL];
    
    NSMutableCharacterSet *allowedCharacters = [NSMutableCharacterSet alphanumericCharacterSet];
    [allowedCharacters formUnionWithCharacterSet:[NSCharacterSet whitespaceCharacterSet]];
    
    NSString *sanitizedName = [name stringByFoldingWithOptions:NSDiacriticInsensitiveSearch locale:nil];
    sanitizedName = [[sanitizedName componentsSeparatedByCharactersInSet:[allowedCharacters invertedSet]] componentsJoinedByString:@""];
    
    [self sendRequestWithURL:URL additionalParameters:@{@"identifier": bundleIdentifier, @"name": sanitizedName} session:session team:team completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil)
        {
            completionHandler(nil, requestError);
            return;
        }
        
        NSLog(@"[ALTAppleAPI] addAppId 原始响应: resultCode=%@, keys=%@, 原始数据: %@", responseDictionary[@"resultCode"], responseDictionary.allKeys, responseDictionary);
        
        NSError *error = nil;
        ALTAppID *appID = [self processResponse:responseDictionary parseHandler:^id _Nullable{
            NSDictionary *dictionary = responseDictionary[@"appId"];
            if (dictionary == nil)
            {
                return nil;
            }
            
            ALTAppID *appID = [[ALTAppID alloc] initWithResponseDictionary:dictionary];
            return appID;
        } resultCodeHandler:^NSError * _Nullable(NSInteger resultCode) {
            switch (resultCode)
            {
                case 35:
                    return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorInvalidAppIDName userInfo:nil];
                    
                case 9120:
                    return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorMaximumAppIDLimitReached userInfo:nil];
                    
                case 9401:
                    return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorBundleIdentifierUnavailable userInfo:nil];
                    
                case 9412:
                    return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorInvalidBundleIdentifier userInfo:nil];
                    
                default: return nil;
            }
        } error:&error];
        
        completionHandler(appID, error);
    }];
}

- (void)updateAppID:(ALTAppID *)appID team:(ALTTeam *)team session:(ALTAppleAPISession *)session completionHandler:(void (^)(ALTAppID * _Nullable, NSError * _Nullable))completionHandler
{
    NSURL *URL = [NSURL URLWithString:@"ios/updateAppId.action" relativeToURL:self.baseURL];
    
    NSMutableDictionary *parameters = [@{@"appIdId": appID.identifier} mutableCopy];
    
    for (ALTFeature feature in appID.features)
    {
        parameters[feature] = appID.features[feature];
    }
    
    [self sendRequestWithURL:URL additionalParameters:parameters
                     session:session team:team completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil)
        {
            completionHandler(nil, requestError);
            return;
        }
        
        NSError *error = nil;
        ALTAppID *appID = [self processResponse:responseDictionary parseHandler:^id _Nullable{
            NSDictionary *dictionary = responseDictionary[@"appId"];
            if (dictionary == nil)
            {
                return nil;
            }
            
            ALTAppID *appID = [[ALTAppID alloc] initWithResponseDictionary:dictionary];
            return appID;
        } resultCodeHandler:^NSError * _Nullable(NSInteger resultCode) {
            switch (resultCode)
            {
                case 35:
                    return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorInvalidAppIDName userInfo:nil];
                    
                case 9100:
                    return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorAppIDDoesNotExist userInfo:nil];
                    
                case 9412:
                    return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorInvalidBundleIdentifier userInfo:nil];
                    
                default: return nil;
            }
        } error:&error];
        
        completionHandler(appID, error);
    }];
}

- (void)enableCapability:(NSString *)capabilityType
                forAppID:(ALTAppID *)appID
                    team:(ALTTeam *)team
                 session:(ALTAppleAPISession *)session
       completionHandler:(void (^)(BOOL, NSError * _Nullable))completionHandler
{
    if (capabilityType.length == 0 || appID.identifier.length == 0 || team.identifier.length == 0) {
        NSError *err = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorInvalidParameters userInfo:@{NSLocalizedDescriptionKey: @"无效的 Capability / AppID / TeamID 参数"}];
        completionHandler(NO, err);
        return;
    }

    NSInteger routingInfo = (session.anisetteData.routingInfo != 0) ? session.anisetteData.routingInfo : 17106176;
    NSString *serial = (session.anisetteData.deviceSerialNumber.length > 0) ? session.anisetteData.deviceSerialNumber : @"0";

    // 对齐 GetMoreRam / StosSign (sendEditRequest + updateAppID)：
    // 1. 请求地址: PATCH https://developerservices2.apple.com/services/v1/bundleIds/<appID.identifier> (不带 ?clientId= 与 ?teamId=)
    // 2. 必须使用原生 HTTP PATCH 方法，绝不能用 POST + X-HTTP-Method-Override（否则报 405 Does not support 'POST'）
    // 3. teamId 与 seedId 放在 data.attributes 中，不能放顶层 urlEncodedQueryParams（否则报 422 Unrecognized field）
    NSMutableDictionary<NSString *, NSString *> *httpHeaders = [@{
        @"Content-Type": @"application/vnd.api+json",
        @"User-Agent": (self.customUserAgent.length > 0 ? self.customUserAgent : @"Xcode"),
        @"Accept": @"application/json, text/plain, */*",
        @"Accept-Language": @"en-us",
        @"X-Apple-App-Info": @"com.apple.gs.xcode.auth",
        @"X-Xcode-Version": @"27.0 (27A5218g)",
        @"X-Apple-I-Identity-Id": (session.dsid ? [NSString stringWithFormat:@"%@", session.dsid] : @""),
        @"X-Apple-GS-Token": (session.authToken ? [NSString stringWithFormat:@"%@", session.authToken] : @""),
        @"X-Apple-I-MD-M": (session.anisetteData.machineID ?: @""),
        @"X-Apple-I-MD": (session.anisetteData.oneTimePassword ?: @""),
        @"X-Apple-I-MD-LU": (session.anisetteData.localUserID ?: @""),
        @"X-Apple-I-MD-RINFO": [@(routingInfo) description],
        @"X-Mme-Device-Id": (session.anisetteData.deviceUniqueIdentifier ?: @""),
        @"X-MMe-Client-Info": (self.customClientInfo ?: session.anisetteData.deviceDescription),
        @"X-Apple-I-SRL-NO": serial,
        @"X-Apple-I-Client-Time": [self.dateFormatter stringFromDate:[NSDate date]],
        @"X-Apple-I-TimeZone": (session.anisetteData.timeZone.abbreviation ?: @"GMT")
    } mutableCopy];
    ALTSetPlatformLocaleHeader(httpHeaders, (self.customClientInfo ?: session.anisetteData.deviceDescription), session.anisetteData.locale.localeIdentifier);

    NSString *rawName = appID.name.length > 0 ? appID.name : @"App";
    NSString *sanitizedName = [rawName stringByFoldingWithOptions:NSDiacriticInsensitiveSearch locale:nil];
    NSMutableCharacterSet *allowedCharacters = [NSMutableCharacterSet alphanumericCharacterSet];
    [allowedCharacters formUnionWithCharacterSet:[NSCharacterSet whitespaceCharacterSet]];
    sanitizedName = [[sanitizedName componentsSeparatedByCharactersInSet:[allowedCharacters invertedSet]] componentsJoinedByString:@""];
    if (sanitizedName.length == 0) {
        sanitizedName = @"App";
    }

    // 若本次请求的是 EXTENDED_VIRTUAL_ADDRESSING，同时保留 INCREASED_MEMORY_LIMIT，防止二次 PATCH 覆盖前一次能力列表
    NSMutableArray<NSString *> *capIds = [NSMutableArray array];
    if ([capabilityType containsString:@","]) {
        // P1-B 合并补注册：capabilityType 为逗号分隔的多个能力 ID 时，按给定全集一次写入。
        // v1 PATCH 是整表替换语义，逐个 PATCH 会互相覆盖，故多能力必须合并为一次请求。
        for (NSString *part in [capabilityType componentsSeparatedByString:@","]) {
            NSString *trimmedPart = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (trimmedPart.length > 0 && ![capIds containsObject:trimmedPart]) {
                [capIds addObject:trimmedPart];
            }
        }
    } else if ([capabilityType isEqualToString:@"EXTENDED_VIRTUAL_ADDRESSING"]) {
        [capIds addObject:@"INCREASED_MEMORY_LIMIT"];
        [capIds addObject:capabilityType];
    } else {
        [capIds addObject:capabilityType];
    }

    NSMutableArray<NSDictionary *> *capabilitiesPayload = [NSMutableArray arrayWithCapacity:capIds.count];
    for (NSString *capId in capIds) {
        [capabilitiesPayload addObject:@{
            @"type": @"bundleIdCapabilities",
            @"attributes": @{
                @"enabled": @YES,
                @"settings": @[]
            },
            @"relationships": @{
                @"capability": @{
                    @"data": @{
                        @"type": @"capabilities",
                        @"id": capId
                    }
                }
            }
        }];
    }

    NSDictionary *payload = @{
        @"data": @{
            @"type": @"bundleIds",
            @"id": appID.identifier,
            @"attributes": @{
                @"identifier": (appID.bundleIdentifier ?: @""),
                @"teamId": team.identifier,
                @"seedId": team.identifier,
                @"bundleType": @"bundle",
                @"name": sanitizedName,
                @"hasExclusiveManagedCapabilities": @NO
            },
            @"relationships": @{
                @"bundleIdCapabilities": @{
                    @"data": capabilitiesPayload
                }
            }
        }
    };

    NSString *bundleIdPath = [NSString stringWithFormat:@"bundleIds/%@", appID.identifier];
    NSURL *URL = [NSURL URLWithString:bundleIdPath relativeToURL:self.servicesBaseURL];

    NSError *jsonError = nil;
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&jsonError];
    if (bodyData == nil) {
        completionHandler(NO, jsonError);
        return;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:URL];
    request.HTTPMethod = @"PATCH";
    request.HTTPBody = bodyData;
    [httpHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
        [request setValue:value forHTTPHeaderField:key];
    }];

    NSURLSessionDataTask *dataTask = [self.session dataTaskWithRequest:request completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
        if (error != nil) {
            completionHandler(NO, error);
            return;
        }
        NSInteger statusCode = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        NSString *rawText = data.length > 0 ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
        NSString *flatText = [[rawText stringByReplacingOccurrencesOfString:@"\r" withString:@" "] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        while ([flatText containsString:@"  "]) {
            flatText = [flatText stringByReplacingOccurrencesOfString:@"  " withString:@" "];
        }
        NSString *shortDetail = flatText.length > 360 ? [flatText substringToIndex:360] : flatText;
        NSLog(@"[ALTAppleAPI] v1-PATCH-bundleIds(%@ -> %@) HTTP=%ld resp=%@", capabilityType, appID.bundleIdentifier, (long)statusCode, shortDetail);

        if (statusCode == 200 || statusCode == 201) {
            completionHandler(YES, nil);
            return;
        }

        NSError *apiErr = [NSError errorWithDomain:ALTAppleAPIErrorDomain
                                              code:statusCode
                                          userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"v1-PATCH-bundleIds(%@) HTTP %ld: %@", capabilityType, (long)statusCode, shortDetail]}];
        completionHandler(NO, apiErr);
    }];
    [dataTask resume];
}

- (void)deleteAppID:(ALTAppID *)appID forTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session completionHandler:(void (^)(BOOL, NSError * _Nullable))completionHandler
{
    NSURL *URL = [NSURL URLWithString:@"ios/deleteAppId.action" relativeToURL:self.baseURL];
    
    [self sendRequestWithURL:URL additionalParameters:@{@"appIdId": appID.identifier} session:session team:team completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil)
        {
            completionHandler(NO, requestError);
            return;
        }
        
        NSError *error = nil;
        id value = [self processResponse:responseDictionary parseHandler:^id _Nullable{
            NSNumber *result = responseDictionary[@"resultCode"];
            return [result integerValue] == 0 ? result : nil;
        } resultCodeHandler:^NSError * _Nullable(NSInteger resultCode) {
            switch (resultCode)
            {
                case 9100:
                    return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorAppIDDoesNotExist userInfo:nil];
                    
                default: return nil;
            }
        } error:&error];
        
        completionHandler(value != nil, error);
    }];
}

#pragma mark - App Groups -

- (void)fetchAppGroupsForTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session completionHandler:(void (^)(NSArray<ALTAppGroup *> *_Nullable appIDs, NSError *_Nullable error))completionHandler
{
    NSURL *URL = [NSURL URLWithString:@"ios/listApplicationGroups.action" relativeToURL:self.baseURL];
    
    [self sendRequestWithURL:URL additionalParameters:nil session:session team:team completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil)
        {
            completionHandler(nil, requestError);
            return;
        }
        
        NSError *error = nil;
        NSArray *groups = [self processResponse:responseDictionary parseHandler:^id _Nullable{
            NSArray *array = responseDictionary[@"applicationGroupList"];
            if (array == nil)
            {
                return nil;
            }
            
            NSMutableArray *groups = [NSMutableArray array];
            for (NSDictionary *dictionary in array)
            {
                ALTAppGroup *group = [[ALTAppGroup alloc] initWithResponseDictionary:dictionary];
                if (group == nil)
                {
                    return nil;
                }
                
                [groups addObject:group];
            }
            return groups;
        } resultCodeHandler:nil error:&error];
        
        completionHandler(groups, error);
    }];
}

- (void)addAppGroupWithName:(NSString *)name groupIdentifier:(NSString *)groupIdentifier team:(ALTTeam *)team session:(ALTAppleAPISession *)session completionHandler:(void (^)(ALTAppGroup * _Nullable, NSError * _Nullable))completionHandler
{
    NSURL *URL = [NSURL URLWithString:@"ios/addApplicationGroup.action" relativeToURL:self.baseURL];
    
    [self sendRequestWithURL:URL additionalParameters:@{@"identifier": groupIdentifier, @"name": name} session:session team:team completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil)
        {
            completionHandler(nil, requestError);
            return;
        }
        
        NSError *error = nil;
        ALTAppGroup *group = [self processResponse:responseDictionary parseHandler:^id _Nullable{
            NSDictionary *dictionary = responseDictionary[@"applicationGroup"];
            if (dictionary == nil)
            {
                return nil;
            }
            
            ALTAppGroup *group = [[ALTAppGroup alloc] initWithResponseDictionary:dictionary];
            return group;
        } resultCodeHandler:^NSError * _Nullable(NSInteger resultCode) {
            switch (resultCode)
            {
                case 35:
                    // Doesn't distinguish between different validation failures via resultCode unfortunately.
                    return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorInvalidAppGroup userInfo:nil];
                    
                default: return nil;
            }
        } error:&error];
        
        completionHandler(group, error);
    }];
}

- (void)assignAppID:(ALTAppID *)appID toGroups:(NSArray<ALTAppGroup *> *)groups team:(ALTTeam *)team session:(ALTAppleAPISession *)session
  completionHandler:(void (^)(BOOL success, NSError *_Nullable error))completionHandler
{
    NSURL *URL = [NSURL URLWithString:@"ios/assignApplicationGroupToAppId.action" relativeToURL:self.baseURL];
    
    NSMutableArray *groupIDs = [NSMutableArray arrayWithCapacity:groups.count];
    for (ALTAppGroup *group in groups)
    {
        [groupIDs addObject:group.identifier];
    }
    
    [self sendRequestWithURL:URL additionalParameters:@{@"appIdId": appID.identifier, @"applicationGroups": groupIDs}
                     session:session team:team completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil)
        {
            completionHandler(NO, requestError);
            return;
        }
        
        NSError *error = nil;
        id value = [self processResponse:responseDictionary parseHandler:^id _Nullable{
            NSNumber *result = responseDictionary[@"resultCode"];
            return [result integerValue] == 0 ? result : nil;
        } resultCodeHandler:^NSError * _Nullable(NSInteger resultCode) {
            switch (resultCode)
            {
                case 9115:
                    return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorAppIDDoesNotExist userInfo:nil];
                    
                case 35:
                    return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorAppGroupDoesNotExist userInfo:nil];
                    
                default: return nil;
            }
        } error:&error];
        
        completionHandler(value != nil, error);
    }];
}

#pragma mark - Provisioning Profiles -

- (void)fetchProvisioningProfileForAppID:(ALTAppID *)appID team:(ALTTeam *)team session:(ALTAppleAPISession *)session completionHandler:(void (^)(ALTProvisioningProfile * _Nullable, NSError * _Nullable))completionHandler
{
    NSURL *URL = [NSURL URLWithString:@"ios/downloadTeamProvisioningProfile.action" relativeToURL:self.baseURL];
    
    [self sendRequestWithURL:URL additionalParameters:@{@"appIdId": appID.identifier} session:session team:team completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil)
        {
            completionHandler(nil, requestError);
            return;
        }
        
        NSError *error = nil;
        ALTProvisioningProfile *provisioningProfile = [self processResponse:responseDictionary parseHandler:^id _Nullable{
            NSDictionary *dictionary = responseDictionary[@"provisioningProfile"];
            if (dictionary == nil)
            {
                return nil;
            }
            
            ALTProvisioningProfile *provisioningProfile = [[ALTProvisioningProfile alloc] initWithResponseDictionary:dictionary];
            return provisioningProfile;
        } resultCodeHandler:^NSError * _Nullable(NSInteger resultCode) {
            switch (resultCode)
            {
                case 8201:
                    return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorAppIDDoesNotExist userInfo:nil];
                    
                default: return nil;
            }
        } error:&error];
        
        completionHandler(provisioningProfile, error);
    }];
}

- (void)deleteProvisioningProfile:(ALTProvisioningProfile *)provisioningProfile forTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session completionHandler:(void (^)(BOOL, NSError * _Nullable))completionHandler
{
    NSURL *URL = [NSURL URLWithString:@"ios/deleteProvisioningProfile.action" relativeToURL:self.baseURL];
    
    [self sendRequestWithURL:URL additionalParameters:@{@"provisioningProfileId": provisioningProfile.identifier,
                                                        @"teamId": team.identifier}
                     session:session team:team completionHandler:^(NSDictionary *responseDictionary, NSError *requestError) {
        if (responseDictionary == nil)
        {
            completionHandler(NO, requestError);
            return;
        }
        
        NSError *error = nil;
        id value = [self processResponse:responseDictionary parseHandler:^id _Nullable{
            NSNumber *result = responseDictionary[@"resultCode"];
            return [result integerValue] == 0 ? result : nil;
        } resultCodeHandler:^NSError * _Nullable(NSInteger resultCode) {
            switch (resultCode)
            {
                case 35:
                    return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorInvalidProvisioningProfileIdentifier userInfo:nil];
                    
                case 8101:
                    return [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorProvisioningProfileDoesNotExist userInfo:nil];
                    
                default: return nil;
            }
        } error:&error];
        
        completionHandler(value != nil, error);
    }];
}

#pragma mark - Requests -

- (void)sendRequestWithURL:(NSURL *)requestURL additionalParameters:(nullable NSDictionary *)additionalParameters session:(ALTAppleAPISession *)session team:(nullable ALTTeam *)team completionHandler:(void (^)(NSDictionary *responseDictionary, NSError *error))completionHandler
{
    NSMutableDictionary<NSString *, NSString *> *parameters = [@{
                                                                 @"clientId": ALTClientID,
                                                                 @"protocolVersion": ALTProtocolVersion,
                                                                 @"requestId": [[[NSUUID UUID] UUIDString] uppercaseString],
                                                                 } mutableCopy];
    
    if (team != nil)
    {
        parameters[@"teamId"] = team.identifier;
    }
    
    [additionalParameters enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
        parameters[key] = value;
    }];
    
    NSError *serializationError = nil;
    NSData *bodyData = [NSPropertyListSerialization dataWithPropertyList:parameters format:NSPropertyListXMLFormat_v1_0 options:0 error:&serializationError];
    if (bodyData == nil)
    {
        NSError *error = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorInvalidParameters userInfo:@{NSUnderlyingErrorKey: serializationError}];
        completionHandler(nil, error);
        return;
    }
    
    NSURL *URL = [NSURL URLWithString:[NSString stringWithFormat:@"%@?clientId=%@", requestURL.absoluteString, ALTClientID]];
    
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:URL];
    request.HTTPMethod = @"POST";
    request.HTTPBody = bodyData;
    
    NSInteger routingInfo = (session.anisetteData.routingInfo != 0) ? session.anisetteData.routingInfo : 17106176;
    NSString *serial = (session.anisetteData.deviceSerialNumber.length > 0) ? session.anisetteData.deviceSerialNumber : @"0";
    
    NSMutableDictionary<NSString *, NSString *> *httpHeaders = [@{
        @"Content-Type": @"text/x-xml-plist",
        @"User-Agent": (self.customUserAgent.length > 0 ? self.customUserAgent : @"Xcode"),
        @"Accept": @"text/x-xml-plist",
        @"Accept-Language": @"en-us",
        @"X-Apple-App-Info": @"com.apple.gs.xcode.auth",
        @"X-Xcode-Version": @"14.2 (14C18)",
        @"X-Apple-I-Identity-Id": (session.dsid ? [NSString stringWithFormat:@"%@", session.dsid] : @""),
        @"X-Apple-GS-Token": (session.authToken ? [NSString stringWithFormat:@"%@", session.authToken] : @""),
        @"X-Apple-I-MD-M": (session.anisetteData.machineID ?: @""),
        @"X-Apple-I-MD": (session.anisetteData.oneTimePassword ?: @""),
        @"X-Apple-I-MD-LU": (session.anisetteData.localUserID ?: @""),
        @"X-Apple-I-MD-RINFO": [@(routingInfo) description],
        @"X-Mme-Device-Id": (session.anisetteData.deviceUniqueIdentifier ?: @""),
        @"X-MMe-Client-Info": (self.customClientInfo ?: session.anisetteData.deviceDescription),
        @"X-Apple-I-SRL-NO": serial,
        @"X-Apple-I-Client-Time": [self.dateFormatter stringFromDate:[NSDate date]],
        @"X-Apple-I-TimeZone": (session.anisetteData.timeZone.abbreviation ?: @"CST")
    } mutableCopy];
    ALTSetPlatformLocaleHeader(httpHeaders, (self.customClientInfo ?: session.anisetteData.deviceDescription), session.anisetteData.locale.localeIdentifier);
    
    [httpHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
        [request setValue:value forHTTPHeaderField:key];
    }];
    
    NSURLSessionDataTask *dataTask = [self.session dataTaskWithRequest:request completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
        if (data == nil)
        {
            completionHandler(nil, error);
            return;
        }
        
        NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
        if (httpResponse.statusCode == 401)
        {
            NSError *authErr = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorIncorrectCredentials userInfo:@{NSLocalizedDescriptionKey: @"Apple 授权会话已过期，请重新登录 Apple ID"}];
            completionHandler(nil, authErr);
            return;
        }
        
        NSError *parseError = nil;
        NSDictionary *responseDictionary = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:&parseError];
        
        if (responseDictionary == nil)
        {
            NSString *bodyString = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            NSLog(@"[AltSign AppleAPI] HTTP %ld Bad Response: %@", (long)httpResponse.statusCode, bodyString);
            NSError *err = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"苹果开发者服务响应解析失败 (HTTP %ld)", (long)httpResponse.statusCode], NSUnderlyingErrorKey: parseError ?: [NSError errorWithDomain:NSURLErrorDomain code:httpResponse.statusCode userInfo:nil]}];
            completionHandler(nil, err);
            return;
        }
        
        completionHandler(responseDictionary, nil);
    }];
    
    [dataTask resume];
}

- (void)sendServicesRequest:(NSURLRequest *)originalRequest additionalParameters:(nullable NSDictionary *)additionalParameters session:(ALTAppleAPISession *)session team:(ALTTeam *)team completionHandler:(void (^)(NSDictionary *responseDictionary, NSError *error))completionHandler
{
    NSMutableURLRequest *request = [originalRequest mutableCopy];
    
    NSMutableArray<NSURLQueryItem *> *queryItems = [@[[NSURLQueryItem queryItemWithName:@"teamId" value:team.identifier]] mutableCopy];
    [additionalParameters enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
        [queryItems addObject:[NSURLQueryItem queryItemWithName:key value:value]];
    }];
    
    NSURLComponents *components = [[NSURLComponents alloc] init];
    components.queryItems = queryItems;
    
    NSString *queryString = components.query ?: @"";
    
    NSError *serializationError = nil;
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:@{@"urlEncodedQueryParams": queryString} options:0 error:&serializationError];
    if (bodyData == nil)
    {
        NSError *error = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorInvalidParameters userInfo:@{NSUnderlyingErrorKey: serializationError}];
        completionHandler(nil, error);
        return;
    }
        
    request.HTTPBody = bodyData;
    
    NSString *HTTPMethodOverride = request.HTTPMethod;
    request.HTTPMethod = @"POST";
    
    NSInteger routingInfo = (session.anisetteData.routingInfo != 0) ? session.anisetteData.routingInfo : 17106176;
    NSString *serial = (session.anisetteData.deviceSerialNumber.length > 0) ? session.anisetteData.deviceSerialNumber : @"0";
    
    NSMutableDictionary<NSString *, NSString *> *httpHeaders = [@{
        @"Content-Type": @"application/vnd.api+json",
        @"User-Agent": (self.customUserAgent.length > 0 ? self.customUserAgent : @"Xcode"),
        @"Accept": @"application/vnd.api+json",
        @"Accept-Language": @"en-us",
        @"X-Apple-App-Info": @"com.apple.gs.xcode.auth",
        @"X-Xcode-Version": @"14.2 (14C18)",
        @"X-HTTP-Method-Override": HTTPMethodOverride,
        @"X-Apple-I-Identity-Id": (session.dsid ? [NSString stringWithFormat:@"%@", session.dsid] : @""),
        @"X-Apple-GS-Token": (session.authToken ? [NSString stringWithFormat:@"%@", session.authToken] : @""),
        @"X-Apple-I-MD-M": (session.anisetteData.machineID ?: @""),
        @"X-Apple-I-MD": (session.anisetteData.oneTimePassword ?: @""),
        @"X-Apple-I-MD-LU": (session.anisetteData.localUserID ?: @""),
        @"X-Apple-I-MD-RINFO": [@(routingInfo) description],
        @"X-Mme-Device-Id": (session.anisetteData.deviceUniqueIdentifier ?: @""),
        @"X-MMe-Client-Info": (self.customClientInfo ?: session.anisetteData.deviceDescription),
        @"X-Apple-I-SRL-NO": serial,
        @"X-Apple-I-Client-Time": [self.dateFormatter stringFromDate:[NSDate date]],
        @"X-Apple-I-TimeZone": (session.anisetteData.timeZone.abbreviation ?: @"CST")
    } mutableCopy];
    ALTSetPlatformLocaleHeader(httpHeaders, (self.customClientInfo ?: session.anisetteData.deviceDescription), session.anisetteData.locale.localeIdentifier);
    
    [httpHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
        [request setValue:value forHTTPHeaderField:key];
    }];
    
    NSURLSessionDataTask *dataTask = [self.session dataTaskWithRequest:request completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
        if (data == nil)
        {
            completionHandler(nil, error);
            return;
        }
        
        NSDictionary *responseDictionary = nil;
        
        if (data.length == 0)
        {
            responseDictionary = @{};
        }
        else
        {
            NSError *parseError = nil;
            responseDictionary = [NSJSONSerialization JSONObjectWithData:data options:0 error:&parseError];
            
            if (responseDictionary == nil)
            {
                NSError *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:@{NSUnderlyingErrorKey: parseError}];
                completionHandler(nil, error);
                return;
            }
        }        
        
        completionHandler(responseDictionary, nil);
    }];
    
    [dataTask resume];
}

- (nullable id)processResponse:(NSDictionary *)responseDictionary
                         parseHandler:(id _Nullable (^_Nullable)(void))parseHandler
                    resultCodeHandler:(NSError *_Nullable (^_Nullable)(NSInteger resultCode))resultCodeHandler
                         error:(NSError **)error
{
    if (parseHandler != nil)
    {
        id value = parseHandler();
        if (value != nil)
        {
            return value;
        }
    }
    
    id result = responseDictionary[@"resultCode"];
    if (result == nil)
    {
        *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil];
        return nil;
    }
    
    NSInteger resultCode = [result integerValue]; // Works wether result is NSNumber or NSString.
    if (resultCode == 0)
    {
        return nil;
    }
    else
    {
        NSError *tempError = nil;
        if (resultCodeHandler)
        {
            tempError = resultCodeHandler(resultCode);
        }
        
        if (tempError == nil)
        {
            NSString *errorDescription = [responseDictionary objectForKey:@"userString"] ?: [responseDictionary objectForKey:@"resultString"];
            NSString *friendlyHint = nil;
            switch (resultCode) {
                case 1100:
                    friendlyHint = @"登录会话已过期 (1100)，请退出并重新登录 Apple ID。";
                    break;
                case 2001:
                case 2011:
                    friendlyHint = [NSString stringWithFormat:@"需先前往 developer.apple.com 登录并同意最新的《Apple 开发者协议》(%ld)。", (long)resultCode];
                    break;
                case 35:
                case 36:
                case 3018:
                    friendlyHint = [NSString stringWithFormat:@"设备 UDID 注册失败或已达免费账号设备数上限 (%ld)，请检查配对文件或更换 Apple ID。", (long)resultCode];
                    break;
                case 3250:
                case 7460:
                    friendlyHint = [NSString stringWithFormat:@"云端开发证书配额已满 (%ld：免费账号最多 2 张活跃证书)，请前往「容器 → 设置 → 云端证书」手动撤销旧证书后重试。", (long)resultCode];
                    break;
                case 3410:
                    friendlyHint = @"描述文件已失效或与当前开发证书不匹配 (3410)，请重新签发描述文件。";
                    break;
                case 7250:
                case 7252:
                    friendlyHint = [NSString stringWithFormat:@"当前 Apple ID 尚未激活免费开发者团队 (%ld)，请先在浏览器登录 developer.apple.com 同意条款。", (long)resultCode];
                    break;
                case 9120:
                case 9400:
                    friendlyHint = [NSString stringWithFormat:@"该 Bundle ID 已被其他开发者账号全局占用 (%ld)，请更换应用唯一标识符后重试。", (long)resultCode];
                    break;
                case 9401:
                case 9412:
                    friendlyHint = [NSString stringWithFormat:@"App ID 7 天注册配额已满 (%ld：免费账号每 7 天最多 10 个)，请等待旧 ID 过期释放或换用其他 Apple ID。", (long)resultCode];
                    break;
                case -20101:
                case -20209:
                    friendlyHint = [NSString stringWithFormat:@"Apple ID 账号密码错误或已被苹果安全锁定 (%ld)，请核对密码或前往 iforgot.apple.com 解锁。", (long)resultCode];
                    break;
                case -21669:
                    friendlyHint = @"双重认证 6 位验证码错误或已过期 (-21669)，请重新获取并输入最新验证码。";
                    break;
                case -20970:
                    friendlyHint = @"Apple 拒绝了此次登录 (-20970)：请先核对 Apple ID 邮箱是否拼写正确，或稍后重试。";
                    break;
                case -22406:
                case -22421:
                    friendlyHint = [NSString stringWithFormat:@"触发苹果登录安全风控或 Anisette 校验受阻 (%ld)，请切换 Anisette 节点、切换流量热点或静置 15 分钟后重试。", (long)resultCode];
                    break;
                case -22411:
                    friendlyHint = @"Apple ID 存在未同意的条款或当前设备特征未获授权 (-22411)，请先登录 appleid.apple.com 同意最新条款后重试。";
                    break;
                case -29004:
                case -80045:
                case -80046:
                    friendlyHint = [NSString stringWithFormat:@"Anisette 硬件指纹未授权或会话不同步 (%ld)，建议切换专用穿透节点并清理本地缓存后重试。", (long)resultCode];
                    break;
                default:
                    break;
            }
            NSString *localizedDescription = friendlyHint
                ? [NSString stringWithFormat:@"%@\n（原始返回: %@）", friendlyHint, errorDescription ?: @"无"]
                : [NSString stringWithFormat:@"%@ (%@)", errorDescription, @(resultCode)];
            
            NSMutableDictionary *userInfo = [NSMutableDictionary dictionary];
            userInfo[NSLocalizedDescriptionKey] = localizedDescription;
            tempError = [NSError errorWithDomain:ALTAppleAPIErrorDomain code:ALTAppleAPIErrorUnknown userInfo:userInfo];
        }
        
        *error = tempError;
        
        return nil;
    }
}

@end
