//
//  GnoixMultitaskPluginBridge.swift
//  Gnoix
//
//  开放式多任务侧边栏插件桥接协议与可替换插件管理器：
//  - 默认加载内置 LCSwitcher.dylib 接管多任务与单开侧边栏
//  - 支持用户导入自定义开源 .dylib 侧边栏插件（自动使用当前免 JIT 证书签名）
//  - 向插件暴露稳定的 @objc(GnoixMultitaskBridge) 控制接口，无需私有 KVC 猜测
//

import Foundation
import UIKit
import Darwin

public extension Notification.Name {
    static let gnoixMultitaskSessionsDidChange = Notification.Name("GnoixMultitaskSessionsDidChange")
}

// MARK: - 开放给 LCSwitcher / 第三方开源侧边栏插件的宿主多任务桥接 API

@MainActor
@objc(GnoixMultitaskBridge)
public final class GnoixMultitaskBridge: NSObject {
    @objc public static let shared = GnoixMultitaskBridge()

    private override init() {
        super.init()
    }

    /// 当前是否有活跃的多任务会话
    @objc public var isActive: Bool {
        !GnoixMultitaskManager.shared.sessions.isEmpty
    }

    /// 当前焦点（最前可见）多任务会话的 dataUUID
    @objc public var focusedSessionUUID: String? {
        let mgr = GnoixMultitaskManager.shared
        if let fid = mgr.focusedSessionID,
           let s = mgr.sessions.first(where: { $0.id == fid && $0.isRunning && !$0.isMinimized && !$0.isInPiP }) {
            return s.id
        }
        return mgr.sessions.last(where: { $0.isRunning && !$0.isMinimized && !$0.isInPiP })?.id
    }

    /// 所有运行中多任务会话的 dataUUID 列表
    @objc public var runningSessionUUIDs: [String] {
        GnoixMultitaskManager.shared.sessions.filter { $0.isRunning }.map(\.id)
    }

    /// 宿主内后台卡片切换器是否正在展示
    @objc public var isTaskSwitcherPresented: Bool {
        GnoixMultitaskOverlayController.shared.isTaskSwitcherPresented
    }

    /// 打开宿主内后台卡片切换器（复用真实运行窗口，非截图）
    @objc public func presentTaskSwitcher() {
        GnoixMultitaskOverlayController.shared.presentTaskSwitcher()
    }

    /// 关闭宿主内后台卡片切换器
    @objc public func dismissTaskSwitcher() {
        GnoixMultitaskOverlayController.shared.dismissTaskSwitcher()
    }

    /// 切换后台卡片切换器
    @objc public func toggleTaskSwitcher() {
        let controller = GnoixMultitaskOverlayController.shared
        if controller.isTaskSwitcherPresented {
            controller.dismissTaskSwitcher()
        } else {
            controller.presentTaskSwitcher()
        }
    }

    /// 零磁盘 I/O 的已安装沙盒应用快照，供 LCSwitcher 宿主侧边栏即时渲染使用
    @objc public func cachedInstalledAppsSnapshot() -> NSArray {
        let containerMgr = GnoixContainerManager.shared
        let apps = ContainerDataProfileManager.shared.expandedDisplayApps(containerMgr.installedApps)
        let result: [NSDictionary] = apps.map { app in
            var dict: [String: Any] = [
                "name": app.name,
                "folderName": app.folderName,
                "bundleId": app.bundleId,
                "version": app.version,
                "dataUUID": app.dataUUID,
                "appPath": app.appURL.path,
                "isJITEnabled": NSNumber(value: app.isJITEnabled),
                "isPinned": NSNumber(value: containerMgr.isAppPinned(id: app.id.split(separator: "#").first.map(String.init) ?? app.id))
            ]
            if let icon = app.iconImage {
                dict["icon"] = icon
            }
            return dict as NSDictionary
        }
        return result as NSArray
    }

