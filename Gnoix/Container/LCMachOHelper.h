//
//  LCMachOHelper.h
//  Gnoix
//
//  LiveContainer 核心 Mach-O 头转换与动态库化工具
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 容器安装预检状态（针对主可执行文件）：加密与架构两类问题在安装早期明确拦截并给出人话提示
typedef NS_ENUM(NSInteger, LCContainerPreflightStatus) {
    LCContainerPreflightStatusOK = 0,
    LCContainerPreflightStatusEncrypted = 1,    // FairPlay 加密 (cryptid != 0)，需脱壳 IPA
    LCContainerPreflightStatusNoARM64Slice = 2, // 无 arm64 切片 (32 位应用)
};

@interface LCMachOHelper : NSObject

/// 将外部 App 的主可执行文件从 MH_EXECUTE 转换修改为 MH_DYLIB
+ (BOOL)patchExecutableForContainer:(NSString *)executablePath error:(NSError **)error;

/// 将已转换的容器应用主可执行文件还原为原生 MH_EXECUTE 独立可执行文件 (用于桌面原生直装)
+ (BOOL)restoreExecutableForNativeLaunch:(NSString *)executablePath error:(NSError **)error;

/// 扫描并清除 Mach-O 二进制中所有重复的 LC_RPATH 加载命令，防止 dyld 致命崩溃
+ (BOOL)repairAndDeduplicateMachORPaths:(NSString *)executablePath error:(NSError **)error;

/// 修复并优化 App Bundle 内所有 Frameworks 与可执行文件的 arm64e 切片
+ (void)fixupAppBundleSlices:(NSURL *)bundleURL;

/// 请求 SpringBoard 重新打开宿主并消费 LiveContainer 的 selected 状态
+ (void)relaunchHostApp;

/// 保存与获取宿主 App 真实的 NSBundle 与 Bundle Identifier（不受沙盒客态 overwriteMainNSBundle 污染）
+ (void)setHostRealBundle:(NSBundle *)bundle;
+ (nullable NSBundle *)hostRealBundle;
+ (NSString *)hostBundleIdentifier;

/// 获取宿主 App 真实未被客态沙盒重定向的 Documents 物理路径
+ (NSString *)realHostDocumentsDirectory;

/// 记录当前活动的 UIWindowScene 供子应用绑定
+ (void)setActiveWindowScene:(nullable id)scene;

/// 获取当前活动的 UIWindowScene
+ (nullable id)activeWindowScene;

/// 将所有未绑定 Scene 的 UIWindow 强制挂载到指定 Scene (支持遍历 UIApplication.windows 与 AppDelegate.window)
+ (void)bindAllDanglingWindowsToScene:(nullable id)scene;

/// 当前是否正在运行沙盒容器 Guest App
+ (BOOL)isContainerGuestRunning;

/// 设置沙盒容器 Guest App 运行状态
+ (void)setContainerGuestRunning:(BOOL)running;

/// 查找当前子应用创建的主要主 UIWindow
+ (nullable id)findPrimaryGuestWindow;

/// 校准客态主窗口几何布局，消除老版 Unity 等游戏在转屏后出现的画面挤压或错位
+ (void)reconcilePrimaryGuestWindowGeometry;

/// 专用于修复 iOS 18+ 微信/企业微信 QMUI 访问 _UINavigationBarVisualProviderModernIOSSwift.contentView 导致的 NSUnknownKeyException 闪退
+ (void)patchVisualProviderCompatibility;

/// 安装 Guest App 兼容性补丁（包含 iOS 18 Scene 生命周期适配、UIWindow 自动绑定与 UIKit 私有 KVC 防崩）
+ (void)installGuestCompatibilityHooks;

/// 安装 UIWindowScene 自动适配补丁，彻底解决子应用启动黑屏问题
+ (void)installWindowSceneFix;

/// 检测 Mach-O 二进制是否已经是 MH_DYLIB 动态库
+ (BOOL)isMachODylib:(NSString *)path;

