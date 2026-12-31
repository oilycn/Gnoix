//
//  GnoixMultitaskManager.swift
//  Gnoix
//
//  原生多任务悬浮窗调度器：管理并发运行的 LiveProcess.appex 会话生命周期与状态同步
//

import Foundation
import UIKit
import Combine
import AVKit
import AVFoundation
import Kingfisher
import GnoixPluginKit

@MainActor
public final class GnoixMultitaskSession: ObservableObject, Identifiable {
    public let id: String // container dataUUID
    public let app: ContainerAppItem
    /// 窗口标题：多数据容器时带容器名（如「Muse · 大壮」）
    @MainActor public var displayName: String {
        ContainerDataProfileManager.shared.displayName(for: app, dataUUID: id)
    }
    /// 后台退出重开时需要替换为新的 Scene VC，因此不能是 let
    public var sceneVC: LCMultitaskSceneViewController
    public let launchTimestamp: Date = Date()
    public var isUserClosing: Bool = false

    @Published public var isLoading: Bool = true
    @Published public var isRunning: Bool = true
    /// 未开启后台保活时，应用在后台被系统回收：卡片保留，点击时重新启动
    @Published public var isTerminatedInBackground: Bool = false
    /// 本次回前台前曾在无保活状态下进入过后台，用于区分后台回收与前台崩溃
    public var wasBackgroundedWithoutKeepAlive: Bool = false
    @Published public var errorMessage: String?
    @Published public var isMinimized: Bool = false
    @Published public var isMaximized: Bool = false
    @Published public var isInPiP: Bool = false
    @Published public var scaleRatio: CGFloat = 1.0
    @Published public var keepAliveInBackground: Bool = false

    public init(id: String, app: ContainerAppItem, sceneVC: LCMultitaskSceneViewController) {
        self.id = id
        self.app = app
        self.sceneVC = sceneVC
    }
}

public enum GnoixMultitaskMode: Int, CaseIterable, Identifiable {
    case virtualWindow = 0
    case nativeWindow = 1

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .nativeWindow:
            return "原生窗口 (系统后台卡片)"
        case .virtualWindow:
            return "虚拟窗口 (容器内悬浮窗)"
        }
    }

    public var shortTitle: String {
        switch self {
        case .nativeWindow:
            return "原生窗口"
        case .virtualWindow:
            return "虚拟窗口"
        }
    }
}

public enum GnoixMultitaskSidebarStyle: String, CaseIterable, Identifiable {
    case edgeSwipe = "edgeSwipe"
    case floatingBead = "floatingBead"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .edgeSwipe: return "边缘轻滑（无痕隐形）"
        case .floatingBead: return "液态边框"
        }
    }

    public var shortTitle: String {
        switch self {
        case .edgeSwipe: return "边缘手势"
        case .floatingBead: return "液态边框"
        }
    }
}

/// 多任务界面形态：经典侧边栏 / 卡片切换器（底部 Dock + 运行中卡片）
public enum GnoixMultitaskSwitcherForm: String, CaseIterable, Identifiable {
    case sidebar = "sidebar"
    case cards = "cards"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .sidebar: return "侧边栏"
        case .cards: return "卡片切换器"
        }
    }

    public var shortTitle: String {
        switch self {
        case .sidebar: return "侧边栏"
        case .cards: return "卡片"
        }
    }

    public var detail: String {
        switch self {
        case .sidebar: return "从边缘轻滑或点击微珠唤出应用抽屉，逐一切换。"
        case .cards: return "中间是运行中的应用卡片，底部是全部应用 Dock。"
        }
    }
}

public enum GnoixSidebarTriggerGuard: String, CaseIterable, Identifiable {
    case standard = "standard"
    case balanced = "balanced"
    case strict = "strict"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .standard: return "灵敏"
        case .balanced: return "防误触（推荐）"
        case .strict: return "严格（长按呼出）"
        }
    }

    public var detail: String {
        switch self {
        case .standard: return "边缘轻滑或轻点液态边框立即呼出。"
        case .balanced: return "收窄边缘热区并禁用轻点触发，需明确水平内滑或长按液态边框（0.35s）呼出。"
        case .strict: return "禁用轻点与单指滑出，仅支持屏幕边缘或液态边框原位长按（0.45~0.5s）呼出（长按拖动可移位）。"
        }
    }
}

public enum GnoixBeadStyle: String, CaseIterable, Identifiable {
    case minimalLine = "minimalLine"
    case glassCapsule = "glassCapsule"
    case neonGlow = "neonGlow"
    case obsidianDot = "obsidianDot"
    case auroraPill = "auroraPill"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .minimalLine: return "极简光条"
        case .glassCapsule: return "无框毛玻璃"
        case .neonGlow: return "青紫霓虹"
        case .obsidianDot: return "黑曜圆珠"
        case .auroraPill: return "极光液态"
        }
    }
}

/// 单应用级多任务窗口记忆偏好（记录上次全屏/浮窗形态、缩放比例、后台保活与归一化浮窗坐标）
public struct GnoixAppWindowPreference: Codable {
    public var isMaximized: Bool
    public var scaleRatio: Double
    public var keepAliveInBackground: Bool
    public var normalizedX: Double?
    public var normalizedY: Double?
    public var normalizedW: Double?
    public var normalizedH: Double?
}

@MainActor
public final class GnoixMultitaskManager: NSObject, ObservableObject {
    public static let shared = GnoixMultitaskManager()

    public static let multitaskModeKey = "LCMultitaskMode"
    private static let preferMultitaskKey = "GnoixContainer_PreferMultitask"
    private static let defaultFullscreenKey = "GnoixMultitask_DefaultFullscreen"
    private static let defaultScaleRatioKey = "GnoixMultitask_DefaultScaleRatio"
    private static let defaultKeepAliveKey = "GnoixMultitask_DefaultKeepAlive"
    private static let hideStatusBarInFullscreenKey = "GnoixMultitask_HideStatusBarInFullscreen"
    private static let autoCollapseDockOnFullscreenKey = "GnoixMultitask_AutoCollapseDockOnFullscreen"
    private static let defaultDockCollapsedKey = "GnoixMultitask_DefaultDockCollapsed"
    private static let collapsedDockOpacityKey = "GnoixMultitask_CollapsedDockOpacity"
    private static let rememberDockPositionKey = "GnoixMultitask_RememberDockPosition"
    private static let sidebarStyleKey = "GnoixMultitask_SidebarStyle"
    public static let switcherFormKey = "GnoixMultitask_SwitcherForm"
    public static let beadStyleKey = "GnoixMultitask_BeadStyle"
    private static let bottomWindowBarKey = "GnoixMultitask_BottomWindowBar"
    private static let onlyOneAppOnStageKey = "GnoixMultitask_OnlyOneAppOnStage"
    private static let autoRelaunchOnCrashKey = "GnoixMultitask_AutoRelaunchOnCrash"
    private static let autoRestartAfterBgTerminationKey = "GnoixMultitask_AutoRestartAfterBgTermination"
    private static let keepAliveTimeoutMinutesKey = "GnoixMultitask_KeepAliveTimeoutMinutes"
    private static let autoEndPiPKey = "GnoixMultitask_AutoEndPiP"
    public static let followSystemOrientationKey = "GnoixMultitask_FollowSystemOrientation"
    public static let singleTaskFollowSystemOrientationKey = "GnoixContainer_SingleTaskFollowSystemOrientation"
    public static let singleTaskQuickSwitcherKey = "GnoixContainer_SingleTaskQuickSwitcher"
    public static let sidebarTriggerGuardKey = "GnoixContainer_SidebarTriggerGuard"

    @Published public private(set) var sessions: [GnoixMultitaskSession] = []
    @Published public private(set) var focusedSessionID: String?
    @Published public private(set) var activePiPSessionId: String?

    private var pipController: AVPictureInPictureController?
    private var pipVideoCallVC: AVPictureInPictureVideoCallViewController?
    private var pipContentWrapperView: UIView?
    private var pipBoundsObservation: NSKeyValueObservation?
    private weak var pipSession: GnoixMultitaskSession?
    private var savedKeepAliveBeforePiP: Bool = false
    private var foregroundObserver: NSObjectProtocol?

    @Published public var preferMultitaskLaunch: Bool {
        didSet {
            UserDefaults.standard.set(preferMultitaskLaunch, forKey: Self.preferMultitaskKey)
        }
    }

    /// 多任务模式：原生窗口（手机后台卡片直接切换与关闭）vs 虚拟窗口（容器内浮窗）
    @Published public var multitaskMode: GnoixMultitaskMode {
        didSet {
            UserDefaults.standard.set(multitaskMode.rawValue, forKey: Self.multitaskModeKey)
        }
    }

    /// 默认以全屏原生窗口启动（关闭则为悬浮小窗）
    @Published public var defaultLaunchFullscreen: Bool {
        didSet {
            UserDefaults.standard.set(defaultLaunchFullscreen, forKey: Self.defaultFullscreenKey)
            var all = loadAllWindowPreferences()
            if !all.isEmpty {
                for key in all.keys {
                    all[key]?.isMaximized = defaultLaunchFullscreen
                }
                persistAllWindowPreferences(all)
            }
            for session in sessions where session.isMinimized && session.isMaximized != defaultLaunchFullscreen {
                session.isMaximized = defaultLaunchFullscreen
                session.sceneVC.isNativeWindow = defaultLaunchFullscreen
            }
        }
    }

    /// 新会话默认画面缩放比例（1.0 / 0.85 / 0.70）
    @Published public var defaultScaleRatio: Double {
        didSet {
            UserDefaults.standard.set(defaultScaleRatio, forKey: Self.defaultScaleRatioKey)
            var all = loadAllWindowPreferences()
            if !all.isEmpty {
                for key in all.keys {
                    all[key]?.scaleRatio = defaultScaleRatio
                }
                persistAllWindowPreferences(all)
            }
        }
    }

    /// 最小化后默认后台保活（不冻结 CADisplayLink / 音视频）
    @Published public var defaultKeepAliveInBackground: Bool {
        didSet {
            UserDefaults.standard.set(defaultKeepAliveInBackground, forKey: Self.defaultKeepAliveKey)
            var all = loadAllWindowPreferences()
            if !all.isEmpty {
                for key in all.keys {
                    all[key]?.keepAliveInBackground = defaultKeepAliveInBackground
                }
                persistAllWindowPreferences(all)
            }
        }
    }

