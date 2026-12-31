import UIKit
import GnoixPluginKit
import SwiftUI
import Kingfisher
import UserNotifications

@objc(GnoixAppDelegate)
class AppDelegate: UIResponder, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        GnoixWriteContainerBootLog("AppDelegate.didFinishLaunching 开始")
        // 核心支持：若从冷启动快捷菜单启动，仅对“免建窗直达交接”类快捷项提前拦截；
        // 「一键续签」等需要宿主界面的快捷项必须放行正常初始化，交由 SceneDelegate 建窗完成后触发，避免冷启动黑屏。
        if let shortcutItem = launchOptions?[.shortcutItem] as? UIApplicationShortcutItem {
            if ContainerShortcutManager.shared.requiresHostInterface(shortcutItem) {
                NSLog("[AppDelegate] ⏳ 冷启动快捷项需要宿主 UI，交由 SceneDelegate 建窗后执行: %@", shortcutItem.localizedTitle)
            } else {
                NSLog("[AppDelegate] ⚡️ 冷启动 didFinishLaunchingWithOptions 优先拦截快捷项: %@", shortcutItem.localizedTitle)
                if ContainerShortcutManager.shared.handleShortcutItem(shortcutItem) {
                    return false
                }
            }
        }
        
        _ = LanguageManager.shared
        _ = SystemLogManager.shared
        _ = UITabBarController.enableBottomTabBarOnPad
        if #available(iOS 26.0, *) {
            // iOS 26+ 保持原生 Liquid Glass，不覆写 UINavigationBarAppearance，配合 scrollEdgeEffectStyle(.soft) 实现柔和渐进模糊
        } else {
            let std = UINavigationBarAppearance()
            std.configureWithDefaultBackground()
            std.shadowColor = .clear
            std.shadowImage = UIImage()
            UINavigationBar.appearance().standardAppearance = std
            UINavigationBar.appearance().compactAppearance = std

            let edge = UINavigationBarAppearance()
            edge.configureWithTransparentBackground()
            edge.shadowColor = .clear
            edge.shadowImage = UIImage()
            UINavigationBar.appearance().scrollEdgeAppearance = edge
        }
        UIApplication.enableMultitaskScreenInteractionTracking()
        UIApplication.setupSceneMultitaskingHooks()
        // 清理上一轮遗留的客态快照文件，并开始监听会话生命周期
        GnoixGuestSnapshotService.shared.prepare()
        UIPageViewController.enableSafePageRotation()
        ensureCookiesDirectoryExists()
        setupKingfisher()
        setupTabBarAppearance()
        // 绑定代理 VPN 插件桥接与纯回环兜底（未安装 ProxyVPNPlugin 时回环 VPN 仍可独立工作）
        GnoixProxyVPNRegistry.shared.onRefreshHostLoopbackStatus = {
            LoopbackVPNManager.shared.refreshStatus()
        }
        GnoixProxyVPNRegistry.shared.onReadVault = { purpose in
            GnoixVault.shared.read(purpose: purpose)
        }
        GnoixProxyVPNRegistry.shared.onStoreVault = { purpose, data in
            try GnoixVault.shared.store(purpose: purpose, data: data)
        }
        GnoixProxyVPNRegistry.shared.registerFallback(ProxyVPNLoopbackFallback.shared)
        _ = ProxyVPNExtensionManager.shared
        GnoixMCPRegistry.shared.hostBridge = GnoixMCPHostBridge.shared
        GnoixDeveloperServicesRegistry.shared.provider = GnoixDeveloperServicesBridge.shared
        // 仅设置代理，权限申请延后到首次进入前台后（见 applicationDidBecomeActive），避免与首帧渲染抢时间
        UNUserNotificationCenter.current().delegate = self
        
        // 确保从容器切回原生主界面时清除 ui 临时标志
        if let sel = UserDefaults.standard.string(forKey: UDKey.Container.selected), sel == "ui" {
            UserDefaults.standard.removeObject(forKey: UDKey.Container.selected)
            UserDefaults.standard.synchronize()
        }
        
        // 桌面图标角标在 applicationDidBecomeActive 里统一清零，启动阶段不再重复调用

        // 刷新 iOS 系统快捷指令元数据注册。
        // AppShortcutsProvider 编译在 GnoixHostUI.framework 内，构建阶段已把 framework 的
        // Metadata.appintents 同步到主包根目录，因此这里不再做存在性判断，避免误判后跳过注册，
        // 导致「快捷指令」列表里看不到 Gnoix。调用必须异步延后，iOS 16/17 启动期同步调用会卡启动屏。
        refreshAppShortcutRegistration(delay: 2.0)
        
        // 后台静默上报匿名日活心跳（仅每日 1 次随机匿名 UUID，供官网实时统计使用人数）
        GnoixUsageStatsService.shared.reportDailyActiveIfNeeded()

        // 若本地存在未完成的后台下载元数据，冷启动即唤醒下载管理器重新接管 URLSession 后台任务
        if MarketDownloadRegistry.hasPersistedMetadata() {
            _ = IPAMarketDownloadManager.shared
        }

        // 尽早注册 Widget 音乐控制命令桥，保证后台被 Widget 按钮唤起时也能直接控制播放；
        // 延后到首帧之后，避免与 SceneDelegate 建窗抢主线程（快照写盘与 Widget 刷新已在后台队列执行）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            GnoixWidgetSnapshotPublisher.shared.start()
        }

        GnoixWriteContainerBootLog("AppDelegate.didFinishLaunching 完成")
        return true
    }

    func application(_ application: UIApplication, performActionFor shortcutItem: UIApplicationShortcutItem, completionHandler: @escaping (Bool) -> Void) {
        let handled = ContainerShortcutManager.shared.handleShortcutItem(shortcutItem)
        completionHandler(handled)
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        if identifier == IPAMarketDownloadManager.backgroundSessionIdentifier {
            IPAMarketDownloadManager.shared.handleBackgroundSessionEvents(completionHandler: completionHandler)
        } else {
            completionHandler()
        }
    }

    /// 通知权限只需申请一次；延后到首次进入前台 1.5 秒，避免启动瞬间弹窗打断首屏
    private var didScheduleNotificationAuthorization = false

    func applicationDidBecomeActive(_ application: UIApplication) {
        AppDelegate.clearApplicationBadge()

        // 若进程跨天一直存活，冷启动心跳不会再触发；回到前台时补一次。
        // 服务内部有 lastPingDay 去重与 in-flight 合并，不会重复上报。
        GnoixUsageStatsService.shared.reportDailyActiveIfNeeded()

        // 首次回到前台时再补一次快捷指令注册刷新，覆盖「安装后直接覆盖升级但未冷启动」的情况
        if !didRefreshShortcutsOnActivation {
            didRefreshShortcutsOnActivation = true
            refreshAppShortcutRegistration(delay: 4.0)
        }

        guard !didScheduleNotificationAuthorization else { return }
        didScheduleNotificationAuthorization = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            let center = UNUserNotificationCenter.current()
            center.getNotificationSettings { settings in
                guard settings.authorizationStatus == .notDetermined else { return }
                center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
            }
        }
    }

    private var didRefreshShortcutsOnActivation = false

    /// 通知系统「快捷指令」刷新 Gnoix 的 App Shortcuts 索引。
    /// 必须异步延后执行：iOS 16/17 在启动期同步调用会死锁卡启动屏。
    private func refreshAppShortcutRegistration(delay: TimeInterval) {
        guard #available(iOS 16.0, *) else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            AutoSignShortcutsProvider.updateAppShortcutParameters()
        }
    }

    /// 确保 Library/Cookies 目录存在，消除 CFNetwork 访问 Cookies.binarycookies 时的 errno 2 错误
    private func ensureCookiesDirectoryExists() {
        if let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first {
            let cookiesDir = libraryURL.appendingPathComponent("Cookies")
            if !FileManager.default.fileExists(atPath: cookiesDir.path) {
                try? FileManager.default.createDirectory(at: cookiesDir, withIntermediateDirectories: true)
            }
        }
    }

    /// 清除应用桌面图标右上角的未读角标数字
    @objc public static func clearApplicationBadge() {
        DispatchQueue.main.async {
            if #available(iOS 16.0, *) {
                UNUserNotificationCenter.current().setBadgeCount(0) { error in
                    if let error = error {
                        NSLog("[Badge] 清除应用角标失败: %@", error.localizedDescription)
                    }
                }
            } else {
                UIApplication.shared.applicationIconBadgeNumber = 0
            }
        }
    }

    // MARK: UISceneSession Lifecycle

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }

    func application(_ application: UIApplication, didDiscardSceneSessions sceneSessions: Set<UISceneSession>) {
        Task { @MainActor in
            for sceneSession in sceneSessions {
                GnoixMultitaskManager.shared.handleNativeSceneDiscarded(forPersistentSceneIdentifier: sceneSession.persistentIdentifier)
            }
        }
    }

    private func setupTabBarAppearance() {
        let appearance = UITabBarAppearance()
        // 超薄毛玻璃半透明背景，通透自然，无任何色块分层
        appearance.configureWithDefaultBackground()
        appearance.backgroundEffect = UIBlurEffect(style: .systemUltraThinMaterial)
        appearance.backgroundColor = .clear
        
        // 彻底移除底栏发丝线
        appearance.shadowColor = nil
        appearance.shadowImage = UIImage()
        
        // 3. 图标与文字排版系统级美化 (恢复文字标签，排版标准匀称)
        let itemAppearance = UITabBarItemAppearance()
        
        let accentUIColor = UIColor(named: "AccentColor") ?? UIColor.systemBlue
        itemAppearance.normal.iconColor = UIColor.secondaryLabel
        itemAppearance.normal.titleTextAttributes = [
            .foregroundColor: UIColor.secondaryLabel,
            .font: UIFont.systemFont(ofSize: 10, weight: .medium)
        ]
        
        itemAppearance.selected.iconColor = accentUIColor
        itemAppearance.selected.titleTextAttributes = [
            .foregroundColor: accentUIColor,
            .font: UIFont.systemFont(ofSize: 10, weight: .semibold)
        ]
        
        appearance.stackedLayoutAppearance = itemAppearance
        appearance.inlineLayoutAppearance = itemAppearance
        appearance.compactInlineLayoutAppearance = itemAppearance
        
        UITabBar.appearance().standardAppearance = appearance
        if #available(iOS 15.0, *) {
            UITabBar.appearance().scrollEdgeAppearance = appearance
        }
    }

    private func setupKingfisher() {
        let cache = ImageCache.default
        cache.memoryStorage.config.totalCostLimit = 100 * 1024 * 1024
        cache.diskStorage.config.sizeLimit = 500 * 1024 * 1024

        let downloader = ImageDownloader.default
        downloader.downloadTimeout = 10.0
        downloader.authenticationChallengeResponder = PermissiveImageAuthenticationChallengeResponder.shared
        // 宿主不再挂入具体插件的 AES 图片解密处理器；影视插件在自身视图/注册器内按需处理。
    }

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        // 1. 优先满足模块声明的方向诉求（如视频模块全屏播放时锁横屏）
        //    外壳不 import 任何播放器，只通过方向仲裁器询问
        if let moduleMask = ShellOrientationArbiter.shared.resolvedOrientation(),
           moduleMask != .portrait {
            return moduleMask
        }
        // 2. 存在多任务活跃会话时，与 LiveContainer/单任务一致，优先遵循多任务覆盖层的方向策略（含全屏客态声明的方向掩码）
        let activeMultitaskSessions = GnoixMultitaskManager.shared.sessions.filter { !$0.isMinimized && !$0.isInPiP }
        if !activeMultitaskSessions.isEmpty {
            if GnoixMultitaskManager.shared.followSystemOrientation {
                if UIDevice.current.userInterfaceIdiom == .pad {
                    return .all
                }
                if let activeBounds = window?.windowScene?.coordinateSpace.bounds ?? window?.bounds,
                   min(activeBounds.width, activeBounds.height) >= 600 {
                    return .all
                }
                return .allButUpsideDown
            }
            if let multitaskMask = GnoixMultitaskOverlayController.shared.multitaskPreferredOrientationMask {
                return multitaskMask
            }
            if activeMultitaskSessions.contains(where: { $0.isMaximized }) {
                return GnoixMultitaskOverlayController.shared.supportedInterfaceOrientations
            }
        }
        if UIDevice.current.userInterfaceIdiom == .pad {
            return .all
        }
        // iPhone Duo 等折叠屏展开态（宽画布）支持四方向自由旋转，常规直板 iPhone 保持三方向
        if let activeBounds = window?.windowScene?.coordinateSpace.bounds ?? window?.bounds,
           min(activeBounds.width, activeBounds.height) >= 600 {
            return .all
        }
        if window?.traitCollection.horizontalSizeClass == .regular && window?.traitCollection.verticalSizeClass == .regular {
            return .all
        }
        return .allButUpsideDown
    }
    
    func application(_ app: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        if url.host == "livecontainer-relaunch" {
            NSLog("[GnoixContainer] AppDelegate 收到自启交接信号: %@", url.absoluteString)
            return true
        }
        if url.scheme?.lowercased() == "gnoix" && url.host?.lowercased() == "open-in-gnoix" {
            AutoSignManager.shared.handleURLScheme(url: url)
            return true
        }
        if GnoixContainerManager.shared.handleLaunchURL(url) {
            return true
        }
        AutoSignManager.shared.handleURLScheme(url: url)
        return true
    }
    
    func applicationDidReceiveMemoryWarning(_ application: UIApplication) {
        NSLog("[GnoixApp] ⚠️ 收到系统内存警告，正在主动释放内存图片与网络缓存...")
        ImageCache.default.clearMemoryCache()
        KingfisherManager.shared.cache.clearMemoryCache()
        URLCache.shared.removeAllCachedResponses()
        // 交由各模块自行释放缓存（外壳不直接调用模块实现）
        ShellMemoryPressureCenter.shared.broadcast()
        // 多任务场景：把已最小化且未开保活的客态主动挂起，降低被 jetsam 的概率
        GnoixMultitaskManager.shared.handleMemoryPressure()
    }
    
    // MARK: - UNUserNotificationCenterDelegate (确保应用在前台运行时也能弹出横幅通知与声音)
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        if #available(iOS 14.0, *) {
            completionHandler([.banner, .sound, .badge, .list])
        } else {
            completionHandler([.alert, .sound, .badge])
        }
    }
}

