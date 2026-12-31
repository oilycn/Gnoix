//
//  GitHubReleaseSearchService.swift
//  Gnoix
//
//  商店内 GitHub 关联搜索：
//  - 关键词搜索 GitHub 仓库（按 GitHub 最佳匹配返回仓库卡片）
//  - 支持直接输入 owner/repo、GitHub 仓库/Release 链接、Release 资产直链
//  - 进入仓库详情后再读取 Release 列表，展示其中可安装的 .ipa 资产
//  - 资产安装直接复用商店下载与安装管线（沙盒容器 / 自签至桌面）
//

import Foundation
import Combine
import GnoixPluginKit

public enum GitHubReleaseSearchConstants {
    public static let sourceID = "github_releases"
    public static let sourceName = "GitHub"
}

/// 可选 GitHub 只读 Token 存储（仅写入 Keychain / SecureStore，绝不发送给任何第三方反代节点）
public enum GitHubTokenStore {
    private static let key = "gnoix_github_pat_v1"

    public static var token: String? {
        get {
            let trimmed = SecureStore.value(for: key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmed.isEmpty {
                SecureStore.removeValue(for: key)
            } else {
                SecureStore.set(trimmed, for: key)
            }
            GitHubReleaseSearchEngine.clearRateLimitBackoff()
        }
    }

    public static var hasToken: Bool {
        token != nil
    }

    public static func maskedPreview() -> String? {
        guard let t = token else { return nil }
        if t.count <= 8 {
            return "已配置"
        }
        return "\(t.prefix(4))••••\(t.suffix(4))"
    }
}

// MARK: - GitHub 仓库搜索结果模型

public struct GitHubRepoItem: Identifiable, Equatable, Hashable, Codable {
    public let id: Int64
    public let fullName: String
    public let name: String
    public let ownerLogin: String
    public let ownerAvatarURL: String?
    public let description: String?
    public let stargazersCount: Int
    public let forksCount: Int?
    public let language: String?
    public let updatedAt: Int?
    public let htmlURL: String
    public let archived: Bool
    /// 用户直接粘贴 Release 资产直链时保留的直链信息，详情页会置顶展示该资产
    public let directAssetURL: String?
    public let directAssetName: String?
    public let directAssetTag: String?

    public init(
        id: Int64,
        fullName: String,
        name: String,
        ownerLogin: String,
        ownerAvatarURL: String? = nil,
        description: String? = nil,
        stargazersCount: Int = 0,
        forksCount: Int? = nil,
        language: String? = nil,
        updatedAt: Int? = nil,
        htmlURL: String? = nil,
        archived: Bool = false,
        directAssetURL: String? = nil,
        directAssetName: String? = nil,
        directAssetTag: String? = nil
    ) {
        self.id = id
        self.fullName = fullName
        self.name = name
        self.ownerLogin = ownerLogin
        self.ownerAvatarURL = ownerAvatarURL
        self.description = description
        self.stargazersCount = stargazersCount
        self.forksCount = forksCount
        self.language = language
        self.updatedAt = updatedAt
        self.htmlURL = htmlURL ?? "https://github.com/\(fullName)"
        self.archived = archived
        self.directAssetURL = directAssetURL
        self.directAssetName = directAssetName
        self.directAssetTag = directAssetTag
    }

    public var avatarURL: URL? {
        if let ownerAvatarURL, !ownerAvatarURL.isEmpty, let url = URL(string: ownerAvatarURL) {
            return url
        }
        let login = ownerLogin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !login.isEmpty else { return nil }
        return URL(string: "https://github.com/\(login).png?size=200")
    }

    public var displayDescription: String {
        if let desc = description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            return desc
        }
        if let asset = directAssetName, !asset.isEmpty {
            return "直接链接 · \(asset)"
        }
        return "暂无项目简介"
    }

    private static let dateFormatterLock = NSLock()
    nonisolated(unsafe) private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    public var updatedDateText: String? {
        guard let ts = updatedAt, ts > 0 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(ts))
        Self.dateFormatterLock.lock()
        defer { Self.dateFormatterLock.unlock() }
        return Self.dateFormatter.string(from: date)
    }

    private static let relativeFormatterLock = NSLock()
    nonisolated(unsafe) private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f
    }()

    public var updatedRelativeText: String? {
        guard let ts = updatedAt, ts > 0 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(ts))
        Self.relativeFormatterLock.lock()
        defer { Self.relativeFormatterLock.unlock() }
        return Self.relativeFormatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - 仓库搜索 / 详情服务（面向 SwiftUI）

@MainActor
public final class GitHubReleaseSearchService: ObservableObject {
    public static let shared = GitHubReleaseSearchService()

    @Published public private(set) var repos: [GitHubRepoItem] = []
    @Published public private(set) var totalCount: Int = 0
    @Published public private(set) var isSearching: Bool = false
    @Published public private(set) var isLoadingMore: Bool = false
    @Published public private(set) var canLoadMore: Bool = false
    @Published public private(set) var loadMoreErrorMessage: String? = nil
    @Published public private(set) var errorMessage: String? = nil
    @Published public private(set) var didSearch: Bool = false
    @Published public private(set) var activeQuery: String = ""

    private var currentTask: Task<Void, Never>?
    private var loadMoreTask: Task<Void, Never>?
    private var searchGeneration: UInt64 = 0
    private var lastQueryKey: String = ""
    private var nextPage: Int = 1
    private let perPage: Int = 20
    private let maxLoadedRepos: Int = 100
    private var repoMemoryCache: [String: (savedAt: Date, repos: [GitHubRepoItem], totalCount: Int, nextPage: Int)] = [:]
    private var detailMemoryCache: [String: (savedAt: Date, apps: [IPAMarketApp])] = [:]
    private let cacheTTL: TimeInterval = 10 * 60

