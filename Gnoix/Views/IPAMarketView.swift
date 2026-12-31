import SwiftUI
import GnoixPluginKit
import Kingfisher

private struct MarketInstalledPluginSheetID: Identifiable {
    let id: String
}

private enum GitHubSubscriptionAssetFilter: String, CaseIterable, Identifiable {
    case all
    case app
    case plugin

    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "全部"
        case .app: return "应用"
        case .plugin: return "插件"
        }
    }
}

private enum GitHubSubscriptionSortMode: String, CaseIterable, Identifiable {
    case defaultOrder
    case updatableFirst
    case recentUpdate

    var id: String { rawValue }
    var title: String {
        switch self {
        case .defaultOrder: return "默认"
        case .updatableFirst: return "有更新"
        case .recentUpdate: return "最近"
        }
    }
}

/// 商店视图（社区应用源 + GitHub 仓库联合检索，同时识别 .ipa 与 .gnoixplugin，不内置任何插件源）
struct IPAMarketView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var service = IPAMarketService.shared
    @ObservedObject private var githubSearch = GitHubReleaseSearchService.shared
    @ObservedObject private var subscriptions = GitHubRepoSubscriptionManager.shared
    @ObservedObject private var sourceManager = MarketSourceManager.shared
    @ObservedObject private var containerManager = GnoixContainerManager.shared
    @ObservedObject private var autoSignManager = AutoSignManager.shared
    @ObservedObject private var pluginLoader = ModulePluginLoader.shared
    
    @State private var filterOnlyUpdates: Bool = false
    @State private var subscriptionAssetFilter: GitHubSubscriptionAssetFilter = .all
    @State private var subscriptionSortMode: GitHubSubscriptionSortMode = .defaultOrder
    @State private var searchQuery: String = ""
    @State private var searchTask: Task<Void, Never>? = nil
    
    // 详情 Sheet
    @State private var selectedAppForDetail: IPAMarketApp? = nil
    @State private var selectedGitHubRepo: GitHubRepoItem? = nil
    @State private var selectedInstalledPluginSheet: MarketInstalledPluginSheetID? = nil
    
    // 首次进入免责声明确认
    @AppStorage("kHasAgreedIPAMarketDisclaimer") private var hasAgreedDisclaimer: Bool = false
    @State private var showDisclaimerModal: Bool = false
    
    // 自定义轻量居中安装弹窗
    @State private var pendingInstallApp: IPAMarketApp? = nil
    @State private var showInstallTargetDialog: Bool = false
    
    // 源管理 Sheet 与 下载管理中心 Sheet
    @State private var showingSourcesSheet: Bool = false
    @State private var showingDownloadCenter: Bool = false
    @State private var showingGitHubSubscriptions: Bool = false
    
    // 图标后台预热任务持有
    @State private var iconPrefetcher: ImagePrefetcher? = nil

    // 预计算的安装状态与可更新应用列表缓存（消除 body 内 O(N×M) 扫描）
    @State private var installStatusByAppID: [Int: MarketAppInstallStatus] = [:]
    @State private var cachedUpdateApps: [IPAMarketApp] = []

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isQueryActive: Bool {
        !trimmedSearchQuery.isEmpty
    }

    private var updateAvailableApps: [IPAMarketApp] {
        cachedUpdateApps
    }
    
    private var updateAvailableCount: Int {
        cachedUpdateApps.count
    }

    private var isGitHubSubscriptionTabSelected: Bool {
        !filterOnlyUpdates && service.selectedSourceID == MarketSourceManager.builtinGitHubSubscriptionID
    }

    private var subscriptionHasBothAssetTypes: Bool {
        let hasApp = service.apps.contains { !$0.isGnoixPluginAsset }
        let hasPlugin = service.apps.contains { $0.isGnoixPluginAsset }
        return hasApp && hasPlugin
    }

    private var displayedApps: [IPAMarketApp] {
        if filterOnlyUpdates {
            guard isQueryActive else { return cachedUpdateApps }
            let q = trimmedSearchQuery.lowercased()
            return cachedUpdateApps.filter { app in
                PinyinSearchMatcher.matchesAny([app.title, app.detail ?? "", app.bundleID ?? "", app.sourceName], query: q)
            }
        }
        var base = service.apps
        if isGitHubSubscriptionTabSelected && subscriptionHasBothAssetTypes {
            switch subscriptionAssetFilter {
            case .all:
                break
            case .app:
                base = base.filter { !$0.isGnoixPluginAsset }
            case .plugin:
                base = base.filter { $0.isGnoixPluginAsset }
            }
        }
        if isGitHubSubscriptionTabSelected && base.count > 1 {
            switch subscriptionSortMode {
            case .defaultOrder:
                break
            case .updatableFirst:
                base = base.enumerated().sorted { lhs, rhs in
                    let lu = installStatusByAppID[lhs.element.id]?.hasUpdate ?? false
                    let ru = installStatusByAppID[rhs.element.id]?.hasUpdate ?? false
                    if lu != ru { return lu }
                    return lhs.offset < rhs.offset
                }.map(\.element)
            case .recentUpdate:
                base = base.enumerated().sorted { lhs, rhs in
                    let lt = lhs.element.updatedAt ?? 0
                    let rt = rhs.element.updatedAt ?? 0
                    if lt != rt { return lt > rt }
                    return lhs.offset < rhs.offset
                }.map(\.element)
            }
        }
        return base
    }

    private func recomputeInstallStatuses() {
        // 汇总全部已启用源（含 GitHub 订阅），确保切到任意 Tab 时顶部「可更新」提醒都不漏报跨源更新
        var aggregated: [IPAMarketApp] = []
        var seenIDs = Set<Int>()
        for src in sourceManager.sources where src.isEnabled {
            for app in sourceManager.sourceAppsMap[src.id] ?? [] where seenIDs.insert(app.id).inserted {
                aggregated.append(app)
            }
        }
        for app in service.apps where seenIDs.insert(app.id).inserted {
            aggregated.append(app)
        }
        let snapshot = MarketAppInstallHelper.computeInstallStatusSnapshot(
            for: aggregated,
            containerApps: containerManager.installedApps,
            sideloadedApps: autoSignManager.sideloadedApps,
            installedPlugins: pluginLoader.records
        )
        installStatusByAppID = snapshot.statusByAppID
        cachedUpdateApps = snapshot.updatableApps
    }


    private func triggerInstall(for app: IPAMarketApp) {
        if app.isGnoixPluginAsset {
            IPAMarketDownloadManager.shared.startDownloadAndInstall(app: app, destination: .plugin)
            return
        }
        if autoSignManager.isAdHocDirectSignMode && autoSignManager.availableSigningRoutes.count <= 1 {
            IPAMarketDownloadManager.shared.startDownloadAndInstall(app: app, destination: .springboard)
        } else {
            pendingInstallApp = app
            withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                showInstallTargetDialog = true
            }
        }
    }

    private func openInstalledPlugin(for app: IPAMarketApp) {
        if let record = MarketAppInstallHelper.matchedInstalledPlugin(for: app, pluginRecords: pluginLoader.records) {
            selectedInstalledPluginSheet = MarketInstalledPluginSheetID(id: record.id)
        } else {
            triggerInstall(for: app)
        }
    }

    private func launchSandboxApp(for app: IPAMarketApp) {
        if let containerApp = containerManager.installedApps.first(where: {
            ($0.bundleId.caseInsensitiveCompare(app.bundleID ?? "") == .orderedSame) || ($0.name == app.title)
        }) {
            GnoixContainerService.shared.launchApp(containerApp, withJIT: false)
        } else {
            pendingInstallApp = app
            withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                showInstallTargetDialog = true
            }
        }
    }
    
    private let columns = [
        GridItem(.adaptive(minimum: 330, maximum: 600), spacing: 14)
    ]
    
    var body: some View {
        NavigationStack {
            ZStack {
                // 应用列表（源切换栏随列表滚动，顶部无硬分割线，触发系统原生顶部渐进模糊）
                contentList
                    .gnoixAmbientBackground(tint: .cyan)
                
                // 自定义美化居中安装目标弹窗
                if showInstallTargetDialog, let app = pendingInstallApp {
                    CustomInstallTargetModal(
                        app: app,
                        onDismiss: {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                showInstallTargetDialog = false
                                pendingInstallApp = nil
                            }
                        },
                        onSelectTarget: { target in
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                showInstallTargetDialog = false
                            }
                            if let targetApp = pendingInstallApp {
                                IPAMarketDownloadManager.shared.startDownloadAndInstall(app: targetApp, destination: target)
                            }
                            pendingInstallApp = nil
                        }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    .zIndex(100)
                }
                
                // 首次进入免责声明高颜值卡片模态弹窗
                if showDisclaimerModal {
                    ModernDisclaimerModal(
                        title: "应用市场免责声明",
                        subtitle: "为保障您的合法权益，请在首次使用前阅读",
                        items: [
                            DisclaimerItem(
                                icon: "globe.americas.fill",
                                iconColor: .blue,
                                title: "公开开源网络索引",
                                description: "本市场应用资源由开源社区与公共网络索引驱动，平台不拥有、不开发亦不存储第三方版权内容。"
                            ),
                            DisclaimerItem(
                                icon: "scalemass.fill",
                                iconColor: .purple,
                                title: "技术研究与个人自律",
                                description: "所载应用仅供学习与技术研究，请遵守所在地区法律法规，并自行承担使用与安装风险。"
                            ),
                            DisclaimerItem(
                                icon: "checkmark.shield.fill",
                                iconColor: .green,
                                title: "正版保护与合规反馈",
                                description: "如发现侵犯版权或违规应用，可随时联系对应源站维护者或向开发者反馈下架。"
                            )
                        ],
                        agreeButtonTitle: "同意并继续使用",
                        declineButtonTitle: "不同意并退出",
                        onAgree: {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                hasAgreedDisclaimer = true
                                showDisclaimerModal = false
                            }
                        },
                        onDecline: {
                            withAnimation {
                                showDisclaimerModal = false
                            }
                            dismiss()
                        }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    .zIndex(200)
                }
            }
            .navigationTitle("商店")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // 左上角下载管理中心常驻入口（独立子视图观察下载状态，避免进度更新触发全表重绘）
                ToolbarItem(placement: .navigationBarLeading) {
                    MarketDownloadToolbarButton(showingDownloadCenter: $showingDownloadCenter)
                }

                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 12) {
                        Button {
                            showingSourcesSheet = true
                        } label: {
                            Image(systemName: "square.stack.3d.up.fill")
                                .font(.system(size: 16))
                                .foregroundColor(.accentColor)
                        }

                        Button("完成") {
                            dismiss()
                        }
                        .fontWeight(.semibold)
                    }
                }
            }
            .searchable(text: $searchQuery, prompt: "搜索应用、GitHub 仓库或粘贴链接")
            .onChange(of: searchQuery) { newValue in
                searchTask?.cancel()
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                githubSearch.cancelAndClear()
                searchTask = Task {
                    try? await Task.sleep(nanoseconds: 420_000_000)
                    if Task.isCancelled { return }
                    if !trimmed.isEmpty {
                        githubSearch.search(query: trimmed)
                    }
                    let q = trimmed.isEmpty ? nil : trimmed
                    await service.reload(sourceID: service.selectedSourceID, category: nil, query: q)
                }
            }
            .sheet(isPresented: $showingSourcesSheet) {
                MarketSourcesView()
            }
            .sheet(isPresented: $showingDownloadCenter) {
                DownloadCenterSheet()
            }
            .sheet(item: $selectedAppForDetail) { app in
                MarketAppDetailSheet(
                    app: app,
                    onInstallClick: { targetApp in
                        selectedAppForDetail = nil
                        if targetApp.isGnoixPluginAsset {
                            IPAMarketDownloadManager.shared.startDownloadAndInstall(app: targetApp, destination: .plugin)
                            return
                        }
                        if AutoSignManager.shared.isAdHocDirectSignMode && AutoSignManager.shared.availableSigningRoutes.count <= 1 {
                            IPAMarketDownloadManager.shared.startDownloadAndInstall(app: targetApp, destination: .springboard)
                        } else {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                self.pendingInstallApp = targetApp
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                                    self.showInstallTargetDialog = true
                                }
                            }
                        }
                    },
                    onOpenInstalledPlugin: { pluginID in
                        selectedAppForDetail = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            selectedInstalledPluginSheet = MarketInstalledPluginSheetID(id: pluginID)
                        }
                    }
                )
            }
            .sheet(item: $selectedGitHubRepo) { repo in
                GitHubRepoDetailSheet(repo: repo)
            }
            .sheet(isPresented: $showingGitHubSubscriptions) {
                GitHubSubscriptionsView()
            }
            .sheet(item: $selectedInstalledPluginSheet) { sheet in
                PluginDetailSheetView(
                    pluginID: sheet.id,
                    isUpdatingAll: false,
                    onUpdateSingle: { pluginID in
                        Task { @MainActor in
                            do {
                                let manifest = try await PluginUpdateService.shared.installUpdate(for: pluginID)
                                GnoixToastCenter.shared.showSuccess(
                                    "「\(manifest.name)」已更新至 v\(manifest.version)，重启 Gnoix 后生效。",
                                    title: "插件更新完成"
                                )
                            } catch {
                                GnoixToastCenter.shared.showNotice(error.localizedDescription, title: "插件更新失败", isSuccess: false)
                            }
                        }
                    },
                    onUninstall: { record in
                        do {
                            try pluginLoader.uninstallPlugin(id: record.id)
                            selectedInstalledPluginSheet = nil
                            recomputeInstallStatuses()
                            GnoixToastCenter.shared.showNotice("已卸载「\(record.name)」，重启应用后生效", title: "已卸载", isSuccess: true)
                        } catch {
                            GnoixToastCenter.shared.showNotice(error.localizedDescription, title: "卸载失败", isSuccess: false)
                        }
                    }
                )
            }
            .background(MarketDownloadAlertHost())
            .task {
                pluginLoader.refreshDiscoveredRecords()
                Task {
                    await subscriptions.refreshIfNeeded()
                }
                let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                let q = trimmed.isEmpty ? nil : searchQuery
                if !trimmed.isEmpty {
                    githubSearch.search(query: trimmed)
                } else {
                    githubSearch.cancelAndClear()
                }
                await service.reload(sourceID: service.selectedSourceID, category: nil, query: q)
                recomputeInstallStatuses()
                prefetchAppIcons(for: service.apps)
            }
            .onChange(of: service.appsListSignature) { _ in
                recomputeInstallStatuses()
                prefetchAppIcons(for: service.apps)
            }
            .onChange(of: containerManager.installedApps) { _ in
                recomputeInstallStatuses()
            }
            .onChange(of: autoSignManager.sideloadedApps) { _ in
                recomputeInstallStatuses()
            }
            .onChange(of: pluginLoader.records) { _ in
                recomputeInstallStatuses()
            }
            .onChange(of: subscriptions.subscribedApps) { _ in
                let current = service.selectedSourceID ?? "all"
                if current == "all" || current == MarketSourceManager.builtinGitHubSubscriptionID {
                    // reload 完成后若列表变化会触发 appsListSignature → recomputeInstallStatuses，避免双算
                    Task {
                        let beforeSig = service.appsListSignature
                        await service.reload(sourceID: service.selectedSourceID, query: service.currentQuery)
                        if service.appsListSignature == beforeSig {
                            recomputeInstallStatuses()
                        }
                    }
                } else {
                    recomputeInstallStatuses()
                }
            }
            .onChange(of: subscriptions.learnedMetadata) { _ in
                recomputeInstallStatuses()
            }
            .onChange(of: subscriptions.learnedAssetMetadata) { _ in
                recomputeInstallStatuses()
            }
            .onAppear {
                if !hasAgreedDisclaimer {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        showDisclaimerModal = true
                    }
                }
            }
        }
    }
    
    /// 后台静默预热首屏前 24 个商店图标到本地磁盘（降采样解码，避免一次性拉取数百张原图拖慢滑动）
    private func prefetchAppIcons(for apps: [IPAMarketApp]) {
        let urls = apps.prefix(24).compactMap { $0.fullCoverURL }
        guard !urls.isEmpty else { return }
        iconPrefetcher?.stop()
        let prefetcher = ImagePrefetcher(
            urls: urls,
            options: [
                .processor(DownsamplingImageProcessor(size: CGSize(width: 56, height: 56))),
                .scaleFactor(UIScreen.main.scale),
                .diskCacheExpiration(StorageExpiration.days(60))
            ]
        )
        iconPrefetcher = prefetcher
        prefetcher.start()
    }
    
    // MARK: - 1. 源切换选择条 (支持 全部源与各自定义 AltStore 订阅源)
    private var sourceTabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // 第一项：合并后的唯一「GitHub 订阅」胶囊（移至首位，消除重复项）
                let ghSourceID = MarketSourceManager.builtinGitHubSubscriptionID
                let isGitHubSubSelected = !filterOnlyUpdates && service.selectedSourceID == ghSourceID
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    if subscriptions.subscriptions.isEmpty || isGitHubSubSelected {
                        showingGitHubSubscriptions = true
                    } else {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) {
                            filterOnlyUpdates = false
                            service.selectedSourceID = ghSourceID
                        }
                        Task {
                            let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : searchQuery
                            await service.reload(sourceID: ghSourceID, category: nil, query: q)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: subscriptions.subscriptions.isEmpty ? "bookmark" : "bookmark.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(subscriptions.subscriptions.isEmpty ? "GitHub 订阅" : "GitHub 订阅 \(subscriptions.subscriptions.count)")
                            .font(.system(size: 12.5, weight: isGitHubSubSelected ? .semibold : .regular))
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(
                        Capsule().fill(isGitHubSubSelected ? Color.accentColor : GnoixDS.cardSurface)
                    )
                    .overlay(
                        Capsule().strokeBorder(isGitHubSubSelected ? Color.clear : GnoixDS.cardBorder, lineWidth: 0.6)
                    )
                    .foregroundColor(isGitHubSubSelected ? .white : (subscriptions.subscriptions.isEmpty ? .secondary : .primary))
                }
                .buttonStyle(GnoixPressButtonStyle())

                // 全部源
                let isAllSelected = !filterOnlyUpdates && (service.selectedSourceID == nil || service.selectedSourceID == "all")
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) {
                        filterOnlyUpdates = false
                        service.selectedSourceID = "all"
                    }
                    Task {
                        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : searchQuery
                        await service.reload(sourceID: "all", category: nil, query: q)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.grid.2x2.fill")
                            .font(.system(size: 11))
                        Text("全部源")
                            .font(.system(size: 12.5, weight: isAllSelected ? .semibold : .regular))
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(
                        Capsule().fill(isAllSelected ? Color.accentColor : GnoixDS.cardSurface)
                    )
                    .overlay(
                        Capsule().strokeBorder(isAllSelected ? Color.clear : GnoixDS.cardBorder, lineWidth: 0.6)
                    )
                    .foregroundColor(isAllSelected ? .white : .primary)
                }
                .buttonStyle(.plain)

                // 可更新筛选胶囊（聚合 IPA 与 GitHub 订阅插件可更新总数）
                if updateAvailableCount > 0 || filterOnlyUpdates {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.78)) {
                            filterOnlyUpdates.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("可更新 \(updateAvailableCount)")
                                .font(.system(size: 12.5, weight: .semibold))
                                .monospacedDigit()
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            Capsule().fill(filterOnlyUpdates ? Color.orange : Color.orange.opacity(0.12))
                        )
                        .overlay(
                            Capsule().strokeBorder(filterOnlyUpdates ? Color.clear : Color.orange.opacity(0.24), lineWidth: 0.6)
                        )
                        .foregroundColor(filterOnlyUpdates ? .white : .orange)
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                }
                
                // 各个已启用的源（GitHub 订阅源已合并并移至第一项，此处排除避免重复）
                ForEach(sourceManager.sources.filter { src in
                    guard src.isEnabled else { return false }
                    if src.type == .github || src.id == MarketSourceManager.builtinGitHubSubscriptionID {
                        return false
                    }
                    return true
                }) { src in
                    let isSelected = !filterOnlyUpdates && service.selectedSourceID == src.id
                    Button {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) {
                            filterOnlyUpdates = false
                            service.selectedSourceID = src.id
                        }
                        Task {
                            let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : searchQuery
                            await service.reload(sourceID: src.id, category: nil, query: q)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: src.isBuiltin ? "cube.box.fill" : "globe")
                                .font(.system(size: 11))
                            Text(src.name)
                                .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            Capsule().fill(isSelected ? Color.accentColor : GnoixDS.cardSurface)
                        )
                        .overlay(
                            Capsule().strokeBorder(isSelected ? Color.clear : GnoixDS.cardBorder, lineWidth: 0.6)
                        )
                        .foregroundColor(isSelected ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }
    
    // MARK: - 2. 内容列表
    @ViewBuilder
    private var updateFilterBanner: some View {
        let pluginCount = displayedApps.filter { $0.isGnoixPluginAsset }.count
        let appCount = displayedApps.count - pluginCount
        let summaryText: String = {
            if pluginCount > 0 && appCount > 0 {
                return "\(appCount) 款应用 · \(pluginCount) 个插件可更新"
            } else if pluginCount > 0 {
                return "\(pluginCount) 个插件可更新"
            } else {
                return "仅显示有更新的应用 (\(appCount))"
            }
        }()
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(.orange)
            Text(summaryText)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(.orange)
                .monospacedDigit()
            Spacer()
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                    filterOnlyUpdates = false
                }
            } label: {
                HStack(spacing: 3) {
                    Text("显示全部")
                        .font(.system(size: 12, weight: .medium))
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                }
                .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    private var githubSubscriptionBanner: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.accentColor)
                Text("已订阅 \(subscriptions.subscriptions.count) 个仓库")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .monospacedDigit()
                if let progress = subscriptions.refreshProgress, progress.total > 0 {
                    Text("检查中 \(progress.completed)/\(progress.total)")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(.accentColor.opacity(0.85))
                        .monospacedDigit()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                } else if let reset = subscriptions.rateLimitedUntil, reset > Date() {
                    Text("已限流")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                }
                Spacer()
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    Task {
                        await subscriptions.refreshAll(force: true)
                    }
                } label: {
                    if subscriptions.refreshProgress != nil {
                        ProgressView()
                            .scaleEffect(0.66)
                            .tint(.accentColor)
                            .frame(width: 26, height: 26)
                            .background(Color.accentColor.opacity(0.12), in: Circle())
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(.accentColor)
                            .frame(width: 26, height: 26)
                            .background(Color.accentColor.opacity(0.12), in: Circle())
                    }
                }
                .buttonStyle(GnoixPressButtonStyle())
                .disabled(subscriptions.refreshProgress != nil)
                .accessibilityLabel("刷新订阅仓库")

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showingGitHubSubscriptions = true
                } label: {
                    HStack(spacing: 3) {
                        Text("管理订阅")
                            .font(.system(size: 12, weight: .medium))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundColor(.accentColor)
                }
            }

            if subscriptionHasBothAssetTypes || service.apps.count > 1 {
                HStack(spacing: 6) {
                    if subscriptionHasBothAssetTypes {
                        ForEach(GitHubSubscriptionAssetFilter.allCases) { item in
                            let selected = subscriptionAssetFilter == item
                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    subscriptionAssetFilter = item
                                }
                            } label: {
                                Text(item.title)
                                    .font(.system(size: 11.5, weight: selected ? .bold : .medium))
                                    .foregroundColor(selected ? .white : .secondary)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 4)
                                    .background(
                                        Capsule().fill(selected ? (item == .plugin ? Color.indigo : Color.accentColor) : Color(UIColor.secondarySystemGroupedBackground).opacity(0.75))
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Spacer()
                    if service.apps.count > 1 {
                        Menu {
                            ForEach(GitHubSubscriptionSortMode.allCases) { mode in
                                Button {
                                    withAnimation(.easeInOut(duration: 0.16)) {
                                        subscriptionSortMode = mode
                                    }
                                } label: {
                                    Label(mode.title, systemImage: subscriptionSortMode == mode ? "checkmark" : "")
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.up.arrow.down")
                                    .font(.system(size: 10, weight: .semibold))
                                Text(subscriptionSortMode.title)
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color(UIColor.secondarySystemGroupedBackground).opacity(0.8)))
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color.accentColor.opacity(0.085))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    private var contentList: some View {
        ScrollView {
            // 使用普通 VStack 承载内部 LazyVGrid，避免双层 Lazy 容器嵌套并在任务结束收起顶部横幅时引发滚动偏移错乱
            VStack(spacing: 12) {
                sourceTabBar
                    .padding(.top, 4)

                if filterOnlyUpdates {
                    updateFilterBanner
                } else if isGitHubSubscriptionTabSelected {
                    githubSubscriptionBanner
                }

                localSourceContent

                if isQueryActive {
                    githubSearchSection
                }
            }
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            MarketDownloadBottomBanner(showingDownloadCenter: $showingDownloadCenter)
        }
        .refreshable {
            let trimmed = trimmedSearchQuery
            let q = trimmed.isEmpty ? nil : trimmed
            if !trimmed.isEmpty {
                githubSearch.search(query: trimmed, forceRefresh: true)
            }
            await service.refresh(sourceID: service.selectedSourceID, query: q)
        }
        .gnoixSoftTopScrollEdge()
    }

    // MARK: - 本地应用源内容
    @ViewBuilder
    private var localSourceContent: some View {
        if service.isLoading && service.apps.isEmpty && !isQueryActive {
            MarketAppListSkeletonView()
                .padding(.top, 4)
        } else if let error = service.errorMessage, service.apps.isEmpty && !isQueryActive {
            VStack(spacing: 12) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 38))
                    .foregroundStyle(.secondary)
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("点击重试") {
                    Task {
                        let q = trimmedSearchQuery.isEmpty ? nil : trimmedSearchQuery
                        await service.reload(sourceID: service.selectedSourceID, category: nil, query: q)
                    }
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(.accentColor)
            }
            .frame(maxWidth: .infinity, minHeight: 280)
            .padding()
        } else if !displayedApps.isEmpty {
            let isShowingAllSources = (service.selectedSourceID == nil || service.selectedSourceID == "all")
            let isAdHocDirect = autoSignManager.isAdHocDirectSignMode
            if isQueryActive {
                GnoixSectionHeader("本地源应用", subtitle: "\(displayedApps.count) 款")
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
            }
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(displayedApps) { app in
                    let rowStatus = installStatusByAppID[app.id] ?? .notInstalled
                    MarketAppRowCard(
                        app: app,
                        showSourceBadge: isShowingAllSources,
                        installStatus: rowStatus,
                        isAdHocDirectSignMode: isAdHocDirect,
                        onCardClick: {
                            selectedAppForDetail = app
                        },
                        onInstallClick: {
                            triggerInstall(for: app)
                        },
                        onLaunchSandboxApp: {
                            if app.isGnoixPluginAsset {
                                openInstalledPlugin(for: app)
                            } else {
                                launchSandboxApp(for: app)
                            }
                        }
                    )
                    .onAppear {
                        if !filterOnlyUpdates && app.id == service.apps.last?.id && service.hasMore && !service.isLoading {
                            Task {
                                await service.loadNextPage()
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)

            if !filterOnlyUpdates {
                if service.hasMore {
                    HStack(spacing: 8) {
                        ProgressView()
                            .scaleEffect(0.85)
                        Text("正在加载更多...")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 16)
                } else {
                    Text("已加载全部应用 (\(service.apps.count) 款)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, 20)
                }
            } else {
                Text("共 \(displayedApps.count) 款应用可更新")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 20)
            }
        } else if !isQueryActive {
            if filterOnlyUpdates {
                VStack(spacing: 14) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(LinearGradient(colors: [.green, .mint], startPoint: .topLeading, endPoint: .bottomTrailing))
                    Text("已安装应用与插件均已是最新版本")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.primary)
                    Text("当前源下未检测到需要更新的应用或插件。")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Button {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            filterOnlyUpdates = false
                        }
                    } label: {
                        Text("浏览全部内容")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(.accentColor)
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, minHeight: 280)
                .padding()
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 38))
                        .foregroundStyle(.secondary)
                    Text("当前源未找到相关应用或插件")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 280)
            }
        }
    }

    // MARK: - GitHub 仓库搜索区
    @ViewBuilder
    private var githubSearchSection: some View {
        VStack(spacing: 12) {
            GitHubSearchBanner(
                repoCount: githubSearch.repos.count,
                totalCount: githubSearch.totalCount,
                isSearching: githubSearch.isSearching || !githubSearch.didSearch,
                subscriptionCount: subscriptions.subscriptions.count,
                onManageSubscriptions: {
                    showingGitHubSubscriptions = true
                }
            )
            .padding(.horizontal, 16)

            if githubSearch.repos.isEmpty && (githubSearch.isSearching || !githubSearch.didSearch) {
                GitHubRepoSearchSkeletonView()
            } else {
                if let error = githubSearch.errorMessage, !error.isEmpty {
                    GitHubSearchStateCard(
                        icon: "exclamationmark.triangle.fill",
                        tint: .orange,
                        title: "GitHub 搜索未完成",
                        message: error,
                        retryTitle: "重新搜索 GitHub",
                        onRetry: {
                            let q = trimmedSearchQuery
                            guard !q.isEmpty else { return }
                            githubSearch.search(query: q, forceRefresh: true)
                        }
                    )
                }
                if githubSearch.repos.isEmpty {
                    if !githubSearch.isSearching && githubSearch.didSearch && (githubSearch.errorMessage?.isEmpty ?? true) {
                        GitHubSearchStateCard(
                            icon: "magnifyingglass",
                            tint: .secondary,
                            title: "未找到相关 GitHub 仓库",
                            message: "可以换一个关键词，或直接输入 owner/repo、粘贴 GitHub 仓库/Release 链接定位。"
                        )
                    }
                } else {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(githubSearch.repos) { repo in
                            GitHubRepoRowCard(
                                repo: repo,
                                isSubscribed: subscriptions.isSubscribed(repo),
                                isUpdating: subscriptions.isUpdating(repo),
                                onTap: {
                                    selectedGitHubRepo = repo
                                },
                                onToggleSubscribe: {
                                    handleToggleSubscription(repo)
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 2)

                    githubLoadMoreFooter
                }
            }
        }
        .padding(.top, 4)
    }

    private func handleToggleSubscription(_ repo: GitHubRepoItem) {
        let wasSubscribed = subscriptions.isSubscribed(repo)
        subscriptions.toggleSubscription(repo)
        if wasSubscribed {
            GnoixToastCenter.shared.showNotice("已取消订阅 \(repo.fullName)", title: "已取消订阅")
        } else {
            GnoixToastCenter.shared.showSuccess("已订阅 \(repo.fullName)，将自动检查最新 Release 更新", title: "订阅成功")
        }
    }

    @ViewBuilder
    private var githubLoadMoreFooter: some View {
        if let err = githubSearch.loadMoreErrorMessage, !err.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.orange)
                Text(err)
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button("重试") {
                    githubSearch.loadMore()
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.accentColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.12))
                .clipShape(Capsule())
                .buttonStyle(.plain)
            }
            .padding(12)
            .gnoixCard(radius: 14)
            .padding(.horizontal, 16)
        } else if githubSearch.canLoadMore {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                githubSearch.loadMore()
            } label: {
                HStack(spacing: 7) {
                    if githubSearch.isLoadingMore {
                        ProgressView()
                            .scaleEffect(0.72)
                        Text("正在加载更多仓库...")
                    } else {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                        Text("加载更多仓库")
                        if githubSearch.totalCount > githubSearch.repos.count {
                            Text("· 已显示 \(githubSearch.repos.count) / \(githubCompactCount(githubSearch.totalCount))")
                                .font(.system(size: 11, weight: .medium))
                                .opacity(0.72)
                        }
                    }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.accentColor)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color.accentColor.opacity(0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.16), lineWidth: 0.8)
                )
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(GnoixPressButtonStyle())
            .disabled(githubSearch.isLoadingMore)
            .padding(.horizontal, 16)
        } else if githubSearch.totalCount > 100 && githubSearch.repos.count >= 100 {
            Text("最多展示前 100 个仓库，建议输入更精确的关键词")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .padding(.vertical, 4)
        }
    }
}

