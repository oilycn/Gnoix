//
//  ModulePluginLoader.swift
//  PluginHost
//
//  通用运行时插件加载器：扫描 → 校验 → 禁用过滤 → 递归重签 → 依赖预载 → dlopen → 取入口类 → 注册。
//
//  设计约束：
//  1. iOS 非越狱环境下未签名/异签的动态库 dlopen 会 errno=1 直接 SIGKILL，
//     所以外部插件加载前必须用宿主证书递归重签（复用 ZSignBridge.signContainerMachOFiles）。
//  2. Swift 无稳定 ABI，插件必须匹配宿主契约版本；用 apiVersion 闸门拒绝不匹配的插件。
//  3. 外部插件优先于内嵌插件：支持用户单独安装/覆盖/升级任意第三方或官方插件。
//  4. 兼容任意第三方依赖：插件可自带私有 Frameworks/*.framework，加载器会自动重签并加载。
//

import Foundation
import Combine
import CryptoKit
import Darwin
import MachO
import Security
import GnoixPluginKit
import ZIPFoundation

public struct GnoixPluginRecord: Identifiable, Equatable {
    public enum Source: String, Equatable {
        case embedded
        case installed

        public var label: String {
            switch self {
            case .embedded: return "内置"
            case .installed: return "外部安装"
            }
        }
    }

    public let id: String
    public let name: String
    public let version: String
    public let apiVersion: Int
    public let entryClass: String
    public let author: String?
    public let details: String?
    public let updateURL: String?
    public let source: Source
    public let directory: URL
    public var isEnabled: Bool
    public var outcome: GnoixPluginLoadOutcome

    public static func == (lhs: GnoixPluginRecord, rhs: GnoixPluginRecord) -> Bool {
        lhs.id == rhs.id &&
        lhs.version == rhs.version &&
        lhs.updateURL == rhs.updateURL &&
        lhs.source == rhs.source &&
        lhs.isEnabled == rhs.isEnabled &&
        lhs.outcome.description == rhs.outcome.description
    }
}

public enum GnoixPluginInstallError: LocalizedError {
    case invalidPackage(String)
    case incompatibleAPI(pluginVersion: Int, hostVersion: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidPackage(let msg):
            return "无效的插件包：\(msg)"
        case .incompatibleAPI(let pluginVersion, let hostVersion):
            return "插件契约版本不兼容（插件 API v\(pluginVersion)，当前宿主 API v\(hostVersion)）"
        }
    }
}

@MainActor
public final class ModulePluginLoader: ObservableObject {
    public static let shared = ModulePluginLoader()

    /// 契约版本：GnoixPluginKit 不兼容变更时 +1
    public static let apiVersion = 1

    private static let disabledPluginsDefaultsKey = "GnoixDisabledPluginIDs"
    private static let pendingRemoveEmbeddedPluginsDefaultsKey = "GnoixPendingRemoveEmbeddedPluginIDs"

    /// 已发现及加载的插件记录（供插件管理 UI 展示）
    @Published public private(set) var records: [GnoixPluginRecord] = []

    /// 插件配置是否已变更、需要重启生效
    @Published public var needsRestartToApplyChanges: Bool = false

    /// 最近一次安装插件后若未能完成本地重签的提示文案（供 UI 在导入成功弹窗中补充引导）
    @Published public private(set) var lastInstallResignNotice: String? = nil

    /// 分发证书（Ad-Hoc / Enterprise）模式下标记待从宿主 Bundle 内移除的内嵌插件 ID
    @Published public private(set) var pendingRemoveEmbeddedPluginIDs: Set<String>

    /// 当前宿主是否因缺少 `get-task-allow`（分发证书）而必须将插件内嵌进 `Gnoix.app/Frameworks/` 后再加载
    public var requiresBundleEmbedToLoadPlugins: Bool {
        SigningEngine.shared.isHostDistributionSigned
    }

    private init() {
        let savedPendingRemove = UserDefaults.standard.stringArray(forKey: Self.pendingRemoveEmbeddedPluginsDefaultsKey) ?? []
        self.pendingRemoveEmbeddedPluginIDs = Set(savedPendingRemove)
    }

    // MARK: - 目录与状态

