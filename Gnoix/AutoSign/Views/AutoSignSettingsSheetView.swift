import SwiftUI
import GnoixPluginKit
import UniformTypeIdentifiers

/// 10 槽位 App ID 周配额可视化指示条（颜色 + 高度区分已占用与可用空位）
struct AppIDQuotaSlotBar: View {
    let liveCount: Int
    let coolingCount: Int
    let unknownCount: Int
    let maxQuota: Int
    var barHeight: CGFloat = 5
    var spacing: CGFloat = 4

    private enum SlotKind {
        case live, cooling, unknown, available
    }

    private var slots: [SlotKind] {
        let total = max(1, maxQuota)
        var result: [SlotKind] = []
        result.append(contentsOf: repeatElement(.live, count: min(max(0, liveCount), total)))
        if result.count < total {
            result.append(contentsOf: repeatElement(.cooling, count: min(max(0, coolingCount), total - result.count)))
        }
        if result.count < total {
            result.append(contentsOf: repeatElement(.unknown, count: min(max(0, unknownCount), total - result.count)))
        }
        while result.count < total {
            result.append(.available)
        }
        return result
    }

    var body: some View {
        HStack(alignment: .center, spacing: spacing) {
            ForEach(Array(slots.enumerated()), id: \.offset) { _, kind in
                slotView(for: kind)
            }
        }
    }

    @ViewBuilder
    private func slotView(for kind: SlotKind) -> some View {
        if kind == .available {
            Capsule(style: .continuous)
                .fill(Color.green)
                .frame(height: barHeight + max(2.5, barHeight * 0.65))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color.green.opacity(0.28), lineWidth: 1)
                )
        } else {
            Capsule(style: .continuous)
                .fill(color(for: kind))
                .frame(height: barHeight)
        }
    }

    private func color(for kind: SlotKind) -> Color {
        switch kind {
        case .live:
            return Color.blue.opacity(0.85)
        case .cooling:
            return Color.orange
        case .unknown:
            return Color.secondary.opacity(0.4)
        case .available:
            return Color.green
        }
    }
}

// MARK: - 统一容器设置中心页签与子弹窗路由

enum ContainerSettingsTab: String, CaseIterable, Identifiable {
    case sandbox
    case signing

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sandbox: return "多任务与沙盒"
        case .signing: return "签名与证书"
        }
    }

    var icon: String {
        switch self {
        case .sandbox: return "square.stack.3d.up.fill"
        case .signing: return "checkmark.seal.fill"
        }
    }
}

enum ContainerSettingsSubSheet: Identifiable {
    case setupWizard
    case appleLogin
    case appleAccounts
    case editUDID
    case editAnisette
    case importCustomCert
    case healthCheck
    case shortcutsHelp
    case cloudCertificates
    case otaSettings
    case exportP12
    case mcpControl

    var id: String {
        switch self {
        case .setupWizard: return "setupWizard"
        case .appleLogin: return "appleLogin"
        case .appleAccounts: return "appleAccounts"
        case .editUDID: return "editUDID"
        case .editAnisette: return "editAnisette"
        case .importCustomCert: return "importCustomCert"
        case .healthCheck: return "healthCheck"
        case .shortcutsHelp: return "shortcutsHelp"
        case .cloudCertificates: return "cloudCertificates"
        case .otaSettings: return "otaSettings"
        case .exportP12: return "exportP12"
        case .mcpControl: return "mcpControl"
        }
    }
}

/// 统一容器设置中心：合并「多任务与沙盒」与「签名与证书」为单一双页签设置中心，
/// 所有二级页面与子弹窗均在中心内闭环完成，不再打断操作节奏。
struct ContainerSettingsHubView: View {
    @ObservedObject private var manager = AutoSignManager.shared
    @Binding var activeSheet: AutoSignActiveSheet?
    @Binding var activeModal: CustomModalType?
    var onTestAnisette: () -> Void = {}

    @State private var selectedTab: ContainerSettingsTab
    @State private var loadedTabs: Set<ContainerSettingsTab>
    @State private var presentedSubSheet: ContainerSettingsSubSheet?
    @Namespace private var tabNamespace
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    init(
        initialTab: ContainerSettingsTab = .sandbox,
        activeSheet: Binding<AutoSignActiveSheet?>,
        activeModal: Binding<CustomModalType?>,
        onTestAnisette: @escaping () -> Void = {}
    ) {
        self._selectedTab = State(initialValue: initialTab)
        self._loadedTabs = State(initialValue: [initialTab])
        self._activeSheet = activeSheet
        self._activeModal = activeModal
        self.onTestAnisette = onTestAnisette
    }

    private var visibleTabs: [ContainerSettingsTab] {
        manager.isAdHocDirectSignMode ? [.signing] : ContainerSettingsTab.allCases
    }

    private var effectiveTab: ContainerSettingsTab {
        manager.isAdHocDirectSignMode ? .signing : selectedTab
    }

    private var ambientTint: Color {
        switch effectiveTab {
        case .sandbox:
            return .indigo
        case .signing:
            return manager.hasCustomCertificate ? .orange : .blue
        }
    }

    private var signingNeedsAttention: Bool {
        (!manager.hasCustomCertificate && !manager.isLoggedInApple)
            || (manager.isAppleIDSigningAvailable && manager.pairingFile == nil)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                if !manager.isAdHocDirectSignMode && (loadedTabs.contains(.sandbox) || effectiveTab == .sandbox) {
                    GnoixMultitaskSettingsView(showsDoneButton: false)
                        .opacity(effectiveTab == .sandbox ? 1 : 0)
                        .allowsHitTesting(effectiveTab == .sandbox)
                        .accessibilityHidden(effectiveTab != .sandbox)
                        .zIndex(effectiveTab == .sandbox ? 1 : 0)
                }

                if loadedTabs.contains(.signing) || effectiveTab == .signing {
                    AutoSignSettingsSheetView(
                        activeSheet: $activeSheet,
                        activeModal: $activeModal,
                        showsNavigationChrome: false,
                        onOpenSubSheet: { sub in
                            presentedSubSheet = sub
                        },
                        onCloseAndSyncContainer: {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                manager.syncCertificateToLiveContainer()
                            }
                        }
                    )
                    .opacity(effectiveTab == .signing ? 1 : 0)
                    .allowsHitTesting(effectiveTab == .signing)
                    .accessibilityHidden(effectiveTab != .signing)
                    .zIndex(effectiveTab == .signing ? 1 : 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .top, spacing: 0) {
                if visibleTabs.count > 1 {
                    floatingTabBar
                        .frame(maxWidth: 720)
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                        .padding(.bottom, 8)
                }
            }
            .gnoixAmbientBackground(tint: ambientTint)
            .navigationTitle(manager.isAdHocDirectSignMode ? "自签设置" : "容器设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
            .sheet(item: $presentedSubSheet) { sub in
                switch sub {
                case .setupWizard:
                    GnoixSetupWizardView()
                case .appleLogin:
                    AppleLoginSheetView()
                case .appleAccounts:
                    AppleAccountsSheetView()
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
                            presentedSubSheet = nil
                            if testNow {
                                dismiss()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                    onTestAnisette()
                                }
                            }
                        },
                        onDismiss: {
                            presentedSubSheet = nil
                        }
                    )
                case .importCustomCert:
                    CustomCertImportSheetView()
                case .healthCheck:
                    HealthCheckSheetView()
                case .shortcutsHelp:
                    ShortcutsHelpView()
                case .cloudCertificates:
                    CloudCertificatesSheetView()
                case .otaSettings:
                    OTASettingsSheetView()
                case .exportP12:
                    ExportContainerP12SheetView()
                case .mcpControl:
                    GnoixMCPHostSheetContainer()
                }
            }
        }
    }

    private var floatingTabBar: some View {
        HStack(spacing: 4) {
            ForEach(ContainerSettingsTab.allCases) { tab in
                let isSelected = selectedTab == tab
                let tabAccent: Color = tab == .sandbox ? .indigo : (manager.hasCustomCertificate ? .orange : .blue)
                Button {
                    guard selectedTab != tab else { return }
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    loadedTabs.insert(tab)
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                        selectedTab = tab
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 13, weight: .semibold))
                        Text(tab.title)
                            .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                        if tab == .signing && signingNeedsAttention {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 6, height: 6)
                        }
                    }
                    .foregroundColor(isSelected ? (colorScheme == .dark ? .white : tabAccent) : .secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(colorScheme == .dark ? Color.white.opacity(0.18) : Color.white.opacity(0.84))
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            colorScheme == .dark ? tabAccent.opacity(0.42) : Color.black.opacity(0.06),
                                            lineWidth: 0.6
                                        )
                                )
                                .shadow(
                                    color: colorScheme == .dark ? .clear : Color.black.opacity(0.06),
                                    radius: 2,
                                    x: 0,
                                    y: 1
                                )
                                .matchedGeometryEffect(id: "containerSettingsActiveTab", in: tabNamespace)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.14 : 0.65), lineWidth: 0.7)
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.20 : 0.06),
            radius: 4,
            x: 0,
            y: 2
        )
    }
}

