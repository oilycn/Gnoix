//
//  PluginStoreService.swift
//  PluginHost
//
//  插件商店与插件源（Repository）基础服务：
//  - 宿主默认保持纯净，不硬编码任何闭源/私有插件地址；
//  - 支持未来通过 Info.plist 的 `GnoixOfficialPluginStoreURL` 键无缝接入官方商店索引；
//  - 支持用户添加/启停/移除标准 HTTPS `index.json` 插件源，并可从已安装插件中一键发现聚合索引源；
//  - 统一复用 `PluginUpdateService.fetchMetadataData` 与 `downloadAndInstallPackage`（强制 HTTPS + SHA-256 + apiVersion 校验）。
//

import Foundation
import Combine
import GnoixPluginKit

// MARK: - 插件商店分类

public enum PluginStoreCategory: String, CaseIterable, Identifiable, Codable {
    case all = "all"
    case media = "media"
    case reading = "reading"
    case music = "music"
    case runtime = "runtime"
    case utility = "utility"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "全部"
        case .media: return "影音"
        case .reading: return "阅读"
        case .music: return "音乐"
        case .runtime: return "运行时"
        case .utility: return "工具"
        }
    }

    public static func infer(rawCategory: String?, pluginID: String) -> PluginStoreCategory {
        if let raw = rawCategory?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty {
            switch raw {
            case "media", "video", "movie", "tv", "影音", "视频", "短剧":
                return .media
            case "reading", "novel", "book", "bookshelf", "阅读", "小说", "书架":
                return .reading
            case "music", "audio", "音乐", "音频":
                return .music
            case "runtime", "engine", "bridge", "运行时", "引擎":
                return .runtime
            case "utility", "tool", "tools", "工具", "辅助":
                return .utility
            default:
                break
            }
        }

        let lowerID = pluginID.lowercased()
        if lowerID == "yingmu" || lowerID == "video" {
            return .media
        }
        if lowerID == "novel" || lowerID == "bookshelf" {
            return .reading
        }
        if lowerID == "music" {
            return .music
        }
        if lowerID.contains("runtime") || lowerID.contains("engine") || lowerID.contains("bridge") || lowerID == "minimuxer" {
            return .runtime
        }
        return .utility
    }
}

// MARK: - 插件源模型

public struct PluginStoreSource: Identifiable, Codable, Equatable {
    public let id: String
    public var name: String
    public let url: String
    public let isOfficial: Bool
    public var isEnabled: Bool
    public let addedAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        url: String,
        isOfficial: Bool = false,
        isEnabled: Bool = true,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.url = url
        self.isOfficial = isOfficial
        self.isEnabled = isEnabled
        self.addedAt = addedAt
    }

    public var hostLabel: String {
        URL(string: url)?.host ?? url
    }
}

// MARK: - 插件商店条目模型

public struct PluginStoreItem: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let version: String
    public let apiVersion: Int
    public let summary: String?
    public let author: String?
    public let category: PluginStoreCategory
    public let iconSymbol: String?
    public let downloadURL: URL
    public let sha256: String
    public let fileSize: Int64?
    public let changelog: String?
    public let updatedAt: String?
    public let sourceID: String
    public let sourceName: String
    public let isOfficialSource: Bool

    public var isAPICompatible: Bool {
        apiVersion == ModulePluginLoader.apiVersion
    }

    public var formattedSize: String? {
        guard let fileSize, fileSize > 0 else { return nil }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: fileSize)
    }
}

// MARK: - 插件商店错误

public enum PluginStoreError: LocalizedError {
    case insecureURL(String)
    case duplicateSource(String)

    public var errorDescription: String? {
        switch self {
        case .insecureURL(let raw):
            return "插件源地址必须是有效的 HTTPS 链接：\(raw)"
        case .duplicateSource(let raw):
            return "该插件源已存在：\(raw)"
        }
    }
}

// MARK: - 插件商店服务

@MainActor
public final class PluginStoreService: ObservableObject {
    public static let shared = PluginStoreService()

    private static let sourcesDefaultsKey = "GnoixPluginStoreSourcesV1"
    private static let officialSourceInfoPlistKey = "GnoixOfficialPluginStoreURL"
    private static let officialSourceID = "gnoix.official.store"

    @Published public private(set) var sources: [PluginStoreSource] = []
    @Published public private(set) var items: [PluginStoreItem] = []
    @Published public private(set) var isRefreshing: Bool = false
    @Published public private(set) var lastRefreshedAt: Date?
    @Published public private(set) var lastError: String?

    private let refreshCooldown: TimeInterval = 300 // 5 分钟静默冷却

    private init() {
        loadSources()
    }

    public var enabledSourceCount: Int {
        sources.filter { $0.isEnabled }.count
    }

    // MARK: - 插件源管理

