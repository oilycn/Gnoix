import SwiftUI
import GnoixPluginKit
import UniformTypeIdentifiers

/// 统一管理的 Sheet 枚举，彻底杜绝控制器冲突和 Alert 丢弃问题
enum AutoSignActiveSheet: Identifiable {
    case setupWizard
    case shortcutsHelp
    case twoFactorInput
    case teamPicker
    case certReuseDecision
    case shareSheet(url: URL)
    case healthCheck
    case appleLogin
    case editUDID
    case editAnisette
    case importCustomCert
    case settingsSheet
    case registeredAppIDs
    case cloudCertificates
    case otaSettings
    case exportP12
    case sandboxSettings
    
    var id: String {
        switch self {
        case .setupWizard: return "setupWizard"
        case .shortcutsHelp: return "shortcutsHelp"
        case .twoFactorInput: return "twoFactorInput"
        case .teamPicker: return "teamPicker"
        case .certReuseDecision: return "certReuseDecision"
        case .shareSheet(let u): return "shareSheet_\(u.path)"
        case .healthCheck: return "healthCheck"
        case .appleLogin: return "appleLogin"
        case .editUDID: return "editUDID"
        case .editAnisette: return "editAnisette"
        case .importCustomCert: return "importCustomCert"
        case .settingsSheet: return "settingsSheet"
        case .registeredAppIDs: return "registeredAppIDs"
        case .cloudCertificates: return "cloudCertificates"
        case .otaSettings: return "otaSettings"
        case .exportP12: return "exportP12"
        case .sandboxSettings: return "sandboxSettings"
        }
    }
}

/// 系统分享控制器（仅在用户主动点击「导出 IPA」时使用，深度适配 iPhone Duo 展开大屏与 iPad Popover）
struct ShareSheetView: UIViewControllerRepresentable {
    let activityItems: [Any]
    
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let window = scenes.first(where: { $0.activationState == .foregroundActive })?.windows.first(where: { $0.isKeyWindow })
                ?? scenes.first?.windows.first
            if let window = window {
                popover.sourceView = window.rootViewController?.view ?? window
                popover.sourceRect = CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
        }
        return controller
    }
    
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}



/// 现代化极简高质感自签与沙盒应用管理主界面
struct AutoSignView: View {
    @ObservedObject private var manager = AutoSignManager.shared
    @ObservedObject private var containerManager = GnoixContainerManager.shared
    @ObservedObject private var multitaskManager = GnoixMultitaskManager.shared
    @ObservedObject private var marketDownloadManager = IPAMarketDownloadManager.shared
    @ObservedObject private var categoryManager = ContainerCategoryManager.shared
    @AppStorage("gnoix_container_minimal_mode_v1") private var isMinimalMode: Bool = false
    
    @State private var activeSheet: AutoSignActiveSheet? = nil
    @State private var renewingAppID: String? = nil
    @State private var activeModal: CustomModalType? = nil
    @State private var showingImagePicker: Bool = false
    @State private var selectedAppForIconChange: SideloadedApp? = nil
    @State private var customSelectedImage: UIImage? = nil
    @State private var selectedAppForDetail: SideloadedApp? = nil
    @State private var appToUninstall: SideloadedApp? = nil
    @State private var appToDeactivate: SideloadedApp? = nil
    @State private var appPendingSlotSwap: SideloadedApp? = nil
    @State private var isRenewingAll: Bool = false
    
    // 沙盒容器相关状态
    @State private var showingContainerPicker: Bool = false
    @State private var pendingContainerIPAURL: URL? = nil
    @State private var matchingContainerApp: ContainerAppItem? = nil
    @State private var showingContainerInstallModeDialog: Bool = false
    @State private var targetOverwriteContainerApp: ContainerAppItem? = nil
    @State private var selectedContainerAppForDetail: ContainerAppItem? = nil
    @State private var containerAppToDelete: ContainerAppItem? = nil
    @State private var cachedCertDiagnosis: ContainerCertDiagnosis? = nil
    @State private var showingBootLogSheet: Bool = false
    @State private var showingReorderSheet: Bool = false
    @State private var showingMCPControlSheet: Bool = false
    @State private var bootLogContent: String = ""
    @State private var bootLogTitle: String = "沙盒启动诊断日志"
    @State private var currentLogFilename: String = "container_boot.log"
    @State private var hasCopiedLog: Bool = false
    @State private var showingContainerCertImport: Bool = false
    @State private var hasAttemptedJITLessCertSyncOnAppear: Bool = false
    @State private var showingIPAMarket: Bool = false
    @State private var showingDownloadCenter: Bool = false
    @State private var showingSponsorSheet: Bool = false
    @AppStorage("gnoix_onboarding_completed_v1") private var hasCompletedOnboarding: Bool = false
    @State private var hasSkippedExternalCertOnboarding: Bool = false
    @State private var showingFullScreenOnboarding: Bool = false
    @AppStorage("gnoix_host_id_migration_seen_v1") private var hasSeenHostIdMigration: Bool = false
    @AppStorage("gnoix_dismiss_host_identity_migration") private var dismissHostIdentityMigration: Bool = false
    @State private var showingHostIdMigration: Bool = false
    @State private var showingCategoryManageSheet: Bool = false
    @State private var searchText: String = ""
    @State private var showingAddCategoryAlert: Bool = false
    @State private var newCategoryName: String = ""
    @ObservedObject private var marketService = IPAMarketService.shared

