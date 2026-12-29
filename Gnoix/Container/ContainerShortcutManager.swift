//
//  ContainerShortcutManager.swift
//  Gnoix
//
//  Created by Antigravity on 2026/11/9.
//  沙盒容器桌面快捷菜单与无缝直达切换管理器 (Home Screen Dynamic Quick Actions)
//

import UIKit
import Foundation

/// 沙盒容器桌面快捷菜单与极速直达协调器
@MainActor
public final class ContainerShortcutManager {
    public static let shared = ContainerShortcutManager()
    
    /// 快捷项动作类型定义
    public static let launchActionType = "cn.oily.gnoix.container.launch"
    public static let openContainerActionType = "cn.oily.gnoix.container.open"
    public static let returnHostActionType = "cn.oily.gnoix.container.return_host"
    public static let renewActionType = "cn.oily.gnoix.container.renew"
    
    /// 最近启动沙盒应用缓存 Key
    private let recentlyLaunchedKey = "Gnoix_RecentlyLaunchedContainers"
    /// 防重入：避免冷启动或连点时重复拉起一键续签
    private var lastRenewShortcutTriggerTime: TimeInterval = 0
    
    private init() {}
    
    // MARK: - 动态更新桌面快捷操作 (Home Screen Dynamic Quick Actions)
    
    /// 刷新桌面长按 Gnoix 图标展示的快捷菜单。
    /// 已按需求只保留「一键续签」，不再列出最近使用的沙盒应用。
    public func updateQuickActions(apps: [ContainerAppItem]? = nil) {
        let renewItem = UIApplicationShortcutItem(
            type: Self.renewActionType,
            localizedTitle: "一键续签",
            localizedSubtitle: "刷新宿主与已装应用的 7 天签名",
            icon: UIApplicationShortcutIcon(systemImageName: "arrow.triangle.2.circlepath"),
            userInfo: nil
        )

        UIApplication.shared.shortcutItems = [renewItem]
        NSLog("[ContainerShortcut] ✅ 桌面快捷菜单已更新（一键续签）")
    }
    
    /// 切换为沙盒运行模式下的快捷菜单：长按仅显示【返回 Gnoix 宿主】
    @objc public func switchToGuestQuickAction() {
        let returnItem = UIApplicationShortcutItem(
            type: Self.returnHostActionType,
            localizedTitle: "返回 Gnoix 宿主",
            localizedSubtitle: "退出当前沙盒应用，回到主界面",
            icon: UIApplicationShortcutIcon(systemImageName: "house.fill"),
            userInfo: nil
        )
        UIApplication.shared.shortcutItems = [returnItem]
        NSLog("[ContainerShortcut] 🔄 桌面快捷菜单已切换为 [返回宿主] 模式")
    }
    
    // MARK: - 响应并处理桌面快捷操作点击
    