    /// 抓取会话当前画面，供卡片切换器做 iOS 后台式实时预览
    @objc(snapshotSessionWithDataUUID:)
    public func snapshotSession(dataUUID: String) -> UIImage? {
        guard let session = GnoixMultitaskManager.shared.sessions.first(where: { $0.id == dataUUID }),
              session.isRunning else { return nil }
        let sceneVC = session.sceneVC
        guard sceneVC.isViewLoaded else { return nil }
        let view = sceneVC.view!
        let size = view.bounds.size
        guard size.width > 8, size.height > 8 else { return nil }

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            let drew = view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: false)
            if !drew {
                view.layer.render(in: ctx.cgContext)
            }
        }
    }

    /// 当前焦点窗口是否处于全屏状态
    @objc public var isFocusedMaximized: Bool {
        guard let fid = focusedSessionUUID,
              let session = GnoixMultitaskManager.shared.sessions.first(where: { $0.id == fid }) else {
            return false
        }
        return session.isMaximized
    }

    /// 当前焦点窗口是否处于系统画中画状态
    @objc public var isFocusedInPiP: Bool {
        GnoixMultitaskManager.shared.activePiPSessionId != nil
    }

    /// 当前焦点窗口的画面缩放比例 (0.5 ~ 2.0)
    @objc public var focusedScaleRatio: CGFloat {
        guard let fid = focusedSessionUUID,
              let session = GnoixMultitaskManager.shared.sessions.first(where: { $0.id == fid }) else {
            return 1.0
        }
        return session.scaleRatio
    }

    /// 轻点应用图标：前台应用最小化、后台运行应用置顶、未运行应用以多任务启动
    @objc public func launchOrToggleApp(folderName: String, dataUUID: String) {
        let mgr = GnoixMultitaskManager.shared
        if let existing = mgr.sessions.first(where: { $0.id == dataUUID }) {
            if existing.isTerminatedInBackground || !existing.isRunning {
                mgr.restoreAndFocus(sessionID: existing.id)
            } else if existing.isInPiP {
                mgr.restoreAndFocus(sessionID: existing.id)
            } else if !existing.isMinimized && mgr.focusedSessionID == existing.id {
                mgr.setMinimized(true, for: existing.id)
            } else {
                mgr.restoreAndFocus(sessionID: existing.id)
            }
            return
        }

        let containerMgr = GnoixContainerManager.shared
        // dataUUID 精确匹配优先；installedApps 每 .app 只有一个条目（当前默认容器），
        // 非默认容器走 launchOrFocus 直接指定 dataUUID，不能用默认容器条目冒充。
        if let app = containerMgr.installedApps.first(where: { $0.folderName == folderName }) {
            if app.dataUUID == dataUUID || dataUUID.isEmpty {
                GnoixContainerService.shared.launchAppInMultitask(app)
            } else {
                mgr.launchOrFocus(app: app, dataUUID: dataUUID)
            }
        }
    }

    /// 长按应用图标：直接终止对应多任务子进程
    @objc public func terminateSession(dataUUID: String) {
        let mgr = GnoixMultitaskManager.shared
        if mgr.sessions.contains(where: { $0.id == dataUUID }) {
            mgr.terminateSession(dataUUID)
        }
    }

    /// 轻点主页：最小化所有多任务窗口返回 Gnoix 主页
    @objc public func minimizeAllSessions() {
        let mgr = GnoixMultitaskManager.shared
        for session in mgr.sessions where !session.isMinimized && !session.isInPiP {
            mgr.setMinimized(true, for: session.id)
        }
    }

    /// 长按主页：关闭全部运行中的多任务子进程
    @objc public func terminateAllSessions() {
        let mgr = GnoixMultitaskManager.shared
        let ids = mgr.sessions.map(\.id)
        for id in ids {
            mgr.terminateSession(id)
        }
    }

    /// 切换当前焦点窗口的全屏 / 悬浮窗形态
    @objc public func toggleFocusedFullscreen() {
        let mgr = GnoixMultitaskManager.shared
        guard let targetID = focusedSessionUUID ?? mgr.sessions.last?.id else { return }
        mgr.toggleMaximize(for: targetID)
    }

    /// 切换当前焦点窗口的系统画中画 (PiP)
    @objc public func toggleFocusedPiP() {
        let mgr = GnoixMultitaskManager.shared
        if let activePiP = mgr.activePiPSessionId {
            mgr.togglePiP(for: activePiP)
            return
        }
        guard let targetID = focusedSessionUUID ?? mgr.sessions.last?.id else { return }
        mgr.togglePiP(for: targetID)
    }

    /// 实时调整当前焦点窗口的缩放比例 (0.5 ~ 2.0)
    @objc public func setFocusedScale(_ scale: CGFloat) {
        let mgr = GnoixMultitaskManager.shared
        guard let targetID = focusedSessionUUID ?? mgr.sessions.last?.id else { return }
        mgr.setScale(scale, for: targetID)
    }

    /// 切换当前焦点窗口横竖屏比例
    @objc public func toggleFocusedOrientation() {
        let mgr = GnoixMultitaskManager.shared
        guard let targetID = focusedSessionUUID ?? mgr.sessions.last?.id else { return }
        mgr.toggleOrientation(for: targetID)
    }

    /// 当前焦点窗口是否处于横屏状态（供侧边栏插件刷新按钮高亮）
    @objc public var isFocusedLandscape: Bool {
        let mgr = GnoixMultitaskManager.shared
        guard let targetID = focusedSessionUUID,
              let session = mgr.sessions.first(where: {
                  $0.id == targetID && $0.isRunning && !$0.isTerminatedInBackground && !$0.isMinimized && !$0.isInPiP
              }) else {
            return false
        }
        return GnoixMultitaskOverlayController.shared.isLandscapeActive(for: session)
    }

    /// 侧边栏插件调用：手动强制切换当前焦点窗口横屏/竖屏（不依赖客态自己上报转屏）
    @objc public func toggleFocusedLandscape() {
        let mgr = GnoixMultitaskManager.shared
        guard let targetID = focusedSessionUUID ?? mgr.sessions.last(where: {
            $0.isRunning && !$0.isTerminatedInBackground && !$0.isMinimized && !$0.isInPiP
        })?.id else { return }
        mgr.toggleForcedLandscape(for: targetID)
        notifySessionsChanged()
    }

    /// 广播多任务会话状态变化，通知侧边栏插件即时刷新 UI
    public func notifySessionsChanged() {
        NotificationCenter.default.post(name: .gnoixMultitaskSessionsDidChange, object: self)
        NotificationCenter.default.post(name: Notification.Name("LCOrbitMultitaskConfigurationChanged"), object: nil)
    }
}

