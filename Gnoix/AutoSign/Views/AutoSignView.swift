import SwiftUI
import GnoixPluginKit
import NetworkExtension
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



/// 导航栏自定义微徽章按钮样式：防止 UIBarButtonItem 强制单色模板化或按压裁剪角标，提供细腻触感缩放
private struct AutoSignToolbarIconButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.92 : 1.0)
            .opacity(configuration.isPressed ? 0.72 : 1.0)
            .animation(reduceMotion ? .linear(duration: 0.1) : GnoixDS.press, value: configuration.isPressed)
    }
}

/// 工具栏应用商店按钮：双层通透微晶购物袋 + 星芒设计，自适应 iOS 26 原生 Liquid Glass 与旧版柔和同心圆底座
private struct AutoSignStoreToolbarButton: View {
    let updateCount: Int
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var showsSoftPill: Bool {
        if #available(iOS 26.0, *) {
            return false
        }
        return true
    }

    private var storeGradient: LinearGradient {
        LinearGradient(
            colors: scheme == .dark
                ? [Color(red: 0.40, green: 0.70, blue: 1.0), Color(red: 0.56, green: 0.46, blue: 1.0)]
                : [Color(red: 0.12, green: 0.48, blue: 0.96), Color(red: 0.38, green: 0.28, blue: 0.92)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    var body: some View {
        let boxSize: CGFloat = showsSoftPill ? 34 : 32
        let iconFontSize: CGFloat = showsSoftPill ? 14.5 : 16.0
        let sparkleSize: CGFloat = showsSoftPill ? 5.8 : 6.4

        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            ZStack {
                if showsSoftPill {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.blue.opacity(scheme == .dark ? 0.16 : 0.085),
                                    Color.indigo.opacity(scheme == .dark ? 0.11 : 0.05)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    Color.blue.opacity(scheme == .dark ? 0.26 : 0.14),
                                    lineWidth: 0.65
                                )
                        )
                        .frame(width: 28, height: 28)
                }

                ZStack {
                    Image(systemName: "bag.fill")
                        .font(.system(size: iconFontSize, weight: .regular))
                        .foregroundStyle(storeGradient)
                        .opacity(scheme == .dark ? 0.24 : 0.16)

                    Image(systemName: "bag")
                        .font(.system(size: iconFontSize, weight: .semibold))
                        .foregroundStyle(storeGradient)

                    Image(systemName: "sparkle")
                        .font(.system(size: sparkleSize, weight: .black))
                        .foregroundStyle(storeGradient)
                        .offset(y: showsSoftPill ? 2.1 : 2.4)
                }
            }
            .frame(width: boxSize, height: boxSize)
            .overlay(alignment: .topTrailing) {
                if updateCount > 0 {
                    Text(updateCount > 99 ? "99+" : (updateCount > 9 ? "9+" : "\(updateCount)"))
                        .font(.system(size: 8.5, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .padding(.horizontal, updateCount > 9 ? 3.5 : 3.8)
                        .frame(minWidth: 13.5, minHeight: 13.5)
                        .background(
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            Color(red: 1.0, green: 0.30, blue: 0.36),
                                            Color(red: 0.90, green: 0.14, blue: 0.24)
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(Color(UIColor.systemBackground), lineWidth: 1.3)
                        )
                        .fixedSize()
                        .offset(x: updateCount > 9 ? 3 : 0.5, y: showsSoftPill ? -0.5 : 0.5)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .compositingGroup()
            .contentShape(Rectangle())
        }
        .buttonStyle(AutoSignToolbarIconButtonStyle())
        .accessibilityLabel(updateCount > 0 ? "应用商店，\(updateCount) 项可更新" : "应用商店")
    }
}

/// 轻量级工具栏 VPN / 回环状态按钮：独立订阅状态管理器，避免高频重绘整页 AutoSignView；
/// - P12 宿主模式：显示内置 VPN 开关状态，点击进入代理/回环总控面板
/// - ID 签名宿主模式：显示 10.7.0.1 回环通道是否打通，点击进入「回环 VPN」检测面板
private struct AutoSignVPNToolbarButton: View {
    private enum VisualState: Equatable {
        case standby
        case transitioning
        case directConnected
        case loopbackConnected
        case proxyConnected
        /// RemotePairing-only 配对文件需要本地回环 VPN，Wi‑Fi 62078 直连不算可用
        case needsLoopback
    }

    @ObservedObject private var proxyVPN = GnoixProxyVPNRegistry.shared
    @ObservedObject private var proxyEligibility = ProxyVPNEligibility.shared
    @ObservedObject private var loopbackVPN = LoopbackVPNManager.shared
    @ObservedObject private var autoSign = AutoSignManager.shared
    @Environment(\.colorScheme) private var scheme
    let onOpenVPN: () -> Void
    let onOpenLoopbackCheck: () -> Void

    private var showsSoftPill: Bool {
        if #available(iOS 26.0, *) {
            return false
        }
        return true
    }

    /// P12 分发宿主或当前安装包具备 Packet Tunnel 能力时，显示内置 VPN 开关；否则显示 ID 宿主回环通道状态
    private var isP12VPNHostMode: Bool {
        SigningEngine.shared.isHostDistributionSigned || proxyEligibility.isAvailable
    }

    private var hasValidPairing: Bool {
        autoSign.pairingFile?.hasValidCredentials == true
    }

    private var isRemoteOnlyPairing: Bool {
        guard let pairing = autoSign.pairingFile, pairing.hasValidCredentials else { return false }
        return pairing.hasRemotePairingCredentials && !pairing.hasLockdownCredentials
    }

    private var visualState: VisualState {
        if !isP12VPNHostMode {
            guard hasValidPairing, !autoSign.pairingCredentialRejected else {
                return .standby
            }
            if loopbackVPN.pairingShieldReady {
                return loopbackVPN.pairingShieldLabel.hasPrefix("免 VPN") ? .directConnected : .loopbackConnected
            }
            if isRemoteOnlyPairing || loopbackVPN.pairingRequiresLoopback {
                return .needsLoopback
            }
            return .standby
        }
        if proxyVPN.isBusy {
            return .transitioning
        }
        switch proxyVPN.connectionStatus {
        case .connecting, .reasserting, .disconnecting:
            return .transitioning
        case .connected:
            return proxyVPN.isLoopbackMode ? .loopbackConnected : .proxyConnected
        case .disconnected, .invalid:
            if proxyVPN.isEnabled {
                return proxyVPN.isLoopbackMode ? .loopbackConnected : .proxyConnected
            }
            return .standby
        @unknown default:
            return proxyVPN.isEnabled ? .proxyConnected : .standby
        }
    }

    private var isActive: Bool {
        visualState == .directConnected || visualState == .loopbackConnected || visualState == .proxyConnected || visualState == .needsLoopback
    }

    private var activeColors: [Color] {
        switch visualState {
        case .proxyConnected:
            return scheme == .dark
                ? [Color(red: 0.14, green: 0.86, blue: 0.70), Color(red: 0.06, green: 0.64, blue: 0.78)]
                : [Color(red: 0.04, green: 0.72, blue: 0.60), Color(red: 0.03, green: 0.52, blue: 0.72)]
        case .loopbackConnected:
            if !isP12VPNHostMode {
                return scheme == .dark
                    ? [Color(red: 0.18, green: 0.88, blue: 0.64), Color(red: 0.08, green: 0.70, blue: 0.56)]
                    : [Color(red: 0.05, green: 0.72, blue: 0.48), Color(red: 0.04, green: 0.56, blue: 0.46)]
            }
            return scheme == .dark
                ? [Color(red: 0.24, green: 0.78, blue: 1.0), Color(red: 0.20, green: 0.52, blue: 0.96)]
                : [Color(red: 0.06, green: 0.62, blue: 0.92), Color(red: 0.12, green: 0.42, blue: 0.88)]
        case .directConnected:
            return scheme == .dark
                ? [Color(red: 0.32, green: 0.86, blue: 1.0), Color(red: 0.10, green: 0.58, blue: 0.92)]
                : [Color(red: 0.08, green: 0.62, blue: 0.94), Color(red: 0.12, green: 0.42, blue: 0.86)]
        case .transitioning:
            return [Color.orange, Color(red: 0.95, green: 0.48, blue: 0.12)]
        case .needsLoopback:
            return [Color.orange, Color(red: 0.95, green: 0.55, blue: 0.15)]
        case .standby:
            return [Color.primary.opacity(0.78), Color.primary.opacity(0.58)]
        }
    }

    private var accessibilityText: String {
        if isP12VPNHostMode {
            return "内置 VPN，\(proxyVPN.statusDisplayText)"
        }
        guard hasValidPairing else {
            return "未导入有效配对文件，点击查看通道检测"
        }
        if autoSign.pairingCredentialRejected {
            return "配对凭证已失效，点击查看详情"
        }
        if loopbackVPN.pairingShieldReady {
            return "本机通道已就绪，\(loopbackVPN.pairingShieldLabel)"
        }
        if isRemoteOnlyPairing || loopbackVPN.pairingRequiresLoopback {
            if loopbackVPN.pairingShieldLabel.contains("已检测") {
                return "\(loopbackVPN.pairingShieldLabel)，点击检测"
            }
            return "RemotePairing 配对模式需要开启本地回环 VPN（Clash Mi / WireGuard / 内置回环等），当前未就绪，点击检测"
        }
        return "本机通道未就绪（\(loopbackVPN.pairingShieldLabel)），点击检测"
    }

    var body: some View {
        let boxSize: CGFloat = showsSoftPill ? 34 : 32
        let shieldSize: CGFloat = showsSoftPill ? 14.5 : 16.0
        let centerGlyphName: String = isP12VPNHostMode ? "bolt.fill" : "infinity"

        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if isP12VPNHostMode {
                onOpenVPN()
            } else {
                onOpenLoopbackCheck()
            }
        } label: {
            VStack(spacing: 1.5) {
                ZStack {
                    switch visualState {
                    case .proxyConnected, .loopbackConnected, .directConnected:
                        Image(systemName: "shield.fill")
                            .font(.system(size: shieldSize, weight: .semibold))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: activeColors,
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )

                        if visualState == .loopbackConnected {
                            Image(systemName: "infinity")
                                .font(.system(size: showsSoftPill ? 5.2 : 5.8, weight: .bold))
                                .foregroundColor(.white)
                                .offset(y: -0.2)
                        } else {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: showsSoftPill ? 6.4 : 7.0, weight: .black))
                                .foregroundColor(.white)
                                .offset(y: -0.2)
                        }

                    case .transitioning:
                        Image(systemName: "shield.fill")
                            .font(.system(size: shieldSize, weight: .regular))
                            .foregroundColor(Color.orange.opacity(scheme == .dark ? 0.22 : 0.14))
                        Image(systemName: "shield")
                            .font(.system(size: shieldSize, weight: .semibold))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: activeColors,
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        Image(systemName: "ellipsis")
                            .font(.system(size: showsSoftPill ? 5.6 : 6.2, weight: .black))
                            .foregroundColor(.orange)

                    case .needsLoopback:
                        Image(systemName: "shield.fill")
                            .font(.system(size: shieldSize, weight: .semibold))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: activeColors,
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        Image(systemName: "exclamationmark")
                            .font(.system(size: showsSoftPill ? 5.8 : 6.4, weight: .black))
                            .foregroundColor(.white)
                            .offset(y: -0.2)

                    case .standby:
                        Image(systemName: "shield.fill")
                            .font(.system(size: shieldSize, weight: .regular))
                            .foregroundColor(scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08))
                        Image(systemName: "shield")
                            .font(.system(size: shieldSize, weight: .semibold))
                            .foregroundColor(Color.primary.opacity(0.78))
                        Image(systemName: centerGlyphName)
                            .font(.system(size: isP12VPNHostMode ? (showsSoftPill ? 5.8 : 6.4) : (showsSoftPill ? 4.8 : 5.4), weight: .bold))
                            .foregroundColor(Color.primary.opacity(0.68))
                            .offset(y: -0.2)
                    }
                }
            }
            .frame(width: boxSize, height: boxSize)
            .background {
                if showsSoftPill {
                    Circle()
                        .fill(
                            isActive
                                ? LinearGradient(
                                    colors: [
                                        activeColors[0].opacity(scheme == .dark ? 0.20 : 0.12),
                                        activeColors[1].opacity(scheme == .dark ? 0.12 : 0.06)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                                : LinearGradient(
                                    colors: [
                                        scheme == .dark ? Color.white.opacity(0.075) : Color.black.opacity(0.04),
                                        scheme == .dark ? Color.white.opacity(0.045) : Color.black.opacity(0.025)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    isActive
                                        ? activeColors[0].opacity(scheme == .dark ? 0.36 : 0.24)
                                        : (scheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.07)),
                                    lineWidth: 0.65
                                )
                        )
                        .frame(width: 28, height: 28)
                }
            }
            .animation(GnoixDS.select, value: visualState)
            .compositingGroup()
            .contentShape(Rectangle())
        }
        .buttonStyle(AutoSignToolbarIconButtonStyle())
        .accessibilityLabel(accessibilityText)
        .onAppear {
            if !isP12VPNHostMode {
                loopbackVPN.refreshStatus(forceProbe: true)
            }
        }
        .onChange(of: autoSign.pairingFile) { _ in
            if !isP12VPNHostMode {
                loopbackVPN.refreshStatus(forceProbe: true)
            }
        }
        .onChange(of: autoSign.pairingCredentialRejected) { _ in
            if !isP12VPNHostMode {
                loopbackVPN.refreshStatus(forceProbe: true)
            }
        }
    }
}