    /// 处理从桌面快捷菜单触发的快捷指令动作
    /// - Parameter shortcutItem: 用户点击的快捷项
    /// - Returns: 是否被正确消费处理
    public func handleShortcutItem(_ shortcutItem: UIApplicationShortcutItem) -> Bool {
        NSLog("[ContainerShortcut] 收到快捷项触发: type=%@, title=%@", shortcutItem.type, shortcutItem.localizedTitle)
        
        if shortcutItem.type == Self.returnHostActionType {
            NSLog("[ContainerShortcut] 🏠 收到用户长按返回宿主请求，正在退出当前沙盒应用...")
            returnToHost()
            return true
        }
        
        if shortcutItem.type == Self.openContainerActionType {
            NotificationCenter.default.post(name: Notification.Name("SwitchToContainerTab"), object: nil)
            return true
        }

        if shortcutItem.type == Self.renewActionType {
            let now = Date().timeIntervalSince1970
            guard now - lastRenewShortcutTriggerTime > 2.0 else {
                NSLog("[ContainerShortcut] ⏭️ 忽略 2 秒内重复触发的一键续签快捷项")
                return true
            }
            lastRenewShortcutTriggerTime = now
            NSLog("[ContainerShortcut] 🔄 收到桌面快捷菜单续签请求，正在切至自签页并拉起一键续签...")
            Task { @MainActor in
                // 切到自签页，等待宿主窗口与 AutoSignView 首帧稳定挂载后再启动前台一键续签
                NotificationCenter.default.post(name: Notification.Name("SwitchToContainerTab"), object: nil)
                try? await Task.sleep(nanoseconds: 350_000_000)
                NotificationCenter.default.post(name: Notification.Name("SwitchToContainerTab"), object: nil)
                if !AutoSignManager.shared.isProcessing {
                    AutoSignManager.shared.runManualRenew()
                }
            }
            return true
        }
        
        guard shortcutItem.type == Self.launchActionType else {
            return false
        }
        
        let userInfo = shortcutItem.userInfo
        let folderName = (userInfo?["folderName"] as? String) ?? ""
        let bundleId = (userInfo?["bundleId"] as? String) ?? ""
        let dataUUID = (userInfo?["dataUUID"] as? String) ?? ""
        let appName = (userInfo?["name"] as? String) ?? shortcutItem.localizedTitle
        
        guard !folderName.isEmpty || !appName.isEmpty else {
            return false
        }
        
        NSLog("[ContainerShortcut] 🚀 准备丝滑直达启动沙盒应用: %@ (folder=%@)", appName, folderName)
        seamlessLaunchApp(folderName: folderName, dataUUID: dataUUID, bundleId: bundleId, fallbackName: appName)
        return true
    }
    
    // MARK: - 核心：丝滑无缝直达与跨应用切换
    
    /// 无缝、0 多余过渡直达启动指定的沙盒应用
    /// 判断桌面快捷项是否需要正常构建宿主界面后再执行（如「一键续签」「打开容器」或多任务拉起）。
    /// 只有经典单开杀进程交接或返回宿主才会在冷启动阶段提前拦截并跳过宿主 UI 构建。
    public func requiresHostInterface(_ shortcutItem: UIApplicationShortcutItem) -> Bool {
        if shortcutItem.type == Self.renewActionType || shortcutItem.type == Self.openContainerActionType {
            return true
        }
        return shouldLaunchShortcutInMultitask(shortcutItem)
    }

    /// 判断桌面快捷项是否应直接在当前宿主内通过多任务浮窗拉起（免杀进程重启宿主，对齐 LiveContainer）
    public func shouldLaunchShortcutInMultitask(_ shortcutItem: UIApplicationShortcutItem) -> Bool {
        guard shortcutItem.type == Self.launchActionType else { return false }
        guard !LCMachOHelper.isContainerGuestRunning() else { return false }
        guard GnoixMultitaskManager.shared.isMultitaskSupported else { return false }
        if let folderName = shortcutItem.userInfo?["folderName"] as? String {
            let mgr = GnoixContainerManager.shared
            if let matched = mgr.installedApps.first(where: { $0.folderName.caseInsensitiveCompare(folderName) == .orderedSame }) {
                return mgr.shouldUseMultitask(for: matched)
            }
        }
        return GnoixMultitaskManager.shared.preferMultitaskLaunch
    }