    /// 后台保活定时自动关闭时长（分钟）：0 = 永久不关闭，15 / 30 / 60 = 切后台超过对应时长后自动停保活省电
    @Published public var keepAliveTimeoutMinutes: Int {
        didSet {
            UserDefaults.standard.set(keepAliveTimeoutMinutes, forKey: Self.keepAliveTimeoutMinutesKey)
            MultitaskBackgroundKeepAlive.shared.refreshAutoStopTimerIfNeeded()
        }
    }

    /// 对齐 LiveContainer：客态进程在后台被系统回收后，切回前台时自动静默重新拉起上次活跃应用（跳过终止页）
    @Published public var autoRestartAfterBackgroundTermination: Bool {
        didSet {
            UserDefaults.standard.set(autoRestartAfterBackgroundTermination, forKey: Self.autoRestartAfterBgTerminationKey)
        }
    }

    /// 记录在后台被系统回收前处于前台焦点的会话 ID，便于用户切回 Gnoix 时自动无感重启
    private var lastBackgroundTerminatedFocusedSessionID: String?

    /// 全屏模式下隐藏状态栏
    @Published public var hideStatusBarInFullscreen: Bool {
        didSet {
            UserDefaults.standard.set(hideStatusBarInFullscreen, forKey: Self.hideStatusBarInFullscreenKey)
            for session in sessions where session.isRunning {
                session.sceneVC.hideStatusBarInFullscreen = hideStatusBarInFullscreen
                session.sceneVC.updateSceneFrame()
            }
        }
    }

    /// 进入全屏模式时自动折叠悬浮工具栏
    @Published public var autoCollapseDockOnFullscreen: Bool {
        didSet {
            UserDefaults.standard.set(autoCollapseDockOnFullscreen, forKey: Self.autoCollapseDockOnFullscreenKey)
        }
    }

    /// 首次打开多任务时默认折叠悬浮工具栏
    @Published public var defaultDockCollapsed: Bool {
        didSet {
            UserDefaults.standard.set(defaultDockCollapsed, forKey: Self.defaultDockCollapsedKey)
        }
    }

    /// 悬浮工具栏折叠态透明度（0.40 ~ 1.00）
    @Published public var collapsedDockOpacity: Double {
        didSet {
            let clamped = min(max(collapsedDockOpacity, 0.4), 1.0)
            if clamped != collapsedDockOpacity {
                collapsedDockOpacity = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Self.collapsedDockOpacityKey)
            syncSingleTaskSwitcherConfigToDisk(overwritePluginKeys: true)
            GnoixMultitaskOverlayController.shared.refreshDockAppearance()
        }
    }

    /// 侧边栏唤出方式（边缘轻滑无痕隐形 / 折叠微珠按钮，单任务与多任务共用）
    @Published public var sidebarStyle: GnoixMultitaskSidebarStyle {
        didSet {
            UserDefaults.standard.set(sidebarStyle.rawValue, forKey: Self.sidebarStyleKey)
            syncSingleTaskSwitcherConfigToDisk(overwritePluginKeys: true)
            GnoixMultitaskOverlayController.shared.refreshSidebarStyle()
        }
    }

    /// 多任务界面形态：经典侧边栏 / 卡片切换器（底部 Dock + 运行中卡片）
    @Published public var switcherForm: GnoixMultitaskSwitcherForm {
        didSet {
            UserDefaults.standard.set(switcherForm.rawValue, forKey: Self.switcherFormKey)
            syncSingleTaskSwitcherConfigToDisk(overwritePluginKeys: true)
        }
    }

    /// 微珠视觉样式（单任务与多任务共用）
    @Published public var beadStyle: GnoixBeadStyle {
        didSet {
            UserDefaults.standard.set(beadStyle.rawValue, forKey: Self.beadStyleKey)
            syncSingleTaskSwitcherConfigToDisk(overwritePluginKeys: true)
            GnoixMultitaskOverlayController.shared.refreshDockAppearance()
        }
    }

    /// 记住悬浮工具栏的停靠侧边与垂直位置
    @Published public var rememberDockPosition: Bool {
        didSet {
            UserDefaults.standard.set(rememberDockPosition, forKey: Self.rememberDockPositionKey)
        }
    }

    /// 将浮窗控制标题栏放置在窗口底部（单手操作友好）
    @Published public var bottomWindowBar: Bool {
        didSet {
            UserDefaults.standard.set(bottomWindowBar, forKey: Self.bottomWindowBarKey)
            GnoixMultitaskOverlayController.shared.refreshWindowBarsLayout()
        }
    }

    /// 台前单窗口模式：聚焦或新建窗口时自动最小化其余窗口
    @Published public var onlyOneAppOnStage: Bool {
        didSet {
            UserDefaults.standard.set(onlyOneAppOnStage, forKey: Self.onlyOneAppOnStageKey)
            if onlyOneAppOnStage, let focusedID = focusedSessionID {
                minimizeOtherSessionsIfNeeded(except: focusedID)
            }
        }
    }

    /// 意外终止自动重连：运行超过 3 秒后非手动关闭而崩溃时自动拉起
    @Published public var autoRelaunchOnCrash: Bool {
        didSet {
            UserDefaults.standard.set(autoRelaunchOnCrash, forKey: Self.autoRelaunchOnCrashKey)
        }
    }

    /// 返回 Gnoix 前台时自动结束系统画中画并还原小窗
    @Published public var autoEndPiP: Bool {
        didSet {
            UserDefaults.standard.set(autoEndPiP, forKey: Self.autoEndPiPKey)
        }
    }

    /// 跟随手机系统底层旋转（开启后多任务内的应用不自动强行接管旋转方向，由手机重力传感器与控制中心竖排锁决定）
    @Published public var followSystemOrientation: Bool {
        didSet {
            UserDefaults.standard.set(followSystemOrientation, forKey: Self.followSystemOrientationKey)
            syncFollowSystemOrientationFlagToDisk()
            if followSystemOrientation {
                GnoixMultitaskOverlayController.shared.releaseForcedOrientationForSystemMode()
            }
        }
    }

    /// 经典单开（单任务）模式下默认跟随手机系统旋转（由重力感应与系统竖排锁自由控制方向）
    @Published public var singleTaskFollowSystemOrientation: Bool {
        didSet {
            UserDefaults.standard.set(singleTaskFollowSystemOrientation, forKey: Self.singleTaskFollowSystemOrientationKey)
            syncSingleTaskSwitcherConfigToDisk(overwritePluginKeys: true)
        }
    }

    /// 经典单开（单任务）模式下内置侧边快捷切换栏（展示全部沙盒应用并支持无缝切换）
    @Published public var enableSingleTaskQuickSwitcher: Bool {
        didSet {
            UserDefaults.standard.set(enableSingleTaskQuickSwitcher, forKey: Self.singleTaskQuickSwitcherKey)
            syncSingleTaskSwitcherConfigToDisk()
        }
    }

    /// 侧边栏与边缘手势防误触级别
    @Published public var sidebarTriggerGuard: GnoixSidebarTriggerGuard {
        didSet {
            UserDefaults.standard.set(sidebarTriggerGuard.rawValue, forKey: Self.sidebarTriggerGuardKey)
            syncSingleTaskSwitcherConfigToDisk(overwritePluginKeys: true)
            GnoixMultitaskOverlayController.shared.refreshSidebarStyle()
            GnoixMultitaskOverlayController.shared.refreshDockAppearance()
        }
    }

    private func hostMultitaskControlDirectoryURL() -> URL {
        let realDocsPath = LCMachOHelper.realHostDocumentsDirectory()
        let docsURL = realDocsPath.isEmpty
            ? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            : URL(fileURLWithPath: realDocsPath)
        let dir = docsURL.appendingPathComponent("MultitaskControl")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public func syncFollowSystemOrientationFlagToDisk() {
        // 对齐官方 LC：子进程不再通过磁盘 flag + Darwin 通知干预旋转，
        // 方向策略完全由宿主进程内 followSystemOrientation 统一单向决策。
    }

    public func syncSingleTaskSwitcherConfigToDisk(overwritePluginKeys: Bool = false) {
        // 严禁在单任务客态进程中写入宿主配置：客态的 UserDefaults.standard 已被重定向到客态沙盒，
        // 若在客态初始化 GnoixMultitaskManager.shared（例如 SceneDelegate 检查多窗口记录时）写入，
        // 会用默认值覆盖宿主真实保存的配置！
        guard !LCMachOHelper.isContainerGuestRunning() else { return }

        // 先读取 LCSwitcher.dylib 共用的 lcswitcher_config.plist：
        // 插件端设置（唤出方式 / 微珠样式 / 透明度 / 默认旋转 / 网格列数 / 位置等）以 lcswitcher_config.plist 为准。
        // 启动同步或单开启动同步时（overwritePluginKeys == false）仅补全缺失字段，绝不能用宿主 UserDefaults 默认值覆盖插件已保存的设置！
        let lcCfgURL = hostMultitaskControlDirectoryURL().appendingPathComponent("lcswitcher_config.plist")
        var lcDict: [String: Any] = [:]
        let lcFileExisted: Bool
        if let existingData = try? Data(contentsOf: lcCfgURL),
           let existingPlist = try? PropertyListSerialization.propertyList(from: existingData, options: [], format: nil) as? [String: Any] {
            lcDict = existingPlist
            lcFileExisted = true
        } else {
            lcFileExisted = false
        }

        var lcDictChanged = !lcFileExisted
        if overwritePluginKeys || lcDict["switcherForm"] == nil {
            lcDict["switcherForm"] = switcherForm.rawValue
            lcDictChanged = true
        }
        if overwritePluginKeys || lcDict["sidebarStyle"] == nil {
            lcDict["sidebarStyle"] = sidebarStyle.rawValue
            lcDictChanged = true
        }
        if overwritePluginKeys || lcDict["beadStyle"] == nil {
            lcDict["beadStyle"] = beadStyle.rawValue
            lcDictChanged = true
        }
        if overwritePluginKeys || lcDict["collapsedOpacity"] == nil {
            lcDict["collapsedOpacity"] = collapsedDockOpacity
            lcDictChanged = true
        }
        if overwritePluginKeys || lcDict["sidebarTriggerGuard"] == nil {
            lcDict["sidebarTriggerGuard"] = sidebarTriggerGuard.rawValue
            lcDictChanged = true
        }
        if overwritePluginKeys || lcDict["defaultFollowSystemOrientation"] == nil {
            lcDict["defaultFollowSystemOrientation"] = singleTaskFollowSystemOrientation
            lcDictChanged = true
        }

        let effectiveSidebarStyle = (lcDict["sidebarStyle"] as? String) ?? sidebarStyle.rawValue
        let effectiveBeadStyle = (lcDict["beadStyle"] as? String) ?? beadStyle.rawValue
        let effectiveOpacity = (lcDict["collapsedOpacity"] as? Double) ?? collapsedDockOpacity
        let effectiveGuard = (lcDict["sidebarTriggerGuard"] as? String) ?? sidebarTriggerGuard.rawValue
        let effectiveFollowRotate = (lcDict["defaultFollowSystemOrientation"] as? Bool) ?? singleTaskFollowSystemOrientation

        let configURL = hostMultitaskControlDirectoryURL().appendingPathComponent("single_task_quick_switcher.plist")
        let dict: [String: Any] = [
            "enabled": enableSingleTaskQuickSwitcher,
            "sidebarStyle": effectiveSidebarStyle,
            "beadStyle": effectiveBeadStyle,
            "collapsedDockOpacity": effectiveOpacity,
            "sidebarTriggerGuard": effectiveGuard,
            "followSystemOrientation": effectiveFollowRotate
        ]
        if let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) {
            try? data.write(to: configURL, options: .atomic)
        }

        if lcDictChanged, let lcData = try? PropertyListSerialization.data(fromPropertyList: lcDict, format: .xml, options: 0) {
            try? lcData.write(to: lcCfgURL, options: .atomic)
            NotificationCenter.default.post(name: Notification.Name("LCSwitcherConfigDidChangeNotification"), object: nil)
        }
    }

