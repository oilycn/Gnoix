//
//  ContainerDataProfileManager.swift
//  Gnoix
//
//  对齐 LiveContainer 3.x：单 App 多数据容器（大号/小号免重复占空间）、
//  单独清空隔离 Keychain、以及容器数据 .zip 一键备份导出与恢复导入。
//

import Foundation
import SwiftUI
import UIKit
import Security
import UniformTypeIdentifiers
import ZIPFoundation

public struct ContainerDataProfile: Identifiable, Equatable {
    public let id: String // dataUUID
    public var name: String
    public let createdAt: TimeInterval
    public let isActive: Bool
    public let sizeBytes: Int64
    public var isolateAppGroup: Bool = false
    public var spoofIdentifierForVendor: Bool = false

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

@MainActor
public final class ContainerDataProfileManager {
    public static let shared = ContainerDataProfileManager()
    private init() {}

    private var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private func dataFolderURL(for uuid: String) -> URL {
        documentsURL
            .appendingPathComponent("Data", isDirectory: true)
            .appendingPathComponent("Application", isDirectory: true)
            .appendingPathComponent(uuid, isDirectory: true)
    }

    private func readContainerInfo(for uuid: String) -> [String: Any] {
        let url = dataFolderURL(for: uuid).appendingPathComponent("LCContainerInfo.plist")
        guard let data = try? Data(contentsOf: url),
              let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    /// 逐容器隔离开关（写 LCContainerInfo.plist，LC 核心下次启动读取）。
    /// 开启 App Group 隔离后客态读的是容器内独立目录，旧共享目录里的登录态不会带过来，需重新登录。
    public func setIsolation(for uuid: String, isolateAppGroup: Bool? = nil, spoofIdentifierForVendor: Bool? = nil) {
        var info = readContainerInfo(for: uuid)
        if let isolateAppGroup { info["isolateAppGroup"] = isolateAppGroup }
        if let spoofIdentifierForVendor {
            info["spoofIdentifierForVendor"] = spoofIdentifierForVendor
            if spoofIdentifierForVendor && ((info["spoofedIdentifierForVendor"] as? String) ?? "").isEmpty {
                info["spoofedIdentifierForVendor"] = UUID().uuidString
            }
        }
        let url = dataFolderURL(for: uuid).appendingPathComponent("LCContainerInfo.plist")
        if let data = try? PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0) {
            try? data.write(to: url, options: .atomic)
        }
        NSLog("[DataProfile] 🔒 容器 %@ 隔离设置 isolateAppGroup=%@ spoofIDFV=%@", uuid,
              String(describing: info["isolateAppGroup"]), String(describing: info["spoofIdentifierForVendor"]))
    }

    private func readLCInfo(for app: ContainerAppItem) -> [String: Any] {
        GnoixContainerService.shared.readAppInfo(folderName: app.folderName) ?? [:]
    }

    private func writeLCInfo(_ dict: [String: Any], for app: ContainerAppItem) {
        _ = GnoixContainerService.shared.writeAppInfo(folderName: app.folderName, info: dict)
    }