    /// 宿主 Bundle ID 与规范 ID 不一致时的提示条
    private var hostIdentityBanner: some View {
        HStack(spacing: 8) {
            Button {
                showingHostIdMigration = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("建议把宿主 ID 规范化为 \(GnoixHostIdentity.canonicalBundleID ?? "")")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text("当前：\(GnoixHostIdentity.currentBundleID) · 避免反复新建 App ID 占用周配额")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)

            Button {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                    dismissHostIdentityMigration = true
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .padding(6)
                    .background(Color.secondary.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
    }
    
    private func refreshCachedCertDiagnosis() {
        cachedCertDiagnosis = containerManager.diagnoseCertificate()
    }

    /// 沙盒免 JIT 证书一键同步（未配置 / 不匹配都走这一条）
    private func runSandboxCertOneClickSync() {
        guard !containerManager.isProcessing && !manager.isProcessing else { return }
        Task {
            let res = await containerManager.syncCertificateWithAutoHostResignFallback()
            await MainActor.run {
                containerManager.alertMessage = res.message
                containerManager.showingAlert = true
                if !res.success {
                    containerManager.showingCertDiagnosisSheet = true
                }
            }
        }
    }

    private var requiresForcedOnboarding: Bool {
        if manager.isHostRunningUnderExternalBootstrapCert && !hasSkippedExternalCertOnboarding {
            return true
        }
        if !hasCompletedOnboarding && (manager.pairingFile == nil || (!manager.isLoggedInApple && manager.config.appleID.isEmpty)) {
            return true
        }
        return false
    }
    
    private var marketUpdateCount: Int {
        MarketAppInstallHelper.filterAppsWithUpdate(
            from: marketService.apps,
            containerApps: containerManager.installedApps,
            sideloadedApps: manager.sideloadedApps
        ).count
    }
    
    private var displayedSideloadedApps: [SideloadedApp] {
        let selectedCat = categoryManager.selectedFilterCategory
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // 搜索非空时自动跨分类检索桌面自签；无搜索词时仅在"ID签名"分类展示
        guard selectedCat == "ID签名" || !q.isEmpty else {
            return []
        }
        var apps = manager.sideloadedApps
        if !q.isEmpty {
            apps = apps.filter { app in
                app.appName.lowercased().contains(q) ||
                app.bundleID.lowercased().contains(q)
            }
        }
        // 活跃应用置顶，已休眠 (Inactive) 应用整齐排在下方
        let active = apps.filter { !$0.isInactive }
        let inactive = apps.filter { $0.isInactive }
        return active + inactive
    }
    
    private var displayedContainerApps: [ContainerAppItem] {
        let selectedCat = categoryManager.selectedFilterCategory
        // 选中"ID签名"，则不显示沙盒容器应用
        if selectedCat == "ID签名" {
            return []
        }
        var apps = categoryManager.filterApps(containerManager.installedApps)
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            apps = apps.filter { app in
                app.name.lowercased().contains(q) ||
                app.bundleId.lowercased().contains(q) ||
                app.version.lowercased().contains(q)
            }
        }
        return apps
    }
    
    var body: some View {
        ZStack {
            if requiresForcedOnboarding {
                Color(UIColor.systemGroupedBackground)
                    .ignoresSafeArea()
            } else {
                ScrollView {
                    VStack(spacing: 16) {
                        if GnoixHostIdentity.needsMigration && !dismissHostIdentityMigration {
                            hostIdentityBanner
                        }
                        
                        if isMinimalMode {
                            minimalModeContent
                        } else {
                            unifiedListContent
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 12)
                }
                .refreshable {
                    manager.refreshCertInfo()
                    manager.cleanAndDeduplicateApps()
                    containerManager.scanInstalledApps(force: true)
                    refreshCachedCertDiagnosis()
                }
                .gnoixSoftTopScrollEdge()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 浮动灵动岛风格进度条悬浮层：独立于列表布局，完全不挤压推移下方内容 (零位移)
        .overlay(alignment: .top) {
            Group {
                if manager.isProcessing {
                    floatingProcessingBanner(
                        text: manager.statusMessage,
                        progress: manager.progress,
                        tintColor: .accentColor
                    )
                } else if containerManager.isProcessing {
                    floatingProcessingBanner(
                        text: containerManager.progressText,
                        progress: containerManager.progressValue,
                        tintColor: .green
                    )
                } else if marketDownloadManager.isAnyTaskRunning, let title = marketDownloadManager.activeTaskTitle {
                    Button {
                        let gen = UIImpactFeedbackGenerator(style: .medium)
                        gen.prepare()
                        gen.impactOccurred()
                        showingDownloadCenter = true
                    } label: {
                        floatingProcessingBanner(
                            text: title,
                            progress: marketDownloadManager.activeTaskProgress,
                            tintColor: .purple
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 8)
            .animation(.spring(response: 0.38, dampingFraction: 0.8), value: manager.isProcessing || containerManager.isProcessing || marketDownloadManager.isAnyTaskRunning)
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle(LocalizedStringKey("容器"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showingIPAMarket = true
                } label: {
                    Image(systemName: "storefront")
                        .font(.system(size: 15, weight: .semibold))
                        .overlay(alignment: .topTrailing) {
                            if marketUpdateCount > 0 {
                                Circle()
                                    .fill(Color.red)
                                    .frame(width: 7, height: 7)
                                    .overlay(Circle().stroke(Color(UIColor.systemBackground), lineWidth: 1.2))
                                    .offset(x: 3, y: -2)
                            }
                        }
                }
            }
            
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                // 0. 视图切换（网格图标 / 卡片列表）
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                        isMinimalMode.toggle()
                    }
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } label: {
                    Image(systemName: isMinimalMode ? "list.bullet" : "square.grid.2x2")
                        .font(.system(size: 14.5, weight: .semibold))
                }
                
                // 1. 安装/导入操作菜单
                Menu {
                    Button {
                        pickLocalIPAForInstall()
                    } label: {
                        Label("导入本地 IPA", systemImage: "doc.badge.plus")
                    }
                    
                    Button {
                        manager.showingInstallFromURLInput = true
                    } label: {
                        Label("从 URL 下载安装", systemImage: "link.badge.plus")
                    }
                } label: {
                    Image(systemName: "plus.app")
                        .font(.system(size: 15, weight: .semibold))
                }
                
                // 2. 自签与高级设置入口 (直达自签设置面板，日志与体检统一在设置内查阅)
                Button {
                    activeSheet = .settingsSheet
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 15, weight: .semibold))
                }
            }
        }
        // 统一单点 Sheet 管理
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .setupWizard:
                GnoixSetupWizardView()
            case .shortcutsHelp:
                ShortcutsHelpView()
            case .appleLogin:
                AppleLoginSheetView()
            case .editUDID:
                EditUDIDSheetView()
            case .editAnisette:
                EditServerURLCard(
                    initialURL: manager.config.anisetteServerURL,
                    initialClientInfo: manager.config.clientInfo,
                    initialUserAgent: manager.config.userAgent,
                    initialMode: manager.config.anisetteMode,
                    onSave: { newURL, newClientInfo, newUserAgent, newMode, testNow in
                        manager.config.anisetteServerURL = newURL
                        manager.config.clientInfo = newClientInfo
                        manager.config.userAgent = newUserAgent
                        manager.config.anisetteMode = newMode
                        manager.saveConfig()
                        activeSheet = nil
                        if testNow {
                            performServerConnectionTest()
                        }
                    },
                    onDismiss: {
                        activeSheet = nil
                    }
                )
            case .shareSheet(let url):
                ShareSheetView(activityItems: [url])
            case .twoFactorInput:
                TwoFactorSheetView(manager: manager)
            case .teamPicker:
                TeamPickerSheetView(
                    teams: manager.pendingTeamChoices,
                    selectedTeamID: manager.rememberedTeamIDForCurrentAccount,
                    onSelect: { team in manager.completeTeamSelection(team) },
                    onCancel: { manager.cancelTeamSelection() }
                )
            case .certReuseDecision:
                CertReuseDecisionSheetView()
            case .healthCheck:
                HealthCheckSheetView()
            case .importCustomCert:
                CustomCertImportSheetView()
            case .settingsSheet:
                ContainerSettingsHubView(
                    initialTab: (!manager.isLoggedInApple && !manager.hasCustomCertificate) ? .signing : .sandbox,
                    activeSheet: $activeSheet,
                    activeModal: $activeModal,
                    onTestAnisette: performServerConnectionTest
                )
            case .registeredAppIDs:
                NavigationStack {
                    RegisteredAppIDsDetailView()
                }
            case .cloudCertificates:
                CloudCertificatesSheetView()
            case .otaSettings:
                OTASettingsSheetView()
            case .exportP12:
                ExportContainerP12SheetView()
            case .sandboxSettings:
                ContainerSettingsHubView(
                    initialTab: .sandbox,
                    activeSheet: $activeSheet,
                    activeModal: $activeModal,
                    onTestAnisette: performServerConnectionTest
                )
            }
        }
        .onChange(of: manager.showingTwoFactorInput) { show in
            handleShowingTwoFactorChange(show)
        }
        .onChange(of: manager.showingTeamPicker) { show in
            handleShowingTeamPickerChange(show)
        }
        .onChange(of: manager.showingCertReuseDecision) { show in
            handleShowingCertReuseDecisionChange(show)
        }
        .onChange(of: manager.showingAlert) { show in
            if show {
                let msg = manager.alertMessage
                manager.showingAlert = false
                // 任何路径触发 7460（云端证书已达上限）一律不弹死胡同报错，直接打开云端证书列表由用户选择撤销或暂不撤销
                if msg.contains("7460") || msg.contains("Maximum number of certificates") {
                    manager.presentCloudCertificatesFor7460()
                    return
                }
                // 证书复用决策待处理时吞掉普通失败提示：本次失败已转入决策弹窗，避免双弹窗抢占呈现（证书专题第 2 步）
                if manager.showingCertReuseDecision || manager.pendingCertReuseContext != nil {
                    return
                }
                // 若当前处于极客签名控制台窗口且任务仍在进行中，暂保留在控制台；一旦任务已结束，必须立即呈现结束弹窗，绝不造成卡死假象
                if case .signingConsole = activeModal {
                    if manager.isProcessing {
                        return
                    }
                }
                let isSuccess = msg.contains("成功") || msg.contains("🎉")
                let title = isSuccess ? "操作成功" : "提示信息"
                // 🌟 如果此时还有登录、设置或应用详情弹窗覆盖在顶层，先自动收起顶层 Sheet 以避免弹窗被遮挡
                let hadOpenSheet = (activeSheet != nil || selectedAppForDetail != nil || selectedContainerAppForDetail != nil)
                if activeSheet != nil { activeSheet = nil }
                if selectedAppForDetail != nil { selectedAppForDetail = nil }
                if selectedContainerAppForDetail != nil { selectedContainerAppForDetail = nil }
                let delay = hadOpenSheet ? 0.35 : 0.15
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        activeModal = .alert(title: title, message: msg, isSuccess: isSuccess)
                    }
                }
            }
        }
        .onChange(of: manager.showingCloudCertificatesFor7460) { show in
            guard show else { return }
            manager.showingCloudCertificatesFor7460 = false
            // 收起正在覆盖的弹窗或已结束的控制台，直接展示云端证书选择列表
            if case .alert = activeModal {
                activeModal = nil
            } else if case .signingConsole = activeModal, !manager.isProcessing {
                activeModal = nil
            }
            let isAlreadyCloudCertSheet: Bool = {
                if case .cloudCertificates = activeSheet { return true }
                return false
            }()
            let hadOtherSheet = (activeSheet != nil && !isAlreadyCloudCertSheet)
                || selectedAppForDetail != nil
                || selectedContainerAppForDetail != nil
            if activeSheet != nil && !isAlreadyCloudCertSheet { activeSheet = nil }
            if selectedAppForDetail != nil { selectedAppForDetail = nil }
            if selectedContainerAppForDetail != nil { selectedContainerAppForDetail = nil }
            let delay = hadOtherSheet ? 0.35 : 0.10
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                activeSheet = .cloudCertificates
            }
        }
        .onChange(of: containerManager.hasJITLessCertificate) { _ in
            refreshCachedCertDiagnosis()
        }
        .onChange(of: manager.hasCustomCertificate) { _ in
            refreshCachedCertDiagnosis()
        }
        .onChange(of: manager.certInfo.daysRemaining) { _ in
            refreshCachedCertDiagnosis()
        }
        .onChange(of: containerManager.isProcessing) { processing in
            if !processing {
                refreshCachedCertDiagnosis()
            }
        }
        .onChange(of: containerManager.showingAlert) { show in
            if show {
                let msg = containerManager.alertMessage
                containerManager.showingAlert = false
                let isSuccess = msg.contains("成功") || msg.contains("🎉")
                let title = isSuccess ? "沙盒操作成功" : "沙盒提示"
                let hadOpenSheet = (activeSheet != nil || selectedAppForDetail != nil || selectedContainerAppForDetail != nil)
                if activeSheet != nil { activeSheet = nil }
                if selectedAppForDetail != nil { selectedAppForDetail = nil }
                if selectedContainerAppForDetail != nil { selectedContainerAppForDetail = nil }
                let delay = hadOpenSheet ? 0.35 : 0.15
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        activeModal = .alert(title: title, message: msg, isSuccess: isSuccess)
                    }
                }
            }
        }
        .overlay(
            ModernModalHostView(
                activeModal: $activeModal,
                onLogoutAppleID: {
                    manager.logoutAppleID()
                },
                onSaveServerURL: { newURL, newClientInfo, newUserAgent, newMode, testNow in
                    manager.config.anisetteServerURL = newURL
                    manager.config.clientInfo = newClientInfo
                    manager.config.userAgent = newUserAgent
                    manager.config.anisetteMode = newMode
                    manager.saveConfig()
                    if testNow {
                        performServerConnectionTest()
                    }
                },
                onSaveManifestURL: { newURL in
                    OTAInstallerService.shared.manifestServerURL = newURL
                },
                onRetestServer: {
                    performServerConnectionTest()
                },
                onInstallToSpringboard: {
                    if let app = manager.lastSignedApp {
                        Task {
                            if manager.hasCustomCertificate {
                                manager.logSigning(">>> [本地 OTA] 检测到 1 年独立证书，启动本地极速 OTA 写入主屏幕...")
                                let res = manager.installExistingAppViaOTA(app)
                                manager.logSigning(res.success ? ">>> 🎉 \(res.message)" : ">>> ⚠️ \(res.message)")
                            } else {
                                manager.logSigning(">>> 正在启动通道准备写入《\(app.appName)》...")
                                let res = await manager.installExistingAppToSpringboard(app)
                                manager.logSigning(res.success ? ">>> 🎉 安装完成！应用已成功写入主屏幕！" : ">>> ⚠️ \(res.message)")
                            }
                        }
                    }
                },
                onExportSignedIPA: { url in
                    activeModal = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        activeSheet = .shareSheet(url: url)
                    }
                }
            )
        )
        .onReceive(NotificationCenter.default.publisher(for: GnoixNavNotification.containerOpenMarket)) { _ in
            showingIPAMarket = true
        }
        .onReceive(NotificationCenter.default.publisher(for: GnoixNavNotification.containerOpenWizard)) { _ in
            activeSheet = .setupWizard
        }
        .onReceive(NotificationCenter.default.publisher(for: GnoixNavNotification.containerOpenSettings)) { _ in
            activeSheet = .settingsSheet
        }
        .onReceive(NotificationCenter.default.publisher(for: GnoixNavNotification.containerImportLocalIPA)) { _ in
            pickLocalIPAForInstall()
        }
        .onReceive(NotificationCenter.default.publisher(for: GnoixNavNotification.containerScanSandbox)) { _ in
            scanSandboxDirectoryForQuickImport()
        }
        .onReceive(NotificationCenter.default.publisher(for: GnoixNavNotification.containerInstallFromURL)) { _ in
            manager.showingInstallFromURLInput = true
        }
        // 🌟 蜂窝网络断网卡点交互弹窗 (类似 WLOC：引导用户下拉控制中心关闭蜂窝并感知断网注入)
        .overlay {
            if manager.cellularGlitchStep != .idle {
                CellularGlitchModalView()
                    .zIndex(999)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }
        }
        // 🌟 本地 / 外部打开 IPA 安装目标选择器 (沙盒容器 vs 自签主屏幕 二选一弹窗)
        .overlay {
            if manager.showingInstallTargetPicker, let ipaURL = manager.pendingInstallLocalIPA {
                InstallTargetPickerModal(
                    title: manager.pendingInstallLocalMetadata?.appName ?? ipaURL.lastPathComponent,
                    subtitle: manager.pendingInstallLocalMetadata != nil ? "版本: \(manager.pendingInstallLocalMetadata!.version)" : "选择安装方式",
                    iconImage: manager.pendingInstallLocalMetadata?.iconImage,
                    iconURL: nil,
                    onDismiss: {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            manager.showingInstallTargetPicker = false
                            manager.pendingInstallLocalIPA = nil
                            manager.pendingInstallLocalMetadata = nil
                        }
                    },
                    onSelectTarget: { target in
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            manager.showingInstallTargetPicker = false
                        }
                        let targetURL = ipaURL
                        let meta = manager.pendingInstallLocalMetadata
                        manager.pendingInstallLocalIPA = nil
                        manager.pendingInstallLocalMetadata = nil
                        
                        switch target {
                        case .sandbox:
                            Task {
                                let (success, message) = await containerManager.installIPAIntoContainer(ipaURL: targetURL)
                                await MainActor.run {
                                    containerManager.alertMessage = message
                                    containerManager.showingAlert = true
                                    containerManager.scanInstalledApps(force: true)
                                }
                            }
                        case .springboard:
                            // 核心前置拦截：若未导入配对文件或未开 VPN，直接弹出明确提示弹窗，绝不进入控制台转圈造成卡死假象
                            if !manager.hasCustomCertificate {
                                if manager.pairingFile == nil || !manager.pairingFile!.hasValidCredentials {
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                            activeModal = .alert(
                                                title: "缺少配对文件",
                                                message: "未检测到有效设备配对文件！\n\nApple ID 签名安装到桌面需要与本地 iOS 核心通信。请先在【自动签名】中导入您的设备配对文件 (.mobiledevicepairing 或 .plist) 后再进行安装。",
                                                isSuccess: false
                                            )
                                        }
                                    }
                                    return
                                }
                                if !LoopbackVPNManager.shared.is10_7_LoopbackActive {
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                            activeModal = .alert(
                                                title: "本地 VPN 未开启",
                                                message: "未检测到本地通信 VPN 通道！\n\nApple ID 签名安装需要本地设备回环通道 (10.7.0.1)。请前往「系统设置 - VPN」开启回环 VPN (如 LocalDevVPN / WireGuard) 后再尝试安装，避免造成超时卡死假象。",
                                                isSuccess: false
                                            )
                                        }
                                    }
                                    return
                                }
                            }
                            
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                    activeModal = .signingConsole(appName: meta?.appName ?? targetURL.lastPathComponent)
                                }
                                Task {
                                    let res = await manager.installExternalIPA(url: targetURL)
                                    if !res.success {
                                        await MainActor.run {
                                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                                activeModal = .alert(title: "安装未完成", message: res.message, isSuccess: false)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                )
                .zIndex(995)
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
        }
        // 🌟 从 URL 安装 IPA 的输入弹窗
        .overlay {
            if manager.showingInstallFromURLInput {
                InstallFromURLModal(
                    isPresented: $manager.showingInstallFromURLInput,
                    onConfirmURL: { validURL in
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            manager.prepareInstallFromURL(validURL)
                        }
                    }
                )
                .zIndex(996)
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
        }
        // 🌟 从 URL 安装 IPA 的目标选择弹窗 (沙盒容器 vs 自签主屏幕 二选一弹窗)
        .overlay {
            if manager.showingURLInstallTargetPicker, let targetApp = manager.pendingInstallURLApp {
                InstallTargetPickerModal(
                    title: targetApp.title,
                    subtitle: "网络 IPA 下载安装",
                    iconImage: nil,
                    iconURL: nil,
                    onDismiss: {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            manager.showingURLInstallTargetPicker = false
                            manager.pendingInstallURLApp = nil
                        }
                    },
                    onSelectTarget: { target in
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            manager.showingURLInstallTargetPicker = false
                        }
                        marketDownloadManager.startDownloadAndInstall(app: targetApp, destination: target)
                        manager.pendingInstallURLApp = nil
                    }
                )
                .zIndex(997)
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
        }
        .sheet(isPresented: $showingCategoryManageSheet) {
            ContainerCategoryManageSheet()
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: manager.cellularGlitchStep)
        .onChange(of: manager.showingPairingPicker) { show in
            if show {
                manager.showingPairingPicker = false
                activeModal = nil
                DocumentPickerHelper.pickPairingFile { pairing in
                    manager.savePairingFile(pairing)
                    manager.alertMessage = "配对文件导入成功！\n设备 UDID: \(pairing.udid)"
                    manager.showingAlert = true
                } onError: { err in
                    manager.alertMessage = err
                    manager.showingAlert = true
                }
            }
        }
        .onAppear {
            handleOnAppear()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            manager.refreshCertInfo()
            manager.reloadSideloadedAppsFromStorage()
            containerManager.scanInstalledApps(force: true)
            containerManager.diagnoseCertificate()
        }
        .sheet(isPresented: $showingHostIdMigration) {
            HostIdentityMigrationView()
        }
        .sheet(isPresented: $showingIPAMarket) {
            IPAMarketView()
        }
        .sheet(isPresented: $showingDownloadCenter) {
            DownloadCenterSheet()
        }
        .sheet(isPresented: $showingSponsorSheet) {
            SponsorView()
        }
        .fullScreenCover(isPresented: $showingFullScreenOnboarding) {
            GnoixSetupWizardView(
                isExternalBootstrapMode: manager.isHostRunningUnderExternalBootstrapCert,
                onFinish: {
                    hasCompletedOnboarding = true
                    if manager.isHostRunningUnderExternalBootstrapCert {
                        hasSkippedExternalCertOnboarding = true
                    }
                    showingFullScreenOnboarding = false
                }
            )
            .interactiveDismissDisabled(true)
        }
        .sheet(isPresented: $showingImagePicker) {
            ImagePickerSheet(selectedImage: $customSelectedImage)
        }
        .onChange(of: customSelectedImage) { img in
            if let img = img, let app = selectedAppForIconChange {
                manager.updateAppIcon(for: app.bundleID, image: img)
                customSelectedImage = nil
                selectedAppForIconChange = nil
            }
        }
        .sheet(item: $selectedAppForDetail) { app in
            AppDetailSheetView(app: app)
        }
        .sheet(item: $selectedContainerAppForDetail) { app in
            ContainerAppDetailSheetView(app: app)
        }
        .sheet(isPresented: $showingBootLogSheet) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("文件路径")
                                    .font(.caption2.bold())
                                    .foregroundStyle(.secondary)
                                Text("文件 App → 我的 iPhone → Gnoix → \(currentLogFilename)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                UIPasteboard.general.string = bootLogContent
                                UINotificationFeedbackGenerator().notificationOccurred(.success)
                                hasCopiedLog = true
                                Task {
                                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                                    hasCopiedLog = false
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: hasCopiedLog ? "checkmark.circle.fill" : "doc.on.doc.fill")
                                    Text(hasCopiedLog ? "已复制全部" : "复制全部日志")
                                }
                                .font(.system(size: 13, weight: .bold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(hasCopiedLog ? Color.green.opacity(0.15) : Color.blue.opacity(0.12))
                                .foregroundStyle(hasCopiedLog ? .green : .blue)
                                .cornerRadius(8)
                            }
                        }
                        .padding(10)
                        .background(Color(UIColor.secondarySystemGroupedBackground))
                        .cornerRadius(10)

                        Text(bootLogContent)
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding()
                }
                .navigationTitle(bootLogTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("清空") {
                            let doc = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                            let logURL = doc.appendingPathComponent(currentLogFilename)
                            try? "".write(to: logURL, atomically: true, encoding: .utf8)
                            bootLogContent = "已清空"
                        }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        HStack(spacing: 12) {
                            Button {
                                UIPasteboard.general.string = bootLogContent
                                UINotificationFeedbackGenerator().notificationOccurred(.success)
                                hasCopiedLog = true
                                Task {
                                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                                    hasCopiedLog = false
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: hasCopiedLog ? "checkmark" : "doc.on.doc")
                                    Text(hasCopiedLog ? "已复制" : "复制")
                                }
                                .font(.system(size: 14, weight: .semibold))
                            }
                            ShareLink(item: bootLogContent) {
                                Image(systemName: "square.and.arrow.up")
                            }
                            Button("完成") {
                                showingBootLogSheet = false
                            }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showingContainerCertImport) {
            CustomCertImportSheetView()
        }
        .sheet(isPresented: $containerManager.showingCertDiagnosisSheet) {
            ContainerCertDiagnosisSheetView()
        }
        .sheet(isPresented: $showingReorderSheet) {
            ContainerAppReorderSheetView()
        }
        .sheet(isPresented: $showingMCPControlSheet) {
            GnoixMCPControlView()
        }
        .background {
            ZStack {
                Color.clear
                    .frame(width: 0, height: 0)
                    .alert("新建分类", isPresented: $showingAddCategoryAlert) {
                        TextField("分类名称", text: $newCategoryName)
                        Button("取消", role: .cancel) { newCategoryName = "" }
                        Button("添加") {
                            let name = newCategoryName.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !name.isEmpty {
                                categoryManager.addCategory(name)
                                categoryManager.selectedFilterCategory = name
                            }
                            newCategoryName = ""
                        }
                    } message: {
                        Text("输入新分类的名称")
                    }

                Color.clear
                    .frame(width: 0, height: 0)
                    .alert(
                        "确认卸载《\(appToUninstall?.appName ?? "")》？",
                        isPresented: Binding(
                            get: { appToUninstall != nil },
                            set: { if !$0 { appToUninstall = nil } }
                        ),
                        presenting: appToUninstall
                    ) { app in
                        Button("确认卸载", role: .destructive) {
                            appToUninstall = nil
                            manager.removeSideloadedApp(app)
                        }
                        Button("取消", role: .cancel) {
                            appToUninstall = nil
                        }
                    } message: { _ in
                        Text("卸载后将自动清理本地描述文件并释放 7 天签名槽位配额。")
                    }

                Color.clear
                    .frame(width: 0, height: 0)
                    .alert(
                        "将《\(appToDeactivate?.appName ?? "")》设为休眠？",
                        isPresented: Binding(
                            get: { appToDeactivate != nil },
                            set: { if !$0 { appToDeactivate = nil } }
                        ),
                        presenting: appToDeactivate
                    ) { app in
                        Button("休眠") {
                            appToDeactivate = nil
                            performDeactivateApp(app)
                        }
                        Button("取消", role: .cancel) {
                            appToDeactivate = nil
                        }
                    } message: { _ in
                        Text("休眠前将自动通过本地通道备份该应用的沙盒数据（Documents / Library），再卸载桌面图标以释放 1 个免费签名名额。\n\n恢复时会自动重签装回并还原数据（注：系统钥匙串 Keychain 中的敏感登录凭据受 iOS 限制无法跨卸载保留）。")
                    }

                Color.clear
                    .frame(width: 0, height: 0)
                    .alert(
                        "确认删除《\(containerAppToDelete?.name ?? "")》？",
                        isPresented: Binding(
                            get: { containerAppToDelete != nil },
                            set: { if !$0 { containerAppToDelete = nil } }
                        ),
                        presenting: containerAppToDelete
                    ) { app in
                        Button("删除", role: .destructive) {
                            containerAppToDelete = nil
                            containerManager.deleteApp(app)
                        }
                        Button("取消", role: .cancel) {
                            containerAppToDelete = nil
                        }
                    } message: { _ in
                        Text("此操作将清除该应用的包文件及沙盒数据，无法恢复。")
                    }

                Color.clear
                    .frame(width: 0, height: 0)
                    .alert("需要重新登录以获取长效票据", isPresented: $manager.showingMissingGrandSlamTicketPrompt) {
                        Button("立即重登") {
                            manager.resetAnisetteAndLogoutForRelogin()
                            let hadOpenSheet = (activeSheet != nil || selectedAppForDetail != nil || selectedContainerAppForDetail != nil)
                            if activeSheet != nil { activeSheet = nil }
                            if selectedAppForDetail != nil { selectedAppForDetail = nil }
                            if selectedContainerAppForDetail != nil { selectedContainerAppForDetail = nil }
                            if case .alert = activeModal { activeModal = nil }
                            let delay = hadOpenSheet ? 0.35 : 0.12
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                                activeSheet = .appleLogin
                            }
                        }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text(manager.config.anisetteMode == .remoteOnly
                             ? "检测到当前账号尚未保存新版无密码长效续签票据，或票据已与当前设备指纹不匹配，直接续签容易触发 1100 会话过期。\n\n点击「立即重登」将自动重置 Anisette 指纹、退出当前账号并跳转登录页面，重新登录一次即可保存长效票据。"
                             : "检测到当前账号尚未保存新版无密码长效续签票据，或票据已与当前端内设备指纹不匹配。\n\n点击「立即重登」将保留已激活的端内设备指纹、退出当前账号并跳转登录页面，重新登录一次即可绑定长效票据。")
                    }
            }
            .allowsHitTesting(false)
        }
        .confirmationDialog(
            "免费账号已达 3 个活跃应用上限",
            isPresented: Binding(
                get: { appPendingSlotSwap != nil },
                set: { if !$0 { appPendingSlotSwap = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = appPendingSlotSwap {
                ForEach(manager.swappableActiveApps) { activeApp in
                    Button("先休眠《\(activeApp.appName)》并激活《\(target.appName)》") {
                        appPendingSlotSwap = nil
                        performActivateApp(target, swapOut: activeApp)
                    }
                }
                Button("直接尝试激活（不休眠其他应用）") {
                    appPendingSlotSwap = nil
                    performActivateApp(target, swapOut: nil)
                }
                Button("取消", role: .cancel) {
                    appPendingSlotSwap = nil
                }
            }
        } message: {
            Text("请选择要暂时休眠的活跃应用以腾出 1 个签名名额（本地安装包会保留，随时可再恢复）。")
        }
    }
    
    // MARK: - 简洁模式（原生桌面级纯图标空间 · 轻点即进 · 长按弹出应用详情设置）
    
    @ViewBuilder
    private var minimalModeContent: some View {
        let certDiag = cachedCertDiagnosis ?? containerManager.diagnoseCertificate()
        let gridColumns = [GridItem(.adaptive(minimum: 72, maximum: 88), spacing: 18)]
        let updatable = MarketAppInstallHelper.updatableAppIDs(
            from: marketService.apps,
            containerApps: containerManager.installedApps,
            sideloadedApps: manager.sideloadedApps
        )
        
        VStack(spacing: 18) {
            // 1. 一体化毛玻璃控制胶囊（灵动岛式状态与快捷入口收口）
            minimalTopStatusBar(certDiag: certDiag)
            
            if !manager.hasCustomCertificate {
                if containerManager.installedApps.isEmpty && manager.sideloadedApps.isEmpty {
                    VStack(spacing: 14) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(.ultraThinMaterial)
                                .frame(width: 60, height: 60)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                                )
                            Image(systemName: "square.grid.2x2")
                                .font(.system(size: 24, weight: .light))
                                .foregroundColor(.secondary)
                        }
                        
                        VStack(spacing: 4) {
                            Text("尚未添加应用")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundColor(.primary)
                            Text("导入 IPA 或从商店获取，轻点图标即可直达")
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                        }
                        
                        HStack(spacing: 10) {
                            Button {
                                pickLocalIPAForSandbox(overwriteTarget: nil)
                            } label: {
                                Label("导入 IPA", systemImage: "plus")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                                    .background(Color.primary)
                                    .foregroundColor(Color(UIColor.systemBackground))
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            
                            Button {
                                showingIPAMarket = true
                            } label: {
                                Label("应用商店", systemImage: "bag")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                                    .background(.ultraThinMaterial)
                                    .foregroundColor(.primary)
                                    .clipShape(Capsule())
                                    .overlay(
                                        Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.top, 2)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 56)
                } else {
                    let activeCats = categoryManager.activeCategories(in: containerManager.installedApps)
                    minimalCategoryBar(activeCats: activeCats)
                    
                    let containerApps = displayedContainerApps
                    let sideloadedApps = displayedSideloadedApps
                    if containerApps.isEmpty && sideloadedApps.isEmpty {
                        if !searchText.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 26))
                                    .foregroundColor(.secondary.opacity(0.5))
                                Text("未找到与「\(searchText)」匹配的应用")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(.secondary)
                                Button("清除搜索") {
                                    searchText = ""
                                }
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.accentColor)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 36)
                        } else {
                            VStack(spacing: 8) {
                                Text("该分类下暂无应用")
                                    .font(.system(size: 12.5))
                                    .foregroundColor(.secondary)
                                Button {
                                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                        categoryManager.selectedFilterCategory = nil
                                    }
                                } label: {
                                    Text("查看全部")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(.primary)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 5)
                                        .background(.ultraThinMaterial)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                        }
                    } else {
                        // 开放式原生桌面画布：同时支持容器多开与 ID 签名磁贴，统一原生 ContextMenu 长按菜单
                        LazyVGrid(columns: gridColumns, spacing: 20) {
                            ForEach(sideloadedApps) { app in
                                MinimalSideloadedIconTile(
                                    app: app,
                                    hasUpdate: updatable.sideloadedBundleIDs.contains(app.bundleID),
                                    onTap: { selectedAppForDetail = app }
                                )
                                .contextMenu {
                                    Button {
                                        selectedAppForDetail = app
                                    } label: {
                                        Label("应用详情与设置", systemImage: "info.circle")
                                    }
                                    Divider()
                                    appActionMenuItems(for: app)
                                }
                            }

                            ForEach(containerApps) { app in
                                let isRunning = multitaskManager.sessions.contains(where: { $0.app.id == app.id })
                                let isLaunching = (containerManager.launchingAppId == app.id)
                                let tweakCount = containerManager.activeTweakCount(for: app)
                                let appHasUpdate = updatable.containerIDs.contains(app.id)
                                MinimalAppIconTile(
                                    iconImage: app.iconImage,
                                    placeholderSystemName: "shippingbox.fill",
                                    placeholderColor: .secondary,
                                    accessibilityLabel: app.name,
                                    isRunning: isRunning,
                                    isLaunching: isLaunching,
                                    isJITEnabled: app.isJITEnabled,
                                    hasError: app.dataDirectoryError != nil,
                                    hasUpdate: appHasUpdate,
                                    tweakCount: tweakCount,
                                    onTap: {
                                        guard containerManager.launchingAppId == nil else { return }
                                        if app.dataDirectoryError != nil {
                                            containerManager.repairContainerDataDirectory(for: app)
                                        } else {
                                            containerManager.launchApp(app)
                                        }
                                    }
                                )
                                .contextMenu {
                                    Button {
                                        selectedContainerAppForDetail = app
                                    } label: {
                                        Label("应用详情与设置", systemImage: "info.circle")
                                    }
                                    Divider()
                                    containerAppContextMenu(app: app, hasUpdate: appHasUpdate)
                                }
                            }
                        }
                        .padding(.horizontal, 4)
                        .padding(.top, 6)
                    }
                    
                    HStack(spacing: 5) {
                        Image(systemName: "hand.tap")
                            .font(.system(size: 10))
                        Text("轻点启动 · 长按呼出管理菜单")
                            .font(.system(size: 11, weight: .regular))
                    }
                    .foregroundColor(.secondary.opacity(0.45))
                    .padding(.top, 10)
                }
            } else {
                // Ad-Hoc 独立证书模式（无沙盒板块）下同样提供开放式纯图标画布
                if manager.sideloadedApps.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "app.dashed")
                            .font(.system(size: 28, weight: .light))
                            .foregroundColor(.secondary.opacity(0.45))
                        Text("暂无自签应用")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                } else {
                    LazyVGrid(columns: gridColumns, spacing: 20) {
                        ForEach(manager.sideloadedApps) { app in
                            MinimalSideloadedIconTile(
                                app: app,
                                hasUpdate: updatable.sideloadedBundleIDs.contains(app.bundleID),
                                onTap: { selectedAppForDetail = app }
                            )
                            .contextMenu {
                                Button {
                                    selectedAppForDetail = app
                                } label: {
                                    Label("应用详情与设置", systemImage: "info.circle")
                                }
                                Divider()
                                appActionMenuItems(for: app)
                            }
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 6)
                    
                    HStack(spacing: 5) {
                        Image(systemName: "hand.tap")
                            .font(.system(size: 10))
                        Text("轻点打开详情 · 长按呼出管理菜单")
                            .font(.system(size: 11, weight: .regular))
                    }
                    .foregroundColor(.secondary.opacity(0.45))
                    .padding(.top, 10)
                }
            }
        }
    }
    
    @ViewBuilder
    private func minimalTopStatusBar(certDiag: ContainerCertDiagnosis) -> some View {
        let days = max(0, manager.certInfo.daysRemaining)
        let ringProgress = min(1.0, max(0.08, Double(days) / 7.0))
        let isJITReady = manager.hasCustomCertificate || (certDiag.isConfigured && certDiag.isCertMatched)
        let jitIconName: String = {
            if isJITReady { return "checkmark.seal.fill" }
            return !certDiag.isConfigured ? "bolt.shield.fill" : "exclamationmark.triangle.fill"
        }()
        let jitIconColor: Color = {
            if isJITReady { return .green }
            return !certDiag.isConfigured ? .blue : .orange
        }()
        let runningCount = multitaskManager.sessions.count

        let rightStatusTitle: String = {
            if runningCount > 0 { return "运行中" }
            return isJITReady ? "多任务" : "待同步"
        }()

        let rightCapsuleLabel = HStack(spacing: 4.5) {
            if containerManager.isProcessing {
                ProgressView()
                    .scaleEffect(0.62)
                    .frame(width: 13, height: 13)
            } else {
                Image(systemName: runningCount > 0 ? "macwindow.on.rectangle" : jitIconName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(runningCount > 0 ? .green : jitIconColor)
            }
            Text(rightStatusTitle)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundColor(.primary)
            if runningCount > 0 {
                Text("\(runningCount)")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundColor(.green)
                    .monospacedDigit()
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1)
                    .background(Color.green.opacity(0.14), in: Capsule())
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(
            Capsule(style: .continuous)
                .fill((runningCount > 0 || isJITReady) ? Color(UIColor.tertiarySystemFill).opacity(0.75) : jitIconColor.opacity(0.12))
        )

        HStack(spacing: 0) {
            // 1. 左侧：环形天数进度（点击展开菜单，防误触一键全量续签）
            Menu {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    renewAllApps()
                } label: {
                    Label("一键续签全部应用", systemImage: "arrow.clockwise")
                }

                Button {
                    activeSheet = .settingsSheet
                } label: {
                    Label("查看签名与证书状态", systemImage: "checkmark.seal")
                }
            } label: {
                HStack(spacing: 6) {
                    if isRenewingAll {
                        ProgressView()
                            .scaleEffect(0.68)
                            .frame(width: 18, height: 18)
                        Text("续签中")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundColor(.secondary)
                    } else {
                        ZStack {
                            Circle()
                                .stroke(statusColor.opacity(0.18), lineWidth: 2.2)
                            Circle()
                                .trim(from: 0, to: ringProgress)
                                .stroke(statusColor, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 7.5, weight: .bold))
                                .foregroundColor(statusColor)
                        }
                        .frame(width: 18, height: 18)

                        HStack(alignment: .firstTextBaseline, spacing: 1.5) {
                            Text("\(days)")
                                .font(.system(size: 14, weight: .bold, design: .rounded))
                                .foregroundColor(.primary)
                                .monospacedDigit()
                            Text("天")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 36)
                .contentShape(Rectangle())
            }
            .disabled(isRenewingAll)

            // 竖向极细发丝分隔线
            Rectangle()
                .fill(Color.primary.opacity(0.10))
                .frame(width: 0.6, height: 16)

            // 2. 中段：内嵌极简搜索栏（替代顶部独立搜索栏）
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(.secondary)

                TextField("搜索应用...", text: $searchText)
                    .font(.system(size: 13.5))
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .submitLabel(.search)

                if !searchText.isEmpty {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            searchText = ""
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13.5))
                            .foregroundColor(.secondary.opacity(0.75))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity)
            .frame(height: 36)

            // 3. 右侧：状态胶囊（运行中展开切回/结束菜单；待同步直达一键同步；已就绪打开容器设置）
            Group {
                if runningCount > 0 {
                    Menu {
                        ForEach(multitaskManager.sessions) { session in
                            Button {
                                multitaskManager.restoreAndFocus(sessionID: session.id)
                            } label: {
                                Label("切回 \(session.app.name)", systemImage: "macwindow")
                            }
                        }

                        Divider()

                        Button(role: .destructive) {
                            multitaskManager.terminateAllSessions()
                        } label: {
                            Label("结束全部运行会话", systemImage: "xmark.circle")
                        }

                        Button {
                            activeSheet = .sandboxSettings
                        } label: {
                            Label("多任务与沙盒设置", systemImage: "gearshape")
                        }
                    } label: {
                        rightCapsuleLabel
                    }
                } else if !isJITReady {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        runSandboxCertOneClickSync()
                    } label: {
                        rightCapsuleLabel
                    }
                    .buttonStyle(.plain)
                    .disabled(containerManager.isProcessing || manager.isProcessing)
                } else {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        activeSheet = .sandboxSettings
                    } label: {
                        rightCapsuleLabel
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.trailing, 5)
        }
        .padding(.leading, 2)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
                .shadow(color: Color.black.opacity(0.05), radius: 6, x: 0, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.primary.opacity(0.07), lineWidth: 0.5)
        )
    }
    
    private func handleOnAppear() {
        // 切页进入瞬间零同步 I/O，保证 120Hz/60Hz 转场动画丝般顺滑、手势门零超时
        LoopbackVPNManager.shared.refreshStatus()
        
        // 首次使用或检测到外部/跳板证书签名时，强制弹出全屏分步引导（可跳过）
        if requiresForcedOnboarding {
            showingFullScreenOnboarding = true
        }
        
        // 延后 0.35 秒等待 Tab 切换转场动画平滑完成，再在后台静默预热与扫描
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            Task(priority: .utility) {
                manager.refreshCertInfo()
                await MainActor.run {
                    if !requiresForcedOnboarding && GnoixHostIdentity.needsMigration && !hasSeenHostIdMigration && !dismissHostIdentityMigration {
                        hasSeenHostIdMigration = true
                        showingHostIdMigration = true
                    }
                }
                containerManager.scanInstalledApps(force: false)
                
                if manager.isLoggedInApple && !manager.config.appleID.isEmpty && manager.registeredAppIDs.isEmpty {
                    _ = await manager.fetchAccountAppIDs()
                }
                
                if !hasAttemptedJITLessCertSyncOnAppear && !containerManager.currentAppleID.isEmpty && !containerManager.hasJITLessCertificate {
                    hasAttemptedJITLessCertSyncOnAppear = true
                    await containerManager.syncCertificateFromAppleID(silent: true)
                }
                
                await MainActor.run {
                    refreshCachedCertDiagnosis()
                    containerManager.checkAndShowDiagnosisIfNeeded()
                }
            }
        }
    }
    
    private var sortShortTitle: String {
        switch containerManager.sortOrder {
        case .lastOpenedDesc:  return "最近"
        case .installDateDesc: return "最新"
        case .installDateAsc:  return "最早"
        case .nameAsc:         return "A-Z"
        case .nameDesc:        return "Z-A"
        case .sizeDesc:        return "最大"
        case .sizeAsc:         return "最小"
        case .custom:          return "自定义"
        }
    }
    
    @ViewBuilder
    private var sortOrderMenu: some View {
        Menu {
            ForEach(ContainerAppSortOrder.allCases) { order in
                Button {
                    withAnimation {
                        containerManager.setSortOrder(order)
                    }
                } label: {
                    if containerManager.sortOrder == order {
                        Label(order.displayName, systemImage: "checkmark")
                    } else {
                        Label(order.displayName, systemImage: order.iconName)
                    }
                }
            }
            
            Divider()
            
            Button {
                showingReorderSheet = true
            } label: {
                Label("自定义拖拽排序...", systemImage: "arrow.up.and.down.and.arrow.left.and.right")
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 10))
                Text(sortShortTitle)
                    .font(.system(size: 11.5, weight: .medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5))
            }
            .foregroundColor(.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5.5)
            .background(Capsule().fill(.ultraThinMaterial))
            .overlay(
                Capsule()
                    .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
        }
    }
    
    @ViewBuilder
    private func minimalCategoryBar(activeCats: [String]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                let selectedCat = categoryManager.selectedFilterCategory
                // 切到"ID签名"时隐藏容器排序菜单（容器排序对自签列表不生效）
                if selectedCat != "ID签名" {
                    sortOrderMenu
                }
                
                let isAllSelected = (selectedCat == nil || selectedCat == "全部")
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        categoryManager.selectedFilterCategory = nil
                    }
                } label: {
                    Text("全部")
                        .font(.system(size: 11.5, weight: isAllSelected ? .semibold : .medium))
                        .foregroundColor(isAllSelected ? Color(UIColor.systemBackground) : .secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5.5)
                        .background(
                            Capsule()
                                .fill(isAllSelected ? AnyShapeStyle(Color.primary) : AnyShapeStyle(.ultraThinMaterial))
                        )
                        .overlay(
                            Capsule()
                                .stroke(Color.primary.opacity(isAllSelected ? 0 : 0.06), lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                
                // 桌面自签快捷分类标签（列表模式与简洁网格模式均支持）
                if !manager.sideloadedApps.isEmpty {
                    let isSideloadedSelected = selectedCat == "ID签名"
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            categoryManager.selectedFilterCategory = isSideloadedSelected ? nil : "ID签名"
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text("ID签名")
                            Text("\(manager.sideloadedApps.count)")
                                .font(.system(size: 9.5, weight: .bold))
                                .opacity(0.85)
                        }
                        .font(.system(size: 11.5, weight: isSideloadedSelected ? .semibold : .medium))
                        .foregroundColor(isSideloadedSelected ? .white : .blue)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5.5)
                        .background(
                            Capsule()
                                .fill(isSideloadedSelected ? AnyShapeStyle(Color.blue) : AnyShapeStyle(Color.blue.opacity(0.12)))
                        )
                        .overlay(
                            Capsule()
                                .stroke(Color.blue.opacity(isSideloadedSelected ? 0 : 0.2), lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
                
                ForEach(activeCats, id: \.self) { cat in
                    let isSelected = selectedCat == cat
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            categoryManager.selectedFilterCategory = isSelected ? nil : cat
                        }
                    } label: {
                        Text(cat)
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                            .foregroundColor(isSelected ? Color(UIColor.systemBackground) : .secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5.5)
                            .background(
                                Capsule()
                                    .fill(isSelected ? AnyShapeStyle(Color.primary) : AnyShapeStyle(.ultraThinMaterial))
                            )
                            .overlay(
                                Capsule()
                                    .stroke(Color.primary.opacity(isSelected ? 0 : 0.06), lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            withAnimation {
                                categoryManager.deleteCategory(cat)
                            }
                        } label: {
                            Label("删除分类「\(cat)」", systemImage: "trash")
                        }
                        Button {
                            showingCategoryManageSheet = true
                        } label: {
                            Label("管理全部分类", systemImage: "slider.horizontal.2.square")
                        }
                    }
                }
                
                // 新增分类 (+)
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showingAddCategoryAlert = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5.5)
                        .background(Capsule().fill(.ultraThinMaterial))
                        .overlay(
                            Capsule()
                                .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showingCategoryManageSheet = true
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "slider.horizontal.2.square")
                        Text("管理")
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5.5)
                    .background(Capsule().fill(.ultraThinMaterial))
                    .overlay(
                        Capsule()
                            .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 2)
        }
    }
    
    // MARK: - 全打通应用大列表 (自签应用 + 沙盒容器应用统一流式排布)
    
    @ViewBuilder
    private var unifiedListContent: some View {
        let certDiag = cachedCertDiagnosis ?? containerManager.diagnoseCertificate()
        let activeCats = categoryManager.activeCategories(in: containerManager.installedApps)
        let sideloadedApps = displayedSideloadedApps
        let containerApps = displayedContainerApps
        let totalCount = sideloadedApps.count + containerApps.count
        let updatable = MarketAppInstallHelper.updatableAppIDs(
            from: marketService.apps,
            containerApps: containerManager.installedApps,
            sideloadedApps: manager.sideloadedApps
        )
        
        VStack(spacing: 12) {
            // 1. 顶部健康状态胶囊
            minimalTopStatusBar(certDiag: certDiag)
                .padding(.bottom, 2)
            
            // 2. 统一横向滑动分类栏（首项为紧凑排序菜单，次项为全部及桌面自签，随后为各分类标签）
            minimalCategoryBar(activeCats: activeCats)
            
            // 3. 统一应用大列表
            if totalCount == 0 {
                if !searchText.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 26))
                            .foregroundColor(.secondary.opacity(0.5))
                        Text("未搜索到「\(searchText)」相关的应用")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.secondary)
                        Button {
                            searchText = ""
                        } label: {
                            Text("清除搜索")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.accentColor)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(Color(UIColor.tertiarySystemFill))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "shippingbox")
                            .font(.system(size: 26))
                            .foregroundColor(.secondary.opacity(0.5))
                        Text("当前分类下暂无应用")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.secondary)
                        
                        if categoryManager.selectedFilterCategory != nil {
                            Button {
                                withAnimation {
                                    categoryManager.selectedFilterCategory = nil
                                }
                            } label: {
                                Text("显示全部应用")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(.accentColor)
                            }
                            .padding(.top, 2)
                        } else {
                            Button {
                                showingIPAMarket = true
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "bag.fill")
                                        .font(.system(size: 11))
                                    Text("前往商店挑选应用")
                                        .font(.system(size: 12, weight: .semibold))
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(Color.accentColor.opacity(0.12))
                                .foregroundColor(.accentColor)
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 4)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                }
            } else {
                // 自适应多列列表网格：iPhone 竖屏 1 列，iPad 竖屏 2 列，iPad 横屏最多 3 列（保留充足 Bundle ID 显示宽度）
                let adaptiveListColumns = [GridItem(.adaptive(minimum: 360), spacing: 12, alignment: .top)]
                LazyVGrid(columns: adaptiveListColumns, spacing: 12) {
                    // 自签桌面应用（独立浅蓝微质感卡片；已休眠应用自动归排在下方并显示“恢复”按钮）
                    ForEach(sideloadedApps) { app in
                        AppRowCard(
                            app: app,
                            isRenewing: renewingAppID == app.bundleID,
                            hasUpdate: updatable.sideloadedBundleIDs.contains(app.bundleID),
                            onRenew: { renewSingleApp(app) },
                            onReinstall: { resignApp(app) },
                            onActivate: { activateOrSwapApp(app) }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            selectedAppForDetail = app
                        }
                        .contextMenu {
                            appActionMenuItems(for: app)
                        }
                    }
                    
                    // 沙盒容器应用（容器多开卡片）
                    ForEach(containerApps) { app in
                        containerAppRowCard(
                            app: app,
                            hasUpdate: updatable.containerIDs.contains(app.id)
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    }
                }
            }
            
            Text("长按应用呼出管理菜单 · 顶部「+」可导入本地 IPA 或网络直装")
                .font(.system(size: 11))
                .foregroundColor(.secondary.opacity(0.5))
                .multilineTextAlignment(.center)
                .padding(.top, 6)
        }
    }
    
    // MARK: - 浮动灵动岛风格进度悬浮层 (不推移下方任何内容)
    @ViewBuilder
    private func floatingProcessingBanner(text: String, progress: Double, tintColor: Color) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                ProgressView()
                    .scaleEffect(0.72)
                
                Text(text)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                
                Spacer()
                
                Text("\(Int(max(0.05, progress) * 100))%")
                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    .foregroundColor(tintColor)
            }
            
            ProgressView(value: max(0.05, progress), total: 1.0)
                .progressViewStyle(LinearProgressViewStyle(tint: tintColor))
                .scaleEffect(x: 1, y: 0.7, anchor: .center)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(.ultraThinMaterial)
                .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 3)
                .overlay(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
        )
        .padding(.horizontal, 14)
        .transition(.asymmetric(
            insertion: .move(edge: .top).combined(with: .opacity),
            removal: .move(edge: .top).combined(with: .opacity)
        ))
    }
    
    @ViewBuilder
    private func containerAppIconView(app: ContainerAppItem) -> some View {
        let isRunning = multitaskManager.sessions.contains(where: { $0.app.id == app.id })
        let isLaunching = (containerManager.launchingAppId == app.id)
        let tweakCount = containerManager.activeTweakCount(for: app)
        
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                Group {
                    if let icon = app.iconImage {
                        Image(uiImage: icon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 46, height: 46)
                            .cornerRadius(10)
                    } else {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color(UIColor.tertiarySystemFill))
                                .frame(width: 46, height: 46)
                            Image(systemName: "shippingbox.fill")
                                .font(.system(size: 20))
                                .foregroundColor(.green)
                        }
                    }
                }
                
                if isLaunching {
                    ZStack {
                        Color.black.opacity(0.45)
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            .scaleEffect(0.75)
                    }
                    .frame(width: 46, height: 46)
                    .cornerRadius(10)
                    .transition(.opacity)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(
                        isRunning ? AnyShapeStyle(Color.green) : AnyShapeStyle(Color.clear),
                        lineWidth: isRunning ? 2 : 0
                    )
                    .shadow(color: isRunning ? Color.green.opacity(0.65) : Color.clear, radius: 4)
            )
            .shadow(color: Color.black.opacity(0.06), radius: 3, x: 0, y: 1.5)
            
            if tweakCount > 0 {
                HStack(spacing: 1.5) {
                    Image(systemName: "puzzlepiece.extension.fill")
                        .font(.system(size: 6.5))
                    Text("\(tweakCount)")
                        .font(.system(size: 7.5, weight: .bold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 3.5)
                .padding(.vertical, 1)
                .background(Color.indigo)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color(UIColor.secondarySystemGroupedBackground), lineWidth: 1.2))
                .offset(x: 4, y: 4)
            }
        }
        .frame(width: 46, height: 46)
    }

    @ViewBuilder
    private func containerAppContextMenu(app: ContainerAppItem, hasUpdate: Bool = false) -> some View {
        if let session = multitaskManager.activeSession(for: app) {
            Button {
                multitaskManager.restoreAndFocus(sessionID: session.id)
            } label: {
                Label("切回运行窗口", systemImage: "macwindow")
            }
            Button(role: .destructive) {
                multitaskManager.terminateSession(session.id)
            } label: {
                Label("结束运行", systemImage: "xmark.circle")
            }
            Divider()
        }
        if hasUpdate {
            Button {
                showingIPAMarket = true
            } label: {
                Label("前往商店更新", systemImage: "arrow.down.circle.fill")
            }
        }
        Button {
            containerManager.launchApp(app, forceClassic: true)
        } label: {
            Label("单启动", systemImage: "play.fill")
        }
        if app.isJITEnabled {
            Button {
                Task {
                    await containerManager.launchAppWithExternalJIT(app, type: "stikjit")
                }
            } label: {
                Label("JIT启动", systemImage: "bolt.fill")
            }
        }
        Button {
            pickLocalIPAForSandbox(overwriteTarget: app)
        } label: {
            Label("更新", systemImage: "arrow.triangle.2.circlepath.circle")
        }
        Button {
            Task {
                let res = await containerManager.resignApp(app)
                containerManager.alertMessage = res.message
                containerManager.showingAlert = true
            }
        } label: {
            Label("重签", systemImage: "signature")
        }
        // 🏷️ 快速设置分类
        Menu {
            ForEach(ContainerCategoryManager.shared.categories, id: \.self) { cat in
                Button {
                    ContainerCategoryManager.shared.setCategory(cat, for: app.id)
                    containerManager.objectWillChange.send()
                } label: {
                    if app.category == cat {
                        Label(cat, systemImage: "checkmark")
                    } else {
                        Text(cat)
                    }
                }
            }
            if app.category != nil {
                Divider()
                Button(role: .destructive) {
                    ContainerCategoryManager.shared.setCategory(nil, for: app.id)
                    containerManager.objectWillChange.send()
                } label: {
                    Label("清除分类", systemImage: "xmark.circle")
                }
            }
        } label: {
            Label(app.category != nil ? "分类: \(app.category!)" : "分类", systemImage: "tag")
        }
        
        // 排序调整
        Menu {
            Button {
                withAnimation {
                    containerManager.moveAppUp(id: app.id)
                }
            } label: {
                Label("上移", systemImage: "arrow.up")
            }
            
            Button {
                withAnimation {
                    containerManager.moveAppDown(id: app.id)
                }
            } label: {
                Label("下移", systemImage: "arrow.down")
            }
            
            Divider()
            
            Button {
                showingReorderSheet = true
            } label: {
                Label("拖拽排序", systemImage: "arrow.up.and.down.and.arrow.left.and.right")
            }
        } label: {
            Label("排序", systemImage: "arrow.up.arrow.down")
        }
        
        Divider()
        Button(role: .destructive) {
            containerAppToDelete = app
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    private func containerAppRowCard(app: ContainerAppItem, hasUpdate: Bool = false) -> some View {
        let activeSession = multitaskManager.activeSession(for: app)
        let isRunning = activeSession != nil
        let buttonTitle: String = {
            if app.dataDirectoryError != nil { return "修复" }
            if isRunning { return "切回" }
            return app.isJITEnabled ? "JIT启动" : "启动"
        }()
        let buttonColor: Color = {
            if app.dataDirectoryError != nil { return .orange }
            if isRunning { return .teal }
            return app.isJITEnabled ? .purple : .green
        }()

        return HStack(spacing: 13) {
            containerAppIconView(app: app)
            
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 5) {
                    if isRunning {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 6, height: 6)
                            .shadow(color: Color.green.opacity(0.7), radius: 2.5)
                    }
                    
                    Text(app.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    
                    if let cat = app.category, !cat.isEmpty {
                        Text(cat)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(.green)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.12))
                            .clipShape(Capsule())
                    }

                    if hasUpdate {
                        Text("可更新")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(.blue)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.blue.opacity(0.12))
                            .clipShape(Capsule())
                    }
                    
                    if app.isJITEnabled {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundColor(.purple)
                    }
                }
                
                Text("v\(app.version) · \(app.sizeString)")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                if app.dataDirectoryError != nil {
                    Label("数据目录异常 · 需修复", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.orange)
                        .lineLimit(1)
                }
            }
            
            Spacer(minLength: 4)
            
            let isLaunching = (containerManager.launchingAppId == app.id)
            Button {
                guard containerManager.launchingAppId == nil else { return }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                if app.dataDirectoryError != nil {
                    containerManager.repairContainerDataDirectory(for: app)
                } else if let session = activeSession {
                    multitaskManager.restoreAndFocus(sessionID: session.id)
                } else {
                    containerManager.launchApp(app)
                }
            } label: {
                if isLaunching {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                        .scaleEffect(0.8)
                        .frame(width: 62, height: 28)
                        .background(buttonColor)
                        .clipShape(Capsule())
                } else {
                    Text(buttonTitle)
                        .font(.system(size: 12.5, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .frame(width: 62, height: 28)
                        .background(buttonColor)
                        .clipShape(Capsule())
                }
            }
            .buttonStyle(BorderlessButtonStyle())
        }
        .padding(13)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(13)
        .overlay(
            RoundedRectangle(cornerRadius: 13)
                .stroke(isRunning ? Color.green.opacity(0.35) : Color.primary.opacity(0.04), lineWidth: isRunning ? 1.2 : 0.5)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            selectedContainerAppForDetail = app
        }
        .contextMenu {
            containerAppContextMenu(app: app, hasUpdate: hasUpdate)
        }
    }
    
    private func renewAllApps() {
        guard !isRenewingAll else { return }
        isRenewingAll = true
        Task {
            let res = await manager.renewAllManagedAppsInBackground()
            await MainActor.run {
                isRenewingAll = false
                manager.refreshCertInfo()
                // 一键续签完成时统一展示整体汇总弹窗，各单个应用在续签过程中绝不单独弹窗
                manager.alertMessage = res.message
                manager.showingAlert = true
            }
        }
    }
    
    private func handleShowingTwoFactorChange(_ show: Bool) {
        if show {
            if case .appleLogin = activeSheet {
                // 当前正处于 Apple 登录弹窗中，由登录弹窗直接内嵌展示 2FA 输入框，不强制关闭
                return
            }
            if let current = activeSheet, current.id != "twoFactorInput" {
                activeSheet = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    activeSheet = .twoFactorInput
                }
            } else {
                activeSheet = .twoFactorInput
            }
        } else if case .twoFactorInput = activeSheet {
            activeSheet = nil
        }
    }
    
    /// 签名 Team 恰时询问的呈现处理（与 2FA 同模式）：需要选择时先收起顶层弹窗再呈现选择器，选定/取消后由 Manager 复位标志自动收起
    private func handleShowingTeamPickerChange(_ show: Bool) {
        if show {
            let hadOpenSheet = (activeSheet != nil || selectedAppForDetail != nil || selectedContainerAppForDetail != nil)
            if activeSheet != nil { activeSheet = nil }
            if selectedAppForDetail != nil { selectedAppForDetail = nil }
            if selectedContainerAppForDetail != nil { selectedContainerAppForDetail = nil }
            let delay = hadOpenSheet ? 0.35 : 0.05
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                // 延迟期间用户可能已完成选择并复位标志，此时不要再弹出空选择器
                guard manager.showingTeamPicker else { return }
                activeSheet = .teamPicker
            }
        } else if case .teamPicker = activeSheet {
            activeSheet = nil
        }
    }

    /// 云端证书复用决策的呈现处理（与 Team 恰时询问同模式）：置位时先收起顶层弹窗/模态再呈现决策页，
    /// 决策完成（重试/取消）后由 Manager 复位标志自动收起
    private func handleShowingCertReuseDecisionChange(_ show: Bool) {
        if show {
            if case .alert = activeModal {
                activeModal = nil
            } else if case .signingConsole = activeModal, !manager.isProcessing {
                activeModal = nil
            }
            let hadOpenSheet = (activeSheet != nil || selectedAppForDetail != nil || selectedContainerAppForDetail != nil)
            if activeSheet != nil { activeSheet = nil }
            if selectedAppForDetail != nil { selectedAppForDetail = nil }
            if selectedContainerAppForDetail != nil { selectedContainerAppForDetail = nil }
            let delay = hadOpenSheet ? 0.35 : 0.05
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                // 延迟期间决策可能已被处理并复位标志，此时不要再弹出空决策页
                guard manager.showingCertReuseDecision else { return }
                activeSheet = .certReuseDecision
            }
        } else if case .certReuseDecision = activeSheet {
            activeSheet = nil
        }
    }

    // MARK: - 服务器连通性测试
    
    private func performServerConnectionTest() {
        manager.isTestingAnisette = true
        Task {
            let res = await manager.testAnisetteConnection()
            await MainActor.run {
                manager.isTestingAnisette = false
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    activeModal = .serverTest(
                        success: res.success,
                        latency: res.latency,
                        serverURL: manager.config.anisetteServerURL,
                        message: res.message
                    )
                }
            }
        }
    }
    
    // MARK: - 辅助计算与操作
    
    @ViewBuilder
    private func appActionMenuItems(for app: SideloadedApp) -> some View {
        if app.isInactive {
            Button(action: {
                activateOrSwapApp(app)
            }) {
                Label("恢复", systemImage: "bolt.circle.fill")
            }
        } else {
            Button(action: {
                resignApp(app)
            }) {
                Label("重签", systemImage: "signature")
            }
            
            if !manager.hasCustomCertificate {
                Button(action: {
                    renewSingleApp(app)
                }) {
                    Label("续签", systemImage: "arrow.clockwise")
                }
            }
        }
        
        if let ipaURL = manager.getAvailableIPAURL(for: app) {
            if manager.hasCustomCertificate && !app.isInactive {
                Button(action: {
                    let res = manager.installExistingAppViaOTA(app)
                    manager.alertMessage = res.message
                    manager.showingAlert = true
                }) {
                    Label("直装", systemImage: "bolt.fill")
                }
            }
            
            Button(action: {
                activeSheet = .shareSheet(url: ipaURL)
            }) {
                Label("导出", systemImage: "square.and.arrow.up")
            }
        }
        
        Button(action: {
            selectedAppForIconChange = app
            showingImagePicker = true
        }) {
            Label("换图标", systemImage: "photo")
        }
        
        if !app.isHostApp {
            Divider()
            if !app.isInactive && manager.getAvailableIPAURL(for: app) != nil {
                Button(action: {
                    appToDeactivate = app
                }) {
                    Label("休眠", systemImage: "moon.zzz.fill")
                }
            }
            Button(role: .destructive, action: {
                appToUninstall = app
            }) {
                Label("卸载", systemImage: "trash")
            }
        }
    }

    private func activateOrSwapApp(_ app: SideloadedApp) {
        if manager.needsSlotSwapForActivation && !manager.swappableActiveApps.isEmpty {
            appPendingSlotSwap = app
        } else {
            performActivateApp(app, swapOut: nil)
        }
    }

    private func performDeactivateApp(_ app: SideloadedApp) {
        renewingAppID = app.bundleID
        Task {
            let res = await manager.deactivateApp(app)
            await MainActor.run {
                renewingAppID = nil
                manager.alertMessage = res.message
                manager.showingAlert = true
            }
        }
    }

    private func performActivateApp(_ app: SideloadedApp, swapOut: SideloadedApp?) {
        renewingAppID = app.bundleID
        manager.progress = 0.12
        Task {
            let res = await manager.activateApp(app, swapOutApp: swapOut)
            await MainActor.run {
                renewingAppID = nil
                manager.progress = 0.0
                manager.alertMessage = res.message
                manager.showingAlert = true
            }
        }
    }
    
    private func resignApp(_ app: SideloadedApp) {
        renewingAppID = app.bundleID
        manager.progress = 0.12
        Task {
            let res = await manager.resignAndInstallApp(app)
            await MainActor.run {
                renewingAppID = nil
                manager.progress = 0.0
                manager.alertMessage = res.message
                manager.showingAlert = true
            }
        }
    }
    
    private func renewSingleApp(_ app: SideloadedApp) {
        if manager.shouldPromptReLoginForGrandSlamTicket {
            manager.showingMissingGrandSlamTicketPrompt = true
            return
        }
        renewingAppID = app.bundleID
        manager.progress = 0.15
        Task {
            let res = await manager.renewSingleApp(app)
            await MainActor.run {
                renewingAppID = nil
                manager.progress = 0.0
                // 单个续签无论成功或失败均弹窗展示结果
                manager.alertMessage = res.message
                manager.showingAlert = true
            }
        }
    }
    
    private var statusColor: Color {
        appDaysColor(manager.certInfo.daysRemaining)
    }
    
    private func appDaysColor(_ days: Int) -> Color {
        if days > 3 {
            return .green
        } else if days > 0 {
            return .orange
        } else {
            return .red
        }
    }
    
    // MARK: - 原生文档选择器与沙盒目录零弹窗扫描
    
    private func pickLocalIPAForInstall() {
        DocumentPickerHelper.pickIPA { ipaURL in
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                manager.requestInstallTargetSelection(forLocalIPA: ipaURL)
            }
        } onError: { err in
            manager.alertMessage = err
            manager.showingAlert = true
        }
    }
    
    private func pickLocalIPAForSandbox(overwriteTarget: ContainerAppItem?) {
        DocumentPickerHelper.pickIPA { selectedURL in
            Task {
                let result = await containerManager.installIPAIntoContainer(ipaURL: selectedURL, overwriteTargetApp: overwriteTarget)
                await MainActor.run {
                    containerManager.alertMessage = result.message
                    containerManager.showingAlert = true
                }
            }
        } onError: { err in
            containerManager.alertMessage = err
            containerManager.showingAlert = true
        }
    }
    
    /// 免打开系统文件弹窗：一键扫描「文件 App -> 我的 iPhone -> Gnoix」目录中的 IPA / 配对文件
    private func scanSandboxDirectoryForQuickImport() {
        let ipaFiles = DocumentPickerHelper.scanSandboxFiles(matchingExtensions: ["ipa"])
        if let firstIPA = ipaFiles.first {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                manager.requestInstallTargetSelection(forLocalIPA: firstIPA)
            }
            return
        }
        
        let (pairing, sourceDesc, _) = DocumentPickerHelper.importPairingFromSandboxOrClipboard()
        if let pairing = pairing {
            manager.savePairingFile(pairing)
            manager.alertMessage = "🎉 已免弹窗从「\(sourceDesc)」自动导入设备配对文件！\n设备 UDID: \(pairing.udid)"
            manager.showingAlert = true
            return
        }
        
        manager.alertMessage = "未在「文件 App -> 我的 iPhone -> Gnoix」目录中发现待导入的 .ipa 或 .mobiledevicepairing 文件。\n\n💡 技巧：如果您在打开系统文件选择器时遇到卡死，只需在系统「文件 App」中把 IPA、证书或配对文件粘贴到「我的 iPhone -> Gnoix」文件夹内，再点此按钮即可零弹窗秒级导入！"
        manager.showingAlert = true
    }
}

