import Foundation
import GnoixPluginKit
import SwiftUI
import Combine

// MARK: - IPA 商店应用数据模型
public struct IPAMarketApp: Identifiable, Codable, Equatable, Hashable {
    public let id: Int
    public let title: String
    public let type: String
    public let version: String?
    public var size: Int64
    public let viewCount: Int?
    public let updatedAt: Int?
    public var coverUrl: String?
    public var cover: String?
    public var downloadUrl: String?
    public let detail: String?
    
    // 多源架构属性
    public var sourceID: String
    public var sourceName: String
    public var customDownloadURL: String?
    public var bundleID: String?
    public var versionDateString: String?

    // GitHub Releases 搜索结果专属字段（普通商店源保持 nil）
    public var githubRepoFullName: String?
    public var githubRepoDescription: String?
    public var githubReleaseTag: String?
    public var githubReleaseURLString: String?
    public var githubReleaseNotes: String?
    public var githubAssetName: String?
    public var githubStars: Int?
    
    enum CodingKeys: String, CodingKey {
        case id
        case title
        case type
        case version
        case size
        case viewCount = "view_count"
        case updatedAt = "updated_at"
        case coverUrl = "cover_url"
        case cover
        case downloadUrl = "download_url"
        case detail
        case sourceID
        case sourceName
        case customDownloadURL
        case bundleID
        case versionDateString
        case githubRepoFullName
        case githubRepoDescription
        case githubReleaseTag
        case githubReleaseURLString
        case githubReleaseNotes
        case githubAssetName
        case githubStars
    }
    
    public init(
        id: Int,
        title: String,
        type: String = "1",
        version: String? = nil,
        size: Int64 = 0,
        viewCount: Int? = nil,
        updatedAt: Int? = nil,
        coverUrl: String? = nil,
        cover: String? = nil,
        downloadUrl: String? = nil,
        detail: String? = nil,
        sourceID: String = "builtin_altstore",
        sourceName: String = "AltStore 官方源",
        customDownloadURL: String? = nil,
        bundleID: String? = nil,
        versionDateString: String? = nil,
        githubRepoFullName: String? = nil,
        githubRepoDescription: String? = nil,
        githubReleaseTag: String? = nil,
        githubReleaseURLString: String? = nil,
        githubReleaseNotes: String? = nil,
        githubAssetName: String? = nil,
        githubStars: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.type = type
        self.version = version
        self.size = size
        self.viewCount = viewCount
        self.updatedAt = updatedAt
        self.coverUrl = coverUrl
        self.cover = cover
        self.downloadUrl = downloadUrl
        self.detail = detail
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.customDownloadURL = customDownloadURL
        self.bundleID = bundleID
        self.versionDateString = versionDateString
        self.githubRepoFullName = githubRepoFullName
        self.githubRepoDescription = githubRepoDescription
        self.githubReleaseTag = githubReleaseTag
        self.githubReleaseURLString = githubReleaseURLString
        self.githubReleaseNotes = githubReleaseNotes
        self.githubAssetName = githubAssetName
        self.githubStars = githubStars
    }
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(Int.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.type = try container.decodeIfPresent(String.self, forKey: .type) ?? "1"
        self.version = try container.decodeIfPresent(String.self, forKey: .version)
        self.size = try container.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        self.viewCount = try container.decodeIfPresent(Int.self, forKey: .viewCount)
        self.updatedAt = try container.decodeIfPresent(Int.self, forKey: .updatedAt)
        self.coverUrl = try container.decodeIfPresent(String.self, forKey: .coverUrl)
        self.cover = try container.decodeIfPresent(String.self, forKey: .cover)
        self.downloadUrl = try container.decodeIfPresent(String.self, forKey: .downloadUrl)
        self.detail = try container.decodeIfPresent(String.self, forKey: .detail)
        
        self.sourceID = try container.decodeIfPresent(String.self, forKey: .sourceID) ?? "builtin_altstore"
        self.sourceName = try container.decodeIfPresent(String.self, forKey: .sourceName) ?? "AltStore 官方源"
        self.customDownloadURL = try container.decodeIfPresent(String.self, forKey: .customDownloadURL)
        self.bundleID = try container.decodeIfPresent(String.self, forKey: .bundleID)
        self.versionDateString = try container.decodeIfPresent(String.self, forKey: .versionDateString)
        self.githubRepoFullName = try container.decodeIfPresent(String.self, forKey: .githubRepoFullName)
        self.githubRepoDescription = try container.decodeIfPresent(String.self, forKey: .githubRepoDescription)
        self.githubReleaseTag = try container.decodeIfPresent(String.self, forKey: .githubReleaseTag)
        self.githubReleaseURLString = try container.decodeIfPresent(String.self, forKey: .githubReleaseURLString)
        self.githubReleaseNotes = try container.decodeIfPresent(String.self, forKey: .githubReleaseNotes)
        self.githubAssetName = try container.decodeIfPresent(String.self, forKey: .githubAssetName)
        self.githubStars = try container.decodeIfPresent(Int.self, forKey: .githubStars)
    }
    
