//
//  ALTAppleAPI+Authentication.h
//  AltSign
//
//  Created by Riley Testut on 11/16/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@class ALTAppleAPISession;

#import "ALTAppleAPI.h"
#import "ALTAccount.h"
#import "ALTAnisetteData.h"
#import "ALTAppleAPISession.h"
#import "NSError+ALTErrors.h"

NS_ASSUME_NONNULL_BEGIN

@interface ALTAppleAPI (Authentication)

- (void)authenticateWithAppleID:(NSString *)appleID
                       password:(NSString *)password
                   anisetteData:(ALTAnisetteData *)anisetteData
              verificationHandler:(nullable void (^)(void (^completionHandler)(NSString *_Nullable verificationCode)))verificationHandler
              completionHandler:(void (^)(ALTAccount *_Nullable account, ALTAppleAPISession *_Nullable session, NSError *_Nullable error))completionHandler
NS_SWIFT_NAME(authenticate(appleID:password:anisetteData:verificationHandler:completionHandler:));

/// 基于持久化长效票据 (adsid + GsIdmsToken + sk + c) 免密静默刷新 com.apple.gs.xcode.auth App Token，
/// 无需重走 SRP 账号密码握手，不触发 2FA 与登录风控（对齐 SideStore / SideInstaller 原理）。
- (void)refreshAuthTokenWithDSID:(NSString *)adsid
                       idmsToken:(NSString *)idmsToken
                      sessionKey:(NSData *)sessionKey
                  identityCookie:(NSData *)identityCookie
                    anisetteData:(ALTAnisetteData *)anisetteData
               completionHandler:(void (^)(NSString *_Nullable authToken, NSError *_Nullable error))completionHandler
NS_SWIFT_NAME(refreshAuthToken(dsid:idmsToken:sessionKey:identityCookie:anisetteData:completionHandler:));

@end

NS_ASSUME_NONNULL_END