    /// 检查当前设备是否支持系统级画中画 (PiP)
    public var isPiPSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    /// 检查当前安装包的 PlugIns 中是否嵌入了可用的 LiveProcess.appex 多任务扩展
    public var isMultitaskSupported: Bool {
        LCMultitaskSceneViewController.isLiveProcessAvailable()
    }

    public struct MultitaskDiagnosisInfo: Sendable {
        public let isAvailable: Bool
        public let hostBundleID: String
        public let extensionBundleID: String
        public let extensionPath: String
        public let isAligned: Bool
        public let hasProvision: Bool
        public let executableExists: Bool
        public let executablePermissions: String
        public let errorDescription: String?

        public var statusTitle: String {
            if isAvailable {
                return "多任务可用"
            } else if extensionPath.isEmpty {
                return "未嵌入多任务扩展"
            } else if !isAligned {
                return "标识不匹配"
            } else {
                return "扩展异常"
            }
        }

        public var badgeText: String {
            if isAvailable {
                return "可用"
            } else if extensionPath.isEmpty {
                return "未嵌入"
            } else if !isAligned {
                return "ID不匹配"
            } else {
                return "异常"
            }
        }

    }

    public var multitaskDiagnosis: MultitaskDiagnosisInfo {
        let raw = LCMultitaskSceneViewController.liveProcessDiagnostics()
        let available = (raw["available"] as? NSNumber)?.boolValue ?? false
        let hostID = raw["hostBundleID"] as? String ?? (Bundle.main.bundleIdentifier ?? "")
        let extID = raw["extensionBundleID"] as? String ?? ""
        let extPath = raw["extensionPath"] as? String ?? ""
        let isAligned = (raw["isAligned"] as? NSNumber)?.boolValue ?? false
        let hasProv = (raw["hasProvision"] as? NSNumber)?.boolValue ?? false
        let exeExists = (raw["executableExists"] as? NSNumber)?.boolValue ?? false
        let perms = raw["executablePermissions"] as? String ?? ""
        let err = raw["error"] as? String

        return MultitaskDiagnosisInfo(
            isAvailable: available,
            hostBundleID: hostID,
            extensionBundleID: extID,
            extensionPath: extPath,
            isAligned: isAligned,
            hasProvision: hasProv,
            executableExists: exeExists,
            executablePermissions: perms,
            errorDescription: err
        )
    }

