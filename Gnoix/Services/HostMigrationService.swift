//
//  HostMigrationService.swift
//  Gnoix
//
//  宿主 ID 规范化迁移：备份导出 / 自动发现 / 导入
//
//  场景：用全能签等工具安装的实例 Bundle ID 是包内原始值（如 cn.oily.gnoix.yuan），
//  与 Gnoix 自己的规范宿主 ID（cn.oily.gnoix.<teamID>）不一致。迁移到规范 ID 后是
//  一个全新的 App，沙盒数据不会自动带过去，所以：
//      旧实例 -> 导出 zip 到 App Group（两个实例只要同 Team 签名即可共享）
//      新实例 -> 启动时在该组里发现 zip，提示一键导入
//

import Foundation
import ZIPFoundation
import GnoixPluginKit

public final class HostMigrationService {
    public static let shared = HostMigrationService()
    private init() {}

    private static let backupFolderName = "GnoixMigration"
    private static let importedFlagKey = "gnoix_host_migration_imported_v1"
    private static let selfExportedBackupsKey = "gnoix_host_migration_self_exported_v1"
    private static let dismissedBackupsKey = "gnoix_host_migration_dismissed_v1"

    /// 宿主核心迁移目录（相对 Documents）
    private static let hostCoreFolders = [
        "Applications", "Data", "Tweaks", "LiveContainer", "MultitaskControl"
    ]

    /// 历史未注册插件遗留数据兜底清单（插件已卸载或旧版插件尚未通过 ModuleMigrationRegistry 上报时使用）
    private static let legacyUnregisteredPluginFallback = GnoixModuleMigrationSpec(
        documentsFolders: ["VideoJSSources", "YingMuJSSources", "Books"],
        documentsRootFiles: [
            "legado.db",
            "gnoix_history.json",
            "yingmu_history.json",
            "gnoix_favorite_music.json",
            "gnoix_music_history.json",
            "gnoix_user_playlists.json",
            "gnoix_music_sources.json"
        ],
        defaultsPrefixes: [
            "YingMu_", "bookSource", "WFTV_ContentSources", "WFTV_LiveSources"
        ]
    )

    private static var migratableFolders: [String] {
        let pluginSpec = ModuleMigrationRegistry.shared.aggregatedSpec()
        var result: [String] = []
        var seen = Set<String>()
        for f in hostCoreFolders + pluginSpec.documentsFolders + legacyUnregisteredPluginFallback.documentsFolders
        where seen.insert(f).inserted {
            result.append(f)
        }
        return result
    }

    private static var migratableRootFiles: [String] {
        let pluginSpec = ModuleMigrationRegistry.shared.aggregatedSpec()
        var result: [String] = []
        var seen = Set<String>()
        for f in pluginSpec.documentsRootFiles + legacyUnregisteredPluginFallback.documentsRootFiles
        where seen.insert(f).inserted {
            result.append(f)
        }
        return result
    }

    private static let defaultsSnapshotFileName = "GnoixDefaultsSnapshot.plist"

    /// 宿主核心偏好前缀
    private static let hostCoreDefaultsPrefixes = [
        "Gnoix_", "GnoixContainer_", "GnoixMultitask_"
    ]

    /// 允许跨实例同步的业务偏好键前缀/精确键（严格排除 Apple ID 令牌、证书与迁移标记）
    private static func shouldMigrateDefaultsKey(_ key: String) -> Bool {
        let blockedSubstrings = [
            "apple_team_id", "apple_id", "session", "token", "anisette",
            "pairing", "LCCertificate", "gnoix_host_migration",
            "gnoix_installed_build_sha256", "GnoixContainerLaunchRequest",
            "selected", "selectedContainer", "lastLaunchDataUUID"
        ]
        for b in blockedSubstrings where key.localizedCaseInsensitiveContains(b) {
            return false
        }
        let pluginSpec = ModuleMigrationRegistry.shared.aggregatedSpec()
        let allowedPrefixes = hostCoreDefaultsPrefixes
            + pluginSpec.defaultsPrefixes
            + legacyUnregisteredPluginFallback.defaultsPrefixes
        return allowedPrefixes.contains { key.hasPrefix($0) }
    }