/// 强制 iPhone 上保持系统原生带箭头气泡 Popover 形态（不退化为全屏 Sheet）
private final class GnoixAlwaysPopoverDelegate: NSObject, UIPopoverPresentationControllerDelegate {
    static let shared = GnoixAlwaysPopoverDelegate()

    func adaptivePresentationStyle(for controller: UIPresentationController, traitCollection: UITraitCollection) -> UIModalPresentationStyle {
        .none
    }
}

/// 仅当当前已经停在第 1 个文件夹 Tab (`selectedIndex == 0`) 时拦截再次点击，
/// 避免与 TabView 正常切换冲突或造成双重弹窗
private final class GnoixFolderTabTapDelegate: NSObject, UIGestureRecognizerDelegate {
    static let shared = GnoixFolderTabTapDelegate()

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard ShellTabLayout.isOverflowFolderActive,
              let tabBar = gestureRecognizer.view as? UITabBar,
              let tbc = tabBar.delegate as? UITabBarController,
              tbc.selectedIndex == 0 else {
            return false
        }
        let loc = touch.location(in: tabBar)
        let hitRect = GnoixNativeFolderPresenter.firstTabHitRect(in: tabBar)
        return hitRect.contains(loc)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }
}

/// 统一从当前活跃窗口呈现原生文件夹菜单（原生 ActionSheet 菜单 / 原生带箭头 UIPopover）
@MainActor
enum GnoixNativeFolderPresenter {
    private static var lastPresentTime: TimeInterval = 0