    public var isGame: Bool {
        return type == "2"
    }

    /// 是否为 Gnoix 运行时插件包（.gnoixplugin）
    public var isGnoixPluginAsset: Bool {
        if type == "plugin" { return true }
        if let name = githubAssetName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           name.hasSuffix(".gnoixplugin") {
            return true
        }
        if let raw = (customDownloadURL ?? downloadUrl)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if let url = URL(string: raw), url.lastPathComponent.hasSuffix(".gnoixplugin") {
                return true
            }
            if raw.contains(".gnoixplugin") {
                return true
            }
        }
        return false
    }

    /// 提取 .gnoixplugin 文件名去掉扩展名后的前缀（如 MusicPlugin）
    public var pluginAssetStem: String? {
        guard isGnoixPluginAsset else { return nil }
        let candidate: String? = {
            if let name = githubAssetName?.trimmingCharacters(in: .whitespacesAndNewlines),
               name.lowercased().hasSuffix(".gnoixplugin") {
                return name
            }
            if let raw = (customDownloadURL ?? downloadUrl)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let url = URL(string: raw),
               url.lastPathComponent.lowercased().hasSuffix(".gnoixplugin") {
                return url.lastPathComponent
            }
            return nil
        }()
        guard let candidate, candidate.count > ".gnoixplugin".count else { return nil }
        let stem = String(candidate.dropLast(".gnoixplugin".count))
        return stem.isEmpty ? nil : stem
    }
    
    public var categoryName: String {
        if isGnoixPluginAsset { return "Gnoix 插件" }
        return isGame ? "游戏" : "应用"
    }
    
    public var categoryIcon: String {
        if isGnoixPluginAsset { return "puzzlepiece.extension.fill" }
        return isGame ? "gamecontroller.fill" : "app.badge.fill"
    }
    
    public var fullCoverURL: URL? {
        if let cover = cover, !cover.isEmpty {
            if cover.hasPrefix("http://") || cover.hasPrefix("https://") {
                if let rawURL = URL(string: cover) {
                    return GitHubAccelerationHelper.acceleratedURL(for: rawURL)
                }
            }
            return URL(string: cover)
        }
        if let coverUrl = coverUrl, !coverUrl.isEmpty {
            if coverUrl.hasPrefix("http://") || coverUrl.hasPrefix("https://") {
                if let rawURL = URL(string: coverUrl) {
                    return GitHubAccelerationHelper.acceleratedURL(for: rawURL)
                }
            }
            return URL(string: coverUrl)
        }
        return nil
    }
    
    public var directDownloadURL: URL {
        if let custom = customDownloadURL, !custom.isEmpty, let url = URL(string: custom) {
            return GitHubAccelerationHelper.acceleratedURL(for: url)
        }
        if let dl = downloadUrl, !dl.isEmpty, dl.hasPrefix("http"), let url = URL(string: dl) {
            return GitHubAccelerationHelper.acceleratedURL(for: url)
        }
        return URL(string: downloadUrl ?? "") ?? URL(string: "about:blank")!
    }
    
    /// 是否为通过商店内 GitHub 关联搜索得到的 Release 资产
    public var isGitHubSearchResult: Bool {
        sourceID == "github_releases" || githubRepoFullName != nil
    }

    /// 统一去掉重复的 “vv” 前缀，兼容 GitHub / HiWiki 这类带 v 的版本标签
    public static func formattedVersion(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed.lowercased().hasPrefix("v") ? trimmed : "v\(trimmed)"
    }

    /// 供列表与详情统一展示的版本字符串（带 v 前缀、不重复）
    public var displayVersion: String? {
        Self.formattedVersion(version)
    }

    /// 未经加速改写的原始下载直链（用于复制链接 / 展示来源）
    public var rawDownloadURLString: String? {
        if let custom = customDownloadURL, !custom.isEmpty { return custom }
        if let dl = downloadUrl, !dl.isEmpty { return dl }
        return nil
    }

    public var formattedSize: String {
        let n = Double(size)
        if n <= 0 { return isGitHubSearchResult ? "大小未知" : "计算中..." }
        if n >= 1073741824.0 {
            return String(format: "%.2f GB", n / 1073741824.0)
        }
        if n >= 1048576.0 {
            return String(format: "%.1f MB", n / 1048576.0)
        }
        return String(format: "%.0f KB", n / 1024.0)
    }
    
    private static let dateFormatterLock = NSLock()
    nonisolated(unsafe) private static let sharedDisplayDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    public var formattedDate: String {
        if let time = updatedAt, time > 0 {
            let actualTimeInterval: TimeInterval = time > 10_000_000_000 ? TimeInterval(time / 1000) : TimeInterval(time)
            let date = Date(timeIntervalSince1970: actualTimeInterval)
            Self.dateFormatterLock.lock()
            let formatted = Self.sharedDisplayDateFormatter.string(from: date)
            Self.dateFormatterLock.unlock()
            return formatted
        }
        
        if let raw = versionDateString?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if raw.count >= 10 && raw.contains("-") {
                let prefix = String(raw.prefix(10))
                if prefix.split(separator: "-").count == 3 {
                    return prefix
                }
            }
            return raw
        }
        
        return "近期更新"
    }
}