// MARK: - 共享图标行辅助

fileprivate func autoSignListRowLabel(
    icon: String,
    iconColor: Color,
    title: String,
    subtitle: String? = nil
) -> some View {
    HStack(spacing: 12) {
        GnoixSoftIconBadge(
            icon: icon,
            color: iconColor,
            size: 30,
            iconSize: 13.5,
            cornerRadius: 8.5
        )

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
    }
}

fileprivate func autoSignCapsuleBadge(_ text: String, color: Color) -> some View {
    Text(text)
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.12))
        .clipShape(Capsule())
}

/// 签名与证书设置面板（Apple 原生 insetGrouped 列表风格，高频/低频清晰分层）
struct AutoSignSettingsSheetView: View {
    @ObservedObject var manager = AutoSignManager.shared
    @ObservedObject private var ddiManager = GnoixDeveloperDiskImageManager.shared
    @Binding var activeSheet: AutoSignActiveSheet?
    @Binding var activeModal: CustomModalType?
    @Environment(\.presentationMode) var presentationMode

    private let showsNavigationChrome: Bool
    private let onOpenSubSheet: ((ContainerSettingsSubSheet) -> Void)?
    private let onCloseAndSyncContainer: (() -> Void)?

    /// 仅独立展示（未嵌入 ContainerSettingsHubView）时用于本地子弹窗
    @State private var localSubSheet: ContainerSettingsSubSheet?
    /// 高危操作的二次确认
    @State private var showingLogoutConfirm: Bool = false
    @State private var showingRemoveP12Confirm: Bool = false

    init(
        activeSheet: Binding<AutoSignActiveSheet?>,
        activeModal: Binding<CustomModalType?>,
        showsNavigationChrome: Bool = true,
        onOpenSubSheet: ((ContainerSettingsSubSheet) -> Void)? = nil,
        onCloseAndSyncContainer: (() -> Void)? = nil
    ) {
        self._activeSheet = activeSheet
        self._activeModal = activeModal
        self.showsNavigationChrome = showsNavigationChrome
        self.onOpenSubSheet = onOpenSubSheet
        self.onCloseAndSyncContainer = onCloseAndSyncContainer
    }

    private func openSubSheet(_ sub: ContainerSettingsSubSheet) {
        if let onOpenSubSheet {
            onOpenSubSheet(sub)
        } else {
            localSubSheet = sub
        }
    }