    private static func keyWindowAndRootVC() -> (UIWindow, UIViewController)? {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first,
              let root = window.rootViewController else {
            return nil
        }
        return (window, root)
    }

    /// 获取可安全 present 的顶层 VC；若已有文件夹菜单/气泡正在显示或动画中，返回 nil 避免双重叠加报错
    private static func safePresenter() -> (UIWindow, UIViewController)? {
        let now = Date().timeIntervalSinceReferenceDate
        guard now - lastPresentTime > 0.35 else { return nil }
        guard let (window, root) = keyWindowAndRootVC() else { return nil }

        var top = root
        while let presented = top.presentedViewController {
            if presented is UIAlertController || presented is UIHostingController<PluginFolderNativePopoverView> {
                return nil
            }
            if presented.isBeingPresented || presented.isBeingDismissed {
                return nil
            }
            top = presented
        }
        guard !top.isBeingPresented && !top.isBeingDismissed && top.view.window != nil else {
            return nil
        }
        lastPresentTime = now
        return (window, top)
    }

    private static func findTabBar(in root: UIView) -> UITabBar? {
        if let tb = root as? UITabBar { return tb }
        for sub in root.subviews {
            if let found = findTabBar(in: sub) { return found }
        }
        return nil
    }

    /// 计算第 1 个 Tab 按钮在 tabBar 本地坐标系中的真实点击热区（精准适配 iOS 26/27 液态玻璃 / iPad / 横竖屏）
    static func firstTabHitRect(in tabBar: UITabBar) -> CGRect {
        let maxSingleWidth = max(tabBar.bounds.width * 0.55, 80)
        if let firstItem = tabBar.items?.first {
            let viewSel = NSSelectorFromString("view")
            if firstItem.responds(to: viewSel),
               let itemView = firstItem.perform(viewSel)?.takeUnretainedValue() as? UIView,
               itemView.window != nil {
                let r = itemView.convert(itemView.bounds, to: tabBar)
                if r.width >= 16 && r.width <= maxSingleWidth && r.height >= 16 {
                    return r
                }
            }
        }

        // 递归查找最左侧真实图标 ImageView（26x26 圆形 AppIcon），以它为中心生成热区
        func collect(_ view: UIView, depth: Int, out: inout [UIView]) {
            guard depth <= 8 else { return }
            for sub in view.subviews where !sub.isHidden && sub.alpha > 0.01 {
                out.append(sub)
                collect(sub, depth: depth + 1, out: &out)
            }
        }
        var subs: [UIView] = []
        collect(tabBar, depth: 0, out: &subs)
        var iconRects: [CGRect] = []
        for sub in subs {
            guard let iv = sub as? UIImageView, iv.image != nil else { continue }
            let r = iv.convert(iv.bounds, to: tabBar)
            if r.width >= 16 && r.width <= 44 && r.height >= 16 && r.height <= 44 {
                iconRects.append(r)
            }
        }
        iconRects.sort { $0.minX < $1.minX }
        if let firstIcon = iconRects.first {
            let hitW: CGFloat = 72
            return CGRect(
                x: max(0, firstIcon.midX - hitW / 2),
                y: 0,
                width: hitW,
                height: tabBar.bounds.height
            )
        }

        let count = max(tabBar.items?.count ?? 5, 1)
        let safeL = tabBar.safeAreaInsets.left
        let safeR = tabBar.safeAreaInsets.right
        let slotW = max((tabBar.bounds.width - safeL - safeR) / CGFloat(count), 48)
        return CGRect(x: safeL, y: 0, width: slotW, height: tabBar.bounds.height)
    }

