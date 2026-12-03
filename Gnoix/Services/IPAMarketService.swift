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
    public let coverUrl: String?
    public let cover: String?
    public var downloadUrl: String?
    public let detail: String?
    
    // 多源架构属性
    public var sourceID: String
    public var sourceName: String
    public var customDownloadURL: String?
    public var bundleID: String?
    public var versionDateString: String?
    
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
        versionDateString: String? = nil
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
    }
    
    public var isGame: Bool {
        return type == "2"
    }
    
    public var categoryName: String {
        return isGame ? "游戏" : "应用"
    }
    
    public var categoryIcon: String {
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
    
    public var formattedSize: String {
        let n = Double(size)
        if n <= 0 { return "计算中..." }
        if n >= 1073741824.0 {
            return String(format: "%.2f GB", n / 1073741824.0)
        }
        if n >= 1048576.0 {
            return String(format: "%.1f MB", n / 1048576.0)
        }
        return String(format: "%.0f KB", n / 1024.0)
    }
    
    public var formattedDate: String {
        if let time = updatedAt, time > 0 {
            let actualTimeInterval: TimeInterval = time > 10_000_000_000 ? TimeInterval(time / 1000) : TimeInterval(time)
            let date = Date(timeIntervalSince1970: actualTimeInterval)
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter.string(from: date)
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
    @Published public var isLoading: Bool = false
    @Published public var hasMore: Bool = false
    @Published public var errorMessage: String? = nil
    
    // 当前选中的源 ID (nil 或 "all" 表示全部已启用源)
    @Published public var selectedSourceID: String? = nil
    public private(set) var currentQuery: String? = nil
    
    private init() {}
    
    /// 首次进入或切回界面时加载
    public func loadInitial(sourceID: String? = nil, category: String? = nil, query: String? = nil) async {
        if selectedSourceID == sourceID && currentQuery == query && !apps.isEmpty {
            return
        }
        
        let manager = MarketSourceManager.shared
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
    
    /// 重新加载 / 切换源 / 搜索过滤
    public func reload(sourceID: String? = nil, category: String? = nil, query: String? = nil) async {
        self.selectedSourceID = sourceID
        self.currentQuery = query
        self.hasMore = false
        self.errorMessage = nil
        self.isLoading = true
        
        let targetSource = sourceID ?? "all"
        let manager = MarketSourceManager.shared
        
        // 1. 若本地没有任何应用的缓存，尝试拉取一次
        let hasCached = manager.sourceAppsMap.values.contains(where: { !$0.isEmpty })
        if !hasCached {
            await manager.refreshAllSources()
        }
        
        // 2. 根据选定的源进行内存聚合与去重
        var resultApps: [IPAMarketApp] = []
        if targetSource != "all" {
            // 单看某个指定的源
            resultApps = manager.sourceAppsMap[targetSource] ?? []
        } else {
            // 查看所有已启用的源并按 ID / BundleID 去重
            var seenIds = Set<Int>()
            for src in manager.sources where src.isEnabled {
                let list = manager.sourceAppsMap[src.id] ?? []
                for app in list {
                    if !seenIds.contains(app.id) {
                        seenIds.insert(app.id)
                        resultApps.append(app)
                    }
                }
            }
        }
        
        // 3. 搜索关键词模糊匹配 (标题、描述、BundleID、开发者)
        if let q = query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            resultApps = resultApps.filter { app in
                app.title.localizedCaseInsensitiveContains(q) ||
                (app.detail?.localizedCaseInsensitiveContains(q) ?? false) ||
                (app.bundleID?.localizedCaseInsensitiveContains(q) ?? false) ||
                app.sourceName.localizedCaseInsensitiveContains(q)
            }
        }
        
        self.apps = resultApps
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
                self.apps = updatedApps
                self.isLoading = false
                return
            }
        }
        
        if changed {
            self.apps = current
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
