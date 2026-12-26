import SwiftUI
import GnoixPluginKit
import UIKit
import Kingfisher
import Combine

struct ContentView: View {
    @EnvironmentObject var themeManager: ThemeManager
    @EnvironmentObject var preferencesManager: UserPreferencesManager
    @State private var selectedTab: AppLaunchPage
    @State private var hasCustomPages: Bool
    @State private var currentCustomPageName = "自定义"
    /// 已懒加载过的模块 id 集合（替代原先 hasLoadedBookshelf / hasLoadedMusic）
    @State private var loadedModuleIDs: Set<String>
    /// 上一个被激活的模块（用于派发 moduleDidDeactivate）
    @State private var lastActivatedModuleID: String = ""

    @State private var hasLoadedSettings: Bool
    @State private var hasLoadedContainer: Bool
    @State private var hasLoadedCustomPage: Bool
    @ObservedObject private var updateService = AppUpdateService.shared
    @ObservedObject private var autoSignManager = AutoSignManager.shared
    @ObservedObject private var languageManager = LanguageManager.shared
    @State private var hasCheckedUpdateOnLaunch: Bool = false
    @State private var hasCheckedPluginUpdateOnLaunch: Bool = false
    @State private var hasShownMinimuxerPluginPrompt: Bool = false
    @State private var showingMinimuxerPluginPrompt: Bool = false
    @State private var showingMinimuxerPluginResult: Bool = false
    @State private var minimuxerPluginResultMessage: String = ""
    @ObservedObject private var minimuxerInstaller = MinimuxerPluginInstaller.shared
    @State private var hasAppliedInitialLaunchTab: Bool = false
    @State private var showingMigrationImportPrompt: Bool = false
    @State private var detectedMigrationBackupURL: URL?
    @State private var migrationImportResult: String?
    @State private var isCustomWebFullscreen: Bool = false
    @State private var isTabBarAutoHidden: Bool = false
    @State private var customWebAutoHideTimer: Timer? = nil
    @State private var hasActiveMusicTrack: Bool = false
    /// 第一个圆形软件图标文件夹弹窗开关
    @State private var showingPluginFolder: Bool = false
    /// 文件夹内当前正在展示的插件页（选中后直接替代第 1 个 Tab 的内容，效果与底部导航栏一致）
    @State private var activeFolderPage: AppLaunchPage? = nil
    /// 防止 UIKit 拦截与 SwiftUI Binding 在同一帧重复触发导致瞬间开关抵消
    @State private var lastFolderTabTapTime: TimeInterval = 0
    @State private var widgetShowingProxyVPN: Bool = false

    private func handleCustomWebInteraction() {
        if isTabBarAutoHidden {
            withAnimation(.easeInOut(duration: 0.25)) {
                isTabBarAutoHidden = false
            }
        }
        resetCustomWebAutoHideTimer()
    }

