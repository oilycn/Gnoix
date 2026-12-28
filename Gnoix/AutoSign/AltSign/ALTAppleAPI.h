//
//  ALTAppleAPI.h
//  AltSign
//
//  Created by Riley Testut on 5/22/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

#import <Foundation/Foundation.h>

#import "ALTCapabilities.h"

@class ALTAppleAPISession;

@class ALTAccount;
@class ALTAnisetteData;
@class ALTTeam;
@class ALTDevice;
@class ALTCertificate;
@class ALTAppID;
@class ALTAppGroup;
@class ALTProvisioningProfile;

NS_ASSUME_NONNULL_BEGIN

@interface ALTAppleAPI : NSObject

@property (class, nonatomic, readonly) ALTAppleAPI *sharedAPI;

@property (nonatomic, strong, nullable) NSNumber *lastAvailableAppIDQuantity;
@property (nonatomic, strong, nullable) NSNumber *lastMaxAppIDQuantity;
@property (nonatomic, copy, nullable) NSString *customClientInfo;
@property (nonatomic, copy, nullable) NSString *customUserAgent;
@property (nonatomic, copy, nullable) void (^anisetteDataAsyncProvider)(void (^completionHandler)(ALTAnisetteData *_Nullable));

/// 清理认证会话 Cookie，避免切换/新增多账号时携带旧账号 Cookie 触发风控
- (void)clearAuthenticationCookies;

/* Teams */
- (void)fetchTeamsForAccount:(ALTAccount *)account session:(ALTAppleAPISession *)session
           completionHandler:(void (^)(NSArray<ALTTeam *> *_Nullable teams, NSError *_Nullable error))completionHandler;

/* Devices */
- (void)fetchDevicesForTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session
          completionHandler:(void (^)(NSArray<ALTDevice *> *_Nullable devices, NSError *_Nullable error))completionHandler;

- (void)registerDeviceWithName:(NSString *)name identifier:(NSString *)identifier team:(ALTTeam *)team session:(ALTAppleAPISession *)session
             completionHandler:(void (^)(ALTDevice *_Nullable device, NSError *_Nullable error))completionHandler
NS_SWIFT_NAME(registerDevice(name:identifier:team:session:completionHandler:));

/* Certificates */
- (void)fetchCertificatesForTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session
               completionHandler:(void (^)(NSArray<ALTCertificate *> *_Nullable certificates, NSError *_Nullable error))completionHandler;

- (void)addCertificateWithMachineName:(NSString *)name toTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session
                    completionHandler:(void (^)(ALTCertificate *_Nullable certificate, NSError *_Nullable error))completionHandler
NS_SWIFT_NAME(addCertificate(machineName:to:session:completionHandler:));

- (void)revokeCertificate:(ALTCertificate *)certificate forTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session
        completionHandler:(void (^)(BOOL success, NSError *_Nullable error))completionHandler
NS_SWIFT_NAME(revoke(_:for:session:completionHandler:));

/// 参考 BariStore：走开发者门户传统接口 ios/revokeDevelopmentCert.action，按 Apple 门户序列号精确撤销单张开发证书
- (void)revokeCertificateWithSerialNumber:(NSString *)serialNumber forTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session
        completionHandler:(void (^)(BOOL success, NSError *_Nullable error))completionHandler
NS_SWIFT_NAME(revokeCertificate(serialNumber:for:session:completionHandler:));

/// 通过 Apple Portal v1 接口 DELETE services/v1/certificates/<id> 撤销单张开发证书（校验 HTTP 状态码与 errors 字段）
- (void)revokeCertificateWithV1Identifier:(NSString *)certificateID forTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session
        completionHandler:(void (^)(BOOL success, NSError *_Nullable error))completionHandler
NS_SWIFT_NAME(revokeCertificate(v1Identifier:for:session:completionHandler:));

/* App IDs */
- (void)fetchAppIDsForTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session
         completionHandler:(void (^)(NSArray<ALTAppID *> *_Nullable appIDs, NSError *_Nullable error))completionHandler;

- (void)addAppIDWithName:(NSString *)name bundleIdentifier:(NSString *)bundleIdentifier team:(ALTTeam *)team session:(ALTAppleAPISession *)session
       completionHandler:(void (^)(ALTAppID *_Nullable appID, NSError *_Nullable error))completionHandler;

- (void)updateAppID:(ALTAppID *)appID team:(ALTTeam *)team session:(ALTAppleAPISession *)session
  completionHandler:(void (^)(ALTAppID * _Nullable appID, NSError * _Nullable error))completionHandler;

/// 通过 Apple Portal v1 JSON:API (services/v1/bundleIdCapabilities) 为指定 App ID 开启高级能力
/// （如 INCREASED_MEMORY_LIMIT、EXTENDED_VIRTUAL_ADDRESSING；旧版 ios/updateAppId.action 会静默忽略这些新能力）
/// 注意：v1 PATCH 为整表替换语义。capabilityType 也可传逗号分隔的多个能力 ID（如
/// "INCREASED_MEMORY_LIMIT,PUSH_NOTIFICATIONS"），此时按给定全集一次写入，用于多能力合并补注册（P1-B）。
- (void)enableCapability:(NSString *)capabilityType
                forAppID:(ALTAppID *)appID
                    team:(ALTTeam *)team
                 session:(ALTAppleAPISession *)session
       completionHandler:(void (^)(BOOL success, NSError *_Nullable error))completionHandler;

- (void)deleteAppID:(ALTAppID *)appID forTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session
  completionHandler:(void (^)(BOOL success, NSError *_Nullable error))completionHandler;

/* App Groups */
- (void)fetchAppGroupsForTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session
            completionHandler:(void (^)(NSArray<ALTAppGroup *> *_Nullable groups, NSError *_Nullable error))completionHandler;

- (void)addAppGroupWithName:(NSString *)name groupIdentifier:(NSString *)groupIdentifier team:(ALTTeam *)team session:(ALTAppleAPISession *)session
       completionHandler:(void (^)(ALTAppGroup *_Nullable group, NSError *_Nullable error))completionHandler;

- (void)assignAppID:(ALTAppID *)appID toGroups:(NSArray<ALTAppGroup *> *)groups team:(ALTTeam *)team session:(ALTAppleAPISession *)session
  completionHandler:(void (^)(BOOL success, NSError *_Nullable error))completionHandler;

/* Provisioning Profiles */
- (void)fetchProvisioningProfileForAppID:(ALTAppID *)appID team:(ALTTeam *)team session:(ALTAppleAPISession *)session
                       completionHandler:(void (^)(ALTProvisioningProfile *_Nullable provisioningProfile, NSError *_Nullable error))completionHandler;

- (void)deleteProvisioningProfile:(ALTProvisioningProfile *)provisioningProfile forTeam:(ALTTeam *)team session:(ALTAppleAPISession *)session
  completionHandler:(void (^)(BOOL success, NSError *_Nullable error))completionHandler;

/* Two-Factor Authentication (Trusted Device & SMS) */
- (void)fetchTrustedPhoneNumbersWithCompletionHandler:(void (^)(NSArray<NSDictionary<NSString *, id> *> *_Nullable phones, NSError *_Nullable error))completionHandler;
- (void)requestTwoFactorSMSForPhoneID:(NSInteger)phoneID
                                 mode:(NSString *)mode
                    completionHandler:(void (^)(BOOL success, NSError *_Nullable error))completionHandler;
- (void)resendTrustedDeviceTwoFactorCodeWithCompletionHandler:(void (^)(BOOL success, NSError *_Nullable error))completionHandler;

@end

NS_ASSUME_NONNULL_END