    private override init() {
        let ud = UserDefaults.standard
        // 核心对齐 LiveContainer 官方：默认使用经典单开模式（独享数 GB 内存），由用户自主在设置中开启多任务浮窗
        self.preferMultitaskLaunch = ud.object(forKey: Self.preferMultitaskKey) != nil
            ? ud.bool(forKey: Self.preferMultitaskKey) : false
        let rawMode = ud.object(forKey: Self.multitaskModeKey) != nil
            ? ud.integer(forKey: Self.multitaskModeKey) : GnoixMultitaskMode.virtualWindow.rawValue
        self.multitaskMode = GnoixMultitaskMode(rawValue: rawMode) ?? .virtualWindow
        self.defaultLaunchFullscreen = ud.object(forKey: Self.defaultFullscreenKey) != nil
            ? ud.bool(forKey: Self.defaultFullscreenKey) : false
        let savedScale = ud.object(forKey: Self.defaultScaleRatioKey) != nil
            ? ud.double(forKey: Self.defaultScaleRatioKey) : 1.0
        self.defaultScaleRatio = (savedScale >= 0.5 && savedScale <= 1.5) ? savedScale : 1.0
        // 默认开启后台保活：多任务客态依附宿主，宿主被挂起时扩展很快会被系统杀掉。
        // v3 一次性迁移：旧版本可能把默认值保存成 false，导致新会话最小化即被暂停/退出。
        let keepAliveMigrationKey = "GnoixMultitask_KeepAliveDefaultMigrated_v3"
        if !ud.bool(forKey: keepAliveMigrationKey) {
            ud.set(true, forKey: Self.defaultKeepAliveKey)
            ud.set(true, forKey: keepAliveMigrationKey)
        }
        self.defaultKeepAliveInBackground = ud.object(forKey: Self.defaultKeepAliveKey) != nil
            ? ud.bool(forKey: Self.defaultKeepAliveKey) : true
        self.keepAliveTimeoutMinutes = ud.object(forKey: Self.keepAliveTimeoutMinutesKey) != nil
            ? ud.integer(forKey: Self.keepAliveTimeoutMinutesKey) : 30
        self.autoRestartAfterBackgroundTermination = ud.object(forKey: Self.autoRestartAfterBgTerminationKey) != nil
            ? ud.bool(forKey: Self.autoRestartAfterBgTerminationKey) : true
        self.hideStatusBarInFullscreen = ud.object(forKey: Self.hideStatusBarInFullscreenKey) != nil
            ? ud.bool(forKey: Self.hideStatusBarInFullscreenKey) : false
        self.autoCollapseDockOnFullscreen = ud.object(forKey: Self.autoCollapseDockOnFullscreenKey) != nil
            ? ud.bool(forKey: Self.autoCollapseDockOnFullscreenKey) : true
        // v4 一次性纠偏：旧版本默认值曾把每个已打开应用的每应用偏好写成 keepAlive=false，
        // 导致升级后即使用户已开启全局默认保活，历史应用仍会在切后台时被暂停/回收。
        let perAppKeepAliveMigrationKey = "GnoixMultitask_KeepAlivePerAppMigrated_v4"
        if !ud.bool(forKey: perAppKeepAliveMigrationKey) {
            ud.set(true, forKey: perAppKeepAliveMigrationKey)
            let prefsKey = "GnoixMultitask_PerAppWindowPrefs_v1"
            if let data = ud.data(forKey: prefsKey),
               var all = try? JSONDecoder().decode([String: GnoixAppWindowPreference].self, from: data),
               !all.isEmpty {
                for key in all.keys {
                    all[key]?.keepAliveInBackground = true
                }
                if let fixed = try? JSONEncoder().encode(all) {
                    ud.set(fixed, forKey: prefsKey)
                }
            }
        }
        self.defaultDockCollapsed = ud.object(forKey: Self.defaultDockCollapsedKey) != nil
            ? ud.bool(forKey: Self.defaultDockCollapsedKey) : false
        let savedOpacity = ud.object(forKey: Self.collapsedDockOpacityKey) != nil
            ? ud.double(forKey: Self.collapsedDockOpacityKey) : 0.80
        self.collapsedDockOpacity = min(max(savedOpacity, 0.4), 1.0)
        if let rawStyle = ud.string(forKey: Self.sidebarStyleKey),
           let parsedStyle = GnoixMultitaskSidebarStyle(rawValue: rawStyle) {
            self.sidebarStyle = parsedStyle
        } else {
            self.sidebarStyle = .edgeSwipe
        }
        if let rawForm = ud.string(forKey: Self.switcherFormKey),
           let parsedForm = GnoixMultitaskSwitcherForm(rawValue: rawForm) {
            self.switcherForm = parsedForm
        } else {
            self.switcherForm = .sidebar
        }
        if let rawBead = ud.string(forKey: Self.beadStyleKey),
           let parsedBead = GnoixBeadStyle(rawValue: rawBead) {
            self.beadStyle = parsedBead
        } else {
            self.beadStyle = .minimalLine
        }
        self.rememberDockPosition = ud.object(forKey: Self.rememberDockPositionKey) != nil
            ? ud.bool(forKey: Self.rememberDockPositionKey) : true
        self.bottomWindowBar = ud.object(forKey: Self.bottomWindowBarKey) != nil
            ? ud.bool(forKey: Self.bottomWindowBarKey) : false
        self.onlyOneAppOnStage = ud.object(forKey: Self.onlyOneAppOnStageKey) != nil
            ? ud.bool(forKey: Self.onlyOneAppOnStageKey) : false
        self.autoRelaunchOnCrash = ud.object(forKey: Self.autoRelaunchOnCrashKey) != nil
            ? ud.bool(forKey: Self.autoRelaunchOnCrashKey) : false
        self.autoEndPiP = ud.object(forKey: Self.autoEndPiPKey) != nil
            ? ud.bool(forKey: Self.autoEndPiPKey) : true
        self.followSystemOrientation = ud.object(forKey: Self.followSystemOrientationKey) != nil
            ? ud.bool(forKey: Self.followSystemOrientationKey) : false
        self.singleTaskFollowSystemOrientation = ud.object(forKey: Self.singleTaskFollowSystemOrientationKey) != nil
            ? ud.bool(forKey: Self.singleTaskFollowSystemOrientationKey) : true
        self.enableSingleTaskQuickSwitcher = ud.object(forKey: Self.singleTaskQuickSwitcherKey) != nil
            ? ud.bool(forKey: Self.singleTaskQuickSwitcherKey) : true
        if let rawGuard = ud.string(forKey: Self.sidebarTriggerGuardKey),
           let parsedGuard = GnoixSidebarTriggerGuard(rawValue: rawGuard) {
            self.sidebarTriggerGuard = parsedGuard
        } else {
            self.sidebarTriggerGuard = .balanced
        }
        super.init()
        syncFollowSystemOrientationFlagToDisk()
        syncSingleTaskSwitcherConfigToDisk()

        self.foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                MultitaskBackgroundKeepAlive.shared.cancelAutoStopTimer()
                if self.autoEndPiP, self.pipController?.isPictureInPictureActive == true {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if self.autoEndPiP && self.pipController?.isPictureInPictureActive == true {
                        self.stopPiP()
                    }
                }
                // 对齐 LiveContainer：若切走前正在使用的多任务应用在后台被系统回收，返回前台时自动静默重新拉起
                if self.autoRestartAfterBackgroundTermination,
                   let pendingID = self.lastBackgroundTerminatedFocusedSessionID {
                    self.lastBackgroundTerminatedFocusedSessionID = nil
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    if let session = self.sessions.first(where: { $0.id == pendingID && $0.isTerminatedInBackground && !$0.isLoading }) {
                        GnoixWriteContainerBootLog("🔄 返回前台自动重启后台被回收应用: app=\(session.app.folderName), dataUUID=\(session.id)")
                        self.relaunchTerminatedSession(session)
                    }
                }
            }
        }
    }

    /// 当前设备系统是否原生支持多 UIWindowScene（仅 iPadOS / 折叠屏 / 开启多窗口的设备返回 true；普通 iPhone SpringBoard 硬限制单应用仅 1 个 Scene）
    public var supportsNativeWindowMode: Bool {
        UIApplication.shared.supportsMultipleScenes
    }

    public func resetMultitaskSettings() {
        preferMultitaskLaunch = false
        multitaskMode = .virtualWindow
        defaultLaunchFullscreen = false
        defaultScaleRatio = 1.0
        defaultKeepAliveInBackground = true
        keepAliveTimeoutMinutes = 30
        autoRestartAfterBackgroundTermination = true
        hideStatusBarInFullscreen = false
        autoCollapseDockOnFullscreen = true
        defaultDockCollapsed = false
        collapsedDockOpacity = 0.80
        sidebarStyle = .edgeSwipe
        switcherForm = .sidebar
        rememberDockPosition = true
        bottomWindowBar = false
        onlyOneAppOnStage = false
        autoRelaunchOnCrash = false
        autoEndPiP = true
        followSystemOrientation = false
        enableSingleTaskQuickSwitcher = true
        sidebarTriggerGuard = .balanced
        UserDefaults.standard.removeObject(forKey: "GnoixMultitask_DockPinnedRight")
        UserDefaults.standard.removeObject(forKey: "GnoixMultitask_DockTopY")
        GnoixMultitaskOverlayController.shared.setDockEdgeHidden(false, animated: true)
    }

    public func activeSession(for app: ContainerAppItem) -> GnoixMultitaskSession? {
        // 只按 dataUUID 判重：同一 .app 的不同数据容器是不同账号实例，
        // 按 folderName 判重会让第二个容器启动时聚焦第一个窗口，看起来像没隔离。
        sessions.first { $0.id == app.dataUUID }
    }

    /// 同一 .app 文件夹下的全部会话（覆盖安装/删除时需要全部结束）
    public func allSessions(forFolderName folderName: String) -> [GnoixMultitaskSession] {
        sessions.filter { $0.app.folderName == folderName }
    }

    private func makeSceneViewController(app: ContainerAppItem, dataUUID: String) -> LCMultitaskSceneViewController {
        let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let lcHomePath = docsURL.deletingLastPathComponent().path
        return LCMultitaskSceneViewController(
            bundleId: app.folderName,
            dataUUID: dataUUID,
            lcHomePath: lcHomePath,
            hostUrlScheme: "gnoix",
            delegate: self
        )
    }

    public func launchOrFocus(app: ContainerAppItem, dataUUID: String, overrideMaximized: Bool? = nil) {
        if multitaskMode == .nativeWindow && supportsNativeWindowMode {
            launchInNativeWindowMode(app: app, dataUUID: dataUUID)
            return
        }

        GnoixSwitcherPluginManager.shared.loadHostSwitcherPluginIfNeeded()
        GnoixMultitaskOverlayController.shared.ensureWindowAttached()

        if let existing = sessions.first(where: { $0.id == dataUUID }) {
            if let explicitMax = overrideMaximized, existing.isMaximized != explicitMax {
                existing.isMaximized = explicitMax
                existing.sceneVC.isNativeWindow = explicitMax
            }
            restoreAndFocus(sessionID: existing.id)
            return
        }

        if onlyOneAppOnStage {
            minimizeOtherSessionsIfNeeded(except: dataUUID)
        }

        let sceneVC = makeSceneViewController(app: app, dataUUID: dataUUID)
        let savedPref = windowPreference(for: app.folderName)
        // 启动窗口形态（全屏 vs 悬浮窗）严格遵循显式指定或全局「默认窗口」设置，
        // 仅在处于悬浮窗形态时还原上次记住的小窗坐标与尺寸，彻底消除历史缓存覆写全局设置的问题。
        let resolvedMaximized = overrideMaximized ?? defaultLaunchFullscreen
        let resolvedScale = CGFloat(savedPref?.scaleRatio ?? defaultScaleRatio)
        let resolvedKeepAlive = savedPref?.keepAliveInBackground ?? defaultKeepAliveInBackground

        sceneVC.isNativeWindow = resolvedMaximized
        sceneVC.scaleRatio = resolvedScale
        sceneVC.hideStatusBarInFullscreen = hideStatusBarInFullscreen
        sceneVC.keepAliveInBackground = resolvedKeepAlive
        // 若宿主当前因其它子进程的视频全屏而处于横屏，新会话必须锁定竖屏，
        // 绝不能跟随宿主一起旋转。
        if GnoixMultitaskOverlayController.shared.multitaskPreferredOrientationMask == .landscape {
            sceneVC.lockOrientationToPortraitForPeerSession()
        }

        let session = GnoixMultitaskSession(id: dataUUID, app: app, sceneVC: sceneVC)
        session.isMaximized = resolvedMaximized
        session.scaleRatio = resolvedScale
        session.keepAliveInBackground = resolvedKeepAlive
        sessions.append(session)
        focusedSessionID = session.id

        GnoixMultitaskOverlayController.shared.present(session: session)
        // 新建窗口必须显式置为前台：FBScene 默认可能处于后台态，
        // 客态应用会认为自己在后台而停止渲染（表现为整窗黑屏）。
        session.sceneVC.setSceneForeground(true)
        GnoixMultitaskBridge.shared.notifySessionsChanged()
        GnoixWriteContainerBootLog("🪟 已创建多任务浮窗会话: app=\(app.folderName), dataUUID=\(dataUUID)")
    }

    private func launchInNativeWindowMode(app: ContainerAppItem, dataUUID: String) {
        if let existing = sessions.first(where: { $0.id == dataUUID }) {
            openInNativeWindow(sessionID: existing.id)
            return
        }

        let sceneVC = makeSceneViewController(app: app, dataUUID: dataUUID)
        sceneVC.isNativeWindow = true
        sceneVC.scaleRatio = 1.0
        sceneVC.hideStatusBarInFullscreen = hideStatusBarInFullscreen
        sceneVC.keepAliveInBackground = true

        let session = GnoixMultitaskSession(id: dataUUID, app: app, sceneVC: sceneVC)
        session.isMaximized = true
        session.scaleRatio = 1.0
        session.keepAliveInBackground = true
        sessions.append(session)
        focusedSessionID = session.id

        openInNativeWindow(sessionID: session.id)
        GnoixWriteContainerBootLog("🪟 启动原生系统卡片多任务: app=\(app.folderName), dataUUID=\(dataUUID)")
    }

    public func handleSceneDidEnterBackground() {
        GnoixMultitaskOverlayController.shared.didHostEnterBackground = true
        let states = sessions.map { "\($0.app.folderName):running=\($0.isRunning),keepAlive=\($0.keepAliveInBackground)" }.joined(separator: ", ")
        NSLog("[MultitaskKeepAlive] 宿主进入后台: sessions=%ld [%@]", sessions.count, states)
        GnoixWriteContainerBootLog("🌙 宿主进入后台: sessions=\(sessions.count) [\(states)]")
        for session in sessions where session.isRunning {
            // 原生系统窗口模式由 iOS 自己管理场景生命周期，保持原有行为
            if multitaskMode == .nativeWindow && supportsNativeWindowMode {
                session.sceneVC.keepAliveInBackground = true
                session.sceneVC.setSceneForeground(true)
                continue
            }

            // 严格遵循用户开关：
            // - 开启「后台保活防冻结」或处于 PiP：保持 foreground=YES，宿主静音音频保活；
            // - 未开启：正常切到后台。应用若被系统回收，卡片会保留，点击时重新拉起。
            let keepAlive = session.keepAliveInBackground || session.isInPiP
            session.sceneVC.keepAliveInBackground = keepAlive
            if keepAlive {
                session.sceneVC.setSceneForeground(true)
                session.wasBackgroundedWithoutKeepAlive = false
            } else if !session.isLoading {
                session.wasBackgroundedWithoutKeepAlive = true
                session.sceneVC.setSceneForeground(false)
            }
        }
        // 释放宿主图片/网络/模块缓存，降低后台被 jetsam 的概率（回到前台会按需重新加载）
        ImageCache.default.clearMemoryCache()
        KingfisherManager.shared.cache.clearMemoryCache()
        URLCache.shared.removeAllCachedResponses()
        ShellMemoryPressureCenter.shared.broadcast()
        // FBScene.foreground 只能让客态以为在前台；宿主自身若被 iOS 挂起，
        // RunningBoard 仍会很快杀掉扩展。这里启动静音后台音频，把宿主保持为后台音频进程。
        MultitaskBackgroundKeepAlive.shared.update(for: sessions)
        LCMultitaskSceneViewController.refreshHostIdleTimerState()
    }

    public func handleSceneDidBecomeActive() {
        for session in sessions where session.isRunning {
            session.sceneVC.keepAliveInBackground = session.keepAliveInBackground
            // 回到前台后恢复之前正常切到后台的可见窗口；最小化窗口仍遵循保活开关
            if session.isMinimized {
                session.sceneVC.setSceneForeground(session.keepAliveInBackground)
            } else {
                session.sceneVC.setSceneForeground(true)
            }
        }
        MultitaskBackgroundKeepAlive.shared.update(for: sessions)
        LCMultitaskSceneViewController.refreshHostIdleTimerState()
        GnoixMultitaskOverlayController.shared.handleSceneDidBecomeActive()
    }

    /// 内存警告时：未开启后台保活且已最小化的会话，主动挂起渲染。
    public func handleMemoryPressure() {
        for session in sessions where session.isRunning && session.isMinimized && !session.keepAliveInBackground {
            session.sceneVC.setSceneForeground(false)
        }
    }

    private func minimizeOtherSessionsIfNeeded(except targetID: String) {
        for other in sessions where other.id != targetID && !other.isMinimized && other.id != activePiPSessionId {
            setMinimized(true, for: other.id)
        }
    }

    /// 未开启后台保活的会话在后台被系统回收后，点击卡片时用同一个 dataUUID 重新拉起，
    /// 卡片、位置和 deck 顺序都保持不变。
    private func relaunchTerminatedSession(_ session: GnoixMultitaskSession) {
        guard session.isTerminatedInBackground, !session.isLoading else { return }

        if multitaskMode == .nativeWindow && supportsNativeWindowMode {
            let app = session.app
            let uuid = session.id
            terminateSession(uuid)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.launchOrFocus(app: app, dataUUID: uuid)
            }
            return
        }

        let app = session.app
        let dataUUID = session.id
        let savedMaximized = session.isMaximized
        let savedScale = session.scaleRatio
        let savedKeepAlive = session.keepAliveInBackground
        let oldSceneVC = session.sceneVC

        let sceneVC = makeSceneViewController(app: app, dataUUID: dataUUID)
        sceneVC.isNativeWindow = savedMaximized
        sceneVC.scaleRatio = savedScale
        sceneVC.hideStatusBarInFullscreen = hideStatusBarInFullscreen
        sceneVC.keepAliveInBackground = savedKeepAlive
        if GnoixMultitaskOverlayController.shared.multitaskPreferredOrientationMask == .landscape,
           !sceneVC.guestPreferredOrientation.isLandscape {
            sceneVC.lockOrientationToPortraitForPeerSession()
        }

        session.sceneVC = sceneVC
        session.isRunning = true
        session.isLoading = true
        session.isTerminatedInBackground = false
        session.errorMessage = nil
        session.isMinimized = false
        session.keepAliveInBackground = savedKeepAlive
        session.wasBackgroundedWithoutKeepAlive = false
        focusedSessionID = session.id

        let replaced = GnoixMultitaskOverlayController.shared.replaceSceneViewController(
            for: session,
            oldSceneVC: oldSceneVC,
            with: sceneVC
        )
        if !replaced {
            oldSceneVC.willMove(toParent: nil)
            oldSceneVC.view.removeFromSuperview()
            oldSceneVC.removeFromParent()
            GnoixMultitaskOverlayController.shared.present(session: session)
        }
        sceneVC.setSceneForeground(true)
        GnoixMultitaskOverlayController.shared.bringToFront(sessionID: session.id)
        GnoixMultitaskOverlayController.shared.syncSessionUI(session)
        GnoixMultitaskBridge.shared.notifySessionsChanged()
        MultitaskBackgroundKeepAlive.shared.update(for: sessions)
        LCMultitaskSceneViewController.refreshHostIdleTimerState()
        GnoixWriteContainerBootLog("🔄 后台退出的会话已重新拉起: app=\(app.folderName), dataUUID=\(dataUUID)")
    }

    public func restoreAndFocus(sessionID: String) {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }
        if session.isTerminatedInBackground {
            relaunchTerminatedSession(session)
            return
        }
        session.wasBackgroundedWithoutKeepAlive = false
        if activePiPSessionId == sessionID {
            stopPiP()
        }
        if onlyOneAppOnStage {
            minimizeOtherSessionsIfNeeded(except: sessionID)
        }
        session.isMinimized = false
        // 从最小化恢复时若宿主仍在横屏（别的子进程视频全屏），本会话保持竖屏
        if GnoixMultitaskOverlayController.shared.multitaskPreferredOrientationMask == .landscape,
           !session.sceneVC.guestPreferredOrientation.isLandscape {
            session.sceneVC.lockOrientationToPortraitForPeerSession()
        }
        session.sceneVC.setSceneForeground(true)
        focusedSessionID = sessionID
        GnoixMultitaskOverlayController.shared.bringToFront(sessionID: sessionID)
        GnoixMultitaskOverlayController.shared.syncSessionUI(session)
        GnoixMultitaskBridge.shared.notifySessionsChanged()
        LCMultitaskSceneViewController.refreshHostIdleTimerState()
    }

    public func setMinimized(_ minimized: Bool, for sessionID: String) {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }
        if session.isTerminatedInBackground {
            if !minimized { relaunchTerminatedSession(session) }
            return
        }
        if !minimized { session.wasBackgroundedWithoutKeepAlive = false }
        if !minimized && onlyOneAppOnStage {
            minimizeOtherSessionsIfNeeded(except: sessionID)
        }
        session.isMinimized = minimized
        if minimized {
            session.sceneVC.setSceneForeground(session.keepAliveInBackground)
            if focusedSessionID == sessionID {
                focusedSessionID = sessions.first(where: { $0.isRunning && !$0.isMinimized && $0.id != sessionID })?.id
            }
        } else {
            if GnoixMultitaskOverlayController.shared.multitaskPreferredOrientationMask == .landscape,
               !session.sceneVC.guestPreferredOrientation.isLandscape {
                session.sceneVC.lockOrientationToPortraitForPeerSession()
            }
            session.sceneVC.setSceneForeground(true)
            focusedSessionID = sessionID
            GnoixMultitaskOverlayController.shared.bringToFront(sessionID: sessionID)
        }
        GnoixMultitaskOverlayController.shared.syncSessionUI(session)
        GnoixMultitaskBridge.shared.notifySessionsChanged()
        LCMultitaskSceneViewController.refreshHostIdleTimerState()
    }

    public func toggleMaximize(for sessionID: String) {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }
        guard !session.isTerminatedInBackground else { return }
        if onlyOneAppOnStage {
            minimizeOtherSessionsIfNeeded(except: sessionID)
        }
        session.isMinimized = false
        if session.isMaximized && GnoixMultitaskOverlayController.shared.isTemporaryLandscapeFullscreen(sessionID: sessionID) {
            GnoixMultitaskOverlayController.shared.exitTemporaryLandscapeFullscreenIfNeeded(for: session)
            session.sceneVC.setSceneForeground(true)
            focusedSessionID = sessionID
            GnoixMultitaskOverlayController.shared.bringToFront(sessionID: sessionID)
            GnoixMultitaskOverlayController.shared.syncSessionUI(session)
            GnoixMultitaskBridge.shared.notifySessionsChanged()
            return
        }
        session.isMaximized.toggle()
        session.sceneVC.isNativeWindow = session.isMaximized
        session.sceneVC.setSceneForeground(true)
        saveWindowPreference(for: session)
        focusedSessionID = sessionID
        GnoixMultitaskOverlayController.shared.bringToFront(sessionID: sessionID)
        GnoixMultitaskOverlayController.shared.syncSessionUI(session)
        GnoixMultitaskBridge.shared.notifySessionsChanged()
    }

    public func toggleOrientation(for sessionID: String) {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }
        guard !session.isTerminatedInBackground else { return }
        GnoixMultitaskOverlayController.shared.toggleWindowAspectOrientation(for: session)
    }

    /// 侧边栏插件调用：为当前焦点多任务窗口手动切换强制横屏/竖屏
    public func toggleForcedLandscape(for sessionID: String) {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }
        guard session.isRunning, !session.isTerminatedInBackground, !session.isMinimized, !session.isInPiP else { return }
        GnoixMultitaskOverlayController.shared.toggleForcedLandscape(for: session)
    }

    public func setScale(_ ratio: CGFloat, for sessionID: String) {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }
        let clamped = min(max(ratio, 0.5), 2.0)
        // 拖动滑块时只做视觉缩放 + 轻量标签刷新。
        // 这里绝不能调用 syncSessionUI：它会 makeKey / becomeFirstResponder / 重启卡片动画 /
        // 下发场景帧，一次拖动几十个 tick 就会造成整窗闪烁。
        session.scaleRatio = clamped
        session.sceneVC.scaleRatio = clamped
        saveWindowPreference(for: session)
        GnoixMultitaskOverlayController.shared.refreshScaleIndicators(for: session)
    }

    public func toggleBackgroundKeepAlive(for sessionID: String) {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }
        session.keepAliveInBackground.toggle()
        session.sceneVC.keepAliveInBackground = session.keepAliveInBackground
        saveWindowPreference(for: session)
        if session.isMinimized {
            session.sceneVC.setSceneForeground(session.keepAliveInBackground)
        }
        MultitaskBackgroundKeepAlive.shared.update(for: sessions)
        GnoixMultitaskOverlayController.shared.syncSessionUI(session)
    }

    // MARK: - 单应用级多任务窗口状态记忆

    private static let perAppWindowPrefsKey = "GnoixMultitask_PerAppWindowPrefs_v1"

    private func loadAllWindowPreferences() -> [String: GnoixAppWindowPreference] {
        guard let data = UserDefaults.standard.data(forKey: Self.perAppWindowPrefsKey),
              let decoded = try? JSONDecoder().decode([String: GnoixAppWindowPreference].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func persistAllWindowPreferences(_ prefs: [String: GnoixAppWindowPreference]) {
        if let data = try? JSONEncoder().encode(prefs) {
            UserDefaults.standard.set(data, forKey: Self.perAppWindowPrefsKey)
        }
    }

    public func windowPreference(for appFolderName: String) -> GnoixAppWindowPreference? {
        loadAllWindowPreferences()[appFolderName]
    }

    public func saveWindowPreference(for session: GnoixMultitaskSession, normalizedFrame: CGRect? = nil) {
        var all = loadAllWindowPreferences()
        var pref = all[session.app.folderName] ?? GnoixAppWindowPreference(
            isMaximized: session.isMaximized,
            scaleRatio: Double(session.scaleRatio),
            keepAliveInBackground: session.keepAliveInBackground
        )
        pref.isMaximized = session.isMaximized
        pref.scaleRatio = Double(session.scaleRatio)
        pref.keepAliveInBackground = session.keepAliveInBackground
        if let nf = normalizedFrame, nf.width > 0.1, nf.height > 0.1 {
            pref.normalizedX = Double(nf.origin.x)
            pref.normalizedY = Double(nf.origin.y)
            pref.normalizedW = Double(nf.size.width)
            pref.normalizedH = Double(nf.size.height)
        }
        all[session.app.folderName] = pref
        persistAllWindowPreferences(all)
    }

    public func restartSession(_ sessionID: String) {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }
        if session.isTerminatedInBackground {
            relaunchTerminatedSession(session)
            return
        }
        let app = session.app
        let uuid = session.id
        terminateSession(uuid)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.launchOrFocus(app: app, dataUUID: uuid)
        }
    }

    public func forwardURLScheme(_ urlString: String, to sessionID: String) {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }
        restoreAndFocus(sessionID: sessionID)
        session.sceneVC.openURLScheme(urlString)
    }

    // MARK: - 系统级画中画 (Picture-in-Picture)

    public func togglePiP(for sessionID: String) {
        if sessions.first(where: { $0.id == sessionID })?.isTerminatedInBackground == true { return }
        if activePiPSessionId == sessionID || (pipController?.isPictureInPictureActive == true && pipSession?.id == sessionID) {
            stopPiP()
        } else {
            startPiP(for: sessionID)
        }
    }

    public func startPiP(for sessionID: String) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            GnoixWriteContainerBootLog("⚠️ 当前设备或系统不支持画中画 (PiP)")
            return
        }
        guard let session = sessions.first(where: { $0.id == sessionID }), session.isRunning else { return }

        let wasActive = (pipController?.isPictureInPictureActive == true)
        if wasActive {
            stopPiP()
        }

        let beginPiPBlock: @MainActor () -> Void = { [weak self] in
            guard let self, let targetSession = self.sessions.first(where: { $0.id == sessionID }), targetSession.isRunning else {
                return
            }
            if targetSession.isMinimized {
                self.restoreAndFocus(sessionID: sessionID)
            }
            DispatchQueue.global(qos: .userInitiated).async {
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try? AVAudioSession.sharedInstance().setActive(true)
            }

            guard let sourceView = targetSession.sceneVC.view, sourceView.window != nil else { return }
            let preferredSize = sourceView.bounds.size.width > 10 && sourceView.bounds.size.height > 10
                ? sourceView.bounds.size
                : CGSize(width: 320, height: 480)

            let videoCallVC = AVPictureInPictureVideoCallViewController()
            videoCallVC.preferredContentSize = preferredSize

            let wrapper = UIView(frame: CGRect(origin: .zero, size: preferredSize))
            wrapper.layer.anchorPoint = .zero
            wrapper.layer.position = .zero
            videoCallVC.view.addSubview(wrapper)

            let contentSource = AVPictureInPictureController.ContentSource(
                activeVideoCallSourceView: sourceView,
                contentViewController: videoCallVC
            )
            let controller = AVPictureInPictureController(contentSource: contentSource)
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            controller.delegate = self
            let controlsSel = NSSelectorFromString("setControlsStyle:")
            if controller.responds(to: controlsSel) {
                controller.setValue(1, forKey: "controlsStyle")
            }

            self.pipSession = targetSession
            self.pipVideoCallVC = videoCallVC
            self.pipContentWrapperView = wrapper
            self.pipController = controller

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { [weak controller] in
                controller?.startPictureInPicture()
            }
        }

        if wasActive {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                Task { @MainActor in
                    beginPiPBlock()
                }
            }
        } else {
            beginPiPBlock()
        }
    }

    public func stopPiP() {
        if let controller = pipController, controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        } else {
            cleanupPiPAndRestoreView()
        }
    }

    private func cleanupPiPAndRestoreView() {
        pipBoundsObservation?.invalidate()
        pipBoundsObservation = nil

        if let session = pipSession {
            session.keepAliveInBackground = savedKeepAliveBeforePiP
            session.sceneVC.keepAliveInBackground = savedKeepAliveBeforePiP
            session.isInPiP = false
            GnoixMultitaskOverlayController.shared.setPiPHidden(false, for: session.id)
            session.sceneVC.restoreFromPictureInPicture()
            GnoixMultitaskOverlayController.shared.syncSessionUI(session)
        }

        pipContentWrapperView?.transform = .identity
        pipContentWrapperView = nil
        pipVideoCallVC = nil
        pipController = nil
        pipSession = nil
        activePiPSessionId = nil
    }

    public static let nativeWindowActivityType = "cn.oily.gnoix.multitask.nativeWindow"
    private static let persistedNativeScenesKey = "GnoixMultitask_PersistedNativeScenes"
    private var nativeWindows: [String: UIWindow] = [:]
    private var sceneSessionToSessionID: [String: String] = [:]

    public struct PersistedNativeSceneRecord: Codable {
        public let sessionID: String
        public let bundleId: String
        public let appName: String
    }

    private func loadPersistedNativeScenes() -> [String: PersistedNativeSceneRecord] {
        guard let data = UserDefaults.standard.data(forKey: Self.persistedNativeScenesKey),
              let dict = try? JSONDecoder().decode([String: PersistedNativeSceneRecord].self, from: data) else {
            return [:]
        }
        return dict
    }

    private func savePersistedNativeSceneRecord(_ record: PersistedNativeSceneRecord, for persistentIdentifier: String) {
        var all = loadPersistedNativeScenes()
        all[persistentIdentifier] = record
        if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: Self.persistedNativeScenesKey)
        }
    }

    private func removePersistedNativeSceneRecord(for persistentIdentifier: String) {
        var all = loadPersistedNativeScenes()
        if all.removeValue(forKey: persistentIdentifier) != nil,
           let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: Self.persistedNativeScenesKey)
        }
    }

    public func persistedNativeSceneRecord(for persistentIdentifier: String) -> PersistedNativeSceneRecord? {
        loadPersistedNativeScenes()[persistentIdentifier]
    }

    public func sessionID(forPersistentSceneIdentifier identifier: String) -> String? {
        return sceneSessionToSessionID[identifier]
    }

    public func stateRestorationActivity(forPersistentSceneIdentifier identifier: String) -> NSUserActivity? {
        if let sessionID = sceneSessionToSessionID[identifier],
           let session = sessions.first(where: { $0.id == sessionID }) {
            let activity = NSUserActivity(activityType: Self.nativeWindowActivityType)
            activity.title = session.app.name
            activity.userInfo = ["sessionID": sessionID, "bundleId": session.app.folderName]
            return activity
        }
        if let record = persistedNativeSceneRecord(for: identifier) {
            let activity = NSUserActivity(activityType: Self.nativeWindowActivityType)
            activity.title = record.appName
            activity.userInfo = ["sessionID": record.sessionID, "bundleId": record.bundleId]
            return activity
        }
        return nil
    }

    /// 系统临时断开后台 Scene（内存回收或切换卡片）时调用：
    /// 仅解绑临时 UIWindow 引用，保留 LiveProcess 子进程与 sceneSession 映射，
    /// 绝不误杀其它仍在系统后台保活的多任务应用！
    public func handleNativeSceneTemporarilyDisconnected(forPersistentSceneIdentifier identifier: String) {
        guard let sessionID = sceneSessionToSessionID[identifier] else { return }
        NSLog("[Multitask] 💤 原生系统 Scene 暂时断开连接（保持后台子进程存活以便卡片切回恢复）: sessionID=%@", sessionID)
        if let win = nativeWindows.removeValue(forKey: sessionID) {
            win.rootViewController = nil
            win.isHidden = true
        }
    }

    /// 仅当用户在系统多任务后台明确上滑关闭了该卡片（AppDelegate.didDiscardSceneSessions）时调用：
    /// 精准终止被划掉的那一个子进程，完全不影响其余卡片！
    public func handleNativeSceneDiscarded(forPersistentSceneIdentifier identifier: String) {
        removePersistedNativeSceneRecord(for: identifier)
        guard let sessionID = sceneSessionToSessionID.removeValue(forKey: identifier) else { return }
        NSLog("[Multitask] 🗑️ 用户在系统后台上滑清除了独立卡片，精准终止对应子进程: sessionID=%@", sessionID)
        if let win = nativeWindows.removeValue(forKey: sessionID) {
            win.rootViewController = nil
            win.isHidden = true
        }
        terminateSession(sessionID, shouldDestroyScene: false)
        // 若仍有其他后台卡片存活，立刻刷新保活状态，防止划掉当前卡片后宿主被系统挂起连累其他卡片
        MultitaskBackgroundKeepAlive.shared.update(for: sessions)
    }

    public func handleNativeSceneDidBecomeActive(for sessionID: String) {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }
        focusedSessionID = sessionID
        session.isMinimized = false
        session.sceneVC.keepAliveInBackground = true
        session.sceneVC.setSceneForeground(true)
        session.sceneVC.shouldSkipDebounceOnce = true
        session.sceneVC.updateSceneFrame(withDebounce: false)
        MultitaskBackgroundKeepAlive.shared.update(for: sessions)
        LCMultitaskSceneViewController.refreshHostIdleTimerState()
    }

    /// 对齐 LiveContainer 原生多窗口 / 手机后台卡片切换：
    /// 将指定多任务会话启动或迁移至独立的系统 UIWindowScene（在系统多任务后台展示为独立卡片，支持直接上滑切换与清理）。
    public func openInNativeWindow(sessionID: String) {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }

        let activity = NSUserActivity(activityType: Self.nativeWindowActivityType)
        activity.title = session.app.name
        activity.userInfo = ["sessionID": sessionID, "bundleId": session.app.folderName]

        let options = UIScene.ActivationRequestOptions()
        options._setRequestFullscreen(true)

        // 1. 若该会话已挂载至一个活跃的原生系统窗口，直接将其唤起至前台，避免拆离已有视图树
        if let existingWin = nativeWindows[sessionID], let existingSceneSession = existingWin.windowScene?.session {
            UIApplication.shared.requestSceneSessionActivation(existingSceneSession, userActivity: activity, options: options) { error in
                NSLog("[Multitask] ⚠️ 重新激活已有系统窗口失败 (%@): %@", session.app.name, error.localizedDescription)
            }
            return
        }

        // 2. 若系统后台仍有该会话关联的已打开 SceneSession（曾暂时断开），直接复用原卡片不重复建卡
        let existingOpenSession: UISceneSession? = {
            guard let pid = sceneSessionToSessionID.first(where: { $0.value == sessionID })?.key else { return nil }
            return UIApplication.shared.openSessions.first(where: { $0.persistentIdentifier == pid })
        }()

        GnoixMultitaskOverlayController.shared.dismissWindow(for: sessionID)
        session.isMaximized = true
        session.isMinimized = false
        session.sceneVC.isNativeWindow = true
        session.sceneVC.willMove(toParent: nil)
        session.sceneVC.view.removeFromSuperview()
        session.sceneVC.removeFromParent()

        UIApplication.shared.requestSceneSessionActivation(existingOpenSession, userActivity: activity, options: options) { error in
            NSLog("[Multitask] ⚠️ 请求独立系统窗口失败 (%@)，无缝降级至全屏/浮窗呈现: %@", session.app.name, error.localizedDescription)
            Task { @MainActor in
                session.sceneVC.isNativeWindow = false
                GnoixSwitcherPluginManager.shared.loadHostSwitcherPluginIfNeeded()
        GnoixMultitaskOverlayController.shared.ensureWindowAttached()
                GnoixMultitaskOverlayController.shared.present(session: session)
            }
        }
    }

    /// 由 SceneDelegate 在独立 UIWindowScene 连接时调用，将多任务会话挂载为该系统窗口的根视图控制器
    public func attachSessionToNativeScene(sessionID: String, windowScene: UIWindowScene) -> UIWindow? {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return nil }
        let win = UIWindow(windowScene: windowScene)
        windowScene.title = session.app.name
        let restoreActivity = NSUserActivity(activityType: Self.nativeWindowActivityType)
        restoreActivity.title = session.app.name
        restoreActivity.userInfo = ["sessionID": sessionID, "bundleId": session.app.folderName]
        windowScene.userActivity = restoreActivity

        win.backgroundColor = .systemBackground
        win.windowLevel = .normal
        session.sceneVC.isNativeWindow = true
        session.sceneVC.willMove(toParent: nil)
        session.sceneVC.view.removeFromSuperview()
        session.sceneVC.removeFromParent()
        win.rootViewController = session.sceneVC
        win.makeKeyAndVisible()
        nativeWindows[sessionID] = win
        let pid = windowScene.session.persistentIdentifier
        sceneSessionToSessionID[pid] = sessionID
        savePersistedNativeSceneRecord(
            PersistedNativeSceneRecord(sessionID: sessionID, bundleId: session.app.folderName, appName: session.app.name),
            for: pid
        )
        session.sceneVC.setSceneForeground(true)
        session.sceneVC.shouldSkipDebounceOnce = true
        session.sceneVC.updateSceneFrame(withDebounce: false)
        MultitaskBackgroundKeepAlive.shared.update(for: sessions)
        NSLog("[Multitask] 🪟 已将多任务会话挂载至独立系统窗口 (Native Window): app=%@", session.app.name)
        return win
    }

    /// 当用户划掉当前活跃卡片导致 iOS SpringBoard 强杀宿主进程后，用户再次切回其他残留卡片时：
    /// 若原会话仍在内存则 0 延迟秒切回；若宿主刚被重启则依据持久化记录自动在该卡片内重新拉起原应用，彻底告别卡片失效！
    public func restoreOrAttachSessionToNativeScene(
        sessionID: String?,
        bundleId: String?,
        persistentSceneIdentifier: String,
        windowScene: UIWindowScene
    ) -> UIWindow? {
        let record = persistedNativeSceneRecord(for: persistentSceneIdentifier)
        let resolvedSessionID = sessionID ?? sceneSessionToSessionID[persistentSceneIdentifier] ?? record?.sessionID
        let resolvedBundleId = bundleId ?? record?.bundleId

        // 1. 若宿主存活且该会话仍在运行，直接秒速重新挂载原画面
        if let sid = resolvedSessionID,
           let win = attachSessionToNativeScene(sessionID: sid, windowScene: windowScene) {
            return win
        }

        // 2. 若因划掉当前活跃卡片导致宿主进程被系统重启，自动按原卡片归属应用重建并挂载，无缝恢复卡片！
        guard resolvedSessionID != nil || resolvedBundleId != nil else { return nil }
        let containerMgr = GnoixContainerManager.shared
        if containerMgr.installedApps.isEmpty {
            GnoixContainerService.shared.scanInstalledApps()
        }
        guard let matchedApp = containerMgr.installedApps.first(where: { app in
            if let bid = resolvedBundleId, !bid.isEmpty, app.folderName == bid { return true }
            if let sid = resolvedSessionID, !sid.isEmpty, app.dataUUID == sid { return true }
            return false
        }) else {
            removePersistedNativeSceneRecord(for: persistentSceneIdentifier)
            return nil
        }

        let targetUUID = resolvedSessionID ?? matchedApp.dataUUID
        let sceneVC = makeSceneViewController(app: matchedApp, dataUUID: targetUUID)
        sceneVC.isNativeWindow = true
        sceneVC.scaleRatio = 1.0
        sceneVC.hideStatusBarInFullscreen = hideStatusBarInFullscreen
        sceneVC.keepAliveInBackground = true

        let session = GnoixMultitaskSession(id: targetUUID, app: matchedApp, sceneVC: sceneVC)
        session.isMaximized = true
        session.scaleRatio = 1.0
        session.keepAliveInBackground = true
        sessions.append(session)
        focusedSessionID = session.id

        NSLog("[Multitask] 🔄 宿主重启后已自动重建并恢复原生窗口卡片: app=%@, dataUUID=%@", matchedApp.name, targetUUID)
        return attachSessionToNativeScene(sessionID: targetUUID, windowScene: windowScene)
    }

    public func detachNativeWindowIfNeeded(for sessionID: String, destroyScene: Bool = true) {
        let persistentIDs = sceneSessionToSessionID.filter { $0.value == sessionID }.map(\.key)
        sceneSessionToSessionID = sceneSessionToSessionID.filter { $0.value != sessionID }
        if destroyScene {
            for pid in persistentIDs {
                removePersistedNativeSceneRecord(for: pid)
            }
        }
        let win = nativeWindows.removeValue(forKey: sessionID)
        if destroyScene {
            if let sceneSession = win?.windowScene?.session {
                removePersistedNativeSceneRecord(for: sceneSession.persistentIdentifier)
                UIApplication.shared.requestSceneSessionDestruction(sceneSession, options: nil) { _ in }
            } else {
                for pid in persistentIDs {
                    if let openSession = UIApplication.shared.openSessions.first(where: { $0.persistentIdentifier == pid }) {
                        UIApplication.shared.requestSceneSessionDestruction(openSession, options: nil) { _ in }
                    }
                }
            }
        }
        win?.rootViewController = nil
        win?.isHidden = true
    }

    public func terminateSession(_ sessionID: String, shouldDestroyScene: Bool = true) {
        detachNativeWindowIfNeeded(for: sessionID, destroyScene: shouldDestroyScene)
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return }
        session.isUserClosing = true
        session.sceneVC.isUserClosing = true
        if activePiPSessionId == sessionID || pipSession?.id == sessionID {
            stopPiP()
        }
        session.isRunning = false
        session.sceneVC.terminate()
        removeSessionIfPresent(sessionID)
    }

    public func terminateAllSessions() {
        let allIDs = sessions.map(\.id)
        for id in allIDs {
            terminateSession(id)
        }
    }

    private func removeSessionIfPresent(_ sessionID: String) {
        if activePiPSessionId == sessionID || pipSession?.id == sessionID {
            cleanupPiPAndRestoreView()
        }
        sessions.removeAll { $0.id == sessionID }
        GnoixMultitaskBridge.shared.notifySessionsChanged()
        if focusedSessionID == sessionID {
            focusedSessionID = sessions.last(where: { $0.isRunning && !$0.isMinimized })?.id
        }
        GnoixMultitaskOverlayController.shared.dismissWindow(for: sessionID)
        MultitaskBackgroundKeepAlive.shared.update(for: sessions)
        LCMultitaskSceneViewController.refreshHostIdleTimerState()
    }
}