    private static func firstTabSourceRect(in window: UIWindow) -> (view: UIView, rect: CGRect) {
        if let tabBar = findTabBar(in: window) {
            return (tabBar, firstTabHitRect(in: tabBar))
        }
        let safeL = max(window.safeAreaInsets.left, 16)
        let y = window.bounds.height - window.safeAreaInsets.bottom - 52
        return (window, CGRect(x: safeL, y: y, width: 64, height: 48))
    }

    /// 方案 1：系统原生菜单（UIAlertController ActionSheet，带图标与当前勾选态，iOS 26 自动液态玻璃）
    static func presentNativeMenu(items: [ShellTabLayout.FolderMenuItem], onSelect: @escaping (AppLaunchPage) -> Void) {
        guard !items.isEmpty, let (window, topVC) = safePresenter() else { return }
        let alert = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        for item in items {
            let action = UIAlertAction(title: item.title, style: .default) { _ in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onSelect(item.page)
            }
            if let img = UIImage(systemName: item.iconName) {
                action.setValue(img, forKey: "image")
            }
            if item.isSelected {
                action.setValue(true, forKey: "checked")
            }
            alert.addAction(action)
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))

        if let popover = alert.popoverPresentationController {
            let anchor = firstTabSourceRect(in: window)
            popover.sourceView = anchor.view
            popover.sourceRect = anchor.rect
            popover.permittedArrowDirections = .down
        }
        topVC.present(alert, animated: true)
    }

    /// 方案 3：系统原生带箭头气泡 Popover（iPhone 与 iPad 均保持原生气泡形态）
    static func presentNativePopover(items: [ShellTabLayout.FolderMenuItem], onSelect: @escaping (AppLaunchPage) -> Void) {
        guard !items.isEmpty, let (window, topVC) = safePresenter() else { return }
        var hostVC: UIHostingController<PluginFolderNativePopoverView>?
        let contentView = PluginFolderNativePopoverView(items: items) { page in
            hostVC?.dismiss(animated: true) {
                onSelect(page)
            }
        }
        let vc = UIHostingController(rootView: contentView)
        hostVC = vc
        vc.view.backgroundColor = .clear

        let cols = min(max(items.count, 2), 3)
        let rows = max(Int(ceil(Double(items.count) / Double(cols))), 1)
        let width = CGFloat(cols) * 76 + CGFloat(max(cols - 1, 0)) * 8 + 24
        let height = min(CGFloat(rows) * 68 + CGFloat(max(rows - 1, 0)) * 8 + 24, 280)
        vc.preferredContentSize = CGSize(width: width, height: height)
        vc.modalPresentationStyle = .popover

        if let popover = vc.popoverPresentationController {
            let anchor = firstTabSourceRect(in: window)
            popover.delegate = GnoixAlwaysPopoverDelegate.shared
            popover.sourceView = anchor.view
            popover.sourceRect = anchor.rect
            popover.permittedArrowDirections = .down
        }
        topVC.present(vc, animated: true)
    }
}

