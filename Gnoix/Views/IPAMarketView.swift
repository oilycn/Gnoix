import SwiftUI
import GnoixPluginKit
import Kingfisher

/// 精选 IPA 应用市场视图 (纯 AltStore / SideStore 标准多源架构)
struct IPAMarketView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var downloadManager = IPAMarketDownloadManager.shared
    @ObservedObject private var service = IPAMarketService.shared
    @ObservedObject private var sourceManager = MarketSourceManager.shared
    @ObservedObject private var containerManager = GnoixContainerManager.shared
    @ObservedObject private var autoSignManager = AutoSignManager.shared
    
    @State private var filterOnlyUpdates: Bool = false
    @State private var searchQuery: String = ""
    @State private var searchTask: Task<Void, Never>? = nil
    
    // 详情 Sheet
    @State private var selectedAppForDetail: IPAMarketApp? = nil
    
    // 首次进入免责声明确认
    @AppStorage("kHasAgreedIPAMarketDisclaimer") private var hasAgreedDisclaimer: Bool = false
    @State private var showDisclaimerModal: Bool = false
    
    // 自定义轻量居中安装弹窗
    @State private var pendingInstallApp: IPAMarketApp? = nil
    @State private var showInstallTargetDialog: Bool = false
    
    // 源管理 Sheet 与 下载管理中心 Sheet
    @State private var showingSourcesSheet: Bool = false
    @State private var showingDownloadCenter: Bool = false
    
    // 图标后台预热任务持有
    @State private var iconPrefetcher: ImagePrefetcher? = nil
    
    private var updateAvailableApps: [IPAMarketApp] {
        MarketAppInstallHelper.filterAppsWithUpdate(
            from: service.apps,
            containerApps: containerManager.installedApps,
            sideloadedApps: autoSignManager.sideloadedApps
        )
    }
    
    private var updateAvailableCount: Int {
        updateAvailableApps.count
    }
    
    private var displayedApps: [IPAMarketApp] {
        if filterOnlyUpdates {
            return updateAvailableApps
        }
        return service.apps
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
                                downloadManager.startDownloadAndInstall(app: targetApp, destination: target)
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
                // 左上角下载管理中心常驻入口（有活跃/暂停任务时右上角提示数量）
                ToolbarItem(placement: .navigationBarLeading) {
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
            .searchable(text: $searchQuery, prompt: "在所有源中搜索应用、游戏或工具...")
            .onChange(of: searchQuery) { newValue in
                searchTask?.cancel()
                searchTask = Task {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    if !Task.isCancelled {
                        let q = newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : newValue
                        await service.reload(sourceID: service.selectedSourceID, category: nil, query: q)
                    }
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
                        if AutoSignManager.shared.isAdHocDirectSignMode && AutoSignManager.shared.availableSigningRoutes.count <= 1 {
                            downloadManager.startDownloadAndInstall(app: targetApp, destination: .springboard)
                        } else {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                self.pendingInstallApp = targetApp
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                                    self.showInstallTargetDialog = true
                                }
                            }
                        }
                    }
                )
            }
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
            .task {
                let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : searchQuery
                await service.loadInitial(sourceID: service.selectedSourceID, category: nil, query: q)
                prefetchAppIcons(for: service.apps)
            }
            .onChange(of: service.apps) { newApps in
                prefetchAppIcons(for: newApps)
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
    
    /// 后台静默预热并持久化缓存商店图标到本地磁盘
    private func prefetchAppIcons(for apps: [IPAMarketApp]) {
        let urls = apps.compactMap { $0.fullCoverURL }
        guard !urls.isEmpty else { return }
        iconPrefetcher?.stop()
        let prefetcher = ImagePrefetcher(
            urls: urls,
            options: [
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

                // 可更新筛选胶囊（有可更新应用或当前正在筛选时清晰呈现）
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
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(
                            Capsule().fill(filterOnlyUpdates ? Color.accentColor : Color.accentColor.opacity(0.12))
                        )
                        .foregroundColor(filterOnlyUpdates ? .white : .accentColor)
                    }
                    .buttonStyle(.plain)
                }
                
                // 各个已启用的源
                ForEach(sourceManager.sources.filter { $0.isEnabled }) { src in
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
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(.accentColor)
            Text("仅显示有更新的应用 (\(displayedApps.count))")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(.accentColor)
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
        .background(Color.accentColor.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    @ViewBuilder
    private var downloadBanner: some View {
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
    }

    private var contentList: some View {
        ScrollView {
            // 使用普通 VStack 承载内部 LazyVGrid，避免双层 Lazy 容器嵌套并在任务结束收起顶部横幅时引发滚动偏移错乱
            VStack(spacing: 12) {
                sourceTabBar
                    .padding(.top, 4)

                if filterOnlyUpdates {
                    updateFilterBanner
                }

                if service.isLoading && service.apps.isEmpty {
                    VStack(spacing: 14) {
                        ProgressView()
                            .scaleEffect(1.2)
                        Text("正在载入应用源资源...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 280)
                } else if let error = service.errorMessage, service.apps.isEmpty {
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
                                let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : searchQuery
                                await service.reload(sourceID: service.selectedSourceID, category: nil, query: q)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .tint(.accentColor)
                    }
                    .frame(maxWidth: .infinity, minHeight: 280)
                    .padding()
                } else if displayedApps.isEmpty {
                    if filterOnlyUpdates {
                        VStack(spacing: 14) {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.system(size: 44))
                                .foregroundStyle(LinearGradient(colors: [.green, .mint], startPoint: .topLeading, endPoint: .bottomTrailing))
                            Text("已安装应用均已是最新版本")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundColor(.primary)
                            Text("当前源下未检测到需要更新的应用。")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                            Button {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                    filterOnlyUpdates = false
                                }
                            } label: {
                                Text("浏览全部应用")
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
                            Text("当前源未找到相关应用")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 280)
                    }
                } else {
                    let isShowingAllSources = (service.selectedSourceID == nil || service.selectedSourceID == "all")
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(displayedApps) { app in
                            MarketAppRowCard(
                                app: app,
                                showSourceBadge: isShowingAllSources,
                                onCardClick: {
                                    selectedAppForDetail = app
                                },
                                onInstallClick: {
                                    if AutoSignManager.shared.isAdHocDirectSignMode && AutoSignManager.shared.availableSigningRoutes.count <= 1 {
                                        downloadManager.startDownloadAndInstall(app: app, destination: .springboard)
                                    } else {
                                        pendingInstallApp = app
                                        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                                            showInstallTargetDialog = true
                                        }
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
                }
            }
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Group {
                if downloadManager.isAnyTaskRunning {
                    downloadBanner
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.bottom, 8)
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: downloadManager.isAnyTaskRunning)
        }
        .refreshable {
            let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : searchQuery
            await service.refresh(sourceID: service.selectedSourceID, query: q)
        }
        .gnoixSoftTopScrollEdge()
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
            onDismiss: onDismiss,
            onSelectTarget: onSelectTarget
        )
    }
}

// MARK: - 应用卡片行组件 (展示来源角标)
private struct MarketAppRowCard: View {
    let app: IPAMarketApp
    let showSourceBadge: Bool
    let onCardClick: () -> Void
    let onInstallClick: () -> Void
    
    @ObservedObject private var downloadManager = IPAMarketDownloadManager.shared
    @ObservedObject private var containerManager = GnoixContainerManager.shared
    @ObservedObject private var autoSignManager = AutoSignManager.shared
    
    var body: some View {
        HStack(spacing: 12) {
            Button(action: onCardClick) {
                HStack(spacing: 12) {
                    // 图标 (本地磁盘持久化缓存 + 占位图)
                    MarketAppIconView(url: app.fullCoverURL, size: 56, cornerRadius: 13)
                    
                    // 详情
                    VStack(alignment: .leading, spacing: 3) {
                        Text(app.title)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        
                        Text(app.detail?.isEmpty == false ? app.detail! : (app.isGame ? "热门游戏" : "精选应用"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        
                        HStack(spacing: 5) {
                            Text(app.formattedSize)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                            
                            if showSourceBadge {
                                Text("•")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                                
                                // 所属源微标（仅在全部源列表展示，切入单源后隐藏减少冗余）
                                Text(app.sourceName)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundColor(.accentColor)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(0.10))
                                    .clipShape(Capsule())
                            }
                            
                            if let ver = app.version, !ver.isEmpty {
                                Text("•")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                                Text("v\(ver)")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            
            // 独立安装操作区（与外层详情点击彻底分离，消除嵌套 Button 手势冲突）
            installActionArea
        }
        .padding(12)
        .gnoixCard(radius: GnoixDS.rowCardRadius)
    }
    
    @ViewBuilder
    private var installActionArea: some View {
        let status = downloadManager.status(for: app.id)
        switch status {
        case .idle:
            let installStatus = MarketAppInstallHelper.checkInstallStatus(
                for: app,
                containerApps: containerManager.installedApps,
                sideloadedApps: autoSignManager.sideloadedApps
            )
            switch installStatus {
            case .updateAvailable(_, _, let destination):
                // 有更新：一键更新！
                Button {
                    let targetDest = autoSignManager.isAdHocDirectSignMode ? .springboard : destination
                    let borrowedID = (targetDest == .springboard)
                        ? MarketAppInstallHelper.matchedSideloadedBundleID(for: app, sideloadedApps: autoSignManager.sideloadedApps)
                        : nil
                    downloadManager.startDownloadAndInstall(app: app, destination: targetDest, targetBundleIDOverride: borrowedID)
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
                        LinearGradient(colors: [.blue, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .clipShape(Capsule())
                    .shadow(color: .blue.opacity(0.3), radius: 3, x: 0, y: 1.5)
                }
                .buttonStyle(.plain)
                
            case .installed(_, let destination):
                // 已安装：已安装按钮 (支持在沙盒启动或重新安装)
                Button {
                    if !autoSignManager.isAdHocDirectSignMode && destination == .sandbox, let containerApp = containerManager.installedApps.first(where: {
                        ($0.bundleId.caseInsensitiveCompare(app.bundleID ?? "") == .orderedSame) || ($0.name == app.title)
                    }) {
                        GnoixContainerService.shared.launchApp(containerApp, withJIT: false)
                    } else {
                        onInstallClick()
                    }
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                        Text("已安装")
                            .font(.system(size: 11.5, weight: .bold))
                    }
                    .foregroundStyle(.secondary)
                    .frame(width: 66, height: 32)
                    .background(Color(UIColor.tertiarySystemFill))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button {
                        onInstallClick()
                    } label: {
                        Label("重新安装", systemImage: "arrow.clockwise")
                    }
                    if !autoSignManager.isAdHocDirectSignMode && destination == .sandbox, let containerApp = containerManager.installedApps.first(where: {
                        ($0.bundleId.caseInsensitiveCompare(app.bundleID ?? "") == .orderedSame) || ($0.name == app.title)
                    }) {
                        Button {
                            GnoixContainerService.shared.launchApp(containerApp, withJIT: false)
                        } label: {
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
            Text("获取")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 66, height: 32)
                .background(Color.accentColor)
                .clipShape(Capsule())
                .shadow(color: Color.accentColor.opacity(0.22), radius: 3, x: 0, y: 1.5)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 应用详情 Sheet
private struct MarketAppDetailSheet: View {
    let app: IPAMarketApp
    let onInstallClick: (IPAMarketApp) -> Void
    
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var downloadManager = IPAMarketDownloadManager.shared
    @ObservedObject private var containerManager = GnoixContainerManager.shared
    @ObservedObject private var autoSignManager = AutoSignManager.shared
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    // 头部卡片
                    HStack(spacing: 16) {
                        MarketAppIconView(url: app.fullCoverURL, size: 76, cornerRadius: 18)
                        
                        VStack(alignment: .leading, spacing: 5) {
                            Text(app.title)
                                .font(.title3.bold())
                                .foregroundColor(.primary)
                            
                            HStack(spacing: 6) {
                                Text(app.sourceName)
                                    .font(.caption.bold())
                                    .foregroundColor(.accentColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.12))
                                    .clipShape(Capsule())
                                
                                Text(app.categoryName)
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            }
                            
                            HStack(spacing: 8) {
                                if let ver = app.version, !ver.isEmpty {
                                    Text("v\(ver)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text("•")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                                Text(app.formattedSize)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        
                        Spacer()
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    
                    // 获取/安装/暂停/继续主操作按钮
                    detailActionButton
                        .padding(.horizontal, 20)
                    
                    Divider()
                        .padding(.horizontal, 20)
                    
                    // 应用简介
                    VStack(alignment: .leading, spacing: 8) {
                        Text("应用简介")
                            .font(.headline)
                            .foregroundColor(.primary)
                        
                        Text(app.detail?.isEmpty == false ? app.detail! : "暂无详细介绍。")
                            .font(.body)
                            .foregroundColor(.secondary)
                            .lineSpacing(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 20)
                    
                    // 规格信息
                    VStack(alignment: .leading, spacing: 10) {
                        Text("信息")
                            .font(.headline)
                            .foregroundColor(.primary)
                        
                        HStack {
                            Text("应用来源")
                                .foregroundColor(.secondary)
                            Spacer()
                            Text(app.sourceName)
                                .fontWeight(.medium)
                                .foregroundColor(.accentColor)
                        }
                        .font(.subheadline)
                        
                        if let bundleID = app.bundleID, !bundleID.isEmpty {
                            Divider()
                            HStack {
                                Text("Bundle ID")
                                    .foregroundColor(.secondary)
                                Spacer()
                                Text(bundleID)
                                    .font(.system(size: 13, design: .monospaced))
                            }
                            .font(.subheadline)
                        }
                        
                        Divider()
                        
                        HStack {
                            Text("文件大小")
                                .foregroundColor(.secondary)
                            Spacer()
                            Text(app.formattedSize)
                                .fontWeight(.medium)
                        }
                        .font(.subheadline)
                        
                        Divider()
                        
                        HStack {
                            Text("分类")
                                .foregroundColor(.secondary)
                            Spacer()
                            Text(app.categoryName)
                                .fontWeight(.medium)
                        }
                        .font(.subheadline)
                        
                        if let ver = app.version, !ver.isEmpty {
                            Divider()
                            HStack {
                                Text("版本号")
                                    .foregroundColor(.secondary)
                                Spacer()
                                Text(ver)
                                    .fontWeight(.medium)
                            }
                            .font(.subheadline)
                        }
                        
                        Divider()
                        
                        HStack {
                            Text("更新时间")
                                .foregroundColor(.secondary)
                            Spacer()
                            Text(app.formattedDate)
                                .fontWeight(.medium)
                        }
                        .font(.subheadline)
                    }
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(.horizontal, 20)
                    
                    Spacer(minLength: 30)
                }
                .padding(.top, 10)
            }
            .navigationTitle("应用详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
        }
    }
    
    @ViewBuilder
    private var detailActionButton: some View {
        let status = downloadManager.status(for: app.id)
        switch status {
        case .idle:
            let installStatus = MarketAppInstallHelper.checkInstallStatus(
                for: app,
                containerApps: containerManager.installedApps,
                sideloadedApps: autoSignManager.sideloadedApps
            )
            switch installStatus {
            case .updateAvailable(let installedVer, let latestVer, let destination):
                Button {
                    dismiss()
                    let targetDest = autoSignManager.isAdHocDirectSignMode ? .springboard : destination
                    let borrowedID = (targetDest == .springboard)
                        ? MarketAppInstallHelper.matchedSideloadedBundleID(for: app, sideloadedApps: autoSignManager.sideloadedApps)
                        : nil
                    downloadManager.startDownloadAndInstall(app: app, destination: targetDest, targetBundleIDOverride: borrowedID)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 16, weight: .bold))
                        Text("一键更新至 v\(latestVer) (当前已装 v\(installedVer))")
                            .font(.system(size: 15.5, weight: .bold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(LinearGradient(colors: [.blue, .teal], startPoint: .leading, endPoint: .trailing))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .shadow(color: .blue.opacity(0.35), radius: 6, x: 0, y: 3)
                }
            case .installed(let version, let destination):
                HStack(spacing: 12) {
                    if !autoSignManager.isAdHocDirectSignMode && destination == .sandbox, let containerApp = containerManager.installedApps.first(where: {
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
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(Color.accentColor)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }
                    
                    Button {
                        onInstallClick(app)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.clockwise")
                            Text("重新安装 (v\(version))")
                        }
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(Color(UIColor.tertiarySystemFill))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
            case .notInstalled:
                Button {
                    onInstallClick(app)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill")
                        Text("获取应用")
                    }
                    .font(.headline)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(Color.accentColor)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .shadow(color: Color.accentColor.opacity(0.25), radius: 6, x: 0, y: 3)
                }
            }
        case .downloading(let progress, _, _, _):
            Button {
                downloadManager.pauseDownload(appId: app.id)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "pause.fill")
                    Text("暂停下载 (\(Int(progress * 100))%)")
                }
                .font(.headline)
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(Color.accentColor)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        case .paused(let progress, _, _):
            Button {
                downloadManager.resumeDownload(app: app)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "play.fill")
                    Text("继续下载 (已暂停 \(Int(progress * 100))%)")
                }
                .font(.headline)
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(Color.orange.gradient)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        case .installing:
            HStack(spacing: 8) {
                ProgressView().tint(.white)
                Text("正在安装...")
            }
            .font(.headline)
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(Color.accentColor.opacity(0.75))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        case .installed:
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                Text("已安装")
            }
            .font(.headline)
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(Color.green.gradient)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        case .failed:
            Button {
                onInstallClick(app)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.clockwise")
                    Text("重试下载")
                }
                .font(.headline)
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(Color.red.gradient)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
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

/// 商店应用统一图标视图 (基于 Kingfisher 本地磁盘持久化长效缓存)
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
            .cacheOriginalImage()
            .diskCacheExpiration(StorageExpiration.days(60))
            .fade(duration: 0.18)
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
            .shadow(color: Color.black.opacity(0.04), radius: 3, x: 0, y: 1)
    }
}