    // MARK: - App Group

    /// 尽力枚举当前实例可访问的 App Group 容器。
    /// 注意：未在 entitlements / 描述文件中授予的组会返回 nil，属正常情况。
    /// 读取当前进程真实生效的 App Group（entitlements 是唯一权威来源）。
    /// 绝不能凭猜测去查询未授权组：部分 iOS 17 版本上，对未授权 App Group 的
    /// containerURL 查询可能长时间阻塞，进而卡死宿主首帧（表现为卡在启动画面）。
    private func entitledApplicationGroupIdentifiers() -> [String] {
        return LCMachOHelper.currentProcessAppGroups()
    }

    public func accessibleGroupDirectories() -> [URL] {
        let identifiers = entitledApplicationGroupIdentifiers()
        guard !identifiers.isEmpty else { return [] }
        var result: [URL] = []
        var seen = Set<String>()
        for id in identifiers where !seen.contains(id) {
            seen.insert(id)
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) {
                result.append(url)
            }
        }
        return result
    }

    // MARK: - 导出

    public enum MigrationError: LocalizedError {
        case nothingToExport
        case archiveFailed(String)
        public var errorDescription: String? {
            switch self {
            case .nothingToExport: return "没有找到可导出的数据目录"
            case .archiveFailed(let msg): return "打包失败：\(msg)"
            }
        }
    }

    /// 生成默认的备份文件名（不带扩展名）
    public func generateDefaultBackupFileName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "GnoixMigration-\(formatter.string(from: Date()))"
    }

    /// 导出旧实例数据，返回最终保存位置（优先 App Group，便于新实例自动发现）
    @discardableResult
    public func exportBackup(customFileName: String? = nil) throws -> URL {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]

        let name: String
        if let custom = customFileName?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            let sanitized = custom
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
                .replacingOccurrences(of: "\\", with: "-")
            name = sanitized.hasSuffix(".zip") ? sanitized : "\(sanitized).zip"
        } else {
            name = "\(generateDefaultBackupFileName()).zip"
        }

        // 先把可迁移目录复制到临时载荷目录，再递归压缩整个载荷。
        // Archive.addEntry(with:relativeTo:) 只添加单个文件系统条目，不能
        // 依赖传入目录就自动递归，否则会生成只有目录项、没有文件的 ZIP。
        let tmpURL = fm.temporaryDirectory.appendingPathComponent(name)
        let payloadURL = fm.temporaryDirectory.appendingPathComponent("GnoixMigrationPayload-\(UUID().uuidString)", isDirectory: true)
        try? fm.removeItem(at: tmpURL)
        try? fm.removeItem(at: payloadURL)
        try fm.createDirectory(at: payloadURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: payloadURL) }

        var packed = 0
        let foldersToMigrate = Self.migratableFolders
        for folder in foldersToMigrate {
            let dir = docs.appendingPathComponent(folder)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            do {
                let targetDir = payloadURL.appendingPathComponent(folder, isDirectory: true)
                try fm.copyItem(at: dir, to: targetDir)
                // 移除旧宿主的切片签名缓存标记，确保导入到新实例后自动使用新证书重签
                if folder == "Applications",
                   let appBundles = try? fm.contentsOfDirectory(at: targetDir, includingPropertiesForKeys: nil) {
                    for bundle in appBundles where bundle.pathExtension.lowercased() == "app" {
                        try? fm.removeItem(at: bundle.appendingPathComponent(".gnoix_signed_tag"))
                    }
                }
                packed += 1
            } catch {
                NSLog("[HostMigration] 打包 %@ 失败: %@", folder, error.localizedDescription)
            }
        }

        let rootFilesToMigrate = Self.migratableRootFiles
        for rootFile in rootFilesToMigrate {
            let srcFile = docs.appendingPathComponent(rootFile)
            guard fm.fileExists(atPath: srcFile.path) else { continue }
            do {
                try fm.copyItem(at: srcFile, to: payloadURL.appendingPathComponent(rootFile))
                packed += 1
            } catch {
                NSLog("[HostMigration] 打包文件 %@ 失败: %@", rootFile, error.localizedDescription)
            }
        }

        // 导出宿主业务配置快照（影视源、直播源、分类排序、多任务偏好等）
        let allDefaults = UserDefaults.standard.dictionaryRepresentation()
        var snapshot: [String: Any] = [:]
        for (k, v) in allDefaults where Self.shouldMigrateDefaultsKey(k) {
            if PropertyListSerialization.propertyList(v, isValidFor: .binary) {
                snapshot[k] = v
            }
        }
        if !snapshot.isEmpty,
           let plistData = try? PropertyListSerialization.data(fromPropertyList: snapshot, format: .binary, options: 0) {
            let snapURL = payloadURL.appendingPathComponent(Self.defaultsSnapshotFileName)
            if (try? plistData.write(to: snapURL, options: .atomic)) != nil {
                packed += 1
            }
        }

        guard packed > 0 else {
            try? fm.removeItem(at: payloadURL)
            throw MigrationError.nothingToExport
        }

        do {
            try fm.zipItem(at: payloadURL, to: tmpURL, shouldKeepParent: false)
        } catch {
            try? fm.removeItem(at: payloadURL)
            try? fm.removeItem(at: tmpURL)
            throw MigrationError.archiveFailed(error.localizedDescription)
        }
        try? fm.removeItem(at: payloadURL)

        // 优先放进 App Group（新实例可自动发现）
        if let group = accessibleGroupDirectories().first {
            let dir = group.appendingPathComponent(Self.backupFolderName, isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(name)
            try? fm.removeItem(at: dest)
            do {
                try fm.copyItem(at: tmpURL, to: dest)
                try? fm.removeItem(at: tmpURL)
                markSelfExported(fileName: dest.lastPathComponent)
                NSLog("[HostMigration] ✅ 备份已写入 App Group: %@", dest.path)
                return dest
            } catch {
                NSLog("[HostMigration] ⚠️ 写入 App Group 失败(%@)，回退到 Documents", error.localizedDescription)
            }
        }

        // 回退：放到 Documents，用户可自行存储/隔空投送
        let fallback = docs.appendingPathComponent(name)
        try? fm.removeItem(at: fallback)
        try fm.copyItem(at: tmpURL, to: fallback)
        try? fm.removeItem(at: tmpURL)
        markSelfExported(fileName: fallback.lastPathComponent)
        return fallback
    }

    // MARK: - 发现与忽略

    private func storedFileNames(forKey key: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    private func addStoredFileNames(_ names: [String], forKey key: String) {
        guard !names.isEmpty else { return }
        var set = storedFileNames(forKey: key)
        for name in names where !name.isEmpty {
            set.insert(name)
        }
        UserDefaults.standard.set(Array(set), forKey: key)
    }

    private func markSelfExported(fileName: String) {
        addStoredFileNames([fileName], forKey: Self.selfExportedBackupsKey)
    }

    /// 枚举所有原始候选备份（未过滤本实例导出/已忽略记录）
    private func allCandidateBackups() -> [URL] {
        let fm = FileManager.default
        var candidates: [URL] = []

        for group in accessibleGroupDirectories() {
            let dir = group.appendingPathComponent(Self.backupFolderName, isDirectory: true)
            if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) {
                candidates.append(contentsOf: items.filter { $0.pathExtension.lowercased() == "zip" })
            }
        }

        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        for extra in [docs, docs.appendingPathComponent("Inbox")] {
            if let items = try? fm.contentsOfDirectory(at: extra, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) {
                candidates.append(contentsOf: items.filter { $0.pathExtension.lowercased() == "zip" && $0.lastPathComponent.hasPrefix("GnoixMigration") })
            }
        }

        return candidates
    }

    /// 查找可导入的备份（App Group 优先，其次 Documents/Inbox；自动跳过本实例自己导出或已忽略的备份）
    public func pendingBackup() -> URL? {
        let ignored = storedFileNames(forKey: Self.selfExportedBackupsKey)
            .union(storedFileNames(forKey: Self.dismissedBackupsKey))

        return allCandidateBackups()
            .filter { !ignored.contains($0.lastPathComponent) }
            .sorted { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return l > r
            }
            .first
    }

    /// 忽略指定的迁移备份（仅影响当前实例，不删除 App Group 中的原文件，避免影响其它实例迁移）
    public func dismissBackup(at url: URL) {
        addStoredFileNames([url.lastPathComponent], forKey: Self.dismissedBackupsKey)
    }

    /// 忽略当前已发现的所有迁移备份（用于「不再提示」，避免存在多份历史备份时重复弹窗）
    public func dismissAllPendingBackups() {
        let names = allCandidateBackups().map { $0.lastPathComponent }
        addStoredFileNames(names, forKey: Self.dismissedBackupsKey)
    }

    // MARK: - 导入

    /// 解压备份到 Documents：完整覆盖恢复沙盒应用存档数据、LCAppInfo 容器映射与宿主业务配置，彻底杜绝因空目录占位导致应用数据丢失。
    public func importBackup(at url: URL) throws -> (restored: Int, skipped: Int) {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let archive = Archive(url: url, accessMode: .read) else {
            throw MigrationError.archiveFailed("无法解析压缩包")
        }

        var restored = 0
        var skipped = 0
        var matchingFiles = 0
        var extractionFailures = 0
        var looksLikeSingleAppArchive = false
        let foldersToMigrate = Self.migratableFolders
        let rootFilesToMigrate = Self.migratableRootFiles

        for entry in archive {
            let normalizedPath = entry.path.replacingOccurrences(of: "\\", with: "/")
            let components = normalizedPath.split(separator: "/").map(String.init).filter { $0 != "." }
            guard !components.isEmpty, !components.contains("..") else { continue }

            let fileName = components.last ?? ""

            // 绝不恢复旧宿主的签名缓存标记，确保所有客态应用在新宿主下自动使用新证书重签
            if fileName == ".gnoix_signed_tag" {
                continue
            }

            // 1. 恢复宿主 UserDefaults 业务快照
            if entry.type == .file && fileName == Self.defaultsSnapshotFileName {
                matchingFiles += 1
                var rawData = Data()
                do {
                    _ = try archive.extract(entry, consumer: { chunk in rawData.append(chunk) })
                    if let dict = (try? PropertyListSerialization.propertyList(from: rawData, options: [], format: nil)) as? [String: Any] {
                        for (k, v) in dict where Self.shouldMigrateDefaultsKey(k) {
                            UserDefaults.standard.set(v, forKey: k)
                        }
                        UserDefaults.standard.synchronize()
                        restored += 1
                    }
                } catch {
                    extractionFailures += 1
                }
                continue
            }

            // 2. 恢复 Documents 根目录下的核心业务数据文件（书架库、历史、歌单等）
            if entry.type == .file, rootFilesToMigrate.contains(fileName),
               components.count <= 2,
               !components.contains(where: { foldersToMigrate.contains($0) }) {
                matchingFiles += 1
                let dest = docs.appendingPathComponent(fileName, isDirectory: false)
                do {
                    if fm.fileExists(atPath: dest.path) {
                        try fm.removeItem(at: dest)
                    }
                    _ = try archive.extract(entry, to: dest)
                    restored += 1
                } catch {
                    skipped += 1
                    extractionFailures += 1
                    NSLog("[HostMigration] ⚠️ 恢复根文件 %@ 失败: %@", fileName, error.localizedDescription)
                }
                continue
            }

            // 识别是否误选了单应用「数据存档备份」(.zip 顶层直接是 Library/Preferences 或 SystemData)
            if components.first == "SystemData" || (components.first == "Library" && components.contains("Preferences")) {
                looksLikeSingleAppArchive = true
            }

            // 3. 恢复可迁移目录（兼容外层多包了 Documents/ 或 GnoixMigration/ 的情况）
            guard let dataRootIndex = components.firstIndex(where: { foldersToMigrate.contains($0) }) else {
                continue
            }
            let relativeComponents = Array(components[dataRootIndex...])
            guard !relativeComponents.isEmpty else { continue }
            let topFolder = relativeComponents[0]
            let relativePath = relativeComponents.joined(separator: "/")
            let dest = relativeComponents.reduce(docs) { parent, component in
                parent.appendingPathComponent(component, isDirectory: false)
            }

            if entry.type == .symlink {
                skipped += 1
                continue
            }
            if entry.type == .directory {
                do {
                    try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                } catch {
                    skipped += 1
                }
                continue
            }

            matchingFiles += 1

            // 关键修复：
            // - Data / Tweaks / LiveContainer / MultitaskControl / VideoJSSources / Books 下的用户存档必须覆盖恢复；
            // - Applications/<App>.app/LCAppInfo.plist 必须覆盖恢复，否则若用户预先安装了同名应用，
            //   LCDataUUID 仍指向新建的空容器，导致备份里的真实存档沦为孤儿目录（表现为丢失全部应用数据）！
            // - Applications/<App>.app 下体积相同的大型静态资源文件则免重复解压以提升速度。
            let isAppStaticFile = (topFolder == "Applications" && fileName != "LCAppInfo.plist")
            if fm.fileExists(atPath: dest.path) {
                if isAppStaticFile,
                   let attrs = try? fm.attributesOfItem(atPath: dest.path),
                   let existingSize = attrs[.size] as? UInt64,
                   existingSize == entry.uncompressedSize,
                   existingSize > 0 {
                    skipped += 1
                    continue
                }
                try? fm.removeItem(at: dest)
            }

            do {
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                _ = try archive.extract(entry, to: dest)
                restored += 1
            } catch {
                skipped += 1
                extractionFailures += 1
                NSLog("[HostMigration] ⚠️ 恢复 %@ 失败: %@", relativePath, error.localizedDescription)
            }
        }

        guard matchingFiles > 0 else {
            if looksLikeSingleAppArchive {
                throw MigrationError.archiveFailed("该压缩包似乎是单个沙盒应用的「数据存档备份」，请前往对应沙盒应用的「详情 -> 数据存档管理」中导入恢复。")
            }
            throw MigrationError.archiveFailed("备份中没有可恢复的数据文件。旧备份可能只包含空目录，请回到旧版 Gnoix 重新导出。")
        }
        guard extractionFailures < matchingFiles else {
            throw MigrationError.archiveFailed("备份内的数据文件都未能解压，请确认备份完整后重试。")
        }

        // 清理所有已安装沙盒应用的旧签名标签，并智能重连任何孤儿数据容器（例如应用目录名变化但 Bundle ID 一致）
        Self.relinkOrphanDataContainersAndInvalidateTags(docs: docs)

        if extractionFailures == 0 {
            UserDefaults.standard.set(true, forKey: Self.importedFlagKey)
        }

        // 立即通知主线程热刷新容器列表与源数据，免去重启等待
        Task { @MainActor in
            GnoixContainerManager.shared.invalidateAllContainerSignatures()
            GnoixContainerService.shared.scanInstalledApps()
            NotificationCenter.default.post(name: NSNotification.Name("ContentSourcesChanged"), object: nil)
            NotificationCenter.default.post(name: NSNotification.Name("BookSourcesChanged"), object: nil)
            NotificationCenter.default.post(name: NSNotification.Name("BookshelfChanged"), object: nil)
            NotificationCenter.default.post(name: NSNotification.Name("PlayHistoryChanged"), object: nil)
        }

        NSLog("[HostMigration] ✅ 导入完成: 恢复 %d 项，跳过 %d 项", restored, skipped)
        return (restored, skipped)
    }

    /// 扫描 Applications 与 Data/Application：
    /// 1) 清除所有旧宿主的 .gnoix_signed_tag，防止跨证书迁移后出现 dlopen code signature invalid；
    /// 2) 若某个已安装应用的当前 LCDataUUID 数据目录为空或不存在，而 Data/Application 下存在同 Bundle ID 且包含真实用户数据的历史存档容器，自动将其重新绑定。
    private static func relinkOrphanDataContainersAndInvalidateTags(docs: URL) {
        let fm = FileManager.default
        let appsDir = docs.appendingPathComponent("Applications", isDirectory: true)
        let dataRoot = docs.appendingPathComponent("Data/Application", isDirectory: true)
        guard let appBundles = try? fm.contentsOfDirectory(at: appsDir, includingPropertiesForKeys: nil) else { return }

        var referencedUUIDs = Set<String>()
        struct AppRef {
            let bundleURL: URL
            var lcDict: [String: Any]
            let bundleId: String
            let currentUUID: String
        }
        var appRefs: [AppRef] = []

        for bundleURL in appBundles where bundleURL.pathExtension.lowercased() == "app" {
            try? fm.removeItem(at: bundleURL.appendingPathComponent(".gnoix_signed_tag"))
            let infoURL = bundleURL.appendingPathComponent("Info.plist")
            let infoPlist = (try? Data(contentsOf: infoURL)).flatMap {
                (try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil)) as? [String: Any]
            } ?? [:]
            var lcDict = GnoixContainerService.shared.readAppInfo(folderName: bundleURL.lastPathComponent) ?? [:]
            let bundleId = (lcDict["LCOrignalBundleIdentifier"] as? String)
                ?? (infoPlist["CFBundleIdentifier"] as? String) ?? ""
            let uuid = (lcDict["LCDataUUID"] as? String)
                ?? (lcDict["selectedContainer"] as? String) ?? ""
            if !uuid.isEmpty {
                referencedUUIDs.insert(uuid)
                if lcDict["LCDataUUID"] as? String != uuid {
                    lcDict["LCDataUUID"] = uuid
                    _ = GnoixContainerService.shared.writeAppInfo(folderName: bundleURL.lastPathComponent, info: lcDict)
                }
            }
            if !bundleId.isEmpty {
                appRefs.append(AppRef(bundleURL: bundleURL, lcDict: lcDict, bundleId: bundleId, currentUUID: uuid))
            }
        }

        // 枚举所有未被引用的历史数据容器及其 Bundle ID
        guard let containerDirs = try? fm.contentsOfDirectory(at: dataRoot, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) else {
            return
        }
        var orphanByBundleID: [String: URL] = [:]
        for dir in containerDirs where !referencedUUIDs.contains(dir.lastPathComponent) {
            let metaURL = dir.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
            guard let metaData = try? Data(contentsOf: metaURL),
                  let meta = (try? PropertyListSerialization.propertyList(from: metaData, options: [], format: nil)) as? [String: Any],
                  let mcmID = meta["MCMMetadataIdentifier"] as? String, !mcmID.isEmpty,
                  containerHasUserFiles(dir) else {
                continue
            }
            orphanByBundleID[mcmID] = dir
        }

        guard !orphanByBundleID.isEmpty else { return }

        for var ref in appRefs {
            let curDir = ref.currentUUID.isEmpty ? nil : dataRoot.appendingPathComponent(ref.currentUUID, isDirectory: true)
            let curHasData = curDir.map { containerHasUserFiles($0) } ?? false
            if !curHasData, let orphanDir = orphanByBundleID[ref.bundleId] {
                let recoveredUUID = orphanDir.lastPathComponent
                ref.lcDict["LCDataUUID"] = recoveredUUID
                ref.lcDict["selectedContainer"] = recoveredUUID
                var containers = (ref.lcDict["LCContainers"] as? [[String: Any]]) ?? []
                if !containers.contains(where: { ($0["folderName"] as? String) == recoveredUUID }) {
                    containers.insert(["folderName": recoveredUUID, "name": "Restored"], at: 0)
                }
                ref.lcDict["LCContainers"] = containers
                if GnoixContainerService.shared.writeAppInfo(folderName: ref.bundleURL.lastPathComponent, info: ref.lcDict) {
                    NSLog("[HostMigration] 🔗 自动重连孤儿存档容器: %@ -> %@", ref.bundleURL.lastPathComponent, recoveredUUID)
                }
                orphanByBundleID.removeValue(forKey: ref.bundleId)
            }
        }
    }

    private static func containerHasUserFiles(_ containerDir: URL) -> Bool {
        let fm = FileManager.default
        for sub in ["Documents", "Library/Preferences", "Library/Application Support"] {
            let subURL = containerDir.appendingPathComponent(sub, isDirectory: true)
            if let items = try? fm.contentsOfDirectory(atPath: subURL.path) {
                let meaningful = items.filter { !$0.hasPrefix(".") && $0 != "Inbox" }
                if !meaningful.isEmpty { return true }
            }
        }
        return false
    }

    /// 是否已导入过（避免每次启动都提示）
    public var hasImported: Bool {
        UserDefaults.standard.bool(forKey: Self.importedFlagKey)
    }

    /// 清理 tmp 中因中断或 OOM 遗留的迁移备份临时目录/压缩包
    public func cleanupAbandonedTempFiles() {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
        guard let items = try? fm.contentsOfDirectory(
            at: tmpDir,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isDirectoryKey],
            options: []
        ) else { return }

        var removedCount = 0
        var reclaimedBytes: Int64 = 0
        for item in items {
            let name = item.lastPathComponent
            let isAbandonedPayload = name.hasPrefix("GnoixMigrationPayload-")
            let isAbandonedZip = name.hasPrefix("GnoixMigration-") && name.lowercased().hasSuffix(".zip")
            guard isAbandonedPayload || isAbandonedZip else { continue }

            let size = Self.directoryOrFileSize(item, fm: fm)
            if (try? fm.removeItem(at: item)) != nil {
                removedCount += 1
                reclaimedBytes += size
            }
        }
        if removedCount > 0 {
            let desc = ByteCountFormatter.string(fromByteCount: reclaimedBytes, countStyle: .file)
            NSLog("[HostMigration] 🧹 已自动清理 %d 个遗留迁移临时项，释放 %@", removedCount, desc)
        }
    }

    private static func directoryOrFileSize(_ url: URL, fm: FileManager) -> Int64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let vals = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
            return Int64(vals?.totalFileAllocatedSize ?? vals?.fileAllocatedSize ?? 0)
        }
        var total: Int64 = 0
        if let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey],
            options: []
        ) {
            for case let fileURL as URL in enumerator {
                let vals = try? fileURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
                total += Int64(vals?.totalFileAllocatedSize ?? vals?.fileAllocatedSize ?? 0)
            }
        }
        return total
    }
}