// MARK: - 自定义轻量安装目标弹窗
private struct CustomInstallTargetModal: View {
    let app: IPAMarketApp
    let onDismiss: () -> Void
    let onSelectTarget: (MarketInstallDestination) -> Void
    
    var body: some View {
        InstallTargetPickerModal(
            title: app.title,
            subtitle: "选择安装方式",
            iconImage: nil,
            iconURL: app.fullCoverURL,
            appBundleID: app.bundleID,
            onDismiss: onDismiss,
            onSelectTarget: onSelectTarget
        )
    }
}

// MARK: - 隔离下载状态高频刷新的极轻量子视图

private struct MarketDownloadToolbarButton: View {
    @Binding var showingDownloadCenter: Bool
    @ObservedObject private var downloadManager = IPAMarketDownloadManager.shared

    var body: some View {
        let activeCount = downloadManager.activeTaskList.count
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            showingDownloadCenter = true
        } label: {
            ZStack {
                Image(systemName: activeCount > 0 ? "arrow.down.circle.fill" : "arrow.down.circle")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .frame(width: 26, height: 26)

                if activeCount > 0 {
                    Text(activeCount > 99 ? "99+" : "\(activeCount)")
                        .font(.system(size: 9.5, weight: .heavy))
                        .foregroundColor(.white)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(Color.accentColor)
                        .clipShape(Capsule())
                        .overlay(
                            Capsule().stroke(Color(UIColor.systemBackground), lineWidth: 1.5)
                        )
                        .offset(x: 10, y: -8)
                }
            }
            .frame(width: 38, height: 38)
            .compositingGroup()
            .contentShape(Rectangle())
        }
        .buttonStyle(NoClipNavButtonStyle())
        .accessibilityLabel("下载管理中心")
    }
}

