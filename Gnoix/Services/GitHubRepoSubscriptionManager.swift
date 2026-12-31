//
//  GitHubRepoSubscriptionManager.swift
//  Gnoix
//
//  GitHub 仓库订阅管理：
//  - 手动收藏/订阅搜索到的 GitHub 仓库
//  - 自动检查已订阅仓库最新 Release 中的 .ipa 资产
//  - 将订阅到的 IPA 作为「GitHub 订阅」应用源同步给商店，复用已安装检测与可更新提示
//

import Foundation
import Combine

/// 记录从 GitHub 来源实际安装过的 IPA 真实 Bundle ID，用于精确匹配本地已安装应用
public struct LearnedGitHubRepoMetadata: Codable, Equatable {
    public let bundleID: String
    public let appName: String?
    public let assetName: String?
    public let version: String?
    public let updatedAt: Date

    public init(bundleID: String, appName: String? = nil, assetName: String? = nil, version: String? = nil, updatedAt: Date = Date()) {
        self.bundleID = bundleID
        self.appName = appName
        self.assetName = assetName
        self.version = version
        self.updatedAt = updatedAt
    }
}

@MainActor
public final class GitHubRepoSubscriptionManager: ObservableObject {
    public static let shared = GitHubRepoSubscriptionManager()

    @Published public private(set) var subscriptions: [GitHubRepoItem] = []
    @Published public private(set) var subscribedApps: [IPAMarketApp] = []
    /// 正在检查更新的仓库 fullName（保留原大小写）
    @Published public private(set) var updatingRepoNames: Set<String> = []
    /// 各仓库最近一次检查失败的提示（key 为小写 fullName）
    @Published public private(set) var repoRefreshErrors: [String: String] = [:]
    @Published public private(set) var lastRefreshDate: Date? = nil
    @Published public private(set) var lastErrorMessage: String? = nil
    /// GitHub 接口触发限流后的恢复时间（供横幅/管理页展示与熔断提示）
    @Published public private(set) var rateLimitedUntil: Date? = nil
    /// 批量检查订阅仓库时的实时进度
    @Published public private(set) var refreshProgress: (completed: Int, total: Int)? = nil
    /// 用户手动暂停自动检查的仓库集合（小写 fullName）
    @Published public private(set) var mutedAutoCheckRepos: Set<String> = []
    /// 已安装 IPA / 插件的真实身份映射（key 为小写 fullName）
    @Published public private(set) var learnedMetadata: [String: LearnedGitHubRepoMetadata] = [:]
    /// 按 (repoFullName + assetName) 粒度的精确映射，支持单仓库 Release 内多插件/多包并存
    @Published public private(set) var learnedAssetMetadata: [String: LearnedGitHubRepoMetadata] = [:]

    private let subscriptionsStorageKey = "gnoix_github_repo_subscriptions_v1"
    private let learnedMetadataStorageKey = "gnoix_github_repo_learned_metadata_v1"
    private let learnedAssetMetadataStorageKey = "gnoix_github_repo_learned_asset_metadata_v1"
    private let mutedAutoCheckStorageKey = "gnoix_github_repo_muted_autocheck_v1"
    private let lastRefreshStorageKey = "gnoix_github_repo_last_refresh_v1"
    private let refreshInterval: TimeInterval = 30 * 60
    private let cacheWriteQueue = DispatchQueue(label: "cn.oily.gnoix.github.subcache", qos: .utility)

    /// key 为小写 fullName
    private var appsByRepo: [String: [IPAMarketApp]] = [:]
    private var etagByRepo: [String: String] = [:]
    private var endpointByRepo: [String: String] = [:]
    private var refreshAllTask: Task<Void, Never>?
    private var singleRefreshTasks: [String: Task<Void, Never>] = [:]

    private init() {
        loadFromStorage()
        rebuildSubscribedApps()
    }

    // MARK: - 查询状态

    public func isSubscribed(_ repo: GitHubRepoItem) -> Bool {
        isSubscribed(fullName: repo.fullName)
    }

    public func isSubscribed(fullName: String) -> Bool {
        let key = fullName.lowercased()
        return subscriptions.contains { $0.fullName.lowercased() == key }
    }

    public func isUpdating(_ repo: GitHubRepoItem) -> Bool {
        let key = repo.fullName.lowercased()
        return updatingRepoNames.contains { $0.lowercased() == key }
    }

    public func latestApps(for repo: GitHubRepoItem) -> [IPAMarketApp] {
        appsByRepo[repo.fullName.lowercased()] ?? []
    }

