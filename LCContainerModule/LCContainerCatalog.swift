//
//  LCContainerCatalog.swift
//  LCContainerModule
//
//  官方 LiveContainer 应用模型（LCAppInfo）对 Gnoix 暴露的元数据读写与解析入口。
//  Gnoix 容器服务通过这里读取官方 LC 模型字段，避免 Gnoix 与 LC 各自解析/写入同一份 LCAppInfo.plist。
//

import Foundation

/// 官方 LC 容器模型目录服务。
/// 所有读写都通过 LCAppInfo 完成，保证 LC 字段语义与上游一致。
public enum GnoixLCAppCatalog {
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

    /// 使用官方 LCAppInfo 解析全部已安装容器应用并返回数量（校验官方模型可正常读取）。
    public static func installedAppCount() -> Int {
        var seen = Set<String>()

        func collectApps(in directory: URL, isShared: Bool) {
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { return }
            for url in entries where url.pathExtension.lowercased() == "app" {
                let folderName = url.lastPathComponent
                guard !seen.contains(folderName),
                      let appInfo = LCAppInfo(bundlePath: url.path) else { continue }
                appInfo.relativeBundlePath = folderName
                appInfo.isShared = isShared
                seen.insert(folderName)
            }
        }

        collectApps(in: LCPath.bundlePath, isShared: false)
        if LCPath.lcGroupDocPath != LCPath.docPath {
            collectApps(in: LCPath.lcGroupBundlePath, isShared: true)
        }
        return seen.count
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