private struct MarketDownloadBottomBanner: View {
    @Binding var showingDownloadCenter: Bool
    @ObservedObject private var downloadManager = IPAMarketDownloadManager.shared

    var body: some View {
        Group {
            if downloadManager.isAnyTaskRunning {
                Button {
                    let gen = UIImpactFeedbackGenerator(style: .medium)
                    gen.prepare()
                    gen.impactOccurred()
                    showingDownloadCenter = true
                } label: {
                    HStack(spacing: 10) {
                        ProgressView()
                            .scaleEffect(0.85)
                            .tint(.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(downloadManager.activeTaskTitle ?? "后台下载中...")
                                .font(.caption.bold())
                                .foregroundColor(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("点击查看每个下载、切换加速节点或管理任务")
                                .font(.system(size: 10))
                                .foregroundColor(.accentColor)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.accentColor.opacity(0.8))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.accentColor.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.accentColor.opacity(0.18), lineWidth: 0.5)
                    )
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .animation(.easeInOut(duration: 0.25), value: downloadManager.activeTaskTitle)
                }
                .buttonStyle(.plain)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, 8)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: downloadManager.isAnyTaskRunning)
    }
}

private struct MarketDownloadAlertHost: View {
    @ObservedObject private var downloadManager = IPAMarketDownloadManager.shared

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .alert(
                "提示",
                isPresented: $downloadManager.showAlert,
                actions: {
                    Button("好的", role: .cancel) { }
                },
                message: {
                    Text(downloadManager.alertMessage ?? "")
                }
            )
    }
}