    public func errorMessage(for repo: GitHubRepoItem) -> String? {
        repoRefreshErrors[repo.fullName.lowercased()]
    }

    public func isAutoCheckMuted(_ repo: GitHubRepoItem) -> Bool {
        mutedAutoCheckRepos.contains(repo.fullName.lowercased())
    }

    public func toggleAutoCheckMuted(_ repo: GitHubRepoItem) {
        let key = repo.fullName.lowercased()
        if mutedAutoCheckRepos.contains(key) {
            mutedAutoCheckRepos.remove(key)
        } else {
            mutedAutoCheckRepos.insert(key)
        }
        saveMutedAutoCheck()
    }

    /// 解析 HiWiki 等来源的占位 Bundle ID（org.github.owner.repo）为仓库 fullName
    nonisolated public static func repoFullName(fromGitHubPlaceholderBundleID bundleID: String?) -> String? {
        guard let raw = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        let prefix = "org.github."
        guard lower.hasPrefix(prefix) else { return nil }
        let rest = String(lower.dropFirst(prefix.count))
        let parts = rest.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2 else { return nil }
        let owner = String(parts[0])
        let repo = String(parts[1])
        guard !owner.isEmpty, !repo.isEmpty else { return nil }
        return "\(owner)/\(repo)"
    }