// MARK: - IPA 商店多源聚合调度中心 (纯 AltStore / SideStore 规范)
@MainActor
public final class IPAMarketService: ObservableObject {
    public static let shared = IPAMarketService()
    
    // 当前呈现给界面的应用列表
    @Published public var apps: [IPAMarketApp] = []
    /// 仅在 apps 的 ID 序列变化时递增（原地富化更新 size/downloadUrl 不触发图标预热与状态重算）
    @Published public private(set) var appsListSignature: Int = 0
    @Published public var isLoading: Bool = false
    @Published public var hasMore: Bool = false
    @Published public var errorMessage: String? = nil
    
    // 当前选中的源 ID (nil 或 "all" 表示全部已启用源)
    @Published public var selectedSourceID: String? = nil
    public private(set) var currentQuery: String? = nil
    private var reloadGeneration: UInt64 = 0
    private var lastAppsIDs: [Int] = []
    
    private init() {}

    private func applyApps(_ nextApps: [IPAMarketApp]) {
        self.apps = nextApps
        let nextIDs = nextApps.map(\.id)
        if nextIDs != lastAppsIDs {
            lastAppsIDs = nextIDs
            appsListSignature &+= 1
        }
    }
    
    /// 首次进入或切回界面时加载
    public func loadInitial(sourceID: String? = nil, category: String? = nil, query: String? = nil) async {
        if selectedSourceID == sourceID && currentQuery == query && !apps.isEmpty {
            return
        }
        
        let manager = MarketSourceManager.shared
        await manager.ensureCacheLoaded()
        let hasCached = manager.sourceAppsMap.values.contains(where: { !$0.isEmpty })
        if !hasCached {
            isLoading = true
            await manager.refreshAllSources()
        }
        
        await reload(sourceID: sourceID, category: category, query: query)
    }
    
    /// 实时从远端网络同步最新数据并刷新视图
    public func refresh(sourceID: String? = nil, query: String? = nil) async {
        self.isLoading = true
        let manager = MarketSourceManager.shared
        let targetSource = sourceID ?? "all"
        
        if targetSource == "all" {
            await manager.refreshAllSources()
        } else {
            await manager.refreshSource(id: targetSource)
        }
        
        await reload(sourceID: sourceID, category: nil, query: query)
    }
    