    private init() {}

    /// 搜索 GitHub 仓库（空字符串清空结果；相同查询优先命中缓存）
    public func search(query: String, forceRefresh: Bool = false) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        currentTask?.cancel()
        loadMoreTask?.cancel()
        searchGeneration &+= 1
        let gen = searchGeneration

        if trimmed.isEmpty {
            resetSearchState()
            return
        }

        let key = GitHubReleaseSearchEngine.searchCacheKey(trimmed)
        let sameQuery = (key == lastQueryKey)
        if !sameQuery {
            lastQueryKey = key
            repos = []
            totalCount = 0
            errorMessage = nil
            loadMoreErrorMessage = nil
            isLoadingMore = false
            canLoadMore = false
            nextPage = 1
        }
        activeQuery = trimmed
        didSearch = true

        if !forceRefresh, let cached = loadCachedRepos(forKey: key) {
            repos = cached.repos
            totalCount = max(cached.totalCount, cached.repos.count)
            nextPage = max(cached.nextPage, 2)
            canLoadMore = computeCanLoadMore(loaded: cached.repos.count, total: totalCount)
            isSearching = false
            isLoadingMore = false
            errorMessage = nil
            loadMoreErrorMessage = nil
            return
        }

        isSearching = true
        isLoadingMore = false
        canLoadMore = false
        nextPage = 1
        errorMessage = nil
        loadMoreErrorMessage = nil