/// 深度检测 Mach-O 二进制是否已经符合 LiveContainer 动态库规范 (包含 __PAGEZERO 4GB 冲突段重定向与 MH_DYLIB 标志)
/// 使用内核 F_CHECK_LV 校验指定可执行文件是否与当前宿主属于同一签名信任域。
/// 用于启动前判断：跨 Apple ID / 换证书 / 跨实例迁移后旧签名是否已失效（失效会 dlopen errno=1）。
/// 读取当前进程真实生效的 App Group 授权列表（entitlements）
+ (NSArray<NSString *> *)currentProcessAppGroups;

+ (BOOL)isCodeSignatureValidForCurrentTeamAtPath:(NSString *)executablePath
    NS_SWIFT_NAME(isCodeSignatureValid(forCurrentTeamAtPath:));

/// 客态主可执行文件是否已包含 TweakLoader 的 LC_LOAD_DYLIB
+ (BOOL)hasTweakLoaderLoadCommandInExecutable:(NSString *)executablePath;

/// 向客态主可执行文件注入 TweakLoader 的 LC_LOAD_DYLIB（对齐 LiveContainer LCPatchExecSlice doInject=true）
/// 返回值: 0 = 失败, 1 = 已存在无需修改, 2 = 本次成功注入（需要重新签名）
+ (NSInteger)injectTweakLoaderLoadCommandIntoExecutable:(NSString *)executablePath;

/// 向指定 Mach-O 主可执行文件注入动态库加载命令（LC_LOAD_DYLIB 或 LC_LOAD_WEAK_DYLIB）
/// 返回值: 0 = 失败, 1 = 已存在无需修改, 2 = 本次成功注入（需要重新签名）
+ (NSInteger)injectDylibLoadCommand:(NSString *)dylibLoadPath
                     intoExecutable:(NSString *)executablePath
                               weak:(BOOL)isWeak;

/// 将客态主可执行文件中已注入的 TweakLoader 强依赖降级为弱依赖 (LC_LOAD_WEAK_DYLIB)，
/// 供无插件的单任务客态（如 YouTube/酷安）移除静态 TweakLoader 时避免 dyld 报库缺失。
/// 返回 YES 表示本次实际修改了二进制（需要重新签名）。
+ (BOOL)weakenTweakLoaderLoadCommandInExecutable:(NSString *)executablePath;

/// 停用（中性化）客态主可执行文件中的 TweakLoader 静态加载命令，不删除槽位，
/// 后续启用插件时 injectTweakLoaderLoadCommandIntoExecutable: 可原地恢复。
/// 返回 YES 表示本次实际修改了二进制（需要重新签名）。
+ (BOOL)neutralizeTweakLoaderLoadCommandInExecutable:(NSString *)executablePath;

/// 读取主可执行文件中所有 LC_LOAD_DYLIB / LC_LOAD_WEAK_DYLIB 引用的动态库路径
+ (NSArray<NSString *> *)loadedDylibPathsInExecutable:(NSString *)executablePath;

/// 将主可执行文件中指定动态库文件名（如 uYou.dylib）的 LC_LOAD_DYLIB 强依赖降级为 LC_LOAD_WEAK_DYLIB，
/// 以便安全禁用应用内置插件而不触发 dyld 缺库闪退。返回 YES 表示实际修改了 Mach-O 头。
+ (BOOL)weakenDylibLoadCommand:(NSString *)dylibFileName inExecutable:(NSString *)executablePath;

/// 自动修补越狱插件 dylib 中硬编码的 CydiaSubstrate / /var/jb/Library/Frameworks 等越狱路径，
/// 改写为沙盒可解析的 @rpath/CydiaSubstrate.framework/CydiaSubstrate 或 @loader_path/ 相对路径。
+ (BOOL)patchTweakDylibAtPath:(NSString *)dylibPath;

+ (BOOL)isMachOProperlyPatchedDylib:(NSString *)path;

/// 检测官方 LiveContainer 在 iOS 27 上用于兼容的 chained-fixups 段数不匹配或 LC_SYMTAB 字符串池未 8 字节对齐。
+ (BOOL)hasChainedFixupsSegmentCountMismatch:(NSString *)path;