    private func ensureStandardSubdirectories(at containerURL: URL) {
        let fm = FileManager.default
        for sub in ["Documents", "Library/Preferences", "Library/Caches", "tmp"] {
            try? fm.createDirectory(at: containerURL.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
        }
    }

    private func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        var total: Int64 = 0
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles]) {
            for case let fileURL as URL in enumerator {
                if let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                   vals.isRegularFile == true,
                   let size = vals.fileSize {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    // MARK: - 1. 多数据容器 CRUD

    public func listProfiles(for app: ContainerAppItem) -> [ContainerDataProfile] {
        var info = readLCInfo(for: app)
        let activeUUID = (info["LCDataUUID"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? app.dataUUID
        var rawList = info["GnoixDataContainers"] as? [[String: Any]] ?? []

        // 兼容迁移：确保当前激活的 LCDataUUID 一定存在于列表中
        if !activeUUID.isEmpty && !rawList.contains(where: { ($0["uuid"] as? String) == activeUUID }) {
            rawList.insert([
                "uuid": activeUUID,
                "name": "默认容器",
                "createdAt": Date().timeIntervalSince1970
            ], at: 0)
            info["GnoixDataContainers"] = rawList
            writeLCInfo(info, for: app)
        }

        return rawList.compactMap { entry in
            guard let uuid = entry["uuid"] as? String, !uuid.isEmpty else { return nil }
            let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let createdAt = (entry["createdAt"] as? Double) ?? 0
            let size = directorySize(at: dataFolderURL(for: uuid))
            let containerInfo = readContainerInfo(for: uuid)
            return ContainerDataProfile(
                id: uuid,
                name: (name?.isEmpty == false) ? name! : "数据容器",
                createdAt: createdAt,
                isActive: uuid == activeUUID,
                sizeBytes: size,
                isolateAppGroup: (containerInfo["isolateAppGroup"] as? Bool) ?? false,
                spoofIdentifierForVendor: (containerInfo["spoofIdentifierForVendor"] as? Bool) ?? false
            )
        }
    }

    // MARK: - 列表/切换器入口（带内存缓存，避免 SwiftUI 重绘时反复读盘）

    private let cacheLock = NSLock()
    private var profileRefsCache: [String: [(uuid: String, name: String)]] = [:]
    private var profileNameCache: [String: String] = [:]

    /// 仅读 LCAppInfo 的容器清单（uuid+name），供 App 列表展开与切换器标注。
    public func profileRefs(for app: ContainerAppItem) -> [(uuid: String, name: String)] {
        cacheLock.lock()
        if let cached = profileRefsCache[app.folderName] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let info = readLCInfo(for: app)
        let raw = info["GnoixDataContainers"] as? [[String: Any]] ?? []
        let refs = raw.compactMap { entry -> (uuid: String, name: String)? in
            guard let uuid = entry["uuid"] as? String, !uuid.isEmpty else { return nil }
            let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (uuid, (name?.isEmpty == false) ? name! : "数据容器")
        }

        cacheLock.lock()
        profileRefsCache[app.folderName] = refs
        cacheLock.unlock()
        return refs
    }

    /// App 列表展开：多容器应用除默认入口外，每个容器一个「App · 容器名」入口。
    public func expandedDisplayApps(_ apps: [ContainerAppItem]) -> [ContainerAppItem] {
        apps.flatMap { app -> [ContainerAppItem] in
            let refs = profileRefs(for: app)
            guard refs.count > 1 else { return [app] }
            let extras = refs.filter { $0.uuid != app.dataUUID }.map { ref in
                ContainerAppItem(
                    id: "\(app.id)#\(ref.uuid)",
                    name: "\(app.name) · \(ref.name)",
                    bundleId: app.bundleId,
                    version: app.version,
                    folderName: app.folderName,
                    dataUUID: ref.uuid,
                    appURL: app.appURL,
                    iconImage: app.iconImage,
                    sizeString: app.sizeString,
                    installedDate: app.installedDate,
                    dataDirectoryError: nil,
                    isJITEnabled: app.isJITEnabled
                )
            }
            return [app] + extras
        }
    }

    /// 多任务窗口标题：多容器时标容器名，单容器保持原名。
    public func displayName(for app: ContainerAppItem, dataUUID: String) -> String {
        if app.name.contains(" · ") { return app.name }
        let key = "\(app.folderName)#\(dataUUID)"
        cacheLock.lock()
        if let cached = profileNameCache[key] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let refs = profileRefs(for: app)
        let result: String
        if refs.count > 1, let ref = refs.first(where: { $0.uuid == dataUUID }) {
            result = "\(app.name) · \(ref.name)"
        } else {
            result = app.name
        }

        cacheLock.lock()
        profileNameCache[key] = result
        cacheLock.unlock()
        return result
    }

    public func invalidateProfileNameCache() {
        cacheLock.lock()
        profileNameCache.removeAll()
        profileRefsCache.removeAll()
        cacheLock.unlock()
    }

    @discardableResult
    public func createProfile(for app: ContainerAppItem, name: String) -> ContainerDataProfile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "小号容器" : trimmed
        let newUUID = UUID().uuidString
        _ = try? GnoixContainerManager.createContainerDataDirectory(
            uuid: newUUID,
            bundleId: app.bundleId,
            baseDirectory: documentsURL.appendingPathComponent("Data/Application", isDirectory: true)
        )

        var info = readLCInfo(for: app)
        var rawList = info["GnoixDataContainers"] as? [[String: Any]] ?? []
        let activeUUID = (info["LCDataUUID"] as? String) ?? app.dataUUID
        if !activeUUID.isEmpty && !rawList.contains(where: { ($0["uuid"] as? String) == activeUUID }) {
            rawList.insert(["uuid": activeUUID, "name": "默认容器", "createdAt": Date().timeIntervalSince1970 - 1], at: 0)
        }
        let now = Date().timeIntervalSince1970
        rawList.append([
            "uuid": newUUID,
            "name": finalName,
            "createdAt": now
        ])
        info["GnoixDataContainers"] = rawList
        writeLCInfo(info, for: app)
        invalidateProfileNameCache()
        GnoixContainerService.shared.scanInstalledApps()
        NSLog("[DataProfile] ✅ 已为《%@》创建新数据容器: %@ (%@)", app.name, finalName, newUUID)

        return ContainerDataProfile(id: newUUID, name: finalName, createdAt: now, isActive: false, sizeBytes: 0)
    }

    public func setActiveProfile(_ uuid: String, for app: ContainerAppItem) {
        guard !uuid.isEmpty else { return }
        _ = try? GnoixContainerManager.createContainerDataDirectory(
            uuid: uuid,
            bundleId: app.bundleId,
            baseDirectory: documentsURL.appendingPathComponent("Data/Application", isDirectory: true)
        )
        var info = readLCInfo(for: app)
        info["LCDataUUID"] = uuid
        writeLCInfo(info, for: app)
        invalidateProfileNameCache()
        GnoixContainerService.shared.scanInstalledApps()
        NSLog("[DataProfile] 🔄 已切换《%@》默认数据容器为: %@", app.name, uuid)
    }

    public func renameProfile(_ uuid: String, to newName: String, for app: ContainerAppItem) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var info = readLCInfo(for: app)
        var rawList = info["GnoixDataContainers"] as? [[String: Any]] ?? []
        for idx in rawList.indices {
            if (rawList[idx]["uuid"] as? String) == uuid {
                rawList[idx]["name"] = trimmed
            }
        }
        info["GnoixDataContainers"] = rawList
        writeLCInfo(info, for: app)
        invalidateProfileNameCache()
        GnoixContainerService.shared.scanInstalledApps()
    }

    public func deleteProfile(_ uuid: String, for app: ContainerAppItem) -> Bool {
        var info = readLCInfo(for: app)
        var rawList = info["GnoixDataContainers"] as? [[String: Any]] ?? []
        guard rawList.count > 1 else { return false }

        // 若该数据容器正在多任务中运行，先终止对应会话
        if GnoixMultitaskManager.shared.sessions.contains(where: { $0.id == uuid }) {
            GnoixMultitaskManager.shared.terminateSession(uuid)
        }

        rawList.removeAll { ($0["uuid"] as? String) == uuid }
        info["GnoixDataContainers"] = rawList

        if (info["LCDataUUID"] as? String) == uuid, let fallback = rawList.first?["uuid"] as? String {
            info["LCDataUUID"] = fallback
        }
        writeLCInfo(info, for: app)
        invalidateProfileNameCache()

        clearIsolatedKeychain(for: uuid, app: app)
        try? FileManager.default.removeItem(at: dataFolderURL(for: uuid))
        GnoixContainerService.shared.scanInstalledApps()
        NSLog("[DataProfile] 🗑️ 已删除《%@》数据容器: %@", app.name, uuid)
        return true
    }

    public func launchProfileInMultitask(_ uuid: String, for app: ContainerAppItem) {
        _ = try? GnoixContainerManager.createContainerDataDirectory(
            uuid: uuid,
            bundleId: app.bundleId,
            baseDirectory: documentsURL.appendingPathComponent("Data/Application", isDirectory: true)
        )
        if GnoixMultitaskManager.shared.isMultitaskSupported {
            GnoixMultitaskManager.shared.launchOrFocus(app: app, dataUUID: uuid)
        } else {
            setActiveProfile(uuid, for: app)
            let updatedApp = GnoixContainerManager.shared.installedApps.first(where: { $0.folderName == app.folderName && $0.dataUUID == uuid })
                ?? GnoixContainerManager.shared.installedApps.first(where: { $0.folderName == app.folderName })
                ?? app
            GnoixContainerService.shared.launchApp(updatedApp)
        }
    }

    // MARK: - 2. 单独清空隔离 Keychain

    @discardableResult
    public func clearIsolatedKeychain(for uuid: String, app: ContainerAppItem) -> Int {
        var removedCount = 0
        let fm = FileManager.default
        let containerURL = dataFolderURL(for: uuid)

        // 对齐官方 LiveContainer LCUtils.removeAppKeychain(dataUUID:)：
        // 客态 SecItem hook 会给写入的系统 Keychain 条目附加 alis = dataUUID，这里按同一标记清理，
        // 覆盖隔离 Keychain 组中的真实登录态/加密密钥条目，而不仅是沙盒目录内的文件。
        let officialSecClasses: [CFString] = [
            kSecClassGenericPassword,
            kSecClassInternetPassword,
            kSecClassCertificate,
            kSecClassKey,
            kSecClassIdentity
        ]
        for secClass in officialSecClasses {
            let refQuery: [String: Any] = [
                kSecClass as String: secClass,
                "alis": uuid,
                kSecReturnPersistentRef as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll
            ]
            var refResult: CFTypeRef?
            let copyStatus = SecItemCopyMatching(refQuery as CFDictionary, &refResult)
            if copyStatus == errSecSuccess, let refs = refResult as? [Data], !refs.isEmpty {
                for ref in refs {
                    let delStatus = SecItemDelete([kSecValuePersistentRef as String: ref] as CFDictionary)
                    if delStatus == errSecSuccess {
                        removedCount += 1
                    } else if delStatus != errSecItemNotFound {
                        NSLog("[DataProfile] ⚠️ 按 persistentRef 清理 Keychain 条目失败 class=%@ status=%d", "\(secClass)", Int(delStatus))
                    }
                }
                continue
            }
            if copyStatus != errSecItemNotFound {
                let query: [String: Any] = [
                    kSecClass as String: secClass,
                    "alis": uuid
                ]
                let status = SecItemDelete(query as CFDictionary)
                if status == errSecSuccess {
                    removedCount += 1
                } else if status != errSecItemNotFound {
                    NSLog("[DataProfile] ⚠️ 按 alis 清理 Keychain 条目失败 class=%@ status=%d", "\(secClass)", Int(status))
                }
            }
        }

        // 1) 清理沙盒目录内 LiveContainer / Gnoix 隔离 Keychain 持久化文件
        let candidatePaths = [
            containerURL.appendingPathComponent("Library/Keychain"),
            containerURL.appendingPathComponent("Library/Keychains"),
            containerURL.appendingPathComponent("Library/Preferences/LCKeychain.plist"),
            containerURL.appendingPathComponent("Library/Preferences/keychain.plist"),
            containerURL.appendingPathComponent("Library/LCKeychain.plist")
        ]
        for pathURL in candidatePaths {
            if fm.fileExists(atPath: pathURL.path) {
                if (try? fm.removeItem(at: pathURL)) != nil {
                    removedCount += 1
                }
            }
        }
        // 清理 Preferences 下带 Keychain 关键字的 plist
        let prefsDir = containerURL.appendingPathComponent("Library/Preferences", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(at: prefsDir, includingPropertiesForKeys: nil) {
            for item in items where item.lastPathComponent.lowercased().contains("keychain") {
                if (try? fm.removeItem(at: item)) != nil {
                    removedCount += 1
                }
            }
        }

        // 2) 清理系统 Keychain 中归属于该 dataUUID 的隔离条目（严格排除宿主自身凭证！）
        let secClasses: [CFString] = [
            kSecClassGenericPassword,
            kSecClassInternetPassword,
            kSecClassKey,
            kSecClassCertificate
        ]
        let lowerUUID = uuid.lowercased()
        let hostBundle = (Bundle.main.bundleIdentifier ?? "cn.oily.gnoix").lowercased()

        for secClass in secClasses {
            let query: [CFString: Any] = [
                kSecClass: secClass,
                kSecReturnAttributes: true,
                kSecReturnPersistentRef: true,
                kSecMatchLimit: kSecMatchLimitAll
            ]
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let items = result as? [[String: Any]] else { continue }

            for item in items {
                let service = (item[kSecAttrService as String] as? String ?? "").lowercased()
                let account = (item[kSecAttrAccount as String] as? String ?? "").lowercased()
                let label = (item[kSecAttrLabel as String] as? String ?? "").lowercased()
                let alias = (item["alis"] as? String ?? "").lowercased()
                let genericStr: String = {
                    if let d = item[kSecAttrGeneric as String] as? Data {
                        return (String(data: d, encoding: .utf8) ?? "").lowercased()
                    }
                    return ""
                }()

                // 严格保护宿主自身的 Keychain 凭证（证书、Apple ID 密码、配对文件、App 自身配置）
                if service.hasPrefix("gnoix") || service.hasPrefix("wftv") || service.contains(hostBundle) ||
                   account.hasPrefix("gnoix_") || account.hasPrefix("wftv_") || label.contains("gnoix") {
                    continue
                }

                // 严格按目标 dataUUID 匹配，禁止仅凭 bundleId 跨数据容器误删大号/分身凭证
                let matchesUUID = alias == lowerUUID ||
                    service.contains(lowerUUID) ||
                    account.contains(lowerUUID) ||
                    label.contains(lowerUUID) ||
                    genericStr.contains(lowerUUID)

                if matchesUUID {
                    if let persistentRef = item[kSecValuePersistentRef as String] as? Data {
                        if SecItemDelete([kSecValuePersistentRef: persistentRef] as CFDictionary) == errSecSuccess {
                            removedCount += 1
                        }
                    } else if secClass == kSecClassGenericPassword,
                              let s = item[kSecAttrService as String] as? String, !s.isEmpty,
                              let a = item[kSecAttrAccount as String] as? String, !a.isEmpty {
                        var deleteQuery: [CFString: Any] = [
                            kSecClass: secClass,
                            kSecAttrService: s,
                            kSecAttrAccount: a
                        ]
                        if let ag = item[kSecAttrAccessGroup as String] {
                            deleteQuery[kSecAttrAccessGroup] = ag
                        }
                        if SecItemDelete(deleteQuery as CFDictionary) == errSecSuccess {
                            removedCount += 1
                        }
                    } else {
                        NSLog("[DataProfile] ⚠️ 跳过缺少 persistentRef 的非 GenericPassword Keychain 条目 class=%@", "\(secClass)")
                    }
                }
            }
        }

        NSLog("[DataProfile] 🔑 已清理《%@》数据容器 (%@) 隔离 Keychain，共移除 %d 项", app.name, uuid, removedCount)
        return removedCount
    }

    // MARK: - 3. 容器数据 .zip 一键备份导出 & 恢复导入

    public func exportBackupZip(for uuid: String, appName: String, profileName: String) throws -> URL {
        let fm = FileManager.default
        let sourceDir = dataFolderURL(for: uuid)
        ensureStandardSubdirectories(at: sourceDir)

        let backupDir = fm.temporaryDirectory.appendingPathComponent("ContainerBackups", isDirectory: true)
        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)

        let safeApp = appName.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: " ", with: "_")
        let safeProfile = profileName.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: " ", with: "_")
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let zipName = "\(safeApp)_\(safeProfile)_\(formatter.string(from: Date())).zip"
        let destURL = backupDir.appendingPathComponent(zipName)
        try? fm.removeItem(at: destURL)

        try fm.zipItem(at: sourceDir, to: destURL, shouldKeepParent: false, compressionMethod: .deflate)
        NSLog("[DataProfile] 📦 已导出容器数据备份: %@", destURL.lastPathComponent)
        return destURL
    }

    public func importBackupZip(from zipURL: URL, into uuid: String) throws {
        let fm = FileManager.default
        let didAccess = zipURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { zipURL.stopAccessingSecurityScopedResource() }
        }

        // 先解压至临时目录验证，成功后再原子替换目标容器，失败自动回滚
        let stageDir = fm.temporaryDirectory.appendingPathComponent("RestoreStage_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stageDir) }

        try fm.unzipItem(at: zipURL, to: stageDir)

        // 兼容处理：若 zip 内包了一层同名父目录（内含 Documents/Library），自动剥离一层
        var payloadRoot = stageDir
        let topEntries = (try? fm.contentsOfDirectory(at: stageDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        if topEntries.count == 1,
           let onlyDir = topEntries.first,
           (try? onlyDir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
           (fm.fileExists(atPath: onlyDir.appendingPathComponent("Documents").path) ||
            fm.fileExists(atPath: onlyDir.appendingPathComponent("Library").path)) {
            payloadRoot = onlyDir
        }

        let targetDir = dataFolderURL(for: uuid)
        let rollbackDir = fm.temporaryDirectory.appendingPathComponent("RestoreRollback_\(UUID().uuidString)", isDirectory: true)
        var movedOld = false

        if fm.fileExists(atPath: targetDir.path) {
            try fm.moveItem(at: targetDir, to: rollbackDir)
            movedOld = true
        }

        do {
            try fm.createDirectory(at: targetDir.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: payloadRoot, to: targetDir)
            ensureStandardSubdirectories(at: targetDir)
            if movedOld {
                try? fm.removeItem(at: rollbackDir)
            }
            NSLog("[DataProfile] ✅ 成功从 %@ 恢复数据容器: %@", zipURL.lastPathComponent, uuid)
        } catch {
            if movedOld, fm.fileExists(atPath: rollbackDir.path) {
                try? fm.removeItem(at: targetDir)
                try? fm.moveItem(at: rollbackDir, to: targetDir)
            }
            throw error
        }
    }
}

// MARK: - 多数据容器、Keychain 清理与备份恢复管理面板

public struct ContainerDataProfilesSheetView: View {
    public let app: ContainerAppItem
    @Environment(\.dismiss) private var dismiss

    @State private var profiles: [ContainerDataProfile] = []
    @State private var showingNewProfileAlert = false
    @State private var newProfileName = ""
    @State private var renamingProfile: ContainerDataProfile? = nil
    @State private var renameText = ""
    @State private var deletingProfile: ContainerDataProfile? = nil
    @State private var clearingKeychainProfile: ContainerDataProfile? = nil
    @State private var restoringProfile: ContainerDataProfile? = nil
    @State private var showingFileImporter = false
    @State private var isWorking = false
    @State private var toastMessage: String? = nil
    @State private var showingToast = false

    public init(app: ContainerAppItem) {
        self.app = app
    }

    private func reloadProfiles() {
        profiles = ContainerDataProfileManager.shared.listProfiles(for: app)
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(profiles) { profile in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 10) {
                                Image(systemName: profile.isActive ? "checkmark.circle.fill" : "cylinder.split.1x2")
                                    .foregroundColor(profile.isActive ? .green : .blue)
                                    .font(.system(size: 18))

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(profile.name)
                                            .font(.system(size: 15, weight: .semibold))
                                        if profile.isActive {
                                            Text("当前默认")
                                                .font(.system(size: 10, weight: .semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.green.opacity(0.15))
                                                .foregroundColor(.green)
                                                .clipShape(Capsule())
                                        }
                                    }
                                    Text("\(profile.formattedSize) · \(String(profile.id.prefix(8)))...")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }

                                Spacer()

                                if GnoixMultitaskManager.shared.isMultitaskSupported {
                                    Button {
                                        dismiss()
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                            ContainerDataProfileManager.shared.launchProfileInMultitask(profile.id, for: app)
                                        }
                                    } label: {
                                        Label("启动", systemImage: "play.fill")
                                            .font(.system(size: 12, weight: .semibold))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Color.accentColor.opacity(0.14))
                                            .foregroundColor(.accentColor)
                                            .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            HStack(spacing: 8) {
                                if !profile.isActive {
                                    actionChip(title: "设为默认", icon: "checkmark.circle", tint: .green) {
                                        ContainerDataProfileManager.shared.setActiveProfile(profile.id, for: app)
                                        reloadProfiles()
                                        showToast("已将「\(profile.name)」设为默认启动容器")
                                    }
                                }

                                actionChip(title: "备份", icon: "square.and.arrow.up", tint: .blue) {
                                    exportBackup(for: profile)
                                }

                                actionChip(title: "恢复", icon: "square.and.arrow.down", tint: .indigo) {
                                    restoringProfile = profile
                                    showingFileImporter = true
                                }

                                actionChip(title: "清 Keychain", icon: "key.slash", tint: .orange) {
                                    clearingKeychainProfile = profile
                                }

                                Menu {
                                    Button {
                                        renamingProfile = profile
                                        renameText = profile.name
                                    } label: {
                                        Label("重命名容器", systemImage: "pencil")
                                    }
                                    if profiles.count > 1 {
                                        Button(role: .destructive) {
                                            deletingProfile = profile
                                        } label: {
                                            Label("删除此容器及数据", systemImage: "trash")
                                        }
                                    }
                                } label: {
                                    Image(systemName: "ellipsis.circle")
                                        .font(.system(size: 15))
                                        .foregroundColor(.secondary)
                                        .padding(.horizontal, 4)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("数据容器列表（同一应用多开账号免重复占空间）")
                } footer: {
                    Text("不同数据容器共享同一份 App 本体，Documents、Preferences 与隔离 Keychain 完全独立；开启多任务时可直接同时双开多个账号。新容器默认隔离 App Group 并伪装 IDFV，多开不串号。")
                }
            }
            .navigationTitle("多数据容器与备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        newProfileName = "小号 \(profiles.count)"
                        showingNewProfileAlert = true
                    } label: {
                        Label("新建容器", systemImage: "plus")
                    }
                }
            }
            .onAppear { reloadProfiles() }
            .alert("新建独立数据容器", isPresented: $showingNewProfileAlert) {
                TextField("例如：小号 / 测试账号", text: $newProfileName)
                Button("创建") {
                    _ = ContainerDataProfileManager.shared.createProfile(for: app, name: newProfileName)
                    reloadProfiles()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("为《\(app.name)》创建一个全新的隔离数据容器，不额外占用 App 安装包体积。")
            }
            .alert("重命名数据容器", isPresented: Binding(get: { renamingProfile != nil }, set: { if !$0 { renamingProfile = nil } })) {
                TextField("输入新名称", text: $renameText)
                Button("保存") {
                    if let target = renamingProfile {
                        ContainerDataProfileManager.shared.renameProfile(target.id, to: renameText, for: app)
                        reloadProfiles()
                    }
                    renamingProfile = nil
                }
                Button("取消", role: .cancel) { renamingProfile = nil }
            }
            .alert("删除数据容器", isPresented: Binding(get: { deletingProfile != nil }, set: { if !$0 { deletingProfile = nil } })) {
                Button("删除", role: .destructive) {
                    if let target = deletingProfile {
                        _ = ContainerDataProfileManager.shared.deleteProfile(target.id, for: app)
                        reloadProfiles()
                        showToast("已删除容器「\(target.name)」及其数据")
                    }
                    deletingProfile = nil
                }
                Button("取消", role: .cancel) { deletingProfile = nil }
            } message: {
                Text("将永久删除容器「\(deletingProfile?.name ?? "")」的全部沙盒数据与隔离 Keychain，无法撤销。")
            }
            .alert("清空隔离 Keychain", isPresented: Binding(get: { clearingKeychainProfile != nil }, set: { if !$0 { clearingKeychainProfile = nil } })) {
                Button("立即清空", role: .destructive) {
                    if let target = clearingKeychainProfile {
                        let count = ContainerDataProfileManager.shared.clearIsolatedKeychain(for: target.id, app: app)
                        showToast("已清理「\(target.name)」的隔离 Keychain（移除 \(count) 项），不影响宿主证书与账号。")
                    }
                    clearingKeychainProfile = nil
                }
                Button("取消", role: .cancel) { clearingKeychainProfile = nil }
            } message: {
                Text("清空后《\(app.name)》在该容器内保存的登录令牌或设备标识将被重置。")
            }
            .fileImporter(isPresented: $showingFileImporter, allowedContentTypes: [.zip], allowsMultipleSelection: false) { result in
                guard let target = restoringProfile else { return }
                restoringProfile = nil
                switch result {
                case .success(let urls):
                    guard let zipURL = urls.first else { return }
                    do {
                        try ContainerDataProfileManager.shared.importBackupZip(from: zipURL, into: target.id)
                        reloadProfiles()
                        showToast("🎉 已成功恢复备份到「\(target.name)」！")
                    } catch {
                        showToast("恢复备份失败：\(error.localizedDescription)")
                    }
                case .failure(let error):
                    showToast("选择文件失败：\(error.localizedDescription)")
                }
            }
            .alert("提示", isPresented: $showingToast) {
                Button("好的", role: .cancel) {}
            } message: {
                Text(toastMessage ?? "")
            }
        }
    }

    private func actionChip(title: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(tint.opacity(0.12))
            .foregroundColor(tint)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func showToast(_ msg: String) {
        // 成功类提示走全局气泡，失败仍保留弹窗
        if GnoixToastCenter.isSuccessMessage(msg) {
            GnoixToastCenter.shared.showSuccess(msg)
            return
        }
        toastMessage = msg
        showingToast = true
    }

    private func exportBackup(for profile: ContainerDataProfile) {
        do {
            let zipURL = try ContainerDataProfileManager.shared.exportBackupZip(for: profile.id, appName: app.name, profileName: profile.name)
            let activityVC = UIActivityViewController(activityItems: [zipURL], applicationActivities: nil)
            if let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }),
               let rootVC = windowScene.windows.first(where: { $0.isKeyWindow })?.rootViewController {
                var topVC = rootVC
                while let presented = topVC.presentedViewController {
                    topVC = presented
                }
                if let popover = activityVC.popoverPresentationController {
                    popover.sourceView = topVC.view
                    popover.sourceRect = CGRect(x: topVC.view.bounds.midX, y: topVC.view.bounds.midY, width: 1, height: 1)
                }
                topVC.present(activityVC, animated: true)
            }
        } catch {
            showToast("导出备份失败：\(error.localizedDescription)")
        }
    }
}