        currentTask = Task { [weak self] in
            do {
                let page = try await GitHubReleaseSearchEngine.searchRepositories(
                    query: trimmed,
                    page: 1,
                    perPage: self?.perPage ?? 20
                )
                guard !Task.isCancelled, let self, gen == self.searchGeneration else { return }
                let items = page.repos
                self.repos = items
                self.totalCount = max(page.totalCount, items.count)
                self.nextPage = 2
                self.canLoadMore = self.computeCanLoadMore(loaded: items.count, total: self.totalCount)
                self.errorMessage = nil
                self.isSearching = false
                self.saveCachedRepos(forKey: key)
            } catch is CancellationError {
                // 已被新的搜索输入取代
            } catch {
                guard !Task.isCancelled, let self, gen == self.searchGeneration else { return }
                self.isSearching = false
                if let ghError = error as? GitHubSearchError {
                    self.errorMessage = ghError.userMessage
                } else {
                    self.errorMessage = "GitHub 搜索失败：\(error.localizedDescription)"
                }
            }
        }
    }

    /// 加载下一页 GitHub 仓库（每次 20 个，最多累计展示前 100 个）
    public func loadMore() {
        guard !activeQuery.isEmpty, !isSearching, !isLoadingMore, canLoadMore else { return }
        let query = activeQuery
        let page = nextPage
        let gen = searchGeneration
        isLoadingMore = true
        loadMoreErrorMessage = nil

        loadMoreTask = Task { [weak self] in
            do {
                let result = try await GitHubReleaseSearchEngine.searchRepositories(
                    query: query,
                    page: page,
                    perPage: self?.perPage ?? 20
                )
                guard !Task.isCancelled, let self, gen == self.searchGeneration, query == self.activeQuery else { return }
                var existingIDs = Set(self.repos.map(\.id))
                var existingNames = Set(self.repos.map { $0.fullName.lowercased() })
                var merged = self.repos
                for repo in result.repos {
                    if existingIDs.insert(repo.id).inserted && existingNames.insert(repo.fullName.lowercased()).inserted {
                        merged.append(repo)
                    }
                }
                self.repos = merged
                self.totalCount = max(self.totalCount, result.totalCount, merged.count)
                self.nextPage = page + 1
                self.canLoadMore = result.repos.isEmpty
                    ? false
                    : self.computeCanLoadMore(loaded: merged.count, total: self.totalCount)
                self.isLoadingMore = false
                self.saveCachedRepos(forKey: GitHubReleaseSearchEngine.searchCacheKey(query))
            } catch is CancellationError {
                // 查询已变化或已取消
            } catch {
                guard !Task.isCancelled, let self, gen == self.searchGeneration else { return }
                self.isLoadingMore = false
                if let ghError = error as? GitHubSearchError {
                    self.loadMoreErrorMessage = ghError.userMessage
                } else {
                    self.loadMoreErrorMessage = "加载更多失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func computeCanLoadMore(loaded: Int, total: Int) -> Bool {
        let cap = total > 0 ? min(total, maxLoadedRepos) : loaded
        return loaded > 0 && loaded < cap
    }

    private func resetSearchState() {
        lastQueryKey = ""
        activeQuery = ""
        repos = []
        totalCount = 0
        isSearching = false
        isLoadingMore = false
        canLoadMore = false
        loadMoreErrorMessage = nil
        errorMessage = nil
        didSearch = false
        nextPage = 1
    }

    /// 输入变化时立即取消旧任务并清空旧结果
    public func cancelAndClear() {
        currentTask?.cancel()
        loadMoreTask?.cancel()
        searchGeneration &+= 1
        let previousQueryKey = lastQueryKey
        _ = previousQueryKey
        resetSearchState()
    }

    /// 获取某个仓库 Release 中的 .ipa 资产（带 10 分钟缓存）
    public func fetchIPAs(for repo: GitHubRepoItem, forceRefresh: Bool = false) async throws -> [IPAMarketApp] {
        let key = GitHubReleaseSearchEngine.detailCacheKey(for: repo)
        if !forceRefresh {
            if let mem = detailMemoryCache[key], Date().timeIntervalSince(mem.savedAt) < cacheTTL {
                return mem.apps
            }
            if let cached = loadCachedDetailApps(forKey: key) {
                detailMemoryCache[key] = (Date(), cached)
                return cached
            }
        }
        let apps = try await GitHubReleaseSearchEngine.fetchRepoIPAApps(for: repo)
        let now = Date()
        detailMemoryCache[key] = (now, apps)
        saveCachedDetailApps(apps, forKey: key)
        return apps
    }

    // MARK: - 缓存

    private func loadCachedRepos(forKey key: String) -> (repos: [GitHubRepoItem], totalCount: Int, nextPage: Int)? {
        if let mem = repoMemoryCache[key], Date().timeIntervalSince(mem.savedAt) < cacheTTL {
            return (mem.repos, mem.totalCount, mem.nextPage)
        }
        guard let url = GitHubReleaseSearchEngine.cacheFileURL(forKey: key),
              let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(GitHubRepoCachePayload.self, from: data),
              Date().timeIntervalSince(payload.savedAt) < cacheTTL else {
            return nil
        }
        repoMemoryCache[key] = (payload.savedAt, payload.repos, payload.totalCount, payload.nextPage)
        return (payload.repos, payload.totalCount, payload.nextPage)
    }

    private func saveCachedRepos(forKey key: String) {
        let now = Date()
        let total = max(totalCount, repos.count)
        let page = nextPage
        repoMemoryCache[key] = (now, repos, total, page)
        guard let url = GitHubReleaseSearchEngine.cacheFileURL(forKey: key),
              let data = try? JSONEncoder().encode(
                GitHubRepoCachePayload(savedAt: now, repos: repos, totalCount: total, nextPage: page)
              ) else {
            return
        }
        try? data.write(to: url, options: .atomic)
    }

    private func loadCachedDetailApps(forKey key: String) -> [IPAMarketApp]? {
        guard let url = GitHubReleaseSearchEngine.cacheFileURL(forKey: key),
              let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(GitHubAppCachePayload.self, from: data),
              Date().timeIntervalSince(payload.savedAt) < cacheTTL else {
            return nil
        }
        return payload.apps
    }

    private func saveCachedDetailApps(_ apps: [IPAMarketApp], forKey key: String) {
        guard let url = GitHubReleaseSearchEngine.cacheFileURL(forKey: key),
              let data = try? JSONEncoder().encode(GitHubAppCachePayload(savedAt: Date(), apps: apps)) else {
            return
        }
        try? data.write(to: url, options: .atomic)
    }
}

private struct GitHubRepoCachePayload: Codable {
    let savedAt: Date
    let repos: [GitHubRepoItem]
    let totalCount: Int
    let nextPage: Int
}

private struct GitHubAppCachePayload: Codable {
    let savedAt: Date
    let apps: [IPAMarketApp]
}

// MARK: - GitHub 搜索错误

enum GitHubSearchError: Error {
    case rateLimited(reset: Date?)
    case notFound
    case http(Int)
    case network(String)
    case invalidResponse
    case message(String)

    var userMessage: String {
        switch self {
        case .rateLimited(let reset):
            if let reset {
                let seconds = max(0, reset.timeIntervalSinceNow)
                let minutes = max(1, Int(ceil(seconds / 60.0)))
                return "GitHub 搜索接口暂时限流，约 \(minutes) 分钟后恢复。也可以直接输入 owner/repo 或粘贴仓库链接定位。"
            }
            return "GitHub 搜索接口暂时限流，请稍后重试。也可以直接输入 owner/repo 或粘贴仓库链接定位。"
        case .notFound:
            return "未找到该 GitHub 仓库，请检查 owner/repo 或链接是否正确。"
        case .http(let code):
            return "GitHub 返回错误（HTTP \(code)），请稍后重试。"
        case .network:
            return "无法连接 GitHub，请检查网络，或在下载管理中心切换加速节点后重试。"
        case .invalidResponse:
            return "GitHub 返回了无法解析的数据，请稍后重试。"
        case .message(let msg):
            return "GitHub 搜索失败：\(msg)"
        }
    }
}

// MARK: - 纯网络与解析引擎

enum GitHubReleaseSearchEngine {

    // MARK: DTO

    private struct SearchResponse: Decodable {
        let items: [Repo]?
        let totalCount: Int?
    }

    struct RepositorySearchPage {
        let repos: [GitHubRepoItem]
        let totalCount: Int
    }

    private struct Repo: Decodable {
        let id: Int64?
        let name: String
        let fullName: String
        let owner: Owner
        let description: String?
        let stargazersCount: Int?
        let forksCount: Int?
        let language: String?
        let updatedAt: String?
        let htmlUrl: String?
        let archived: Bool?
        let defaultBranch: String?
    }

    private struct Owner: Decodable {
        let login: String
        let avatarUrl: String?
    }

    private struct Release: Decodable {
        let tagName: String
        let name: String?
        let htmlUrl: String?
        let body: String?
        let publishedAt: String?
        let createdAt: String?
        let assets: [Asset]?
        let draft: Bool?
        let prerelease: Bool?
    }

    private struct Asset: Decodable {
        let id: Int64?
        let name: String
        let size: Int64?
        let browserDownloadUrl: String
    }

    // MARK: 查询意图

    private enum QueryIntent {
        case directAsset(owner: String, repo: String, tag: String?, fileName: String, urlString: String)
        case repository(owner: String, repo: String)
        case keyword(String)
    }

    // MARK: 会话与缓存工具

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config)
    }()

    private static let dateFormatterLock = NSLock()
    nonisolated(unsafe) private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    nonisolated(unsafe) private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func searchCacheKey(_ raw: String) -> String {
        "repo_search_v3_" + raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func detailCacheKey(for repo: GitHubRepoItem) -> String {
        "repo_detail_v2_\(repo.fullName.lowercased())_\(repo.directAssetURL ?? "")"
    }

    private static func isSupportedReleaseAsset(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasSuffix(".ipa") || lower.hasSuffix(".gnoixplugin")
    }

    private static func isGnoixPluginFileName(_ name: String) -> Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasSuffix(".gnoixplugin")
    }

    static func cacheFileURL(forKey key: String) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = caches.appendingPathComponent("GnoixGitHubSearchCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(fnv1a(key)).json")
    }

    private static func fnv1a(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
    }

    private static func stableItemID(assetID: Int64?, downloadURL: String) -> Int {
        if let assetID, assetID > 0 {
            let bounded = Int(assetID % 1_000_000_000_000)
            return -(1_000_000_000_000 + bounded)
        }
        let h = fnv1a(downloadURL)
        return -(100_000_000 + Int(h % 800_000_000))
    }

    // MARK: 入口：搜索仓库

    static func searchRepositories(query: String, page: Int = 1, perPage: Int = 20) async throws -> RepositorySearchPage {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return RepositorySearchPage(repos: [], totalCount: 0) }

        switch parseIntent(trimmed) {
        case .directAsset(let owner, let repo, let tag, let fileName, let urlString):
            let repoInfo = try? await fetchRepo(owner: owner, repo: repo)
            if let repoInfo {
                var item = repoItem(from: repoInfo)
                item = item.withDirectAsset(url: urlString, fileName: fileName, tag: tag)
                return RepositorySearchPage(repos: [item], totalCount: 1)
            }
            let fallback = fallbackDirectRepoItem(owner: owner, repo: repo, tag: tag, fileName: fileName, urlString: urlString)
            return RepositorySearchPage(repos: [fallback], totalCount: 1)

        case .repository(let owner, let repo):
            let repoInfo = try await fetchRepo(owner: owner, repo: repo)
            return RepositorySearchPage(repos: [repoItem(from: repoInfo)], totalCount: 1)

        case .keyword(let keyword):
            let (repos, total) = try await fetchRepoSearch(query: keyword, page: page, perPage: perPage)
            var seenFullNames = Set<String>()
            var seenIDs = Set<Int64>()
            var items: [GitHubRepoItem] = []
            for repo in repos {
                let key = repo.fullName.lowercased()
                guard seenFullNames.insert(key).inserted else { continue }
                let item = repoItem(from: repo)
                guard seenIDs.insert(item.id).inserted else { continue }
                items.append(item)
            }
            return RepositorySearchPage(repos: items, totalCount: max(total, items.count))
        }
    }

    private static func parseIntent(_ raw: String) -> QueryIntent {
        let lower = raw.lowercased()

        // 1. GitHub 链接（仓库 / Release / Release 资产直链）
        if lower.contains("github.com") {
            let candidate = lower.hasPrefix("http://") || lower.hasPrefix("https://")
                ? raw
                : "https://\(raw)"
            if let url = URL(string: candidate),
               let host = url.host?.lowercased(),
               host == "github.com" || host == "www.github.com" {
                var comps = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
                if comps.count >= 2 {
                    let owner = comps[0]
                    var repo = comps[1]
                    if repo.lowercased().hasSuffix(".git") {
                        repo = String(repo.dropLast(4))
                    }
                    if comps.count >= 6,
                       comps[2].lowercased() == "releases",
                       comps[3].lowercased() == "download" {
                        let tag = comps[4]
                        let fileName = comps[5...].joined(separator: "/")
                        return .directAsset(
                            owner: owner,
                            repo: repo,
                            tag: tag,
                            fileName: fileName,
                            urlString: candidate
                        )
                    }
                    if comps.count >= 5,
                       comps[2].lowercased() == "releases",
                       comps[3].lowercased() == "tag" {
                        // Release 标签链接：本质仍是定位到该仓库，详情页会列出全部 Release IPA
                        return .repository(owner: owner, repo: repo)
                    }
                    if !owner.isEmpty && !repo.isEmpty {
                        return .repository(owner: owner, repo: repo)
                    }
                }
            }
        }

        // 2. 直接输入 owner/repo
        if !raw.contains(" "),
           !raw.contains("://"),
           raw.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil {
            let parts = raw.split(separator: "/")
            if parts.count == 2 {
                var repo = String(parts[1])
                if repo.lowercased().hasSuffix(".git") {
                    repo = String(repo.dropLast(4))
                }
                return .repository(owner: String(parts[0]), repo: repo)
            }
        }

        // 3. 关键词搜索 GitHub 仓库
        return .keyword(raw)
    }

    private static func repoItem(from repo: Repo) -> GitHubRepoItem {
        let ownerLogin = repo.owner.login
        let avatar: String = {
            if let a = repo.owner.avatarUrl, !a.isEmpty { return a }
            return "https://github.com/\(ownerLogin).png?size=200"
        }()
        let desc = repo.description?.trimmingCharacters(in: .whitespacesAndNewlines)
        return GitHubRepoItem(
            id: repo.id ?? Int64(fnv1a(repo.fullName.lowercased()) & 0x7FFF_FFFF_FFFF),
            fullName: repo.fullName,
            name: repo.name,
            ownerLogin: ownerLogin,
            ownerAvatarURL: avatar,
            description: (desc?.isEmpty == false) ? desc : nil,
            stargazersCount: repo.stargazersCount ?? 0,
            forksCount: repo.forksCount,
            language: repo.language,
            updatedAt: timestamp(from: repo.updatedAt),
            htmlURL: repo.htmlUrl ?? "https://github.com/\(repo.fullName)",
            archived: repo.archived ?? false
        )
    }

    private static func fallbackDirectRepoItem(
        owner: String,
        repo: String,
        tag: String?,
        fileName: String,
        urlString: String
    ) -> GitHubRepoItem {
        let fullName = "\(owner)/\(repo)"
        return GitHubRepoItem(
            id: Int64(fnv1a(fullName.lowercased()) & 0x7FFF_FFFF_FFFF),
            fullName: fullName,
            name: repo,
            ownerLogin: owner,
            ownerAvatarURL: "https://github.com/\(owner).png?size=200",
            description: "直接链接 · \(fileName)",
            stargazersCount: 0,
            htmlURL: "https://github.com/\(fullName)",
            directAssetURL: urlString,
            directAssetName: fileName,
            directAssetTag: tag
        )
    }

    // MARK: 订阅：优先 /releases/latest + ETag 条件请求（304 零额度消耗）

    enum SubscriptionFetchOutcome {
        case notModified
        case updated(apps: [IPAMarketApp], etag: String?, endpoint: String)
    }

    static func fetchLatestSubscriptionApps(
        for repo: GitHubRepoItem,
        cachedETag: String? = nil,
        cachedEndpoint: String? = nil,
        maxAssets: Int = 24
    ) async throws -> SubscriptionFetchOutcome {
        // 1. 优先尝试轻量 /releases/latest（单条响应，避免每次拉取多条 Release JSON）
        let latestETag = (cachedEndpoint == "latest") ? cachedETag : nil
        if let latestURL = apiURL(path: "/repos/\(encodePathSegment(repo.ownerLogin))/\(encodePathSegment(repo.name))/releases/latest") {
            do {
                let res = try await fetchConditionalData(from: latestURL, etag: latestETag)
                switch res {
                case .notModified:
                    return .notModified
                case .modified(let data, let newETag):
                    let release = try decode(Release.self, from: data)
                    if release.draft != true {
                        let hasSupported = (release.assets ?? []).contains { asset in
                            isSupportedReleaseAsset(asset.name) && asset.browserDownloadUrl.lowercased().hasPrefix("https://")
                        }
                        if hasSupported {
                            let apps = buildItems(
                                releases: [release],
                                repoFullName: repo.fullName,
                                repoName: repo.name,
                                avatarURL: repo.ownerAvatarURL,
                                stars: repo.stargazersCount,
                                repoDescription: repo.description,
                                maxItems: maxAssets,
                                includeReleaseNotes: false
                            )
                            if !apps.isEmpty {
                                return .updated(apps: apps, etag: newETag, endpoint: "latest")
                            }
                        }
                    }
                }
            } catch GitHubSearchError.notFound {
                // 仓库可能只有 Pre-release，回退列表接口
            } catch let ghError as GitHubSearchError {
                if case .rateLimited = ghError { throw ghError }
                // 其他异常继续尝试回退列表接口
            }
        }

        // 2. 回退 /releases?per_page=5（支持仅有预发布或 latest 无安装包资产的仓库）
        let listETag = (cachedEndpoint == "list5") ? cachedETag : nil
        let listPath = "/repos/\(encodePathSegment(repo.ownerLogin))/\(encodePathSegment(repo.name))/releases?per_page=5"
        guard let listURL = apiURL(path: listPath) else { throw GitHubSearchError.invalidResponse }
        let listRes = try await fetchConditionalData(from: listURL, etag: listETag)
        switch listRes {
        case .notModified:
            return .notModified
        case .modified(let data, let newETag):
            let releases = try decode([Release].self, from: data)
            for release in releases {
                if release.draft == true { continue }
                let hasSupported = (release.assets ?? []).contains { asset in
                    isSupportedReleaseAsset(asset.name) && asset.browserDownloadUrl.lowercased().hasPrefix("https://")
                }
                if hasSupported {
                    let apps = buildItems(
                        releases: [release],
                        repoFullName: repo.fullName,
                        repoName: repo.name,
                        avatarURL: repo.ownerAvatarURL,
                        stars: repo.stargazersCount,
                        repoDescription: repo.description,
                        maxItems: maxAssets,
                        includeReleaseNotes: false
                    )
                    if !apps.isEmpty {
                        return .updated(apps: apps, etag: newETag, endpoint: "list5")
                    }
                }
            }
            if let directURL = repo.directAssetURL, !directURL.isEmpty {
                let name = repo.directAssetName ?? (URL(string: directURL)?.lastPathComponent ?? "asset")
                return .updated(
                    apps: [buildDirectAssetApp(repo: repo, urlString: directURL, fileName: name, tag: repo.directAssetTag)],
                    etag: newETag,
                    endpoint: "list5"
                )
            }
            return .updated(apps: [], etag: newETag, endpoint: "list5")
        }
    }

    // MARK: 详情：获取仓库 Release 中的 IPA 资产

    static func fetchRepoIPAApps(for repo: GitHubRepoItem) async throws -> [IPAMarketApp] {
        var releases: [Release] = []
        var fetchError: Error?
        do {
            releases = try await fetchReleases(owner: repo.ownerLogin, repo: repo.name, perPage: 20)
        } catch {
            fetchError = error
        }

        // 粘贴直链定位的仓库即使 API 临时失败，也保留直链可直接安装
        if releases.isEmpty, let fetchError, (repo.directAssetURL ?? "").isEmpty {
            throw fetchError
        }

        var apps = buildItems(
            releases: releases,
            repoFullName: repo.fullName,
            repoName: repo.name,
            avatarURL: repo.ownerAvatarURL,
            stars: repo.stargazersCount,
            repoDescription: repo.description,
            maxItems: 60
        )

        // 粘贴的 Release 直链资产置顶（若 API 结果里已有同一资产则不重复）
        if let directURL = repo.directAssetURL, !directURL.isEmpty {
            let assetName = repo.directAssetName ?? (URL(string: directURL)?.lastPathComponent ?? "asset")
            let alreadyIncluded = apps.contains { app in
                let appURL = app.rawDownloadURLString ?? ""
                if appURL.caseInsensitiveCompare(directURL) == .orderedSame { return true }
                if let directName = repo.directAssetName, app.githubAssetName == directName {
                    return directURL.hasSuffix("/\(directName)")
                }
                return app.githubAssetName == assetName && directURL.hasSuffix("/\(assetName)")
            }
            if !alreadyIncluded {
                apps.insert(
                    buildDirectAssetApp(
                        repo: repo,
                        urlString: directURL,
                        fileName: assetName,
                        tag: repo.directAssetTag
                    ),
                    at: 0
                )
            }
        }
        return apps
    }

    private static func buildItems(
        releases: [Release],
        repoFullName: String,
        repoName: String,
        avatarURL: String?,
        stars: Int?,
        repoDescription: String?,
        maxItems: Int,
        includeReleaseNotes: Bool = true
    ) -> [IPAMarketApp] {
        let owner = repoFullName.split(separator: "/").first.map(String.init) ?? ""
        let cover: String = {
            if let avatarURL, !avatarURL.isEmpty { return avatarURL }
            return "https://github.com/\(owner).png?size=200"
        }()

        var apps: [IPAMarketApp] = []
        var seenIDs = Set<Int>()

        for release in releases {
            if release.draft == true { continue }
            let supportedAssets = (release.assets ?? []).filter { asset in
                isSupportedReleaseAsset(asset.name) && asset.browserDownloadUrl.lowercased().hasPrefix("https://")
            }
            let hasMultipleAssets = supportedAssets.count > 1
            for asset in supportedAssets {
                let rawURL = asset.browserDownloadUrl
                let id = stableItemID(assetID: asset.id, downloadURL: rawURL)
                if !seenIDs.insert(id).inserted { continue }

                let isPlugin = isGnoixPluginFileName(asset.name)
                let cleanAssetName = asset.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let displayTitle: String = {
                    if isPlugin && hasMultipleAssets {
                        let stem = String(cleanAssetName.dropLast(".gnoixplugin".count))
                        return stem.isEmpty ? cleanAssetName : stem
                    }
                    return repoName.isEmpty ? repoFullName : repoName
                }()

                let tag = release.tagName.trimmingCharacters(in: .whitespacesAndNewlines)
                let tagVersion = MarketAppInstallHelper.extractVersionString(from: tag)
                let assetVersion = MarketAppInstallHelper.extractVersionString(from: cleanAssetName)
                // 多插件同 Release 或非数字 Tag（如 latest / plugins-2026）时优先采用文件名内嵌的真实版本号
                let resolvedVersion: String? = {
                    if let assetVersion, (tagVersion == nil || (isPlugin && hasMultipleAssets)) {
                        return assetVersion
                    }
                    if let tagVersion {
                        return tagVersion
                    }
                    return tag.isEmpty ? nil : tag
                }()
                let notes = includeReleaseNotes ? cleanReleaseNotes(release.body) : nil
                let detailLine = isPlugin
                    ? "\(repoFullName) · Gnoix 插件 · \(asset.name)"
                    : "\(repoFullName) · \(asset.name)"
                let app = IPAMarketApp(
                    id: id,
                    title: displayTitle,
                    type: isPlugin ? "plugin" : "1",
                    version: resolvedVersion,
                    size: asset.size ?? 0,
                    viewCount: nil,
                    updatedAt: timestamp(from: release.publishedAt ?? release.createdAt),
                    coverUrl: cover,
                    cover: cover,
                    downloadUrl: rawURL,
                    detail: detailLine,
                    sourceID: GitHubReleaseSearchConstants.sourceID,
                    sourceName: GitHubReleaseSearchConstants.sourceName,
                    customDownloadURL: rawURL,
                    bundleID: nil,
                    versionDateString: nil,
                    githubRepoFullName: repoFullName,
                    githubRepoDescription: (repoDescription?.isEmpty == false) ? repoDescription : nil,
                    githubReleaseTag: tag.isEmpty ? nil : tag,
                    githubReleaseURLString: release.htmlUrl,
                    githubReleaseNotes: notes,
                    githubAssetName: asset.name,
                    githubStars: stars
                )
                apps.append(app)
                if apps.count >= maxItems { return apps }
            }
        }
        return apps
    }

    private static func buildDirectAssetApp(
        repo: GitHubRepoItem,
        urlString: String,
        fileName: String,
        tag: String?
    ) -> IPAMarketApp {
        let cleanTag = tag?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedVersion: String? = {
            if let assetVer = MarketAppInstallHelper.extractVersionString(from: fileName),
               MarketAppInstallHelper.extractVersionString(from: cleanTag) == nil {
                return assetVer
            }
            if let tagVer = MarketAppInstallHelper.extractVersionString(from: cleanTag) {
                return tagVer
            }
            return (cleanTag?.isEmpty == false) ? cleanTag : nil
        }()
        let releasePageURL: String? = {
            guard let cleanTag, !cleanTag.isEmpty else { return nil }
            let encoded = encodePathSegment(cleanTag)
            return "https://github.com/\(repo.fullName)/releases/tag/\(encoded)"
        }()
        let isPlugin = isGnoixPluginFileName(fileName)
        let displayTitle: String = {
            if isPlugin {
                let clean = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
                let stem = String(clean.dropLast(".gnoixplugin".count))
                return stem.isEmpty ? repo.name : stem
            }
            return repo.name
        }()
        let avatar = repo.ownerAvatarURL ?? "https://github.com/\(repo.ownerLogin).png?size=200"
        return IPAMarketApp(
            id: stableItemID(assetID: nil, downloadURL: urlString),
            title: displayTitle,
            type: isPlugin ? "plugin" : "1",
            version: resolvedVersion,
            size: 0,
            viewCount: nil,
            updatedAt: nil,
            coverUrl: avatar,
            cover: avatar,
            downloadUrl: urlString,
            detail: isPlugin ? "\(repo.fullName) · Gnoix 插件 · \(fileName)" : "\(repo.fullName) · \(fileName)",
            sourceID: GitHubReleaseSearchConstants.sourceID,
            sourceName: GitHubReleaseSearchConstants.sourceName,
            customDownloadURL: urlString,
            bundleID: nil,
            versionDateString: nil,
            githubRepoFullName: repo.fullName,
            githubRepoDescription: repo.description,
            githubReleaseTag: (cleanTag?.isEmpty == false) ? cleanTag : nil,
            githubReleaseURLString: releasePageURL,
            githubReleaseNotes: nil,
            githubAssetName: fileName,
            githubStars: repo.stargazersCount
        )
    }

    private static func cleanReleaseNotes(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed.count > 3200 {
            return String(trimmed.prefix(3200)) + "…"
        }
        return trimmed
    }

    private static func timestamp(from iso: String?) -> Int? {
        guard let iso, !iso.isEmpty else { return nil }
        dateFormatterLock.lock()
        defer { dateFormatterLock.unlock() }
        if let date = isoFormatter.date(from: iso) ?? isoFractionalFormatter.date(from: iso) {
            return Int(date.timeIntervalSince1970)
        }
        return nil
    }

    // MARK: 网络请求（支持 ETag 304、限流熔断、PAT 直连与加速节点回退）

    enum ConditionalFetchResult {
        case notModified
        case modified(data: Data, etag: String?)
    }

    private static let rateLimitLock = NSLock()
    nonisolated(unsafe) private static var globalRateLimitReset: Date?

    static func currentRateLimitReset() -> Date? {
        rateLimitLock.lock()
        defer { rateLimitLock.unlock() }
        if let reset = globalRateLimitReset, reset > Date() {
            return reset
        }
        globalRateLimitReset = nil
        return nil
    }

    static func clearRateLimitBackoff() {
        rateLimitLock.lock()
        globalRateLimitReset = nil
        rateLimitLock.unlock()
    }

    private static func noteRateLimitReset(_ date: Date?) {
        let target = date ?? Date().addingTimeInterval(60)
        rateLimitLock.lock()
        if let existing = globalRateLimitReset {
            if target > existing { globalRateLimitReset = target }
        } else {
            globalRateLimitReset = target
        }
        rateLimitLock.unlock()
    }

    private static func encodePathSegment(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "._-")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func apiURL(path: String) -> URL? {
        URL(string: "https://api.github.com" + path)
    }

    private static func candidateEndpoints(for apiURL: URL, preferDirect: Bool = false) -> [URL] {
        var list: [URL] = []
        var seen = Set<String>()
        func append(_ url: URL) {
            guard seen.insert(url.absoluteString).inserted else { return }
            list.append(url)
        }

        let hasPAT = GitHubTokenStore.hasToken
        if preferDirect || hasPAT {
            append(apiURL)
        }
        let current = GitHubAccelerationHelper.currentNode
        if !current.isDirect && !current.prefix.isEmpty {
            append(GitHubAccelerationHelper.acceleratedURL(for: apiURL, node: current))
        }
        // 直连作为备选（避免第三方反代自身限流导致不可用）
        append(apiURL)
        if !hasPAT {
            let maxAttempts = 4
            for node in GitHubAccelerationHelper.availableNodes where !node.isDirect && !node.prefix.isEmpty {
                if list.count >= maxAttempts { break }
                append(GitHubAccelerationHelper.acceleratedURL(for: apiURL, node: node))
            }
        }
        return list
    }

    private static func fetchConditionalData(from apiURL: URL, etag: String?) async throws -> ConditionalFetchResult {
        var lastError: Error?
        var rateLimitReset: Date?
        var sawNotFound = false
        let patToken = GitHubTokenStore.token
        let activeBackoff = currentRateLimitReset()

        for endpoint in candidateEndpoints(for: apiURL, preferDirect: etag != nil || patToken != nil) {
            if Task.isCancelled { throw CancellationError() }
            let isDirectGitHub = (endpoint.host?.lowercased() == "api.github.com")
            if isDirectGitHub, let activeBackoff, activeBackoff > Date() {
                rateLimitReset = activeBackoff
                lastError = GitHubSearchError.rateLimited(reset: activeBackoff)
                if patToken != nil {
                    break
                }
                continue
            }

            var request = URLRequest(url: endpoint)
            request.timeoutInterval = 12
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("Gnoix-iOS-Store/1.0", forHTTPHeaderField: "User-Agent")
            // 安全原则：用户只读 Token 仅直连发送给 api.github.com，绝不发给第三方加速/反代节点
            if isDirectGitHub, let patToken, !patToken.isEmpty {
                request.setValue("Bearer \(patToken)", forHTTPHeaderField: "Authorization")
            }
            if let etag, !etag.isEmpty {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    lastError = GitHubSearchError.invalidResponse
                    continue
                }
                if http.statusCode == 304 {
                    return .notModified
                }
                if (200...299).contains(http.statusCode) {
                    let respETag = http.value(forHTTPHeaderField: "ETag") ?? http.value(forHTTPHeaderField: "etag")
                    return .modified(data: data, etag: respETag)
                }
                if http.statusCode == 403 || http.statusCode == 429 {
                    let remaining = http.value(forHTTPHeaderField: "x-ratelimit-remaining")
                    let resetRaw = http.value(forHTTPHeaderField: "x-ratelimit-reset")
                    if http.statusCode == 429 || remaining == "0" {
                        let parsedReset: Date = {
                            if let resetRaw, let ts = TimeInterval(resetRaw) {
                                return Date(timeIntervalSince1970: ts)
                            }
                            return Date().addingTimeInterval(60)
                        }()
                        if isDirectGitHub {
                            noteRateLimitReset(parsedReset)
                        }
                        if let existing = rateLimitReset {
                            if parsedReset < existing { rateLimitReset = parsedReset }
                        } else {
                            rateLimitReset = parsedReset
                        }
                        lastError = GitHubSearchError.rateLimited(reset: rateLimitReset)
                        if isDirectGitHub && patToken != nil {
                            throw GitHubSearchError.rateLimited(reset: rateLimitReset)
                        }
                    } else {
                        lastError = GitHubSearchError.http(http.statusCode)
                    }
                    continue
                }
                if http.statusCode == 404 {
                    sawNotFound = true
                    lastError = GitHubSearchError.notFound
                    continue
                }
                if http.statusCode == 422 {
                    if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let msg = object["message"] as? String,
                       !msg.isEmpty {
                        throw GitHubSearchError.message(msg)
                    }
                    throw GitHubSearchError.http(422)
                }
                lastError = GitHubSearchError.http(http.statusCode)
            } catch let ghError as GitHubSearchError {
                lastError = ghError
                if case .message = ghError { throw ghError }
                if case .rateLimited = ghError, isDirectGitHub, patToken != nil { throw ghError }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastError = GitHubSearchError.network(error.localizedDescription)
            }
        }

        if let rateLimitReset {
            throw GitHubSearchError.rateLimited(reset: rateLimitReset)
        }
        if sawNotFound {
            throw GitHubSearchError.notFound
        }
        if let lastError {
            throw lastError
        }
        throw GitHubSearchError.invalidResponse
    }

    private static func fetchData(from apiURL: URL) async throws -> Data {
        switch try await fetchConditionalData(from: apiURL, etag: nil) {
        case .modified(let data, _):
            return data
        case .notModified:
            throw GitHubSearchError.invalidResponse
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw GitHubSearchError.invalidResponse
        }
    }

    private static func fetchRepoSearch(query: String, page: Int, perPage: Int) async throws -> (repos: [Repo], totalCount: Int) {
        var components = URLComponents(string: "https://api.github.com/search/repositories")
        components?.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "per_page", value: String(perPage)),
            URLQueryItem(name: "page", value: String(max(1, page)))
        ]
        guard let url = components?.url else { throw GitHubSearchError.invalidResponse }
        let data = try await fetchData(from: url)
        let response = try decode(SearchResponse.self, from: data)
        let items = response.items ?? []
        return (items, response.totalCount ?? items.count)
    }

    private static func fetchRepo(owner: String, repo: String) async throws -> Repo {
        let path = "/repos/\(encodePathSegment(owner))/\(encodePathSegment(repo))"
        guard let url = apiURL(path: path) else { throw GitHubSearchError.invalidResponse }
        let data = try await fetchData(from: url)
        return try decode(Repo.self, from: data)
    }

    private static func fetchReleases(owner: String, repo: String, perPage: Int) async throws -> [Release] {
        let path = "/repos/\(encodePathSegment(owner))/\(encodePathSegment(repo))/releases?per_page=\(perPage)"
        guard let url = apiURL(path: path) else { throw GitHubSearchError.invalidResponse }
        let data = try await fetchData(from: url)
        return try decode([Release].self, from: data)
    }
}

private extension GitHubRepoItem {
    func withDirectAsset(url: String, fileName: String, tag: String?) -> GitHubRepoItem {
        GitHubRepoItem(
            id: id,
            fullName: fullName,
            name: name,
            ownerLogin: ownerLogin,
            ownerAvatarURL: ownerAvatarURL,
            description: description,
            stargazersCount: stargazersCount,
            forksCount: forksCount,
            language: language,
            updatedAt: updatedAt,
            htmlURL: htmlURL,
            archived: archived,
            directAssetURL: url,
            directAssetName: fileName,
            directAssetTag: tag
        )
    }
}