extension GnoixMultitaskManager: AVPictureInPictureControllerDelegate {
    nonisolated private func runPiPOnMain(_ block: @MainActor @escaping () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(block)
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated(block)
            }
        }
    }

    nonisolated public func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        runPiPOnMain { [weak self] in
            guard let self, let session = self.pipSession,
                  let videoCallVC = self.pipVideoCallVC,
                  let wrapper = self.pipContentWrapperView else { return }

            self.savedKeepAliveBeforePiP = session.keepAliveInBackground
            session.keepAliveInBackground = true
            session.sceneVC.keepAliveInBackground = true
            session.isInPiP = true
            self.activePiPSessionId = session.id

            GnoixMultitaskOverlayController.shared.setPiPHidden(true, for: session.id)

            let sourceSize = session.sceneVC.view.bounds.size
            let validSize = (sourceSize.width > 10 && sourceSize.height > 10) ? sourceSize : CGSize(width: 320, height: 480)
            wrapper.frame = CGRect(origin: .zero, size: validSize)
            if session.sceneVC.usesHostingControllerAPI {
                videoCallVC.additionalSafeAreaInsets = session.sceneVC.view.safeAreaInsets
            }
            let contentView = session.sceneVC.contentView
            wrapper.addSubview(contentView)
            videoCallVC.preferredContentSize = validSize
            session.sceneVC.shouldIgnoreSceneUpdates = true

            self.pipBoundsObservation?.invalidate()
            self.pipBoundsObservation = videoCallVC.view.layer.observe(\.bounds, options: [.new, .initial]) { [weak wrapper] _, change in
                guard let wrapper, let rect = change.newValue, rect.width > 1, rect.height > 1 else { return }
                let baseW = max(wrapper.bounds.width, 1)
                let baseH = max(wrapper.bounds.height, 1)
                DispatchQueue.main.async {
                    wrapper.transform = CGAffineTransform(scaleX: rect.width / baseW, y: rect.height / baseH)
                }
            }
            GnoixMultitaskOverlayController.shared.exitTemporaryLandscapeFullscreenIfNeeded(for: session, animateIfVisible: false)
            GnoixMultitaskOverlayController.shared.syncSessionUI(session)
        }
    }

    nonisolated public func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        runPiPOnMain { [weak self] in
            guard let self, let session = self.pipSession else { return }
            session.sceneVC.shouldIgnoreSceneUpdates = false
            GnoixMultitaskOverlayController.shared.setPiPHidden(false, for: session.id)
        }
    }

    nonisolated public func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        runPiPOnMain { [weak self] in
            self?.cleanupPiPAndRestoreView()
        }
    }

    nonisolated public func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        runPiPOnMain { [weak self] in
            GnoixWriteContainerBootLog("❌ 启动系统画中画失败: \(error.localizedDescription)")
            self?.cleanupPiPAndRestoreView()
        }
    }
}