/// Gnoix 原生紧凑胶囊按钮 (对齐 SideStore 舒适药丸规格)
struct GnoixPillButton: View {
    let title: String
    let tintColor: Color
    let isProcessing: Bool
    let progress: Double
    let action: () -> Void
    
    // 对齐 SideStore 舒适药丸规格
    private let pillWidth: CGFloat = 68
    private let pillHeight: CGFloat = 30
    
    var body: some View {
        Button(action: {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        }) {
            ZStack(alignment: .leading) {
                if isProcessing {
                    // 1. SideStore 官方刷新态：浅色底轨 (tintColor 0.18 透明度)
                    Capsule()
                        .fill(tintColor.opacity(0.18))
                        .frame(width: pillWidth, height: pillHeight)
                    
                    // 2. 真实进度填充条 (根据底层任务实际 progress 从左向右真实填充)
                    let currentPercent = min(1.0, max(0.12, progress))
                    let fillWidth = max(pillHeight, pillWidth * CGFloat(currentPercent))
                    Capsule()
                        .fill(tintColor)
                        .frame(width: fillWidth, height: pillHeight)
                        .animation(.easeInOut(duration: 0.28), value: progress)
                } else {
                    // 3. SideStore 官方正常态：纯色实心胶囊背景
                    Capsule()
                        .fill(tintColor)
                        .frame(width: pillWidth, height: pillHeight)
                }
                
                // 4. 文字：大写粗体纯白字，刷新时文字隐藏淡出 (对齐 SideStore setTitleColor(.clear))
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    Text(title)
                        .font(.system(size: 13.5, weight: .bold, design: .rounded))
                        .foregroundColor(isProcessing ? .clear : .white)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .frame(width: pillWidth, height: pillHeight)
            }
            .frame(width: pillWidth, height: pillHeight)
            .clipShape(Capsule())
        }
        .buttonStyle(BorderlessButtonStyle())
        .animation(.spring(response: 0.32, dampingFraction: 0.8), value: isProcessing)
    }
}

