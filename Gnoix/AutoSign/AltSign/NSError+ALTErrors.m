//
//  NSError+ALTError.m
//  AltSign
//
//  Created by Riley Testut on 5/10/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

#import "NSError+ALTErrors.h"

NSErrorDomain const AltSignErrorDomain = @"com.rileytestut.AltSign";
NSErrorDomain const ALTAppleAPIErrorDomain = @"com.rileytestut.ALTAppleAPI";

@implementation NSError (ALTError)

+ (void)load
{
    [NSError setUserInfoValueProviderForDomain:AltSignErrorDomain provider:^id _Nullable(NSError * _Nonnull error, NSErrorUserInfoKey  _Nonnull userInfoKey) {
        if ([userInfoKey isEqualToString:NSLocalizedFailureReasonErrorKey])
        {
            return [error alt_localizedFailureReason];
        }
        
        return nil;
    }];
    
    [NSError setUserInfoValueProviderForDomain:ALTAppleAPIErrorDomain provider:^id _Nullable(NSError * _Nonnull error, NSErrorUserInfoKey  _Nonnull userInfoKey) {
        if ([userInfoKey isEqualToString:NSLocalizedDescriptionKey])
        {
            return [error alt_appleapi_localizedDescription];
        }
        
        return nil;
    }];
}

- (nullable NSString *)alt_localizedFailureReason
{
    switch ((ALTError)self.code)
    {
        case ALTErrorUnknown:
            return NSLocalizedString(@"签名过程中发生未知错误。", @"");
            
        case ALTErrorInvalidApp:
            return NSLocalizedString(@"应用包结构无效或已损坏，请重新下载 IPA。", @"");
            
        case ALTErrorMissingAppBundle:
            return NSLocalizedString(@"该 IPA 压缩包内未找到有效的 .app 应用本体。", @"");
            
        case ALTErrorMissingInfoPlist:
            return NSLocalizedString(@"应用缺少核心配置文件 Info.plist，无法签名。", @"");
            
        case ALTErrorMissingProvisioningProfile:
            return NSLocalizedString(@"未找到与当前应用匹配的描述文件 (Provisioning Profile)。", @"");
    }
    
    return nil;
}

- (nullable NSString *)alt_appleapi_localizedDescription
{
    switch ((ALTAppleAPIError)self.code)
    {
        case ALTAppleAPIErrorUnknown:
            return NSLocalizedString(@"Apple 开发者服务器返回未知错误，请稍后重试。", @"");
            
        case ALTAppleAPIErrorInvalidParameters:
            return NSLocalizedString(@"请求参数无效 (InvalidParameters)，请检查应用 Bundle ID 与账号状态。", @"");
            
        case ALTAppleAPIErrorIncorrectCredentials:
            return NSLocalizedString(@"Apple ID 账号或密码错误 (-20101)，请核对后重新输入。", @"");
            
        case ALTAppleAPIErrorNoTeams:
            return NSLocalizedString(@"当前 Apple ID 未关联任何开发团队，请先登录 developer.apple.com 同意条款。", @"");
            
        case ALTAppleAPIErrorAppSpecificPasswordRequired:
            return NSLocalizedString(@"当前账号需要「App 专用密码」，请前往 appleid.apple.com 生成后登录。", @"");
            
        case ALTAppleAPIErrorInvalidDeviceID:
            return NSLocalizedString(@"当前设备 UDID 格式无效，请重新导入正确的配对文件。", @"");
            
        case ALTAppleAPIErrorDeviceAlreadyRegistered:
            return NSLocalizedString(@"当前设备 UDID 已在您的开发团队中注册。", @"");
            
        case ALTAppleAPIErrorInvalidCertificateRequest:
            return NSLocalizedString(@"证书签发请求 (CSR) 无效或云端证书配额已满 (7460)，请在设置中撤销旧证书后重试。", @"");
            
        case ALTAppleAPIErrorCertificateDoesNotExist:
            return NSLocalizedString(@"云端开发团队中不存在该序列号的证书（可能已被其他工具吊销）。", @"");
            
        case ALTAppleAPIErrorInvalidAppIDName:
            return NSLocalizedString(@"应用名称包含苹果不支持的特殊字符，导致注册 App ID 失败。", @"");
            
        case ALTAppleAPIErrorInvalidBundleIdentifier:
            return NSLocalizedString(@"应用 Bundle ID 格式不符合苹果规范（仅支持字母、数字、点号和连字符）。", @"");
            
        case ALTAppleAPIErrorBundleIdentifierUnavailable:
            return NSLocalizedString(@"该 Bundle ID 已被其他开发者账号全局占用，请更换唯一标识后重试。", @"");
            
        case ALTAppleAPIErrorAppIDDoesNotExist:
            return NSLocalizedString(@"云端开发团队中未找到对应的 App ID 记录。", @"");
            
        case ALTAppleAPIErrorMaximumAppIDLimitReached:
            return NSLocalizedString(@"App ID 周配额已达上限（免费 Apple ID 每 7 天最多注册 10 个 App ID），请等待旧 ID 过期释放或换用其他 Apple ID。", @"");
            
        case ALTAppleAPIErrorInvalidAppGroup:
            return NSLocalizedString(@"App Group 标识符格式无效。", @"");
            
        case ALTAppleAPIErrorAppGroupDoesNotExist:
            return NSLocalizedString(@"云端不存在对应的 App Group 共享组。", @"");
            
        case ALTAppleAPIErrorInvalidProvisioningProfileIdentifier:
            return NSLocalizedString(@"描述文件标识符无效。", @"");
            
        case ALTAppleAPIErrorProvisioningProfileDoesNotExist:
            return NSLocalizedString(@"云端不存在对应的描述文件，请重新签发。", @"");
            
        case ALTAppleAPIErrorRequiresTwoFactorAuthentication:
            return NSLocalizedString(@"当前 Apple ID 需要进行双重认证 (2FA)，请在弹出的输入框中填写 6 位验证码。", @"");
            
        case ALTAppleAPIErrorIncorrectVerificationCode:
            return NSLocalizedString(@"双重认证验证码错误或已过期 (-21669)，请重新获取验证码。", @"");
            
        case ALTAppleAPIErrorAuthenticationHandshakeFailed:
            return NSLocalizedString(@"与 Apple 认证服务器握手失败，请切换 Anisette 节点或检查网络后重试。", @"");
    }
    
    return nil;
}

@end