// MARK: - LCFloatingMenu / LCOrbit 宿主多任务原生窗口协议桥接

@MainActor
@objc(MultitaskWindowManager)
public final class GnoixOrbitMultitaskWindowManager: NSObject {
    @objc public static func orbitSupportsNativeTaskWindows() -> Bool {
        true
    }

    /// LCOrbit 自适应/原生窗口模式的任务列表来源。
    /// 缺少该方法时侧边栏会认为「没有任何运行的应用」，即使会话已经存在。
    @objc public static func orbitRunningTasks() -> NSArray {
        let mgr = GnoixMultitaskManager.shared
        let tasks: [NSDictionary] = mgr.sessions.compactMap { session in
            guard session.isRunning else { return nil }
            let isActive = (!session.isMinimized && !session.isInPiP && mgr.focusedSessionID == session.id)
            return [
                "token": session.id,
                "bundle": session.app.folderName,
                "container": session.app.dataUUID,
                "folder": session.app.appURL.path,
                "running": NSNumber(value: session.isRunning),
                "active": NSNumber(value: isActive)
            ] as NSDictionary
        }
        return tasks as NSArray
    }

    @objc(orbitTaskForBundleId:dataUUID:)
    public static func orbitTask(forBundleId bundleId: String, dataUUID: String) -> NSDictionary? {
        let mgr = GnoixMultitaskManager.shared
        guard let session = mgr.sessions.first(where: {
            ($0.app.folderName == bundleId || $0.app.bundleId == bundleId) &&
            (dataUUID.isEmpty || $0.id == dataUUID || $0.app.dataUUID == dataUUID)
        }) else {
            return nil
        }
        let isActive = (!session.isMinimized && !session.isInPiP && mgr.focusedSessionID == session.id)
        return [
            "running": NSNumber(value: session.isRunning),
            "active": NSNumber(value: isActive),
            "bundle": session.app.folderName,
            "container": session.app.dataUUID,
            "folder": session.app.appURL.path,
            "token": session.id
        ]
    }

    @objc(orbitActivateTaskWithBundleId:dataUUID:)
    public static func orbitActivateTask(withBundleId bundleId: String, dataUUID: String) -> Bool {
        let mgr = GnoixMultitaskManager.shared
        guard let session = mgr.sessions.first(where: {
            ($0.app.folderName == bundleId || $0.app.bundleId == bundleId) &&
            (dataUUID.isEmpty || $0.id == dataUUID || $0.app.dataUUID == dataUUID)
        }) else {
            return false
        }
        mgr.restoreAndFocus(sessionID: session.id)
        GnoixMultitaskBridge.shared.notifySessionsChanged()
        return true
    }

    @objc(orbitCloseTaskWithBundleId:dataUUID:)
    public static func orbitCloseTask(withBundleId bundleId: String, dataUUID: String) -> Bool {
        let mgr = GnoixMultitaskManager.shared
        guard let session = mgr.sessions.first(where: {
            ($0.app.folderName == bundleId || $0.app.bundleId == bundleId) &&
            (dataUUID.isEmpty || $0.id == dataUUID || $0.app.dataUUID == dataUUID)
        }) else {
            return false
        }
        mgr.terminateSession(session.id)
        GnoixMultitaskBridge.shared.notifySessionsChanged()
        return true
    }

    @objc public static func orbitShowHome() -> Bool {
        GnoixMultitaskBridge.shared.minimizeAllSessions()
        GnoixMultitaskBridge.shared.notifySessionsChanged()
        return true
    }