// MARK: - 应用卡片行组件 (纯值视图，不直接订阅任何全局管理器)
private struct MarketAppRowCard: View {
    let app: IPAMarketApp
    let showSourceBadge: Bool
    let installStatus: MarketAppInstallStatus
    let isAdHocDirectSignMode: Bool
    let onCardClick: () -> Void
    let onInstallClick: () -> Void
    let onLaunchSandboxApp: () -> Void
    
    var body: some View {
        let coverURL = app.fullCoverURL
        let isPlugin = app.isGnoixPluginAsset
        let pluginToken = (app.pluginAssetStem ?? app.title)
            .lowercased()
            .replacingOccurrences(of: "plugin", with: "")
            .trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        let pluginStyle = PluginVisualMeta.style(for: pluginToken)
        HStack(spacing: 12) {
            Button(action: onCardClick) {
                HStack(spacing: 12) {
                    if isPlugin {
                        GnoixSoftIconBadge(
                            icon: pluginStyle.symbol,
                            colors: pluginStyle.colors,
                            size: 56,
                            iconSize: 22,
                            cornerRadius: 14
                        )
                    } else {
                        // 图标 (降采样解码 + 本地磁盘持久化缓存)
                        MarketAppIconView(url: coverURL, size: 56, cornerRadius: 14)
                    }
                    
                    // 详情
                    VStack(alignment: .leading, spacing: 3.5) {
                        HStack(spacing: 5) {
                            Text(app.title)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if isPlugin {
                                Text("Gnoix 插件")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundColor(.indigo)
                                    .lineLimit(1)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.indigo.opacity(0.12))
                                    .clipShape(Capsule())
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        
                        Text(app.detail?.isEmpty == false ? app.detail! : (isPlugin ? "Gnoix 运行时插件" : (app.isGame ? "热门游戏" : "精选应用")))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        
                        HStack(spacing: 5) {
                            Text(app.formattedSize)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            
                            if showSourceBadge {
                                Text("•")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                                
                                // 所属源微标（仅在全部源列表展示，切入单源后隐藏减少冗余）
                                Text(app.sourceName)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundColor(.accentColor)
                                    .lineLimit(1)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(0.10))
                                    .clipShape(Capsule())
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            
                            if case .updateAvailable(let oldVer, let newVer, _) = installStatus {
                                Text("•")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                                Text("\(IPAMarketApp.formattedVersion(oldVer) ?? oldVer) → \(IPAMarketApp.formattedVersion(newVer) ?? newVer)")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundColor(.accentColor)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            } else if let ver = app.displayVersion {
                                Text("•")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                                Text(ver)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                    }
                    
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(GnoixPressButtonStyle())
            
            // 独立下载/安装按钮子视图（仅该 66×32 区域观察下载进度，绝不牵连整行卡片重绘）
            MarketAppRowActionButton(
                app: app,
                installStatus: installStatus,
                isAdHocDirectSignMode: isAdHocDirectSignMode,
                onInstallClick: onInstallClick,
                onLaunchSandboxApp: onLaunchSandboxApp
            )
        }
        .padding(12)
        .gnoixCard(radius: GnoixDS.rowCardRadius)
    }
}

private struct MarketAppRowActionButton: View {
    let app: IPAMarketApp
    let installStatus: MarketAppInstallStatus
    let isAdHocDirectSignMode: Bool
    let onInstallClick: () -> Void
    let onLaunchSandboxApp: () -> Void

    @ObservedObject private var downloadManager = IPAMarketDownloadManager.shared

    var body: some View {
        let status = downloadManager.status(for: app.id)
        switch status {
        case .idle:
            switch installStatus {
            case .updateAvailable(_, _, let destination):
                // 有更新：一键更新！
                Button {
                    let targetDest: MarketInstallDestination = (app.isGnoixPluginAsset || destination == .plugin)
                        ? .plugin
                        : (isAdHocDirectSignMode ? .springboard : destination)
                    let owner = (targetDest == .springboard)
                        ? MarketAppInstallHelper.matchedSideloadedInstallOwner(for: app, sideloadedApps: AutoSignManager.shared.sideloadedApps)
                        : nil
                    downloadManager.startDownloadAndInstall(
                        app: app,
                        destination: targetDest,
                        targetBundleIDOverride: owner?.bundleIDOverride,
                        signingRouteOverride: owner?.route,
                        appleIDOverride: owner?.appleID,
                        isUpdate: true
                    )
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 9.5, weight: .bold))
                        Text("更新")
                            .font(.system(size: 12.5, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 66, height: 32)
                    .background(
                        app.isGnoixPluginAsset
                            ? LinearGradient(colors: [.orange, .pink], startPoint: .topLeading, endPoint: .bottomTrailing)
                            : LinearGradient(colors: [.blue, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .clipShape(Capsule())
                }
                .buttonStyle(GnoixPressButtonStyle())
                
            case .installed(_, let destination):
                // 已安装：已安装按钮 (支持在沙盒启动、管理插件或重新安装)
                Button {
                    if destination == .plugin || (!isAdHocDirectSignMode && destination == .sandbox) {
                        onLaunchSandboxApp()
                    } else {
                        onInstallClick()
                    }
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                        Text(destination == .plugin ? "管理" : "已安装")
                            .font(.system(size: 11.5, weight: .bold))
                    }
                    .foregroundStyle(destination == .plugin ? Color.indigo : .secondary)
                    .frame(width: 66, height: 32)
                    .background(destination == .plugin ? Color.indigo.opacity(0.11) : Color(UIColor.tertiarySystemFill))
                    .clipShape(Capsule())
                }
                .buttonStyle(GnoixPressButtonStyle())
                .contextMenu {
                    Button {
                        onInstallClick()
                    } label: {
                        Label("重新安装", systemImage: "arrow.clockwise")
                    }
                    if destination == .plugin {
                        Button(action: onLaunchSandboxApp) {
                            Label("管理插件", systemImage: "puzzlepiece.extension")
                        }
                    } else if !isAdHocDirectSignMode && destination == .sandbox {
                        Button(action: onLaunchSandboxApp) {
                            Label("在沙盒中启动", systemImage: "play.circle")
                        }
                    }
                }
                
            case .notInstalled:
                defaultGetButton
            }
        case .downloading(let progress, _, _, _):
            Button {
                downloadManager.pauseDownload(appId: app.id)
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.accentColor.opacity(0.15), lineWidth: 3.5)
                    Circle()
                        .trim(from: 0, to: CGFloat(max(0.05, progress)))
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 0.2), value: progress)
                    
                    VStack(spacing: 0.5) {
                        Image(systemName: "pause.fill")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(Color.accentColor)
                        Text("\(Int(progress * 100))%")
                            .font(.system(size: 8, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button(role: .destructive) {
                    downloadManager.cancelDownload(appId: app.id)
                } label: {
                    Label("取消下载", systemImage: "xmark.circle")
                }
                Button {
                    downloadManager.pauseDownload(appId: app.id)
                } label: {
                    Label("暂停下载", systemImage: "pause.circle")
                }
            }
            .padding(.horizontal, 10)
            
        case .paused(let progress, _, _):
            Button {
                downloadManager.resumeDownload(app: app)
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.orange.opacity(0.2), lineWidth: 3.5)
                    Circle()
                        .trim(from: 0, to: CGFloat(max(0.05, progress)))
                        .stroke(Color.orange, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    
                    VStack(spacing: 0.5) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.orange)
                            .offset(x: 0.5)
                        Text("继续")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(.orange)
                    }
                }
                .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button(role: .destructive) {
                    downloadManager.cancelDownload(appId: app.id)
                } label: {
                    Label("取消下载", systemImage: "xmark.circle")
                }
                Button {
                    downloadManager.resumeDownload(app: app)
                } label: {
                    Label("继续下载", systemImage: "play.circle")
                }
            }
            .padding(.horizontal, 10)
            
        case .installing:
            HStack(spacing: 4) {
                ProgressView()
                    .scaleEffect(0.65)
                    .tint(.accentColor)
                Text("安装中")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: 66, height: 32)
            .background(Color.accentColor.opacity(0.12))
            .clipShape(Capsule())
        case .installed:
            HStack(spacing: 3) {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                Text("已安装")
                    .font(.system(size: 11, weight: .bold))
            }
            .foregroundStyle(.green)
            .frame(width: 66, height: 32)
            .background(Color.green.opacity(0.12))
            .clipShape(Capsule())
        case .failed:
            Button(action: onInstallClick) {
                Text("重试")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.red)
                    .frame(width: 66, height: 32)
                    .background(Color.red.opacity(0.12))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }
    
    private var defaultGetButton: some View {
        Button(action: onInstallClick) {
            Text(app.isGnoixPluginAsset ? "安装" : "获取")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 66, height: 32)
                .background(app.isGnoixPluginAsset ? Color.indigo : Color.accentColor)
                .clipShape(Capsule())
        }
        .buttonStyle(GnoixPressButtonStyle())
    }
}

// MARK: - 本地源应用列表加载骨架屏
private struct MarketAppListSkeletonView: View {
    @State private var pulsing = false

    var body: some View {
        VStack(spacing: 12) {
            ForEach(0..<5, id: \.self) { _ in
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(GnoixDS.elevatedFill)
                        .frame(width: 56, height: 56)
                    VStack(alignment: .leading, spacing: 7) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(GnoixDS.elevatedFill)
                            .frame(width: 140, height: 12)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(GnoixDS.elevatedFill)
                            .frame(height: 10)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(GnoixDS.elevatedFill)
                            .frame(width: 112, height: 9)
                    }
                    Spacer(minLength: 4)
                    Capsule()
                        .fill(GnoixDS.elevatedFill)
                        .frame(width: 66, height: 32)
                }
                .padding(12)
                .gnoixCard(radius: GnoixDS.rowCardRadius)
            }
        }
        .padding(.horizontal, 16)
        .opacity(pulsing ? 0.45 : 1.0)
        .animation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true), value: pulsing)
        .onAppear { pulsing = true }
    }
}

