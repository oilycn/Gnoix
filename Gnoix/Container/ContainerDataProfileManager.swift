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

    private func lcAppInfoURL(for app: ContainerAppItem) -> URL {
        app.appURL.appendingPathComponent("LCAppInfo.plist")
    }

    private func readLCInfo(for app: ContainerAppItem) -> [String: Any] {
        let url = lcAppInfoURL(for: app)
        guard let data = try? Data(contentsOf: url),
              let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    private func writeLCInfo(_ dict: [String: Any], for app: ContainerAppItem) {
        let url = lcAppInfoURL(for: app)
        if let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) {
            try? data.write(to: url, options: .atomic)
        }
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
            return ContainerDataProfile(
                id: uuid,
                name: (name?.isEmpty == false) ? name! : "数据容器",
                createdAt: createdAt,
                isActive: uuid == activeUUID,
                sizeBytes: size
            )
        }
    }

    @discardableResult
    public func createProfile(for app: ContainerAppItem, name: String) -> ContainerDataProfile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "小号容器" : trimmed
        let newUUID = UUID().uuidString
        let targetDir = dataFolderURL(for: newUUID)
        ensureStandardSubdirectories(at: targetDir)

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
        NSLog("[DataProfile] ✅ 已为《%@》创建新数据容器: %@ (%@)", app.name, finalName, newUUID)

        return ContainerDataProfile(id: newUUID, name: finalName, createdAt: now, isActive: false, sizeBytes: 0)
    }

    public func setActiveProfile(_ uuid: String, for app: ContainerAppItem) {
        guard !uuid.isEmpty else { return }
        ensureStandardSubdirectories(at: dataFolderURL(for: uuid))
        var info = readLCInfo(for: app)
        info["LCDataUUID"] = uuid
        writeLCInfo(info, for: app)
        GnoixContainerManager.shared.scanInstalledApps()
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

        clearIsolatedKeychain(for: uuid, app: app)
        try? FileManager.default.removeItem(at: dataFolderURL(for: uuid))
        GnoixContainerManager.shared.scanInstalledApps()
        NSLog("[DataProfile] 🗑️ 已删除《%@》数据容器: %@", app.name, uuid)
        return true
    }

    public func launchProfileInMultitask(_ uuid: String, for app: ContainerAppItem) {
        ensureStandardSubdirectories(at: dataFolderURL(for: uuid))
        if GnoixMultitaskManager.shared.isMultitaskSupported {
            GnoixMultitaskManager.shared.launchOrFocus(app: app, dataUUID: uuid)
        } else {
            setActiveProfile(uuid, for: app)
            GnoixContainerManager.shared.launchApp(app)
        }
    }

    // MARK: - 2. 单独清空隔离 Keychain

    @discardableResult
    public func clearIsolatedKeychain(for uuid: String, app: ContainerAppItem) -> Int {
        var removedCount = 0
        let fm = FileManager.default
        let containerURL = dataFolderURL(for: uuid)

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
        let lowerGuestBundle = app.bundleId.lowercased()
        let hostBundle = (Bundle.main.bundleIdentifier ?? "cn.oily.gnoix").lowercased()

        for secClass in secClasses {
            let query: [CFString: Any] = [
                kSecClass: secClass,
                kSecReturnAttributes: true,
                kSecMatchLimit: kSecMatchLimitAll
            ]
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let items = result as? [[String: Any]] else { continue }

            for item in items {
                let service = (item[kSecAttrService as String] as? String ?? "").lowercased()
                let account = (item[kSecAttrAccount as String] as? String ?? "").lowercased()
                let label = (item[kSecAttrLabel as String] as? String ?? "").lowercased()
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

                let matchesUUID = service.contains(lowerUUID) || account.contains(lowerUUID) || label.contains(lowerUUID) || genericStr.contains(lowerUUID)
                let matchesGuest = !lowerGuestBundle.isEmpty && lowerGuestBundle != hostBundle &&
                    (service.contains(lowerGuestBundle) || account.contains(lowerGuestBundle))

                if matchesUUID || matchesGuest {
                    var deleteQuery: [CFString: Any] = [kSecClass: secClass]
                    if let s = item[kSecAttrService as String] { deleteQuery[kSecAttrService] = s }
                    if let a = item[kSecAttrAccount as String] { deleteQuery[kSecAttrAccount] = a }
                    if let ag = item[kSecAttrAccessGroup as String] { deleteQuery[kSecAttrAccessGroup] = ag }
                    if SecItemDelete(deleteQuery as CFDictionary) == errSecSuccess {
                        removedCount += 1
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
                    Text("不同数据容器共享同一份 App 本体，Documents、Preferences 与隔离 Keychain 完全独立；开启多任务时可直接同时双开多个账号。")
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