    public func seamlessLaunchApp(
        folderName: String,
        dataUUID: String? = nil,
        bundleId: String? = nil,
        fallbackName: String? = nil
    ) {
        // 对齐 LiveContainer：开启多任务模式（或该应用显式配置多任务）且当前在宿主进程内时，直接在前台拉起/聚焦多任务窗口，绝不重启宿主！
        if !LCMachOHelper.isContainerGuestRunning(),
           GnoixMultitaskManager.shared.isMultitaskSupported {
            let cleanFolder = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanBundle = (bundleId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanName = (fallbackName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let mgr = GnoixContainerManager.shared
            if mgr.installedApps.isEmpty {
                GnoixContainerService.shared.scanInstalledApps()
            }
            if let matched = mgr.installedApps.first(where: {
                (!cleanFolder.isEmpty && $0.folderName.caseInsensitiveCompare(cleanFolder) == .orderedSame) ||
                (!cleanBundle.isEmpty && $0.bundleId.caseInsensitiveCompare(cleanBundle) == .orderedSame) ||
                (!cleanName.isEmpty && $0.name.caseInsensitiveCompare(cleanName) == .orderedSame)
            }), mgr.shouldUseMultitask(for: matched) {
                Task { @MainActor in
                    NSLog("[ContainerShortcut] 🪟 多任务模式免重启直达启动/聚焦: %@", matched.name)
                    GnoixContainerService.shared.launchApp(matched)
                }
                return
            }
        }

        let defaults = UserDefaults.standard
        let currentSelected = defaults.string(forKey: UDKey.Container.selected)
        
        // 关键防护 1：如果当前进程本来就在前台，且运行的正巧是目标应用，直接保持当前运行无须重启
        if let currentSelected = currentSelected,
           !currentSelected.isEmpty,
           (currentSelected == folderName || currentSelected.replacingOccurrences(of: ".app", with: "") == folderName.replacingOccurrences(of: ".app", with: "")),
           LCMachOHelper.isContainerGuestRunning() {
            NSLog("[ContainerShortcut] 目标应用已在前台运行，保持当前会话，无需切换")
            return
        }
        
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let appsDir = docs.appendingPathComponent("Applications")
        
        // 1. 查找并解析目标应用的实际文件系统路径
        var resolvedFolderName = folderName
        var appBundleURL = appsDir.appendingPathComponent(resolvedFolderName)
        
        if !fm.fileExists(atPath: appBundleURL.path) {
            let withApp = resolvedFolderName.hasSuffix(".app") ? resolvedFolderName : "\(resolvedFolderName).app"
            let candidate = appsDir.appendingPathComponent(withApp)
            if fm.fileExists(atPath: candidate.path) {
                resolvedFolderName = withApp
                appBundleURL = candidate
            } else if let fallback = fallbackName, !fallback.isEmpty {
                if let matched = (try? fm.contentsOfDirectory(at: appsDir, includingPropertiesForKeys: nil))?.first(where: {
                    $0.deletingPathExtension().lastPathComponent == fallback || $0.lastPathComponent == fallback
                }) {
                    resolvedFolderName = matched.lastPathComponent
                    appBundleURL = matched
                }
            }
        }
        
        guard fm.fileExists(atPath: appBundleURL.path) else {
            NSLog("[ContainerShortcut] ❌ 未在沙盒目录找到目标应用: %@ (%@)", resolvedFolderName, fallbackName ?? "")
            return
        }
        
        // 2. 解析 LCAppInfo.plist 获取真实 LCDataUUID 与配置（统一经容器服务 / 官方 LCAppInfo 模型）
        let lcAppInfoURL = appBundleURL.appendingPathComponent("LCAppInfo.plist")
        guard fm.fileExists(atPath: lcAppInfoURL.path),
              var lcInfo = GnoixContainerService.shared.readAppInfo(folderName: resolvedFolderName) else {
            NSLog("[ContainerShortcut] ❌ LCAppInfo.plist 缺失")
            return
        }
        
        var resolvedDataUUID = dataUUID ?? ""
        if resolvedDataUUID.isEmpty {
            resolvedDataUUID = (lcInfo["LCDataUUID"] as? String) ?? ""
        }
        if resolvedDataUUID.isEmpty {
            resolvedDataUUID = UUID().uuidString
            lcInfo["LCDataUUID"] = resolvedDataUUID
        }
        
        let resolvedBundleID = bundleId?.isEmpty == false ? bundleId! : ((lcInfo["LCOrignalBundleIdentifier"] as? String) ?? "cn.oily.container.app")
        
        // 3. 准备数据目录与运行环境（纯本地毫秒级操作）
        let dataDir = docs.appendingPathComponent("Data/Application")
        _ = try? GnoixContainerManager.createContainerDataDirectory(uuid: resolvedDataUUID, bundleId: resolvedBundleID, baseDirectory: dataDir, fileManager: fm)
        
        // 确保 Documents/Tweaks 与 TweakLoader 软链接存在
        let tweaksDir = docs.appendingPathComponent("Tweaks")
        try? fm.createDirectory(at: tweaksDir, withIntermediateDirectories: true)
        let tweakLoaderSymlink = tweaksDir.appendingPathComponent("TweakLoader.dylib")
        let bundleTweakLoader = Bundle.main.bundleURL.appendingPathComponent("Frameworks/TweakLoader.dylib")
        if fm.fileExists(atPath: bundleTweakLoader.path) {
            try? fm.removeItem(at: tweakLoaderSymlink)
            try? fm.createSymbolicLink(at: tweakLoaderSymlink, withDestinationURL: bundleTweakLoader)
        }
        
        // 第 3 批 hotd0g：停写 Documents/pass.txt 与 Documents/cert.p12 明文双文件轨（证书保留 UD/Keychain 轨），
        // 仅同步非秘密的 embedded.mobileprovision。
        GnoixContainerManager.cleanupLegacyCertificateFiles()
        let provPath = GnoixContainerManager.shared.getEffectiveContainerProvisionPath()
        let docProv = docs.appendingPathComponent("embedded.mobileprovision")
        try? fm.removeItem(at: docProv)
        try? fm.copyItem(atPath: provPath, toPath: docProv.path)
        
        // 4. 同步挂载应用插件配置
        let appTweaksDir = appBundleURL.appendingPathComponent("Tweaks", isDirectory: true)
        var hasEnabledTweaks = false
        if let items = try? fm.contentsOfDirectory(atPath: appTweaksDir.path) {
            for item in items {
                if item.lowercased().hasSuffix(".dylib") && !item.lowercased().hasSuffix(".disabled") {
                    hasEnabledTweaks = true
                    break
                }
            }
        }
        if hasEnabledTweaks {
            lcInfo[UDKey.Container.tweakFolder] = appTweaksDir.path
        } else {
            lcInfo.removeValue(forKey: UDKey.Container.tweakFolder)
        }
        // 同步公共插件清单（含「适用所有应用」全局插件）
        if let matchedApp = GnoixContainerManager.shared.installedApps.first(where: { $0.folderName == resolvedFolderName }) {
            let sharedPaths = GnoixContainerManager.shared.enabledSharedTweakPaths(for: matchedApp)
            if !sharedPaths.isEmpty {
                lcInfo[UDKey.Container.sharedTweaks] = sharedPaths
            } else {
                lcInfo.removeValue(forKey: UDKey.Container.sharedTweaks)
            }
        }
        
        // 5. 更新 LCAppInfo.plist（安全模式仅认独立开关 GnoixUserSafeMode，避免被内部 dontInjectTweakLoader=true 误伤）
        let isUserCustomCompat = (lcInfo["GnoixUserCustomCompat"] as? Bool) == true
        let userSafeMode = (lcInfo["GnoixUserSafeMode"] as? Bool) == true
        lcInfo["dontInjectTweakLoader"] = true
        lcInfo["dontLoadTweakLoader"] = userSafeMode
        if isUserCustomCompat || (lcInfo["GnoixUserExplicitHideLC"] as? Bool) == true {
            lcInfo["hideLiveContainer"] = (lcInfo["hideLiveContainer"] as? Bool) ?? false
            lcInfo["doUseLCBundleId"] = isUserCustomCompat ? ((lcInfo["doUseLCBundleId"] as? Bool) ?? false) : false
        } else {
            lcInfo["hideLiveContainer"] = false
            lcInfo["doUseLCBundleId"] = false
            if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let appDir = docs.appendingPathComponent("Applications").appendingPathComponent(resolvedFolderName)
                if let plistData = try? Data(contentsOf: appDir.appendingPathComponent("Info.plist")),
                   let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any],
                   let execName = plist["CFBundleExecutable"] as? String, !execName.isEmpty {
                    let execPath = appDir.appendingPathComponent(execName).path
                    _ = GnoixContainerManager.applyAutoSpoofSDKVersionIfNeeded(
                        to: &lcInfo,
                        executablePath: execPath
                    )
                }
            }
        }
        // 已有应用保留历史文件选择器兼容选择；未设置的新应用保持官方默认关闭。
        let userFixPicker = (lcInfo["fixFilePicker"] as? Bool) ?? false
        lcInfo["fixFilePicker"] = userFixPicker
        lcInfo["fixFilePickerNew"] = (lcInfo["fixFilePickerNew"] as? Bool) ?? userFixPicker
        lcInfo["doSymlinkInbox"] = (lcInfo["doSymlinkInbox"] as? Bool) ?? userFixPicker
        _ = GnoixContainerService.shared.writeAppInfo(folderName: resolvedFolderName, info: lcInfo)
        
        // 6. 记录最近启动应用以持续优化桌面菜单排序
        recordAppLaunch(folderName: resolvedFolderName)
        
        // 6. 原子写入启动凭据至 UserDefaults 与不受隔离的物理文件
        let requestID = UUID().uuidString
        let now = Date().timeIntervalSince1970
        // 与侧边栏同一套写入手册：覆盖 LiveContainer 各 defaults 域 + 真实宿主 Documents
        LCMachOHelper.writeLaunchHandoff(toHost: resolvedFolderName,
                                         dataUUID: resolvedDataUUID,
                                         requestID: requestID,
                                         timestamp: now,
                                         needInternalJIT: false,
                                         ignoreJIT: true)
        
        GnoixWriteContainerBootLog("⚡️ [桌面快捷直达] 目标=\(resolvedFolderName), requestID=\(requestID), 即将丝滑交接...")
        NSLog("[ContainerShortcut] ⚡️ [桌面快捷直达] 即将进行丝滑交接: %@", resolvedFolderName)
        
        // 7. 丝滑交接：通知 SpringBoard 冷启或平滑切换，直接进入目标应用
        // 零多余过渡、零弹窗、零 HUD，交接给 SpringBoard 原生切换动画
        LCMachOHelper.relaunchHostApp()
    }
    