// MARK: - 应用详情 Sheet (App Store Hero 布局 · 与 GitHub 仓库详情统一视觉语言)
private struct MarketAppDetailSheet: View {
    let app: IPAMarketApp
    let onInstallClick: (IPAMarketApp) -> Void
    var onOpenInstalledPlugin: ((String) -> Void)? = nil
    
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @ObservedObject private var downloadManager = IPAMarketDownloadManager.shared
    @ObservedObject private var containerManager = GnoixContainerManager.shared
    @ObservedObject private var autoSignManager = AutoSignManager.shared
    @ObservedObject private var pluginLoader = ModulePluginLoader.shared

    @State private var isDescriptionExpanded: Bool = false
    @State private var isReleaseNotesExpanded: Bool = false

    private var currentInstallStatus: MarketAppInstallStatus {
        MarketAppInstallHelper.checkInstallStatus(
            for: app,
            containerApps: containerManager.installedApps,
            sideloadedApps: autoSignManager.sideloadedApps,
            installedPlugins: pluginLoader.records
        )
    }
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    heroCard

                    // 应用简介 / GitHub 项目简介与发布说明（支持超长文本折叠展开）
                    if app.isGitHubSearchResult {
                        if let desc = app.githubRepoDescription, !desc.isEmpty {
                            detailParagraphCard(title: "项目简介", text: desc, isExpanded: $isDescriptionExpanded)
                        }
                        if let notes = app.githubReleaseNotes, !notes.isEmpty {
                            detailParagraphCard(title: "发布说明", text: notes, isExpanded: $isReleaseNotesExpanded)
                        } else if (app.githubRepoDescription ?? "").isEmpty {
                            detailParagraphCard(
                                title: "应用简介",
                                text: app.detail?.isEmpty == false ? app.detail! : "暂无详细介绍。",
                                isExpanded: $isDescriptionExpanded
                            )
                        }
                    } else {
                        detailParagraphCard(
                            title: "应用简介",
                            text: app.detail?.isEmpty == false ? app.detail! : "暂无详细介绍。",
                            isExpanded: $isDescriptionExpanded
                        )
                    }
                    