/// 现代简约自签应用卡片 (对齐 SideStore 交互与视觉设计)
struct AppRowCard: View {
    let app: SideloadedApp
    let isRenewing: Bool
    var hasUpdate: Bool = false
    let onRenew: () -> Void
    let onReinstall: () -> Void
    var onActivate: (() -> Void)? = nil
    @ObservedObject private var manager = AutoSignManager.shared
    
    private var action: AppRenewalAction {
        manager.checkRenewalAction(for: app)
    }
    
    var body: some View {
        HStack(spacing: 14) {
            AppIconView(app: app, size: 48)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .opacity(app.isInactive ? 0.62 : 1.0)
                .shadow(color: Color.black.opacity(0.06), radius: 4, x: 0, y: 2)
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
                )
            
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 6) {
                    Text(app.appName)
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundColor(app.isInactive ? .secondary : .primary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    
                    if app.isInactive {
                        Text("已休眠")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(.indigo)
                            .lineLimit(1)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(Color.indigo.opacity(0.12))
                            .clipShape(Capsule())
                    } else if app.isHostApp {
                        Text("本机")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundColor(.purple)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.purple.opacity(0.12))
                            .clipShape(Capsule())
                    } else {
                        Text("ID签名")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(.blue)
                            .lineLimit(1)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(Color.blue.opacity(0.12))
                            .clipShape(Capsule())
                    }

                    if hasUpdate {
                        Text("可更新")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(.blue)
                            .lineLimit(1)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(Color.blue.opacity(0.12))
                            .clipShape(Capsule())
                    }
                }
                