extension GnoixMultitaskManager {
    /// 读取子进程崩溃黑匣子 (由 LiveProcess 的 lp_recordCrashTrace 写入宿主 Documents)，
    /// 把"猜原因"变成"看堆栈"；同时归档到 Last 文件供「文件」App 排查。
    func consumeLiveProcessCrashTrace() -> String? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let url = docs.appendingPathComponent("GnoixLiveProcessCrash.txt")
        guard let raw = try? String(contentsOf: url, encoding: .utf8), !raw.isEmpty else { return nil }
        // 保留原文件并归档副本，避免自动重启/下次会话清理后用户在 Files App 找不到崩溃堆栈。
        let archiveURL = docs.appendingPathComponent("GnoixLiveProcessCrash_Last.txt")
        try? raw.write(to: archiveURL, atomically: true, encoding: .utf8)
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        let header = lines.filter {
            $0.hasPrefix("💥") || $0.contains("[CRASH-CTX]") || $0.contains("[CRASH-DQ]")
        }
        let addrFrames = lines.filter { $0.hasPrefix("#") && $0.contains("img=") }.prefix(8)
        let rawFrames = lines.filter { $0.hasPrefix("#") && !$0.contains("img=") }.prefix(10)
        let selected = addrFrames.isEmpty ? Array(rawFrames) : Array(addrFrames)
        let head = (header + selected).joined(separator: "\n")
        return head.isEmpty ? nil : head
    }
}