                    // 规格信息卡片
                    specsInfoCard

                    // 来源与下载链接快捷操作
                    if app.githubRepoFullName != nil || app.githubReleaseURLString != nil || (app.rawDownloadURLString?.isEmpty == false) {
                        HStack(spacing: 10) {
                            if let repo = app.githubRepoFullName,
                               let url = URL(string: "https://github.com/\(repo)") {
                                detailLinkButton(title: "仓库主页", icon: "link") {
                                    openURL(url)
                                }
                            }
                            if let releaseStr = app.githubReleaseURLString,
                               let url = URL(string: releaseStr),
                               let scheme = url.scheme?.lowercased(),
                               scheme == "https" || scheme == "http" {
                                detailLinkButton(title: "Release 页面", icon: "safari") {
                                    openURL(url)
                                }
                            }
                            if let raw = app.rawDownloadURLString, !raw.isEmpty {
                                detailLinkButton(title: "复制直链", icon: "doc.on.doc") {
                                    UIPasteboard.general.string = raw
                                    GnoixToastCenter.shared.showSuccess("下载直链已复制到剪贴板", title: "已复制")
                                }
                            }
                        }
                    }
                    
                    Spacer(minLength: 24)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
            }
            .gnoixAmbientBackground(tint: .cyan)
            .navigationTitle("应用详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .presentationDragIndicator(.visible)
    }

    private var heroCard: some View {
        let installStatus = currentInstallStatus
        let tintWash: Color? = {
            if case .updateAvailable = installStatus { return .blue }
            if case .installed = installStatus { return .green }
            return nil
        }()

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                MarketAppIconView(url: app.fullCoverURL, size: 76, cornerRadius: 18)

                VStack(alignment: .leading, spacing: 6) {
                    Text(app.title)
                        .font(.title3.bold())
                        .foregroundColor(.primary)
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        Text(app.sourceName)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(.accentColor)
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Color.accentColor.opacity(0.12))
                            .clipShape(Capsule())

                        Text(app.categoryName)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }

                    if case .updateAvailable = installStatus {
                        Text("发现新版本可更新")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(.orange)
                    } else if case .installed = installStatus {
                        Text("已安装在设备中")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(.green)
                    }
                }
                Spacer(minLength: 0)
            }

            Divider().opacity(0.65)

            HStack(spacing: 0) {
                heroStatItem(icon: "internaldrive.fill", tint: .blue, value: app.formattedSize, label: "大小")
                Divider().frame(height: 26)
                heroStatItem(icon: "tag.fill", tint: .accentColor, value: app.displayVersion ?? "未知", label: "版本")
                Divider().frame(height: 26)
                heroStatItem(icon: "calendar", tint: .orange, value: app.formattedDate, label: "更新日期")
            }

            detailActionButton
        }
        .padding(16)
        .gnoixCard(radius: 18, tintWash: tintWash)
    }

    private func heroStatItem(icon: String, tint: Color, value: String, label: String) -> some View {
        VStack(spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tint)
                Text(value)
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var specsInfoCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("规格与来源信息")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.primary)

            HStack {
                Text("应用来源")
                    .foregroundColor(.secondary)
                Spacer()
                Text(app.sourceName)
                    .fontWeight(.medium)
                    .foregroundColor(.accentColor)
                    .lineLimit(1)
            }
            .font(.subheadline)

            if let repo = app.githubRepoFullName, !repo.isEmpty {
                Divider().opacity(0.65)
                HStack(spacing: 8) {
                    Text("GitHub 仓库")
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(repo)
                        .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.subheadline)
            }

            if let stars = app.githubStars, stars > 0 {
                Divider().opacity(0.65)
                HStack {
                    Text("Star 收藏")
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("★ \(stars.formatted())")
                        .fontWeight(.medium)
                        .foregroundColor(.orange)
                }
                .font(.subheadline)
            }

            if let asset = app.githubAssetName, !asset.isEmpty {
                Divider().opacity(0.65)
                HStack(spacing: 8) {
                    Text("资产文件")
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(asset)
                        .font(.system(size: 12.5, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.subheadline)
            }

            if let bundleID = app.bundleID, !bundleID.isEmpty {
                Divider().opacity(0.65)
                Button {
                    UIPasteboard.general.string = bundleID
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    GnoixToastCenter.shared.showSuccess("Bundle ID 已复制到剪贴板", title: "已复制")
                } label: {
                    HStack(spacing: 8) {
                        Text("Bundle ID")
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(bundleID)
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    .font(.subheadline)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .gnoixCard(radius: 16)
    }

    private func detailParagraphCard(title: String, text: String, isExpanded: Binding<Bool>) -> some View {
        let shouldCollapse = text.count > 140 || text.components(separatedBy: "\n").count > 5
        return VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.primary)

            Text(text)
                .font(.system(size: 14))
                .foregroundColor(.secondary)
                .lineSpacing(3.5)
                .lineLimit((shouldCollapse && !isExpanded.wrappedValue) ? 6 : nil)
                .frame(maxWidth: .infinity, alignment: .leading)

            if shouldCollapse {
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        isExpanded.wrappedValue.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(isExpanded.wrappedValue ? "收起" : "展开全部")
                        Image(systemName: isExpanded.wrappedValue ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.accentColor)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
        .padding(16)
        .gnoixCard(radius: 16)
    }

    private func detailLinkButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .foregroundColor(.accentColor)
            .gnoixCard(radius: 12)
        }
        .buttonStyle(GnoixPressButtonStyle())
    }
    
    @ViewBuilder
    private var detailActionButton: some View {
        let status = downloadManager.status(for: app.id)
        switch status {
        case .idle:
            let installStatus = currentInstallStatus
            switch installStatus {
            case .updateAvailable(let installedVer, let latestVer, let destination):
                Button {
                    dismiss()
                    let targetDest: MarketInstallDestination = (app.isGnoixPluginAsset || destination == .plugin)
                        ? .plugin
                        : (autoSignManager.isAdHocDirectSignMode ? .springboard : destination)
                    let owner = (targetDest == .springboard)
                        ? MarketAppInstallHelper.matchedSideloadedInstallOwner(for: app, sideloadedApps: autoSignManager.sideloadedApps)
                        : nil
                    downloadManager.startDownloadAndInstall(
                        app: app,
                        destination: targetDest,
                        targetBundleIDOverride: owner?.bundleIDOverride,
                        signingRouteOverride: owner?.route,
                        appleIDOverride: owner?.appleID,
                        isUpdate: true
                    )
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 14.5, weight: .bold))
                        Text("一键更新至 \(IPAMarketApp.formattedVersion(latestVer) ?? latestVer)（当前 \(IPAMarketApp.formattedVersion(installedVer) ?? installedVer)）")
                            .font(.system(size: 14.5, weight: .bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.78)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(
                        app.isGnoixPluginAsset
                            ? LinearGradient(colors: [.orange, .pink], startPoint: .leading, endPoint: .trailing)
                            : LinearGradient(colors: [.blue, .cyan], startPoint: .leading, endPoint: .trailing)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .buttonStyle(GnoixPressButtonStyle())
            case .installed(let version, let destination):
                HStack(spacing: 10) {
                    if destination == .plugin,
                       let record = MarketAppInstallHelper.matchedInstalledPlugin(for: app, pluginRecords: pluginLoader.records),
                       let onOpenInstalledPlugin {
                        Button {
                            onOpenInstalledPlugin(record.id)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "puzzlepiece.extension.fill")
                                Text("管理插件")
                            }
                            .font(.system(size: 14.5, weight: .bold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(Color.indigo)
                            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                        }
                        .buttonStyle(GnoixPressButtonStyle())
                    } else if !autoSignManager.isAdHocDirectSignMode && destination == .sandbox, let containerApp = containerManager.installedApps.first(where: {
                        ($0.bundleId.caseInsensitiveCompare(app.bundleID ?? "") == .orderedSame) || ($0.name == app.title)
                    }) {
                        Button {
                            dismiss()
                            GnoixContainerService.shared.launchApp(containerApp, withJIT: false)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "play.circle.fill")
                                Text("启动应用")
                            }
                            .font(.system(size: 14.5, weight: .bold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(Color.accentColor)
                            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                        }
                        .buttonStyle(GnoixPressButtonStyle())
                    }
                    
                    Button {
                        onInstallClick(app)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.clockwise")
                            Text("重装 (\(IPAMarketApp.formattedVersion(version) ?? version))")
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.primary)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(GnoixDS.elevatedFill)
                        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                }
            case .notInstalled:
                Button {
                    onInstallClick(app)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: app.isGnoixPluginAsset ? "puzzlepiece.extension.fill" : "arrow.down.circle.fill")
                        Text(app.isGnoixPluginAsset ? "获取并安装插件" : "获取应用")
                    }
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(app.isGnoixPluginAsset ? Color.indigo : Color.accentColor)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .buttonStyle(GnoixPressButtonStyle())
            }
        case .downloading(let progress, _, _, _):
            Button {
                downloadManager.pauseDownload(appId: app.id)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "pause.fill")
                    Text("暂停下载 (\(Int(progress * 100))%)")
                        .monospacedDigit()
                }
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(Color.accentColor)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            }
            .buttonStyle(GnoixPressButtonStyle())
        case .paused(let progress, _, _):
            Button {
                downloadManager.resumeDownload(app: app)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "play.fill")
                    Text("继续下载 (已暂停 \(Int(progress * 100))%)")
                        .monospacedDigit()
                }
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(Color.orange.gradient)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            }
            .buttonStyle(GnoixPressButtonStyle())
        case .installing:
            HStack(spacing: 8) {
                ProgressView().tint(.white)
                Text("正在安装...")
            }
            .font(.system(size: 15, weight: .bold))
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(Color.accentColor.opacity(0.75))
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        case .installed:
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                Text("已安装")
            }
            .font(.system(size: 15, weight: .bold))
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(Color.green.gradient)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        case .failed:
            Button {
                onInstallClick(app)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.clockwise")
                    Text("重试下载")
                }
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(Color.red.gradient)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            }
            .buttonStyle(GnoixPressButtonStyle())
        }
    }
}