                Text(app.bundleID)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            
            Spacer(minLength: 4)
            
            // Gnoix 原生紧凑胶囊按钮 (已休眠 -> 恢复激活；活跃 -> 秒级续签 / 需覆盖重签)
            if app.isInactive {
                GnoixPillButton(
                    title: "恢复",
                    tintColor: .indigo,
                    isProcessing: isRenewing,
                    progress: manager.progress,
                    action: { onActivate?() }
                )
            } else {
                switch action {
                case .fullReinstall:
                    // 醒目需覆盖胶囊：实心亮橙红底色，点击调用全量重签覆盖安装流
                    GnoixPillButton(
                        title: "需覆盖",
                        tintColor: Color(red: 0.98, green: 0.36, blue: 0.18),
                        isProcessing: isRenewing,
                        progress: manager.progress,
                        action: onReinstall
                    )
                    
                case .profileOnly:
                    // Gnoix 原生胶囊：实心颜色天数胶囊，点击秒级注入描述文件
                    GnoixPillButton(
                        title: app.daysRemaining > 0 ? "\(app.daysRemaining)天" : "已到期",
                        tintColor: renewalPillColor(for: app.daysRemaining),
                        isProcessing: isRenewing,
                        progress: manager.progress,
                        action: onRenew
                    )
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(
            ZStack {
                Color(UIColor.secondarySystemGroupedBackground)
                LinearGradient(
                    colors: app.isInactive
                        ? [Color.indigo.opacity(0.06), Color.gray.opacity(0.02)]
                        : [Color.blue.opacity(0.09), Color.blue.opacity(0.02)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        )
        .cornerRadius(14)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(app.isInactive ? Color.indigo.opacity(0.22) : Color.blue.opacity(0.20), lineWidth: 1)
        )
    }
    
    /// 状态胶囊经典四档配色
    private func renewalPillColor(for days: Int) -> Color {
        switch days {
        case 6...:
            return Color(red: 0.20, green: 0.78, blue: 0.35) // refreshGreen
        case 4...5:
            return Color(red: 0.98, green: 0.74, blue: 0.16) // refreshYellow
        case 2...3:
            return Color(red: 1.0, green: 0.58, blue: 0.0)   // refreshOrange
        default:
            return Color(red: 0.95, green: 0.26, blue: 0.21) // refreshRed
        }
    }
    
    private func appDaysColor(_ days: Int) -> Color {
        if days > 3 { return .green }
        else if days > 0 { return .orange }
        else { return .red }
    }
}

/// 简洁模式应用磁贴：原生桌面级 Squircle 图标 + 简洁名称 + 运行指示点，轻点启动，长按呼出原生菜单
private struct MinimalAppIconTile: View {
    let iconImage: UIImage?
    let placeholderSystemName: String
    let placeholderColor: Color
    let accessibilityLabel: String
    let isRunning: Bool
    var isLaunching: Bool = false
    let isJITEnabled: Bool
    let hasError: Bool
    var hasUpdate: Bool = false
    var tweakCount: Int = 0
    let onTap: () -> Void
    
    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Group {
                    if let icon = iconImage {
                        Image(uiImage: icon)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        ZStack {
                            Color(UIColor.tertiarySystemFill)
                            Image(systemName: placeholderSystemName)
                                .font(.system(size: 26, weight: .medium))
                                .foregroundColor(placeholderColor)
                        }
                    }
                }
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 15.5, style: .continuous))
                
                if isLaunching {
                    ZStack {
                        Color.black.opacity(0.48)
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            .scaleEffect(0.9)
                    }
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 15.5, style: .continuous))
                    .transition(.opacity)
                }
                
                RoundedRectangle(cornerRadius: 15.5, style: .continuous)
                    .stroke(
                        isRunning ? AnyShapeStyle(Color.green) : AnyShapeStyle(
                            LinearGradient(
                                colors: [Color.white.opacity(0.32), Color.primary.opacity(0.08)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        ),
                        lineWidth: isRunning ? 2 : 0.75
                    )
                    .frame(width: 64, height: 64)
                    .shadow(color: isRunning ? Color.green.opacity(0.65) : Color.clear, radius: 4)
                    .shadow(color: Color.black.opacity(0.10), radius: 8, x: 0, y: 4)
                    .shadow(color: Color.black.opacity(0.05), radius: 2, x: 0, y: 1)
                
                // 右上角极简状态角标（异常 > 可更新 > JIT）
                if hasError {
                    Image(systemName: "exclamationmark")
                        .font(.system(size: 9, weight: .black))
                        .foregroundColor(.white)
                        .frame(width: 17, height: 17)
                        .background(Color.orange)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(Color(UIColor.systemGroupedBackground), lineWidth: 1.8))
                        .frame(width: 70, height: 70, alignment: .topTrailing)
                } else if hasUpdate {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 17, height: 17)
                        .background(Color.blue)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(Color(UIColor.systemGroupedBackground), lineWidth: 1.8))
                        .frame(width: 70, height: 70, alignment: .topTrailing)
                } else if isJITEnabled {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 17, height: 17)
                        .background(
                            LinearGradient(colors: [.purple, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing)
                        )
                        .clipShape(Circle())
                        .overlay(Circle().stroke(Color(UIColor.systemGroupedBackground), lineWidth: 1.8))
                        .frame(width: 70, height: 70, alignment: .topTrailing)
                }
                
                // 右下角插件数量指示角标
                if tweakCount > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: "puzzlepiece.extension.fill")
                            .font(.system(size: 7))
                        Text("\(tweakCount)")
                            .font(.system(size: 8.5, weight: .bold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1.5)
                    .background(Color.indigo)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color(UIColor.systemGroupedBackground), lineWidth: 1.5))
                    .frame(width: 70, height: 70, alignment: .bottomTrailing)
                }
            }
            .frame(width: 70, height: 70)
            
            // 原生桌面风格应用名称（运行中时左侧附带微型绿点）
            HStack(spacing: 3.5) {
                if isRunning {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 5, height: 5)
                        .shadow(color: Color.green.opacity(0.6), radius: 2.5)
                }
                Text(accessibilityLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 76)
        }
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onTapGesture {
            guard !isLaunching else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onTap()
        }
        .accessibilityLabel(accessibilityLabel)
    }
}

