//
//  GnoixContainerService.swift
//  Gnoix
//
//  容器能力的统一服务层：
//  - 所有 UI / 快捷方式 / URL / 分享 / LC 模块的容器操作都从这里进入；
//  - 证书读取与 LC 官方签名回退统一走 Gnoix 免 JIT 证书与 ZSignBridge；
//  - 应用元数据通过 LCContainerModule 的官方 LCAppInfo 模型读写，
//    避免 Gnoix 与 LC 两套模型各自解析和写坏 LCAppInfo.plist。
//

import Foundation
import LCContainerModule

public final class GnoixContainerService {
    public static let shared = GnoixContainerService()

    private let manager: GnoixContainerManager
    private var lastCatalogAuditSignature: String?

    private init(manager: GnoixContainerManager = .shared) {
        self.manager = manager
    }

    // MARK: - 证书（唯一来源：Gnoix 免 JIT 证书存储）

    /// LC 的 certificateData 钩子、Gnoix 签名桥与容器安装共用同一份证书数据。
    public func certificateData() -> Data? {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: UDKey.Container.certificateData), data.count >= 500 {
            return data
        }
        if Thread.isMainThread {
            let healed = MainActor.assumeIsolated { manager.hasJITLessCertificate }
            if healed, let data = defaults.data(forKey: UDKey.Container.certificateData) {
                return data
            }
        }
        return nil
    }

    /// 空密码同样是合法证书密码，返回空串（非 nil）避免官方 LC 签名流程提前跳过。
    public func certificatePassword() -> String? {
        let keychainPassword = GnoixContainerManager.loadJITLessCertificatePassword()
        if !keychainPassword.isEmpty {
            return keychainPassword
        }
        return UserDefaults.standard.string(forKey: UDKey.Container.certificatePassword) ?? ""
    }

    // MARK: - 官方 LCAppInfo 元数据读写（UI / 引擎统一经服务层，内部走官方 LCAppInfo）

    public func readAppInfo(folderName: String) -> [String: Any]? {
        if let info = GnoixLCAppCatalog.readAppInfo(folderName: folderName) {
            return info
        }
        // 仅当官方模型无法解析（例如目录暂不可读/新目录尚未落盘）时回退原始 plist 读取。
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Applications", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent("LCAppInfo.plist")
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        return plist
    }

    @discardableResult
    public func writeAppInfo(folderName: String, info: [String: Any]) -> Bool {
        if GnoixLCAppCatalog.writeAppInfo(folderName: folderName, info: info) {
            return true
        }
        // 官方 LCAppInfo 写入失败时兜底，确保安装/迁移不会丢配置。
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Applications", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent("LCAppInfo.plist")
        guard let data = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0) else {
            return false
        }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            NSLog("[GnoixContainerService] ⚠️ LCAppInfo 写入失败 %@: %@", folderName, error.localizedDescription)
            return false
        }
    }

    @discardableResult
    public func updateAppInfo(
        folderName: String,
        updates: [String: Any] = [:],
        removeKeys: [String] = []
    ) -> Bool {
        guard var merged = readAppInfo(folderName: folderName) else { return false }
        for (key, value) in updates {
            merged[key] = value
        }
        for key in removeKeys {
            merged.removeValue(forKey: key)
        }
        return writeAppInfo(folderName: folderName, info: merged)
    }

    // MARK: - 多任务启动前历史元数据兼容（官方 LCAppInfo 统一读写）

    /// 多任务启动前对齐历史 LCAppInfo 兼容字段（原先散落在 ObjC 控制器中的直接 plist 写盘）。
    @discardableResult
    public func normalizeLegacyMultiTaskAppInfo(folderName: String) -> Bool {
        guard var info = readAppInfo(folderName: folderName) else { return false }
        var dirty = false
        let isUserCustomCompat = (info["GnoixUserCustomCompat"] as? Bool) == true
        if !isUserCustomCompat {
            // 保留已有文件选择器兼容开关值，仅对尚未设置 spoofSDKVersion 的客态补齐原始 SDK 伪装。
            if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let appDir = docs.appendingPathComponent("Applications").appendingPathComponent(folderName)
                if let data = try? Data(contentsOf: appDir.appendingPathComponent("Info.plist")),
                   let plist = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
                   let execName = plist["CFBundleExecutable"] as? String, !execName.isEmpty {
                    let execPath = appDir.appendingPathComponent(execName).path
                    if GnoixContainerManager.applyAutoSpoofSDKVersionIfNeeded(
                        to: &info,
                        executablePath: execPath
                    ) {
                        dirty = true
                    }
                }
            }
        }
        if (info["hideLiveContainer"] as? Bool) == true &&
            (info["GnoixUserExplicitHideLC"] as? Bool) != true &&
            !isUserCustomCompat {
            info["hideLiveContainer"] = false
            dirty = true
        }
        if (info["dontInjectTweakLoader"] as? Bool) != true {
            info["dontInjectTweakLoader"] = true
            dirty = true
        }
        if info["dontLoadTweakLoader"] == nil {
            info["dontLoadTweakLoader"] = (info["GnoixUserSafeMode"] as? Bool) ?? false
            dirty = true
        }
        guard dirty else { return false }
        return writeAppInfo(folderName: folderName, info: info)
    }

    // MARK: - 应用扫描与安装 / 维护操作（统一入口）

    @MainActor
    public func scanInstalledApps(force: Bool = true) {
        manager.scanInstalledApps(force: force)
        // 用官方 LCAppInfo 模型审计一遍，按变化去重输出差异与残留诊断信息，避免重复刷屏。
        let audit = GnoixLCAppCatalog.auditCatalog()
        let gnoixFolders = Set(manager.installedApps.map(\.folderName))
        let validLCFolders = Set(audit.validPrivateFolders)
        let onlyInGnoix = gnoixFolders.subtracting(validLCFolders).sorted()
        let onlyInLC = validLCFolders.subtracting(gnoixFolders).sorted()

        let signature = [
            "g:\(gnoixFolders.count)",
            "lc:\(audit.validPrivateFolders.count)",
            "og:\(onlyInGnoix.joined(separator: ","))",
            "ol:\(onlyInLC.joined(separator: ","))",
            "b:\(audit.brokenPrivateFolders.joined(separator: ","))",
            "s:\(audit.sharedOnlyFolders.joined(separator: ","))"
        ].joined(separator: "|")

        guard signature != lastCatalogAuditSignature else { return }
        lastCatalogAuditSignature = signature

        if !onlyInGnoix.isEmpty || !onlyInLC.isEmpty {
            GnoixWriteContainerBootLog("⚠️ [ContainerService] Gnoix 与官方 LC 有效应用不一致: gnoix=\(gnoixFolders.count), lc=\(audit.validPrivateFolders.count), 仅Gnoix=\(onlyInGnoix), 仅LC=\(onlyInLC)")
        }
        if !audit.brokenPrivateFolders.isEmpty {
            GnoixWriteContainerBootLog("ℹ️ [ContainerService] 检测到 \(audit.brokenPrivateFolders.count) 个缺少有效 Info.plist 的残留容器条目: \(audit.brokenPrivateFolders.joined(separator: ", "))（可在「存储与文件管理 → 临时与解压残留」中清理）")
        }
        if !audit.sharedOnlyFolders.isEmpty {
            GnoixWriteContainerBootLog("ℹ️ [ContainerService] 检测到 App Group 共享目录另有 \(audit.sharedOnlyFolders.count) 个容器应用: \(audit.sharedOnlyFolders.joined(separator: ", "))（未计入私有容器列表）")
        }
    }

    @MainActor
    @discardableResult
    public func installIPAIntoContainer(
        ipaURL: URL,
        overwriteTargetApp: ContainerAppItem? = nil,
        overrideDisplayName: String? = nil,
        installSettings: PreInstallSettings? = nil
    ) async -> (success: Bool, message: String) {
        await manager.installIPAIntoContainer(
            ipaURL: ipaURL,
            overwriteTargetApp: overwriteTargetApp,
            overrideDisplayName: overrideDisplayName,
            installSettings: installSettings
        )
    }

    @MainActor
    @discardableResult
    public func cloneInstalledApp(_ app: ContainerAppItem) async -> (success: Bool, message: String) {
        await manager.cloneInstalledApp(app)
    }

    @MainActor
    @discardableResult
    public func resignApp(_ app: ContainerAppItem) async -> (success: Bool, message: String) {
        await manager.resignApp(app)
    }

    @MainActor
    public func deleteApp(_ app: ContainerAppItem, deleteData: Bool = true) {
        manager.deleteApp(app, deleteData: deleteData)
    }

    @MainActor
    public func setJITEnabled(_ enabled: Bool, for app: ContainerAppItem) {
        manager.setJITEnabled(enabled, for: app)
    }

    @MainActor
    public func repairContainerDataDirectory(for app: ContainerAppItem) {
        manager.repairContainerDataDirectory(for: app)
    }

    // MARK: - 启动（UI / 快捷方式 / URL / 分享 / LC 钩子的唯一入口）

    @MainActor
    public func launchApp(_ app: ContainerAppItem, withJIT: Bool? = nil, forceClassic: Bool = false) {
        manager.launchApp(app, withJIT: withJIT, forceClassic: forceClassic)
    }

    @MainActor
    public func launchAppInMultitask(_ app: ContainerAppItem, fullscreen: Bool? = nil) {
        manager.launchAppInMultitask(app, fullscreen: fullscreen)
    }

    @MainActor
    public func launchAppWithInternalJIT(_ app: ContainerAppItem) async {
        await manager.launchAppWithInternalJIT(app)
    }

    @MainActor
    public func launchAppWithExternalJIT(_ app: ContainerAppItem, type: String = "stikjit") async {
        await manager.launchAppWithExternalJIT(app, type: type)
    }

    @MainActor
    public func launchAppFromLCModule(
        folderName: String,
        dataUUID: String?,
        multitask: Bool
    ) -> (success: Bool, errorMessage: String?) {
        manager.launchAppFromLCModule(folderName: folderName, dataUUID: dataUUID, multitask: multitask)
    }

    // MARK: - 统一签名桥（LC 官方签名回退 → Gnoix ZSignBridge）

    /// LC 官方 `LCUtils.signAppBundleWithURL:` 的宿主桥接实现（兼容旧版 `signAppBundleWithZSign:`）。
    /// 返回 NSProgress 以兼容 LCAppModel 进度回调，真实签名在后台队列执行。
    public func signAppBundleForLC(
        atPath path: String,
        completion: @escaping (Bool, NSError?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(false, NSError(domain: "GnoixContainerService", code: 1, userInfo: [NSLocalizedDescriptionKey: "容器服务不可用"])) }
                return
            }
            let p12Data = self.certificateData()
            let password = self.certificatePassword() ?? ""
            let provPath = MainActor.assumeIsolated { self.manager.getEffectiveContainerProvisionPath() }
            let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    guard let p12Data, p12Data.count >= 500 else {
                        throw NSError(domain: "GnoixContainerService", code: 2, userInfo: [NSLocalizedDescriptionKey: "未找到有效的免 JIT 签名证书"])
                    }
                    try ZSignBridge.signContainerMachOFiles(
                        path,
                        p12Data: p12Data,
                        password: password,
                        provisionPath: provPath,
                        bundleId: hostBundleId
                    )
                    progress.completedUnitCount = 100
                    DispatchQueue.main.async { completion(true, nil) }
                } catch let error as NSError {
                    DispatchQueue.main.async { completion(false, error) }
                }
            }
        }
        return progress
    }

    /// LC `LCUtils.signFilesWithURLs:` 的宿主桥接实现（兼容旧版 `signFilesWithZSignWithURLs:`）：按父目录去重后使用 Gnoix ZSignBridge 签名。
    public func signMachOFilesForLC(
        atPaths paths: [String],
        completion: @escaping (Bool, NSError?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let directories = Array(Set(paths.compactMap { path -> String? in
            guard !path.isEmpty else { return nil }
            let url = URL(fileURLWithPath: path)
            let parent = url.deletingLastPathComponent().path
            return parent.isEmpty ? nil : parent
        })).sorted()
        guard !directories.isEmpty else {
            DispatchQueue.main.async { completion(true, nil) }
            progress.completedUnitCount = 100
            return progress
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(false, NSError(domain: "GnoixContainerService", code: 1, userInfo: [NSLocalizedDescriptionKey: "容器服务不可用"])) }
                return
            }
            let p12Data = self.certificateData()
            let password = self.certificatePassword() ?? ""
            let provPath = MainActor.assumeIsolated { self.manager.getEffectiveContainerProvisionPath() }
            let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    guard let p12Data, p12Data.count >= 500 else {
                        throw NSError(domain: "GnoixContainerService", code: 2, userInfo: [NSLocalizedDescriptionKey: "未找到有效的免 JIT 签名证书"])
                    }
                    for (idx, dir) in directories.enumerated() {
                        try ZSignBridge.signContainerMachOFiles(
                            dir,
                            p12Data: p12Data,
                            password: password,
                            provisionPath: provPath,
                            bundleId: hostBundleId
                        )
                        progress.completedUnitCount = Int64(Double(idx + 1) / Double(directories.count) * 100)
                    }
                    DispatchQueue.main.async { completion(true, nil) }
                } catch let error as NSError {
                    DispatchQueue.main.async { completion(false, error) }
                }
            }
        }
        return progress
    }
}

/// 供多任务 Objective-C 控制器调用的 C 桥接入口（内部转交统一容器服务 / 官方 LCAppInfo 模型）。
@_cdecl("GnoixNormalizeLegacyMultiTaskLCAppInfo")
public func GnoixNormalizeLegacyMultiTaskLCAppInfo(_ folderName: UnsafePointer<CChar>) -> Bool {
    let folder = String(cString: folderName)
    guard !folder.isEmpty else { return false }
    return GnoixContainerService.shared.normalizeLegacyMultiTaskAppInfo(folderName: folder)
}