    private func resetCustomWebAutoHideTimer() {
        customWebAutoHideTimer?.invalidate()
        customWebAutoHideTimer = nil
        guard selectedTab == .customWeb else { return }
        customWebAutoHideTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: false) { _ in
            DispatchQueue.main.async {
                withAnimation(.easeInOut(duration: 0.35)) {
                    isTabBarAutoHidden = true
                }
            }
        }
    }

    private func downloadAndImportMinimuxerPlugin() {
        Task { @MainActor in
            let result = await MinimuxerPluginInstaller.shared.downloadAndImport()
            minimuxerPluginResultMessage = result.message
            showingMinimuxerPluginResult = true
        }
    }

    init() {
        let initialTab = UserPreferencesManager.shared.effectiveLaunchPage
        _selectedTab = State(initialValue: initialTab == .customWeb ? .container : initialTab)
        _hasCustomPages = State(initialValue: false)
        _loadedModuleIDs = State(initialValue: [initialTab.rawValue])
        _hasLoadedSettings = State(initialValue: initialTab == .settings)
        _hasLoadedContainer = State(initialValue: initialTab == .container)
        _hasLoadedCustomPage = State(initialValue: false)
    }

    // MARK: - 模块装配（外壳只通过 ModuleKit 访问，不 import 具体模块）

    /// 派发模块生命周期：切走的挂起，切到的激活。
    /// 只有注册表里存在的 id 才会真正收到回调。
    private func dispatchModuleLifecycle(for tab: AppLaunchPage) {
        let newID = tab.rawValue
        if newID == GnoixBuiltinModuleID.yingmu,
           ModulePluginLoader.shared.isDeferredPluginPending(id: "tvbox-runtime") {
            Task { _ = await ModulePluginLoader.shared.ensureDeferredPluginLoadedAsync(id: "tvbox-runtime") }
        }
        if !lastActivatedModuleID.isEmpty, lastActivatedModuleID != newID {
            ModuleRegistry.shared.notifyDeactivated(id: lastActivatedModuleID)
        }
        guard ModuleRegistry.shared.module(id: newID) != nil else {
            lastActivatedModuleID = ""
            return
        }
        ModuleRegistry.shared.notifyActivated(id: newID)
        lastActivatedModuleID = newID
    }

    /// 作曲目变化订阅：无音乐模块时退化为永不触发的空流
    private var nowPlayingTrackPublisher: AnyPublisher<Bool, Never> {
        ModuleRegistry.shared.nowPlaying?.trackChangedPublisher
            ?? Empty<Bool, Never>().eraseToAnyPublisher()
    }

    @ViewBuilder
    private func moduleRootView(for page: AppLaunchPage) -> some View {
        let moduleID = page.rawValue
        Group {
            if let module = ModuleRegistry.shared.instance(for: moduleID) {
                if loadedModuleIDs.contains(moduleID) || selectedTab == page || activeFolderPage == page {
                    if moduleID == GnoixBuiltinModuleID.yingmu {
                        YingMuDeferredGateView {
                            module.makeRootView(context: ShellModuleContextStore.shared.context(for: moduleID))
                                .environmentObject(themeManager)
                        }
                    } else {
                        module.makeRootView(context: ShellModuleContextStore.shared.context(for: moduleID))
                            .environmentObject(themeManager)
                    }
                } else {
                    Color.clear
                }
            } else {
                // 模块未注册时给出可见提示，避免黑屏无从排障
                ModuleUnavailableView(moduleID: moduleID, isRegistered: false)
            }
        }
    }

    /// 全部可见页面（含所有已注册模块）
    private var allTabs: [AppLaunchPage] {
        ShellTabLayout.allTabs(hasCustomPages: hasCustomPages)
    }

    /// 底部栏实际展示的入口：最多 5 个，且始终包含设置
    private var barTabs: [AppLaunchPage] {
        ShellTabLayout.barTabs(from: allTabs)
    }

    /// 超出底部栏上限、收进「更多模块」的页面
    private var overflowTabs: [AppLaunchPage] {
        ShellTabLayout.overflowTabs(from: allTabs)
    }

    private var tabLayoutIdentity: String {
        let orderKey = allTabs.map(\.rawValue).joined(separator: ",")
        return "\(languageManager.currentLanguage.rawValue)|\(orderKey)"
    }
    
    var body: some View {
        ZStack {
            Color(UIColor.systemBackground)
                .ignoresSafeArea()
            
            unifiedRootView
                .id(tabLayoutIdentity)
                .preferredColorScheme(themeManager.currentTheme)
                .accentColor(themeManager.getAccentColor())
                .environment(\.locale, languageManager.currentLocale)
            
            // 全局更新弹窗卡片
            if updateService.showingUpdateSheet {
                AppUpdateModalView()
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                    .zIndex(999)
            }
            
            // 独立隔离全屏音乐播放器承载器 (杜绝音乐高频进度刷新波及整树根视图)
            if let nowPlaying = ModuleRegistry.shared.nowPlaying {
                nowPlaying.makeFullPlayerPresenter()
            }
        }
        .alert("检测到迁移备份", isPresented: $showingMigrationImportPrompt) {
            Button("立即导入") { performMigrationImport() }
            Button("不再提示") { dismissMigrationImportPrompt() }
            Button("稍后", role: .cancel) {}
        } message: {
            Text("发现上一个 Gnoix 实例导出的数据备份，是否把沙盒应用与应用数据导入到当前实例？")
        }
        .alert("导入完成", isPresented: Binding(
            get: { migrationImportResult != nil },
            set: { if !$0 { migrationImportResult = nil } }
        )) {
            Button("好", role: .cancel) { migrationImportResult = nil }
        } message: {
            Text(migrationImportResult ?? "")
        }
        .alert("需要旧版系统安装组件", isPresented: $showingMinimuxerPluginPrompt) {
            Button("下载并导入") {
                downloadAndImportMinimuxerPlugin()
            }
            Button("稍后", role: .cancel) {}
        } message: {
            Text("检测到当前系统低于 iOS 17.4。该版本的桌面安装与描述文件续签需要 MinimuxerPlugin 组件，是否现在从官网下载并导入？")
        }
        .alert("MinimuxerPlugin", isPresented: $showingMinimuxerPluginResult) {
            Button("好", role: .cancel) {}
        } message: {
            Text(minimuxerPluginResultMessage)
        }
        .onAppear {
            GnoixWriteContainerBootLog("ContentView.onAppear 开始")
            GnoixWidgetSnapshotPublisher.shared.start()
            // 容器 Tab 使用 Gnoix 既有界面与自签/设置链路；
            // 官方 LiveContainer 容器模块保留在内置桥接层（证书 / 启动 / 多任务均统一转交 Gnoix 管理）。
            LCContainerHostAdapter.shared.configureIfNeeded()

            // 模块装配：外壳在此认识一次具体模块，其余位置一律走注册表
            // 模块请求搜索/历史时，转发给对应模块自有的弹层
            ShellModuleRouter.shared.onSearch = {
                ModuleRegistry.shared.surface(for: GnoixBuiltinModuleID.yingmu)?.openSearch()
            }
            ShellModuleRouter.shared.onHistory = {
                ModuleRegistry.shared.surface(for: GnoixBuiltinModuleID.yingmu)?.openHistory()
            }
            // 宿主 ID 迁移：必须完全异步探测。App Group / 目录枚举在部分 iOS 17 版本上
            // 可能长时间阻塞，绝不能占用宿主首帧，否则会表现为「卡在启动画面」。
            if !HostMigrationService.shared.hasImported {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    Task.detached(priority: .utility) {
                        let backup = HostMigrationService.shared.pendingBackup()
                        guard let backup else { return }
                        await MainActor.run {
                            detectedMigrationBackupURL = backup
                            showingMigrationImportPrompt = true
                        }
                    }
                }
            }
            hasActiveMusicTrack = (ModuleRegistry.shared.nowPlaying?.hasTrack ?? false)
            hasCustomPages = !preferencesManager.enabledCustomWebPages.isEmpty
            if !hasAppliedInitialLaunchTab {
                hasAppliedInitialLaunchTab = true
                ensureFolderDefaultPage()
                let initialTab = preferencesManager.effectiveLaunchPage
                openPage(initialTab)
                markCurrentTabLoadedIfNeeded(initialTab)
                // 首屏不会触发 onChange(of: selectedTab)，需在此补一次激活派发
                dispatchModuleLifecycle(for: selectedTab)
            } else {
                ensureFolderDefaultPage()
                ensureValidSelectedTab()
                markCurrentTabLoadedIfNeeded(selectedTab)
            }
            updateCurrentCustomPageName()

            // 冷启动时分享扩展可能在 ContentView 出现前就设置了待安装 IPA；
            // 主动切到容器页，确保安装目标选择弹窗不会因为错过一次性通知而不显示。
            if autoSignManager.showingInstallTargetPicker || autoSignManager.showingURLInstallTargetPicker {
                switchToContainerForPendingInstall()
            }
            
            // 启动 2 秒后后台静默检查最新版本 (应用打开后仅执行一次，避免频繁请求)
            if updateService.isAutoCheckEnabled && !hasCheckedUpdateOnLaunch {
                hasCheckedUpdateOnLaunch = true
                Task {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    await updateService.checkForUpdates(isManual: false)
                }
            }
            // 插件更新：启动后静默检查一次（真正安装仍需在插件管理页确认）
            if !hasCheckedPluginUpdateOnLaunch {
                hasCheckedPluginUpdateOnLaunch = true
                Task {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    await PluginUpdateService.shared.checkAllInstalledPlugins(force: false)
                }
            }
            // iOS 17.4 以下：启动后检查旧版 Minimuxer 插件并提示按需下载
            if MinimuxerPluginInstaller.needsPlugin && !hasShownMinimuxerPluginPrompt {
                hasShownMinimuxerPluginPrompt = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    if MinimuxerPluginInstaller.needsPlugin {
                        showingMinimuxerPluginPrompt = true
                    }
                }
            }
            GnoixWriteContainerBootLog("ContentView.onAppear 完成")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("SwitchToCustomPage"))) { notification in
            if let page = notification.object as? CustomWebPage {
                currentCustomPageName = page.name
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("CustomWebFullscreenChanged"))) { notification in
            if let fullscreen = notification.object as? Bool {
                withAnimation(.easeInOut(duration: 0.25)) {
                    isCustomWebFullscreen = fullscreen
                }
            }
        }
        .onReceive(nowPlayingTrackPublisher) { hasTrack in
            if hasActiveMusicTrack != hasTrack {
                withAnimation(.easeInOut(duration: 0.25)) {
                    hasActiveMusicTrack = hasTrack
                }
            }
        }
        .onChange(of: preferencesManager.enabledCustomWebPages) { pages in
            let newHasCustomPages = !pages.isEmpty
            if hasCustomPages != newHasCustomPages {
                withAnimation(.easeInOut(duration: 0.3)) {
                    hasCustomPages = newHasCustomPages
                }
            }
            ensureValidSelectedTab()
            updateCurrentCustomPageName()
        }
        .onChange(of: preferencesManager.preferences.hiddenTabs) { _ in
            ensureValidSelectedTab()
        }
        .onChange(of: selectedTab) { tab in
            let effectiveTab = ShellTabLayout.isFolderPage(tab) ? (activeFolderPage ?? overflowTabs.first ?? tab) : tab
            dispatchModuleLifecycle(for: effectiveTab)
            if effectiveTab == .customWeb {
                isTabBarAutoHidden = false
                resetCustomWebAutoHideTimer()
            } else {
                customWebAutoHideTimer?.invalidate()
                customWebAutoHideTimer = nil
                isTabBarAutoHidden = false
            }
            if effectiveTab != .customWeb && isCustomWebFullscreen {
                isCustomWebFullscreen = false
            }
            markCurrentTabLoadedIfNeeded(effectiveTab)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("GnoixFolderTabTapped"))) { _ in
            handleFolderTabTap()
        }
        .sheet(isPresented: $showingPluginFolder) {
            PluginFolderNativeSheetView(
                items: buildFolderMenuItems(),
                onSelectPage: { picked in
                    showingPluginFolder = false
                    selectFolderPage(picked)
                }
            )
            .environmentObject(themeManager)
            .environment(\.locale, languageManager.currentLocale)
        }
        .onAppear {
            syncFolderBridgeCallbacks()
            if selectedTab == .customWeb {
                resetCustomWebAutoHideTimer()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("SwitchToContainerTab"))) { _ in
            switchToContainerForPendingInstall()
        }
        .onChange(of: autoSignManager.showingInstallTargetPicker) { showing in
            if showing { switchToContainerForPendingInstall() }
        }
        .onChange(of: autoSignManager.showingURLInstallTargetPicker) { showing in
            if showing { switchToContainerForPendingInstall() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("SwitchToSettingsTab"))) { _ in
            if preferencesManager.isTabHidden(.settings) {
                preferencesManager.setTabHidden(false, for: .settings)
            }
            withAnimation(.easeInOut(duration: 0.25)) {
                openPage(.settings)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("SwitchToMusicTab"))) { _ in
            if preferencesManager.isTabHidden(.music) {
                preferencesManager.setTabHidden(false, for: .music)
            }
            withAnimation(.easeInOut(duration: 0.25)) {
                openPage(.music)
            }
        }
        // #28：从锁屏/灵动岛 Now Playing 点击回到宿主时，直接进入音乐页并展开全屏播放器。
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 220_000_000)
                guard let nowPlaying = ModuleRegistry.shared.nowPlaying, nowPlaying.hasTrack else { return }
                let provider = nowPlaying as? GnoixMusicWidgetProviding
                if let state = provider?.widgetMusicState, state.hasTrack, !state.isPlaying { return }
                if preferencesManager.isTabHidden(.music) {
                    preferencesManager.setTabHidden(false, for: .music)
                }
                withAnimation(.easeInOut(duration: 0.25)) {
                    openPage(.music)
                }
                if let provider {
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    provider.widgetPresentFullPlayer()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("GnoixOpenWidgetProxyVPN"))) { _ in
            widgetShowingProxyVPN = true
        }
        .sheet(isPresented: $widgetShowingProxyVPN) {
            NavigationStack {
                ProxyHomeView(showsCloseButton: true)
            }
        }
    }

    @ViewBuilder
    private var unifiedRootView: some View {
        ZStack {
            rootTabView
                .forceBottomTabBarOnPad()
            
            // 自定义页面不操作 10 秒后自动隐藏检测层 (透明穿透，不拦截任何操作)
            if selectedTab == .customWeb {
                CustomWebInteractionDetector(onInteraction: handleCustomWebInteraction)
                    .ignoresSafeArea()
            }
            
            // 模块自有弹层（搜索/历史/详情等）：外壳只挂载，不持有任何模块导航状态
            ForEach(Array(ModuleRegistry.shared.allSurfaceProviders.enumerated()), id: \.offset) { _, provider in
                provider.makeOverlayPresenter()
            }

            // 全局悬浮 Mini 音乐播放条 (悬浮于原生 TabBar 上方)
            if hasActiveMusicTrack && !isCustomWebFullscreen && !isTabBarAutoHidden {
                VStack {
                    Spacer()
                    if let nowPlaying = ModuleRegistry.shared.nowPlaying {
                        nowPlaying.makeMiniPlayerView()
                            .padding(.bottom, 50)
                    }
                }
                .transition(.asymmetric(
                    insertion: .move(edge: .bottom).combined(with: .opacity),
                    removal: .move(edge: .bottom).combined(with: .opacity)
                ))
                .ignoresSafeArea(.keyboard)
            }
        }
        .background(themeManager.getBackgroundColor().ignoresSafeArea())
    }

    private var tabSelectionBinding: Binding<AppLaunchPage> {
        Binding(
            get: { selectedTab },
            set: { newTab in
                if ShellTabLayout.isFolderPage(newTab) {
                    // 确保文件夹槽位始终有已加载的默认插件页，顺滑切换不回弹、不黑屏
                    ensureFolderDefaultPage()
                    if let current = activeFolderPage {
                        markCurrentTabLoadedIfNeeded(current)
                    }
                    selectedTab = newTab
                    handleFolderTabTap()
                } else {
                    if showingPluginFolder {
                        showingPluginFolder = false
                    }
                    selectedTab = newTab
                }
            }
        )
    }

    private func handleFolderTabTap() {
        guard ShellTabLayout.hasOverflow(in: allTabs) else { return }
        guard !showingPluginFolder else { return }
        let now = Date().timeIntervalSinceReferenceDate
        guard now - lastFolderTabTapTime > 0.35 else { return }
        lastFolderTabTapTime = now
        syncFolderBridgeCallbacks()
        let items = buildFolderMenuItems()
        guard !items.isEmpty else { return }

        switch ShellTabLayout.PluginFolderPresentationStyle.current {
        case .nativeMenu:
            DispatchQueue.main.async {
                GnoixNativeFolderPresenter.presentNativeMenu(items: items) { picked in
                    selectFolderPage(picked)
                }
            }
        case .nativePopover:
            DispatchQueue.main.async {
                GnoixNativeFolderPresenter.presentNativePopover(items: items) { picked in
                    selectFolderPage(picked)
                }
            }
        case .nativeSheet:
            showingPluginFolder = true
        }
    }

    private func buildFolderMenuItems() -> [ShellTabLayout.FolderMenuItem] {
        let isCustomCert = autoSignManager.isAdHocDirectSignMode
        let currentActive = ShellTabLayout.isFolderPage(selectedTab) ? (activeFolderPage ?? overflowTabs.first) : nil
        return overflowTabs.map { page in
            let isSelected = (currentActive == page)
            let iconName = isSelected
                ? page.selectedIcon(isCustomCert: isCustomCert)
                : page.unselectedIcon(isCustomCert: isCustomCert)
            return ShellTabLayout.FolderMenuItem(
                page: page,
                title: tabDisplayTitle(for: page),
                iconName: iconName,
                isSelected: isSelected
            )
        }
    }

    private func syncFolderBridgeCallbacks() {
        ShellTabLayout.folderMenuItemsProvider = {
            buildFolderMenuItems()
        }
        ShellTabLayout.onSelectFolderPage = { picked in
            selectFolderPage(picked)
        }
    }

    private func selectFolderPage(_ page: AppLaunchPage) {
        activeFolderPage = page
        markCurrentTabLoadedIfNeeded(page)
        if selectedTab != ShellTabLayout.folderPage {
            selectedTab = ShellTabLayout.folderPage
        } else {
            dispatchModuleLifecycle(for: page)
        }
    }

    @ViewBuilder
    private var rootTabView: some View {
        TabView(selection: tabSelectionBinding) {
            ForEach(barTabs) { page in
                tabContentView(for: page)
                    .tabItem {
                        tabLabelView(for: page)
                    }
                    .tag(page)
            }
        }
    }

    @ViewBuilder
    private func tabContentView(for page: AppLaunchPage) -> some View {
        let resolvedPage = ShellTabLayout.isFolderPage(page)
            ? (activeFolderPage ?? overflowTabs.first ?? page)
            : page
        tabViewBody(for: resolvedPage)
            .gnoixSoftTopScrollEdge()
            .id(resolvedPage.rawValue)
            .safeAreaInset(edge: .bottom) {
                if hasActiveMusicTrack && !isCustomWebFullscreen && !isTabBarAutoHidden && resolvedPage != .customWeb {
                    Color.clear.frame(height: 62)
                }
            }
            .toolbar((resolvedPage == .customWeb && isTabBarAutoHidden) || isCustomWebFullscreen ? .hidden : .visible, for: .tabBar)
    }

    @ViewBuilder
    private func tabViewBody(for page: AppLaunchPage) -> some View {
        switch page {
        case .video, .music, .novel:
            // 内置内容模块同样走注册表，外壳不认识具体类型
            moduleRootView(for: page)
        case .module:
            if ShellTabLayout.isFolderPage(page) {
                Color.clear
            } else {
                // 任意已注册插件模块
                moduleRootView(for: page)
            }
        case .container:
            Group {
                if hasLoadedContainer || selectedTab == .container {
                    NavigationStack {
                        AutoSignView()
                    }
                    .onAppear { hasLoadedContainer = true }
                } else {
                    Color.clear
                }
            }
        case .customWeb:
            Group {
                if hasLoadedCustomPage || selectedTab == .customWeb {
                    CustomWebView()
                        .onAppear { hasLoadedCustomPage = true }
                } else {
                    Color.clear
                }
            }
        case .settings:
            Group {
                if hasLoadedSettings || selectedTab == .settings {
                    SettingsView()
                        .onAppear { hasLoadedSettings = true }
                } else {
                    Color.clear
                }
            }
        }
    }

    @ViewBuilder
    private func tabLabelView(for page: AppLaunchPage) -> some View {
        let isCustomCert = autoSignManager.isAdHocDirectSignMode
        let isSelected = (selectedTab == page)
        if ShellTabLayout.isFolderPage(page) {
            let accent = UIColor(themeManager.getAccentColor())
            let themeKey = themeManager.isDarkMode() ? "dark" : "light"
            Label {
                Text(LocalizedStringKey(tabDisplayTitle(for: page)))
            } icon: {
                if let iconImage = GnoixCircularAppIconCache.tabBarIcon(isSelected: isSelected, accentColor: accent, themeKey: themeKey) {
                    Image(uiImage: iconImage)
                        .renderingMode(.original)
                } else {
                    Image(systemName: isSelected ? "folder.fill" : "folder")
                }
            }
        } else {
            let iconName = isSelected
                ? page.selectedIcon(isCustomCert: isCustomCert)
                : page.unselectedIcon(isCustomCert: isCustomCert)
            let title = tabDisplayTitle(for: page)
            Label {
                Text(LocalizedStringKey(title))
            } icon: {
                Image(systemName: iconName)
            }
        }
    }

    private func tabDisplayTitle(for page: AppLaunchPage) -> String {
        if ShellTabLayout.isFolderPage(page) {
            let active = activeFolderPage ?? overflowTabs.first
            if let active, !ShellTabLayout.isFolderPage(active) {
                return tabDisplayTitle(for: active)
            }
            return "Gnoix"
        }
        switch page {
        case .container:
            return autoSignManager.isAdHocDirectSignMode ? "自签" : "容器"
        case .customWeb:
            return getCurrentCustomPageName()
        default:
            return page.displayName
        }
    }

    private func getCurrentCustomPageName() -> String {
        return currentCustomPageName
    }
    
    private func updateCurrentCustomPageName() {
        if preferencesManager.enabledCustomWebPages.isEmpty {
            currentCustomPageName = "自定义"
        } else {
            currentCustomPageName = preferencesManager.selectedCustomWebPage?.name ?? "自定义"
        }
    }

    private func ensureFolderDefaultPage() {
        guard ShellTabLayout.hasOverflow(in: allTabs) else { return }
        if activeFolderPage == nil, let first = overflowTabs.first {
            activeFolderPage = first
            markCurrentTabLoadedIfNeeded(first)
        }
    }

    private func ensureValidSelectedTab() {
        ensureFolderDefaultPage()
        if barTabs.contains(selectedTab) { return }
        selectedTab = barTabs.first(where: { !ShellTabLayout.isFolderPage($0) }) ?? barTabs.first ?? .settings
    }

    /// 切到容器页并确保容器 Tab 可见，用于外部打开 IPA 后展示安装目标选择器
    private func switchToContainerForPendingInstall() {
        if preferencesManager.isTabHidden(.container) {
            preferencesManager.setTabHidden(false, for: .container)
        }
        withAnimation(.easeInOut(duration: 0.25)) {
            openPage(.container)
        }
    }

    /// 统一的页面跳转：底部栏直接切；溢出模块切入第 1 个文件夹槽位直接展示（和点击导航栏完全一致）
    private func openPage(_ page: AppLaunchPage) {
        if barTabs.contains(page) {
            selectedTab = page
        } else if overflowTabs.contains(page) {
            selectFolderPage(page)
        } else {
            selectedTab = barTabs.first(where: { !ShellTabLayout.isFolderPage($0) }) ?? barTabs.first ?? .settings
        }
    }

    private func dismissMigrationImportPrompt() {
        if let url = detectedMigrationBackupURL {
            HostMigrationService.shared.dismissBackup(at: url)
            detectedMigrationBackupURL = nil
        }
        Task.detached(priority: .utility) {
            HostMigrationService.shared.dismissAllPendingBackups()
        }
    }

    private func performMigrationImport() {
        guard let backup = detectedMigrationBackupURL ?? HostMigrationService.shared.pendingBackup() else { return }
        detectedMigrationBackupURL = nil
        Task.detached(priority: .userInitiated) {
            do {
                let result = try HostMigrationService.shared.importBackup(at: backup)
                await MainActor.run {
                    self.migrationImportResult = "✅ 已完整恢复 \(result.restored) 项数据与沙盒存档，列表已自动刷新！"
                }
            } catch {
                await MainActor.run {
                    self.migrationImportResult = "导入失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func markCurrentTabLoadedIfNeeded(_ tab: AppLaunchPage) {
        switch tab {
        case .settings:
            hasLoadedSettings = true
        case .container:
            hasLoadedContainer = true
        case .customWeb where hasCustomPages:
            hasLoadedCustomPage = true
        default:
            if tab.rawValue == GnoixBuiltinModuleID.yingmu,
               ModulePluginLoader.shared.isDeferredPluginPending(id: "tvbox-runtime") {
                Task { _ = await ModulePluginLoader.shared.ensureDeferredPluginLoadedAsync(id: "tvbox-runtime") }
            }
            // 任何由注册表提供内容的页面（video / novel / music / 任意插件模块）
            // 都要标记为已加载，否则 moduleRootView 会渲染成空白。
            // 这里无需判断模块是否存在——moduleRootView 会用 instance(for:) 自行兜底。
            loadedModuleIDs.insert(tab.rawValue)
        }
    }

}



// MARK: - 自定义页面穿透式交互检测层 (绝对不阻断/不拦截任何网页触控操作)
struct CustomWebInteractionDetector: UIViewRepresentable {
    var onInteraction: () -> Void

    func makeUIView(context: Context) -> CustomWebInteractionUIView {
        let view = CustomWebInteractionUIView()
        view.onInteraction = onInteraction
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: CustomWebInteractionUIView, context: Context) {
        uiView.onInteraction = onInteraction
    }
}

final class CustomWebInteractionUIView: UIView {
    var onInteraction: (() -> Void)?
    private var lastTriggerTime: TimeInterval = 0

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let now = CACurrentMediaTime()
        if now - lastTriggerTime > 0.5 {
            lastTriggerTime = now
            DispatchQueue.main.async { [weak self] in
                self?.onInteraction?()
            }
        }
        return nil // 保证返回 nil，让所有触控事件无损穿透传递给下层的 WebView
    }
}

// MARK: - iPadOS 18+ 强制底部原生标签栏扩展 (彻底避免标签栏上浮至顶部)
extension View {
    @ViewBuilder
    func forceBottomTabBarOnPad() -> some View {
        if #available(iOS 18.0, *) {
            self.tabViewStyle(.tabBarOnly)
        } else {
            self
        }
    }
}