/// 避免导航栏图标与角标在按压时被系统容器裁剪的专用按钮样式
private struct NoClipNavButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1.0)
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .animation(.easeInOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 商店应用统一图标视图 (降采样解码 + 后台异步解码 + 本地磁盘持久化长效缓存)
struct MarketAppIconView: View {
    let url: URL?
    let size: CGFloat
    let cornerRadius: CGFloat
    
    init(url: URL?, size: CGFloat = 56, cornerRadius: CGFloat? = nil) {
        self.url = url
        self.size = size
        self.cornerRadius = cornerRadius ?? (size * 0.23)
    }
    
    var body: some View {
        KFImage(url)
            .setProcessor(DownsamplingImageProcessor(size: CGSize(width: size, height: size)))
            .scaleFactor(UIScreen.main.scale)
            .backgroundDecode()
            .cacheOriginalImage()
            .diskCacheExpiration(StorageExpiration.days(60))
            .cancelOnDisappear(true)
            .fade(duration: 0.16)
            .placeholder {
                ZStack {
                    Color(.secondarySystemBackground)
                    Image(systemName: "app.fill")
                        .font(.system(size: size * 0.38))
                        .foregroundStyle(Color.secondary.opacity(0.35))
                }
            }
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(Color(.separator).opacity(0.25), lineWidth: 0.5)
            )
    }
}