    @objc(orbitOpenAppWindowWithDisplayName:bundleId:dataUUID:completionHandler:)
    public static func orbitOpenAppWindow(
        withDisplayName displayName: String,
        bundleId: String,
        dataUUID: String,
        completionHandler: @escaping (NSNumber?, NSError?) -> Void
    ) {
        let containerMgr = GnoixContainerManager.shared
        guard let app = containerMgr.installedApps.first(where: {
            ($0.folderName == bundleId || $0.bundleId == bundleId) &&
            (dataUUID.isEmpty || $0.dataUUID == dataUUID)
        }) ?? containerMgr.installedApps.first(where: { $0.folderName == bundleId || $0.dataUUID == dataUUID }) else {
            let err = NSError(domain: "GnoixOrbitBridge", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到目标沙盒应用: \(displayName)"])
            DispatchQueue.main.async {
                completionHandler(nil, err)
            }
            return
        }
        GnoixContainerService.shared.launchAppInMultitask(app)
        GnoixMultitaskBridge.shared.notifySessionsChanged()
        DispatchQueue.main.async {
            completionHandler(NSNumber(value: getpid()), nil)
        }
    }
}

// MARK: - 可替换侧边栏插件管理器（默认内置 LCSwitcher.dylib，支持用户热替换开源 .dylib）

@MainActor
public final class GnoixSwitcherPluginManager: ObservableObject {
    public static let shared = GnoixSwitcherPluginManager()

    private static let customPluginNameKey = "GnoixSwitcherPlugin_CustomDisplayName"
    private static let usePluginSidebarKey = "GnoixSwitcherPlugin_UsePluginSidebar"
    /// 自定义侧边栏插件启动保护：dlopen 自定义插件前写入，成功运行 5 秒后清除。
    /// 若下次启动仍存在，说明上次加载 CustomSwitcher.dylib 期间闪退，自动隔离坏文件并回退内置 LCSwitcher。
    private static let customLoadAttemptKey = "GnoixSwitcherPlugin_CustomLoadAttemptInProgress"

    @Published public private(set) var isPluginLoadedInHost: Bool = false
    @Published public private(set) var activePluginDisplayName: String = "内置 LCSwitcher"
    @Published public private(set) var isUsingCustomPlugin: Bool = false
    @Published public private(set) var pendingRestartAfterSwap: Bool = false

    /// 默认启用插件化侧边栏（使用 LCSwitcher.dylib 或用户替换的开源插件）；关闭则回退 Gnoix 内置原生 Dock
    @Published public var usePluginSidebar: Bool {
        didSet {
            UserDefaults.standard.set(usePluginSidebar, forKey: Self.usePluginSidebarKey)
            if usePluginSidebar {
                loadHostSwitcherPluginIfNeeded()
            }
            GnoixMultitaskOverlayController.shared.refreshSidebarStyle()
            GnoixMultitaskBridge.shared.notifySessionsChanged()
        }
    }

    /// 当前多任务覆盖层是否应隐藏旧版内置 Dock 并完全交由侧边栏插件接管
    public var isPluginOwningMultitaskSidebar: Bool {
        usePluginSidebar && isPluginLoadedInHost
    }

    public var customPluginDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("SwitcherPlugin", isDirectory: true)
    }

    public var customPluginURL: URL {
        customPluginDirectory.appendingPathComponent("CustomSwitcher.dylib")
    }