    private static func assetMetadataKey(repoKey: String, assetName: String) -> String {
        "\(repoKey)::\(assetName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }

    private static func assetBaseStem(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for ext in [".gnoixplugin", ".ipa"] {
            if name.hasSuffix(ext) {
                name = String(name.dropLast(ext.count))
                break
            }
        }
        // 去掉常见尾部版本号（如 -v1.2.3 / _1.2.3 / -1.2.3-arm64）以便同资产新版本匹配
        name = name.replacingOccurrences(of: #"[-_ ]v?\d+(?:\.\d+)*(?:[-_][a-z0-9]+)?$"#, with: "", options: .regularExpression)
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func matchesAssetType(bundleID: String, isPluginAsset: Bool) -> Bool {
        let isPluginID = bundleID.lowercased().hasPrefix("gnoix.plugin.")
        return isPluginAsset ? isPluginID : !isPluginID
    }

    /// 为商店应用或插件解析真实已学习元数据（包含真实 ID 与安装/学习时间，供滚动 Tag 更新判断复用）
    public func resolvedLearnedMetadata(for app: IPAMarketApp) -> LearnedGitHubRepoMetadata? {
        let isPlugin = app.isGnoixPluginAsset
        if let repo = app.githubRepoFullName?.trimmingCharacters(in: .whitespacesAndNewlines), !repo.isEmpty {
            let key = repo.lowercased()
            if let asset = app.githubAssetName?.trimmingCharacters(in: .whitespacesAndNewlines), !asset.isEmpty {
                if let assetMeta = learnedAssetMetadata[Self.assetMetadataKey(repoKey: key, assetName: asset)],
                   Self.matchesAssetType(bundleID: assetMeta.bundleID, isPluginAsset: isPlugin) {
                    return assetMeta
                }
                // 资产文件名版本号升级时，仅在同仓库已学习映射中按主干匹配（取最新更新记录），避免多资产串号
                let curStem = Self.assetBaseStem(asset)
                if !curStem.isEmpty {
                    let repoPrefix = "\(key)::"
                    let bestStemMatch = learnedAssetMetadata
                        .filter { entry in
                            entry.key.hasPrefix(repoPrefix)
                                && Self.matchesAssetType(bundleID: entry.value.bundleID, isPluginAsset: isPlugin)
                                && {
                                    let oldName = entry.value.assetName ?? String(entry.key.dropFirst(repoPrefix.count))
                                    return Self.assetBaseStem(oldName) == curStem
                                }()
                        }
                        .max { $0.value.updatedAt < $1.value.updatedAt }
                    if let matchedMeta = bestStemMatch?.value {
                        return matchedMeta
                    }
                }
            }
            if let meta = learnedMetadata[key],
               Self.matchesAssetType(bundleID: meta.bundleID, isPluginAsset: isPlugin) {
                let currentAsset = app.githubAssetName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let learnedAsset = meta.assetName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !currentAsset.isEmpty && !learnedAsset.isEmpty {
                    let sameExact = currentAsset.caseInsensitiveCompare(learnedAsset) == .orderedSame
                    let curStem = Self.assetBaseStem(currentAsset)
                    let oldStem = Self.assetBaseStem(learnedAsset)
                    let sameStem = !curStem.isEmpty && curStem == oldStem
                    if sameExact || sameStem {
                        return meta
                    }
                    // 两者文件名均非空且主干不同：严禁跨资产串号（即使未订阅仓库 appsByRepo 为空）
                    return nil
                }
                let repoAppCount = appsByRepo[key]?.count ?? 0
                if repoAppCount <= 1 || learnedAsset.isEmpty {
                    return meta
                }
            }
        }
        if let repo = Self.repoFullName(fromGitHubPlaceholderBundleID: app.bundleID),
           let meta = learnedMetadata[repo],
           Self.matchesAssetType(bundleID: meta.bundleID, isPluginAsset: isPlugin) {
            return meta
        }
        // 同标题兜底：仅用于非 GitHub 仓库字段的本地源应用，本地源与订阅源指向同一仓库时统一匹配身份
        if app.githubRepoFullName == nil,
           Self.repoFullName(fromGitHubPlaceholderBundleID: app.bundleID) == nil {
            let normalizedTitle = Self.normalizedTitle(app.title)
            if !normalizedTitle.isEmpty,
               let matchedRepo = subscriptions.first(where: { Self.normalizedTitle($0.name) == normalizedTitle }),
               let meta = learnedMetadata[matchedRepo.fullName.lowercased()],
               Self.matchesAssetType(bundleID: meta.bundleID, isPluginAsset: isPlugin) {
                return meta
            }
        }
        return nil
    }

    /// 为商店应用或插件解析真实身份 ID
    public func resolvedBundleID(for app: IPAMarketApp) -> String? {
        resolvedLearnedMetadata(for: app)?.bundleID
    }

    private static func normalizedTitle(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return String(lower.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// 下载完成/安装 IPA 后学习真实 Bundle ID，让订阅源、本地源与已安装应用精确匹配
    public func recordInstalledMetadata(
        repoFullName: String,
        assetName: String?,
        bundleID: String,
        appName: String?,
        version: String?
    ) {
        let cleanedBundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRepo = repoFullName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedBundleID.isEmpty, !trimmedRepo.isEmpty else { return }
        let key = trimmedRepo.lowercased()
        let meta = LearnedGitHubRepoMetadata(
            bundleID: cleanedBundleID,
            appName: appName?.trimmingCharacters(in: .whitespacesAndNewlines),
            assetName: assetName?.trimmingCharacters(in: .whitespacesAndNewlines),
            version: version?.trimmingCharacters(in: .whitespacesAndNewlines),
            updatedAt: Date()
        )
        learnedMetadata[key] = meta
        if let asset = meta.assetName, !asset.isEmpty {
            learnedAssetMetadata[Self.assetMetadataKey(repoKey: key, assetName: asset)] = meta
        }
        saveLearnedMetadata()
        rebuildSubscribedApps()
    }

    // MARK: - 订阅操作

    public func toggleSubscription(_ repo: GitHubRepoItem) {
        if isSubscribed(repo) {
            removeSubscription(repo)
        } else {
            subscribe(repo)
        }
    }

    public func subscribe(_ repo: GitHubRepoItem) {
        guard !isSubscribed(repo) else { return }
        // 新订阅放到最前，方便立即看到
        subscriptions.insert(repo, at: 0)
        saveSubscriptions()
        MarketSourceManager.shared.ensureGitHubSubscriptionSourceEnabled()
        rebuildSubscribedApps()
        refresh(repoFullName: repo.fullName)
    }

    public func removeSubscription(_ repo: GitHubRepoItem) {
        removeSubscription(fullName: repo.fullName)
    }

    public func removeSubscription(fullName: String) {
        let key = fullName.lowercased()
        subscriptions.removeAll { $0.fullName.lowercased() == key }
        appsByRepo.removeValue(forKey: key)
        etagByRepo.removeValue(forKey: key)
        endpointByRepo.removeValue(forKey: key)
        if mutedAutoCheckRepos.remove(key) != nil {
            saveMutedAutoCheck()
        }
        repoRefreshErrors.removeValue(forKey: key)
        updatingRepoNames = updatingRepoNames.filter { $0.lowercased() != key }
        singleRefreshTasks[key]?.cancel()
        singleRefreshTasks.removeValue(forKey: key)
        saveSubscriptions()
        if subscriptions.isEmpty,
           IPAMarketService.shared.selectedSourceID == MarketSourceManager.builtinGitHubSubscriptionID {
            IPAMarketService.shared.selectedSourceID = "all"
        }
        rebuildSubscribedApps()
    }

    // MARK: - 自动检查更新

    /// 进入商店时调用：超过 30 分钟未检查则自动刷新全部订阅仓库
    public func refreshIfNeeded() async {
        guard !subscriptions.isEmpty else { return }
        if let last = lastRefreshDate, Date().timeIntervalSince(last) < refreshInterval {
            return
        }
        await refreshAll()
    }

    /// 立即检查全部订阅仓库的最新 Release（支持 ETag 304、分批增量更新与限流熔断）
    public func refreshAll(force: Bool = false) async {
        if let existing = refreshAllTask {
            await existing.value
            return
        }
        if !force, let reset = GitHubReleaseSearchEngine.currentRateLimitReset() {
            rateLimitedUntil = reset
            let mins = max(1, Int(ceil(reset.timeIntervalSinceNow / 60.0)))
            lastErrorMessage = "GitHub 接口限流中，约 \(mins) 分钟后恢复"
            return
        }
        if let currentReset = rateLimitedUntil, currentReset <= Date() {
            rateLimitedUntil = nil
        }

        let targetRepos = force
            ? subscriptions
            : subscriptions.filter { !mutedAutoCheckRepos.contains($0.fullName.lowercased()) }
        guard !targetRepos.isEmpty else {
            lastRefreshDate = Date()
            recordLastRefreshDate()
            if subscriptions.isEmpty {
                repoRefreshErrors.removeAll()
                rebuildSubscribedApps()
            }
            return
        }

        let etagSnapshot = etagByRepo
        let endpointSnapshot = endpointByRepo
        let totalCount = targetRepos.count
        updatingRepoNames.formUnion(targetRepos.map(\.fullName))
        refreshProgress = (completed: 0, total: totalCount)

        let task = Task { [weak self] in
            var completedCount = 0
            var pendingDirty = false
            var hitRateLimit: Date?

            @MainActor
            func applySingleResult(_ key: String, _ result: Result<GitHubReleaseSearchEngine.SubscriptionFetchOutcome, Error>) {
                guard let self else { return }
                guard self.subscriptions.contains(where: { $0.fullName.lowercased() == key }) else { return }
                switch result {
                case .success(.notModified):
                    self.repoRefreshErrors.removeValue(forKey: key)
                case .success(.updated(let apps, let newETag, let endpoint)):
                    self.appsByRepo[key] = apps
                    if let newETag, !newETag.isEmpty {
                        self.etagByRepo[key] = newETag
                        self.endpointByRepo[key] = endpoint
                    } else {
                        self.etagByRepo.removeValue(forKey: key)
                        self.endpointByRepo.removeValue(forKey: key)
                    }
                    self.repoRefreshErrors.removeValue(forKey: key)
                    pendingDirty = true
                case .failure(let error):
                    if error is CancellationError { return }
                    if case GitHubSearchError.rateLimited(let reset) = error {
                        hitRateLimit = reset ?? Date().addingTimeInterval(60)
                    }
                    let message = (error as? GitHubSearchError)?.userMessage ?? error.localizedDescription
                    self.repoRefreshErrors[key] = message
                }
            }

            await withTaskGroup(of: (String, Result<GitHubReleaseSearchEngine.SubscriptionFetchOutcome, Error>).self) { group in
                func makeTask(_ repo: GitHubRepoItem) {
                    let key = repo.fullName.lowercased()
                    let cachedETag = etagSnapshot[key]
                    let cachedEndpoint = endpointSnapshot[key]
                    group.addTask {
                        if Task.isCancelled {
                            return (key, .failure(CancellationError()))
                        }
                        do {
                            let outcome = try await GitHubReleaseSearchEngine.fetchLatestSubscriptionApps(
                                for: repo,
                                cachedETag: cachedETag,
                                cachedEndpoint: cachedEndpoint
                            )
                            return (key, .success(outcome))
                        } catch {
                            return (key, .failure(error))
                        }
                    }
                }
                let maxConcurrent = 3
                let initial = min(maxConcurrent, targetRepos.count)
                for i in 0..<initial {
                    makeTask(targetRepos[i])
                }
                var next = initial
                for await item in group {
                    completedCount += 1
                    if let self {
                        applySingleResult(item.0, item.1)
                        self.refreshProgress = (completed: completedCount, total: totalCount)
                        // 每完成 3 个仓库做一次增量落盘与列表刷新，订阅多时也能立即出结果
                        if pendingDirty && (completedCount % 3 == 0) {
                            pendingDirty = false
                            self.rebuildSubscribedApps()
                        }
                    }
                    if Task.isCancelled || hitRateLimit != nil {
                        group.cancelAll()
                        continue
                    }
                    if next < targetRepos.count {
                        let repo = targetRepos[next]
                        next += 1
                        makeTask(repo)
                    }
                }
            }

            guard let self else { return }
            self.rateLimitedUntil = hitRateLimit
            let remainingKeys = Set(self.singleRefreshTasks.keys)
            self.updatingRepoNames = Set(self.subscriptions.compactMap { repo -> String? in
                remainingKeys.contains(repo.fullName.lowercased()) ? repo.fullName : nil
            })
            self.refreshProgress = nil
            self.lastRefreshDate = Date()
            self.recordLastRefreshDate()
            if pendingDirty || hitRateLimit != nil || !self.repoRefreshErrors.isEmpty {
                self.rebuildSubscribedApps()
            } else {
                self.saveAppsCache()
                if self.lastErrorMessage != nil {
                    self.lastErrorMessage = nil
                    MarketSourceManager.shared.setGitHubSubscriptionApps(self.subscribedApps, error: nil)
                }
            }
            self.refreshAllTask = nil
        }
        refreshAllTask = task
        await task.value
    }

    /// 刷新单个仓库（新增订阅或手动重试时检查最新版本，支持 ETag 304）
    public func refresh(repoFullName: String) {
        let key = repoFullName.lowercased()
        guard let repo = subscriptions.first(where: { $0.fullName.lowercased() == key }) else { return }
        if singleRefreshTasks[key] != nil { return }

        let canonicalName = repo.fullName
        let cachedETag = etagByRepo[key]
        let cachedEndpoint = endpointByRepo[key]
        updatingRepoNames.insert(canonicalName)
        repoRefreshErrors.removeValue(forKey: key)

        let task = Task { [weak self] in
            do {
                let outcome = try await GitHubReleaseSearchEngine.fetchLatestSubscriptionApps(
                    for: repo,
                    cachedETag: cachedETag,
                    cachedEndpoint: cachedEndpoint
                )
                guard !Task.isCancelled, let self else { return }
                guard self.subscriptions.contains(where: { $0.fullName.lowercased() == key }) else { return }
                switch outcome {
                case .notModified:
                    self.repoRefreshErrors.removeValue(forKey: key)
                    self.lastRefreshDate = Date()
                    self.recordLastRefreshDate()
                case .updated(let apps, let newETag, let endpoint):
                    self.appsByRepo[key] = apps
                    if let newETag, !newETag.isEmpty {
                        self.etagByRepo[key] = newETag
                        self.endpointByRepo[key] = endpoint
                    } else {
                        self.etagByRepo.removeValue(forKey: key)
                        self.endpointByRepo.removeValue(forKey: key)
                    }
                    self.repoRefreshErrors.removeValue(forKey: key)
                    self.lastRefreshDate = Date()
                    self.recordLastRefreshDate()
                    self.rebuildSubscribedApps()
                }
            } catch is CancellationError {
                // 取消订阅或页面退出
            } catch {
                guard !Task.isCancelled, let self else { return }
                if case GitHubSearchError.rateLimited(let reset) = error {
                    self.rateLimitedUntil = reset ?? Date().addingTimeInterval(60)
                }
                if self.subscriptions.contains(where: { $0.fullName.lowercased() == key }) {
                    let message = (error as? GitHubSearchError)?.userMessage ?? error.localizedDescription
                    self.repoRefreshErrors[key] = message
                    self.rebuildSubscribedApps()
                }
            }
            if let self {
                self.updatingRepoNames = self.updatingRepoNames.filter { $0.lowercased() != key }
                self.singleRefreshTasks.removeValue(forKey: key)
            }
        }
        singleRefreshTasks[key] = task
    }

    // MARK: - 内部同步与持久化

    private func rebuildSubscribedApps() {
        let apps = subscriptions.flatMap { repo -> [IPAMarketApp] in
            let key = repo.fullName.lowercased()
            let baseApps = appsByRepo[key] ?? []
            guard !baseApps.isEmpty else { return baseApps }
            return baseApps.map { app in
                if let resolvedID = resolvedBundleID(for: app), !resolvedID.isEmpty {
                    var copy = app
                    copy.bundleID = resolvedID
                    return copy
                }
                return app
            }
        }
        subscribedApps = apps
        if let reset = rateLimitedUntil, reset > Date() {
            let mins = max(1, Int(ceil(reset.timeIntervalSinceNow / 60.0)))
            lastErrorMessage = "GitHub 接口限流，已暂停队列（约 \(mins) 分钟后恢复）"
        } else if subscriptions.isEmpty || repoRefreshErrors.isEmpty {
            lastErrorMessage = nil
        } else {
            lastErrorMessage = "部分 GitHub 仓库更新检查失败（\(repoRefreshErrors.count) 个）"
        }
        saveAppsCache()
        MarketSourceManager.shared.setGitHubSubscriptionApps(subscribedApps, error: lastErrorMessage)
    }

    private func loadFromStorage() {
        if let data = UserDefaults.standard.data(forKey: subscriptionsStorageKey),
           let decoded = try? JSONDecoder().decode([GitHubRepoItem].self, from: data) {
            // 按 fullName 去重
            var seen = Set<String>()
            subscriptions = decoded.filter { seen.insert($0.fullName.lowercased()).inserted }
        }
        if let ts = UserDefaults.standard.object(forKey: lastRefreshStorageKey) as? Double, ts > 0 {
            lastRefreshDate = Date(timeIntervalSince1970: ts)
        }
        if let metaData = UserDefaults.standard.data(forKey: learnedMetadataStorageKey),
           let decodedMeta = try? JSONDecoder().decode([String: LearnedGitHubRepoMetadata].self, from: metaData) {
            learnedMetadata = decodedMeta
        }
        if let assetMetaData = UserDefaults.standard.data(forKey: learnedAssetMetadataStorageKey),
           let decodedAssetMeta = try? JSONDecoder().decode([String: LearnedGitHubRepoMetadata].self, from: assetMetaData) {
            learnedAssetMetadata = decodedAssetMeta
        }
        if let muted = UserDefaults.standard.array(forKey: mutedAutoCheckStorageKey) as? [String] {
            mutedAutoCheckRepos = Set(muted.map { $0.lowercased() })
        }
        loadAppsCache()
    }

    private func saveMutedAutoCheck() {
        UserDefaults.standard.set(Array(mutedAutoCheckRepos).sorted(), forKey: mutedAutoCheckStorageKey)
    }

    private func saveLearnedMetadata() {
        if let data = try? JSONEncoder().encode(learnedMetadata) {
            UserDefaults.standard.set(data, forKey: learnedMetadataStorageKey)
        }
        if let assetData = try? JSONEncoder().encode(learnedAssetMetadata) {
            UserDefaults.standard.set(assetData, forKey: learnedAssetMetadataStorageKey)
        }
    }

    private func recordLastRefreshDate() {
        if let date = lastRefreshDate {
            UserDefaults.standard.set(date.timeIntervalSince1970, forKey: lastRefreshStorageKey)
        }
    }

    private func saveSubscriptions() {
        if let data = try? JSONEncoder().encode(subscriptions) {
            UserDefaults.standard.set(data, forKey: subscriptionsStorageKey)
        }
    }

    private var appsCacheFileURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return caches.appendingPathComponent("github_subscription_apps_v1.json")
    }

    private struct AppsCachePayload: Codable {
        let savedAt: Date
        let appsByRepo: [String: [IPAMarketApp]]
        let etagByRepo: [String: String]?
        let endpointByRepo: [String: String]?
    }

    private func loadAppsCache() {
        guard let data = try? Data(contentsOf: appsCacheFileURL),
              let payload = try? JSONDecoder().decode(AppsCachePayload.self, from: data) else {
            return
        }
        let validKeys = Set(subscriptions.map { $0.fullName.lowercased() })
        appsByRepo = payload.appsByRepo.filter { validKeys.contains($0.key) }
        etagByRepo = (payload.etagByRepo ?? [:]).filter { validKeys.contains($0.key) }
        endpointByRepo = (payload.endpointByRepo ?? [:]).filter { validKeys.contains($0.key) }
    }

    private func saveAppsCache() {
        let payload = AppsCachePayload(
            savedAt: Date(),
            appsByRepo: appsByRepo,
            etagByRepo: etagByRepo,
            endpointByRepo: endpointByRepo
        )
        let targetURL = appsCacheFileURL
        cacheWriteQueue.async {
            guard let data = try? JSONEncoder().encode(payload) else { return }
            try? data.write(to: targetURL, options: .atomic)
        }
    }
}