// MARK: - iPadOS 18+ 底部标签栏适配
extension UITabBarController {
    static let enableBottomTabBarOnPad: Void = {
        func safeSwizzle(_ originalSelector: Selector, _ swizzledSelector: Selector) {
            guard let originalMethod = class_getInstanceMethod(UITabBarController.self, originalSelector),
                  let swizzledMethod = class_getInstanceMethod(UITabBarController.self, swizzledSelector) else {
                return
            }
            let didAdd = class_addMethod(
                UITabBarController.self,
                originalSelector,
                method_getImplementation(swizzledMethod),
                method_getTypeEncoding(swizzledMethod)
            )
            if didAdd {
                class_replaceMethod(
                    UITabBarController.self,
                    swizzledSelector,
                    method_getImplementation(originalMethod),
                    method_getTypeEncoding(originalMethod)
                )
            } else {
                method_exchangeImplementations(originalMethod, swizzledMethod)
            }
        }

        safeSwizzle(#selector(viewDidLoad), #selector(gnoix_viewDidLoad))
        safeSwizzle(#selector(viewWillAppear(_:)), #selector(gnoix_viewWillAppear(_:)))
        safeSwizzle(#selector(UITabBarController.tabBar(_:didSelect:)), #selector(UITabBarController.gnoix_tabBar(_:didSelect:)))
    }()
    
    @objc private func gnoix_viewDidLoad() {
        gnoix_viewDidLoad()
        configureBottomTabBar()
        gnoix_installFolderTabTapInterceptorIfNeeded()
    }
    
    @objc private func gnoix_viewWillAppear(_ animated: Bool) {
        gnoix_viewWillAppear(animated)
        configureBottomTabBar()
        gnoix_installFolderTabTapInterceptorIfNeeded()
    }

    private func gnoix_installFolderTabTapInterceptorIfNeeded() {
        let alreadyInstalled = tabBar.gestureRecognizers?.contains(where: { $0.name == "GnoixFolderTabTap" }) ?? false
        guard !alreadyInstalled else { return }
        let tap = UITapGestureRecognizer(target: self, action: #selector(gnoix_handleFolderTabTapGesture(_:)))
        tap.name = "GnoixFolderTabTap"
        tap.cancelsTouchesInView = true
        tap.delaysTouchesBegan = false
        tap.delegate = GnoixFolderTabTapDelegate.shared
        tabBar.addGestureRecognizer(tap)
    }

    @objc private func gnoix_handleFolderTabTapGesture(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended, ShellTabLayout.isOverflowFolderActive else { return }
        NotificationCenter.default.post(name: NSNotification.Name("GnoixFolderTabTapped"), object: nil)
    }

    @objc private func gnoix_tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
        let wasAlreadyFirst = (selectedIndex == 0)
        gnoix_tabBar(tabBar, didSelect: item)
        if ShellTabLayout.isOverflowFolderActive,
           wasAlreadyFirst,
           let items = tabBar.items,
           items.firstIndex(of: item) == 0 {
            NotificationCenter.default.post(name: NSNotification.Name("GnoixFolderTabTapped"), object: nil)
        }
    }
    
    private func configureBottomTabBar() {
        if #available(iOS 18.0, *) {
            if UIDevice.current.userInterfaceIdiom == .pad {
                self.mode = .tabBar
            }
        }
    }
}

// MARK: - Kingfisher Permissive TLS & Certificate Trust
/// 允许图片下载时通过 Cloudflare Origin CA、代理工具及自签证书服务器，避免 -1202 阻断
final class PermissiveImageAuthenticationChallengeResponder: AuthenticationChallengeResponsible {
    static let shared = PermissiveImageAuthenticationChallengeResponder()
    
    func downloader(
        _ downloader: ImageDownloader,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        SecTrustSetPolicies(serverTrust, SecPolicyCreateBasicX509())
        return (.useCredential, URLCredential(trust: serverTrust))
    }

    func downloader(
        _ downloader: ImageDownloader,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        SecTrustSetPolicies(serverTrust, SecPolicyCreateBasicX509())
        return (.useCredential, URLCredential(trust: serverTrust))
    }
}

// MARK: - 原生多窗口 / 系统后台卡片支持 (对齐 LiveContainer 官方原生 Scene 调度机制)
extension UIApplication {
    private static var didSwizzleSceneMultitasking = false

    static func setupSceneMultitaskingHooks() {
        guard !didSwizzleSceneMultitasking else { return }
        didSwizzleSceneMultitasking = true

        // 对齐 LiveContainer 官方：Swizzle requestSceneSessionActivation 注入全屏激活选项，
        // 使支持多 Scene 的设备（iPad / 开启多窗口的设备）拉起独立全屏窗口卡片。
        // 注意：不强行 Swizzle supportsMultipleScenes，因为未修改 SpringBoard 的普通 iPhone
        // 即使强改客户端返回值也会被系统守护进程直接拒绝（Cannot request scene session activation）。
        let origRequestSel = #selector(UIApplication.requestSceneSessionActivation(_:userActivity:options:errorHandler:))
        let swizRequestSel = #selector(UIApplication.gnoix_hook_requestSceneSessionActivation(_:userActivity:options:errorHandler:))
        if let origM = class_getInstanceMethod(UIApplication.self, origRequestSel),
           let swizM = class_getInstanceMethod(UIApplication.self, swizRequestSel) {
            method_exchangeImplementations(origM, swizM)
            NSLog("[Multitask] ✅ 已成功挂载 requestSceneSessionActivation 全屏激活钩子 (supportsMultipleScenes=%d)", UIApplication.shared.supportsMultipleScenes ? 1 : 0)
        }
    }

    @objc private func gnoix_hook_requestSceneSessionActivation(
        _ sceneSession: UISceneSession?,
        userActivity: NSUserActivity?,
        options: UIScene.ActivationRequestOptions?,
        errorHandler: ((any Error) -> Void)? = nil
    ) {
        var newOptions = options
        if newOptions == nil {
            newOptions = UIScene.ActivationRequestOptions()
        }
        let keyWinBounds = self.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })?.bounds
        let shouldRequestFullscreen = (keyWinBounds == nil) || (UIScreen.main.bounds == keyWinBounds)
        newOptions?._setRequestFullscreen(shouldRequestFullscreen)
        self.gnoix_hook_requestSceneSessionActivation(sceneSession, userActivity: userActivity, options: newOptions, errorHandler: errorHandler)
    }
}
 