    /// 重新加载 / 切换源 / 搜索过滤（聚合与拼音匹配移至后台线程执行）
    public func reload(sourceID: String? = nil, category: String? = nil, query: String? = nil) async {
        reloadGeneration &+= 1
        let gen = reloadGeneration
        self.selectedSourceID = sourceID
        self.currentQuery = query
        self.hasMore = false
        self.errorMessage = nil
        self.isLoading = true
        
        let targetSource = sourceID ?? "all"
        let manager = MarketSourceManager.shared
        
        // 1. 先等待本地缓存异步读完，若仍为空再拉取网络
        await manager.ensureCacheLoaded()
        guard gen == reloadGeneration else { return }
        let hasCached = manager.sourceAppsMap.values.contains(where: { !$0.isEmpty })
        if !hasCached {
            await manager.refreshAllSources()
            guard gen == reloadGeneration else { return }
        }
        
        // 2. 快照源列表与缓存映射，提前在主线程采集已学习的真实 Bundle ID，再移交后台线程去重聚合与过滤
        let enabledSourceIDs = manager.sources.filter(\.isEnabled).map(\.id)
        let sourceAppsSnapshot = manager.sourceAppsMap
        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var resolvedBundleIDs: [Int: String] = [:]
        if targetSource == "all" {
            let subManager = GitHubRepoSubscriptionManager.shared
            for srcID in enabledSourceIDs {
                for app in sourceAppsSnapshot[srcID] ?? [] {
                    if let learned = subManager.resolvedBundleID(for: app), !learned.isEmpty {
                        resolvedBundleIDs[app.id] = learned
                    }
                }
            }
        }
        
        let resultApps = await Task.detached(priority: .userInitiated) { () -> [IPAMarketApp] in
            var aggregated: [IPAMarketApp] = []
            if targetSource != "all" {
                aggregated = sourceAppsSnapshot[targetSource] ?? []
            } else {
                var rawAggregated: [IPAMarketApp] = []
                var seenIds = Set<Int>()
                for srcID in enabledSourceIDs {
                    let list = sourceAppsSnapshot[srcID] ?? []
                    for app in list where seenIds.insert(app.id).inserted {
                        rawAggregated.append(app)
                    }
                }
                aggregated = MarketAppDeduplicator.deduplicateCrossSource(
                    rawAggregated,
                    resolvedBundleIDs: resolvedBundleIDs
                )
            }
            
            guard !trimmedQuery.isEmpty else { return aggregated }
            let isPureASCII = trimmedQuery.count >= 2 && trimmedQuery.unicodeScalars.allSatisfy { $0.isASCII && $0.properties.isAlphabetic }
            return aggregated.filter { app in
                if PinyinSearchMatcher.matchesAny([app.title, app.bundleID, app.sourceName], query: trimmedQuery) {
                    return true
                }
                guard let detail = app.detail, !detail.isEmpty else { return false }
                if detail.localizedCaseInsensitiveContains(trimmedQuery) {
                    return true
                }
                return isPureASCII && PinyinSearchMatcher.matchesAny([detail], query: trimmedQuery)
            }
        }.value
        
        guard gen == reloadGeneration else { return }
        self.applyApps(resultApps)
        self.isLoading = false
    }
    
    /// 原地更新当前展示列表中的应用直链与大小（后台富化或刷新时触发，避免页面跳动与重绘丢失）
    public func updateAppsInPlace(with updatedApps: [IPAMarketApp], sourceID: String) {
        let updateMap = Dictionary(updatedApps.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var current = self.apps
        var changed = false
        
        for i in 0..<current.count {
            if let up = updateMap[current[i].id] {
                if current[i].size != up.size || current[i].customDownloadURL != up.customDownloadURL || current[i].downloadUrl != up.downloadUrl {
                    current[i].size = up.size
                    current[i].customDownloadURL = up.customDownloadURL
                    current[i].downloadUrl = up.downloadUrl
                    changed = true
                }
            }
        }
        
        // 若当前列表本来为空（例如首次启动），直接自动填充呈现，彻底避免切 Tab 才能显示的延迟
        if current.isEmpty && !updatedApps.isEmpty {
            let targetSource = selectedSourceID ?? "all"
            if targetSource == "all" || targetSource == sourceID {
                self.applyApps(updatedApps)
                self.isLoading = false
                return
            }
        }
        
        if changed {
            self.applyApps(current)
        }
    }
    
    /// AltStore 为全量源，单次全部加载完毕
    public func loadNextPage() async {
        // AltStore 源无需分页，静态内存即时展示
    }
    
    public func fetchDirectDownloadURL(for app: IPAMarketApp) -> URL {
        return app.directDownloadURL
    }
}
