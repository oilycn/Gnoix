import SwiftUI
import GnoixPluginKit
import UniformTypeIdentifiers


// MARK: - 统一精致设置图标组件 (对齐 28x28 容器视觉规范)
struct SettingsIconBadge: View {
    let icon: String
    let background: Color
    
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(background)
                .frame(width: 28, height: 28)
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(.white)
        }
    }
}

// MARK: - Enhanced Settings View
struct SettingsView: View {
    @EnvironmentObject var themeManager: ThemeManager
    @EnvironmentObject var preferencesManager: UserPreferencesManager
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @ObservedObject private var updateService = AppUpdateService.shared
    @ObservedObject private var languageManager = LanguageManager.shared
    @ObservedObject private var storageManager = StorageManager.shared
    /// 必须观察：否则「Gnoix 插件」行的数量徽标与待重启状态不会随插件启停刷新
    @ObservedObject private var pluginLoader = ModulePluginLoader.shared
    @ObservedObject private var pluginUpdater = PluginUpdateService.shared
    @ObservedObject private var switcherPluginManager = GnoixSwitcherPluginManager.shared
    
    // MARK: - State
    @State private var showingAlert = false
    @State private var alertMessage = ""
    @State private var showSourceSwitchToast = false
    @State private var showingAddCustomWebPage = false
    @State private var showingConfigExporter = false
    @State private var exportConfigDocument: AppConfigBackupDocument?
    @State private var exportShareURL: URL?
    @State private var showingShareSheet = false
    @State private var isProcessingConfig = false
    @State private var processingStatusText = ""
    @State private var restoreResultTitle = ""
    @State private var restoreResultMessage = ""
    @State private var restoreResultIsSuccess = true
    @State private var showingRestoreResult = false
    @State private var showingRestoreActionSheet = false
    @State private var showingClearAllSourcesAlert = false
    @State private var showingNativeFilePicker = false
    @State private var showingURLRestoreAlert = false
    @State private var restoreURLInput = ""
    @State private var showingSponsorSheet = false

    private func countBadge(_ count: Int) -> some View {
        Text("\(count)")
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .foregroundColor(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(Color(UIColor.tertiarySystemFill))
            .clipShape(Capsule())
    }
    
    // MARK: - 自签应用与沙盒多开管理入口已移动至底部专用“容器”Tab，外层设置保持纯净专注

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                Group {
                    if horizontalSizeClass == .regular {
                        HStack(alignment: .top, spacing: 20) {
                            VStack(spacing: 18) {
                                brandHeroSection
                                pendingRestartSection
                                quickBentoSection
                                contentSourcesSection
                            }
                            .frame(maxWidth: .infinity, alignment: .top)

                            VStack(spacing: 18) {
                                themeSection
                                aboutSection
                                footerCaption
                            }
                            .frame(maxWidth: .infinity, alignment: .top)
                        }
                        .frame(maxWidth: 1040)
                    } else {
                        VStack(spacing: 18) {
                            brandHeroSection
                            pendingRestartSection
                            quickBentoSection
                            contentSourcesSection
                            themeSection
                            aboutSection
                            footerCaption
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .gnoixAmbientBackground(tint: .blue)
            .gnoixSoftTopScrollEdge()
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
        }
        .alert("提示", isPresented: $showingAlert) {
            Button("确定") { }
        } message: {
            Text(alertMessage)
        }
        .sheet(isPresented: $showingAddCustomWebPage) {
            AddCustomWebPageView()
        }
        .sheet(isPresented: $showingSponsorSheet) {
            SponsorView()
        }
        .fileExporter(
            isPresented: $showingConfigExporter,
            document: exportConfigDocument,
            contentType: .json,
            defaultFilename: backupFilename()
        ) { result in
            switch result {
            case .success:
                alertMessage = "备份导出成功"
            case .failure(let error):
                alertMessage = "导出失败：\(error.localizedDescription)"
            }
            showingAlert = true
            exportConfigDocument = nil
        }
        .gnoixConfirmationDialog(
            "备份与恢复",
            isPresented: $showingRestoreActionSheet,
            message: "支持导出全量配置，或从文件 / 剪贴板 / URL 恢复",
            headerIcon: "externaldrive.fill.badge.timemachine",
            headerTint: .purple,
            cancelTitle: "取消"
        ) {
            [
                GnoixConfirmationItem(
                    title: "导出全量配置备份 (JSON)",
                    subtitle: "保存当前宿主配置与已安装插件数据",
                    icon: "square.and.arrow.up.fill",
                    iconColor: .indigo
                ) {
                    exportAllConfigToFile()
                },
                GnoixConfirmationItem(
                    title: "从文件选择恢复 (本地 / iCloud)",
                    subtitle: "浏览本地文件或 iCloud 云盘导入备份 JSON",
                    icon: "folder.fill",
                    iconColor: .blue
                ) {
                    DocumentPickerHelper.pickDocument(contentTypes: [.json, .plainText], asCopy: true) { fileURL in
                        handleConfigFilePicked(fileURL)
                    }
                },
                GnoixConfirmationItem(
                    title: "从剪贴板一键恢复",
                    subtitle: "自动识别并导入剪贴板中的 JSON 配置或源列表",
                    icon: "doc.on.clipboard.fill",
                    iconColor: .purple
                ) {
                    restoreFromClipboard()
                },
                GnoixConfirmationItem(
                    title: "从网络 URL 恢复",
                    subtitle: "输入远程直链拉取 Gnoix 备份或插件配置 JSON",
                    icon: "globe",
                    iconColor: .teal
                ) {
                    restoreURLInput = ""
                    showingURLRestoreAlert = true
                }
            ]
        }
        .alert("从网络 URL 恢复", isPresented: $showingURLRestoreAlert) {
            TextField("https://...", text: $restoreURLInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("立即恢复") {
                restoreFromURLString(restoreURLInput)
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("请输入包含 Gnoix 备份或插件配置 JSON 的远程文件直链")
        }
        .sheet(isPresented: $showingShareSheet) {
            if let shareURL = exportShareURL {
                ShareSheetView(activityItems: [shareURL])
                    .ignoresSafeArea()
            }
        }
        .onAppear {
            storageManager.refreshStorageIfStale(maxAge: 60)
            syncThemeSettings()
        }
        .overlay {
            if isProcessingConfig {
                ZStack {
                    Color.black.opacity(0.4)
                        .ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            .scaleEffect(1.2)
                        Text(processingStatusText)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                    .background(Color(UIColor.secondarySystemBackground).opacity(0.95))
                    .cornerRadius(14)
                    .shadow(color: Color.black.opacity(0.25), radius: 12, x: 0, y: 5)
                }
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.2), value: isProcessingConfig)
            }

            if showingRestoreResult {
                ZStack {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                        .onTapGesture {
                            showingRestoreResult = false
                        }

                    VStack(spacing: 16) {
                        Image(systemName: restoreResultIsSuccess ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .font(.system(size: 44))
                            .foregroundColor(restoreResultIsSuccess ? .green : .red)

                        Text(restoreResultTitle)
                            .font(.headline)
                            .foregroundColor(.primary)

                        ScrollView {
                            Text(restoreResultMessage)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 220)
                        .padding(12)
                        .background(Color(UIColor.tertiarySystemGroupedBackground))
                        .cornerRadius(10)

                        Button {
                            showingRestoreResult = false
                        } label: {
                            Text("确定")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .frame(height: 42)
                                .background(Color.accentColor)
                                .cornerRadius(10)
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: 340)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(18)
                    .shadow(color: Color.black.opacity(0.35), radius: 25, x: 0, y: 10)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.95)))
                .animation(.spring(response: 0.35, dampingFraction: 0.8), value: showingRestoreResult)
            }
        }
    }
    
    // MARK: - 0.5 待重启提示（全局可见，不再只存在于插件页内）
    @ViewBuilder
    private var pendingRestartSection: some View {
        let pluginPending = pluginLoader.needsRestartToApplyChanges
        let switcherPending = switcherPluginManager.pendingRestartAfterSwap
        if pluginPending || switcherPending {
            HStack(alignment: .top, spacing: 12) {
                GnoixSoftIconBadge(icon: "arrow.clockwise", color: .orange, size: 34, iconSize: 15, cornerRadius: 10, isSoftTint: true)

                VStack(alignment: .leading, spacing: 3) {
                    Text("有变更待重启生效")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.primary)
                    Text(restartPendingDetail(pluginPending: pluginPending, switcherPending: switcherPending))
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .gnoixCard(
                radius: GnoixDS.cardRadius,
                accentBorder: Color.orange.opacity(0.32),
                tintWash: .orange
            )
        }
    }

    private func restartPendingDetail(pluginPending: Bool, switcherPending: Bool) -> String {
        switch (pluginPending, switcherPending) {
        case (true, true):
            return "Gnoix 插件与侧边栏组件均已改动，请彻底退出并重新打开 Gnoix。"
        case (true, false):
            return "Gnoix 插件已改动（启用/禁用/安装/卸载），请彻底退出并重新打开 Gnoix。"
        default:
            return "侧边栏组件已替换，请彻底退出并重新打开 Gnoix。"
        }
    }

    // MARK: - 0. 顶部应用品牌卡片 (Brand Hero · 点击检查更新)
    private var brandHeroSection: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            Task {
                await updateService.checkForUpdates(isManual: true)
            }
        } label: {
            HStack(spacing: 14) {
                if let activeIconImage = GnoixAppIconOption.currentPreviewUIImage ?? UIImage(named: "AppLogo") {
                    Image(uiImage: activeIconImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 58, height: 58)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 0.6)
                        )
                        .shadow(color: Color.black.opacity(0.12), radius: 6, x: 0, y: 2)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(LinearGradient(colors: [.blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 58, height: 58)
                        Image(systemName: "app.fill")
                            .font(.system(size: 26, weight: .bold))
                            .foregroundColor(.white)
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 7) {
                        Text("Gnoix")
                            .font(.system(size: 21, weight: .bold, design: .rounded))
                            .foregroundColor(.primary)

                        Text("v\(updateService.currentVersion)")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(GnoixDS.elevatedFill)
                            .clipShape(Capsule())
                    }

                    Text("微内核插件宿主 · 多开与自签容器")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if updateService.isChecking {
                    ProgressView()
                        .scaleEffect(0.85)
                        .padding(.trailing, 4)
                } else if updateService.hasNewVersion {
                    HStack(spacing: 5) {
                        Circle().fill(Color.red).frame(width: 6.5, height: 6.5)
                        Text("新版 v\(updateService.updateInfo?.version ?? "")")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.red)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.red.opacity(0.12))
                    .clipShape(Capsule())
                } else {
                    HStack(spacing: 4) {
                        Text(updateService.updateChannel == .beta ? "测版检查" : "检查更新")
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5.5)
                    .background(Color.accentColor.opacity(0.11))
                    .clipShape(Capsule())
                }
            }
            .padding(16)
            .gnoixCard(radius: GnoixDS.heroRadius, tintWash: .blue)
            .contentShape(Rectangle())
        }
        .buttonStyle(GnoixPressButtonStyle())
        .disabled(updateService.isChecking || updateService.isDownloading)
    }