// MARK: - 圆形软件图标渲染缓存（底部栏文件夹入口专用）

private enum GnoixCircularAppIconCache {
    private static var cachedKey: String = ""
    private static var cachedNormal: UIImage?
    private static var cachedSelected: UIImage?

    static func rawAppIcon() -> UIImage? {
        if let altName = UIApplication.shared.alternateIconName,
           let img = UIImage(named: altName) {
            return img
        }
        if let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String],
           let last = files.last,
           let img = UIImage(named: last) {
            return img
        }
        return UIImage(named: "AppIcon60x60") ?? UIImage(named: "AppIcon")
    }

    static func tabBarIcon(isSelected: Bool, accentColor: UIColor = .systemBlue, themeKey: String = "light") -> UIImage? {
        let iconName = UIApplication.shared.alternateIconName ?? "__primary__"
        let key = "\(iconName)|\(themeKey)"
        if cachedKey != key {
            cachedKey = key
            cachedNormal = nil
            cachedSelected = nil
        }
        if isSelected, let img = cachedSelected { return img }
        if !isSelected, let img = cachedNormal { return img }

        guard let source = rawAppIcon() else { return nil }
        let side: CGFloat = 26
        let format = UIGraphicsImageRendererFormat()
        format.scale = UIScreen.main.scale
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { ctx in
            let rect = CGRect(x: 1, y: 1, width: side - 2, height: side - 2)
            let path = UIBezierPath(ovalIn: rect)
            ctx.cgContext.saveGState()
            path.addClip()
            source.draw(in: rect)
            ctx.cgContext.restoreGState()

            let strokeColor = isSelected
                ? accentColor.withAlphaComponent(0.92)
                : UIColor.label.withAlphaComponent(0.18)
            strokeColor.setStroke()
            path.lineWidth = isSelected ? 1.5 : 0.75
            path.stroke()
        }.withRenderingMode(.alwaysOriginal)

        if isSelected {
            cachedSelected = rendered
        } else {
            cachedNormal = rendered
        }
        return rendered
    }
}