// MARK: - 运行时实际生效的 entitlements（用于对照签名工具到底给了什么）

public enum GnoixRuntimeEntitlements {
    @_silgen_name("SecTaskCreateFromSelf") private static func _SecTaskCreateFromSelf(_ allocator: CFAllocator?) -> CFTypeRef?
    @_silgen_name("SecTaskCopyValueForEntitlement") private static func _SecTaskCopyValueForEntitlement(_ task: CFTypeRef?, _ entitlement: CFString, _ error: UnsafeMutablePointer<Unmanaged<CFError>?>?) -> CFTypeRef?

    /// 当前进程签名实际授予的 App Groups（空数组 = 签名没带任何组）
    public static var grantedAppGroups: [String] {
        guard let task = _SecTaskCreateFromSelf(nil) else { return [] }
        defer { Unmanaged.passRetained(task).release() }
        guard let value = _SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil) else { return [] }
        defer { Unmanaged.passRetained(value).release() }
        return (value as? [String]) ?? []
    }

    /// 当前进程签名实际授予的 application-identifier（形如 TEAM.bundle.id）
    public static var grantedApplicationIdentifier: String? {
        guard let task = _SecTaskCreateFromSelf(nil) else { return nil }
        defer { Unmanaged.passRetained(task).release() }
        guard let value = _SecTaskCopyValueForEntitlement(task, "application-identifier" as CFString, nil) else { return nil }
        defer { Unmanaged.passRetained(value).release() }
        return value as? String
    }
}