extension GnoixMultitaskManager: LCMultitaskSceneDelegate {
    @MainActor private static var retriedMmapSessionIDs: Set<String> = []

    nonisolated public func appSceneVC(_ vc: LCMultitaskSceneViewController, didInitializeWithError error: Error?) {
        Task { @MainActor in
            guard let session = self.sessions.first(where: { $0.sceneVC === vc }) else { return }
            session.isLoading = false
            if let error {
                let errMsg = error.localizedDescription
                // iOS 27 冷启动偶发 dlopen mmap(..., errno=2) 瞬态错误，第二次启动必通：自动静默重试一次，避免首开弹「未能运行」
                let isTransientMmapError = errMsg.contains("mmap(") && errMsg.contains("errno=2")
                if isTransientMmapError && !Self.retriedMmapSessionIDs.contains(session.id) {
                    Self.retriedMmapSessionIDs.insert(session.id)
                    let retryApp = session.app
                    let retryUUID = session.id
                    GnoixWriteContainerBootLog("🔄 捕获多任务首开瞬态 mmap(errno=2)，0.35s 后自动重试: \(retryApp.folderName)")
                    self.terminateSession(retryUUID)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        self.launchOrFocus(app: retryApp, dataUUID: retryUUID)
                    }
                    return
                }
                session.isRunning = false
                session.errorMessage = errMsg
                GnoixWriteContainerBootLog("❌ 多任务浮窗启动异常 (\(session.app.folderName)): \(errMsg)")
            } else {
                Self.retriedMmapSessionIDs.remove(session.id)
                session.isRunning = true
                session.errorMessage = nil
                GnoixWriteContainerBootLog("✅ 多任务浮窗场景就绪: app=\(session.app.folderName), pid=\(vc.pid), sceneID=\(vc.sceneID ?? "nil")")
            }
            GnoixMultitaskOverlayController.shared.syncSessionUI(session)
            GnoixMultitaskOverlayController.shared.sessionDidBecomeReady(session)
            GnoixMultitaskBridge.shared.notifySessionsChanged()
        }
    }

    nonisolated public func appSceneVCAppDidExit(_ vc: LCMultitaskSceneViewController) {
        Task { @MainActor in
            guard let session = self.sessions.first(where: { $0.sceneVC === vc }) else { return }
            self.detachNativeWindowIfNeeded(for: session.id)
            let lifespan = Date().timeIntervalSince(session.launchTimestamp)
            let exitReason = vc.lastExitReason ?? "未知"
            GnoixWriteContainerBootLog("ℹ️ 多任务子进程已退出: app=\(session.app.folderName), pid=\(vc.pid), 存活时间=\(String(format: "%.2f", lifespan))s, 原因=\(exitReason)")

            // 应用在后台被系统挂起/回收（无论是否开过保活、或保活定时超时后被系统回收）均属于正常现象：
            // 对齐 LiveContainer：不删除会话、不弹崩溃提示，保留卡片与快照；
            // 若回收前正是当前焦点应用，记录 ID 以便返回前台自动静默重启，其余卡片点击时用同一 dataUUID 原地拉起。
            let isInBackgroundContext = session.wasBackgroundedWithoutKeepAlive
                || session.sceneVC.isSuspendedToBackground
                || UIApplication.shared.applicationState == .background
                || GnoixMultitaskOverlayController.shared.didHostEnterBackground
            let backgroundTermination = !session.isUserClosing
                && self.multitaskMode != .nativeWindow
                && isInBackgroundContext
            if backgroundTermination {
                let wasFocusedVisible = (self.focusedSessionID == session.id && !session.isMinimized)
                session.isRunning = false
                session.isLoading = false
                session.errorMessage = nil
                session.isTerminatedInBackground = true
                if wasFocusedVisible {
                    self.lastBackgroundTerminatedFocusedSessionID = session.id
                }
                if self.focusedSessionID == session.id {
                    self.focusedSessionID = self.sessions.last(where: {
                        $0.id != session.id && $0.isRunning && !$0.isMinimized && !$0.isInPiP
                    })?.id
                }
                GnoixMultitaskOverlayController.shared.detachSceneViewController(for: session.id)
                GnoixMultitaskOverlayController.shared.syncSessionUI(session)
                GnoixMultitaskBridge.shared.notifySessionsChanged()
                MultitaskBackgroundKeepAlive.shared.update(for: self.sessions)
                LCMultitaskSceneViewController.refreshHostIdleTimerState()
                GnoixWriteContainerBootLog("💤 后台回收，保留卡片等待重开: app=\(session.app.folderName), dataUUID=\(session.id), wasFocused=\(wasFocusedVisible)")
                return
            }

            let shouldAutoRelaunch = self.autoRelaunchOnCrash && !session.isUserClosing && lifespan > 20.0
            let appToRelaunch = session.app
            let uuidToRelaunch = session.id

            // 「启动即夭折」窗口放宽到 10 秒：像企业微信这类 App 会先渲染出页面，
            // 3~4 秒后第一次导航栏布局/切换动画才踩到私有 KVC 崩掉，
            // 旧阈值 1.5s 会把这批真实崩溃静默丢掉，用户只看到闪退没有任何提示。
            if !session.isUserClosing && lifespan < 10.0 {
                let detail: String
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                let jitAbortFile = docs?.appendingPathComponent("Data/Application/\(session.id)/.gnoix_jit_abort")
                if let jf = jitAbortFile, FileManager.default.fileExists(atPath: jf.path) {
                    let abortReason = ((try? String(contentsOf: jf, encoding: .utf8)) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    try? FileManager.default.removeItem(at: jf)
                    if !abortReason.isEmpty && abortReason != "1" {
                        detail = "⚡️ 端内 JIT 激活未成功：\n\(abortReason)\n\n💡 您也可以长按该应用图标，在设置菜单中切换为【免 JIT 容器模式】启动。"
                    } else {
                        detail = "⚡️ 端内 JIT 激活未成功（系统拒绝或 CDTunnel 隧道被重置）。\n\n💡 解决方法：长按该应用图标，在设置菜单中切换为【免 JIT 容器模式】启动即可稳定运行。"
                    }
                } else if let crashTrace = consumeLiveProcessCrashTrace() {
                    detail = crashTrace
                } else if let rbsReason = vc.lastExitReason, !rbsReason.isEmpty {
                    detail = String(format: "子进程在 %.2f 秒内退出：%@", lifespan, rbsReason)
                } else if let message = session.errorMessage, !message.isEmpty {
                    detail = message
                } else {
                    detail = String(format: "子进程在 %.2f 秒内退出，且未留下崩溃黑匣子 (多为系统在 exec/签名校验阶段直接拒绝，或客态自行 exit)。", lifespan)
                }
                GnoixContainerManager.shared.alertMessage = "应用「\(session.app.name)」在多任务扩展中未能成功运行。\n\n\(detail)\n\n💡 可先用「经典单开模式」启动该应用，功能与性能不受影响。"
                GnoixContainerManager.shared.showingAlert = true
            }
            self.removeSessionIfPresent(session.id)

            if shouldAutoRelaunch {
                GnoixWriteContainerBootLog("🔄 检测到异常退出，正自动重启多任务会话: \(appToRelaunch.folderName)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                    self?.launchOrFocus(app: appToRelaunch, dataUUID: uuidToRelaunch)
                }
            }
        }
    }

    nonisolated public func appSceneVC(_ vc: LCMultitaskSceneViewController, didRequest orientation: UIInterfaceOrientation) {
        Task { @MainActor in
            guard let session = self.sessions.first(where: { $0.sceneVC === vc }) else { return }
            GnoixMultitaskOverlayController.shared.handleGuestOrientationRequest(orientation, for: session)
        }
    }

    nonisolated public func appSceneVCDidUpdateSystemAppearance(_ vc: LCMultitaskSceneViewController) {
        Task { @MainActor in
            guard self.sessions.contains(where: { $0.sceneVC === vc }) else { return }
            GnoixMultitaskOverlayController.shared.refreshSystemAppearance()
        }
    }
}