    /// 插件根目录：Documents/Plugins
    public var pluginsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("Plugins", isDirectory: true)
    }

    /// 已加载的 handle，避免重复 dlopen / 过早被卸载
    private var loadedHandles: [String: UnsafeMutableRawPointer] = [:]
    private var loadedDependencyHandles: [String: UnsafeMutableRawPointer] = [:]
    /// 按需懒加载插件（首屏不阻塞主线程，首次进入对应模块/详情页时再加载）
    private static let lazyOnDemandPluginIDs: Set<String> = ["tvbox-runtime"]
    /// 延迟加载插件的附加元信息侧表（不改动 GnoixPluginManifest 结构体布局，保持 ABI 兼容）
    private struct DeferredPluginMeta: Sendable {
        let lazyLoad: Bool
        let targetModuleID: String?
        let loadingTitle: String?
    }
    private var deferredPluginMetaByID: [String: DeferredPluginMeta] = [:]
    private var deferredPlugins: [String: (manifest: GnoixPluginManifest, directory: URL, source: GnoixPluginRecord.Source)] = [:]
    /// 冷启动轻量预判需要异步重签的常规外部插件 ID（首帧显示后立即后台并发预热，区别于按需懒加载的 tvbox-runtime）
    private var eagerBackgroundPluginIDs: Set<String> = []
    private var deferredLoadTasks: [String: Task<Bool, Never>] = [:]

    /// 判断插件是否应按需延迟加载（优先读 manifest 可选字段，其次兼容历史 tvbox-runtime）
    private func isLazyOnDemandPlugin(id: String) -> Bool {
        if let meta = deferredPluginMetaByID[id] {
            return meta.lazyLoad
        }
        return Self.lazyOnDemandPluginIDs.contains(id)
    }

    /// 返回指定模块所依赖且当前仍待加载的延迟插件 ID（无则返回 nil）
    public func pendingDeferredPluginID(forModuleID moduleID: String) -> String? {
        for (pluginID, _) in deferredPlugins {
            let target = deferredPluginMetaByID[pluginID]?.targetModuleID
                ?? (pluginID == "tvbox-runtime" ? GnoixBuiltinModuleID.yingmu : nil)
            if target == moduleID, isDeferredPluginPending(id: pluginID) {
                return pluginID
            }
        }
        for (pluginID, _) in deferredLoadTasks {
            let target = deferredPluginMetaByID[pluginID]?.targetModuleID
                ?? (pluginID == "tvbox-runtime" ? GnoixBuiltinModuleID.yingmu : nil)
            if target == moduleID, isDeferredPluginPending(id: pluginID) {
                return pluginID
            }
        }
        return nil
    }

    /// 延迟插件加载等待文案
    public func deferredLoadingTitle(forPluginID id: String) -> String {
        if let title = deferredPluginMetaByID[id]?.loadingTitle, !title.isEmpty {
            return title
        }
        if id == "tvbox-runtime" {
            return "正在准备影核运行时…"
        }
        if let name = deferredPlugins[id]?.manifest.name ?? records.first(where: { $0.id == id })?.name, !name.isEmpty {
            return "正在准备 \(name)…"
        }
        return "正在准备运行时组件…"
    }

    /// 触发指定模块依赖的延迟插件在后台异步加载
    public func ensureDeferredPluginsLoaded(forModuleID moduleID: String) {
        if let pluginID = pendingDeferredPluginID(forModuleID: moduleID) {
            Task { [weak self] in
                _ = await self?.ensureDeferredPluginLoadedAsync(id: pluginID)
            }
        }
    }

    /// 查询指定延迟插件是否仍待加载或正在后台加载中
    public func isDeferredPluginPending(id: String) -> Bool {
        loadedHandles[id] == nil && (deferredPlugins[id] != nil || deferredLoadTasks[id] != nil)
    }

    /// 已禁用的插件 ID 集合
    public var disabledPluginIDs: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: Self.disabledPluginsDefaultsKey) ?? [])
    }

    public func isPluginEnabled(id: String) -> Bool {
        !disabledPluginIDs.contains(id)
    }

    public func setPluginEnabled(_ enabled: Bool, id: String) {
        var set = disabledPluginIDs
        if enabled {
            set.remove(id)
        } else {
            set.insert(id)
        }
        UserDefaults.standard.set(Array(set).sorted(), forKey: Self.disabledPluginsDefaultsKey)
        if let idx = records.firstIndex(where: { $0.id == id }) {
            records[idx].isEnabled = enabled
        }
        needsRestartToApplyChanges = true
    }

    public var loadedCount: Int {
        records.filter { $0.outcome.isLoaded }.count
    }

    /// 已加载且未在本次会话被关闭的插件数。
    /// 用户关闭插件后进程内模块仍在内存中，但开关已生效为“重启后卸载”，
    /// 因此计数必须把 isEnabled 算进去，否则界面会出现“已关闭却仍计入已加载”的矛盾。
    public var enabledLoadedCount: Int {
        records.filter { $0.isEnabled && $0.outcome.isLoaded }.count
    }

    // MARK: - 分发证书内嵌插件状态与暂存查询

    public func togglePendingRemoveEmbeddedPlugin(id: String) {
        var next = pendingRemoveEmbeddedPluginIDs
        if next.contains(id) {
            next.remove(id)
        } else {
            next.insert(id)
        }
        pendingRemoveEmbeddedPluginIDs = next
        UserDefaults.standard.set(Array(next).sorted(), forKey: Self.pendingRemoveEmbeddedPluginsDefaultsKey)
        needsRestartToApplyChanges = true
        refreshDiscoveredRecords()
    }

    public func clearPendingRemoveEmbeddedPluginIDs() {
        guard !pendingRemoveEmbeddedPluginIDs.isEmpty else { return }
        pendingRemoveEmbeddedPluginIDs = []
        UserDefaults.standard.removeObject(forKey: Self.pendingRemoveEmbeddedPluginsDefaultsKey)
    }

    private func pruneCompletedRemovals(embeddedIDs: Set<String>) {
        let pruned = pendingRemoveEmbeddedPluginIDs.intersection(embeddedIDs)
        if pruned != pendingRemoveEmbeddedPluginIDs {
            pendingRemoveEmbeddedPluginIDs = pruned
            UserDefaults.standard.set(Array(pruned).sorted(), forKey: Self.pendingRemoveEmbeddedPluginsDefaultsKey)
        }
    }

    /// 扫描 `Documents/Plugins/` 下暂存的外部插件包（供常规加载或分发模式下内嵌打包）
    public func stagedExternalPlugins() -> [(manifest: GnoixPluginManifest, directory: URL)] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: pluginsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var items: [(GnoixPluginManifest, URL)] = []
        var seen = Set<String>()
        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue else { continue }
            guard let manifest = readManifest(in: entry), !seen.contains(manifest.id) else { continue }
            seen.insert(manifest.id)
            items.append((manifest, entry))
        }
        return items
    }

    /// 扫描当前运行宿主 `Gnoix.app/Frameworks/` 内嵌的插件框架
    public func embeddedPlugins() -> [(manifest: GnoixPluginManifest, directory: URL)] {
        var items: [(GnoixPluginManifest, URL)] = []
        var seen = Set<String>()
        for dir in embeddedPluginDirectories() {
            guard let manifest = readEmbeddedManifest(in: dir), !seen.contains(manifest.id) else { continue }
            seen.insert(manifest.id)
            items.append((manifest, dir))
        }
        return items
    }

    /// 汇总在分发证书（Ad-Hoc）模式下等待「内嵌并重签覆盖安装」生效的增改/移除列表
    public func pendingBundleEmbedSummary() -> (toAddOrUpdate: [GnoixPluginManifest], toRemove: [GnoixPluginManifest]) {
        let embedded = embeddedPlugins()
        let embeddedMap = Dictionary(uniqueKeysWithValues: embedded.map { ($0.manifest.id, $0.manifest) })
        let staged = stagedExternalPlugins()

        let toAddOrUpdate = staged.compactMap { item -> GnoixPluginManifest? in
            if let cur = embeddedMap[item.manifest.id], cur.version == item.manifest.version {
                return nil
            }
            return item.manifest
        }
        let toRemove = embedded.compactMap { item -> GnoixPluginManifest? in
            pendingRemoveEmbeddedPluginIDs.contains(item.manifest.id) ? item.manifest : nil
        }
        return (toAddOrUpdate, toRemove)
    }

    public var hasPendingBundleEmbedChanges: Bool {
        guard requiresBundleEmbedToLoadPlugins else { return false }
        let summary = pendingBundleEmbedSummary()
        return !summary.toAddOrUpdate.isEmpty || !summary.toRemove.isEmpty
    }

    /// 删除指定 ID 在 Documents/Plugins 中的暂存/源库副本（用于确认卸载插件后清理，避免下次内嵌复活）。
    public func removeStagedPlugins(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let fm = FileManager.default
        for item in stagedExternalPlugins() where ids.contains(item.manifest.id) {
            try? fm.removeItem(at: item.directory)
        }
        refreshDiscoveredRecords()
    }

    /// 将暂存插件框架写入目标 .app/Frameworks（供宿主更新签名时自动保留插件，或内嵌重签流程复用）。
    /// 会自动展平 `<Plugin>.framework/Frameworks/` 私有依赖、清理旧签名与写入 GnoixPlugin* 元数据。
    nonisolated public static func embedStagedPluginFrameworks(
        stagedPlugins: [(manifest: GnoixPluginManifest, directory: URL)],
        removingIDs: Set<String> = [],
        into appBundleURL: URL
    ) throws -> [String] {
        let fm = FileManager.default
        let appFrameworksURL = appBundleURL.appendingPathComponent("Frameworks", isDirectory: true)
        try fm.createDirectory(at: appFrameworksURL, withIntermediateDirectories: true)

        // 1. 移除已标记卸载的原有内嵌插件框架
        if !removingIDs.isEmpty,
           let fwItems = try? fm.contentsOfDirectory(at: appFrameworksURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for fwURL in fwItems where fwURL.pathExtension == "framework" {
                let plistURL = fwURL.appendingPathComponent("Info.plist")
                if let data = try? Data(contentsOf: plistURL),
                   let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                   let pid = plist["GnoixPluginID"] as? String,
                   removingIDs.contains(pid) {
                    try? fm.removeItem(at: fwURL)
                }
            }
        }

        let hostCoreFrameworkNames: Set<String> = [
            "GnoixHostUI.framework",
            "GnoixPluginKit.framework",
            "Kingfisher.framework",
            "ZIPFoundation.framework",
            "LiveContainerShared.framework",
            "IDevice.framework",
            "SideInstallerFFI.framework",
            "Pods_Gnoix.framework",
            "Pods_GnoixPluginKit.framework"
        ]

        var embeddedNames: [String] = []
        for (manifest, stagedDir) in stagedPlugins where !removingIDs.contains(manifest.id) {
            let sourceFrameworkURL: URL? = {
                if stagedDir.pathExtension == "framework" { return stagedDir }
                let children = try? fm.contentsOfDirectory(at: stagedDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                return children?.first(where: { $0.pathExtension == "framework" })
            }()
            guard let srcFW = sourceFrameworkURL else {
                throw NSError(domain: "GnoixEmbedPlugin", code: 21, userInfo: [
                    NSLocalizedDescriptionKey: "插件「\(manifest.name)」不是 .framework 结构，无法内嵌到 App 包中。"
                ])
            }

            // 若新包已自带同 ID 且版本不低于暂存库的插件（例如未来官方包内置），不降级覆盖
            if let existingItems = try? fm.contentsOfDirectory(at: appFrameworksURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                var shouldSkipByBundledVersion = false
                for item in existingItems where item.pathExtension == "framework" {
                    guard let data = try? Data(contentsOf: item.appendingPathComponent("Info.plist")),
                          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                          let pid = plist["GnoixPluginID"] as? String,
                          pid.caseInsensitiveCompare(manifest.id) == .orderedSame else { continue }
                    let existingVersion = (plist["CFBundleShortVersionString"] as? String) ?? "0"
                    if existingVersion.compare(manifest.version, options: .numeric) != .orderedAscending {
                        shouldSkipByBundledVersion = true
                    }
                    break
                }
                if shouldSkipByBundledVersion { continue }
            }

            // 清理旧同名 framework 或同 GnoixPluginID 的旧框架
            if let existingFWs = try? fm.contentsOfDirectory(at: appFrameworksURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for item in existingFWs where item.pathExtension == "framework" {
                    if item.lastPathComponent.caseInsensitiveCompare(srcFW.lastPathComponent) == .orderedSame {
                        try? fm.removeItem(at: item)
                        continue
                    }
                    let plistURL = item.appendingPathComponent("Info.plist")
                    if let data = try? Data(contentsOf: plistURL),
                       let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                       let pid = plist["GnoixPluginID"] as? String,
                       pid.caseInsensitiveCompare(manifest.id) == .orderedSame {
                        try? fm.removeItem(at: item)
                    }
                }
            }

            let dstFW = appFrameworksURL.appendingPathComponent(srcFW.lastPathComponent, isDirectory: true)
            try fm.copyItem(at: srcFW, to: dstFW)

            for junk in ["_CodeSignature", "Headers", "PrivateHeaders", "Modules", ".gnoix_sign_stamp"] {
                let junkURL = dstFW.appendingPathComponent(junk)
                if fm.fileExists(atPath: junkURL.path) {
                    try? fm.removeItem(at: junkURL)
                }
            }

            // 展平 <Plugin>.framework/Frameworks/ 到 Gnoix.app/Frameworks/
            let nestedDepsURL = dstFW.appendingPathComponent("Frameworks", isDirectory: true)
            if fm.fileExists(atPath: nestedDepsURL.path),
               let depItems = try? fm.contentsOfDirectory(at: nestedDepsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for dep in depItems where !hostCoreFrameworkNames.contains(dep.lastPathComponent) {
                    let targetDep = appFrameworksURL.appendingPathComponent(dep.lastPathComponent, isDirectory: true)
                    if !fm.fileExists(atPath: targetDep.path) {
                        try? fm.copyItem(at: dep, to: targetDep)
                        try? fm.removeItem(at: targetDep.appendingPathComponent("_CodeSignature"))
                        if targetDep.pathExtension == "dylib" {
                            chmod(targetDep.path, 0o755)
                        } else {
                            let depBase = targetDep.deletingPathExtension().lastPathComponent
                            let depExec = targetDep.appendingPathComponent(depBase)
                            if fm.fileExists(atPath: depExec.path) {
                                chmod(depExec.path, 0o755)
                            }
                        }
                    }
                }
                try? fm.removeItem(at: nestedDepsURL)
            }

            // 同步写入 GnoixPlugin* 元数据键
            let fwPlistURL = dstFW.appendingPathComponent("Info.plist")
            if let plistData = try? Data(contentsOf: fwPlistURL),
               var plist = (try? PropertyListSerialization.propertyList(from: plistData, options: .mutableContainersAndLeaves, format: nil)) as? [String: Any] {
                plist["GnoixPluginID"] = manifest.id
                plist["GnoixPluginName"] = manifest.name
                plist["CFBundleShortVersionString"] = manifest.version
                plist["GnoixPluginAPIVersion"] = manifest.apiVersion
                plist["GnoixPluginEntryClass"] = manifest.entryClass
                if let updateURL = manifest.updateURL, !updateURL.isEmpty {
                    plist["GnoixPluginUpdateURL"] = updateURL
                }
                if let author = manifest.author, !author.isEmpty {
                    plist["GnoixPluginAuthor"] = author
                }
                if let details = manifest.details, !details.isEmpty {
                    plist["GnoixPluginDescription"] = details
                }
                if let updatedPlist = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                    try? updatedPlist.write(to: fwPlistURL)
                }
            }

            let fwBase = dstFW.deletingPathExtension().lastPathComponent
            let fwExec = dstFW.appendingPathComponent(fwBase)
            if fm.fileExists(atPath: fwExec.path) {
                chmod(fwExec.path, 0o755)
            }
            embeddedNames.append(dstFW.lastPathComponent)
        }
        return embeddedNames
    }

    // MARK: - 扫描

    /// 扫描所有插件来源：
    /// - 开发证书模式：先 `Documents/Plugins/`（热替换覆盖），再 `Gnoix.app/Frameworks/` 内嵌框架；
    /// - 分发证书（Ad-Hoc / Enterprise）模式：优先 `Gnoix.app/Frameworks/` 内嵌框架，清理与已内嵌同版本的冗余暂存，仅保留尚未内嵌的新插件/更新。
    public func discover() -> [(manifest: GnoixPluginManifest, directory: URL, source: GnoixPluginRecord.Source)] {
        var found: [(GnoixPluginManifest, URL, GnoixPluginRecord.Source)] = []
        var seen = Set<String>()
        let fm = FileManager.default

        if requiresBundleEmbedToLoadPlugins {
            var embeddedVersions: [String: String] = [:]
            for dir in embeddedPluginDirectories() {
                if let manifest = readEmbeddedManifest(in: dir), !seen.contains(manifest.id) {
                    seen.insert(manifest.id)
                    embeddedVersions[manifest.id] = manifest.version
                    found.append((manifest, dir, .embedded))
                }
            }
            if let entries = try? fm.contentsOfDirectory(
                at: pluginsDirectory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) {
                for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue else { continue }
                    guard let manifest = readManifest(in: entry) else { continue }
                    if embeddedVersions[manifest.id] == manifest.version {
                        // 保留 Documents/Plugins 中的副本作为“插件源库”：
                        // 分发证书宿主后续覆盖更新时会替换整个 Gnoix.app，内嵌框架会丢失；
                        // 保留源库后可在新版本中自动重新内嵌，或至少保留为待内嵌状态，避免插件彻底消失。
                        continue
                    }
                    if !seen.contains(manifest.id) {
                        seen.insert(manifest.id)
                        found.append((manifest, entry, .installed))
                    }
                }
            }
            return found
        }

        // 1. 用户安装：Documents/Plugins/*（优先，便于独立安装或热替换更新）
        if let entries = try? fm.contentsOfDirectory(
            at: pluginsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue else { continue }
                guard let manifest = readManifest(in: entry), !seen.contains(manifest.id) else { continue }
                seen.insert(manifest.id)
                found.append((manifest, entry, .installed))
            }
        }

        // 2. App 内嵌：Gnoix.app/Frameworks/*.framework（Info.plist 带 GnoixPlugin* 键）
        for dir in embeddedPluginDirectories() {
            if let manifest = readEmbeddedManifest(in: dir), !seen.contains(manifest.id) {
                seen.insert(manifest.id)
                found.append((manifest, dir, .embedded))
            }
        }

        return found
    }

    /// 仅刷新记录列表（不执行 dlopen），用于导入或删除插件后更新 UI
    public func refreshDiscoveredRecords() {
        let existingByID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        let discovered = discover()
        let embeddedIDs = Set(discovered.filter { $0.source == .embedded }.map { $0.manifest.id })
        pruneCompletedRemovals(embeddedIDs: embeddedIDs)
        var updated: [GnoixPluginRecord] = []

        for item in discovered.sorted(by: { $0.manifest.id < $1.manifest.id }) {
            let m = item.manifest
            let enabled = isPluginEnabled(id: m.id)
            let outcome: GnoixPluginLoadOutcome
            if let existing = existingByID[m.id], existing.directory == item.directory {
                outcome = existing.outcome
            } else if item.source == .installed && requiresBundleEmbedToLoadPlugins {
                outcome = .skipped("待内嵌重签生效")
            } else {
                outcome = enabled ? .skipped("待重启加载") : .skipped("已禁用")
            }
            updated.append(GnoixPluginRecord(
                id: m.id,
                name: m.name,
                version: m.version,
                apiVersion: m.apiVersion,
                entryClass: m.entryClass,
                author: m.author,
                details: m.details,
                updateURL: m.updateURL,
                source: item.source,
                directory: item.directory,
                isEnabled: enabled,
                outcome: outcome
            ))
        }
        records = updated
    }

    /// App 包内 Frameworks 目录下所有 .framework
    private func embeddedPluginDirectories() -> [URL] {
        let fm = FileManager.default
        let frameworksURL = Bundle.main.bundleURL.appendingPathComponent("Frameworks", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(at: frameworksURL, includingPropertiesForKeys: nil) else {
            return []
        }
        return items.filter { $0.pathExtension == "framework" }
    }

    /// 从 framework 的 Info.plist 读取插件元数据
    nonisolated private static func parseEmbeddedManifest(in frameworkURL: URL) -> GnoixPluginManifest? {
        let plistURL = frameworkURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let id = plist["GnoixPluginID"] as? String,
              let entry = plist["GnoixPluginEntryClass"] as? String else {
            return nil
        }
        return GnoixPluginManifest(
            id: id,
            name: (plist["GnoixPluginName"] as? String) ?? id,
            version: (plist["CFBundleShortVersionString"] as? String) ?? "1.0.0",
            apiVersion: (plist["GnoixPluginAPIVersion"] as? Int) ?? 0,
            entryClass: entry,
            binaryPath: nil,
            author: plist["GnoixPluginAuthor"] as? String,
            details: plist["GnoixPluginDescription"] as? String,
            updateURL: plist["GnoixPluginUpdateURL"] as? String,
            minIOSVersion: plist["GnoixPluginMinIOSVersion"] as? String
        )
    }

    private func readEmbeddedManifest(in frameworkURL: URL) -> GnoixPluginManifest? {
        Self.parseEmbeddedManifest(in: frameworkURL)
    }

    /// 线程安全地从插件目录解析 manifest 与延迟加载元数据
    nonisolated private static func parseManifest(in directory: URL) -> (manifest: GnoixPluginManifest, deferredMeta: DeferredPluginMeta?)? {
        let candidates = ["manifest.json", "plugin.json", "Info.json"]
        for name in candidates {
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url) else { continue }
            if let m = try? JSONDecoder().decode(GnoixPluginManifest.self, from: data) {
                var meta: DeferredPluginMeta? = nil
                if let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    let lazyFlag = raw["lazyLoad"] as? Bool
                    let targetMod = raw["deferredForModuleID"] as? String
                    let loadingText = raw["deferredLoadingTitle"] as? String
                    if lazyFlag != nil || targetMod != nil || loadingText != nil {
                        meta = DeferredPluginMeta(
                            lazyLoad: lazyFlag ?? Self.lazyOnDemandPluginIDs.contains(m.id),
                            targetModuleID: targetMod,
                            loadingTitle: loadingText
                        )
                    }
                }
                return (m, meta)
            }
        }
        if directory.pathExtension == "framework", let m = parseEmbeddedManifest(in: directory) {
            return (m, nil)
        }
        if let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "framework" {
                if let m = parseEmbeddedManifest(in: item) {
                    return (m, nil)
                }
            }
        }
        return nil
    }

    /// 从任意插件目录读取清单：优先 manifest.json，其次目录本身或子目录中 .framework 的 Info.plist
    private func readManifest(in directory: URL) -> GnoixPluginManifest? {
        guard let parsed = Self.parseManifest(in: directory) else { return nil }
        if let meta = parsed.deferredMeta {
            deferredPluginMetaByID[parsed.manifest.id] = meta
        }
        return parsed.manifest
    }

    // MARK: - 加载

    /// 加载所有可发现的插件，返回每个插件的结果
    @discardableResult
    public func loadAll() -> [GnoixPluginLoadOutcome] {
        let discovered = discover()
        let embeddedIDs = Set(discovered.filter { $0.source == .embedded }.map { $0.manifest.id })
        pruneCompletedRemovals(embeddedIDs: embeddedIDs)
        guard !discovered.isEmpty else {
            records = []
            log("未发现任何插件（目录：\(pluginsDirectory.path)）", level: .info)
            return []
        }

        var outcomes: [GnoixPluginLoadOutcome] = []
        var newRecords: [GnoixPluginRecord] = []
        deferredPlugins.removeAll()
        eagerBackgroundPluginIDs.removeAll()

        // 在循环外一次性预解析凭据与 HMAC 密钥，避免对每个插件重复读取 Keychain / 解析 P12
        let cachedCred = requiresBundleEmbedToLoadPlugins ? nil : resolvePluginSigningCredentials()
        let cachedHmacKey = requiresBundleEmbedToLoadPlugins ? nil : stampHmacKey()
        let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
        let cachedCertHash = cachedCred.map { SHA256.hash(data: $0.p12Data).compactMap { String(format: "%02x", $0) }.joined() }

        for item in discovered.sorted(by: { $0.manifest.id < $1.manifest.id }) {
            let enabled = isPluginEnabled(id: item.manifest.id)
            let outcome: GnoixPluginLoadOutcome
            if !enabled {
                outcome = .skipped("已禁用")
            } else if isLazyOnDemandPlugin(id: item.manifest.id), loadedHandles[item.manifest.id] == nil {
                deferredPlugins[item.manifest.id] = (item.manifest, item.directory, item.source)
                outcome = .skipped("后台准备中")
            } else if item.source == .installed,
                      !requiresBundleEmbedToLoadPlugins,
                      loadedHandles[item.manifest.id] == nil {
                // 首帧快路径：已用当前证书签过名且通过毫秒级元数据 + Keychain HMAC 校验的插件，
                // 直接在首帧前同步 dlopen(RTLD_LAZY) + register()，体感与内嵌插件完全一致；
                // 仅在首次安装、刚换证或签名戳失效需要重签时，才转入后台串行队列重签，避免主线程冻结。
                if let cred = cachedCred,
                   let hmacKey = cachedHmacKey,
                   let binaryURL = locateBinary(manifest: item.manifest, directory: item.directory),
                   Self.isSignatureCacheValid(
                       directory: item.directory,
                       manifest: item.manifest,
                       binaryURL: binaryURL,
                       cred: cred,
                       hmacKey: hmacKey,
                       hostBundleId: hostBundleId,
                       precomputedCertHash: cachedCertHash
                   ) {
                    let syncOutcome = load(
                        manifest: item.manifest,
                        directory: item.directory,
                        prevalidatedBinaryURL: binaryURL,
                        allowSyncResignOnFallback: false
                    )
                    if case .failed(let msg) = syncOutcome, msg == "需要后台重签" {
                        deferredPlugins[item.manifest.id] = (item.manifest, item.directory, item.source)
                        eagerBackgroundPluginIDs.insert(item.manifest.id)
                        outcome = .skipped("后台加载中")
                    } else {
                        outcome = syncOutcome
                    }
                } else {
                    deferredPlugins[item.manifest.id] = (item.manifest, item.directory, item.source)
                    eagerBackgroundPluginIDs.insert(item.manifest.id)
                    outcome = .skipped("后台加载中")
                }
            } else {
                outcome = load(manifest: item.manifest, directory: item.directory)
            }
            outcomes.append(outcome)
            newRecords.append(GnoixPluginRecord(
                id: item.manifest.id,
                name: item.manifest.name,
                version: item.manifest.version,
                apiVersion: item.manifest.apiVersion,
                entryClass: item.manifest.entryClass,
                author: item.manifest.author,
                details: item.manifest.details,
                updateURL: item.manifest.updateURL,
                source: item.source,
                directory: item.directory,
                isEnabled: enabled,
                outcome: outcome
            ))
            log("[\(item.manifest.id)] \(outcome.description)",
                level: outcome.isLoaded ? .info : .warn)
        }

        records = newRecords
        return outcomes
    }

    private var backgroundPreloadTask: Task<Void, Never>?
    private var queuedBackgroundPreloadIDs: [String] = []

    /// 串行执行后台插件预热：避免多路并发 ZSign + refreshFile + dlopen 冲击 iOS 27 TXM，并让共享依赖（SnapKit/Kanna/SwiftSoup）正确复用
    private func enqueueBackgroundPreload(ids: [String]) {
        for id in ids.sorted() where !queuedBackgroundPreloadIDs.contains(id) {
            queuedBackgroundPreloadIDs.append(id)
        }
        guard backgroundPreloadTask == nil else { return }
        backgroundPreloadTask = Task { [weak self] in
            defer { self?.backgroundPreloadTask = nil }
            while let self, !self.queuedBackgroundPreloadIDs.isEmpty {
                let nextID = self.queuedBackgroundPreloadIDs.removeFirst()
                _ = await self.ensureDeferredPluginLoadedAsync(id: nextID)
            }
        }
    }

    /// 在首帧渲染完成后于后台线程串行预热全部延迟插件，避免首次切换 Tab 时阻塞主线程
    public func preloadDeferredPluginsInBackground() {
        let pendingIDs = Array(deferredPlugins.keys)
        guard !pendingIDs.isEmpty else { return }
        enqueueBackgroundPreload(ids: pendingIDs)
    }

    /// 首帧显示后立即后台串行预热因证书轮换/首次安装而延后重签的常规外部插件（不影响 tvbox-runtime 等纯按需插件）
    public func preloadEagerDeferredPluginsInBackground() {
        let pendingIDs = Array(eagerBackgroundPluginIDs)
        guard !pendingIDs.isEmpty else { return }
        eagerBackgroundPluginIDs.removeAll()
        enqueueBackgroundPreload(ids: pendingIDs)
    }

    /// 兼容旧同步签名：绝不阻塞主线程，若尚未加载则触发后台异步加载并立即返回当前是否已就绪
    @discardableResult
    public func ensureDeferredPluginLoaded(id: String) -> Bool {
        if loadedHandles[id] != nil {
            return true
        }
        if deferredPlugins[id] != nil || deferredLoadTasks[id] != nil {
            Task { [weak self] in
                _ = await self?.ensureDeferredPluginLoadedAsync(id: id)
            }
        }
        return false
    }

    private struct BackgroundLoadResult: Sendable {
        let handleBits: UInt
        let newDepHandles: [(String, UInt)]
        let logs: [(String, SystemLogLevel)]
        let failureOutcome: GnoixPluginLoadOutcome?
    }

    /// 异步加载指定延迟插件（单飞去重）：签名校验、按需重签、依赖预载与 dlopen 均在后台线程执行，仅 entry.register() 回到主线程
    @discardableResult
    public func ensureDeferredPluginLoadedAsync(id: String) async -> Bool {
        if loadedHandles[id] != nil {
            return true
        }
        if let existingTask = deferredLoadTasks[id] {
            return await existingTask.value
        }
        guard let item = deferredPlugins.removeValue(forKey: id) else {
            return false
        }
        guard isPluginEnabled(id: id) else {
            return false
        }

        let manifest = item.manifest
        let directory = item.directory

        func finishWithOutcome(_ outcome: GnoixPluginLoadOutcome) -> Bool {
            if let idx = records.firstIndex(where: { $0.id == id }) {
                records[idx].outcome = outcome
            }
            log("[\(id)] 后台异步加载完成：\(outcome.description)", level: outcome.isLoaded ? .info : .warn)
            return outcome.isLoaded
        }

        // 1. 契约版本闸门
        guard manifest.apiVersion == Self.apiVersion else {
            return finishWithOutcome(.skipped("契约版本不匹配（插件 v\(manifest.apiVersion)，宿主 v\(Self.apiVersion)）"))
        }

        // 1.5 最低系统版本闸门
        if let rawMinIOS = manifest.minIOSVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawMinIOS.isEmpty,
           let required = Self.parseOperatingSystemVersion(rawMinIOS),
           !ProcessInfo.processInfo.isOperatingSystemAtLeast(required) {
            return finishWithOutcome(.skipped("需要 iOS \(rawMinIOS) 或更高版本"))
        }

        // 2. 定位动态库
        var locateLogs: [(String, SystemLogLevel)] = []
        guard let binaryURL = Self.locateBinary(manifest: manifest, directory: directory, logs: &locateLogs) else {
            for (msg, lvl) in locateLogs { log(msg, level: lvl) }
            let listing = (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?
                .sorted().joined(separator: ", ") ?? "<无法读取>"
            return finishWithOutcome(.failed("找不到动态库文件（目录 \(directory.lastPathComponent) 内容：\(listing)）"))
        }
        for (msg, lvl) in locateLogs { log(msg, level: lvl) }
        log("[\(manifest.id)] 动态库路径：\(binaryURL.path)", level: .info)

        // 3. 在主线程采集不可变凭据快照（避免后台线程触碰 @MainActor 状态）
        let isEmbedded = directory.standardizedFileURL.path.hasPrefix(Bundle.main.bundleURL.standardizedFileURL.path)
        if !isEmbedded && requiresBundleEmbedToLoadPlugins {
            log("[\(manifest.id)] 当前为分发证书宿主（无 get-task-allow），外部暂存插件需内嵌进 Gnoix.app/Frameworks 后加载", level: .info)
            return finishWithOutcome(.skipped("待内嵌重签生效"))
        }
        let cred = isEmbedded ? nil : resolvePluginSigningCredentials()
        let hmacKey = isEmbedded ? nil : stampHmacKey()
        let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
        let isDistributionSigned = SigningEngine.shared.isHostDistributionSigned
        let existingDepKeys = Set(loadedDependencyHandles.keys)

        if let idx = records.firstIndex(where: { $0.id == id }) {
            records[idx].outcome = .skipped("后台加载中…")
        }

        let task = Task<Bool, Never> { [weak self] in
            let bgResult = await Task.detached(priority: .userInitiated) { () -> BackgroundLoadResult in
                var logs: [(String, SystemLogLevel)] = []
                var skippedResignByCache = false

                if !isEmbedded {
                    if let cred, let hmacKey,
                       Self.isSignatureCacheValid(
                           directory: directory,
                           manifest: manifest,
                           binaryURL: binaryURL,
                           cred: cred,
                           hmacKey: hmacKey,
                           hostBundleId: hostBundleId
                       ) {
                        skippedResignByCache = true
                        logs.append(("[\(manifest.id)] 命中签名缓存，跳过重复重签", .info))
                    } else if !Self.resignIfPossible(
                        directory: directory,
                        manifest: manifest,
                        binaryURL: binaryURL,
                        cred: cred,
                        hmacKey: hmacKey,
                        hostBundleId: hostBundleId,
                        logs: &logs
                    ) {
                        logs.append(("[\(manifest.id)] 重签未执行/失败，已拒绝加载（未验证签名不予 dlopen）", .error))
                        let reason = isDistributionSigned
                            ? "重签失败（未找到与宿主同源的 P12 证书）：请在「容器 → 设置 → 独立证书」导入签名本 App 的同源 P12 证书后重试"
                            : "重签失败，已拒绝加载：未验证签名的插件不会被加载，请确认签名证书可用后重试"
                        return BackgroundLoadResult(handleBits: 0, newDepHandles: [], logs: logs, failureOutcome: .failed(reason))
                    }
                }

                var loadedKeys = existingDepKeys
                var newDepHandles: [(String, UInt)] = []

                Self.preloadBundledDependencies(
                    for: manifest.id,
                    directory: directory,
                    binaryURL: binaryURL,
                    loadedKeys: &loadedKeys,
                    newHandles: &newDepHandles,
                    logs: &logs
                )

                var handle = dlopen(binaryURL.path, RTLD_LAZY | RTLD_GLOBAL)
                if handle == nil {
                    let loadedExtra = Self.preloadAllBundledDependenciesFallback(
                        for: manifest.id,
                        directory: directory,
                        binaryURL: binaryURL,
                        loadedKeys: &loadedKeys,
                        newHandles: &newDepHandles,
                        logs: &logs
                    )
                    if loadedExtra {
                        handle = dlopen(binaryURL.path, RTLD_LAZY | RTLD_GLOBAL)
                    }
                }
                if handle == nil, skippedResignByCache {
                    logs.append(("[\(manifest.id)] 命中缓存后 dlopen 失败，兜底强制重签并重试...", .warn))
                    if Self.resignIfPossible(
                        directory: directory,
                        manifest: manifest,
                        binaryURL: binaryURL,
                        cred: cred,
                        hmacKey: hmacKey,
                        hostBundleId: hostBundleId,
                        logs: &logs
                    ) {
                        Self.preloadBundledDependencies(
                            for: manifest.id,
                            directory: directory,
                            binaryURL: binaryURL,
                            loadedKeys: &loadedKeys,
                            newHandles: &newDepHandles,
                            logs: &logs
                        )
                        handle = dlopen(binaryURL.path, RTLD_LAZY | RTLD_GLOBAL)
                        if handle == nil {
                            _ = Self.preloadAllBundledDependenciesFallback(
                                for: manifest.id,
                                directory: directory,
                                binaryURL: binaryURL,
                                loadedKeys: &loadedKeys,
                                newHandles: &newDepHandles,
                                logs: &logs
                            )
                            handle = dlopen(binaryURL.path, RTLD_LAZY | RTLD_GLOBAL)
                        }
                    }
                }
                guard let handle else {
                    let detail = String(cString: dlerror())
                    logs.append(("[\(manifest.id)] dlopen 原始错误：\(detail)", .error))
                    if detail.contains("file system sandbox blocked mmap()") {
                        return BackgroundLoadResult(
                            handleBits: 0,
                            newDepHandles: newDepHandles,
                            logs: logs,
                            failureOutcome: .failed("系统沙盒拦截了从 Documents 加载动态库（当前为分发证书，缺少 get-task-allow）：请在插件页使用「内嵌插件并重签安装」，或换用 1 年 Development 开发证书。")
                        )
                    }
                    return BackgroundLoadResult(
                        handleBits: 0,
                        newDepHandles: newDepHandles,
                        logs: logs,
                        failureOutcome: .failed("dlopen 失败：\(detail)")
                    )
                }
                logs.append(("[\(manifest.id)] dlopen 成功：\(binaryURL.lastPathComponent)", .info))
                return BackgroundLoadResult(
                    handleBits: UInt(bitPattern: handle),
                    newDepHandles: newDepHandles,
                    logs: logs,
                    failureOutcome: nil
                )
            }.value

            guard let self else { return false }

            for (msg, lvl) in bgResult.logs {
                self.log(msg, level: lvl)
            }
            for (depKey, bits) in bgResult.newDepHandles {
                if self.loadedDependencyHandles[depKey] == nil, let ptr = UnsafeMutableRawPointer(bitPattern: bits) {
                    self.loadedDependencyHandles[depKey] = ptr
                }
            }

            if let failure = bgResult.failureOutcome {
                self.deferredLoadTasks.removeValue(forKey: id)
                if let idx = self.records.firstIndex(where: { $0.id == id }) {
                    self.records[idx].outcome = failure
                }
                self.log("[\(id)] 后台异步加载完成：\(failure.description)", level: .warn)
                return false
            }

            guard let handle = UnsafeMutableRawPointer(bitPattern: bgResult.handleBits) else {
                let failure = GnoixPluginLoadOutcome.failed("dlopen 返回空句柄")
                self.deferredLoadTasks.removeValue(forKey: id)
                if let idx = self.records.firstIndex(where: { $0.id == id }) {
                    self.records[idx].outcome = failure
                }
                return false
            }

            // 解析入口类并在主线程注册（TvboxRuntimePluginEntry.register() 内立即异步启动 Worker）
            guard let cls = NSClassFromString(manifest.entryClass) else {
                dlclose(handle)
                let failure = GnoixPluginLoadOutcome.failed("未找到入口类 \(manifest.entryClass)")
                self.deferredLoadTasks.removeValue(forKey: id)
                if let idx = self.records.firstIndex(where: { $0.id == id }) {
                    self.records[idx].outcome = failure
                }
                self.log("[\(id)] 后台异步加载完成：\(failure.description)", level: .warn)
                return false
            }
            guard let entry = cls as? GnoixPluginEntryPoint.Type else {
                dlclose(handle)
                let failure = GnoixPluginLoadOutcome.failed("入口类 \(manifest.entryClass) 未实现 GnoixPluginEntryPoint")
                self.deferredLoadTasks.removeValue(forKey: id)
                if let idx = self.records.firstIndex(where: { $0.id == id }) {
                    self.records[idx].outcome = failure
                }
                self.log("[\(id)] 后台异步加载完成：\(failure.description)", level: .warn)
                return false
            }

            entry.register()
            self.loadedHandles[manifest.id] = handle
            self.deferredLoadTasks.removeValue(forKey: id)

            let finalOutcome: GnoixPluginLoadOutcome
            if self.isPluginRegisteredInKnownRegistry(id: manifest.id) {
                finalOutcome = .loaded(moduleID: manifest.id, name: manifest.name)
            } else {
                finalOutcome = .failed("入口类执行了但模块或能力 \(manifest.id) 未出现在注册表")
            }

            if let idx = self.records.firstIndex(where: { $0.id == id }) {
                self.records[idx].outcome = finalOutcome
            }
            self.log("[\(id)] 后台异步加载完成：\(finalOutcome.description)", level: finalOutcome.isLoaded ? .info : .warn)
            return finalOutcome.isLoaded
        }

        deferredLoadTasks[id] = task
        return await task.value
    }

    /// 加载单个插件
    public func load(
        manifest: GnoixPluginManifest,
        directory: URL,
        prevalidatedBinaryURL: URL? = nil,
        allowSyncResignOnFallback: Bool = true
    ) -> GnoixPluginLoadOutcome {
        // 1. 契约版本闸门
        guard manifest.apiVersion == Self.apiVersion else {
            return .skipped("契约版本不匹配（插件 v\(manifest.apiVersion)，宿主 v\(Self.apiVersion)）")
        }

        // 1.5 最低系统版本闸门（如 TvboxRuntimePlugin 要求 iOS 17.0+）
        if let rawMinIOS = manifest.minIOSVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawMinIOS.isEmpty,
           let required = Self.parseOperatingSystemVersion(rawMinIOS),
           !ProcessInfo.processInfo.isOperatingSystemAtLeast(required) {
            return .skipped("需要 iOS \(rawMinIOS) 或更高版本")
        }

        // 2. 幂等：同一 id 只加载一次
        guard loadedHandles[manifest.id] == nil else {
            return .skipped("已加载过")
        }

        // 3. 定位动态库
        let binaryURL: URL
        if let prevalidatedBinaryURL {
            binaryURL = prevalidatedBinaryURL
        } else if let located = locateBinary(manifest: manifest, directory: directory) {
            binaryURL = located
        } else {
            let listing = (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?
                .sorted().joined(separator: ", ") ?? "<无法读取>"
            return .failed("找不到动态库文件（目录 \(directory.lastPathComponent) 内容：\(listing)）")
        }
        log("[\(manifest.id)] 动态库路径：\(binaryURL.path)", level: .info)

        // 4. 重签（仅外部插件需要；分发证书模式下 Documents 禁止 mmap，直接跳过 dlopen 等待内嵌）
        let isEmbedded = directory.standardizedFileURL.path.hasPrefix(Bundle.main.bundleURL.standardizedFileURL.path)
        var skippedResignByCache = false
        if !isEmbedded {
            if requiresBundleEmbedToLoadPlugins {
                log("[\(manifest.id)] 当前为分发证书宿主（无 get-task-allow），外部暂存插件需内嵌进 Gnoix.app/Frameworks 后加载", level: .info)
                return .skipped("待内嵌重签生效")
            }
            if prevalidatedBinaryURL != nil {
                skippedResignByCache = true
                log("[\(manifest.id)] 命中签名缓存（首帧快路径），跳过重复重签", level: .info)
            } else if isSignatureCacheValid(directory: directory, manifest: manifest, binaryURL: binaryURL) {
                skippedResignByCache = true
                log("[\(manifest.id)] 命中签名缓存，跳过重复重签", level: .info)
            } else if !resignIfPossible(directory: directory, manifest: manifest, binaryURL: binaryURL) {
                // 安全默认：重签未执行/失败时拒绝加载，不再带未验证签名直接 dlopen。
                // 未签名/异签二进制在非越狱环境 dlopen 本就会被 AMFI 拦截，
                // 而同证书已签名的插件必然能命中上方的内容指纹缓存，不走此分支。
                log("[\(manifest.id)] 重签未执行/失败，已拒绝加载（未验证签名不予 dlopen）", level: .error)
                let reason = SigningEngine.shared.isHostDistributionSigned
                    ? "重签失败（未找到与宿主同源的 P12 证书）：请在「容器 → 设置 → 独立证书」导入签名本 App 的同源 P12 证书后重试"
                    : "重签失败，已拒绝加载：未验证签名的插件不会被加载，请确认签名证书可用后重试"
                return .failed(reason)
            }
        }

        // 5. 按 Mach-O 直接依赖拓扑预加载插件自带的私有依赖库（避免全量预载 70+ Python C 扩展拖慢启动）
        preloadBundledDependencies(for: manifest.id, directory: directory, binaryURL: binaryURL)

        // 6. dlopen（首次失败时先兜底全量预载依赖；若仍因跳过重签失败，则强制重签后重试一次）
        var handle = dlopen(binaryURL.path, RTLD_LAZY | RTLD_GLOBAL)
        if handle == nil {
            let loadedExtra = preloadAllBundledDependenciesFallback(for: manifest.id, directory: directory, binaryURL: binaryURL)
            if loadedExtra {
                handle = dlopen(binaryURL.path, RTLD_LAZY | RTLD_GLOBAL)
            }
        }
        if handle == nil, skippedResignByCache {
            let initialDetail = String(cString: dlerror())
            if !allowSyncResignOnFallback && !initialDetail.contains("file system sandbox blocked mmap()") {
                log("[\(manifest.id)] 首帧快路径 dlopen 未通过，交由后台串行队列重签并重试：\(initialDetail)", level: .warn)
                return .failed("需要后台重签")
            }
            if allowSyncResignOnFallback {
                log("[\(manifest.id)] 命中缓存后 dlopen 失败，兜底强制重签并重试...", level: .warn)
                if resignIfPossible(directory: directory, manifest: manifest, binaryURL: binaryURL) {
                    preloadBundledDependencies(for: manifest.id, directory: directory, binaryURL: binaryURL)
                    handle = dlopen(binaryURL.path, RTLD_LAZY | RTLD_GLOBAL)
                    if handle == nil {
                        _ = preloadAllBundledDependenciesFallback(for: manifest.id, directory: directory, binaryURL: binaryURL)
                        handle = dlopen(binaryURL.path, RTLD_LAZY | RTLD_GLOBAL)
                    }
                }
            }
        }
        guard let handle else {
            let detail = String(cString: dlerror())
            log("[\(manifest.id)] dlopen 原始错误：\(detail)", level: .error)
            if detail.contains("file system sandbox blocked mmap()") {
                return .failed("系统沙盒拦截了从 Documents 加载动态库（当前为分发证书，缺少 get-task-allow）：请在插件页使用「内嵌插件并重签安装」，或换用 1 年 Development 开发证书。")
            }
            return .failed("dlopen 失败：\(detail)")
        }
        log("[\(manifest.id)] dlopen 成功：\(binaryURL.lastPathComponent)", level: .info)

        // 7. 解析入口类
        guard let cls = NSClassFromString(manifest.entryClass) else {
            dlclose(handle)
            return .failed("未找到入口类 \(manifest.entryClass)")
        }
        guard let entry = cls as? GnoixPluginEntryPoint.Type else {
            dlclose(handle)
            return .failed("入口类 \(manifest.entryClass) 未实现 GnoixPluginEntryPoint")
        }

        // 8. 注册
        entry.register()
        loadedHandles[manifest.id] = handle

        // 9. 校验确实注册进了模块注册表、能力插件注册表或专用功能注册表（后者用于 Minimuxer / MCP / ProxyVPN 等非 UI 插件）
        if isPluginRegisteredInKnownRegistry(id: manifest.id) {
            return .loaded(moduleID: manifest.id, name: manifest.name)
        }
        return .failed("入口类执行了但模块或能力 \(manifest.id) 未出现在注册表")
    }

    /// 校验插件入口是否已登记进任一宿主可识别的注册表：
    /// ModuleRegistry（UI 模块）、GnoixPluginCapabilityRegistry（通用能力），以及 MCP / ProxyVPN 等专用功能注册表
    private func isPluginRegisteredInKnownRegistry(id: String) -> Bool {
        if ModuleRegistry.shared.sortedModules.contains(where: { $0.id == id }) {
            return true
        }
        if GnoixPluginCapabilityRegistry.shared.hasCapability(id: id) {
            return true
        }
        let lower = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == GnoixMCPRegistry.pluginID, GnoixMCPRegistry.shared.isPluginLoaded {
            return true
        }
        if lower == GnoixProxyVPNRegistry.pluginID, GnoixProxyVPNRegistry.shared.isPluginLoaded {
            return true
        }
        return false
    }

    // MARK: - 辅助

    private static func parseOperatingSystemVersion(_ raw: String) -> OperatingSystemVersion? {
        let components = raw.split(separator: ".").map { Int($0) }
        guard let major = components.first.flatMap({ $0 }) else { return nil }
        let minor = components.count > 1 ? (components[1] ?? 0) : 0
        let patch = components.count > 2 ? (components[2] ?? 0) : 0
        return OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch)
    }

    /// 收集插件私有 Frameworks 目录下的全部候选动态库映射 `[basename: URL]`
    nonisolated private static func collectBundledDependencyMap(directory: URL, binaryURL: URL) -> [String: URL] {
        let fm = FileManager.default
        var candidateDirs: [URL] = [
            directory.appendingPathComponent("Frameworks", isDirectory: true),
            binaryURL.deletingLastPathComponent().appendingPathComponent("Frameworks", isDirectory: true)
        ]
        var visitedDirs = Set<String>()
        candidateDirs = candidateDirs.filter { visitedDirs.insert($0.standardizedFileURL.path).inserted }

        var depMap: [String: URL] = [:]
        for fwRoot in candidateDirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fwRoot.path, isDirectory: &isDir), isDir.boolValue else { continue }
            guard let items = try? fm.contentsOfDirectory(at: fwRoot, includingPropertiesForKeys: nil) else { continue }
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let depBinary: URL?
                if item.pathExtension == "framework" {
                    var ignoredLogs: [(String, SystemLogLevel)] = []
                    depBinary = frameworkExecutable(in: item, logs: &ignoredLogs)
                } else if item.pathExtension == "dylib" {
                    depBinary = item
                } else {
                    depBinary = nil
                }
                guard let depURL = depBinary else { continue }
                let key = depURL.lastPathComponent
                if depMap[key] == nil {
                    depMap[key] = depURL
                }
            }
        }
        return depMap
    }

    /// 解析 Mach-O（含 Fat binary arm64 slice）直接引用的 `@rpath/...` 动态库 basename
    nonisolated private static func directRPathDependencies(of binaryURL: URL) -> [String] {
        guard let data = try? Data(contentsOf: binaryURL, options: .mappedIfSafe),
              data.count >= MemoryLayout<mach_header_64>.size else {
            return []
        }

        return data.withUnsafeBytes { rawBuf -> [String] in
            guard let base = rawBuf.baseAddress else { return [] }
            let total = rawBuf.count
            guard total >= 4 else { return [] }

            let magic = base.loadUnaligned(as: UInt32.self)
            var sliceOffset = 0
            var sliceSize = total

            if magic == FAT_MAGIC || magic == FAT_CIGAM {
                guard total >= MemoryLayout<fat_header>.size else { return [] }
                let fatHdr = base.loadUnaligned(as: fat_header.self)
                let swap = (magic == FAT_CIGAM)
                let nfat = Int(swap ? fatHdr.nfat_arch.bigEndian : fatHdr.nfat_arch)
                let archSize = MemoryLayout<fat_arch>.size
                guard MemoryLayout<fat_header>.size + nfat * archSize <= total else { return [] }
                var found = false
                for i in 0..<nfat {
                    let arch = base.advanced(by: MemoryLayout<fat_header>.size + i * archSize).loadUnaligned(as: fat_arch.self)
                    let cputype = Int32(bitPattern: swap ? UInt32(bitPattern: arch.cputype).bigEndian : UInt32(bitPattern: arch.cputype))
                    if cputype == CPU_TYPE_ARM64 {
                        sliceOffset = Int(swap ? arch.offset.bigEndian : arch.offset)
                        sliceSize = Int(swap ? arch.size.bigEndian : arch.size)
                        found = true
                        break
                    }
                }
                guard found, sliceOffset + sliceSize <= total else { return [] }
            } else if magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64 {
                guard total >= MemoryLayout<fat_header>.size else { return [] }
                let fatHdr = base.loadUnaligned(as: fat_header.self)
                let swap = (magic == FAT_CIGAM_64)
                let nfat = Int(swap ? fatHdr.nfat_arch.bigEndian : fatHdr.nfat_arch)
                let archSize = MemoryLayout<fat_arch_64>.size
                guard MemoryLayout<fat_header>.size + nfat * archSize <= total else { return [] }
                var found = false
                for i in 0..<nfat {
                    let arch = base.advanced(by: MemoryLayout<fat_header>.size + i * archSize).loadUnaligned(as: fat_arch_64.self)
                    let cputype = Int32(bitPattern: swap ? UInt32(bitPattern: arch.cputype).bigEndian : UInt32(bitPattern: arch.cputype))
                    if cputype == CPU_TYPE_ARM64 {
                        sliceOffset = Int(swap ? arch.offset.bigEndian : arch.offset)
                        sliceSize = Int(swap ? arch.size.bigEndian : arch.size)
                        found = true
                        break
                    }
                }
                guard found, sliceOffset + sliceSize <= total else { return [] }
            }

            guard sliceSize >= MemoryLayout<mach_header_64>.size else { return [] }
            let sliceBase = base.advanced(by: sliceOffset)
            let hdrMagic = sliceBase.loadUnaligned(as: UInt32.self)
            guard hdrMagic == MH_MAGIC_64 else { return [] }
            let hdr = sliceBase.loadUnaligned(as: mach_header_64.self)
            let ncmds = Int(hdr.ncmds)
            let cmdsEnd = min(sliceSize, MemoryLayout<mach_header_64>.size + Int(hdr.sizeofcmds))

            var deps: [String] = []
            var seen = Set<String>()
            var offset = MemoryLayout<mach_header_64>.size
            let loadTypes: Set<UInt32> = [
                UInt32(LC_LOAD_DYLIB),
                UInt32(LC_LOAD_WEAK_DYLIB),
                UInt32(LC_REEXPORT_DYLIB),
                UInt32(LC_LAZY_LOAD_DYLIB)
            ]

            for _ in 0..<ncmds {
                guard offset + MemoryLayout<load_command>.size <= cmdsEnd else { break }
                let lc = sliceBase.advanced(by: offset).loadUnaligned(as: load_command.self)
                let cmdsize = Int(lc.cmdsize)
                guard cmdsize >= MemoryLayout<load_command>.size, offset + cmdsize <= cmdsEnd else { break }
                if loadTypes.contains(lc.cmd), cmdsize >= MemoryLayout<dylib_command>.size {
                    let dylibCmd = sliceBase.advanced(by: offset).loadUnaligned(as: dylib_command.self)
                    let nameOff = Int(dylibCmd.dylib.name.offset)
                    if nameOff >= MemoryLayout<dylib_command>.size, nameOff < cmdsize {
                        let strStart = sliceBase.advanced(by: offset + nameOff).assumingMemoryBound(to: CChar.self)
                        let maxLen = cmdsize - nameOff
                        let nameData = Data(bytes: strStart, count: maxLen)
                        if let nul = nameData.firstIndex(of: 0),
                           let rawPath = String(data: nameData[..<nul], encoding: .utf8),
                           rawPath.hasPrefix("@rpath/") {
                            let baseName = (rawPath as NSString).lastPathComponent
                            if !baseName.isEmpty && seen.insert(baseName).inserted {
                                deps.append(baseName)
                            }
                        }
                    }
                }
                offset += cmdsize
            }
            return deps
        }
    }

    /// 预加载插件实际直接/间接引用的私有第三方动态框架（后序拓扑加载，跳过未被 Mach-O 直接引用的扩展库）
    nonisolated private static func preloadBundledDependencies(
        for pluginID: String,
        directory: URL,
        binaryURL: URL,
        loadedKeys: inout Set<String>,
        newHandles: inout [(String, UInt)],
        logs: inout [(String, SystemLogLevel)]
    ) {
        let depMap = collectBundledDependencyMap(directory: directory, binaryURL: binaryURL)
        guard !depMap.isEmpty else { return }

        var visited = Set<String>()
        var loadOrder: [String] = []

        func visit(fileURL: URL) {
            for depName in directRPathDependencies(of: fileURL) {
                guard let depURL = depMap[depName], !visited.contains(depName) else { continue }
                visited.insert(depName)
                visit(fileURL: depURL)
                loadOrder.append(depName)
            }
        }

        visit(fileURL: binaryURL)
        for key in loadOrder {
            guard !loadedKeys.contains(key), let depURL = depMap[key] else { continue }
            if let handle = dlopen(depURL.path, RTLD_LAZY | RTLD_GLOBAL) {
                loadedKeys.insert(key)
                newHandles.append((key, UInt(bitPattern: handle)))
                logs.append(("[\(pluginID)] 预载私有依赖：\(key)", .info))
            } else {
                let err = String(cString: dlerror())
                logs.append(("[\(pluginID)] 预载私有依赖失败（\(key)）：\(err)", .warn))
            }
        }
    }

    private func preloadBundledDependencies(for pluginID: String, directory: URL, binaryURL: URL) {
        var loadedKeys = Set(loadedDependencyHandles.keys)
        var newHandles: [(String, UInt)] = []
        var logs: [(String, SystemLogLevel)] = []
        Self.preloadBundledDependencies(
            for: pluginID,
            directory: directory,
            binaryURL: binaryURL,
            loadedKeys: &loadedKeys,
            newHandles: &newHandles,
            logs: &logs
        )
        for (msg, lvl) in logs { log(msg, level: lvl) }
        for (key, bits) in newHandles {
            if loadedDependencyHandles[key] == nil, let ptr = UnsafeMutableRawPointer(bitPattern: bits) {
                loadedDependencyHandles[key] = ptr
            }
        }
    }

    /// 兜底全量预载（仅在按需加载后 dlopen 主插件失败时触发；优先加载 Python / NodeMobile 基础运行时）
    nonisolated private static func preloadAllBundledDependenciesFallback(
        for pluginID: String,
        directory: URL,
        binaryURL: URL,
        loadedKeys: inout Set<String>,
        newHandles: inout [(String, UInt)],
        logs: inout [(String, SystemLogLevel)]
    ) -> Bool {
        let depMap = collectBundledDependencyMap(directory: directory, binaryURL: binaryURL)
        let pendingKeys = depMap.keys.filter { !loadedKeys.contains($0) }
        guard !pendingKeys.isEmpty else { return false }

        let priority: [String: Int] = ["Python": 0, "NodeMobile": 1]
        let sortedKeys = pendingKeys.sorted { lhs, rhs in
            let lRank = priority[lhs] ?? 10
            let rRank = priority[rhs] ?? 10
            if lRank != rRank { return lRank < rRank }
            return lhs < rhs
        }

        var loadedAny = false
        for key in sortedKeys {
            guard let depURL = depMap[key], !loadedKeys.contains(key) else { continue }
            if let handle = dlopen(depURL.path, RTLD_LAZY | RTLD_GLOBAL) {
                loadedKeys.insert(key)
                newHandles.append((key, UInt(bitPattern: handle)))
                loadedAny = true
                logs.append(("[\(pluginID)] 兜底预载依赖：\(key)", .info))
            }
        }
        return loadedAny
    }

    private func preloadAllBundledDependenciesFallback(for pluginID: String, directory: URL, binaryURL: URL) -> Bool {
        var loadedKeys = Set(loadedDependencyHandles.keys)
        var newHandles: [(String, UInt)] = []
        var logs: [(String, SystemLogLevel)] = []
        let loadedAny = Self.preloadAllBundledDependenciesFallback(
            for: pluginID,
            directory: directory,
            binaryURL: binaryURL,
            loadedKeys: &loadedKeys,
            newHandles: &newHandles,
            logs: &logs
        )
        for (msg, lvl) in logs { log(msg, level: lvl) }
        for (key, bits) in newHandles {
            if loadedDependencyHandles[key] == nil, let ptr = UnsafeMutableRawPointer(bitPattern: bits) {
                loadedDependencyHandles[key] = ptr
            }
        }
        return loadedAny
    }

    nonisolated private static func locateBinary(
        manifest: GnoixPluginManifest,
        directory: URL,
        logs: inout [(String, SystemLogLevel)]
    ) -> URL? {
        let fm = FileManager.default

        // 0. 显式指定（用户安装的插件可在 manifest.json 里写 binaryPath）
        // 第 4 批 hotd0g：路径规范化并强制限制在插件目录内，拒绝 ../ 逃逸
        if let relative = manifest.binaryPath {
            let base = directory.standardizedFileURL.path
            let url = directory.appendingPathComponent(relative).standardizedFileURL
            let targetPath = url.path
            guard targetPath.hasPrefix(base + "/") else {
                logs.append(("[\(manifest.id)] manifest.binaryPath=(\(relative)) 逃逸插件目录，已拒绝", .error))
                return nil
            }
            if fm.fileExists(atPath: url.path) { return url }
            logs.append(("[\(manifest.id)] manifest.binaryPath=(\(relative)) 不存在，回退自动探测", .warn))
        }

        // 1. directory 本身就是 .framework
        if directory.pathExtension == "framework" {
            if let url = frameworkExecutable(in: directory, logs: &logs) { return url }
        }

        // 2. directory 是插件目录，里面找 *.framework / *.dylib
        if let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "framework" {
                if let url = frameworkExecutable(in: item, logs: &logs) { return url }
            }
            for item in items where item.pathExtension == "dylib" {
                return item
            }
        }
        return nil
    }

    private func locateBinary(manifest: GnoixPluginManifest, directory: URL) -> URL? {
        var logs: [(String, SystemLogLevel)] = []
        let result = Self.locateBinary(manifest: manifest, directory: directory, logs: &logs)
        for (msg, lvl) in logs { log(msg, level: lvl) }
        return result
    }

    /// 读取 framework 内的可执行文件：优先 CFBundleExecutable，回退目录同名文件。
    /// 第 4 批 hotd0g：CFBundleExecutable 必须位于 framework 目录内，防止 ../ 路径逃逸。
    nonisolated private static func frameworkExecutable(
        in frameworkURL: URL,
        logs: inout [(String, SystemLogLevel)]
    ) -> URL? {
        let fm = FileManager.default
        let basePath = frameworkURL.standardizedFileURL.path
        let plistURL = frameworkURL.appendingPathComponent("Info.plist")
        if let data = try? Data(contentsOf: plistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let exe = plist["CFBundleExecutable"] as? String {
            let url = frameworkURL.appendingPathComponent(exe).standardizedFileURL
            if url.path.hasPrefix(basePath + "/"), fm.fileExists(atPath: url.path) { return url }
            if !url.path.hasPrefix(basePath + "/") {
                logs.append(("框架 \(frameworkURL.lastPathComponent) 的 CFBundleExecutable 逃逸目录，已忽略", .warn))
            }
        }
        let fallback = frameworkURL.appendingPathComponent(frameworkURL.deletingPathExtension().lastPathComponent)
        return fm.fileExists(atPath: fallback.path) ? fallback : nil
    }

    nonisolated private static let signStampFilename = ".gnoix_sign_stamp"

    private struct ResolvedSigningCredentials: Sendable {
        let p12Data: Data
        let password: String
        let provisionPath: String?
        let label: String
    }

    /// 智能解析与当前宿主同源的签名凭据：
    /// 同时兼容「独立导入的企业证书 / 一年分发证书 (CustomCert.p12)」与「7天个人免 JIT 证书 (LCCertificateData)」，
    /// 并优先挑选与宿主 embedded.mobileprovision Team ID 严格一致的证书，确保非越狱真机 dlopen 稳定通过 AMFI 校验。
    private func resolvePluginSigningCredentials() -> ResolvedSigningCredentials? {
        let hostTeamID = SigningEngine.shared.getCurrentAppTeamIdentifier()?.uppercased()
        var candidates: [(cred: ResolvedSigningCredentials, teamID: String?)] = []

        // 候选 1：用户主动导入的独立定制证书（企业证书 / 一年个人分发证书 / Ad-Hoc 证书，直接从 Vault 内存读取）
        if let custom = SigningEngine.shared.getActiveCustomSigningCredentialsData(),
           custom.p12Data.count >= 500 {
            let trimmedPass = custom.password.trimmingCharacters(in: .whitespacesAndNewlines)
            var passCandidates: [String] = []
            for p in [custom.password, trimmedPass, "", "password"] where !passCandidates.contains(p) {
                passCandidates.append(p)
            }
            if let validPass = passCandidates.first(where: { ZSignBridge.verifyP12Data(custom.p12Data, password: $0) }) {
                let info = GnoixContainerManager.getP12CertificateInfo(p12Data: custom.p12Data, password: validPass)
                var resolvedTeamID = info.teamId?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if resolvedTeamID == nil || resolvedTeamID?.isEmpty == true {
                    let provTeam = SigningEngine.shared.parseMobileProvision(data: custom.provisionData)
                        .teamID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    if !provTeam.isEmpty { resolvedTeamID = provTeam }
                }
                candidates.append((
                    ResolvedSigningCredentials(
                        p12Data: custom.p12Data,
                        password: validPass,
                        provisionPath: nil,
                        label: "独立分发/企业证书"
                    ),
                    resolvedTeamID
                ))
            }
        }

        // 候选 2：沙盒容器免 JIT 证书（个人 Apple ID 7天签或单独导入容器的 P12）
        let ud = UserDefaults.standard
        if let jitData = ud.data(forKey: UDKey.Container.certificateData), jitData.count >= 500 {
            let storedPass = GnoixContainerManager.loadJITLessCertificatePassword()
            let passCandidates: [String] = storedPass.isEmpty ? ["", "password"] : [storedPass, "", "password"]
            if let validPass = passCandidates.first(where: { ZSignBridge.verifyP12Data(jitData, password: $0) }) {
                let info = GnoixContainerManager.getP12CertificateInfo(p12Data: jitData, password: validPass)
                let provisionPath = GnoixContainerManager.shared.getEffectiveContainerProvisionPath()
                var resolvedTeamID = info.teamId?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if (resolvedTeamID == nil || resolvedTeamID?.isEmpty == true),
                   !provisionPath.isEmpty,
                   let provData = try? Data(contentsOf: URL(fileURLWithPath: provisionPath)) {
                    let provTeam = SigningEngine.shared.parseMobileProvision(data: provData)
                        .teamID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    if !provTeam.isEmpty { resolvedTeamID = provTeam }
                }
                candidates.append((
                    ResolvedSigningCredentials(
                        p12Data: jitData,
                        password: validPass,
                        provisionPath: provisionPath.isEmpty ? nil : provisionPath,
                        label: "容器免 JIT 证书"
                    ),
                    resolvedTeamID
                ))
            }
        }

        guard !candidates.isEmpty else { return nil }

        // 优先命中与宿主真实 Team ID 完全一致的证书；已知宿主 Team ID 时不再降级使用异 Team 证书（否则真机 dlopen 必被 AMFI 拦截）
        if let hostTeamID, !hostTeamID.isEmpty {
            if let matched = candidates.first(where: { $0.teamID == hostTeamID }) {
                return matched.cred
            }
            log("未找到与宿主 Team ID (\(hostTeamID)) 一致的签名证书（已有候选 Team: \(candidates.map { $0.teamID ?? "未知" }.joined(separator: ", "))），已跳过异源重签", level: .warn)
            return nil
        }
        return candidates[0].cred
    }

    /// 流式计算文件内容的 SHA256（分块读取，避免把整个二进制载入内存）
    nonisolated private static func sha256Hex(ofFileAt url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 256 * 1024)
            } catch {
                return nil
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().compactMap { String(format: "%02x", $0) }.joined()
    }

    private static let stampHmacKeychainKey = "gnoix_plugin_stamp_hmac_v1"

    private func stampHmacKey() -> SymmetricKey? {
        let keyName = Self.stampHmacKeychainKey
        let status = SecureStore.readStatus(for: keyName)
        if status == errSecInteractionNotAllowed {
            NSLog("[PluginLoader] ⚠️ Keychain 锁定，跳过插件签名戳 HMAC 密钥生成")
            return nil
        }
        let existing = SecureStore.value(for: keyName)
        if let b64 = existing {
            if let data = Data(base64Encoded: b64), data.count == 32 {
                return SymmetricKey(data: data)
            }
            NSLog("[PluginLoader] ⚠️ 已存在签名戳 HMAC 密钥但格式非法，拒绝覆盖")
            return nil
        }
        if status == errSecSuccess {
            NSLog("[PluginLoader] ⚠️ Keychain 报告签名戳 HMAC 密钥存在但读取失败，拒绝覆盖")
            return nil
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return nil
        }
        let data = Data(bytes)
        let b64 = data.base64EncodedString()
        guard SecureStore.setVerified(b64, for: keyName),
              SecureStore.value(for: keyName) == b64 else {
            return nil
        }
        return SymmetricKey(data: data)
    }

    /// 计算插件嵌套依赖清单指纹（高速元数据版）：覆盖
    /// 1) `<pluginDir>/Frameworks` 与 `<framework>/Frameworks` 下全部文件；
    /// 2) 插件目录内任意层级的 `*.dylib`（如 HotSpot21 下的 libTvboxJITWorker / libjvm / 原生桥接库）。
    /// 使用 lstat(size, mtime, inode) 替代对上百 MB 依赖文件做全量 SHA256，123 个文件耗时从 ~800ms 降至 ~3ms。
    nonisolated private static func dependencyManifestHash(directory: URL, binaryURL: URL) -> String {
        let fm = FileManager.default
        let rootPath = directory.standardizedFileURL.path
        let mainBinaryPath = binaryURL.standardizedFileURL.path
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return "unreadable-root"
        }
        var entries: [String: String] = [:]
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
            if values?.isSymbolicLink == true { continue }
            if values?.isDirectory == true {
                if name == "_CodeSignature" { enumerator.skipDescendants() }
                continue
            }
            guard values?.isRegularFile == true else { continue }
            let stdPath = url.standardizedFileURL.path
            guard stdPath.hasPrefix(rootPath + "/"), stdPath != mainBinaryPath else { continue }
            let rel = String(stdPath.dropFirst(rootPath.count + 1))
            let components = rel.split(separator: "/")
            let underFrameworks = rel.hasPrefix("Frameworks/") || (components.count > 1 && components.dropLast().contains("Frameworks"))
            let isDylib = url.pathExtension.lowercased() == "dylib"
            guard underFrameworks || isDylib else { continue }
            var st = stat()
            if Darwin.lstat(stdPath, &st) == 0 {
                entries[rel] = "\(st.st_size)|\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)|\(st.st_ino)"
            } else {
                entries[rel] = "unreadable"
            }
        }
        var hasher = SHA256()
        if entries.isEmpty {
            hasher.update(data: Data("no-deps".utf8))
        } else {
            for key in entries.keys.sorted() {
                hasher.update(data: Data("\(key)|\(entries[key] ?? "")\n".utf8))
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 计算当前外部插件的签名指纹（v7：证书哈希 + 宿主 BundleID + 插件 id/版本 + 主二进制 stat 元数据 + 嵌套依赖元数据指纹）。
    /// 使用 Darwin.stat 元数据替代全文件 SHA-256 并保留 Keychain HMAC 认证，使冷启动首帧前全量校验 < 5ms，
    /// 可识别换证、覆盖替换、路径替换与权限变更；二进制内容完整性最终由 AMFI 代码签名校验兜底。
    nonisolated private static func computeSigningFingerprint(
        directory: URL,
        manifest: GnoixPluginManifest,
        binaryURL: URL,
        cred: ResolvedSigningCredentials,
        hmacKey: SymmetricKey,
        hostBundleId: String,
        precomputedCertHash: String? = nil
    ) -> String? {
        // 使用 stat（跟随符号链接）读取主二进制元数据，避免 lstat 对符号链接只记录链接自身元数据而漏检目标文件替换
        var st = stat()
        let statResult: Int32 = binaryURL.path.withCString { cPath in
            stat(cPath, &st)
        }
        guard statResult == 0 else {
            return nil
        }
        let binaryMeta = "\(st.st_size)|\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)|\(st.st_ctimespec.tv_sec).\(st.st_ctimespec.tv_nsec)|\(st.st_ino)|\(st.st_mode)"
        let certHash = precomputedCertHash ?? SHA256.hash(data: cred.p12Data).compactMap { String(format: "%02x", $0) }.joined()
        let depsHash = dependencyManifestHash(directory: directory, binaryURL: binaryURL)
        let raw = "v7|\(certHash)|\(hostBundleId)|\(manifest.id)|\(manifest.version)|\(binaryMeta)|\(depsHash)"
        let code = HMAC<SHA256>.authenticationCode(for: Data(raw.utf8), using: hmacKey)
        let mac = code.map { String(format: "%02x", $0) }.joined()
        return "\(raw)|hmac=\(mac)"
    }

    nonisolated private static func isSignatureCacheValid(
        directory: URL,
        manifest: GnoixPluginManifest,
        binaryURL: URL,
        cred: ResolvedSigningCredentials,
        hmacKey: SymmetricKey,
        hostBundleId: String,
        precomputedCertHash: String? = nil
    ) -> Bool {
        guard let expected = computeSigningFingerprint(
            directory: directory,
            manifest: manifest,
            binaryURL: binaryURL,
            cred: cred,
            hmacKey: hmacKey,
            hostBundleId: hostBundleId,
            precomputedCertHash: precomputedCertHash
        ) else {
            return false
        }
        let stampURL = directory.appendingPathComponent(signStampFilename)
        guard let saved = try? String(contentsOf: stampURL, encoding: .utf8) else {
            return false
        }
        let trimmed = saved.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = Array(trimmed.utf8), b = Array(expected.utf8)
        guard a.count == b.count, !a.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in a.indices { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    nonisolated private static func writeSignatureStamp(
        directory: URL,
        manifest: GnoixPluginManifest,
        binaryURL: URL,
        cred: ResolvedSigningCredentials,
        hmacKey: SymmetricKey,
        hostBundleId: String
    ) {
        guard let fingerprint = computeSigningFingerprint(
            directory: directory,
            manifest: manifest,
            binaryURL: binaryURL,
            cred: cred,
            hmacKey: hmacKey,
            hostBundleId: hostBundleId
        ) else { return }
        let stampURL = directory.appendingPathComponent(signStampFilename)
        try? fingerprint.write(to: stampURL, atomically: true, encoding: .utf8)
    }

    nonisolated private static func resignIfPossibleWithDetail(
        directory: URL,
        manifest: GnoixPluginManifest?,
        binaryURL: URL?,
        cred: ResolvedSigningCredentials?,
        hmacKey: SymmetricKey?,
        hostBundleId: String,
        logs: inout [(String, SystemLogLevel)]
    ) -> (ok: Bool, errorDetail: String?) {
        guard let cred else {
            let msg = "未找到与宿主同 Team ID 的可用签名证书"
            logs.append(("重签跳过：\(msg)", .error))
            return (false, nil)
        }
        let fm = FileManager.default
        // 主动丢弃旧签名戳与文件级切片缓存，确保本次是完整重签而不是复用可能损坏的旧签名结果
        try? fm.removeItem(at: directory.appendingPathComponent(signStampFilename))
        try? fm.removeItem(at: directory.appendingPathComponent(".gnoix_slice_sign_cache.plist"))
        do {
            try ZSignBridge.signContainerMachOFiles(
                directory.path,
                p12Data: cred.p12Data,
                password: cred.password,
                provisionPath: cred.provisionPath,
                bundleId: hostBundleId
            )
            // 严格校验所有 Mach-O（含 HotSpot21 嵌套 dylib）：页哈希、CMS 签名槽与 CDHashes2 必须完整一致。
            // 任一文件签名失败/半签名时拒绝写入缓存戳，避免旧坏签名被永久复用。
            try ZSignBridge.verifyContainerMachOFiles(directory.path)
            if let manifest, let binaryURL, let hmacKey {
                writeSignatureStamp(
                    directory: directory,
                    manifest: manifest,
                    binaryURL: binaryURL,
                    cred: cred,
                    hmacKey: hmacKey,
                    hostBundleId: hostBundleId
                )
            }
            logs.append(("已使用[\(cred.label)]完成插件递归重签并通过签名校验：\(directory.lastPathComponent)", .info))
            return (true, nil)
        } catch {
            let detail = error.localizedDescription
            logs.append(("使用[\(cred.label)]重签失败：\(detail)", .error))
            return (false, detail)
        }
    }

    nonisolated private static func resignIfPossible(
        directory: URL,
        manifest: GnoixPluginManifest?,
        binaryURL: URL?,
        cred: ResolvedSigningCredentials?,
        hmacKey: SymmetricKey?,
        hostBundleId: String,
        logs: inout [(String, SystemLogLevel)]
    ) -> Bool {
        resignIfPossibleWithDetail(
            directory: directory,
            manifest: manifest,
            binaryURL: binaryURL,
            cred: cred,
            hmacKey: hmacKey,
            hostBundleId: hostBundleId,
            logs: &logs
        ).ok
    }

    private func isSignatureCacheValid(directory: URL, manifest: GnoixPluginManifest, binaryURL: URL) -> Bool {
        guard let cred = resolvePluginSigningCredentials(), let hmacKey = stampHmacKey() else {
            return false
        }
        let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
        return Self.isSignatureCacheValid(
            directory: directory,
            manifest: manifest,
            binaryURL: binaryURL,
            cred: cred,
            hmacKey: hmacKey,
            hostBundleId: hostBundleId
        )
    }

    private func resignIfPossible(directory: URL, manifest: GnoixPluginManifest? = nil, binaryURL: URL? = nil) -> Bool {
        let cred = resolvePluginSigningCredentials()
        let hmacKey = stampHmacKey()
        let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
        var logs: [(String, SystemLogLevel)] = []
        let ok = Self.resignIfPossible(
            directory: directory,
            manifest: manifest,
            binaryURL: binaryURL,
            cred: cred,
            hmacKey: hmacKey,
            hostBundleId: hostBundleId,
            logs: &logs
        )
        for (msg, lvl) in logs { log(msg, level: lvl) }
        return ok
    }

    /// 当用户新导入/更换企业证书或一年分发证书后，立即用新证书重签全部已安装的外部插件
    public func resignAllInstalledPluginsIfNeeded() {
        Self.pluginInstallLock.lock()
        defer { Self.pluginInstallLock.unlock() }
        let discovered = discover().filter { $0.source == .installed }
        for item in discovered {
            let binaryURL = locateBinary(manifest: item.manifest, directory: item.directory)
            _ = resignIfPossible(directory: item.directory, manifest: item.manifest, binaryURL: binaryURL)
        }
    }

    private func log(_ message: String, level: SystemLogLevel) {
        SystemLogManager.shared.log(message, level: level, tag: "PluginLoader")
    }

    // MARK: - 安装 / 卸载（供插件管理 UI 调用）

    /// 插件目录变更全局互斥锁：串行化「解压 → 拷贝 → ZSign 重签 → 写签名戳」与批量重签/卸载，
    /// 防止自动更新与手动导入并发互相删除/覆盖同一插件目录，或并发 ZSign 产生半签名状态
    nonisolated private static let pluginInstallLock = NSLock()

    private struct InstallPluginWorkResult: Sendable {
        let manifest: GnoixPluginManifest
        let deferredMeta: DeferredPluginMeta?
        let resignNotice: String?
        let logs: [(String, SystemLogLevel)]
    }

    nonisolated private static func stageAndInstallPlugin(
        sourceURL: URL,
        expectedID: String?,
        pluginsDirectory: URL,
        requiresBundleEmbed: Bool,
        existingInstalledDirsByID: [String: URL],
        cred: ResolvedSigningCredentials?,
        hmacKey: SymmetricKey?,
        hostBundleId: String
    ) throws -> InstallPluginWorkResult {
        // 整个解压/拷贝/重签/写戳过程持锁，避免并发安装同一插件 id 互相踩踏
        Self.pluginInstallLock.lock()
        defer { Self.pluginInstallLock.unlock() }
        var logs: [(String, SystemLogLevel)] = []
        let fm = FileManager.default
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let tempStage = fm.temporaryDirectory.appendingPathComponent("GnoixPluginImport-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempStage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempStage) }

        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir)

        let stagingRoot: URL
        if exists && isDir.boolValue {
            let copied = tempStage.appendingPathComponent(sourceURL.lastPathComponent, isDirectory: true)
            try fm.copyItem(at: sourceURL, to: copied)
            stagingRoot = copied
        } else {
            let ext = sourceURL.pathExtension.lowercased()
            guard ext == "gnoixplugin" || ext == "zip" else {
                // 最容易发生的是把「沙盒插件」(.dylib/.deb) 误选到这里，直接给出正确去处而不是泛化报错
                if ext == "dylib" || ext == "deb" {
                    throw GnoixPluginInstallError.invalidPackage("这是沙盒插件（.\(ext)），用于注入沙盒应用，不是 Gnoix 宿主插件。\n请在「容器/自签 → 应用详情 → 沙盒插件」或「沙盒设置 → 公共沙盒插件库」中导入。")
                }
                throw GnoixPluginInstallError.invalidPackage("仅支持 .gnoixplugin、.zip 或 .framework 目录")
            }
            // 先通过四级容错转存引擎把外部安全作用域/云盘/微信文件拷入沙盒临时目录再解压，避免 unzipItem 直接打开外部句柄失败
            let stageSubdir = "PluginImport-\(UUID().uuidString)"
            defer {
                try? fm.removeItem(at: fm.temporaryDirectory.appendingPathComponent(stageSubdir, isDirectory: true))
            }
            let localArchiveURL = try DocumentPickerHelper.stageFileToSandboxSafely(from: sourceURL, subdirectory: stageSubdir)
            try fm.unzipItem(at: localArchiveURL, to: tempStage)
            stagingRoot = unwrapSingleContainerDirIfNeeded(in: tempStage)
        }

        guard let parsed = parseManifest(in: stagingRoot) else {
            throw GnoixPluginInstallError.invalidPackage("未找到有效的 manifest.json 或带 GnoixPluginID 的 Info.plist")
        }
        let manifest = parsed.manifest
        // 第 4 批 hotd0g：更新安装必须校验包内 manifest.id 与索引 id 一致，防换包投毒
        if let expectedID = expectedID?.trimmingCharacters(in: .whitespacesAndNewlines), !expectedID.isEmpty,
           manifest.id.caseInsensitiveCompare(expectedID) != .orderedSame {
            throw GnoixPluginInstallError.invalidPackage("插件包 manifest.id（\(manifest.id)）与索引 id（\(expectedID)）不一致，已拒绝安装")
        }
        guard manifest.apiVersion == Self.apiVersion else {
            throw GnoixPluginInstallError.incompatibleAPI(pluginVersion: manifest.apiVersion, hostVersion: Self.apiVersion)
        }
        guard locateBinary(manifest: manifest, directory: stagingRoot, logs: &logs) != nil else {
            throw GnoixPluginInstallError.invalidPackage("插件包内缺少可加载的 .framework 或 .dylib")
        }

        try fm.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        let folderName = (stagingRoot.pathExtension == "framework")
            ? stagingRoot.lastPathComponent
            : manifest.id
        let destURL = pluginsDirectory.appendingPathComponent(folderName, isDirectory: true)

        // 若同一 id 曾以不同目录名安装过，先清理旧目录避免重复
        if let existingDir = existingInstalledDirsByID[manifest.id],
           existingDir.standardizedFileURL != destURL.standardizedFileURL {
            try? fm.removeItem(at: existingDir)
        }
        if fm.fileExists(atPath: destURL.path) {
            try fm.removeItem(at: destURL)
        }
        try fm.copyItem(at: stagingRoot, to: destURL)

        var resignNotice: String? = nil
        if requiresBundleEmbed {
            resignNotice = "当前为分发证书宿主（无 get-task-allow），请点击插件页顶部的「内嵌插件并重签安装」，将插件写入安装包并覆盖安装后即可正常加载。"
        } else {
            // 开发证书模式下预重签并写入签名缓存
            let installedBinary = locateBinary(manifest: manifest, directory: destURL, logs: &logs)
            let resignRes = resignIfPossibleWithDetail(
                directory: destURL,
                manifest: manifest,
                binaryURL: installedBinary,
                cred: cred,
                hmacKey: hmacKey,
                hostBundleId: hostBundleId,
                logs: &logs
            )
            if !resignRes.ok {
                if let detail = resignRes.errorDetail, !detail.isEmpty {
                    resignNotice = "注意：插件已保存，但本地重签失败：\(detail)"
                } else {
                    resignNotice = "注意：插件已保存，但当前未检测到可用的同源签名证书，重启前请先完成 Apple ID 登录或导入同源 P12 证书。"
                }
            }
        }

        return InstallPluginWorkResult(
            manifest: manifest,
            deferredMeta: parsed.deferredMeta,
            resignNotice: resignNotice,
            logs: logs
        )
    }

    private func finalizeInstalledPlugin(_ result: InstallPluginWorkResult) -> GnoixPluginManifest {
        let manifest = result.manifest
        if let meta = result.deferredMeta {
            deferredPluginMetaByID[manifest.id] = meta
        }
        for (msg, lvl) in result.logs {
            log(msg, level: lvl)
        }

        // 确保导入后默认处于启用状态，并清除同 id 的待卸载内嵌标记
        var disabled = disabledPluginIDs
        disabled.remove(manifest.id)
        UserDefaults.standard.set(Array(disabled).sorted(), forKey: Self.disabledPluginsDefaultsKey)
        if pendingRemoveEmbeddedPluginIDs.contains(manifest.id) {
            var pendingRemove = pendingRemoveEmbeddedPluginIDs
            pendingRemove.remove(manifest.id)
            pendingRemoveEmbeddedPluginIDs = pendingRemove
            UserDefaults.standard.set(Array(pendingRemove).sorted(), forKey: Self.pendingRemoveEmbeddedPluginsDefaultsKey)
        }

        lastInstallResignNotice = result.resignNotice
        needsRestartToApplyChanges = true
        refreshDiscoveredRecords()
        log("[\(manifest.id)] ✅ 已安装外部插件 \(manifest.name) v\(manifest.version)", level: .info)
        return manifest
    }

    /// 异步安装外部插件：将解压、拷贝、ZSign 递归重签与校验放到后台线程，避免阻塞主线程（尤其 iOS 16 低内存设备）
    @discardableResult
    public func installPluginAsync(from sourceURL: URL, expectedID: String? = nil) async throws -> GnoixPluginManifest {
        lastInstallResignNotice = nil
        let pluginsDir = pluginsDirectory
        let needsEmbed = requiresBundleEmbedToLoadPlugins
        let existingDirs = Dictionary(
            discover()
                .filter { $0.source == .installed }
                .map { ($0.manifest.id, $0.directory) },
            uniquingKeysWith: { first, _ in first }
        )
        let cred = needsEmbed ? nil : resolvePluginSigningCredentials()
        let hmacKey = needsEmbed ? nil : stampHmacKey()
        let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"

        let result = try await Task.detached(priority: .userInitiated) {
            try Self.stageAndInstallPlugin(
                sourceURL: sourceURL,
                expectedID: expectedID,
                pluginsDirectory: pluginsDir,
                requiresBundleEmbed: needsEmbed,
                existingInstalledDirsByID: existingDirs,
                cred: cred,
                hmacKey: hmacKey,
                hostBundleId: hostBundleId
            )
        }.value
        return finalizeInstalledPlugin(result)
    }

    /// 安装外部插件：支持 `.gnoixplugin` / `.zip` 压缩包，以及 `.framework` 或插件目录
    @discardableResult
    public func installPlugin(from sourceURL: URL, expectedID: String? = nil) throws -> GnoixPluginManifest {
        lastInstallResignNotice = nil
        let needsEmbed = requiresBundleEmbedToLoadPlugins
        let existingDirs = Dictionary(
            discover()
                .filter { $0.source == .installed }
                .map { ($0.manifest.id, $0.directory) },
            uniquingKeysWith: { first, _ in first }
        )
        let cred = needsEmbed ? nil : resolvePluginSigningCredentials()
        let hmacKey = needsEmbed ? nil : stampHmacKey()
        let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
        let result = try Self.stageAndInstallPlugin(
            sourceURL: sourceURL,
            expectedID: expectedID,
            pluginsDirectory: pluginsDirectory,
            requiresBundleEmbed: needsEmbed,
            existingInstalledDirsByID: existingDirs,
            cred: cred,
            hmacKey: hmacKey,
            hostBundleId: hostBundleId
        )
        return finalizeInstalledPlugin(result)
    }

    /// 卸载外部安装的插件（内嵌插件不可卸载，只能禁用）
    public func uninstallPlugin(id: String) throws {
        guard let record = records.first(where: { $0.id == id && $0.source == .installed }) else { return }
        Self.pluginInstallLock.lock()
        defer { Self.pluginInstallLock.unlock() }
        try FileManager.default.removeItem(at: record.directory)
        var disabled = disabledPluginIDs
        disabled.remove(id)
        UserDefaults.standard.set(Array(disabled).sorted(), forKey: Self.disabledPluginsDefaultsKey)
        needsRestartToApplyChanges = true
        refreshDiscoveredRecords()
        log("[\(id)] 🗑️ 已卸载外部插件 \(record.name)", level: .info)
    }

    /// 兼容旧调用
    public func install(from source: URL) throws -> URL {
        let manifest = try installPlugin(from: source)
        return pluginsDirectory.appendingPathComponent(manifest.id, isDirectory: true)
    }

    /// 解压 zip 后若顶层只有一个非 .framework 的包装文件夹（排除 __MACOSX），自动向内展开一层
    nonisolated private static func unwrapSingleContainerDirIfNeeded(in dir: URL) -> URL {
        if parseManifest(in: dir) != nil { return dir }
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return dir
        }
        let meaningful = items.filter { $0.lastPathComponent != "__MACOSX" }
        if meaningful.count == 1 {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: meaningful[0].path, isDirectory: &isDir), isDir.boolValue {
                return meaningful[0]
            }
        }
        return dir
    }
}