    private func closeAndSyncToContainer() {
        if let onCloseAndSyncContainer {
            onCloseAndSyncContainer()
        } else {
            presentationMode.wrappedValue.dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                manager.syncCertificateToLiveContainer()
            }
        }
    }

    private var needsInitialOnboardingBanner: Bool {
        (!manager.isLoggedInApple && !manager.hasCustomCertificate) || manager.pairingFile == nil
    }

    var body: some View {
        Group {
            if showsNavigationChrome {
                NavigationStack {
                    settingsListContent
                        .gnoixAmbientBackground(tint: manager.hasCustomCertificate ? .orange : .blue)
                        .navigationTitle("签名与证书")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") {
                                    presentationMode.wrappedValue.dismiss()
                                }
                                .font(.system(size: 15, weight: .semibold))
                            }
                        }
                }
                .sheet(item: $localSubSheet) { sub in
                    standaloneSubSheetContent(for: sub)
                }
            } else {
                settingsListContent
            }
        }
    }

    @ViewBuilder
    private func standaloneSubSheetContent(for sub: ContainerSettingsSubSheet) -> some View {
        switch sub {
        case .setupWizard: GnoixSetupWizardView()
        case .appleLogin: AppleLoginSheetView()
        case .appleAccounts: AppleAccountsSheetView()
        case .editUDID: EditUDIDSheetView()
        case .editAnisette:
            EditServerURLCard(
                initialURL: manager.config.anisetteServerURL,
                initialClientInfo: manager.config.clientInfo,
                initialUserAgent: manager.config.userAgent,
                initialMode: manager.config.anisetteMode,
                onSave: { newURL, newClientInfo, newUserAgent, newMode, _ in
                    manager.config.anisetteServerURL = newURL
                    manager.config.clientInfo = newClientInfo
                    manager.config.userAgent = newUserAgent
                    manager.config.anisetteMode = newMode
                    manager.saveConfig()
                    localSubSheet = nil
                },
                onDismiss: { localSubSheet = nil }
            )
        case .importCustomCert: CustomCertImportSheetView()
        case .healthCheck: HealthCheckSheetView()
        case .shortcutsHelp: ShortcutsHelpView()
        case .cloudCertificates: CloudCertificatesSheetView()
        case .otaSettings: OTASettingsSheetView()
        case .exportP12: ExportContainerP12SheetView()
        case .mcpControl: GnoixMCPHostSheetContainer()
        }
    }

    private func renewThresholdOptionTitle(_ days: Int) -> String {
        switch days {
        case 0: return "每次都续"
        default: return "剩余 ≤ \(days) 天"
        }
    }

    private var settingsListContent: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 16) {
                // 1. 顶部账号与证书状态卡
                heroDashboardCard

                // 1.5 未完成初始配置时才展示新手向导横幅，已配置用户免打扰
                if needsInitialOnboardingBanner {
                    Button {
                        openSubSheet(.setupWizard)
                    } label: {
                        HStack(spacing: 12) {
                            GnoixSoftIconBadge(
                                icon: "wand.and.stars",
                                colors: [.blue, .purple],
                                size: 36,
                                iconSize: 15.5,
                                cornerRadius: 10
                            )

                            VStack(alignment: .leading, spacing: 2.5) {
                                HStack(spacing: 6) {
                                    Text("新手配置向导")
                                        .font(.system(size: 14.5, weight: .semibold))
                                        .foregroundColor(.primary)
                                    autoSignCapsuleBadge("4 步上手", color: .purple)
                                }
                                Text("快速完成 Apple ID 登录与设备配对")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.secondary)
                            }

                            Spacer()

                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 13)
                        .gnoixCard(
                            radius: GnoixDS.cardRadius,
                            accentBorder: Color.purple.opacity(0.28),
                            tintWash: .purple
                        )
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                }

                // 2. 核心配置
                GnoixGroupedCard(title: "核心配置") {
                    // 独立 P12 证书通道（随时可导入/更换/移除，不再与 Apple ID 互斥）
                    if manager.hasCustomCertificate {
                        HStack(spacing: 10) {
                            Button {
                                openSubSheet(.importCustomCert)
                            } label: {
                                HStack {
                                    autoSignListRowLabel(
                                        icon: "key.fill",
                                        iconColor: .orange,
                                        title: "管理独立 P12 证书",
                                        subtitle: "查看或更换当前有效证书"
                                    )
                                    Spacer(minLength: 4)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(GnoixPressButtonStyle())

                            Button(role: .destructive) {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                showingRemoveP12Confirm = true
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11, weight: .semibold))
                                    Text("移除")
                                        .font(.system(size: 12, weight: .semibold))
                                }
                                .foregroundColor(.red)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.red.opacity(0.12), in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.red.opacity(0.22), lineWidth: 0.6)
                                )
                            }
                            .buttonStyle(GnoixPressButtonStyle())
                            .accessibilityLabel("移除当前 P12 证书")
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                    } else {
                        Button {
                            openSubSheet(.importCustomCert)
                        } label: {
                            HStack {
                                autoSignListRowLabel(
                                    icon: "doc.badge.plus",
                                    iconColor: .teal,
                                    title: "导入独立 P12 证书",
                                    subtitle: "使用个人/企业 P12 证书签名 · 本地 OTA 直装"
                                )
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(Color(UIColor.tertiaryLabel))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(GnoixPressButtonStyle())
                    }

                    // Apple ID 7 天签名通道：未登录且无已保存账号时才在此展示登录入口，避免与顶部卡片重复
                    if !manager.isLoggedInApple && manager.savedAppleAccounts.isEmpty {
                        GnoixRowDivider(leadingInset: 56)

                        Button {
                            openSubSheet(.appleLogin)
                        } label: {
                            HStack {
                                autoSignListRowLabel(
                                    icon: "person.badge.key.fill",
                                    iconColor: .blue,
                                    title: "登录 Apple ID",
                                    subtitle: "7 天签名安装通道 · 配对后 Wi-Fi / 热点免 VPN 直连"
                                )
                                Spacer()
                                autoSignCapsuleBadge("保留通道", color: .blue)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(GnoixPressButtonStyle())
                    }

                    GnoixRowDivider(leadingInset: 56)

                    Button {
                        openSubSheet(.editUDID)
                    } label: {
                        HStack {
                            autoSignListRowLabel(
                                icon: "link.circle.fill",
                                iconColor: .teal,
                                title: "设备配对凭证",
                                subtitle: "端内直装、同步与内置 JIT 必需"
                            )
                            Spacer()
                            autoSignCapsuleBadge(
                                manager.pairingFile == nil ? "待导入" : (manager.pairingCredentialRejected ? "已失效" : "已配对"),
                                color: manager.pairingFile == nil ? .orange : (manager.pairingCredentialRejected ? .red : .teal)
                            )
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(GnoixPressButtonStyle())

                    GnoixRowDivider(leadingInset: 56)

                    Button {
                        openSubSheet(.editAnisette)
                    } label: {
                        HStack {
                            autoSignListRowLabel(
                                icon: "cpu.fill",
                                iconColor: manager.config.anisetteMode == .onDevice ? .green : .blue,
                                title: "Anisette 引擎",
                                subtitle: manager.config.anisetteSummarySubtitle
                            )
                            Spacer()
                            autoSignCapsuleBadge(
                                manager.config.anisetteMode.shortBadge,
                                color: manager.config.anisetteMode == .onDevice ? .green : .blue
                            )
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(GnoixPressButtonStyle())

                    GnoixRowDivider(leadingInset: 56)

                    Button {
                        openSubSheet(.healthCheck)
                    } label: {
                        HStack {
                            autoSignListRowLabel(
                                icon: "lock.shield.fill",
                                iconColor: .teal,
                                title: "本机通道",
                                subtitle: "Wi-Fi / 热点自动免 VPN 直连，纯蜂窝回退回环"
                            )
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(GnoixPressButtonStyle())

                    GnoixRowDivider(leadingInset: 56)

                    Button {
                        guard !ddiManager.isBusy else { return }
                        Task {
                            if ddiManager.isMounted {
                                _ = await ddiManager.refreshStatus()
                            } else {
                                do {
                                    try await ddiManager.ensureMounted(force: true)
                                } catch {
                                    // 失败原因已写入 ddiManager.state
                                }
                            }
                        }
                    } label: {
                        HStack {
                            autoSignListRowLabel(
                                icon: "memorychip.fill",
                                iconColor: .purple,
                                title: "JIT 开发者镜像 (DDI)",
                                subtitle: "多任务 / 影核真 JIT 必需 · 宿主自动挂载"
                            )
                            Spacer()
                            if ddiManager.isBusy {
                                ProgressView().scaleEffect(0.8)
                            } else {
                                autoSignCapsuleBadge(
                                    ddiManager.isMounted ? "已挂载" : (ddiManager.isFailed ? "需处理" : "未挂载"),
                                    color: ddiManager.isMounted ? .green : (ddiManager.isFailed ? .red : .orange)
                                )
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(GnoixPressButtonStyle())

                    GnoixRowDivider(leadingInset: 56)

                    HStack {
                        autoSignListRowLabel(
                            icon: "calendar.badge.clock",
                            iconColor: .blue,
                            title: "自动续签阈值",
                            subtitle: manager.config.renewThresholdDays == 0 ? "每次触发都无感刷新" : "剩余有效期 ≤ \(manager.config.renewThresholdDays) 天时续签"
                        )
                        Spacer()
                        Menu {
                            ForEach([0, 5, 3, 1], id: \.self) { days in
                                Button {
                                    manager.config.renewThresholdDays = days
                                    manager.saveConfig()
                                } label: {
                                    if manager.config.renewThresholdDays == days {
                                        Label(renewThresholdOptionTitle(days), systemImage: "checkmark")
                                    } else {
                                        Text(renewThresholdOptionTitle(days))
                                    }
                                }
                            }
                        } label: {
                            GnoixMenuValueChip(
                                text: renewThresholdOptionTitle(manager.config.renewThresholdDays),
                                tint: .blue
                            )
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)

                    GnoixRowDivider(leadingInset: 56)

                    Button {
                        openSubSheet(.shortcutsHelp)
                    } label: {
                        HStack {
                            autoSignListRowLabel(
                                icon: "sparkles.rectangle.stack.fill",
                                iconColor: .pink,
                                title: "快捷指令自动续签指引",
                                subtitle: "配置系统自动化，后台定时无感防掉签"
                            )
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                }

                // 2.5 3 App 自动突破插件设置（无界面插件在宿主设置中配置）
                ThreeAppBypassSettingsSection()

                // 3. 开发者工具（收拢低频极客选项）
                GnoixGroupedCard(title: "更多工具") {
                    NavigationLink {
                        AutoSignAdvancedSettingsView(
                            onOpenSubSheet: openSubSheet,
                            onSyncToContainer: closeAndSyncToContainer
                        )
                    } label: {
                        HStack {
                            autoSignListRowLabel(
                                icon: "slider.horizontal.3",
                                iconColor: .indigo,
                                title: "开发者工具",
                                subtitle: manager.isAdHocDirectSignMode ? "同步外部 LC · 证书导出 · OTA · MCP" : "证书导出 · MCP · 续签密钥 · 组件替换"
                            )
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                }
            }
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 32)
        }
        .gnoixSoftTopScrollEdge()
        .confirmationDialog(
            "退出 Apple ID？",
            isPresented: $showingLogoutConfirm,
            titleVisibility: .visible
        ) {
            Button("退出登录", role: .destructive) {
                presentationMode.wrappedValue.dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    manager.logoutAppleID()
                }
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("将清除本机保存的账号密码与登录会话；已安装的应用与证书不受影响，但自动续签会停止。")
        }
        .confirmationDialog(
            "移除当前 P12 证书？",
            isPresented: $showingRemoveP12Confirm,
            titleVisibility: .visible
        ) {
            Button("移除证书", role: .destructive) {
                presentationMode.wrappedValue.dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    manager.removeCustomCertificate()
                }
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("将删除本机保存的 P12 与描述文件；Apple ID 7 天签名通道与已安装应用不受影响。若本机是唯一副本，删除后无法恢复。")
        }
    }

    // MARK: - 顶部账号与证书状态卡

    @ViewBuilder
    private var heroDashboardCard: some View {
        let isDistribution = SigningEngine.shared.isHostDistributionSigned
        let isDualChannel = !isDistribution && manager.hasCustomCertificate
        let heroAccent: Color = manager.hasCustomCertificate ? .orange : (isDistribution ? .teal : .blue)
        let heroIcon = (manager.hasCustomCertificate || isDistribution) ? "key.fill" : "apple.logo"
        let heroColors: [Color] = manager.hasCustomCertificate ? [.orange, .pink] : (isDistribution ? [.teal, .blue] : [.blue, .indigo])
        let canManageAccounts = manager.isLoggedInApple || !manager.savedAppleAccounts.isEmpty
        let heroTitle: String = {
            if isDualChannel { return "ID 签宿主 · 已配 P12" }
            if manager.hasCustomCertificate { return "独立 P12 证书" }
            if manager.isLoggedInApple {
                let email = manager.displayedActiveAppleID.trimmingCharacters(in: .whitespacesAndNewlines)
                return email.isEmpty ? "Apple ID 账号" : email
            }
            if !manager.savedAppleAccounts.isEmpty { return "未激活 Apple ID" }
            if isDistribution { return "分发证书宿主 · 直签模式" }
            return "免费 Apple ID 签"
        }()
        let heroFallbackSubtitle: String = {
            if manager.hasCustomCertificate { return manager.certInfo.teamName ?? "独立分发证书" }
            if isDistribution { return "已支持直签与内置回环 · 可登录 Apple ID 或导入 P12" }
            return "点击登录 · 7 天自动续签"
        }()
        let sessionNeedsRefresh: Bool = {
            guard manager.isLoggedInApple, !manager.displayedActiveAppleID.isEmpty else { return false }
            return !SigningBackendRegistry.shared.current.backendSessionHealth(appleID: manager.displayedActiveAppleID).isHealthy
        }()
        let displayedDays: Int = {
            if isDualChannel, let hostDays = SigningEngine.shared.inspectHostEmbeddedCertificate()?.daysRemaining {
                return max(0, hostDays)
            }
            return max(0, manager.certInfo.daysRemaining)
        }()
        let daysColor: Color = displayedDays > 3 ? .green : .orange

        let trimmedActiveEmail = manager.displayedActiveAppleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let useAccountAvatar = !isDistribution && !manager.hasCustomCertificate && manager.isLoggedInApple && !trimmedActiveEmail.isEmpty
        let accountInitial: String = {
            if let ch = trimmedActiveEmail.first {
                return String(ch).uppercased()
            }
            return "A"
        }()

        let headerRowContent = HStack(spacing: 12) {
            if useAccountAvatar {
                let avatarColors = AppleAccountPalette.gradientColors(forEmail: trimmedActiveEmail)
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: avatarColors,
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 44, height: 44)
                    .overlay(
                        Text(accountInitial)
                            .font(.system(size: 19, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                    )
            } else {
                GnoixSoftIconBadge(
                    icon: heroIcon,
                    colors: heroColors,
                    size: 44,
                    iconSize: 19,
                    cornerRadius: 13
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(heroTitle)
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if manager.isLoggedInApple || isDualChannel {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(daysColor)
                            .frame(width: 6, height: 6)

                        Text(isDualChannel ? "宿主剩 \(displayedDays) 天" : "剩余 \(displayedDays) 天")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(daysColor)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)

                        if isDualChannel, !trimmedActiveEmail.isEmpty {
                            Text("·")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                            Text(trimmedActiveEmail)
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else if let displayedTeam = manager.displayedTeamID, !displayedTeam.isEmpty {
                            Text("·")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                            Text(displayedTeam)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }

                        if sessionNeedsRefresh {
                            Text("需刷新")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundColor(.orange)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                } else if !manager.savedAppleAccounts.isEmpty {
                    Text("共保存 \(manager.savedAppleAccounts.count) 个账号 · 点击恢复")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                } else {
                    Text(heroFallbackSubtitle)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if canManageAccounts {
                let chipColor: Color = manager.isLoggedInApple ? .blue : .orange
                let isMultiActive = manager.isLoggedInApple && manager.savedAppleAccounts.count > 1

                HStack(spacing: 4) {
                    if !manager.isLoggedInApple {
                        Text("恢复(\(manager.savedAppleAccounts.count))")
                            .font(.system(size: 11.5, weight: .semibold))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                    } else if isMultiActive {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 9.5, weight: .bold))
                        Text("\(manager.savedAppleAccounts.count) 账号")
                            .font(.system(size: 11.5, weight: .semibold))
                    } else {
                        Text("账号")
                            .font(.system(size: 11.5, weight: .semibold))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                    }
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundColor(chipColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(chipColor.opacity(0.12))
                .overlay(
                    Capsule().strokeBorder(chipColor.opacity(0.22), lineWidth: 0.7)
                )
                .clipShape(Capsule())
            } else {
                Text("\(displayedDays) 天")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundColor(daysColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(daysColor.opacity(0.12))
                    .overlay(
                        Capsule().strokeBorder(daysColor.opacity(0.22), lineWidth: 0.7)
                    )
                    .clipShape(Capsule())
            }
        }
        .contentShape(Rectangle())

        VStack(spacing: 14) {
            if canManageAccounts {
                Button {
                    openSubSheet(.appleAccounts)
                } label: {
                    headerRowContent
                }
                .buttonStyle(GnoixPressButtonStyle())
            } else if !isDistribution && !manager.hasCustomCertificate {
                Button {
                    openSubSheet(.appleLogin)
                } label: {
                    headerRowContent
                }
                .buttonStyle(GnoixPressButtonStyle())
            } else {
                headerRowContent
            }

            if manager.isLoggedInApple && !manager.displayedActiveAppleID.isEmpty {
                GnoixRowDivider(leadingInset: 0)

                NavigationLink {
                    RegisteredAppIDsDetailView(showsCloseButton: false)
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "number.square.fill")
                                .font(.system(size: 13))
                                .foregroundColor(.purple)
                            Text("App ID 周配额")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.primary)
                            Spacer()
                            Text("\(manager.displayedUsedAppIDQuota)/\(manager.displayedMaxAppIDQuota)")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundColor(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                        }

                        AppIDQuotaSlotBar(
                            liveCount: manager.displayedRegisteredAppIDs.count,
                            coolingCount: manager.displayedCoolingHistoryAppIDs.count,
                            unknownCount: manager.displayedUnknownHistoricalAppIDQuota,
                            maxQuota: manager.displayedMaxAppIDQuota,
                            barHeight: 5.5,
                            spacing: 4
                        )
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(GnoixPressButtonStyle())

                HStack(spacing: 10) {
                    Button {
                        openSubSheet(.cloudCertificates)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "signature")
                                .font(.system(size: 12, weight: .semibold))
                            Text("云端证书")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .foregroundColor(.blue)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background(Color.blue.opacity(0.11))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(Color.blue.opacity(0.20), lineWidth: 0.6)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(GnoixPressButtonStyle())

                    Button(role: .destructive) {
                        showingLogoutConfirm = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "rectangle.portrait.and.arrow.right")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("退出账号")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .foregroundColor(.red)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background(Color.red.opacity(0.10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(Color.red.opacity(0.18), lineWidth: 0.6)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                }
            }
        }
        .padding(16)
        .gnoixCard(
            radius: GnoixDS.heroRadius,
            accentBorder: heroAccent.opacity(0.24),
            tintWash: heroAccent
        )
    }
}

// MARK: - 二级子页：开发者工具（统一收口全App低频极客选项）

struct AutoSignAdvancedSettingsView: View {
    @ObservedObject private var manager = AutoSignManager.shared
    @ObservedObject private var multitaskManager = GnoixMultitaskManager.shared
    @ObservedObject private var switcherPluginManager = GnoixSwitcherPluginManager.shared
    @ObservedObject private var mcpRegistry = GnoixMCPRegistry.shared

    let onOpenSubSheet: (ContainerSettingsSubSheet) -> Void
    let onSyncToContainer: () -> Void

    @State private var showShortcutsSecretSection = false
    @State private var showCustomSwitcherSection = false
    @State private var switcherStatusMessage: String? = nil
    @State private var isImportingSwitcherPlugin = false
    @State private var showingResetMultitaskAlert = false

    var body: some View {
        List {
            if manager.hasCustomCertificate {
                Section {
                    Button {
                        onOpenSubSheet(.otaSettings)
                    } label: {
                        HStack {
                            autoSignListRowLabel(
                                icon: "antenna.radiowaves.left.and.right",
                                iconColor: .cyan,
                                title: "无线直装设置 (Ad-Hoc OTA)",
                                subtitle: "配置局域网直装清单与公信分发通道"
                            )
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                        }
                    }
                } header: {
                    Text("签名分发")
                }
            }

            Section {
                Button {
                    onOpenSubSheet(.exportP12)
                } label: {
                    HStack {
                        autoSignListRowLabel(
                            icon: "arrow.up.doc.fill",
                            iconColor: .purple,
                            title: manager.isAdHocDirectSignMode ? "导出 P12 证书" : "导出容器 P12 证书",
                            subtitle: "自定义密码安全导出 .p12 证书文件"
                        )
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                }

                Button {
                    onSyncToContainer()
                } label: {
                    HStack {
                        autoSignListRowLabel(
                            icon: "shippingbox.fill",
                            iconColor: .indigo,
                            title: manager.isAdHocDirectSignMode ? "同步证书至外部 LiveContainer" : "同步证书至容器",
                            subtitle: manager.isAdHocDirectSignMode ? "将证书同步至外部 LiveContainer（免 JIT）" : "注入内置容器或外部 LiveContainer"
                        )
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                }

                // 第 0 批 hotd0g：SibootRescue 不再自动同步，仅保留用户显式导出救援包入口
                Button {
                    manager.presentRescueBundleExport()
                } label: {
                    HStack {
                        autoSignListRowLabel(
                            icon: "lifepreserver.fill",
                            iconColor: .orange,
                            title: "显式导出救援包",
                            subtitle: "手动打包配对与开发者会话（不自动写入 Documents）"
                        )
                        Spacer()
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                }
            } header: {
                Text("证书工具")
            }

            Section {
                Button {
                    onOpenSubSheet(.mcpControl)
                } label: {
                    HStack {
                        autoSignListRowLabel(
                            icon: "terminal.fill",
                            iconColor: .teal,
                            title: "AI 插件调试 (MCP)",
                            subtitle: mcpRegistry.isPluginLoaded
                                ? (mcpRegistry.isRunning ? "监听中 · 允许 AI 编码助手远程排查" : "支持 Claude Desktop / Cursor 远程调试")
                                : "按需插件 · 支持 Claude Desktop / Cursor 远程调试"
                        )
                        Spacer()
                        autoSignCapsuleBadge(
                            mcpRegistry.isPluginLoaded ? (mcpRegistry.isRunning ? "监听中" : "未启动") : "按需插件",
                            color: mcpRegistry.isRunning ? .green : .secondary
                        )
                    }
                }

                DisclosureGroup(isExpanded: $showShortcutsSecretSection) {
                    HStack {
                        Text("状态")
                            .font(.system(size: 14))
                        Spacer()
                        autoSignCapsuleBadge(
                            manager.config.shortcutsSecretKey.isEmpty ? "未启用" : "已启用",
                            color: manager.config.shortcutsSecretKey.isEmpty ? .secondary : .green
                        )
                    }

                    if manager.config.shortcutsSecretKey.isEmpty {
                        Button {
                            manager.config.shortcutsSecretKey = makeShortcutsSecret()
                            manager.saveConfig()
                        } label: {
                            Label("生成随机密钥并启用", systemImage: "plus.circle.fill")
                        }
                    } else {
                        Text(manager.config.shortcutsSecretKey)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.primary)
                            .textSelection(.enabled)

                        Button {
                            UIPasteboard.general.string = manager.config.shortcutsSecretKey
                        } label: {
                            Label("复制密钥", systemImage: "doc.on.doc")
                        }

                        Button {
                            manager.config.shortcutsSecretKey = makeShortcutsSecret()
                            manager.saveConfig()
                        } label: {
                            Label("重新生成密钥", systemImage: "arrow.clockwise")
                        }

                        Button(role: .destructive) {
                            manager.config.shortcutsSecretKey = ""
                            manager.saveConfig()
                        } label: {
                            Label("停用密钥", systemImage: "xmark.circle")
                        }
                    }

                    Text("启用后通过 URL（gnoix://autosign/renew）触发续签时必须携带 ?secret= 参数；系统快捷指令（AppIntent）不受影响。")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                } label: {
                    autoSignListRowLabel(
                        icon: "key.fill",
                        iconColor: .pink,
                        title: "URL 续签安全密钥",
                        subtitle: manager.config.shortcutsSecretKey.isEmpty ? "未启用（防止外部 URL 未授权触发）" : "已启用鉴权"
                    )
                }

                if !manager.isAdHocDirectSignMode {
                    DisclosureGroup(isExpanded: $showCustomSwitcherSection) {
                        Toggle(isOn: $switcherPluginManager.usePluginSidebar) {
                            Text("使用可替换侧边栏组件")
                                .font(.system(size: 14.5))
                        }
                        .tint(.blue)

                        HStack {
                            Text("当前组件")
                                .font(.system(size: 14))
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(switcherPluginManager.activePluginDisplayName)
                                    .font(.system(size: 13, weight: .semibold))
                                Text(switcherPluginManager.pendingRestartAfterSwap ? "重启 Gnoix 后生效" : (switcherPluginManager.isPluginLoadedInHost ? "运行中" : "按需加载"))
                                    .font(.system(size: 11))
                                    .foregroundColor(switcherPluginManager.pendingRestartAfterSwap ? .orange : .green)
                            }
                        }

                        Button {
                            guard !isImportingSwitcherPlugin else { return }
                            let dylibTypes = [
                                UTType("com.apple.mach-o-dylib"),
                                UTType(filenameExtension: "dylib")
                            ].compactMap { $0 }
                            DocumentPickerHelper.pickDocument(contentTypes: dylibTypes, asCopy: true) { url in
                                let access = url.startAccessingSecurityScopedResource()
                                let staged = (try? DocumentPickerHelper.stageFileToSandboxSafely(from: url, subdirectory: "PickedFiles")) ?? url
                                if access { url.stopAccessingSecurityScopedResource() }
                                isImportingSwitcherPlugin = true
                                switcherStatusMessage = "正在校验并签名侧边栏组件…"
                                Task {
                                    let res = await switcherPluginManager.importCustomPlugin(from: staged)
                                    await MainActor.run {
                                        isImportingSwitcherPlugin = false
                                        switcherStatusMessage = res.message
                                    }
                                }
                            } onCancel: {}
                        } label: {
                            HStack {
                                Label(isImportingSwitcherPlugin ? "正在导入组件…" : "导入 / 替换侧边栏组件 (.dylib)", systemImage: "square.and.arrow.down.fill")
                                Spacer()
                                if isImportingSwitcherPlugin {
                                    ProgressView().controlSize(.small)
                                }
                            }
                        }
                        .disabled(isImportingSwitcherPlugin)

                        if switcherPluginManager.isUsingCustomPlugin {
                            Button(role: .destructive) {
                                switcherPluginManager.resetToBuiltInPlugin()
                                switcherStatusMessage = "已恢复默认内置 LCSwitcher 组件，完全重启 Gnoix 后生效。"
                            } label: {
                                Label("恢复内置 LCSwitcher 组件", systemImage: "arrow.counterclockwise")
                            }
                        }

                        if let switcherStatusMessage {
                            Text(switcherStatusMessage)
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                        }
                    } label: {
                        autoSignListRowLabel(
                            icon: "wrench.and.screwdriver.fill",
                            iconColor: .gray,
                            title: "替换宿主侧边栏组件 (.dylib)",
                            subtitle: switcherPluginManager.activePluginDisplayName
                        )
                    }
                }
            } header: {
                Text("高阶扩展与调试")
            }

            if !manager.isAdHocDirectSignMode {
                Section {
                    Button(role: .destructive) {
                        showingResetMultitaskAlert = true
                    } label: {
                        HStack {
                            Spacer()
                            Text("恢复默认多任务设置")
                                .font(.system(size: 15, weight: .medium))
                            Spacer()
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .gnoixAmbientBackground(tint: .indigo)
        .navigationTitle("开发者工具")
        .navigationBarTitleDisplayMode(.inline)
        .alert("恢复默认设置", isPresented: $showingResetMultitaskAlert) {
            Button("取消", role: .cancel) {}
            Button("确定重置", role: .destructive) {
                multitaskManager.resetMultitaskSettings()
            }
        } message: {
            Text("将重置所有多任务窗口、后台保活与侧边栏设置。")
        }
    }

    private func makeShortcutsSecret() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}

/// 独立 Apple ID 登录弹窗 (Sheet)
struct AppleLoginSheetView: View {
    private enum LoginField: Hashable {
        case appleID
        case password
    }

    var isAddingAccount: Bool = false
    var prefillAppleID: String? = nil

    @Environment(\.presentationMode) var presentationMode
    @ObservedObject var manager = AutoSignManager.shared
    @State private var inputAppleID: String = ""
    @State private var inputPassword: String = ""
    @State private var showPassword: Bool = false
    @State private var showingAnisetteConfigModal: Bool = false
    @State private var initialLoginCompletionCount: Int = 0
    @FocusState private var focusedField: LoginField?
    @FocusState private var is2FAFocused: Bool
    
    var body: some View {
        NavigationStack {
            ScrollView {
                if manager.showingTwoFactorInput {
                    twoFactorContentView
                        .transition(.opacity.combined(with: .move(edge: .trailing)))
                } else {
                    loginCredentialsContentView
                        .transition(.opacity.combined(with: .move(edge: .leading)))
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle(LocalizedStringKey(manager.showingTwoFactorInput ? "双重认证" : (isAddingAccount && prefillAppleID == nil ? "添加 Apple ID" : "登录 Apple ID")))
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showingAnisetteConfigModal) {
                EditServerURLCard(
                    initialURL: manager.config.anisetteServerURL,
                    initialClientInfo: manager.config.clientInfo,
                    initialUserAgent: manager.config.userAgent,
                    initialMode: manager.config.anisetteMode,
                    onSave: { newURL, newClientInfo, newUserAgent, newMode, _ in
                        manager.config.anisetteServerURL = newURL
                        manager.config.clientInfo = newClientInfo
                        manager.config.userAgent = newUserAgent
                        manager.config.anisetteMode = newMode
                        manager.saveConfig()
                        showingAnisetteConfigModal = false
                    },
                    onDismiss: {
                        showingAnisetteConfigModal = false
                    }
                )
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") {
                        dismissKeyboard()
                        if manager.showingTwoFactorInput {
                            manager.cancelTwoFactor()
                        } else {
                            presentationMode.wrappedValue.dismiss()
                        }
                    }
                    .disabled(manager.isLoggingInApple || manager.isProcessing)
                }
                
                if manager.showingTwoFactorInput {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        if manager.isProcessing {
                            ProgressView().scaleEffect(0.8)
                        } else {
                            Button("确定") {
                                dismissKeyboard()
                                manager.submitTwoFactorCode()
                            }
                            .font(.system(size: 15, weight: .semibold))
                            .disabled(manager.twoFactorCode.count < 6)
                        }
                    }
                }
            }
            .onChange(of: manager.showingTwoFactorInput) { show in
                if show {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        is2FAFocused = true
                    }
                } else {
                    is2FAFocused = false
                }
            }
            .onChange(of: manager.isLoggingInApple) { loggingIn in
                if loggingIn {
                    dismissKeyboard()
                }
            }
            .onChange(of: manager.isProcessing) { processing in
                if processing {
                    dismissKeyboard()
                }
            }
            .onChange(of: manager.isLoggedInApple) { loggedIn in
                if loggedIn && !isAddingAccount {
                    dismissKeyboard()
                    presentationMode.wrappedValue.dismiss()
                }
            }
            .onChange(of: manager.appleLoginCompletionCount) { count in
                if count > initialLoginCompletionCount {
                    dismissKeyboard()
                    presentationMode.wrappedValue.dismiss()
                }
            }
            .onChange(of: manager.showingAlert) { show in
                // 收到提示弹窗且不是在等待 2FA 输入时，自动关闭登录窗口以展示返回弹窗
                if show && !manager.showingTwoFactorInput {
                    dismissKeyboard()
                    presentationMode.wrappedValue.dismiss()
                }
            }
            .onAppear {
                manager.isAppleLoginSheetActive = true
                initialLoginCompletionCount = manager.appleLoginCompletionCount
                if isAddingAccount {
                    if let prefill = prefillAppleID, !prefill.isEmpty {
                        inputAppleID = prefill
                    } else {
                        inputAppleID = ""
                    }
                    inputPassword = ""
                } else {
                    if !manager.config.appleID.isEmpty {
                        inputAppleID = manager.config.appleID
                    }
                    if let savedPwd = SecureStore.value(for: "gnoix_apple_password") ?? SecureStore.value(for: "wftv_apple_password") ?? (manager.applePassword.isEmpty ? nil : manager.applePassword) {
                        inputPassword = savedPwd
                    }
                }
            }
            .onDisappear {
                manager.isAppleLoginSheetActive = false
                if manager.isLoggingInApple && !manager.showingTwoFactorInput {
                    manager.cancelInFlightLoginIfNeeded()
                }
            }
        }
    }

    private func dismissKeyboard() {
        focusedField = nil
        is2FAFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func triggerLogin() {
        dismissKeyboard()
        guard !manager.isLoggingInApple else { return }
        let aid = inputAppleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let pwd = inputPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !aid.isEmpty else {
            manager.alertMessage = "请先填写 Apple ID 账号邮箱"
            manager.showingAlert = true
            return
        }
        guard !pwd.isEmpty else {
            manager.alertMessage = "请先填写 Apple ID 密码"
            manager.showingAlert = true
            return
        }

        manager.loginAppleID(appleID: aid, password: pwd) { _, _ in
            // 🌟 只要有了最终结果（无论成功还是失败），立即关闭登录窗口
            DispatchQueue.main.async {
                dismissKeyboard()
                presentationMode.wrappedValue.dismiss()
            }
        }
    }

    private func heroBadge(systemName: String) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.16, green: 0.54, blue: 1.0), Color(red: 0.28, green: 0.36, blue: 0.96)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 56, height: 56)
                .shadow(color: Color.accentColor.opacity(0.28), radius: 10, x: 0, y: 5)
            Image(systemName: systemName)
                .font(.system(size: 25, weight: .semibold))
                .foregroundColor(.white)
        }
    }
    
    @ViewBuilder
    private var twoFactorContentView: some View {
        VStack(spacing: 20) {
            Spacer().frame(height: 6)
            
            heroBadge(systemName: "lock.shield.fill")
            
            VStack(spacing: 6) {
                Text("输入 6 位验证码")
                    .font(.system(size: 20, weight: .bold))
                Text(manager.twoFactorMethod == "sms"
                     ? "已向您的受信任手机号发送短信验证码，请输入 6 位数字"
                     : "已向您的受信任设备发送验证码，收不到可切换短信验证")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
            }

            // 验证方式切换：受信任设备弹窗 / 短信验证
            HStack(spacing: 10) {
                Button {
                    manager.resendTrustedDeviceTwoFactor()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "iphone.radiowaves.left.and.right")
                        Text("设备弹窗")
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .background(manager.twoFactorMethod == "trusteddevice" ? Color.accentColor.opacity(0.16) : Color(UIColor.secondarySystemGroupedBackground))
                    .foregroundColor(manager.twoFactorMethod == "trusteddevice" ? .accentColor : .secondary)
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .stroke(manager.twoFactorMethod == "trusteddevice" ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.06), lineWidth: 0.8)
                    )
                }
                .disabled(manager.isSendingTwoFactorCode || manager.isProcessing)

                if manager.twoFactorTrustedPhones.count > 1 {
                    Menu {
                        ForEach(manager.twoFactorTrustedPhones, id: \.id) { phone in
                            Button(phone.display) {
                                manager.requestTwoFactorSMS(phoneID: phone.id)
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "message.fill")
                            Text(manager.isSendingTwoFactorCode ? "发送中..." : "短信验证")
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(manager.twoFactorMethod == "sms" ? Color.accentColor.opacity(0.16) : Color(UIColor.secondarySystemGroupedBackground))
                        .foregroundColor(manager.twoFactorMethod == "sms" ? .accentColor : .secondary)
                        .clipShape(Capsule())
                        .overlay(
                            Capsule()
                                .stroke(manager.twoFactorMethod == "sms" ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.06), lineWidth: 0.8)
                        )
                    }
                    .disabled(manager.isSendingTwoFactorCode || manager.isProcessing)
                } else {
                    Button {
                        manager.requestTwoFactorSMS()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "message.fill")
                            Text(manager.isSendingTwoFactorCode ? "发送中..." : (manager.twoFactorMethod == "sms" ? "重发短信" : "改用短信验证"))
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(manager.twoFactorMethod == "sms" ? Color.accentColor.opacity(0.16) : Color(UIColor.secondarySystemGroupedBackground))
                        .foregroundColor(manager.twoFactorMethod == "sms" ? .accentColor : .secondary)
                        .clipShape(Capsule())
                        .overlay(
                            Capsule()
                                .stroke(manager.twoFactorMethod == "sms" ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.06), lineWidth: 0.8)
                        )
                    }
                    .disabled(manager.isSendingTwoFactorCode || manager.isProcessing)
                }
            }
            .onAppear {
                manager.loadTwoFactorTrustedPhones()
            }
            
            TextField("000000", text: $manager.twoFactorCode)
                .focused($is2FAFocused)
                .font(.system(size: 34, weight: .bold, design: .monospaced))
                .multilineTextAlignment(.center)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .disabled(manager.isProcessing)
                .padding(.vertical, 16)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(16)
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(is2FAFocused ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.08), lineWidth: is2FAFocused ? 1.5 : 0.8)
                )
                .opacity(manager.isProcessing ? 0.6 : 1)
                .padding(.horizontal, 20)
                .onChange(of: manager.twoFactorCode) { newValue in
                    let filtered = newValue.filter { $0.isNumber }
                    if filtered.count > 6 {
                        manager.twoFactorCode = String(filtered.prefix(6))
                    } else if filtered != newValue {
                        manager.twoFactorCode = filtered
                    }
                    if filtered.count == 6 && !manager.isProcessing {
                        dismissKeyboard()
                        manager.submitTwoFactorCode()
                    }
                }
            
            if manager.isProcessing {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.85)
                    Text(manager.statusMessage.isEmpty ? "正在校验 6 位验证码…" : manager.statusMessage)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.accentColor)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.accentColor.opacity(0.08))
                .cornerRadius(12)
            } else if manager.statusMessage.contains("过期") || manager.statusMessage.contains("失效") || manager.statusMessage.contains("新验证码") || manager.statusMessage.contains("不正确") || manager.statusMessage.contains("重新获取") || manager.statusMessage.contains("短信发送失败") {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.system(size: 12))
                    Text(manager.statusMessage)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.orange)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.orange.opacity(0.12))
                .cornerRadius(10)
                .padding(.horizontal, 20)
            }
            
            Button(action: {
                dismissKeyboard()
                manager.submitTwoFactorCode()
            }) {
                HStack(spacing: 8) {
                    Spacer()
                    if manager.isProcessing {
                        ProgressView().progressViewStyle(CircularProgressViewStyle(tint: .white))
                        Text("正在验证…")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                    } else {
                        Text("提交验证码")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    Spacer()
                }
                .frame(height: 50)
                .background(
                    Group {
                        if manager.twoFactorCode.count == 6 && !manager.isProcessing {
                            LinearGradient(
                                colors: [Color(red: 0.14, green: 0.52, blue: 1.0), Color(red: 0.27, green: 0.36, blue: 0.96)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        } else {
                            Color(UIColor.systemGray4)
                        }
                    }
                )
                .cornerRadius(14)
                .shadow(color: manager.twoFactorCode.count == 6 && !manager.isProcessing ? Color.accentColor.opacity(0.28) : .clear, radius: 8, x: 0, y: 4)
            }
            .disabled(manager.twoFactorCode.count < 6 || manager.isProcessing)
            .padding(.horizontal, 20)
            
            Button(action: {
                dismissKeyboard()
                manager.cancelTwoFactor()
            }) {
                Text("返回重新输入账号密码")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .disabled(manager.isProcessing)
            
            HStack(spacing: 6) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                Text("若未弹出验证码，请查看其他受信任设备（iPad / Mac）。")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 20)
            .padding(.top, 2)
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 24)
        .confirmationDialog(
            manager.twoFactorSMSRecoveryMessage.isEmpty ? "短信发送失败" : manager.twoFactorSMSRecoveryMessage,
            isPresented: $manager.showingTwoFactorSMSRecovery,
            titleVisibility: .visible
        ) {
            smsRecoveryActions
        }
    }

    @ViewBuilder
    private var smsRecoveryActions: some View {
        ForEach(manager.twoFactorTrustedPhones, id: \.id) { phone in
            Button("重试 \(phone.display)") {
                manager.retryTwoFactorSMSAfterRecovery(phoneID: phone.id)
            }
        }
        if manager.twoFactorSMSAllowsTrustedDevice {
            Button("改用受信任设备验证") {
                manager.switchToTrustedDeviceAfterSMSFailure()
            }
        }
        Button("取消", role: .cancel) {
            manager.cancelTwoFactorSMSRecovery()
        }
    }
    
    @ViewBuilder
    private var loginCredentialsContentView: some View {
        VStack(spacing: 18) {
            // 顶部品牌视觉区
            VStack(spacing: 10) {
                heroBadge(systemName: "person.badge.key.fill")
                
                Text("Apple ID 开发者登录")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(.primary)
                
                Text("用于 7 天自签、自动续签与内置免 JIT 证书")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 12)
            .padding(.bottom, 4)

            // 账号密码输入卡片
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: "envelope")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(focusedField == .appleID ? .accentColor : .secondary)
                        .frame(width: 20)
                    
                    TextField("Apple ID 账号邮箱", text: $inputAppleID)
                        .focused($focusedField, equals: .appleID)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .keyboardType(.emailAddress)
                        .textContentType(.username)
                        .submitLabel(.next)
                        .onSubmit {
                            focusedField = .password
                        }
                        .disabled(manager.isLoggingInApple)
                    
                    if !inputAppleID.isEmpty && !manager.isLoggingInApple {
                        Button {
                            inputAppleID = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                
                Divider().padding(.leading, 48)
                
                HStack(spacing: 12) {
                    Image(systemName: "lock")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(focusedField == .password ? .accentColor : .secondary)
                        .frame(width: 20)
                    
                    Group {
                        if showPassword {
                            TextField("Apple ID 密码", text: $inputPassword)
                                .autocapitalization(.none)
                                .disableAutocorrection(true)
                        } else {
                            SecureField("Apple ID 密码", text: $inputPassword)
                        }
                    }
                    .focused($focusedField, equals: .password)
                    .textContentType(.password)
                    .submitLabel(.go)
                    .onSubmit {
                        triggerLogin()
                    }
                    .disabled(manager.isLoggingInApple)
                    
                    Button {
                        showPassword.toggle()
                    } label: {
                        Image(systemName: showPassword ? "eye.slash" : "eye")
                            .font(.system(size: 15))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(PlainButtonStyle())
                    .disabled(manager.isLoggingInApple)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(16)
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(focusedField != nil ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.06), lineWidth: 0.8)
            )
            .opacity(manager.isLoggingInApple ? 0.6 : 1)
            
            // 当前生效的 Anisette 引擎卡片 (点击快速打开配置弹窗)
            Button {
                dismissKeyboard()
                showingAnisetteConfigModal = true
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.accentColor.opacity(0.12))
                            .frame(width: 36, height: 36)
                        Image(systemName: manager.config.anisetteMode == .remoteOnly ? "macmini.fill" : (manager.config.anisetteMode == .onDevice ? "iphone.gen3" : "bolt.shield.fill"))
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(.accentColor)
                    }
                    
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(manager.config.anisetteMode.title)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.primary)
                            Text("当前引擎")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundColor(.accentColor)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.accentColor.opacity(0.1))
                                .cornerRadius(4)
                        }
                        
                        Text(manager.config.anisetteSummarySubtitle)
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    
                    Spacer()
                    
                    HStack(spacing: 2) {
                        Text("切换")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(14)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.primary.opacity(0.06), lineWidth: 0.6)
                )
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(manager.isLoggingInApple)
            .opacity(manager.isLoggingInApple ? 0.55 : 1)
            
            // 实时登录状态卡片（登录中平滑展示）
            if manager.isLoggingInApple {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 10) {
                        ProgressView()
                            .scaleEffect(0.9)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(manager.statusMessage.isEmpty ? "正在连接 Apple 登录服务…" : manager.statusMessage)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(.primary)
                                .lineLimit(2)
                            if manager.statusMessage.contains("设备身份") {
                                Text("Apple 近期对新设备身份校验较严，首次匹配约需 15～60 秒，请保持页面开启")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else if manager.statusMessage.contains("重连") {
                                Text("检测到短暂网络波动，正在自动恢复连接")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    
                    ProgressView(value: min(max(manager.progress, 0.05), 1.0), total: 1.0)
                        .progressViewStyle(LinearProgressViewStyle())
                        .tint(.accentColor)
                        .animation(.easeInOut(duration: 0.25), value: manager.progress)
                }
                .padding(14)
                .background(Color.accentColor.opacity(0.08))
                .cornerRadius(14)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.accentColor.opacity(0.22), lineWidth: 1)
                )
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
            
            // 主登录按钮
            Button(action: triggerLogin) {
                HStack(spacing: 8) {
                    Spacer()
                    if manager.isLoggingInApple {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            .scaleEffect(0.9)
                        Text("正在登录…")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                    } else {
                        Text("登录")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    Spacer()
                }
                .frame(height: 50)
                .background(
                    Group {
                        if canLogin && !manager.isLoggingInApple {
                            LinearGradient(
                                colors: [Color(red: 0.14, green: 0.52, blue: 1.0), Color(red: 0.27, green: 0.36, blue: 0.96)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        } else {
                            Color(UIColor.systemGray4)
                        }
                    }
                )
                .cornerRadius(14)
                .shadow(color: canLogin && !manager.isLoggingInApple ? Color.accentColor.opacity(0.28) : .clear, radius: 8, x: 0, y: 4)
            }
            .disabled(!canLogin || manager.isLoggingInApple)
            .padding(.top, 2)
            
            // 单条精简提示
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .padding(.top, 1)
                Text("凭据仅用于向 Apple 申请签名会话，开启双重认证时将弹出 6 位验证码。")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 6)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 28)
        .animation(.easeInOut(duration: 0.22), value: manager.isLoggingInApple)
    }
    
    private var canLogin: Bool {
        !inputAppleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !inputPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
