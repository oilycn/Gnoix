//
//  LCContainerCatalog.swift
//  LCContainerModule
//
//  官方 LiveContainer 应用模型（LCAppInfo）对 Gnoix 暴露的元数据读写与解析入口。
//  Gnoix 容器服务通过这里读取官方 LC 模型字段，避免 Gnoix 与 LC 各自解析/写入同一份 LCAppInfo.plist。
//

import Foundation

/// 官方 LC 容器目录与 Gnoix 私有目录对账结果。
public struct GnoixLCAppCatalogAudit: Sendable, Equatable {
    public let validPrivateFolders: [String]
    public let brokenPrivateFolders: [String]
    public let sharedOnlyFolders: [String]

    public init(
        validPrivateFolders: [String],
        brokenPrivateFolders: [String],
        sharedOnlyFolders: [String]
    ) {
        self.validPrivateFolders = validPrivateFolders
        self.brokenPrivateFolders = brokenPrivateFolders
        self.sharedOnlyFolders = sharedOnlyFolders
    }
}

/// 官方 LC 容器模型目录服务。
/// 所有读写都通过 LCAppInfo 完成，保证 LC 字段语义与上游一致。
public enum GnoixLCAppCatalog {
    private static func hasValidInfoPlist(at url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              isDir.boolValue else {
            return false
        }
        let infoPlistURL = url.appendingPathComponent("Info.plist")
        guard let infoData = try? Data(contentsOf: infoPlistURL),
              (try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil)) as? [String: Any] != nil else {
            return false
        }
        return true
    }

    private static func resolveAppURL(folderName: String) -> (url: URL, isShared: Bool)? {
        let fm = FileManager.default
        let mainURL = LCPath.bundlePath.appendingPathComponent(folderName, isDirectory: true)
        if fm.fileExists(atPath: mainURL.path) {
            return (mainURL, false)
        }
        if LCPath.lcGroupDocPath != LCPath.docPath {
            let sharedURL = LCPath.lcGroupBundlePath.appendingPathComponent(folderName, isDirectory: true)
            if fm.fileExists(atPath: sharedURL.path) {
                return (sharedURL, true)
            }
        }
        return nil
    }

    /// 审计官方 LC 私有目录与 App Group 共享目录中的 `.app` 条目，用于与 Gnoix 扫描结果精确对账。
    public static func auditCatalog() -> GnoixLCAppCatalogAudit {
        let fm = FileManager.default
        var validPrivate: [String] = []
        var brokenPrivate: [String] = []
        var privateAllNames = Set<String>()

        if let entries = try? fm.contentsOfDirectory(
            at: LCPath.bundlePath,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for url in entries where url.pathExtension.lowercased() == "app" {
                let folderName = url.lastPathComponent
                privateAllNames.insert(folderName)
                guard hasValidInfoPlist(at: url),
                      let appInfo = LCAppInfo(bundlePath: url.path) else {
                    brokenPrivate.append(folderName)
                    continue
                }
                appInfo.relativeBundlePath = folderName
                appInfo.isShared = false
                validPrivate.append(folderName)
            }
        }

        var sharedOnly: [String] = []
        if LCPath.lcGroupDocPath != LCPath.docPath,
           let sharedEntries = try? fm.contentsOfDirectory(
               at: LCPath.lcGroupBundlePath,
               includingPropertiesForKeys: nil,
               options: [.skipsHiddenFiles]
           ) {
            for url in sharedEntries where url.pathExtension.lowercased() == "app" {
                let folderName = url.lastPathComponent
                if !privateAllNames.contains(folderName) {
                    sharedOnly.append(folderName)
                }
            }
        }

        return GnoixLCAppCatalogAudit(
            validPrivateFolders: validPrivate.sorted(),
            brokenPrivateFolders: brokenPrivate.sorted(),
            sharedOnlyFolders: sharedOnly.sorted()
        )
    }

    /// 使用官方 LCAppInfo 解析全部有效私有容器应用并返回数量（口径与 Gnoix 一致）。
    public static func installedAppCount() -> Int {
        auditCatalog().validPrivateFolders.count
    }

    // MARK: - 通用元数据读写（官方 LCAppInfo.info() + save()）

    /// 使用官方 LCAppInfo 读取 LCAppInfo.plist 的完整字典（包含 Gnoix 扩展键）。
    public static func readAppInfo(folderName: String) -> [String: Any]? {
        guard let (url, _) = resolveAppURL(folderName: folderName),
              let appInfo = LCAppInfo(bundlePath: url.path) else {
            return nil
        }
        guard let source = appInfo.info() else { return nil }
        var result: [String: Any] = [:]
        for (key, value) in source {
            if let key = key as? String {
                result[key] = value
            }
        }
        return result
    }

    /// 使用官方 LCAppInfo 整表写回 LCAppInfo.plist（保留所有未知键与 Gnoix 扩展键）。
    @discardableResult
    public static func writeAppInfo(folderName: String, info: [String: Any]) -> Bool {
        guard let (url, _) = resolveAppURL(folderName: folderName),
              let appInfo = LCAppInfo(bundlePath: url.path) else {
            return false
        }
        guard let target = appInfo.info() else { return false }
        target.removeAllObjects()
        for (key, value) in info {
            target.setObject(value, forKey: key as NSString)
        }
        appInfo.save()
        return true
    }

    /// 增量更新 LCAppInfo 字段；`removeKeys` 中的键会被移除。
    @discardableResult
    public static func updateAppInfo(
        folderName: String,
        updates: [String: Any] = [:],
        removeKeys: [String] = []
    ) -> Bool {
        guard let existing = readAppInfo(folderName: folderName) else { return false }
        var merged = existing
        for (key, value) in updates {
            merged[key] = value
        }
        for key in removeKeys {
            merged.removeValue(forKey: key)
        }
        return writeAppInfo(folderName: folderName, info: merged)
    }
}
