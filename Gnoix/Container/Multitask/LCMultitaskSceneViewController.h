//
//  LCMultitaskSceneViewController.h
//  Gnoix
//
//  将 LiveProcess.appex 子进程生成的 FBScene 窗口无缝投射到 Gnoix 宿主容器窗口中
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class LCMultitaskSceneViewController;

@protocol LCMultitaskSceneDelegate <NSObject>
@optional
- (void)appSceneVC:(LCMultitaskSceneViewController *)vc didInitializeWithError:(nullable NSError *)error;
- (void)appSceneVCAppDidExit:(LCMultitaskSceneViewController *)vc;
- (void)appSceneVC:(LCMultitaskSceneViewController *)vc didRequestInterfaceOrientation:(UIInterfaceOrientation)orientation;
- (void)appSceneVCDidUpdateSystemAppearance:(LCMultitaskSceneViewController *)vc;
@end

@interface LCMultitaskSceneViewController : UIViewController

@property (nonatomic, copy, readonly) NSString *bundleId;
@property (nonatomic, copy, readonly) NSString *dataUUID;
@property (nonatomic, copy, readonly, nullable) NSString *sceneID;
@property (nonatomic, assign, readonly) int pid;
@property (nonatomic, assign, readonly) BOOL isAppRunning;
@property (nonatomic, assign, readonly) NSTimeInterval launchStartTime;
@property (nonatomic, assign) CGFloat scaleRatio;
@property (nonatomic, assign) BOOL isNativeWindow;
@property (nonatomic, assign) BOOL hideStatusBarInFullscreen;
@property (nonatomic, assign) BOOL isSuspendedToBackground;
@property (nonatomic, assign) BOOL keepAliveInBackground;
@property (nonatomic, assign) BOOL shouldIgnoreSceneUpdates;
@property (nonatomic, assign) BOOL shouldSkipDebounceOnce;
@property (nonatomic, assign, readonly) BOOL isLandscapeOnlyApp;
@property (nonatomic, strong, readonly) UIView *contentView;
@property (nonatomic, assign, readonly) UIInterfaceOrientation guestPreferredOrientation;
/// 是否被「其它子进程的视频全屏」临时锁定方向（避免一个子进程转屏带动所有子进程）
@property (nonatomic, assign, readonly) BOOL isPeerOrientationLocked;
/// 客态在 clientSettings 中实时声明支持的屏幕方向掩码（0 表示未声明）
@property (nonatomic, assign, readonly) UIInterfaceOrientationMask guestSupportedInterfaceOrientations;
/// 当前是否走 iOS 18+ 原生 _UISceneHostingController 托管管线
@property (nonatomic, assign, readonly) BOOL usesHostingControllerAPI;
/// RBSProcessMonitor 捕获到的最近一次子进程退出原因（如 Jetsam/OOM、信号崩溃、正常退出）
@property (nonatomic, copy, readonly, nullable) NSString *lastExitReason;

/// 其它子进程进入横屏全屏时：把当前会话锁定在它此刻的方向（通常是竖屏），不要跟随宿主旋转
- (void)lockOrientationForPeerSession;
/// 强制锁定竖屏（即使客态刚上报过横屏），用于新驱动子进程抢占横屏时
- (void)forceLockOrientationForPeerSession;
/// 明确锁定到竖屏（新建会话 / 从最小化恢复时使用）
- (void)lockOrientationToPortraitForPeerSession;
/// 其它子进程退出横屏全屏后解除锁定，恢复跟随宿主方向
- (void)unlockOrientationFromPeerSession;
@property (nonatomic, assign, readonly) BOOL guestIdleTimerDisabled;
@property (nonatomic, assign) BOOL guestStatusBarHidden;
@property (nonatomic, assign, readonly) UIStatusBarStyle guestStatusBarStyle;
@property (nonatomic, assign, readonly) BOOL guestHomeIndicatorAutoHidden;
@property (nonatomic, assign, readonly) UIRectEdge guestScreenEdgesDeferringSystemGestures;
@property (nonatomic, weak, nullable) id<LCMultitaskSceneDelegate> delegate;

/// 标记是否为用户主动关闭当前会话（为 YES 时清理子进程不当作异常秒退/崩溃）
@property (nonatomic, assign) BOOL isUserClosing;

/// 强制重置客态目标期望方向，并同步更新跨进程多任务控制记录
- (void)resetGuestPreferredOrientation:(UIInterfaceOrientation)orientation;