/// 简洁模式自签应用图标磁贴（配合原生 ContextMenu 长按菜单）
private struct MinimalSideloadedIconTile: View {
    let app: SideloadedApp
    var hasUpdate: Bool = false
    let onTap: () -> Void
    
    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                AppIconView(app: app, size: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 15.5, style: .continuous))
                    .opacity(app.isInactive ? 0.62 : 1.0)
                    .overlay(
                        RoundedRectangle(cornerRadius: 15.5, style: .continuous)
                            .stroke(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.32), Color.primary.opacity(0.08)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.75
                            )
                    )
                    .shadow(color: Color.black.opacity(0.10), radius: 8, x: 0, y: 4)
                    .shadow(color: Color.black.opacity(0.05), radius: 2, x: 0, y: 1)

                if hasUpdate {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 17, height: 17)
                        .background(Color.blue)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(Color(UIColor.systemGroupedBackground), lineWidth: 1.8))
                        .frame(width: 70, height: 70, alignment: .topTrailing)
                } else if app.isInactive {
                    Image(systemName: "moon.zzz.fill")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 17, height: 17)
                        .background(Color.indigo)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(Color(UIColor.systemGroupedBackground), lineWidth: 1.8))
                        .frame(width: 70, height: 70, alignment: .topTrailing)
                }
            }
            .frame(width: 70, height: 70)
            
            Text(app.appName)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(app.isInactive ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 76)
        }
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onTapGesture {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onTap()
        }
        .accessibilityLabel(app.appName)
    }
}