    public var builtInPluginURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Frameworks/LCSwitcher.dylib")
    }

    private init() {
        let ud = UserDefaults.standard
        Self.quarantineCrashedCustomPluginIfNeeded(ud: ud)
        self.usePluginSidebar = ud.object(forKey: Self.usePluginSidebarKey) != nil
            ? ud.bool(forKey: Self.usePluginSidebarKey) : true
        refreshPluginMetadata()
    }

    /// 上次加载自定义侧边栏插件期间发生闪退：本次启动自动把坏插件改名备份，回退内置 LCSwitcher，避免无限闪退。
    private static func quarantineCrashedCustomPluginIfNeeded(ud: UserDefaults) {
        guard ud.bool(forKey: customLoadAttemptKey) else { return }
        ud.set(false, forKey: customLoadAttemptKey)
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("SwitcherPlugin", isDirectory: true)
        let customURL = dir.appendingPathComponent("CustomSwitcher.dylib")
        guard FileManager.default.fileExists(atPath: customURL.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let backup = dir.appendingPathComponent("CustomSwitcher.failed-\(stamp).dylib")
        do {
            try FileManager.default.moveItem(at: customURL, to: backup)
            ud.removeObject(forKey: customPluginNameKey)
            GnoixWriteContainerBootLog("🛡️ [SwitcherPlugin] 检测到上次启动加载 CustomSwitcher.dylib 闪退，已隔离为 \(backup.lastPathComponent)，本次自动回退内置 LCSwitcher")
            NSLog("[GnoixSwitcherPlugin] 🛡️ 已隔离导致闪退的自定义插件: %@", backup.path)
        } catch {
            NSLog("[GnoixSwitcherPlugin] ⚠️ 隔离崩溃自定义插件失败: %@", error.localizedDescription)
        }
    }

    private func scheduleClearCustomLoadAttemptIfNeeded() {
        let ud = UserDefaults.standard
        guard ud.bool(forKey: Self.customLoadAttemptKey) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
            ud.set(false, forKey: Self.customLoadAttemptKey)
        }
    }

    public func refreshPluginMetadata() {
        let fm = FileManager.default
        if fm.fileExists(atPath: customPluginURL.path) {
            isUsingCustomPlugin = true
            let savedName = UserDefaults.standard.string(forKey: Self.customPluginNameKey)
            activePluginDisplayName = (savedName?.isEmpty == false) ? savedName! : "CustomSwitcher.dylib"
        } else {
            isUsingCustomPlugin = false
            activePluginDisplayName = "内置 LCSwitcher"
        }
    }

    /// 为第三方侧边栏插件（如 LCFloatingMenu / LCOrbit）补齐宿主环境信号：
    /// LC_HOME_PATH、LiveContainerShared 以及 NSUserDefaults 宿主桥接方法。
    private func prepareOrbitHostEnvironmentIfNeeded() {
        let homePath = NSHomeDirectory()
        if getenv("LC_HOME_PATH") == nil {
            setenv("LC_HOME_PATH", homePath, 0)
        }
        let sharedFw = Bundle.main.bundleURL.appendingPathComponent("Frameworks/LiveContainerShared.framework/LiveContainerShared").path
        if NSClassFromString("LCSharedUtils") == nil && FileManager.default.fileExists(atPath: sharedFw) {
            _ = dlopen(sharedFw, RTLD_LAZY | RTLD_GLOBAL)
        }
        // 确保 NSUserDefaults 上 LCOrbitHost.isHostUI 所需的类方法在宿主模式下一定返回有效值
        // （LiveContainerShared 在宿主进程中已定义 lcMainBundle 但其全局变量未初始化会返回 nil，必须用 method_setImplementation 兜底）
        if let meta = object_getClass(UserDefaults.self) {
            let bindObjMethod: (String, @escaping @convention(block) (AnyObject) -> AnyObject?) -> Void = { name, block in
                let sel = NSSelectorFromString(name)
                let imp = imp_implementationWithBlock(block as Any)
                if let existing = class_getClassMethod(UserDefaults.self, sel) {
                    method_setImplementation(existing, imp)
                } else {
                    class_addMethod(meta, sel, imp, "@@:")
                }
            }
            let bindBoolMethod: (String, @escaping @convention(block) (AnyObject) -> Bool) -> Void = { name, block in
                let sel = NSSelectorFromString(name)
                let imp = imp_implementationWithBlock(block as Any)
                if let existing = class_getClassMethod(UserDefaults.self, sel) {
                    method_setImplementation(existing, imp)
                } else {
                    class_addMethod(meta, sel, imp, "B@:")
                }
            }
            bindObjMethod("lcMainBundle") { _ in Bundle.main }
            bindObjMethod("lcUserDefaults") { _ in UserDefaults.standard }
            bindObjMethod("lcSharedDefaults") { _ in UserDefaults.standard }
            bindObjMethod("lcAppGroupPath") { _ in
                FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path as NSString?
            }
            bindObjMethod("lcAppUrlScheme") { _ in "gnoix" as NSString }
            bindObjMethod("guestAppInfo") { _ in nil }
            bindBoolMethod("isLiveProcess") { _ in false }
            bindBoolMethod("isSideStore") { _ in false }
        }
        // 在已加载的 LCUtils 上直接挂钩多任务启动入口（避免定义重复 @objc(LCUtils) 类）
        if let lcUtilsCls = NSClassFromString("LCUtils"), let meta = object_getClass(lcUtilsCls) {
            let bundleIdSel = NSSelectorFromString("liveProcessBundleIdentifier")
            let bundleIdBlock: @convention(block) (AnyObject) -> NSString = { _ in
                let base = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
                return "\(base).gnoixprocess" as NSString
            }
            let bundleIdIMP = imp_implementationWithBlock(bundleIdBlock as Any)
            if let m = class_getClassMethod(lcUtilsCls, bundleIdSel) {
                method_setImplementation(m, bundleIdIMP)
            } else {
                class_addMethod(meta, bundleIdSel, bundleIdIMP, "@@:")
            }

            let launchSel = NSSelectorFromString("launchMultitaskGuestApp:completionHandler:")
            let launchBlock: @convention(block) (AnyObject, NSString, @escaping (NSNumber?, NSError?) -> Void) -> Void = { _, displayName, completion in
                let ud = UserDefaults.standard
                let selected = ud.string(forKey: "selected") ?? ""
                let containerUUID = ud.string(forKey: "selectedContainer") ?? ""
                ud.removeObject(forKey: "selected")
                ud.removeObject(forKey: "selectedContainer")
                Task { @MainActor in
                    GnoixOrbitMultitaskWindowManager.orbitOpenAppWindow(
                        withDisplayName: displayName as String,
                        bundleId: selected,
                        dataUUID: containerUUID,
                        completionHandler: completion
                    )
                }
            }
            let launchIMP = imp_implementationWithBlock(launchBlock as Any)
            if let m = class_getClassMethod(lcUtilsCls, launchSel) {
                method_setImplementation(m, launchIMP)
            } else {
                class_addMethod(meta, launchSel, launchIMP, "v@:@@?")
            }
        }
    }

    /// 启用 LCFloatingMenu / LCOrbit 宿主多任务模式并绑定 Gnoix 原生多任务窗口桥接
    private func configureOrbitMultitaskIfLoaded() {
        guard let orbitCls = NSClassFromString("LCOrbitMultitask") as? NSObject.Type else { return }

        // Gnoix 通过 @objc(MultitaskWindowManager) 提供原生任务窗口桥接，不需要 LiveContainer 内部
        // DecoratedAppSceneViewController / VirtualWindowsHostView；覆写 installHooksWithError: 直接返回 YES，
        // 避免 LCFloatingMenuModule 启动时将 fullscreenMultitask 置回 NO。
        let installHooksSel = NSSelectorFromString("installHooksWithError:")
        if let method = class_getClassMethod(orbitCls, installHooksSel) {
            let allowBlock: @convention(block) (AnyObject, UnsafeMutablePointer<NSError?>?) -> Bool = { _, _ in true }
            method_setImplementation(method, imp_implementationWithBlock(allowBlock as Any))
        }
        // 在自适应模式下强制走 Gnoix 原生任务窗口桥接（MultitaskWindowManager），
        // 避免切到 LiveContainer 专属的 ActiveLaunchCover / LCOrbitTaskSwitcher 导致启动遮罩卡死或后台列表为空。
        let usesNativeSel = NSSelectorFromString("usesNativeTaskWindows")
        if let method = class_getClassMethod(orbitCls, usesNativeSel) {
            let nativeBlock: @convention(block) (AnyObject) -> Bool = { cls in
                let adaptiveSel = NSSelectorFromString("usesAdaptiveSwitcher")
                guard cls.responds(to: adaptiveSel) else { return true }
                typealias BoolFn = @convention(c) (AnyObject, Selector) -> Bool
                let fn = unsafeBitCast(cls.method(for: adaptiveSel), to: BoolFn.self)
                return fn(cls, adaptiveSel)
            }
            method_setImplementation(method, imp_implementationWithBlock(nativeBlock as Any))
        }

        if let storageCls = NSClassFromString("LCOrbitStorage") as? NSObject.Type {
            let prefsSel = NSSelectorFromString("preferences")
            if storageCls.responds(to: prefsSel),
               let prefs = storageCls.perform(prefsSel)?.takeUnretainedValue() as? NSObject {
                let setBoolSel = NSSelectorFromString("setBool:forKey:")
                if prefs.responds(to: setBoolSel) {
                    typealias SetBoolFn = @convention(c) (AnyObject, Selector, Bool, NSString) -> Void
                    let fn = unsafeBitCast(prefs.method(for: setBoolSel), to: SetBoolFn.self)
                    fn(prefs, setBoolSel, true, "LCFloatingMenu.fullscreenMultitask")
                }
                let setIntSel = NSSelectorFromString("setInteger:forKey:")
                if prefs.responds(to: setIntSel) {
                    typealias SetIntFn = @convention(c) (AnyObject, Selector, Int, NSString) -> Void
                    let fn = unsafeBitCast(prefs.method(for: setIntSel), to: SetIntFn.self)
                    // 2 = adaptive switcher, 1 = native task windows (routes to MultitaskWindowManager)
                    fn(prefs, setIntSel, 2, "LCFloatingMenu.taskSwitcherMode")
                    fn(prefs, setIntSel, 1, "LCFloatingMenu.taskSwitcherPresentation")
                }
            }
        }
        NotificationCenter.default.post(name: Notification.Name("LCOrbitMultitaskConfigurationChanged"), object: orbitCls)

        // dlopen 发生在宿主已启动之后，主动触发一次 FMManager 挂载与活跃通知，确保悬浮球立即出现
        DispatchQueue.main.async {
            if let fmCls = NSClassFromString("FMManager") as? NSObject.Type {
                let sharedSel = NSSelectorFromString("shared")
                let installSel = NSSelectorFromString("installIfPossible")
                if fmCls.responds(to: sharedSel),
                   let mgr = fmCls.perform(sharedSel)?.takeUnretainedValue() as? NSObject,
                   mgr.responds(to: installSel) {
                    _ = mgr.perform(installSel)
                }
            }
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: UIApplication.shared)
        }
        NSLog("[GnoixContainer] ✅ 已激活 LCFloatingMenu/LCOrbit 宿主多任务原生窗口桥接")
    }

    /// 宿主启动或多任务激活时加载侧边栏插件（优先自定义 .dylib，失败自动回退内置 LCSwitcher.dylib）
    public func loadHostSwitcherPluginIfNeeded() {
        guard usePluginSidebar else {
            GnoixWriteContainerBootLog("[SwitcherPlugin] 跳过：插件化侧边栏开关为关闭，使用内置 Dock")
            return
        }
        guard !LCMachOHelper.isContainerGuestRunning() else {
            GnoixWriteContainerBootLog("[SwitcherPlugin] 跳过：当前处于客态进程，插件只能由宿主加载")
            return
        }
        if isPluginLoadedInHost {
            GnoixWriteContainerBootLog("[SwitcherPlugin] 跳过：宿主侧边栏插件已加载")
            return
        }

        if let existing = NSClassFromString("LCSwitcher") ?? NSClassFromString("LCOrbitMultitask") {
            isPluginLoadedInHost = true
            GnoixWriteContainerBootLog("[SwitcherPlugin] 宿主已存在插件类 \(existing)，直接标记为已加载")
            return
        }

        let fm = FileManager.default
        var candidates: [(url: URL, label: String)] = []
        if fm.fileExists(atPath: customPluginURL.path) {
            prepareOrbitHostEnvironmentIfNeeded()
            candidates.append((customPluginURL, "自定义插件(\(activePluginDisplayName))"))
        } else {
            GnoixWriteContainerBootLog("[SwitcherPlugin] 未发现自定义插件: \(customPluginURL.lastPathComponent)")
        }
        if fm.fileExists(atPath: builtInPluginURL.path) {
            candidates.append((builtInPluginURL, "内置 LCSwitcher"))
        } else {
            GnoixWriteContainerBootLog("[SwitcherPlugin] ❌ 内置插件不存在: \(builtInPluginURL.path)")
        }

        for candidate in candidates {
            let isCustomCandidate = candidate.url == customPluginURL
            GnoixWriteContainerBootLog("[SwitcherPlugin] 尝试加载 \(candidate.label): \(candidate.url.path)")
            if isCustomCandidate {
                // 先落盘“正在加载自定义插件”标记；若自定义 dylib constructor / 早期逻辑导致闪退，
                // 下次启动 init 会检测到该标记并自动隔离 CustomSwitcher.dylib，回退内置 LCSwitcher。
                UserDefaults.standard.set(true, forKey: Self.customLoadAttemptKey)
            }
            let handle = dlopen(candidate.url.path, RTLD_LAZY | RTLD_GLOBAL)
            if handle != nil {
                if isCustomCandidate {
                    if NSClassFromString("LCOrbitMultitask") != nil {
                        configureOrbitMultitaskIfLoaded()
                        isPluginLoadedInHost = true
                        GnoixWriteContainerBootLog("[SwitcherPlugin] ✅ 已在宿主加载 LCFloatingMenu 多任务插件: \(candidate.label)")
                        scheduleClearCustomLoadAttemptIfNeeded()
                        return
                    }
                    // 其他自定义插件若未提供 LCSwitcher 也未提供 LCOrbitMultitask，则回退加载内置 LCSwitcher
                    if NSClassFromString("LCSwitcher") == nil {
                        GnoixWriteContainerBootLog("[SwitcherPlugin] ℹ️ 自定义插件未提供宿主侧边栏 API，继续加载内置 LCSwitcher")
                        continue
                    }
                }
                isPluginLoadedInHost = true
                let hasSwitcherClass = NSClassFromString("LCSwitcher") != nil
                GnoixWriteContainerBootLog("[SwitcherPlugin] ✅ 已加载 \(candidate.label) (\(candidate.url.lastPathComponent))，LCSwitcher 类=\(hasSwitcherClass)")
                scheduleClearCustomLoadAttemptIfNeeded()
                return
            } else {
                let errStr = dlerror().map { String(cString: $0) } ?? "unknown"
                if isCustomCandidate {
                    UserDefaults.standard.set(false, forKey: Self.customLoadAttemptKey)
                }
                GnoixWriteContainerBootLog("[SwitcherPlugin] ⚠️ 加载 \(candidate.label) 失败: \(errStr)")
            }
        }
        scheduleClearCustomLoadAttemptIfNeeded()
        GnoixWriteContainerBootLog("[SwitcherPlugin] ❌ 没有可用的侧边栏插件，回退内置 Dock")
    }

    /// 导入并替换自定义开源侧边栏插件 (.dylib)，自动使用当前免 JIT 证书签名以通过 iOS 内核校验
    public func importCustomPlugin(from sourceURL: URL) async -> (success: Bool, message: String) {
        let fm = FileManager.default
        let fileName = sourceURL.lastPathComponent
        guard fileName.lowercased().hasSuffix(".dylib") else {
            return (false, "仅支持导入 .dylib 格式的侧边栏插件动态库")
        }

        do {
            try fm.createDirectory(at: customPluginDirectory, withIntermediateDirectories: true)
            let tempURL = customPluginDirectory.appendingPathComponent("tmp_\(UUID().uuidString).dylib")
            try? fm.removeItem(at: tempURL)
            try fm.copyItem(at: sourceURL, to: tempURL)

            guard LCMachOHelper.isMachOFile(tempURL.path) else {
                try? fm.removeItem(at: tempURL)
                return (false, "所选文件不是有效的 iOS Mach-O 动态库 (.dylib)")
            }

            // 若已有免 JIT 证书，自动对自定义 .dylib 签名，确保 iOS 非越狱环境下 dlopen 不会报 errno=1
            let ud = UserDefaults.standard
            if let p12Data = ud.data(forKey: UDKey.Container.certificateData), p12Data.count >= 500 {
                let kcPass = GnoixContainerManager.loadJITLessCertificatePassword()
                let certPass = kcPass.isEmpty ? (ud.string(forKey: UDKey.Container.certificatePassword) ?? "") : kcPass
                let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
                let provPath = GnoixContainerManager.shared.getEffectiveContainerProvisionPath()
                _ = try? ZSignBridge.signContainerMachOFiles(
                    customPluginDirectory.path,
                    p12Data: p12Data,
                    password: certPass,
                    provisionPath: provPath,
                    bundleId: hostBundleId
                )
            }

            if fm.fileExists(atPath: customPluginURL.path) {
                try? fm.removeItem(at: customPluginURL)
            }
            try fm.moveItem(at: tempURL, to: customPluginURL)
            chmod(customPluginURL.path, 0o755)

            UserDefaults.standard.set(fileName, forKey: Self.customPluginNameKey)
            refreshPluginMetadata()
            pendingRestartAfterSwap = true

            NSLog("[GnoixSwitcherPlugin] ✅ 已替换自定义侧边栏插件: %@", fileName)
            return (true, "🎉 已成功导入自定义侧边栏插件《\(fileName)》！\n\n完全退出并重新打开 Gnoix 后即可生效（同时接管多任务与单开侧边栏）。")
        } catch {
            return (false, "导入侧边栏插件失败：\(error.localizedDescription)")
        }
    }

    /// 恢复使用 Gnoix 内置的 LCSwitcher.dylib
    public func resetToBuiltInPlugin() {
        try? FileManager.default.removeItem(at: customPluginURL)
        UserDefaults.standard.removeObject(forKey: Self.customPluginNameKey)
        refreshPluginMetadata()
        pendingRestartAfterSwap = true
        NSLog("[GnoixSwitcherPlugin] 🔄 已恢复默认内置 LCSwitcher 插件")
    }

    /// 打开插件自带的微珠与网格设置页（若插件尚未加载会自动先加载）
    public func openPluginSettingsIfSupported() -> Bool {
        loadHostSwitcherPluginIfNeeded()
        if let cls = NSClassFromString("LCSwitcher") as? NSObject.Type {
            let sel = NSSelectorFromString("presentSettingsFromTopViewController")
            if cls.responds(to: sel) {
                _ = cls.perform(sel)
                return true
            }
        }
        if let fmCls = NSClassFromString("FMManager") as? NSObject.Type {
            let sharedSel = NSSelectorFromString("shared")
            let openSel = NSSelectorFromString("openSettings")
            if fmCls.responds(to: sharedSel),
               let mgr = fmCls.perform(sharedSel)?.takeUnretainedValue() as? NSObject,
               mgr.responds(to: openSel) {
                _ = mgr.perform(openSel)
                return true
            }
        }
        return false
    }
}