/// 用户在多任务侧边栏手动强制横屏：锁住客态方向，避免其自身竖屏上报把画面弹回竖屏
@property (nonatomic, assign, readonly) BOOL isManualLandscapeForced;
- (void)beginManualLandscapeForced:(UIInterfaceOrientation)orientation;
- (void)endManualLandscapeForced;

/// 汇总所有正在前台运行的多任务实例常亮请求并同步到宿主 UIApplication.sharedApplication.idleTimerDisabled
+ (void)refreshHostIdleTimerState;

/// 检查宿主当前 .app/PlugIns/LiveProcess.appex 是否存在且可用
+ (BOOL)isLiveProcessAvailable;

/// 获取当前嵌入式 LiveProcess.appex 的真实 Bundle Identifier
+ (nullable NSString *)liveProcessBundleIdentifier;

/// 获取多任务扩展环境的完整诊断参数（路径、BundleID、对齐状态、权限、描述文件等）
+ (NSDictionary<NSString *, id> *)liveProcessDiagnostics;

/// 签发跨进程安全作用域书签（0x800，失败时降级 minimal bookmark）
+ (nullable NSData *)createWorkerSecurityScopedBookmarkForURL:(NSURL *)url NS_SWIFT_NAME(createWorkerSecurityScopedBookmark(for:));

/// 启动无界面后台 LiveProcess Worker 子进程，同步等待最多 5 秒返回 PID（失败返回 0）
+ (int)spawnHeadlessWorkerExtensionWithUserInfo:(NSDictionary *)userInfo
                                  onTermination:(void (^_Nullable)(int pid))onTermination
                                   outExtension:(id _Nullable * _Nullable)outExtension
                                   outRequestID:(NSUUID * _Nullable * _Nullable)outRequestID
    NS_SWIFT_NAME(spawnHeadlessWorkerExtension(userInfo:onTermination:outExtension:outRequestID:));

/// 强制终止无界面后台 LiveProcess Worker 子进程
+ (void)killHeadlessWorkerExtension:(id)extension NS_SWIFT_NAME(killHeadlessWorkerExtension(_:));

/// 设置/清除接收顶部状态栏点击回顶事件的目标多任务控制器
+ (void)setActiveStatusBarTargetVC:(nullable LCMultitaskSceneViewController *)vc;
+ (nullable LCMultitaskSceneViewController *)activeStatusBarTargetVC;

/// 启动指定沙盒 App 的多任务子进程并准备场景投影
- (instancetype)initWithBundleId:(NSString *)bundleId
                        dataUUID:(NSString *)dataUUID
                      lcHomePath:(NSString *)lcHomePath
                   hostUrlScheme:(NSString *)hostUrlScheme
                        delegate:(nullable id<LCMultitaskSceneDelegate>)delegate;

/// 当前是否走 iOS 18+ _UISceneHostingController 托管通道
- (BOOL)usesHostingControllerAPI;

/// 根据当前视图 bounds 和 scaleRatio 刷新客态场景分辨率与安全区域
- (void)updateSceneFrame;
- (void)updateSceneFrameWithDebounce:(BOOL)debounce;

/// 转发系统状态栏点击动作（点击状态栏自动回到顶部）
- (void)handleStatusBarTapAction:(id)action;

/// 主动请求为当前场景刷新 FrontBoard 键盘焦点授权
- (void)requestKeyboardFocus;

/// 重置键盘焦点请求标记（会话重新获得焦点时调用，确保下次可重新授权一次）
- (void)resetKeyboardFocusRequestFlag;

/// 切换客态场景前后台状态（最小化或切换应用时可置为后台省电）
- (void)setSceneForeground:(BOOL)foreground;
/// 后台卡片切换器专用：保持 foreground=YES（不销毁画面帧缓冲，杜绝白屏），仅下发 AppSwitcher 去激活原因让应用暂停播放。
- (void)setSceneSwitcherDeactivated:(BOOL)deactivated;

/// 从系统画中画 (PiP) 恢复宿主视图层级并强制刷新渲染场景
- (void)restoreFromPictureInPicture;

/// 下发协同暂停/恢复信号，冻结/解冻客态子进程的 CADisplayLink 与音视频渲染
- (void)writeCooperativePauseState:(BOOL)paused;

/// 通过 UIOpenURLAction 向运行中的客态多任务场景转发 URL Scheme
- (void)openURLScheme:(NSString *)urlString;

/// 优雅终止 LiveProcess 子进程并清理 FBScene 与 Presenter 资源
- (void)terminate;

@end

NS_ASSUME_NONNULL_END