    // MARK: - 最近使用应用记录 (MRU)

    private func getRecentlyLaunchedFolders() -> [String] {
        return UserDefaults.standard.stringArray(forKey: recentlyLaunchedKey) ?? []
    }

    public func recordAppLaunch(folderName: String) {
        guard !folderName.isEmpty else { return }
        var list = getRecentlyLaunchedFolders()
        list.removeAll(where: { $0 == folderName })
        list.insert(folderName, at: 0)
        if list.count > 10 {
            list = Array(list.prefix(10))
        }
        UserDefaults.standard.set(list, forKey: recentlyLaunchedKey)
        UserDefaults.standard.synchronize()
    }
    
    // MARK: - 返回宿主主界面
    
    @objc public func returnToHost() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: UDKey.Container.selected)
        defaults.removeObject(forKey: UDKey.Container.selectedContainer)
        defaults.removeObject(forKey: UDKey.Container.lastLaunchDataUUID)
        defaults.removeObject(forKey: UDKey.Container.launchRequestID)
        defaults.removeObject(forKey: UDKey.Container.launchRequestTime)
        defaults.synchronize()
        
        let docs = LCMachOHelper.realHostDocumentsDirectory()
        if !docs.isEmpty {
            let nextLaunchPath = (docs as NSString).appendingPathComponent("next_launch_container.plist")
            try? FileManager.default.removeItem(atPath: nextLaunchPath)
            let flagPath = (docs as NSString).appendingPathComponent("container_launch_in_progress.flag")
            try? FileManager.default.removeItem(atPath: flagPath)
        }
        
        // 恢复桌面快捷方式为应用列表
        updateQuickActions(apps: GnoixContainerManager.shared.installedApps)
        
        NSLog("[ContainerShortcut] 🏠 正在重启交接，直接进入宿主主界面...")
        GnoixWriteContainerBootLog("🏠 用户通过长按快捷键请求返回宿主，正在交接回到主界面...")
        LCMachOHelper.relaunchHostApp()
    }
}