/// 现代化极简高质感自签与沙盒应用管理主界面
struct AutoSignView: View {
    @ObservedObject private var manager = AutoSignManager.shared
    @ObservedObject private var containerManager = GnoixContainerManager.shared
    @ObservedObject private var multitaskManager = GnoixMultitaskManager.shared
    @ObservedObject private var marketDownloadManager = IPAMarketDownloadManager.shared
    @ObservedObject private var categoryManager = ContainerCategoryManager.shared
    @ObservedObject private var minimuxerPluginInstaller = MinimuxerPluginInstaller.shared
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
    @State private var showingRenewAllConfirm: Bool = false
    @FocusState private var isSearchFocused: Bool
    
    // 沙盒容器相关状态
    @State private var showingContainerPicker: Bool = false
    @State private var pendingContainerIPAURL: URL? = nil
    @State private var matchingContainerApp: ContainerAppItem? = nil
    @State private var showingContainerInstallModeDialog: Bool = false
    @State private var targetOverwriteContainerApp: ContainerAppItem? = nil
    @State private var selectedContainerAppForDetail: ContainerAppItem? = nil
    @State private var containerAppToDelete: ContainerAppItem? = nil
    @State private var containerProfileToDelete: ContainerAppItem? = nil
    @State private var cachedCertDiagnosis: ContainerCertDiagnosis? = nil
    @State private var showingBootLogSheet: Bool = false
    @State private var showingReorderSheet: Bool = false
    @State private var bootLogContent: String = ""
    @State private var bootLogTitle: String = "沙盒启动诊断日志"
    @State private var currentLogFilename: String = "container_boot.log"
    @State private var hasCopiedLog: Bool = false
    @State private var showingContainerCertImport: Bool = false
    @State private var hasAttemptedJITLessCertSyncOnAppear: Bool = false
    @State private var showingIPAMarket: Bool = false
    @State private var showingProxyVPN: Bool = false
    @State private var showingDownloadCenter: Bool = false
    @State private var showingSponsorSheet: Bool = false
    @AppStorage("gnoix_onboarding_completed_v1") private var hasCompletedOnboarding: Bool = false
    @AppStorage("gnoix_external_cert_onboarding_skipped_profile_v1") private var skippedExternalCertProfileKey: String = ""
    @State private var hasSkippedExternalCertOnboarding: Bool = false
    @State private var showingFullScreenOnboarding: Bool = false
    @AppStorage("gnoix_host_id_migration_seen_v1") private var hasSeenHostIdMigration: Bool = false
    @AppStorage("gnoix_dismiss_host_identity_migration") private var dismissHostIdentityMigration: Bool = false
    @State private var showingHostIdMigration: Bool = false
    @State private var showingCategoryManageSheet: Bool = false
    @State private var searchText: String = ""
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
    
    private var minimuxerPluginRequiredBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "puzzlepiece.extension.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("iOS 17.4 以下需要 MinimuxerPlugin")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(minimuxerPluginInstallerStatusText)
                        .font(.system(size: 11))
                        .foregroundStyle(minimuxerPluginInstaller.lastError == nil ? Color.secondary : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                Button {
                    Task { @MainActor in
                        _ = await minimuxerPluginInstaller.downloadAndImport()
                    }
                } label: {
                    if minimuxerPluginInstaller.isWorking {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("下载并导入")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(minimuxerPluginInstaller.isWorking)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
    }

    private var minimuxerPluginInstallerStatusText: String {
        if minimuxerPluginInstaller.isWorking {
            return "正在下载并导入..."
        }
        if let err = minimuxerPluginInstaller.lastError, !err.isEmpty {
            return err
        }
        if let msg = minimuxerPluginInstaller.statusMessage, !msg.isEmpty {
            return msg.replacingOccurrences(of: "\n", with: " ")
        }
        return "安装与续签旧版应用需要该组件"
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

    private var currentHostProfileSkipKey: String {
        // 使用「宿主 Team + 宿主签名证书指纹」作为稳定标识：
        // 宿主 7 天续签只更换描述文件 UUID，证书/Team 不变，不应让用户已跳过的外部证书向导周期性重现。
        if let info = SigningEngine.shared.inspectHostEmbeddedCertificate() {
            let team = info.teamID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let fingerprint = info.fingerprint?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
            if !team.isEmpty {
                return fingerprint.isEmpty ? team : "\(team)|\(fingerprint)"
            }
        }
        // 兼容回退：无法读取宿主证书时退回描述文件 UUID|Team。
        guard let provData = SigningEngine.shared.loadHostEmbeddedProvisionData(),
              let plistData = SigningEngine.shared.extractPlistFromMobileProvision(provData),
              let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] else {
            return ""
        }
        let uuid = (plist["UUID"] as? String) ?? ""
        let team = ((plist["TeamIdentifier"] as? [String])?.first ?? "").uppercased()
        return "\(uuid)|\(team)"
    }

    private var requiresForcedOnboarding: Bool {
        if manager.isAdHocDirectSignMode {
            return false
        }
        if manager.isHostRunningUnderExternalBootstrapCert,
           !hasSkippedExternalCertOnboarding,
           currentHostProfileSkipKey.isEmpty || skippedExternalCertProfileKey != currentHostProfileSkipKey {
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
        // 分发/独立证书模式或搜索非空时展示全部桌面自签应用；无搜索词的沙盒混合模式仅在"ID签名"分类展示
        guard manager.isAdHocDirectSignMode || selectedCat == "ID签名" || !q.isEmpty else {
            return []
        }
        var apps = manager.sideloadedApps
        if !q.isEmpty {
            apps = apps.filter { app in
                PinyinSearchMatcher.matchesAny([app.appName, app.bundleID], query: q)
            }
        }
        // 活跃应用置顶，已休眠 (Inactive) 应用整齐排在下方
        let active = apps.filter { !$0.isInactive }
        let inactive = apps.filter { $0.isInactive }
        return active + inactive
    }
    
    private var displayedContainerApps: [ContainerAppItem] {
        if manager.isAdHocDirectSignMode {
            return []
        }
        let selectedCat = categoryManager.selectedFilterCategory
        // 选中"ID签名"，则不显示沙盒容器应用
        if selectedCat == "ID签名" {
            return []
        }
        var apps = ContainerDataProfileManager.shared.expandedDisplayApps(
            categoryManager.filterApps(containerManager.installedApps)
        )
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            apps = apps.filter { app in
                PinyinSearchMatcher.matchesAny([app.name, app.bundleId, app.version], query: q)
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
                    containerScrollBody
                }
                .scrollDismissesKeyboard(.interactively)
                .gnoixSoftTopScrollEdge()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 浮动灵动岛风格进度条贴靠底部导航栏上方，避免遮挡顶部导航与状态控制条
        .safeAreaInset(edge: .bottom, spacing: 0) {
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
                            tintColor: .accentColor
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 8)
            .animation(.spring(response: 0.38, dampingFraction: 0.8), value: manager.isProcessing || containerManager.isProcessing || marketDownloadManager.isAnyTaskRunning)
        }
        .gnoixAmbientBackground(tint: .blue)
        .navigationTitle(manager.isAdHocDirectSignMode ? LocalizedStringKey("自签") : LocalizedStringKey("容器"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarLeading) {
                AutoSignStoreToolbarButton(updateCount: marketUpdateCount) {
                    showingIPAMarket = true
                }

                AutoSignVPNToolbarButton(
                    onOpenVPN: {
                        showingProxyVPN = true
                    },
                    onOpenLoopbackCheck: {
                        activeSheet = .healthCheck
                    }
                )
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
                .accessibilityLabel(isMinimalMode ? "切换为列表视图" : "切换为图标网格视图")
                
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
                .accessibilityLabel("导入或安装应用")
                
                // 2. 自签与高级设置入口 (直达自签设置面板，日志与体检统一在设置内查阅)
                Button {
                    activeSheet = .settingsSheet
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 15, weight: .semibold))
                }
                .accessibilityLabel("容器设置")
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
                    initialTab: (manager.isAdHocDirectSignMode || !manager.isLoggedInApple) ? .signing : .sandbox,
                    activeSheet: $activeSheet,
                    activeModal: $activeModal,
                    onTestAnisette: performServerConnectionTest
                )
            case .registeredAppIDs:
                NavigationStack {
                    RegisteredAppIDsDetailView(showsCloseButton: true)
                }
            case .cloudCertificates:
                CloudCertificatesSheetView()
            case .otaSettings:
                OTASettingsSheetView()
            case .exportP12:
                ExportContainerP12SheetView()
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
        .onChange(of: manager.certReuseRetryPresentationToken) { _ in
            // 撤销证书后等待决策 Sheet 收起动画完成再恢复签名控制台，避免转场冲突
            let name = manager.certReuseRetryConsoleAppName
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                    activeModal = .signingConsole(appName: name.isEmpty ? (manager.currentSigningAppName.isEmpty ? "重新签名" : manager.currentSigningAppName) : name)
                }
            }
        }
        .onChange(of: manager.showingAlert) { show in
            if show {
                let msg = manager.alertMessage
                manager.showingAlert = false
                // 证书撤销决策待处理时吞掉普通失败提示：本次失败已转入决策弹窗，避免双弹窗抢占呈现
                // （必须放在 7460 判断之前：重试再次遇到 7460 时也不能绕回旧云端列表而丢失重试链）
                if manager.showingCertReuseDecision || manager.pendingCertReuseContext != nil {
                    return
                }
                // 其它未携带上下文的 7460 提示也统一进入 BariStore 式单张撤销决策页，不再落到只查看不重试的旧列表
                if msg.contains("7460") || msg.contains("Maximum number of certificates") {
                    manager.presentCertReuseDecisionFallback(reason: msg)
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
                            let route = manager.signingRoute(for: app)
                            if route == .customCertificate {
                                manager.logSigning(">>> [本地 OTA] 该应用使用独立 P12 证书签名，启动本地极速 OTA 写入主屏幕...")
                                let res = manager.installExistingAppViaOTA(app)
                                manager.logSigning(res.success ? ">>> 🎉 \(res.message)" : ">>> ⚠️ \(res.message)")
                            } else {
                                manager.logSigning(">>> 正在启动 Apple ID 7 天签名通道写入《\(app.appName)》...")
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
                        let requestedDisplayName = manager.pendingInstallDisplayName
                        manager.pendingInstallDisplayName = nil
                        let requestedSettings = manager.pendingInstallSettings
                        manager.pendingInstallSettings = nil
                        handleLocalIPATargetSelection(
                            target: target,
                            targetURL: targetURL,
                            meta: meta,
                            requestedDisplayName: requestedDisplayName,
                            requestedSettings: requestedSettings
                        )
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
                        manager.pendingInstallDisplayName = nil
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
        .onChange(of: requiresForcedOnboarding) { needed in
            // 条件在页面已显示后由外部变化触发（例如移除宿主签名账号）时也立即弹出向导，
            // 避免只把内容替换成空白背景却不出引导页。
            if needed && !showingFullScreenOnboarding {
                showingFullScreenOnboarding = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("GnoixOpenImportIPA"))) { _ in
            if !requiresForcedOnboarding {
                pickLocalIPAForInstall()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            manager.refreshCertInfo()
            manager.reloadSideloadedAppsFromStorage()
            GnoixContainerService.shared.scanInstalledApps(force: true)
            containerManager.diagnoseCertificate()
        }
        .sheet(isPresented: $showingHostIdMigration) {
            HostIdentityMigrationView()
        }
        .sheet(isPresented: $showingIPAMarket) {
            IPAMarketView()
        }
        .sheet(isPresented: $showingProxyVPN) {
            ProxyVPNHostSheetContainer()
        }
        .sheet(isPresented: $showingDownloadCenter) {
            DownloadCenterSheet()
        }
        .sheet(isPresented: $showingSponsorSheet) {
            SponsorView()
        }
        .alert("一键续签全部应用", isPresented: $showingRenewAllConfirm) {
            Button("立即续签") {
                renewAllApps()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将刷新当前设备上全部自签应用的签名有效期。")
        }
        .fullScreenCover(isPresented: $showingFullScreenOnboarding) {
            GnoixSetupWizardView(
                isExternalBootstrapMode: manager.isHostRunningUnderExternalBootstrapCert,
                onFinish: {
                    hasCompletedOnboarding = true
                    if manager.isHostRunningUnderExternalBootstrapCert {
                        hasSkippedExternalCertOnboarding = true
                        if !currentHostProfileSkipKey.isEmpty {
                            skippedExternalCertProfileKey = currentHostProfileSkipKey
                        }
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
        .background {
            ZStack {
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
                        Text("卸载后将清理本地记录并释放该应用的 7 天签名名额。")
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
                        Text("休眠前会尝试备份应用沙盒数据（Documents / Library）并卸载桌面图标以释放 1 个名额；恢复时会自动重签并还原数据（系统钥匙串 Keychain 凭据受 iOS 限制无法保留）。")
                    }

                Color.clear
                    .frame(width: 0, height: 0)
                    .alert(
                        "删除《\(containerAppToDelete?.name ?? "")》",
                        isPresented: Binding(
                            get: { containerAppToDelete != nil },
                            set: { if !$0 { containerAppToDelete = nil } }
                        ),
                        presenting: containerAppToDelete
                    ) { app in
                        Button("删除应用和数据", role: .destructive) {
                            containerAppToDelete = nil
                            GnoixContainerService.shared.deleteApp(app, deleteData: true)
                        }
                        Button("仅删除应用（保留数据）") {
                            containerAppToDelete = nil
                            GnoixContainerService.shared.deleteApp(app, deleteData: false)
                        }
                        Button("取消", role: .cancel) {
                            containerAppToDelete = nil
                        }
                    } message: { _ in
                        Text("请选择是否同时清除该应用的沙盒数据（存档、登录状态与本地缓存）。保留数据后，后续重新安装同款应用将自动继承原数据。")
                    }

                Color.clear
                    .frame(width: 0, height: 0)
                    .alert(
                        "删除数据容器《\(containerProfileToDelete?.name ?? "")》",
                        isPresented: Binding(
                            get: { containerProfileToDelete != nil },
                            set: { if !$0 { containerProfileToDelete = nil } }
                        ),
                        presenting: containerProfileToDelete
                    ) { app in
                        Button("删除此数据容器", role: .destructive) {
                            containerProfileToDelete = nil
                            _ = ContainerDataProfileManager.shared.deleteProfile(app.dataUUID, for: app)
                        }
                        Button("取消", role: .cancel) {
                            containerProfileToDelete = nil
                        }
                    } message: { _ in
                        Text("仅删除该数据容器及其独立 Keychain 数据，不会影响应用本体和其他数据容器。")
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
                             ? "当前账号尚未保存长效续签票据，或与当前设备指纹不匹配。\n\n点击「立即重登」将重置远程指纹并跳转登录页，重新登录一次即可。"
                             : "当前账号尚未保存长效续签票据，或与当前端内设备指纹不匹配。\n\n点击「立即重登」将保留端内设备指纹并跳转登录页，重新登录一次即可。")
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
    
    @ViewBuilder
    private var containerScrollBody: some View {
        let certDiag = cachedCertDiagnosis ?? containerManager.diagnoseCertificate()
        let activeCats = categoryManager.activeCategories(in: containerManager.installedApps)
        let hasAnyApps = !containerManager.installedApps.isEmpty || !manager.sideloadedApps.isEmpty
        let shouldShowCategoryBar = !manager.isAdHocDirectSignMode && hasAnyApps

        VStack(spacing: 12) {
            if GnoixHostIdentity.needsMigration && !dismissHostIdentityMigration {
                hostIdentityBanner
            }

            if MinimuxerPluginInstaller.needsPlugin {
                minimuxerPluginRequiredBanner
            }

            containerHeaderSection(certDiag: certDiag)

            if shouldShowCategoryBar {
                minimalCategoryBar(activeCats: activeCats)
            }

            if isMinimalMode {
                minimalModeContent
            } else {
                unifiedListContent
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    // MARK: - 简洁模式（原生桌面级纯图标空间 · 轻点即进 · 长按弹出应用详情设置）
    
    @ViewBuilder
    private var minimalModeContent: some View {
        let gridColumns = [GridItem(.adaptive(minimum: 72, maximum: 88), spacing: 18)]
        let updatable = MarketAppInstallHelper.updatableAppIDs(
            from: marketService.apps,
            containerApps: containerManager.installedApps,
            sideloadedApps: manager.sideloadedApps
        )
        
        VStack(spacing: 12) {
            if !manager.isAdHocDirectSignMode {
                if containerManager.installedApps.isEmpty && manager.sideloadedApps.isEmpty {
                    containerEmptyStateView(
                        icon: "square.grid.2x2",
                        title: "尚未添加应用",
                        subtitle: "导入 IPA 或从商店获取，轻点图标即可直达",
                        primaryTitle: "导入 IPA",
                        primaryIcon: "plus",
                        primaryAction: { pickLocalIPAForSandbox(overwriteTarget: nil) },
                        secondaryTitle: "应用商店",
                        secondaryIcon: "bag",
                        secondaryAction: { showingIPAMarket = true }
                    )
                } else {
                    let containerApps = displayedContainerApps
                    let sideloadedApps = displayedSideloadedApps
                    if containerApps.isEmpty && sideloadedApps.isEmpty {
                        if !searchText.isEmpty {
                            containerEmptyStateView(
                                icon: "magnifyingglass",
                                title: "未找到与「\(searchText)」匹配的应用",
                                primaryTitle: "清除搜索",
                                primaryIcon: nil,
                                primaryAction: { searchText = "" }
                            )
                        } else {
                            containerEmptyStateView(
                                icon: "shippingbox",
                                title: "该分类下暂无应用",
                                primaryTitle: "查看全部",
                                primaryIcon: nil,
                                primaryAction: {
                                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                        categoryManager.selectedFilterCategory = nil
                                    }
                                }
                            )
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
                                            GnoixContainerService.shared.repairContainerDataDirectory(for: app)
                                        } else {
                                            GnoixContainerService.shared.launchApp(app)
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
                    
                    if (containerApps.count + sideloadedApps.count) <= 3 {
                        HStack(spacing: 5) {
                            Image(systemName: "hand.tap")
                                .font(.system(size: 10))
                            Text("轻点启动 · 长按呼出管理菜单")
                                .font(.system(size: 11, weight: .regular))
                        }
                        .foregroundColor(.secondary.opacity(0.6))
                        .padding(.top, 10)
                    }
                }
            } else {
                // Ad-Hoc / 分发证书直签模式（无沙盒板块）下同样提供开放式纯图标画布与搜索支持
                let sideloadedApps = displayedSideloadedApps
                if manager.sideloadedApps.isEmpty {
                    containerEmptyStateView(
                        icon: "app.dashed",
                        title: "暂无自签应用",
                        subtitle: "右上角「+」可导入 IPA，或前往商店下载安装",
                        primaryTitle: "应用商店",
                        primaryIcon: "bag",
                        primaryAction: { showingIPAMarket = true }
                    )
                } else if sideloadedApps.isEmpty && !searchText.isEmpty {
                    containerEmptyStateView(
                        icon: "magnifyingglass",
                        title: "未搜索到「\(searchText)」相关的应用",
                        primaryTitle: "清除搜索",
                        primaryIcon: nil,
                        primaryAction: { searchText = "" }
                    )
                } else {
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
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 6)
                    
                    if sideloadedApps.count <= 3 {
                        HStack(spacing: 5) {
                            Image(systemName: "hand.tap")
                                .font(.system(size: 10))
                            Text("轻点打开详情 · 长按呼出管理菜单")
                                .font(.system(size: 11, weight: .regular))
                        }
                        .foregroundColor(.secondary.opacity(0.6))
                        .padding(.top, 10)
                    }
                }
            }
        }
    }
    
    @ViewBuilder
    private func containerHeaderSection(certDiag: ContainerCertDiagnosis) -> some View {
        let days = manager.isAdHocDirectSignMode
            ? max(0, manager.certInfo.daysRemaining)
            : max(0, SigningEngine.shared.inspectHostEmbeddedCertificate()?.daysRemaining ?? manager.certInfo.daysRemaining)
        let pillColor = appDaysColor(days)
        let ringProgress = min(1.0, max(0.08, Double(days) / 7.0))
        let isJITReady = manager.isAdHocDirectSignMode || (certDiag.isConfigured && certDiag.isCertMatched)
        let jitIconColor: Color = !certDiag.isConfigured ? .blue : .orange
        let runningCount = multitaskManager.sessions.count

        VStack(spacing: 10) {
            // 搜索框与证书剩余天数/续签按钮同处一行，减少首屏高度占用
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.secondary)

                    TextField("搜索应用...", text: $searchText)
                        .font(.system(size: 15))
                        .focused($isSearchFocused)
                        .submitLabel(.search)
                        .autocorrectionDisabled(true)

                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索内容")
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 36)
                .background(
                    GnoixDS.cardSurface,
                    in: RoundedRectangle(cornerRadius: GnoixDS.controlRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: GnoixDS.controlRadius, style: .continuous)
                        .strokeBorder(GnoixDS.cardBorder, lineWidth: 0.6)
                )

                if isSearchFocused {
                    Button("取消") {
                        searchText = ""
                        isSearchFocused = false
                    }
                    .font(.system(size: 15))
                    .foregroundColor(.accentColor)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                } else {
                    let canRenewAppleIDApps = !manager.isAdHocDirectSignMode || manager.hasAnyAppleIDRoutedApp
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        if canRenewAppleIDApps {
                            showingRenewAllConfirm = true
                        } else {
                            activeSheet = .settingsSheet
                        }
                    } label: {
                        HStack(spacing: 5.5) {
                            if isRenewingAll {
                                ProgressView()
                                    .scaleEffect(0.65)
                                    .frame(width: 14, height: 14)
                                Text("续签中")
                                    .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                                    .foregroundColor(.secondary)
                            } else {
                                ZStack {
                                    Circle()
                                        .stroke(pillColor.opacity(0.22), lineWidth: 2)
                                    Circle()
                                        .trim(from: 0, to: ringProgress)
                                        .stroke(pillColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                        .rotationEffect(.degrees(-90))
                                }
                                .frame(width: 14, height: 14)

                                Text(days > 0 ? "\(days)天" : "已过期")
                                    .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                                    .foregroundColor(pillColor)
                                    .monospacedDigit()

                                if canRenewAppleIDApps {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundColor(pillColor.opacity(0.85))
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 36)
                        .background(
                            pillColor.opacity(isRenewingAll ? 0.08 : 0.12),
                            in: RoundedRectangle(cornerRadius: GnoixDS.controlRadius, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: GnoixDS.controlRadius, style: .continuous)
                                .strokeBorder(pillColor.opacity(0.22), lineWidth: 0.6)
                        )
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                    .disabled(isRenewingAll)
                    .accessibilityLabel(canRenewAppleIDApps
                        ? (days > 0 ? "证书剩余 \(days) 天，轻点一键续签" : "证书已过期，轻点一键续签")
                        : "证书剩余 \(days) 天，轻点查看设置")
                    .transition(.opacity)
                }
            }
            .animation(.spring(response: 0.25, dampingFraction: 0.85), value: isSearchFocused)

            // 仅当多任务真实存在活跃运行会话且非直签无沙盒模式时展示切换/管理条
            if runningCount > 0 && !manager.isAdHocDirectSignMode {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 7, height: 7)
                    Text("多任务运行中 · \(runningCount) 个会话")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(.green)
                    Spacer(minLength: 6)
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
                            Label("结束全部会话", systemImage: "xmark.circle")
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text("切换")
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.green)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.green.opacity(0.14), in: Capsule())
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color.green.opacity(0.08))
                )
            }

            // 仅在免 JIT 证书未配置或与当前签名证书不匹配（且非直签无沙盒模式）时显示同步提醒
            if !isJITReady && !manager.isAdHocDirectSignMode {
                HStack(spacing: 10) {
                    Image(systemName: !certDiag.isConfigured ? "bolt.shield.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(jitIconColor)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(!certDiag.isConfigured ? "免 JIT 证书待同步" : "沙盒证书不匹配")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.primary)
                        Text("同步后可直接启动沙盒应用")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                    }

                    Spacer(minLength: 6)

                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        runSandboxCertOneClickSync()
                    } label: {
                        if containerManager.isProcessing {
                            ProgressView()
                                .scaleEffect(0.7)
                                .frame(width: 44, height: 24)
                        } else {
                            Text("同步")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(jitIconColor, in: Capsule())
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(containerManager.isProcessing || manager.isProcessing)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(jitIconColor.opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(jitIconColor.opacity(0.18), lineWidth: 0.5)
                )
            }
        }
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
                GnoixContainerService.shared.scanInstalledApps(force: false)
                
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
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(minHeight: 34)
            .background(Capsule().fill(GnoixDS.cardSurface))
            .overlay(
                Capsule()
                    .strokeBorder(GnoixDS.cardBorder, lineWidth: 0.6)
            )
            .contentShape(Capsule())
        }
        .accessibilityLabel("排序方式：\(sortShortTitle)")
    }
    
    @ViewBuilder
    private func minimalCategoryBar(activeCats: [String]) -> some View {
        let selectedCat = categoryManager.selectedFilterCategory

        HStack(spacing: 8) {
            // 排序作为全局控制在左侧固定，不随分类芯片滚动离开视线（ID签名子视图下隐藏）
            if selectedCat != "ID签名" {
                sortOrderMenu
                Rectangle()
                    .fill(GnoixDS.cardBorder)
                    .frame(width: 0.6, height: 16)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    let isAllSelected = (selectedCat == nil || selectedCat == "全部")
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(GnoixDS.select) {
                            categoryManager.selectedFilterCategory = nil
                        }
                    } label: {
                        Text("全部")
                            .font(.system(size: 11.5, weight: isAllSelected ? .semibold : .medium))
                            .foregroundColor(isAllSelected ? Color(UIColor.systemBackground) : .secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .frame(minHeight: 34)
                            .background(
                                Capsule()
                                    .fill(isAllSelected ? Color.primary : GnoixDS.cardSurface)
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(isAllSelected ? Color.clear : GnoixDS.cardBorder, lineWidth: 0.6)
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isAllSelected ? .isSelected : [])
                    
                    // 桌面自签快捷分类标签（列表模式与简洁网格模式均支持）
                    if !manager.sideloadedApps.isEmpty {
                        let isSideloadedSelected = selectedCat == "ID签名"
                        let hasMixedDesktopRoutes = manager.hasCustomCertificate || manager.sideloadedApps.contains { manager.signingRoute(for: $0) == .customCertificate }
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(GnoixDS.select) {
                                categoryManager.selectedFilterCategory = isSideloadedSelected ? nil : "ID签名"
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text(hasMixedDesktopRoutes ? "桌面自签" : "ID签名")
                                Text("\(manager.sideloadedApps.count)")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .opacity(0.85)
                            }
                            .font(.system(size: 11.5, weight: isSideloadedSelected ? .semibold : .medium))
                            .foregroundColor(isSideloadedSelected ? .white : .blue)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .frame(minHeight: 34)
                            .background(
                                Capsule()
                                    .fill(isSideloadedSelected ? Color.blue : Color.blue.opacity(0.11))
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.blue.opacity(isSideloadedSelected ? 0 : 0.22), lineWidth: 0.6)
                            )
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSideloadedSelected ? .isSelected : [])
                    }
                    
                    ForEach(activeCats, id: \.self) { cat in
                        let isSelected = selectedCat == cat
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(GnoixDS.select) {
                                categoryManager.selectedFilterCategory = isSelected ? nil : cat
                            }
                        } label: {
                            Text(cat)
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                                .foregroundColor(isSelected ? Color(UIColor.systemBackground) : .secondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .frame(minHeight: 34)
                                .background(
                                    Capsule()
                                        .fill(isSelected ? Color.primary : GnoixDS.cardSurface)
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(isSelected ? Color.clear : GnoixDS.cardBorder, lineWidth: 0.6)
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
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
                        .padding(.vertical, 7)
                        .frame(minHeight: 34)
                        .background(Capsule().fill(GnoixDS.cardSurface))
                        .overlay(
                            Capsule()
                                .strokeBorder(GnoixDS.cardBorder, lineWidth: 0.6)
                        )
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("管理应用分类")
                }
                .padding(.horizontal, 2)
            }
        }
    }
    
    // MARK: - 全打通应用大列表 (自签应用 + 沙盒容器应用统一流式排布)
    
    @ViewBuilder
    private var unifiedListContent: some View {
        let sideloadedApps = displayedSideloadedApps
        let containerApps = displayedContainerApps
        let totalCount = sideloadedApps.count + containerApps.count
        let updatable = MarketAppInstallHelper.updatableAppIDs(
            from: marketService.apps,
            containerApps: containerManager.installedApps,
            sideloadedApps: manager.sideloadedApps
        )
        
        VStack(spacing: 12) {
            // 统一应用大列表
            if totalCount == 0 {
                if !searchText.isEmpty {
                    containerEmptyStateView(
                        icon: "magnifyingglass",
                        title: "未搜索到「\(searchText)」相关的应用",
                        primaryTitle: "清除搜索",
                        primaryIcon: nil,
                        primaryAction: { searchText = "" }
                    )
                } else if categoryManager.selectedFilterCategory != nil {
                    containerEmptyStateView(
                        icon: "shippingbox",
                        title: "当前分类下暂无应用",
                        primaryTitle: "显示全部应用",
                        primaryIcon: nil,
                        primaryAction: {
                            withAnimation {
                                categoryManager.selectedFilterCategory = nil
                            }
                        }
                    )
                } else {
                    containerEmptyStateView(
                        icon: "shippingbox",
                        title: manager.isAdHocDirectSignMode ? "暂无自签应用" : "暂无沙盒或自签应用",
                        subtitle: "右上角「+」可导入 IPA，或前往商店精选获取",
                        primaryTitle: "前往商店挑选应用",
                        primaryIcon: "bag.fill",
                        primaryAction: { showingIPAMarket = true }
                    )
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
            
            if totalCount <= 3 && totalCount > 0 {
                Text("长按应用呼出管理菜单 · 顶部「+」可导入本地 IPA 或网络直装")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
            }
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
            insertion: .move(edge: .bottom).combined(with: .opacity),
            removal: .move(edge: .bottom).combined(with: .opacity)
        ))
    }

    @ViewBuilder
    private func containerEmptyStateView(
        icon: String,
        title: String,
        subtitle: String? = nil,
        primaryTitle: String? = nil,
        primaryIcon: String? = nil,
        primaryAction: (() -> Void)? = nil,
        secondaryTitle: String? = nil,
        secondaryIcon: String? = nil,
        secondaryAction: (() -> Void)? = nil
    ) -> some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .frame(width: 52, height: 52)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(Color.primary.opacity(0.07), lineWidth: 0.5)
                    )
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundColor(.secondary)
            }

            VStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
            }

            if primaryTitle != nil || secondaryTitle != nil {
                HStack(spacing: 10) {
                    if let primaryTitle, let primaryAction {
                        Button(action: primaryAction) {
                            HStack(spacing: 5) {
                                if let primaryIcon {
                                    Image(systemName: primaryIcon)
                                        .font(.system(size: 12, weight: .semibold))
                                }
                                Text(primaryTitle)
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .padding(.horizontal, 15)
                            .padding(.vertical, 7.5)
                            .background(Color.accentColor.opacity(0.14))
                            .foregroundColor(.accentColor)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    if let secondaryTitle, let secondaryAction {
                        Button(action: secondaryAction) {
                            HStack(spacing: 5) {
                                if let secondaryIcon {
                                    Image(systemName: secondaryIcon)
                                        .font(.system(size: 12, weight: .medium))
                                }
                                Text(secondaryTitle)
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                            .padding(.horizontal, 15)
                            .padding(.vertical, 7.5)
                            .background(.ultraThinMaterial)
                            .foregroundColor(.primary)
                            .clipShape(Capsule())
                            .overlay(
                                Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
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
    private func isExpandedDataProfileEntry(_ app: ContainerAppItem) -> Bool {
        app.id.contains("#")
    }

    @ViewBuilder
    private func containerAppContextMenu(app: ContainerAppItem, hasUpdate: Bool = false) -> some View {
        let isProfileSubEntry = isExpandedDataProfileEntry(app)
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
        if hasUpdate && !isProfileSubEntry {
            Button {
                showingIPAMarket = true
            } label: {
                Label("前往商店更新", systemImage: "arrow.down.circle.fill")
            }
        }
        Button {
            GnoixContainerService.shared.launchApp(app, forceClassic: true)
        } label: {
            Label("单启动", systemImage: "play.fill")
        }
        if app.isJITEnabled {
            Button {
                Task {
                    await GnoixContainerService.shared.launchAppWithInternalJIT(app)
                }
            } label: {
                Label("内置 JIT 单启动", systemImage: "bolt.fill")
            }
        }
        if !isProfileSubEntry {
            Button {
                pickLocalIPAForSandbox(overwriteTarget: app)
            } label: {
                Label("更新", systemImage: "arrow.triangle.2.circlepath.circle")
            }
            Button {
                Task {
                    let res = await GnoixContainerService.shared.resignApp(app)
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
        }
        
        Divider()
        if isProfileSubEntry {
            Button(role: .destructive) {
                containerProfileToDelete = app
            } label: {
                Label("删除此数据容器", systemImage: "trash")
            }
        } else {
            Button(role: .destructive) {
                containerAppToDelete = app
            } label: {
                Label("删除", systemImage: "trash")
            }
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
            
            VStack(alignment: .leading, spacing: 4) {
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
                    
                    if app.isJITEnabled {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.purple)
                    }
                }
                
                HStack(spacing: 5) {
                    Text("v\(app.version) · \(app.sizeString)")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .lineLimit(1)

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
                }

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
                    GnoixContainerService.shared.repairContainerDataDirectory(for: app)
                } else if let session = activeSession {
                    multitaskManager.restoreAndFocus(sessionID: session.id)
                } else {
                    GnoixContainerService.shared.launchApp(app)
                }
            } label: {
                if isLaunching {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                        .scaleEffect(0.8)
                        .frame(width: 62, height: 30)
                        .background(buttonColor)
                        .clipShape(Capsule())
                        .frame(minWidth: 62, minHeight: 40)
                        .contentShape(Rectangle())
                } else {
                    Text(buttonTitle)
                        .font(.system(size: 12.5, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .frame(width: 62, height: 30)
                        .background(buttonColor)
                        .clipShape(Capsule())
                        .frame(minWidth: 62, minHeight: 40)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(BorderlessButtonStyle())
        }
        .padding(13)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .gnoixCard(
            radius: GnoixDS.rowCardRadius,
            accentBorder: isRunning ? Color.green.opacity(0.45) : nil,
            tintWash: isRunning ? .green : nil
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
            let res = await manager.renewAllManagedAppsInBackground(isManual: true)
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
            if manager.isAppleLoginSheetActive {
                // 任意入口打开的 AppleLoginSheetView 均在页内直接处理 2FA，不拆掉父 Sheet 或重复弹窗
                return
            }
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
            
            if manager.signingRoute(for: app) == .appleID {
                Button(action: {
                    renewSingleApp(app)
                }) {
                    Label("续签", systemImage: "arrow.clockwise")
                }
            }
        }
        
        if let ipaURL = manager.getAvailableIPAURL(for: app) {
            if manager.signingRoute(for: app) == .customCertificate && !app.isInactive {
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

    private func handleLocalIPATargetSelection(
        target: MarketInstallDestination,
        targetURL: URL,
        meta: IPAParserService.IPAMetadata?,
        requestedDisplayName: String?,
        requestedSettings: PreInstallSettings?
    ) {
        switch target {
        case .sandbox:
            Task {
                let (_, message) = await GnoixContainerService.shared.installIPAIntoContainer(
                    ipaURL: targetURL,
                    overrideDisplayName: requestedDisplayName,
                    installSettings: requestedSettings
                )
                await MainActor.run {
                    containerManager.alertMessage = message
                    containerManager.showingAlert = true
                    GnoixContainerService.shared.scanInstalledApps(force: true)
                }
            }
        case .springboard:
            manager.pendingInstallDisplayName = requestedDisplayName
            manager.pendingInstallSettings = requestedSettings
            let isExportOnly = requestedSettings?.exportOnlyWithoutInstall == true
            // 核心前置拦截：仅本次实际走 Apple ID 7 天签名安装（非仅导出）时才要求设备配对文件与本地回环
            let preflightRoute = manager.resolveInstallSigningRoute(consumePending: false).route
            if preflightRoute == .appleID && !isExportOnly {
                if manager.pairingFile == nil || !manager.pairingFile!.hasValidCredentials {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            activeModal = .alert(
                                title: "缺少配对文件",
                                message: "未检测到设备配对文件，请前往「设置 → 设备配对凭证」导入后再使用 Apple ID 7 天签名安装。",
                                isSuccess: false
                            )
                        }
                    }
                    return
                }
                let channel = LoopbackVPNManager.shared.assessInstallChannel(for: manager.pairingFile)
                if !channel.ready {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            activeModal = .alert(
                                title: "本机通道未就绪",
                                message: channel.message,
                                isSuccess: false
                            )
                        }
                    }
                    return
                }
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    activeModal = .signingConsole(appName: requestedDisplayName ?? meta?.appName ?? targetURL.lastPathComponent)
                }
                Task {
                    let res = await manager.installExternalIPA(url: targetURL)
                    await MainActor.run {
                        if res.success, isExportOnly, let exportedURL = res.signedURL {
                            activeModal = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                activeSheet = .shareSheet(url: exportedURL)
                            }
                            return
                        }
                        if !res.success {
                            // 已转入证书撤销决策时不要用失败弹窗盖住决策页/重试流程
                            if manager.showingCertReuseDecision || manager.pendingCertReuseContext != nil {
                                return
                            }
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                activeModal = .alert(title: "安装未完成", message: res.message, isSuccess: false)
                            }
                        }
                    }
                }
            }
        }
    }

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
                let result = await GnoixContainerService.shared.installIPAIntoContainer(ipaURL: selectedURL, overwriteTargetApp: overwriteTarget)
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
            manager.alertMessage = "已从「\(sourceDesc)」导入设备配对文件（UDID: \(pairing.udid)）。"
            manager.showingAlert = true
            return
        }
        
        manager.alertMessage = "未在「文件 → 我的 iPhone → Gnoix」目录中发现 .ipa 或 .mobiledevicepairing 文件。\n\n可将文件放入该目录后再点击快速导入。"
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
    
    // 对齐 SideStore 舒适药丸规格（扩大隐形触控热区至 44pt，不撑大卡片视觉高度）
    private let pillWidth: CGFloat = 68
    private let pillHeight: CGFloat = 32
    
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
            .frame(minWidth: pillWidth, minHeight: 44)
            .contentShape(Rectangle())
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

    private var isCustomCertificateRoute: Bool {
        manager.signingRoute(for: app) == .customCertificate
    }

    private var ownerAccountTag: String? {
        guard !isCustomCertificateRoute, manager.savedAppleAccounts.count >= 2 else { return nil }
        if let email = (manager.resolveOwningAccountEmail(for: app) ?? app.signedAppleID)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !email.isEmpty {
            return email.split(separator: "@").first.map(String.init) ?? email
        }
        if let teamID = manager.authoritativeTeamID(for: app), !teamID.isEmpty {
            return String(teamID.suffix(4))
        }
        return nil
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
                    } else if isCustomCertificateRoute {
                        Text("P12签名")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(.green)
                            .lineLimit(1)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(Color.green.opacity(0.12))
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

                    if let ownerTag = ownerAccountTag {
                        Text(ownerTag)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(Color.secondary.opacity(0.12))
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
        .gnoixCard(
            radius: GnoixDS.rowCardRadius,
            accentBorder: app.isInactive
                ? Color.indigo.opacity(0.22)
                : (isCustomCertificateRoute ? Color.green.opacity(0.22) : Color.blue.opacity(0.22)),
            tintWash: app.isInactive ? .indigo : (isCustomCertificateRoute ? .green : .blue)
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
    @ObservedObject private var manager = AutoSignManager.shared

    private var displayTitle: String {
        let hasDuplicateName = manager.sideloadedApps.contains {
            $0.appName == app.appName && $0.bundleID.caseInsensitiveCompare(app.bundleID) != .orderedSame
        }
        guard hasDuplicateName, manager.signingRoute(for: app) == .appleID else {
            return app.appName
        }
        if let email = (manager.resolveOwningAccountEmail(for: app) ?? app.signedAppleID)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !email.isEmpty {
            let short = email.split(separator: "@").first.map(String.init) ?? email
            return "\(app.appName)·\(short)"
        }
        if let teamID = manager.authoritativeTeamID(for: app), !teamID.isEmpty {
            return "\(app.appName)·\(String(teamID.suffix(4)))"
        }
        return app.appName
    }
    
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
            
            Text(displayTitle)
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
        .accessibilityLabel(displayTitle)
    }
}
