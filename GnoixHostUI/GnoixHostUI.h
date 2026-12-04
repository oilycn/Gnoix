//
//  GnoixHostUI.h
//  GnoixHostUI
//
//  Umbrella header for GnoixHostUI.framework (lazy-loaded host UI & business runtime).
//

#ifndef GnoixHostUI_h
#define GnoixHostUI_h

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

// Apple 官方 GrandSlam 认证与开发者 API
#import "ALTAppleAPI.h"
#import "ALTAppleAPI+Authentication.h"
#import "ALTAnisetteData.h"
#import "ALTAccount.h"
#import "ALTAppleAPISession.h"
#import "ALTTeam.h"
#import "ALTDevice.h"
#import "ALTAppID.h"
#import "ALTAppGroup.h"
#import "ALTProvisioningProfile.h"
#import "ALTCertificate.h"
#import "NSError+ALTErrors.h"

// SideStore 原生 Minimuxer 本地守护进程桥接

// 端内原生 Mach-O 代码签名桥接引擎
#import "ZSignBridge.h"

// SideInstaller 底层 C FFI 类型定义 (纯结构体与枚举，完全隔离动态库链接)
#import "AutoSign/Services/SideFFITypes.h"
// 基于 OpenSSL.framework 的原生 Lockdown 62078 双向 TLS 桥接
#import "AutoSign/Services/GnoixOpenSSLConnection.h"

// LiveContainer 容器 Mach-O 转换桥接与原生多任务场景投影
#import "LCMachOHelper.h"
#import "Container/Multitask/LCMultitaskSceneViewController.h"

// iOS 私有系统窗口全屏激活选项
@interface UISceneActivationRequestOptions (Private)
- (void)_setRequestFullscreen:(BOOL)arg1;
@end

// 万能流解压引擎 (支持 Gzip, XZ, Bzip2)
#import "GnoixDecompressor.h"

// 将宿主侧容器准备与 Scene 生命周期诊断写入 Documents/container_boot.log
void GnoixWriteContainerBootLog(NSString * _Nullable message);

// 宿主 UI 入口：由极简纯壳 main.m 在非客态模式下按需 dlopen 后调用
int GnoixHostMain(int argc, char * _Nullable argv[_Nullable]);

#endif /* GnoixHostUI_h */