// MARK: - 底部栏第一个圆形软件图标：原生半屏抽屉（Sheet）与原生气泡（UIPopover）内容视图

/// 方案 2：系统原生半屏抽屉（配合 .presentationDetents 与 .presentationDragIndicator）
private struct PluginFolderNativeSheetView: View {
    let items: [ShellTabLayout.FolderMenuItem]
    let onSelectPage: (AppLaunchPage) -> Void

    private let columns = [
        GridItem(.adaptive(minimum: 74, maximum: 96), spacing: 12)
    ]

    private var sheetHeight: CGFloat {
        let rows = max(Int(ceil(Double(items.count) / 4.0)), 1)
        return min(CGFloat(rows) * 86 + 56, 360)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(items) { item in
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onSelectPage(item.page)
                    } label: {
                        VStack(spacing: 6) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 15, style: .continuous)
                                    .fill(item.isSelected ? Color.accentColor.opacity(0.16) : Color(UIColor.tertiarySystemFill))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                                            .stroke(item.isSelected ? Color.accentColor.opacity(0.42) : Color.clear, lineWidth: 1)
                                    )
                                Image(systemName: item.iconName)
                                    .font(.system(size: 22, weight: item.isSelected ? .semibold : .regular))
                                    .symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(item.isSelected ? Color.accentColor : Color.primary)
                            }
                            .frame(width: 52, height: 52)

                            Text(LocalizedStringKey(item.title))
                                .font(.system(size: 11.5, weight: item.isSelected ? .semibold : .medium))
                                .foregroundColor(item.isSelected ? .accentColor : .primary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 26)
            .padding(.bottom, 18)
        }
        .presentationDetents([.height(sheetHeight), .medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// 方案 3：系统原生带箭头气泡 Popover（由 UITabBarController 通过 UIPopoverPresentationController 呈现）
struct PluginFolderNativePopoverView: View {
    let items: [ShellTabLayout.FolderMenuItem]
    let onSelectPage: (AppLaunchPage) -> Void

    private var columns: [GridItem] {
        let count = min(max(items.count, 2), 3)
        return Array(repeating: GridItem(.fixed(76), spacing: 8), count: count)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(items) { item in
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onSelectPage(item.page)
                    } label: {
                        VStack(spacing: 5) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .fill(item.isSelected ? Color.accentColor.opacity(0.16) : Color(UIColor.tertiarySystemFill))
                                Image(systemName: item.iconName)
                                    .font(.system(size: 20, weight: item.isSelected ? .semibold : .regular))
                                    .symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(item.isSelected ? Color.accentColor : Color.primary)
                            }
                            .frame(width: 44, height: 44)

                            Text(LocalizedStringKey(item.title))
                                .font(.system(size: 11, weight: item.isSelected ? .semibold : .medium))
                                .foregroundColor(item.isSelected ? .accentColor : .primary)
                                .lineLimit(1)
                        }
                        .frame(width: 76, height: 68)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(12)
        }
    }
}

#Preview {
    ContentView()
        .environmentObject(ThemeManager())
        .environmentObject(UserPreferencesManager())
}


// MARK: - 影幕延迟运行时加载门控（独立观察 loader，不污染根 ContentView 重绘）

private struct YingMuDeferredGateView<Content: View>: View {
    @ObservedObject private var loader = ModulePluginLoader.shared
    let content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        if loader.isDeferredPluginPending(id: "tvbox-runtime") {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在准备影核运行时…")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemBackground))
            .task {
                _ = await loader.ensureDeferredPluginLoadedAsync(id: "tvbox-runtime")
            }
        } else {
            content()
        }
    }
}


// MARK: - 模块不可用占位（避免黑屏无从排障）

struct ModuleUnavailableView: View {
    let moduleID: String
    let isRegistered: Bool

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: isRegistered ? "hourglass" : "puzzlepiece.extension")
                .font(.system(size: 34, weight: .light))
                .foregroundColor(.secondary)
            Text(isRegistered ? "模块加载中…" : "模块未注册")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.secondary)
            Text("id: \(moduleID)")
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(Color.secondary.opacity(0.7))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
    }
}