    // MARK: - 0.8 双列高频 Bento 快捷卡片（Gnoix 插件 / 存储与缓存）
    private var quickBentoSection: some View {
        let loadedCount = pluginLoader.enabledLoadedCount
        let totalCount = pluginLoader.records.count
        let pluginSummary: String = {
            if totalCount == 0 { return "尚未安装插件" }
            return "已启用 \(loadedCount) / \(totalCount)"
        }()
        let storageSummary: String = {
            if storageManager.overview.totalAppUsageBytes > 0 {
                return "缓存 \(formattedCacheSize) · 共 \(storageManager.overview.formattedSettingsAligned)"
            }
            return "缓存 \(formattedCacheSize)"
        }()

        return HStack(spacing: 12) {
            NavigationLink {
                PluginManagementView()
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top) {
                        GnoixSoftIconBadge(
                            icon: "puzzlepiece.extension.fill",
                            colors: [.blue, .indigo],
                            size: 36,
                            iconSize: 16,
                            cornerRadius: 10
                        )
                        Spacer(minLength: 4)
                        if pluginUpdater.availableUpdateCount > 0 {
                            HStack(spacing: 3.5) {
                                Circle().fill(Color.green).frame(width: 6, height: 6)
                                Text("\(pluginUpdater.availableUpdateCount) 更新")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundColor(.green)
                            }
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(Color.green.opacity(0.13), in: Capsule())
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                        }
                    }

                    VStack(alignment: .leading, spacing: 2.5) {
                        Text("Gnoix 插件")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.primary)
                        Text(pluginSummary)
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .gnoixCard(radius: GnoixDS.cardRadius)
            }
            .buttonStyle(GnoixPressButtonStyle())

            NavigationLink {
                StorageManagementView()
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top) {
                        GnoixSoftIconBadge(
                            icon: "internaldrive.fill",
                            colors: [.purple, .pink],
                            size: 36,
                            iconSize: 16,
                            cornerRadius: 10
                        )
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                    }

                    VStack(alignment: .leading, spacing: 2.5) {
                        Text("存储与缓存")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.primary)
                        Text(storageSummary)
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .gnoixCard(radius: GnoixDS.cardRadius)
            }
            .buttonStyle(GnoixPressButtonStyle())
        }
    }

    // MARK: - 1. Data & Extensions Card
    private var contentSourcesSection: some View {
        let installedPluginIDs = Set(pluginLoader.records.map { $0.id.lowercased() })
        let standaloneEntries = ModuleSettingsRegistry.shared.allEntries.filter {
            !installedPluginIDs.contains($0.moduleID.lowercased())
        }

        return GnoixGroupedCard(
            title: "数据与扩展",
            footer: "宿主插件专属设置在「Gnoix 插件 → 点击对应插件」中配置；沙盒应用插件请在「容器 → 设置」中管理。"
        ) {
            ForEach(standaloneEntries) { entry in
                NavigationLink {
                    entry.destination()
                } label: {
                    settingsRowContent(
                        icon: entry.iconSystemName,
                        iconColors: [entry.tintColor],
                        title: entry.title,
                        showChevron: true
                    ) {
                        if let count = entry.badgeCount?(), count > 0 {
                            countBadge(count)
                        }
                    }
                }
                .buttonStyle(.plain)

                GnoixRowDivider()
            }

            Button {
                showingRestoreActionSheet = true
            } label: {
                settingsRowContent(
                    icon: "externaldrive.fill.badge.timemachine",
                    iconColors: [.indigo, .blue],
                    title: "备份与恢复",
                    subtitle: "全量配置导出、文件或剪贴板恢复",
                    showChevron: true
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var tabBarCustomizationSummary: String {
        let visibleCount = ShellTabLayout.allTabs(hasCustomPages: !preferencesManager.enabledCustomWebPages.isEmpty).count
        let defaultPage = preferencesManager.effectiveLaunchPage
        let defaultName = (defaultPage == .container && AutoSignManager.shared.isAdHocDirectSignMode) ? "自签" : defaultPage.displayName
        if UserPreferencesManager.isDetachedTabSupported, let detached = preferencesManager.preferences.detachedTab {
            let detachedName = (detached == .container && AutoSignManager.shared.isAdHocDirectSignMode) ? "自签" : detached.displayName
            return "已显示 \(visibleCount) 项 · 默认：\(defaultName) · 独立：\(detachedName)"
        }
        let capNote = visibleCount > 5 ? " · 其余收进文件夹" : ""
        return "已显示 \(visibleCount) 项\(capNote) · 默认：\(defaultName)"
    }

    // MARK: - 2. Appearance & Network Card
    private var themeSection: some View {
        GnoixGroupedCard(title: "外观与网络") {
            appearancePickerRow

            GnoixRowDivider()

            NavigationLink {
                GnoixAppIconPickerView()
            } label: {
                settingsRowContent(
                    icon: "app.dashed",
                    iconColors: [.blue, .cyan],
                    title: "桌面图标",
                    showChevron: true
                ) {
                    Text(GnoixAppIconOption.currentDisplayName)
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                }
            }
            .buttonStyle(.plain)

            GnoixRowDivider()

            NavigationLink {
                TabBarCustomizationView()
            } label: {
                settingsRowContent(
                    icon: "dock.rectangle",
                    iconColors: [.indigo, .purple],
                    title: UserPreferencesManager.isDetachedTabSupported ? "底部导航栏、启动页与独立按钮" : "底部导航栏与启动页",
                    subtitle: tabBarCustomizationSummary,
                    showChevron: true
                )
            }
            .buttonStyle(.plain)

            GnoixRowDivider()

            HStack(spacing: 12) {
                GnoixSoftIconBadge(icon: "globe", colors: [.blue, .teal], size: 32, iconSize: 14, cornerRadius: 9)
                Text("语言设置")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.primary)
                Spacer()
                Menu {
                    ForEach(AppLanguage.allCases) { lang in
                        Button {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                languageManager.setLanguage(lang)
                            }
                        } label: {
                            HStack {
                                Text(lang.displayName)
                                if languageManager.currentLanguage == lang {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(languageManager.currentLanguage.displayName)
                            .font(.system(size: 13.5))
                            .foregroundColor(.secondary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(GnoixDS.elevatedFill, in: Capsule())
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11.5)

            GnoixRowDivider()

            NavigationLink {
                GitHubAccelerationSettingsView()
            } label: {
                settingsRowContent(
                    icon: "bolt.horizontal.fill",
                    iconColors: [.orange, .red],
                    title: "GitHub 加速服务",
                    showChevron: true
                ) {
                    Text(GitHubAccelerationHelper.currentNode.name)
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                }
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var appearancePickerRow: some View {
        let currentTheme = themeManager.getCurrentTheme()
        HStack(spacing: 12) {
            GnoixSoftIconBadge(icon: "circle.lefthalf.filled", color: .gray, size: 32, iconSize: 14, cornerRadius: 9)

            Text("外观主题")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.primary)

            Spacer(minLength: 8)

            HStack(spacing: 3) {
                ForEach([Theme.system, Theme.light, Theme.dark], id: \.self) { theme in
                    let isSelected = (currentTheme == theme)
                    let shortIcon: String = {
                        switch theme {
                        case .system: return "circle.lefthalf.filled"
                        case .light: return "sun.max.fill"
                        case .dark: return "moon.fill"
                        @unknown default: return "circle.lefthalf.filled"
                        }
                    }()
                    Button {
                        if currentTheme != theme {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(GnoixDS.select) {
                                themeManager.setTheme(theme)
                                preferencesManager.setTheme(theme)
                            }
                        }
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: shortIcon)
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(theme.displayName)
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        }
                        .foregroundColor(isSelected ? .primary : .secondary)
                        .padding(.horizontal, 8.5)
                        .padding(.vertical, 5.5)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(GnoixDS.cardSurface)
                                    .shadow(color: Color.black.opacity(0.08), radius: 2, x: 0, y: 1)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(GnoixDS.elevatedFill, in: Capsule())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - 3. Support & About Card
    @ViewBuilder
    private var aboutSection: some View {
        GnoixGroupedCard(title: "支持与关于") {
            SettingsSystemLogRow()

            GnoixRowDivider()

            Button {
                showingSponsorSheet = true
            } label: {
                settingsRowContent(
                    icon: "heart.fill",
                    iconColors: [.pink, .red],
                    title: "赞助支持作者",
                    subtitle: "独立开发不易，欢迎请作者喝杯咖啡 ☕️",
                    showChevron: true
                )
            }
            .buttonStyle(.plain)

            GnoixRowDivider()

            NavigationLink {
                AboutGnoixView()
            } label: {
                settingsRowContent(
                    icon: "info.circle.fill",
                    iconColors: [.blue, .indigo],
                    title: "关于 Gnoix 与更新设置",
                    subtitle: "更新通道、开源仓库、交流频道与免责声明",
                    showChevron: true
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var footerCaption: some View {
        Text("Gnoix · 开源微内核宿主")
            .font(.system(size: 11.5))
            .foregroundColor(Color(UIColor.tertiaryLabel))
            .frame(maxWidth: .infinity)
            .padding(.top, 2)
    }

    @ViewBuilder
    private func settingsRowContent<Trailing: View>(
        icon: String,
        iconColors: [Color],
        title: String,
        subtitle: String? = nil,
        showChevron: Bool = false,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) -> some View {
        HStack(spacing: 12) {
            GnoixSoftIconBadge(icon: icon, colors: iconColors, size: 32, iconSize: 14, cornerRadius: 9)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            trailing()

            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(Color(UIColor.tertiaryLabel))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11.5)
        .contentShape(Rectangle())
    }
    
    // MARK: - Helper Methods
    

    private func exportAllConfigToFile() {
        isProcessingConfig = true
        processingStatusText = "正在导出备份..."

        let curCustomWebPages = preferencesManager.preferences.customWebPages
        let curAutoPlay = preferencesManager.preferences.autoPlay
        let curQuality = preferencesManager.preferences.quality.rawValue
        let curTheme = preferencesManager.preferences.theme.rawValue

        DispatchQueue.global(qos: .userInitiated).async {
            let backup = AppConfigBackup(
                version: 2,
                exportedAt: Date().timeIntervalSince1970,
                modulePayloads: ModuleBackupRegistry.shared.exportAll(),
                customWebPages: curCustomWebPages,
                userPreferences: UserPreferencesBackup(
                    theme: curTheme,
                    autoPlay: curAutoPlay,
                    autoFullScreenOnPlay: self.preferencesManager.preferences.autoFullScreenOnPlay,
                    quality: curQuality,
                    defaultLaunchPage: self.preferencesManager.preferences.defaultLaunchPage.rawValue,
                    tabBarOrder: self.preferencesManager.preferences.tabBarOrder.map(\.rawValue),
                    hiddenTabs: self.preferencesManager.preferences.hiddenTabs.map(\.rawValue),
                    detachedTab: self.preferencesManager.preferences.detachedTab?.rawValue
                )
            )

            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(backup)
                
                let filename = "\(self.backupFilename()).json"
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
                try data.write(to: tempURL)
                
                DispatchQueue.main.async {
                    self.isProcessingConfig = false
                    self.exportConfigDocument = AppConfigBackupDocument(data: data)
                    self.exportShareURL = tempURL
                    self.showingShareSheet = true
                }
            } catch {
                DispatchQueue.main.async {
                    self.isProcessingConfig = false
                    self.alertMessage = "导出失败：\(error.localizedDescription)"
                    self.showingAlert = true
                }
            }
        }
    }

    private func backupFilename() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return "gnoix_config_\(formatter.string(from: Date()))"
    }

    private func handleConfigFilePicked(_ url: URL) {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer {
            if hasAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        var fileData: Data? = nil

        // 通道 1: 直接读取 (asCopy: true 时文件已在沙盒本地 tmp 目录中，可直接无缝读取)
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            fileData = data
        }

        // 通道 2: 协调读取
        if fileData == nil || (fileData?.isEmpty ?? true) {
            let coordinator = NSFileCoordinator()
            var coordError: NSError? = nil
            coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordError) { scopedURL in
                fileData = try? Data(contentsOf: scopedURL)
            }
        }

        // 通道 3: 复制到临时新文件读取
        if fileData == nil || (fileData?.isEmpty ?? true) {
            let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("restore_\(UUID().uuidString).json")
            try? FileManager.default.removeItem(at: tempFile)
            if (try? FileManager.default.copyItem(at: url, to: tempFile)) != nil {
                fileData = try? Data(contentsOf: tempFile)
                try? FileManager.default.removeItem(at: tempFile)
            }
        }

        guard let data = fileData, !data.isEmpty else {
            self.restoreResultTitle = "读取文件失败"
            self.restoreResultMessage = "无法读取选中的文件内容。若该文件存放在 iCloud 云盘，请先在“文件”App 中点击该文件确保已下载完毕后再试。"
            self.restoreResultIsSuccess = false
            self.showingRestoreResult = true
            return
        }

        self.processBackupData(data)
    }

    private func restoreFromClipboard() {
        guard let pasteboardString = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !pasteboardString.isEmpty,
              let data = pasteboardString.data(using: .utf8) else {
            self.restoreResultTitle = "剪贴板为空"
            self.restoreResultMessage = "剪贴板中未检测到有效的文本或配置内容，请先复制备份 JSON 文本后再试。"
            self.restoreResultIsSuccess = false
            self.showingRestoreResult = true
            return
        }
        self.processBackupData(data)
    }

    private func restoreFromURLString(_ urlString: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            self.restoreResultTitle = "URL 格式无效"
            self.restoreResultMessage = "请输入以 http:// 或 https:// 开头的有效链接。"
            self.restoreResultIsSuccess = false
            self.showingRestoreResult = true
            return
        }

        self.isProcessingConfig = true
        self.processingStatusText = "正在从网络下载备份配置..."

        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)", forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: request) { data, response, error in
            DispatchQueue.main.async {
                self.isProcessingConfig = false
                if let error = error {
                    self.restoreResultTitle = "网络下载失败"
                    self.restoreResultMessage = error.localizedDescription
                    self.restoreResultIsSuccess = false
                    self.showingRestoreResult = true
                    return
                }
                guard let data = data, !data.isEmpty else {
                    self.restoreResultTitle = "配置内容为空"
                    self.restoreResultMessage = "从该 URL 未获取到任何内容。"
                    self.restoreResultIsSuccess = false
                    self.showingRestoreResult = true
                    return
                }
                self.processBackupData(data)
            }
        }.resume()
    }

    private func processBackupData(_ rawData: Data) {
        var data = rawData

        // 清除可能存在的 UTF-8 BOM 头 (0xEF, 0xBB, 0xBF)
        if data.count >= 3 && data[0] == 0xEF && data[1] == 0xBB && data[2] == 0xBF {
            data = data.subdata(in: 3..<data.count)
        }

        self.isProcessingConfig = true
        self.processingStatusText = "正在解析并恢复配置..."

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                guard let backup = try? self.parseBackup(from: data) else {
                    // 不是通用备份：交给模块认领（书源、净化规则、影视源等）
                    DispatchQueue.main.async {
                        let messages = ModuleBackupRegistry.shared.restore(payloads: [:], rawBackup: data, merge: true)
                        self.isProcessingConfig = false
                        self.restoreResultTitle = messages.isEmpty ? "无法识别该文件" : "恢复完成"
                        self.restoreResultMessage = messages.isEmpty
                            ? "支持 Gnoix 备份文件或已安装插件的配置 JSON"
                            : messages.joined(separator: "\n")
                        self.restoreResultIsSuccess = !messages.isEmpty
                        self.showingRestoreResult = true
                    }
                    return
                }

                // 切回主线程处理 UI 状态与广播通知
                DispatchQueue.main.async {
                    var summary = AppConfigImportSummary()

                    // 各模块（影视/小说/音乐/定位…）自行恢复自己的数据
                    summary.moduleMessages = ModuleBackupRegistry.shared.restore(
                        payloads: backup.modulePayloads,
                        rawBackup: data,
                        merge: true
                    )

                    // 自定义页面合并
                    if let pages = backup.customWebPages, !pages.isEmpty {
                        let res = self.preferencesManager.mergeCustomWebPages(pages)
                        summary.customWebPagesAdded = res.added
                        summary.customWebPagesUpdated = res.updated
                    }

                    // 用户偏好恢复
                    if let prefs = backup.userPreferences {
                        if let themeStr = prefs.theme, let theme = Theme(rawValue: themeStr) {
                            self.themeManager.setTheme(theme)
                            self.preferencesManager.setTheme(theme)
                        }
                        if let autoPlay = prefs.autoPlay {
                            self.preferencesManager.setAutoPlay(autoPlay)
                        }
                        if let autoFull = prefs.autoFullScreenOnPlay {
                            self.preferencesManager.setAutoFullScreenOnPlay(autoFull)
                        }
                        if let qualityStr = prefs.quality, let quality = VideoQuality(rawValue: qualityStr) {
                            self.preferencesManager.setVideoQuality(quality)
                        }
                        if let launchPageStr = prefs.defaultLaunchPage, let launchPage = AppLaunchPage(rawValue: launchPageStr) {
                            self.preferencesManager.setDefaultLaunchPage(launchPage)
                        }
                        if let orderRaw = prefs.tabBarOrder {
                            let parsedOrder = orderRaw.compactMap { AppLaunchPage(rawValue: $0) }
                            if !parsedOrder.isEmpty {
                                self.preferencesManager.updateTabBarOrder(parsedOrder)
                            }
                        }
                        if let hiddenRaw = prefs.hiddenTabs {
                            let parsedHidden = Set(hiddenRaw.compactMap { AppLaunchPage(rawValue: $0) })
                            for page in AppLaunchPage.allCases where page != .settings {
                                self.preferencesManager.setTabHidden(parsedHidden.contains(page), for: page)
                            }
                        }
                        if let detachedRaw = prefs.detachedTab, let detached = AppLaunchPage(rawValue: detachedRaw) {
                            self.preferencesManager.setDetachedTab(detached)
                        } else if prefs.detachedTab != nil {
                            self.preferencesManager.setDetachedTab(nil)
                        }
                        summary.restoredPreferences = true
                    }

                    self.isProcessingConfig = false

                    // 广播所有界面实时刷新
                    NotificationCenter.default.post(name: NSNotification.Name("BookSourcesChanged"), object: nil)
                    NotificationCenter.default.post(name: NSNotification.Name("BookshelfChanged"), object: nil)
                    NotificationCenter.default.post(name: NSNotification.Name("ContentSourcesChanged"), object: nil)
                    NotificationCenter.default.post(name: Notification.Name("replaceRulesChanged"), object: nil)
                    NotificationCenter.default.post(name: NSNotification.Name("ReplaceRulesChanged"), object: nil)
                    NotificationCenter.default.post(name: NSNotification.Name("CustomWebPagesChanged"), object: nil)
                    NotificationCenter.default.post(name: NSNotification.Name("PlayHistoryChanged"), object: nil)

                    // 弹出专属高质感结果卡片，确保 100% 可见
                    self.restoreResultTitle = "恢复完成"
                    self.restoreResultMessage = summary.description
                    self.restoreResultIsSuccess = true
                    self.showingRestoreResult = true
                }
            } catch {
                DispatchQueue.main.async {
                    self.isProcessingConfig = false
                    self.restoreResultTitle = "恢复失败"
                    self.restoreResultMessage = error.localizedDescription
                    self.restoreResultIsSuccess = false
                    self.showingRestoreResult = true
                }
            }
        }
    }

    private func parseBackup(from data: Data) throws -> AppConfigBackup? {
        let decoder = JSONDecoder()

        // 1. 尝试直接按完整整包配置解码 (Gnoix AppConfigBackup v1 & v2)
        if let backup = try? decoder.decode(AppConfigBackup.self, from: data) {
            return backup
        }

        // 5. 兼容自定义页面列表 [CustomWebPage] 或单个页面
        if let pages = try? decoder.decode([CustomWebPage].self, from: data), !pages.isEmpty {
            return AppConfigBackup(customWebPages: pages)
        }
        if let singlePage = try? decoder.decode(CustomWebPage.self, from: data) {
            return AppConfigBackup(customWebPages: [singlePage])
        }

        return nil
    }

    private var formattedCacheSize: String {
        if storageManager.isScanning && storageManager.overview.totalAppUsageBytes == 0 {
            return "计算中..."
        }
        let safeSize = storageManager.overview.safeCleanableBytes
        if safeSize > 0 {
            return ByteCountFormatter.string(fromByteCount: safeSize, countStyle: .file)
        }
        return preferencesManager.getCacheSize()
    }
    
    private func syncThemeSettings() {
        let currentTheme = themeManager.getCurrentTheme()
        if preferencesManager.preferences.theme != currentTheme {
            preferencesManager.setTheme(currentTheme)
        }
    }

    private struct AppConfigImportSummary {
        var customWebPagesAdded: Int = 0
        var customWebPagesUpdated: Int = 0
        var playHistoryAdded: Int = 0
        var playHistoryUpdated: Int = 0
        var restoredPreferences: Bool = false
        /// 各模块自行恢复后返回的摘要
        var moduleMessages: [String] = []

        var description: String {
            var lines: [String] = []
            lines.append(contentsOf: moduleMessages)
            if customWebPagesAdded > 0 || customWebPagesUpdated > 0 {
                lines.append("自定义页面：新增 \(customWebPagesAdded) / 更新 \(customWebPagesUpdated)")
            }
            if playHistoryAdded > 0 || playHistoryUpdated > 0 {
                lines.append("播放历史记录：已恢复 \(playHistoryAdded + playHistoryUpdated) 条")
            }
            if restoredPreferences {
                lines.append("用户偏好与外观：已恢复")
            }
            if lines.isEmpty {
                return "未在该文件中检测到有效配置项"
            }
            return lines.joined(separator: "\n")
        }
    }
}

private struct DummyBackupCodable: Codable {}

private struct UserPreferencesBackup: Codable {
    var theme: String?
    var autoPlay: Bool?
    var autoFullScreenOnPlay: Bool?
    var quality: String?
    var defaultLaunchPage: String?
    var tabBarOrder: [String]?
    var hiddenTabs: [String]?
    var detachedTab: String?
}


private struct AppConfigBackup: Codable {
    var version: Int = 2
    var exportedAt: TimeInterval = Date().timeIntervalSince1970
    /// 各模块自报的备份片段（moduleID → JSON 字符串）。宿主不认识其内部结构。
    var modulePayloads: [String: String] = [:]
    var customWebPages: [CustomWebPage]? = []
    var userPreferences: UserPreferencesBackup? = nil

    enum CodingKeys: String, CodingKey {
        case version, exportedAt, modulePayloads, customWebPages, userPreferences
    }

    init(
        version: Int = 2,
        exportedAt: TimeInterval = Date().timeIntervalSince1970,
        modulePayloads: [String: String] = [:],
        customWebPages: [CustomWebPage]? = nil,
        userPreferences: UserPreferencesBackup? = nil
    ) {
        self.version = version
        self.exportedAt = exportedAt
        self.modulePayloads = modulePayloads
        self.customWebPages = customWebPages
        self.userPreferences = userPreferences
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.version = (try? container.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        self.exportedAt = (try? container.decodeIfPresent(TimeInterval.self, forKey: .exportedAt)) ?? Date().timeIntervalSince1970
        self.modulePayloads = (try? container.decodeIfPresent([String: String].self, forKey: .modulePayloads)) ?? [:]

        // 容错解析 customWebPages
        var parsedWebPages: [CustomWebPage] = []
        if var unkeyed = try? container.nestedUnkeyedContainer(forKey: .customWebPages) {
            while !unkeyed.isAtEnd {
                if let item = try? unkeyed.decode(CustomWebPage.self) {
                    parsedWebPages.append(item)
                } else {
                    _ = try? unkeyed.decode(DummyBackupCodable.self)
                }
            }
        }
        self.customWebPages = parsedWebPages.isEmpty ? nil : parsedWebPages
        self.userPreferences = try? container.decodeIfPresent(UserPreferencesBackup.self, forKey: .userPreferences)
    }
}

private struct AppConfigBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let raw = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        data = raw
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - 底部导航栏与启动页自定义设置

struct TabBarCustomizationView: View {
    @EnvironmentObject var preferencesManager: UserPreferencesManager
    @EnvironmentObject var themeManager: ThemeManager
    @ObservedObject private var autoSignManager = AutoSignManager.shared
    @State private var editMode: EditMode = .inactive
    @State private var folderStyle: ShellTabLayout.PluginFolderPresentationStyle = ShellTabLayout.PluginFolderPresentationStyle.current

    private var hasCustomPages: Bool {
        !preferencesManager.enabledCustomWebPages.isEmpty
    }

    private var availableTabs: [AppLaunchPage] {
        preferencesManager.availableTabs
    }

    private var installedPluginTabs: [AppLaunchPage] {
        availableTabs.filter { !$0.isHostBuiltIn }
    }

    private var visibleNonSettingsCount: Int {
        availableTabs.filter {
            $0 != .settings && !preferencesManager.isTabHidden($0)
        }.count
    }

    var body: some View {
        List {
            if !installedPluginTabs.isEmpty {
                quickTabPresetSection
            }
            defaultLaunchPageSection
            if UserPreferencesManager.isDetachedTabSupported {
                detachedButtonSection
            }
            folderStyleSection
            tabOrderAndVisibilitySection
            overflowModulesSection
            resetSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle(UserPreferencesManager.isDetachedTabSupported ? "底部导航栏、启动页与独立按钮" : "底部导航栏与启动页")
        .navigationBarTitleDisplayMode(.inline)
        .environment(\.editMode, $editMode)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(editMode.isEditing ? "完成" : "拖拽排序") {
                    withAnimation {
                        editMode = editMode.isEditing ? .inactive : .active
                    }
                }
            }
        }
    }

    // MARK: - 0. 一键场景预设（仅在已安装插件时展示，动态适配任意插件）
    private var quickTabPresetSection: some View {
        let plugins = installedPluginTabs
        let isContainerFocus = !preferencesManager.isTabHidden(.container)
            && plugins.allSatisfy { preferencesManager.isTabHidden($0) }
        let isPluginsOnly = preferencesManager.isTabHidden(.container)
            && plugins.allSatisfy { !preferencesManager.isTabHidden($0) }
        let isAllEnabled = !preferencesManager.isTabHidden(.container)
            && plugins.allSatisfy { !preferencesManager.isTabHidden($0) }

        return Section {
            HStack(spacing: 10) {
                presetCardButton(
                    title: "容器专注",
                    subtitle: "容器 + 设置",
                    icon: "cube.fill",
                    isSelected: isContainerFocus
                ) {
                    applyTabPreset(visible: [.container])
                }

                presetCardButton(
                    title: "仅插件",
                    subtitle: "\(plugins.count) 个扩展",
                    icon: "puzzlepiece.extension.fill",
                    isSelected: isPluginsOnly
                ) {
                    applyTabPreset(visible: Set(plugins))
                }

                presetCardButton(
                    title: "全功能",
                    subtitle: "全部模块",
                    icon: "square.grid.2x2.fill",
                    isSelected: isAllEnabled
                ) {
                    applyTabPreset(visible: Set(plugins + [.container]))
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("一键场景预设")
        } footer: {
            Text("根据你的常用场景一键精简底部导航栏，也可以在下方单独开关与调整顺序。")
        }
    }

    private func presetCardButton(
        title: String,
        subtitle: String,
        icon: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            let gen = UIImpactFeedbackGenerator(style: .light)
            gen.prepare()
            gen.impactOccurred()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                action()
            }
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(isSelected ? .white : themeManager.getAccentColor())
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(isSelected ? .white : .primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundColor(isSelected ? .white.opacity(0.85) : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSelected ? themeManager.getAccentColor() : Color(UIColor.tertiarySystemFill))
            )
        }
        .buttonStyle(.plain)
    }

    private func applyTabPreset(visible: Set<AppLaunchPage>) {
        let configurable = availableTabs.filter { $0 != .settings }
        // 先全部显示目标页，再隐藏非目标页，确保不触发“至少保留一页”拦截
        for page in configurable where visible.contains(page) {
            preferencesManager.setTabHidden(false, for: page)
        }
        for page in configurable where !visible.contains(page) {
            preferencesManager.setTabHidden(true, for: page)
        }
    }

    private var defaultLaunchPageSection: some View {
        Section {
            HStack(spacing: 12) {
                SettingsIconBadge(icon: "house.fill", background: .purple)
                Text("默认启动页")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.primary)
                Spacer()
                Menu {
                    ForEach(availableTabs) { page in
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                preferencesManager.setDefaultLaunchPage(page)
                            }
                        } label: {
                            HStack {
                                Text(displayTitle(for: page))
                                if preferencesManager.effectiveLaunchPage == page {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(displayTitle(for: preferencesManager.effectiveLaunchPage))
                            .font(.system(size: 14))
                            .foregroundColor(.secondary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                }
            }
            .padding(.vertical, 2)
        } header: {
            Text("启动页")
        }
    }

    // MARK: - 1. 底部独立按钮（支持 iOS 18+ iPhone 原生外置按钮）
    private var detachedButtonSection: some View {
        Section {
            Picker(selection: Binding<AppLaunchPage?>(
                get: { preferencesManager.preferences.detachedTab },
                set: { newValue in
                    withAnimation(.easeInOut(duration: 0.25)) {
                        preferencesManager.setDetachedTab(newValue)
                    }
                }
            )) {
                Text("不单独设置（全部在导航栏内）")
                    .tag(AppLaunchPage?.none)
                ForEach(availableTabs) { page in
                    Label(displayTitle(for: page), systemImage: page.unselectedIcon(isCustomCert: autoSignManager.isAdHocDirectSignMode))
                        .tag(Optional(page))
                }
            } label: {
                HStack(spacing: 12) {
                    SettingsIconBadge(icon: "circle.grid.2x1.right.filled", background: .blue)
                    Text("底部独立按钮")
                        .font(.system(size: 15, weight: .medium))
                }
            }
        } header: {
            Text("独立按钮（不在主栏内）")
        } footer: {
            Text("使用 iOS 原生独立按钮机制，将选中的页面作为独立圆形按钮显示在底部导航栏外侧，不占用主导航栏位置。")
        }
    }

    // MARK: - 2.5 溢出文件夹弹出样式（3 种 iOS 原生样式实时切换）
    private var folderStyleSection: some View {
        Section {
            ForEach(ShellTabLayout.PluginFolderPresentationStyle.allCases) { style in
                Button {
                    folderStyle = style
                    ShellTabLayout.PluginFolderPresentationStyle.current = style
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(style.title)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(.primary)
                            Text(style.subtitle)
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        if folderStyle == style {
                            Image(systemName: "checkmark")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.accentColor)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text("文件夹弹出样式")
        } footer: {
            Text("当底部导航栏模块超过 5 个时，第 1 个圆形软件图标将按所选的 iOS 原生样式展开更多模块，切换后立即生效。")
        }
    }

    // MARK: - 3. 底部导航栏显示隐藏与顺序调整
    private var tabOrderAndVisibilitySection: some View {
        Section {
            ForEach(Array(availableTabs.enumerated()), id: \.element.id) { index, page in
                let isHidden = preferencesManager.isTabHidden(page)
                let isDetached = (UserPreferencesManager.isDetachedTabSupported && preferencesManager.preferences.detachedTab == page)
                let isLockedSetting = (page == .settings)
                let isLastVisibleContent = (!isHidden && page != .settings && visibleNonSettingsCount <= 1)

                HStack(spacing: 10) {
                    Image(systemName: page.unselectedIcon(isCustomCert: autoSignManager.isAdHocDirectSignMode))
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(isHidden ? .secondary : themeManager.getAccentColor())
                        .frame(width: 26)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(displayTitle(for: page))
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(isHidden ? .secondary : .primary)

                            if isDetached {
                                Text("独立按钮")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.blue.opacity(0.14))
                                    .foregroundColor(.blue)
                                    .clipShape(Capsule())
                            }
                        }

                        if isLockedSetting {
                            Text("设置页始终保留，不可隐藏")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                    }

                    Spacer()

                    if !editMode.isEditing {
                        HStack(spacing: 4) {
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    preferencesManager.moveTab(page, offset: -1)
                                }
                            } label: {
                                Image(systemName: "chevron.up")
                                    .font(.system(size: 12, weight: .semibold))
                                    .frame(width: 28, height: 28)
                                    .background(Color(UIColor.tertiarySystemFill))
                                    .clipShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled(index == 0)
                            .opacity(index == 0 ? 0.35 : 1)

                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    preferencesManager.moveTab(page, offset: 1)
                                }
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 12, weight: .semibold))
                                    .frame(width: 28, height: 28)
                                    .background(Color(UIColor.tertiarySystemFill))
                                    .clipShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled(index == availableTabs.count - 1)
                            .opacity(index == availableTabs.count - 1 ? 0.35 : 1)
                        }

                        Toggle("", isOn: Binding(
                            get: { !preferencesManager.isTabHidden(page) },
                            set: { isVisible in
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    preferencesManager.setTabHidden(!isVisible, for: page)
                                }
                            }
                        ))
                        .labelsHidden()
                        .disabled(isLockedSetting || isLastVisibleContent)
                    }
                }
                .padding(.vertical, 2)
            }
            .onMove { source, destination in
                preferencesManager.moveTab(from: source, to: destination)
            }
        } header: {
            Text("导航栏显示与顺序")
        } footer: {
            Text("可点击上下箭头或右上角“拖拽排序”自由调整底部导航栏顺序，使用开关控制显示或隐藏。")
        }
    }

    // MARK: - 更多模块（超出底部栏上限）

    private var overflowModulesSection: some View {
        let all = ShellTabLayout.allTabs(hasCustomPages: hasCustomPages)
        let overflow = ShellTabLayout.overflowTabs(from: all)
        return Group {
            if !overflow.isEmpty {
                Section {
                    ForEach(overflow) { page in
                        NavigationLink {
                            overflowModuleDestination(page)
                        } label: {
                            Label {
                                Text(displayTitle(for: page))
                            } icon: {
                                Image(systemName: page.unselectedIcon(isCustomCert: autoSignManager.isAdHocDirectSignMode))
                            }
                        }
                    }
                } header: {
                    Text("更多模块")
                } footer: {
                    Text("底部栏最多显示 \(ShellTabLayout.maxBarItems) 个入口（含设置）。这些模块不会占用底部栏，可从这里直接打开。")
                }
            }
        }
    }

    @ViewBuilder
    private func overflowModuleDestination(_ page: AppLaunchPage) -> some View {
        if let module = ModuleRegistry.shared.instance(for: page.rawValue) {
            module.makeRootView(context: ShellModuleContextStore.shared.context(for: page.rawValue))
                .environmentObject(themeManager)
        } else {
            ModuleUnavailableView(moduleID: page.rawValue, isRegistered: false)
        }
    }

    // MARK: - 4. 恢复默认
    private var resetSection: some View {
        Section {
            Button(role: .destructive) {
                withAnimation(.easeInOut(duration: 0.25)) {
                    preferencesManager.resetTabBarCustomization()
                }
            } label: {
                HStack {
                    Spacer()
                    Text("恢复默认导航栏布局")
                        .font(.system(size: 15, weight: .medium))
                    Spacer()
                }
            }
        }
    }

    private func displayTitle(for page: AppLaunchPage) -> String {
        switch page {
        case .container:
            return autoSignManager.isAdHocDirectSignMode ? "自签" : "容器"
        default:
            return page.displayName
        }
    }
}

// MARK: - 桌面图标切换页
private enum GnoixAppIconOption: String, CaseIterable, Identifiable {
    case primary = ""
    case classicBlue = "GnoixClassicBlue"
    case whiteCobalt = "GnoixWhiteCobalt"
    case obsidianDark = "GnoixObsidianDark"
    case auroraGlass = "GnoixAuroraGlass"

    var id: String { rawValue }

    var alternateIconName: String? {
        rawValue.isEmpty ? nil : rawValue
    }

    var title: String {
        switch self {
        case .primary: return "绕路 G 经典"
        case .classicBlue: return "经典钴蓝"
        case .whiteCobalt: return "极简白瓷"
        case .obsidianDark: return "暗夜黑曜"
        case .auroraGlass: return "极光紫青"
        }
    }

    var subtitle: String {
        switch self {
        case .primary: return "原版影音书核心与侧载绕路 G 环"
        case .classicBlue: return "深邃饱满品牌钴蓝"
        case .whiteCobalt: return "纯白底配冰蓝玻璃"
        case .obsidianDark: return "深空黑曜适配暗色桌面"
        case .auroraGlass: return "靛紫薄荷渐变玻璃"
        }
    }

    var previewResourceName: String {
        switch self {
        case .primary: return "icon-60@3x"
        case .classicBlue: return "icon-classic-blue@3x"
        case .whiteCobalt: return "icon-white-cobalt@3x"
        case .obsidianDark: return "icon-obsidian-dark@3x"
        case .auroraGlass: return "icon-aurora-glass@3x"
        }
    }

    static var currentDisplayName: String {
        let current = UIApplication.shared.alternateIconName ?? ""
        return (Self(rawValue: current) ?? .primary).title
    }

    static var currentPreviewUIImage: UIImage? {
        let current = UIApplication.shared.alternateIconName ?? ""
        let option = Self(rawValue: current) ?? .primary
        if let path = Bundle.main.path(forResource: option.previewResourceName, ofType: "png") {
            return UIImage(contentsOfFile: path)
        }
        return nil
    }
}

private struct GnoixAppIconPickerView: View {
    @State private var selectedIconName: String = UIApplication.shared.alternateIconName ?? ""
    @State private var errorMessage: String?

    var body: some View {
        List {
            Section {
                ForEach(GnoixAppIconOption.allCases) { option in
                    Button {
                        applyIcon(option)
                    } label: {
                        HStack(spacing: 14) {
                            if let path = Bundle.main.path(forResource: option.previewResourceName, ofType: "png"),
                               let uiImage = UIImage(contentsOfFile: path) {
                                Image(uiImage: uiImage)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 52, height: 52)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                                    )
                            } else {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.blue.opacity(0.15))
                                    .frame(width: 52, height: 52)
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                Text(option.title)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundColor(.primary)
                                Text(option.subtitle)
                                    .font(.system(size: 13))
                                    .foregroundColor(.secondary)
                            }

                            Spacer()

                            if selectedIconName == option.rawValue {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 20))
                                    .foregroundColor(.blue)
                            }
                        }
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("切换后桌面图标将立即更新；部分系统或容器环境中可能需要返回桌面稍候片刻生效。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("桌面图标")
        .navigationBarTitleDisplayMode(.inline)
        .alert("切换图标失败", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("确定", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func applyIcon(_ option: GnoixAppIconOption) {
        guard UIApplication.shared.supportsAlternateIcons else {
            errorMessage = "当前系统不支持切换桌面图标。"
            return
        }
        guard selectedIconName != option.rawValue else { return }
        UIApplication.shared.setAlternateIconName(option.alternateIconName) { error in
            DispatchQueue.main.async {
                if let error {
                    errorMessage = error.localizedDescription
                } else {
                    selectedIconName = option.rawValue
                }
            }
        }
    }
}

// MARK: - 独立观察系统日志的轻量子行（避免日志更新触发整个 SettingsView 重绘）
private struct SettingsSystemLogRow: View {
    @ObservedObject private var systemLogManager = SystemLogManager.shared

    var body: some View {
        NavigationLink {
            SystemLogView()
        } label: {
            HStack(spacing: 12) {
                GnoixSoftIconBadge(icon: "terminal.fill", color: .gray, size: 32, iconSize: 14, cornerRadius: 9)
                Text("系统运行日志")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.primary)
                Spacer()
                if systemLogManager.hasLastCrash {
                    HStack(spacing: 4) {
                        Circle().fill(Color.red).frame(width: 7, height: 7)
                        Text("上次有闪退")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.red)
                    }
                } else {
                    Text("\(systemLogManager.logs.count) 条")
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundColor(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(Color(UIColor.tertiaryLabel))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11.5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 关于 Gnoix 与更新设置二级页
private struct AboutGnoixView: View {
    @ObservedObject private var updateService = AppUpdateService.shared

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    SettingsIconBadge(icon: "info.circle.fill", background: .blue)
                    Text("当前版本")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.primary)
                    Spacer()
                    Text("v\(updateService.currentVersion)")
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundColor(.secondary)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        SettingsIconBadge(icon: "arrow.triangle.branch", background: .indigo)
                        Text("更新通道")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.primary)
                        Spacer()
                        Picker("更新通道", selection: $updateService.updateChannel) {
                            ForEach(UpdateChannel.allCases) { channel in
                                Text(channel.title).tag(channel)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 160)
                    }

                    Text(updateService.updateChannel == .beta ? "🧪 测试版：通过 Cloudflare 全球极速云优先检查最新测试构建。" : "☁️ 正式版：通过 Cloudflare 全球极速云直连检查稳定发布包。")
                        .font(.system(size: 11))
                        .foregroundColor(updateService.updateChannel == .beta ? .orange : .secondary)
                }
                .padding(.vertical, 2)

                HStack(spacing: 12) {
                    SettingsIconBadge(icon: "sparkle.magnifyingglass", background: .teal)
                    Toggle("自动检查新版本", isOn: $updateService.isAutoCheckEnabled)
                        .font(.system(size: 15, weight: .medium))
                }

                Button {
                    Task {
                        await updateService.checkForUpdates(isManual: true)
                    }
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(icon: "arrow.clockwise.circle.fill", background: .green)
                        Text(updateService.updateChannel == .beta ? "检查测试版更新" : "立即检查更新")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.primary)
                        Spacer()
                        if updateService.isChecking {
                            ProgressView()
                                .scaleEffect(0.8)
                        } else if updateService.hasNewVersion {
                            HStack(spacing: 5) {
                                Circle().fill(Color.red).frame(width: 7, height: 7)
                                Text("新版 v\(updateService.updateInfo?.version ?? "")")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(.red)
                            }
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                        }
                    }
                }
                .disabled(updateService.isChecking || updateService.isDownloading)
            } header: {
                Text("版本与更新")
            }

            Section {
                HStack(spacing: 12) {
                    SettingsIconBadge(icon: "person.2.fill", background: .purple)
                    Text("开发者")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.primary)
                    Spacer()
                    Text("Gnoix 团队")
                        .foregroundColor(.secondary)
                }

                Button {
                    GitHubIssueReporter.openNewIssue()
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(icon: "ladybug.fill", background: .red)
                        Text("GitHub Issue 反馈")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.primary)
                        Spacer()
                        Text("提交问题")
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.secondary.opacity(0.6))
                    }
                }

                Link(destination: GnoixGitHubLinks.repositoryURL) {
                    HStack(spacing: 12) {
                        SettingsIconBadge(icon: "chevron.left.forwardslash.chevron.right", background: .black)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("GitHub 开源仓库")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(.primary)
                            Text("oilycn/Gnoix · 源码、Issue 与 Release")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Link(destination: URL(string: "https://update.gnoix.com/version.json")!) {
                    HStack(spacing: 12) {
                        SettingsIconBadge(icon: "cloud.fill", background: .orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("官方极速更新云")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(.primary)
                            Text("Cloudflare R2 强力驱动，免翻墙全球秒级直连")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Link(destination: URL(string: AppUpdateService.telegramChannelURL)!) {
                    HStack(spacing: 12) {
                        SettingsIconBadge(icon: "paperplane.fill", background: .blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Telegram 发布频道")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(.primary)
                            Text("关注发布频道获取最新版本文字通告")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Text("@\(updateService.telegramChannelName)")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.secondary)
                        Image(systemName: "arrow.up.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            } header: {
                Text("社区与反馈")
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "hand.raised.fill")
                            .font(.system(size: 13))
                            .foregroundColor(.orange)
                        Text("免责声明")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.primary)
                    }

                    Text("1. 本软件为开源 iOS 应用自签、沙盒容器与可扩展插件宿主工具，仅供个人技术研究与学习交流使用。\n2. 本软件宿主自身不包含也不分发任何第三方内容与商业插件，所有 IPA 安装包、签名凭证及扩展插件均由使用者自行提供与导入。\n3. 用户在使用本软件及第三方扩展插件时所产生的任何合规问题与法律责任，均由使用者自行承担，与本软件及其开发团队无关。\n4. 如涉及第三方应用或插件的权益问题，请联系对应的提供方处理。")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .lineSpacing(3.5)
                }
                .padding(.vertical, 4)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("关于 Gnoix")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Preview
struct SettingsView_Previews: PreviewProvider {
    static var previews: some View {
        SettingsView()
            .environmentObject(ThemeManager.shared)
            .environmentObject(UserPreferencesManager.shared)
    }
}