    private func loadSources() {
        var loaded: [PluginStoreSource] = []
        if let data = UserDefaults.standard.data(forKey: Self.sourcesDefaultsKey),
           let decoded = try? JSONDecoder().decode([PluginStoreSource].self, from: data) {
            loaded = decoded.filter { !$0.isOfficial }
        }

        // 预留官方商店挂载点：未来在 Info.plist 配置 GnoixOfficialPluginStoreURL 后自动激活，无需改动代码
        if let officialRaw = (Bundle.main.object(forInfoDictionaryKey: Self.officialSourceInfoPlistKey) as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let officialURL = URL(string: officialRaw),
           officialURL.scheme?.lowercased() == "https",
           officialURL.host != nil {
            let officialURLString = officialURL.absoluteString
            loaded.removeAll { $0.url.caseInsensitiveCompare(officialURLString) == .orderedSame }
            let officialSource = PluginStoreSource(
                id: Self.officialSourceID,
                name: "官方商店",
                url: officialURLString,
                isOfficial: true,
                isEnabled: true
            )
            loaded.insert(officialSource, at: 0)
        }

        sources = loaded
    }

    private func saveUserSources() {
        let userSources = sources.filter { !$0.isOfficial }
        if let data = try? JSONEncoder().encode(userSources) {
            UserDefaults.standard.set(data, forKey: Self.sourcesDefaultsKey)
        }
    }

    @discardableResult
    public func addSource(name: String? = nil, urlString: String) throws -> PluginStoreSource {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else {
            throw PluginStoreError.insecureURL(trimmed)
        }

        let normalized = url.absoluteString
        if sources.contains(where: { $0.url.caseInsensitiveCompare(normalized) == .orderedSame }) {
            throw PluginStoreError.duplicateSource(normalized)
        }

        let cleanName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = cleanName.isEmpty ? host : cleanName

        let newSource = PluginStoreSource(
            name: resolvedName,
            url: normalized,
            isOfficial: false,
            isEnabled: true
        )
        sources.append(newSource)
        saveUserSources()
        lastRefreshedAt = nil
        return newSource
    }

    public func removeSource(id: String) {
        guard let idx = sources.firstIndex(where: { $0.id == id }), !sources[idx].isOfficial else {
            return
        }
        sources.remove(at: idx)
        saveUserSources()
        items.removeAll { $0.sourceID == id }
        lastRefreshedAt = nil
    }

    public func setSourceEnabled(_ enabled: Bool, id: String) {
        guard let idx = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[idx].isEnabled = enabled
        saveUserSources()
        if !enabled {
            items.removeAll { $0.sourceID == id }
        }
        lastRefreshedAt = nil
    }

    /// 从已安装插件声明的 updateURL 中筛选尚未订阅的聚合 index.json 源，供用户一键导入
    public func suggestedSourcesFromInstalledPlugins() -> [(name: String, url: String)] {
        let existing = Set(sources.map { $0.url.lowercased() })
        var seen = Set<String>()
        var suggestions: [(name: String, url: String)] = []

        for record in ModulePluginLoader.shared.records {
            guard let raw = record.updateURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  let url = URL(string: raw),
                  url.scheme?.lowercased() == "https",
                  let host = url.host, !host.isEmpty,
                  url.path.lowercased().hasSuffix(".json") else {
                continue
            }
            let normalized = url.absoluteString
            let key = normalized.lowercased()
            guard !existing.contains(key), seen.insert(key).inserted else { continue }
            suggestions.append((name: host, url: normalized))
        }
        return suggestions.sorted { $0.url < $1.url }
    }

    // MARK: - 同步商店目录

    public func refreshCatalog(force: Bool = false) async {
        if isRefreshing { return }
        if !force, let last = lastRefreshedAt, Date().timeIntervalSince(last) < refreshCooldown {
            return
        }

        let enabledSources = sources.filter { $0.isEnabled }
        guard !enabledSources.isEmpty else {
            items = []
            lastError = nil
            lastRefreshedAt = Date()
            return
        }

        isRefreshing = true
        lastError = nil
        defer {
            isRefreshing = false
            lastRefreshedAt = Date()
        }

        var fetchedItems: [PluginStoreItem] = []
        var errors: [String] = []
        var updatedSourceNames: [String: String] = [:]

        await withTaskGroup(of: (PluginStoreSource, Result<(sourceName: String?, items: [PluginStoreItem]), Error>).self) { group in
            for source in enabledSources {
                group.addTask {
                    do {
                        let data = try await PluginUpdateService.fetchMetadataData(urlString: source.url)
                        let parsed = Self.parseCatalog(from: data, source: source)
                        return (source, .success(parsed))
                    } catch {
                        return (source, .failure(error))
                    }
                }
            }

            for await (source, result) in group {
                switch result {
                case .success(let parsed):
                    if let remoteName = parsed.sourceName, !remoteName.isEmpty, !source.isOfficial {
                        updatedSourceNames[source.id] = remoteName
                    }
                    fetchedItems.append(contentsOf: parsed.items)
                case .failure(let error):
                    errors.append("\(source.name)：\(error.localizedDescription)")
                }
            }
        }

        // 若索引文件声明了仓库名称且用户当前用的是默认域名，则自动更新展示名
        if !updatedSourceNames.isEmpty {
            var changed = false
            for idx in sources.indices {
                let s = sources[idx]
                if let remoteName = updatedSourceNames[s.id], s.name == s.hostLabel, s.name != remoteName {
                    sources[idx].name = remoteName
                    changed = true
                }
            }
            if changed {
                saveUserSources()
            }
        }

        items = Self.deduplicateAndSort(fetchedItems)
        if items.isEmpty && !errors.isEmpty {
            lastError = errors.first
        }
    }

    // MARK: - 安装商店插件

    @discardableResult
    public func install(item: PluginStoreItem) async throws -> GnoixPluginManifest {
        let manifest = try await PluginUpdateService.shared.downloadAndInstallPackage(
            pluginID: item.id,
            downloadURL: item.downloadURL,
            expectedSHA256: item.sha256,
            expectedBytes: item.fileSize,
            apiVersion: item.apiVersion
        )
        ModulePluginLoader.shared.refreshDiscoveredRecords()
        return manifest
    }

    // MARK: - 元数据解析

    nonisolated private static func parseCatalog(
        from data: Data,
        source: PluginStoreSource
    ) -> (sourceName: String?, items: [PluginStoreItem]) {
        guard let obj = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return (nil, [])
        }

        let sourceDisplayName = (obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. 聚合索引：{ "name"?: "...", "plugins": [ { ... } ] }
        if let list = obj["plugins"] as? [[String: Any]] {
            let parsed = list.compactMap { buildItem(from: $0, source: source) }
            return (sourceDisplayName, parsed)
        }

        // 2. 单插件元数据 JSON：{ "id": ..., "version": ..., "downloadURL": ... }
        if let single = buildItem(from: obj, source: source) {
            return (sourceDisplayName, [single])
        }
        return (sourceDisplayName, [])
    }

    nonisolated private static func buildItem(
        from entry: [String: Any],
        source: PluginStoreSource
    ) -> PluginStoreItem? {
        guard let rawID = (entry["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawID.isEmpty,
              let rawVersion = (entry["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawVersion.isEmpty else {
            return nil
        }

        let dlStr = (entry["downloadURL"] as? String)
            ?? (entry["downloadUrl"] as? String)
            ?? (entry["url"] as? String)
        guard let dlStr,
              let dlURL = URL(string: dlStr),
              dlURL.scheme?.lowercased() == "https" else {
            return nil
        }

        // SHA-256 强制校验：64 位十六进制必填，缺失或非法直接跳过
        guard let rawSha = entry["sha256"] as? String else {
            NSLog("[PluginStore] ⚠️ 跳过缺少 sha256 的索引条目：%@", rawID)
            return nil
        }
        let sha = rawSha.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hexSet = CharacterSet(charactersIn: "0123456789abcdef")
        guard sha.count == 64, sha.unicodeScalars.allSatisfy({ hexSet.contains($0) }) else {
            NSLog("[PluginStore] ⚠️ 跳过 sha256 格式非法的索引条目：%@", rawID)
            return nil
        }

        let cleanVersion = rawVersion.replacingOccurrences(of: #"^[vV]"#, with: "", options: .regularExpression)
        let name = ((entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? rawID
        let apiVersion = (entry["apiVersion"] as? Int) ?? 1

        let summary = ((entry["details"] as? String)
            ?? (entry["description"] as? String)
            ?? (entry["summary"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let author = (entry["author"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawCategory = entry["category"] as? String
        let iconSymbol = ((entry["iconSymbol"] as? String) ?? (entry["icon"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fileSize = (entry["size"] as? NSNumber)?.int64Value ?? (entry["fileSize"] as? NSNumber)?.int64Value
        let changelog: String?
        if let lines = entry["changelog"] as? [String] {
            changelog = lines.joined(separator: "\n")
        } else {
            changelog = entry["changelog"] as? String
        }
        let updatedAt = (entry["updatedAt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        return PluginStoreItem(
            id: rawID,
            name: name,
            version: cleanVersion,
            apiVersion: apiVersion,
            summary: summary?.isEmpty == true ? nil : summary,
            author: author?.isEmpty == true ? nil : author,
            category: PluginStoreCategory.infer(rawCategory: rawCategory, pluginID: rawID),
            iconSymbol: iconSymbol?.isEmpty == true ? nil : iconSymbol,
            downloadURL: dlURL,
            sha256: sha,
            fileSize: fileSize,
            changelog: changelog?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            updatedAt: updatedAt?.isEmpty == true ? nil : updatedAt,
            sourceID: source.id,
            sourceName: source.name,
            isOfficialSource: source.isOfficial
        )
    }

    nonisolated private static func deduplicateAndSort(_ rawItems: [PluginStoreItem]) -> [PluginStoreItem] {
        var bestByID: [String: PluginStoreItem] = [:]
        for item in rawItems {
            let key = item.id.lowercased()
            guard let existing = bestByID[key] else {
                bestByID[key] = item
                continue
            }
            if item.isOfficialSource && !existing.isOfficialSource {
                bestByID[key] = item
            } else if item.isOfficialSource == existing.isOfficialSource,
                      PluginUpdateService.isVersionNewer(item.version, than: existing.version) {
                bestByID[key] = item
            }
        }
        return bestByID.values.sorted { lhs, rhs in
            if lhs.isOfficialSource != rhs.isOfficialSource {
                return lhs.isOfficialSource
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