/// 读取客态可执行文件原始构建 SDK 版本（LC_BUILD_VERSION.sdk / LC_VERSION_MIN_IPHONEOS.version），
/// 对齐官方 LiveContainer 的 LCAppInfo.spoofSDKVersion 自动探测逻辑。
+ (uint32_t)guestSDKVersionForExecutable:(NSString *)path;

/// 检测指定路径文件是否为 Mach-O 二进制文件
+ (BOOL)isMachOFile:(NSString *)path;

/// 改变 Mach-O 二进制的 UUID，彻底清除 iOS 内核对旧 Mach-O 代码签名验证状态的缓存污染
+ (BOOL)changeMachOUUID:(NSString *)filePath error:(NSError **)error;

/// 强制替换文件 inode，彻底清除 iOS 内核 vnode 对旧代码签名校验状态 (errno=1) 的缓存污染
+ (void)refreshFileInode:(NSString *)filePath;

/// 调用 iOS 内核 (fcntl F_CHECK_LV) 权威检验 Mach-O 代码签名对当前宿主进程是否合法有效 (对齐 LiveContainer 官方 checkCodeSignature)
+ (BOOL)checkCodeSignature:(NSString *)filePath;

/// 记录当前选中的 Guest App 目录，供 Scene 配置与资源定位使用
+ (void)setCurrentGuestAppPath:(nullable NSString *)path;

/// 获取当前选中的 Guest App 目录
+ (nullable NSString *)currentGuestAppPath;

/// 获取当前客态应用在 Info.plist 中声明的 UISceneDelegateClassName（如存在，专供 YouTube 等现代客态使用）
+ (nullable NSString *)currentGuestSceneDelegateClassName;

/// 递归检查并赋予 App Bundle 内所有 Mach-O 和 Framework 动态库 0755 执行权限，彻底解决权限闪退
+ (void)ensureExecutablePermissionsForBundle:(NSURL *)bundleURL;

/// 真实检测当前进程是否已具备 JIT 编译执行权限 (测试能否分配 VM_PROT_READ|VM_PROT_WRITE|VM_PROT_EXECUTE)
+ (BOOL)isJITEnabled;

/// 检测 .app 包内 Mach-O 是否硬依赖 roothide / 越狱环境专属动态库 (如 @loader_path/.jbroot/usr/lib/libroothide.dylib)
+ (NSArray<NSString *> *)unsupportedJailbreakDependenciesInBundle:(NSString *)bundlePath;

/// 读取主可执行文件的切片与加密信息做容器安装预检（解析失败 / 非 Mach-O 时返回 OK，不在此拦截，交由后续环节报错）
+ (LCContainerPreflightStatus)containerPreflightStatusForExecutable:(NSString *)executablePath;

/// 深度提取沙盒或外部 App 的图标 (综合 LiveContainer / IconServices / Assets.car / Info.plist 多级深度兜底)
+ (nullable UIImage *)extractAppIconForBundleURL:(NSURL *)bundleURL;
+ (nullable UIImage *)extractAppIconForBundleURL:(NSURL *)bundleURL preferredStyle:(NSInteger)style hasBorder:(BOOL)hasBorder;
+ (void)invalidateAppIconCacheForBundleURL:(nullable NSURL *)bundleURL;

/// 写入容器启动交接凭据：同时覆盖宿主标准 defaults、LiveContainer 的 lcUserDefaults/lcSharedDefaults、
/// App Group 套件，以及「真实宿主 Documents」里的 next_launch_container.plist。
/// 在客态进程中切换应用时必须走这里：客态的沙盒重定向会让 UserDefaults.standard / documentDirectory
/// 写到客态自己的域，冷启动的宿主读不到新目标，表现为「点第二个快捷方式还是打开第一个应用」。
+ (void)writeLaunchHandoffToHost:(NSString *)folderName
                        dataUUID:(NSString *)dataUUID
                       requestID:(NSString *)requestID
                       timestamp:(NSTimeInterval)timestamp
                 needInternalJIT:(BOOL)needInternalJIT
                       ignoreJIT:(BOOL)ignoreJIT;

@end

NS_ASSUME_NONNULL_END
