import SwiftUI

/// 商业级精美模态卡片类型枚举
public enum CustomModalType: Identifiable, Equatable {
    case appleAccount(appleID: String, teamID: String)
    case serverTest(success: Bool, latency: Int, serverURL: String, message: String)
    case editServer(currentURL: String, clientInfo: String = "", userAgent: String = "", mode: AnisetteMode = .remoteOnly)
    case editManifestServer(currentURL: String)
    case alert(title: String, message: String, isSuccess: Bool)
    case exportCertificate(callbackTemplate: String, appleID: String)
    case signingConsole(appName: String)
    
    public var id: String {
        switch self {
        case .appleAccount(let a, _): return "apple_\(a)"
        case .serverTest(let sc, let l, let s, _): return "server_\(sc)_\(l)_\(s)"
        case .editServer(let u, _, _, let m): return "editServer_\(u)_\(m.rawValue)"
        case .editManifestServer(let u): return "editManifestServer_\(u)"
        case .alert(let t, let m, _): return "alert_\(t)_\(m)"
        case .exportCertificate(let cb, let a): return "exportCert_\(cb.hashValue)_\(a)"
        case .signingConsole(let a): return "signingConsole_\(a)"
        }
    }
}

/// 现代化高质感居中模态卡片容器组件 (完全告别系统原生粗糙透明弹窗)
public struct ModernModalHostView: View {
    @Binding var activeModal: CustomModalType?
    var onLogoutAppleID: () -> Void
    var onSaveServerURL: ((String, String, String, AnisetteMode, Bool) -> Void)?
    var onSaveManifestURL: ((String) -> Void)?
    var onRetestServer: (() -> Void)?
    var onInstallToSpringboard: (() -> Void)?
    var onExportSignedIPA: ((URL) -> Void)?
    
    public init(
        activeModal: Binding<CustomModalType?>,
        onLogoutAppleID: @escaping () -> Void,
        onSaveServerURL: ((String, String, String, AnisetteMode, Bool) -> Void)? = nil,
        onSaveManifestURL: ((String) -> Void)? = nil,
        onRetestServer: (() -> Void)? = nil,
        onInstallToSpringboard: (() -> Void)? = nil,
        onExportSignedIPA: ((URL) -> Void)? = nil
    ) {
        self._activeModal = activeModal
        self.onLogoutAppleID = onLogoutAppleID
        self.onSaveServerURL = onSaveServerURL
        self.onSaveManifestURL = onSaveManifestURL
        self.onRetestServer = onRetestServer
        self.onInstallToSpringboard = onInstallToSpringboard
        self.onExportSignedIPA = onExportSignedIPA
    }
    
    public var body: some View {
        if let modal = activeModal {
            ZStack {
                // 1. 全屏柔和暗调遮罩 (平滑淡入，轻触外围边缘即可优雅收起)
                Color.black.opacity(0.48)
                    .ignoresSafeArea()
                    .transition(.opacity)
                    .onTapGesture {
                        if case .signingConsole = modal, AutoSignManager.shared.isProcessing {
                            return
                        }
                        dismiss()
                    }
                
                // 2. 居中微质感卡片实体 (不论设备和屏幕，绝对垂直水平居中)
                Group {
                    if case let .signingConsole(appName) = modal {
                        SigningConsoleCard(
                            appName: appName,
                            onDismiss: dismiss,
                            onInstallToSpringboard: {
                                onInstallToSpringboard?()
                            },
                            onExportIPA: { url in
                                dismiss()
                                onExportSignedIPA?(url)
                            }
                        )
                    } else {
                        VStack(spacing: 0) {
                            switch modal {
                            case let .appleAccount(appleID, teamID):
                                AppleAccountCard(
                                    appleID: appleID,
                                    teamID: teamID,
                                    onLogout: {
                                        dismiss()
                                        onLogoutAppleID()
                                    },
                                    onDismiss: dismiss
                                )
                                
                            case let .serverTest(success, latency, serverURL, message):
                                ServerConnectionTestCard(
                                    success: success,
                                    latency: latency,
                                    serverURL: serverURL,
                                    message: message,
                                    onRetest: {
                                        onRetestServer?()
                                    },
                                    onDismiss: dismiss
                                )
                                
                            case let .editServer(currentURL, clientInfo, userAgent, mode):
                                EditServerURLCard(
                                    initialURL: currentURL,
                                    initialClientInfo: clientInfo.isEmpty ? AutoSignConfig.defaultClientInfo : clientInfo,
                                    initialUserAgent: userAgent.isEmpty ? AutoSignConfig.defaultUserAgent : userAgent,
                                    initialMode: mode,
                                    onSave: { newURL, newClientInfo, newUserAgent, newMode, testNow in
                                        dismiss()
                                        onSaveServerURL?(newURL, newClientInfo, newUserAgent, newMode, testNow)
                                    },
                                    onDismiss: dismiss
                                )
                                
                            case let .editManifestServer(currentURL):
                                EditManifestServerURLCard(
                                    initialURL: currentURL,
                                    onSave: { newURL in
                                        dismiss()
                                        onSaveManifestURL?(newURL)
                                    },
                                    onDismiss: dismiss
                                )
                                
                            case let .alert(title, message, isSuccess):
                                NoticeCard(
                                    title: title,
                                    message: message,
                                    isSuccess: isSuccess,
                                    onDismiss: dismiss
                                )
                                
                            case let .exportCertificate(callbackTemplate, appleID):
                                ExportCertificateCard(
                                    callbackTemplate: callbackTemplate,
                                    appleID: appleID,
                                    onDismiss: dismiss
                                )
                                
                            case .signingConsole:
                                EmptyView()
                            }
                        }
                        .frame(maxWidth: modalMaxWidth(for: modal))
                        .background(Color(UIColor.secondarySystemGroupedBackground))
                        .cornerRadius(18)
                        .shadow(color: Color.black.opacity(0.18), radius: 24, x: 0, y: 10)
                        .overlay(
                            RoundedRectangle(cornerRadius: 18)
                                .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
                        )
                        .padding(.horizontal, 20)
                    }
                }
                .transition(.scale(scale: 0.92).combined(with: .opacity))
            }
            .zIndex(999)
        }
    }
    
    private func modalMaxWidth(for modal: CustomModalType) -> CGFloat {
        switch modal {
        case .editServer, .editManifestServer:
            return 350
        default:
            return 310
        }
    }
    
    private func dismiss() {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            activeModal = nil
        }
    }
}

// MARK: - 1. Apple ID 账号详情卡片

private struct AppleAccountCard: View {
    let appleID: String
    let teamID: String
    let onLogout: () -> Void
    let onDismiss: () -> Void
    
    @State private var showingConfirmStep = false
    
    public var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 4) {
                Text(showingConfirmStep ? "退出 Apple ID？" : "Apple ID")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.primary)
                if showingConfirmStep {
                    Text("退出后需重新登录以续签应用")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.top, 20)
            
            if !showingConfirmStep {
                VStack(spacing: 8) {
                    DetailRow(label: "账号", value: appleID)
                    if !teamID.isEmpty {
                        Divider().opacity(0.3)
                        DetailRow(label: "团队", value: teamID)
                    }
                }
                .padding(12)
                .background(Color(UIColor.tertiarySystemGroupedBackground))
                .cornerRadius(12)
                .padding(.horizontal, 16)
            }
            
            VStack(spacing: 8) {
                if showingConfirmStep {
                    Button(action: onLogout) {
                        Text("确定退出")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(Color.red)
                            .cornerRadius(10)
                    }
                    
                    Button("取消") {
                        withAnimation { showingConfirmStep = false }
                    }
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 4)
                } else {
                    Button(action: onDismiss) {
                        Text("完成")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(Color.accentColor)
                            .cornerRadius(10)
                    }
                    
                    Button(action: {
                        withAnimation { showingConfirmStep = true }
                    }) {
                        Text("退出账号")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.red)
                            .padding(.vertical, 4)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }
}

// MARK: - 2. 服务器连通性测试卡片

private struct ServerConnectionTestCard: View {
    let success: Bool
    let latency: Int
    let serverURL: String
    let message: String
    let onRetest: () -> Void
    let onDismiss: () -> Void
    
    public var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 6) {
                Text("服务器连接测试")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.primary)
                
                HStack(spacing: 6) {
                    Circle()
                        .fill(success ? Color.green : Color.red)
                        .frame(width: 7, height: 7)
                    Text(success ? "连接正常 · \(latency)ms" : "连接失败")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(success ? .green : .red)
                }
            }
            .padding(.top, 20)
            
            VStack(spacing: 8) {
                DetailRow(label: "地址", value: serverURL.isEmpty ? "默认" : (URL(string: serverURL)?.host ?? serverURL))
                if !message.isEmpty && !success {
                    Divider().opacity(0.3)
                    DetailRow(label: "诊断", value: message, valueColor: .red)
                }
            }
            .padding(12)
            .background(Color(UIColor.tertiarySystemGroupedBackground))
            .cornerRadius(12)
            .padding(.horizontal, 16)
            
            Button(action: onDismiss) {
                Text("确定")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(Color.accentColor)
                    .cornerRadius(10)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }
}

// MARK: - 3. 通用提示卡片

private struct NoticeCard: View {
    let title: String
    let message: String
    let isSuccess: Bool
    let onDismiss: () -> Void
    
    var body: some View {
        VStack(spacing: 14) {
            VStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.primary)
                
                if !message.isEmpty {
                    Text(message)
                        .font(.system(size: 13.5))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .padding(.horizontal, 4)
                }
            }
            .padding(.top, 20)
            .padding(.horizontal, 16)
            
            Button(action: onDismiss) {
                Text("确定")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(isSuccess ? Color.accentColor : Color(UIColor.systemGray))
                    .cornerRadius(10)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }
}

// MARK: - 4. Anisette 服务器地址编辑卡片

public struct EditServerURLCard: View {
    let initialURL: String
    let initialClientInfo: String
    let initialUserAgent: String
    let initialMode: AnisetteMode
    let onSave: (String, String, String, AnisetteMode, Bool) -> Void
    let onDismiss: () -> Void
    
    @State private var mode: AnisetteMode
    @State private var serverURL: String = ""
    @State private var clientInfo: String = ""
    @State private var userAgent: String = ""
    
    @ObservedObject private var serverListManager = AnisetteServerListManager.shared
    
    @State private var isDetectingFeatures: Bool = false
    @State private var featureNotice: String? = nil
    @State private var showAdvancedHeaders: Bool = false
    @State private var onDeviceStatus: OnDeviceAnisetteProvider.IdentityStatus = OnDeviceAnisetteProvider.shared.identityStatus()
    @State private var showResetOnDeviceConfirm: Bool = false
    @FocusState private var isFieldFocused: Bool
    
    public init(
        initialURL: String,
        initialClientInfo: String,
        initialUserAgent: String,
        initialMode: AnisetteMode = .remoteOnly,
        onSave: @escaping (String, String, String, AnisetteMode, Bool) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.initialURL = initialURL
        self.initialClientInfo = initialClientInfo
        self.initialUserAgent = initialUserAgent
        self.initialMode = initialMode
        self._mode = State(initialValue: initialMode)
        self._serverURL = State(initialValue: initialURL)
        self._clientInfo = State(initialValue: initialClientInfo)
        self._userAgent = State(initialValue: initialUserAgent)
        self.onSave = onSave
        self.onDismiss = onDismiss
    }
    
    public var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 16) {
                    // 顶部简明说明卡片
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.accentColor.opacity(0.14))
                                .frame(width: 36, height: 36)
                            Image(systemName: "cpu.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.accentColor)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Apple 签名凭证引擎")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.primary)
                            Text("支持端内原生离线派生与远程节点双轨兜底，遇到风控可随时切换")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(14)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))

                    // 1. 工作模式切换（端内优先 / 仅端内 / 仅远程）
                    VStack(alignment: .leading, spacing: 10) {
                        Text("工作模式")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.primary)
                        Picker("工作模式", selection: $mode) {
                            Text("端内优先").tag(AnisetteMode.smartHybrid)
                            Text("仅端内").tag(AnisetteMode.onDevice)
                            Text("仅远程").tag(AnisetteMode.remoteOnly)
                        }
                        .pickerStyle(.segmented)
                        modeExplanationBanner

                        if mode != initialMode,
                           AppleAuthService.shared.isLoggedIn,
                           (mode == .remoteOnly) != (initialMode == .remoteOnly) {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(.orange)
                                    .padding(.top, 1)
                                Text("切换端内 / 远程模式会改变设备指纹（MachineID），原有长效票据将失效；保存后请重新登录一次 Apple ID 以绑定新指纹。")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundColor(.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                            }
                            .padding(10)
                            .background(Color.orange.opacity(0.12))
                            .cornerRadius(10)
                        }
                    }
                    .padding(14)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))

                    // 2. 端内引擎状态卡片（端内优先 / 仅端内时显示）
                    if mode != .remoteOnly {
                        onDeviceStatusCardSection
                    }

                    // 3. 远程 Anisette 服务器配置（仅远程 / 端内优先兜底时显示）
                    if mode != .onDevice {
                        serverConfigCardSection
                    }

                    // 3. 操作反馈轻提示
                    if let notice = featureNotice {
                        HStack(spacing: 8) {
                            Image(systemName: notice.contains("✅") || notice.contains("🧹") || notice.contains("💡") ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.system(size: 14))
                            Text(notice)
                                .font(.system(size: 12.5, weight: .medium))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .foregroundColor(notice.contains("✅") || notice.contains("🧹") ? .green : (notice.contains("💡") ? .accentColor : .orange))
                        .padding(12)
                        .background((notice.contains("✅") || notice.contains("🧹") ? Color.green : (notice.contains("💡") ? Color.accentColor : Color.orange)).opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 32)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("Anisette 服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭", action: onDismiss)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") {
                        let cleaned = cleanURL(serverURL)
                        let cInfo = clientInfo.trimmingCharacters(in: .whitespacesAndNewlines)
                        let uAgent = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
                        AppleAuthService.clearSessionCache()
                        onSave(
                            cleaned,
                            cInfo.isEmpty ? AutoSignConfig.defaultClientInfo : cInfo,
                            uAgent.isEmpty ? AutoSignConfig.defaultUserAgent : uAgent,
                            mode,
                            mode != .onDevice && !cleaned.isEmpty
                        )
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
        }
        .onAppear {
            onDeviceStatus = OnDeviceAnisetteProvider.shared.identityStatus()
            Task {
                await serverListManager.fetchServers(force: false)
            }
        }
        .confirmationDialog(
            "重置端内设备身份？",
            isPresented: $showResetOnDeviceConfirm,
            titleVisibility: .visible
        ) {
            Button("确认重置", role: .destructive) {
                Task {
                    await OnDeviceAnisetteProvider.shared.resetIdentity()
                    AppleAuthService.shared.invalidateGrandSlamTicket()
                    await MainActor.run {
                        onDeviceStatus = OnDeviceAnisetteProvider.shared.identityStatus()
                        featureNotice = "🧹 已重置端内设备身份并清理旧长效票据，请重新登录以绑定新指纹"
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("重置后将生成全新设备 ID，原有长效登录票据会同时失效并需重新登录，请勿频繁重置。")
        }
    }
    
    // MARK: - 模式信息横幅
    
    @ViewBuilder
    private var modeExplanationBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: modeIcon(mode))
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(modeThemeColor(mode))
                .padding(.top, 1)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(modeBannerTitle(mode))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.primary)
                Text(modeBannerSubtitle(mode))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(modeThemeColor(mode).opacity(0.08))
        .cornerRadius(10)
    }
    
    // MARK: - 端内 Anisette 身份状态卡片

    @ViewBuilder
    private var onDeviceStatusCardSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("端内原生引擎状态")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
                Spacer()
                Text(onDeviceStatus.isProvisioned ? "已激活" : "待首次激活")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(onDeviceStatus.isProvisioned ? .green : .orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((onDeviceStatus.isProvisioned ? Color.green : Color.orange).opacity(0.14))
                    .clipShape(Capsule())
            }

            VStack(alignment: .leading, spacing: 4) {
                if onDeviceStatus.isProvisioned {
                    Text("设备指纹 MID：\(onDeviceStatus.midPrefix.map { "\($0)…" } ?? "已保存")（AES-256-GCM 加密快照 \(onDeviceStatus.stateBytes) 字节）")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(.secondary)
                } else {
                    Text("首次登录或续签时将直连 *.apple.com 激活，随后纯本地离线派生 OTP。")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                }
            }

            if onDeviceStatus.isProvisioned {
                Button(role: .destructive) {
                    showResetOnDeviceConfirm = true
                } label: {
                    Label("重置端内设备身份", systemImage: "arrow.counterclockwise")
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.top, 2)
            }
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
    }

    // MARK: - 远程 Anisette 服务器配置卡片
    
    @ViewBuilder
    private var serverConfigCardSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 节点标题行
            HStack {
                Text(mode == .smartHybrid ? "兜底远程 Anisette 节点" : "远程 Anisette 服务器节点")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
                Spacer()
                Text("必须配置")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.purple)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.purple.opacity(0.12))
                    .cornerRadius(5)
            }
            
            // 下拉选择节点
            serverDropdownPickerView
            
            // 节点健康与切换建议（P2-3）
            serverHealthSection
            
            // URL 输入框
            serverURLInputField
            
            // 常用公共节点快捷填入
            quickFillPresetsView
            
            // 模式专属动作
            if mode == .remoteOnly {
                Divider()
                
                HStack(spacing: 8) {
                    Button {
                        isDetectingFeatures = true
                        featureNotice = nil
                        Task {
                            do {
                                let info = try await AnisetteClient.shared.fetchRemoteClientInfo(serverURLString: serverURL)
                                await MainActor.run {
                                    self.clientInfo = info.clientInfo
                                    self.userAgent = info.userAgent
                                    self.isDetectingFeatures = false
                                    self.featureNotice = "✅ 已自动对齐当前穿透节点的原生指纹特征"
                                }
                            } catch {
                                await MainActor.run {
                                    self.isDetectingFeatures = false
                                    self.featureNotice = "⚠️ 获取特征失败: \(error.localizedDescription)"
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if isDetectingFeatures {
                                ProgressView().scaleEffect(0.65)
                            } else {
                                Image(systemName: "sparkles")
                            }
                            Text("自动对齐节点特征")
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.accentColor.opacity(0.1))
                        .cornerRadius(7)
                    }
                    .disabled(isDetectingFeatures || serverURL.isEmpty)
                    
                    Button {
                        AutoSignManager.shared.resetAnisetteState()
                        featureNotice = "🧹 已重置 Anisette 指纹与会话缓存"
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.counterclockwise")
                            Text("重置指纹")
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.orange)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.orange.opacity(0.1))
                        .cornerRadius(7)
                    }
                    
                    Spacer()
                    
                    Button {
                        withAnimation { showAdvancedHeaders.toggle() }
                    } label: {
                        HStack(spacing: 3) {
                            Text(showAdvancedHeaders ? "收起参数" : "高级特征")
                            Image(systemName: showAdvancedHeaders ? "chevron.up" : "chevron.down")
                        }
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    }
                }
                
                if showAdvancedHeaders {
                    advancedHeadersView
                }
            } else {
                HStack {
                    Spacer()
                    Button {
                        AutoSignManager.shared.resetAnisetteState()
                        featureNotice = "🧹 已重置 Anisette 设备身份与 adi.pb"
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.counterclockwise")
                            Text("重置本地指纹缓存")
                        }
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                    }
                }
            }
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(13)
        .overlay(
            RoundedRectangle(cornerRadius: 13)
                .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }
    
    // MARK: - P2-3 节点健康与切换建议
    
    @ViewBuilder
    private var serverHealthSection: some View {
        let currentHealth = AnisetteServerListManager.healthRecord(forServerURL: initialURL)
        let candidates = serverListManager.servers.map { $0.address }
        let suggestion = AnisetteServerListManager.suggestedHealthyServer(excluding: initialURL, candidates: candidates)
        let suggestedItem = suggestion.flatMap { addr in serverListManager.servers.first { $0.address == addr } }
        
        VStack(alignment: .leading, spacing: 8) {
            if let health = currentHealth {
                HStack(spacing: 6) {
                    Circle()
                        .fill(health.consecutiveFailures > 0 ? Color.orange : Color.green)
                        .frame(width: 7, height: 7)
                    Text(healthSummaryText(health))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Spacer(minLength: 0)
                }
            }
            
            if let suggestion = suggestion {
                HStack(spacing: 8) {
                    Image(systemName: "lightbulb.fill")
                        .font(.system(size: 13))
                        .foregroundColor(.orange)
                    Text("当前节点已连续失败 \(currentHealth?.consecutiveFailures ?? 0) 次，建议切换到 \(suggestedItem?.name ?? suggestion)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("一键切换") {
                        applySuggestedServer(address: suggestion, item: suggestedItem)
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(10)
                .background(Color.orange.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }
    
    private static let healthDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()
    
    private func healthSummaryText(_ health: AnisetteServerListManager.ServerHealth) -> String {
        let formatter = Self.healthDateFormatter
        if health.consecutiveFailures > 0 {
            var text = "当前配置节点连续失败 \(health.consecutiveFailures) 次"
            if let failureAt = health.lastFailureAt {
                text += "（最近失败 \(formatter.string(from: failureAt))）"
            }
            return text
        }
        if let successAt = health.lastSuccessAt {
            var text = "当前配置节点最近成功 \(formatter.string(from: successAt))"
            if let latency = health.lastLatencyMs {
                text += " · 延迟 \(latency) ms"
            }
            return text
        }
        return "当前配置节点暂无健康记录"
    }
    
    /// P2-3 一键切换：仅在用户点按时触发；对齐所选节点的指纹特征后走现有 onSave 保存路径，绝不自动切换。
    private func applySuggestedServer(address: String, item: AnisetteServerItem?) {
        serverURL = address
        var cInfo = clientInfo.trimmingCharacters(in: .whitespacesAndNewlines)
        var uAgent = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        if mode == .remoteOnly, let item = item {
            if item.kind == 2 {
                clientInfo = AutoSignConfig.defaultMacClientInfo
                userAgent = AutoSignConfig.defaultMacUserAgent
                cInfo = clientInfo
                uAgent = userAgent
            } else if item.kind == 1 {
                clientInfo = AutoSignConfig.defaultWindowsClientInfo
                userAgent = AutoSignConfig.defaultWindowsUserAgent
                cInfo = clientInfo
                uAgent = userAgent
            }
        }
        onSave(cleanURL(address), cInfo.isEmpty ? AutoSignConfig.defaultClientInfo : cInfo, uAgent.isEmpty ? AutoSignConfig.defaultUserAgent : uAgent, mode, true)
    }
    
    /// P2-3: 节点健康后缀（下拉菜单展示用）：连续失败时提示次数，有成功记录时标注最近可用。
    private static func serverHealthSuffix(for address: String) -> String {
        guard let health = AnisetteServerListManager.healthRecord(forServerURL: address) else { return "" }
        if health.consecutiveFailures > 0 {
            return " · 连续失败\(health.consecutiveFailures)次"
        }
        if health.lastSuccessAt != nil {
            return " · 最近可用"
        }
        return ""
    }
    
    // MARK: - 节点下拉选单
    
    @ViewBuilder
    private var serverDropdownPickerView: some View {
        let trimmedCurrent = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchedItem = serverListManager.servers.first { $0.address.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedCurrent }
        
        Menu {
            Button {
                Task {
                    await serverListManager.fetchServers(force: true)
                    await MainActor.run {
                        self.featureNotice = serverListManager.statusMessage
                    }
                }
            } label: {
                Label(
                    serverListManager.isLoading ? "正在从 SideStore 刷新..." : "刷新在线节点列表 (共 \(serverListManager.servers.count) 个)",
                    systemImage: "arrow.clockwise"
                )
            }
            
            Divider()
            
            let macServers = serverListManager.servers.filter { $0.kind == 2 }
            if !macServers.isEmpty {
                Section("macOS 原生设备节点池 (免风控强烈推荐)") {
                    ForEach(macServers) { item in
                        serverMenuItem(for: item, isSelected: item.address == trimmedCurrent)
                    }
                }
            }
            
            let winServers = serverListManager.servers.filter { $0.kind == 1 }
            if !winServers.isEmpty {
                Section("Windows ADI 官方节点池") {
                    ForEach(winServers) { item in
                        serverMenuItem(for: item, isSelected: item.address == trimmedCurrent)
                    }
                }
            }
            
            let linuxServers = serverListManager.servers.filter { $0.kind == 0 || $0.kind == nil }
            if !linuxServers.isEmpty {
                Section("Linux / Docker 公共节点池") {
                    ForEach(linuxServers) { item in
                        serverMenuItem(for: item, isSelected: item.address == trimmedCurrent)
                    }
                }
            }
        } label: {
            HStack(spacing: 10) {
                serverTypeIconView(for: matchedItem)
                
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(matchedItem?.name ?? (serverURL.isEmpty ? "从公共列表中快速选择节点..." : "自定义节点"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        
                        if let kindBadge = matchedItem?.kindBadge {
                            Text(kindBadge)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(badgeTextColor(for: matchedItem?.kind))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1.5)
                                .background(badgeBgColor(for: matchedItem?.kind))
                                .cornerRadius(4)
                        }
                    }
                    
                    Text(serverURL.isEmpty ? "数据源: servers.sidestore.io" : serverURL)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                
                Spacer(minLength: 4)
                
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(UIColor.tertiarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(matchedItem != nil ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.08), lineWidth: 0.8)
            )
        }
    }
    
    @ViewBuilder
    private func serverTypeIconView(for item: AnisetteServerItem?) -> some View {
        let kind = item?.kind
        let iconBg: Color = {
            if kind == 2 { return Color.purple.opacity(0.15) }
            if kind == 1 { return Color.blue.opacity(0.15) }
            if kind == 0 { return Color.green.opacity(0.15) }
            return Color.accentColor.opacity(0.12)
        }()
        let iconFg: Color = {
            if kind == 2 { return Color.purple }
            if kind == 1 { return Color.blue }
            if kind == 0 { return Color.green }
            return Color.accentColor
        }()
        let iconName: String = {
            if kind == 2 { return "laptopcomputer" }
            if kind == 1 { return "desktopcomputer" }
            if kind == 0 { return "server.rack" }
            return "globe.asia.australia.fill"
        }()
        
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(iconBg)
            Image(systemName: iconName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(iconFg)
        }
        .frame(width: 30, height: 30)
    }
    
    private func badgeTextColor(for kind: Int?) -> Color {
        if kind == 2 { return .purple }
        if kind == 1 { return .blue }
        if kind == 0 { return .green }
        return .accentColor
    }
    
    private func badgeBgColor(for kind: Int?) -> Color {
        if kind == 2 { return Color.purple.opacity(0.12) }
        if kind == 1 { return Color.blue.opacity(0.12) }
        if kind == 0 { return Color.green.opacity(0.12) }
        return Color.accentColor.opacity(0.12)
    }
    
    @ViewBuilder
    private func serverMenuItem(for item: AnisetteServerItem, isSelected: Bool) -> some View {
        Button {
            serverURL = item.address
            featureNotice = "💡 已切换节点: \(item.name)"
            if mode == .remoteOnly {
                if item.kind == 2 {
                    clientInfo = AutoSignConfig.defaultMacClientInfo
                    userAgent = AutoSignConfig.defaultMacUserAgent
                    featureNotice = "💡 已选用 \(item.name)，自动对齐 Mac 原生特征"
                } else if item.kind == 1 {
                    clientInfo = AutoSignConfig.defaultWindowsClientInfo
                    userAgent = AutoSignConfig.defaultWindowsUserAgent
                    featureNotice = "💡 已选用 \(item.name)，自动对齐 Windows 特征"
                }
            }
        } label: {
            HStack {
                if isSelected {
                    Image(systemName: "checkmark")
                }
                Text("\(item.name) (\(item.kindTitle))\(Self.serverHealthSuffix(for: item.address))")
            }
        }
    }
    
    // MARK: - URL 输入框
    
    @ViewBuilder
    private var serverURLInputField: some View {
        HStack(spacing: 6) {
            Image(systemName: "link")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            
            TextField("自定义穿透地址 (https://...)", text: $serverURL)
                .font(.system(size: 12, design: .monospaced))
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .keyboardType(.URL)
                .focused($isFieldFocused)
            
            if !serverURL.isEmpty {
                Button(action: { serverURL = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                        .font(.system(size: 13))
                }
            }
            
            if let pasteboardString = UIPasteboard.general.string, !pasteboardString.isEmpty, serverURL.isEmpty {
                Button("粘贴") {
                    serverURL = pasteboardString.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.accentColor)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(UIColor.tertiarySystemGroupedBackground))
        .cornerRadius(9)
    }
    
    // MARK: - 快捷预设节点 (移除已失效的本地回环)
    
    @ViewBuilder
    private var quickFillPresetsView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("常用稳定公共节点")
                .font(.system(size: 10.5))
                .foregroundColor(.secondary)
            
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach([
                        ("官方节点 (Mac)", "https://new.ani.sidestore.io"),
                        ("StikStore", "https://ani3.stikstore.app"),
                        ("官方节点 (Win)", "https://win.ani.sidestore.io"),
                        ("jkcoxson (Mac)", "https://mac-ani.jkcoxson.com")
                    ], id: \.1) { item in
                        let isChosen = (serverURL == item.1)
                        Button {
                            serverURL = item.1
                            featureNotice = "💡 已快速选定 \(item.0)"
                        } label: {
                            Text(item.0)
                                .font(.system(size: 11, weight: isChosen ? .semibold : .regular))
                                .foregroundColor(isChosen ? .white : .primary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(isChosen ? Color.accentColor : Color(UIColor.tertiarySystemGroupedBackground))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
            }
        }
    }
    
    // MARK: - 高级特征参数
    
    @ViewBuilder
    private var advancedHeadersView: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    clientInfo = AutoSignConfig.defaultAndroidClientInfo
                    userAgent = AutoSignConfig.defaultAndroidUserAgent
                    featureNotice = "💡 已切换为 Pixel 7 (Android 14) 原生特征"
                } label: {
                    Text("Pixel 7")
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(clientInfo.contains("Pixel") ? Color.accentColor.opacity(0.2) : Color(UIColor.tertiarySystemFill))
                        .foregroundColor(clientInfo.contains("Pixel") ? .accentColor : .primary)
                        .cornerRadius(6)
                }
                
                Button {
                    clientInfo = AutoSignConfig.defaultWindowsClientInfo
                    userAgent = AutoSignConfig.defaultWindowsUserAgent
                    featureNotice = "💡 已切换为 Windows 10/11 iTunes 特征"
                } label: {
                    Text("Win 10/11")
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(clientInfo.contains("Windows;10") ? Color.accentColor.opacity(0.2) : Color(UIColor.tertiarySystemFill))
                        .foregroundColor(clientInfo.contains("Windows;10") ? .accentColor : .primary)
                        .cornerRadius(6)
                }
                
                Button {
                    clientInfo = AutoSignConfig.defaultMacClientInfo
                    userAgent = AutoSignConfig.defaultMacUserAgent
                    featureNotice = "💡 已切换为 Mac 原生特征 (Mac15,7 / AltKeeper)"
                } label: {
                    Text("Mac (原生)")
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(clientInfo.contains("Mac") ? Color.accentColor.opacity(0.2) : Color(UIColor.tertiarySystemFill))
                        .foregroundColor(clientInfo.contains("Mac") ? .accentColor : .primary)
                        .cornerRadius(6)
                }
                Spacer()
            }
            
            TextField("Client Info", text: $clientInfo)
                .font(.system(size: 10.5, design: .monospaced))
                .padding(8)
                .background(Color(UIColor.tertiarySystemGroupedBackground))
                .cornerRadius(6)
            
            TextField("User Agent", text: $userAgent)
                .font(.system(size: 10.5, design: .monospaced))
                .padding(8)
                .background(Color(UIColor.tertiarySystemGroupedBackground))
                .cornerRadius(6)
        }
    }
    
    // MARK: - 模式辅助方法

    private func modeThemeColor(_ m: AnisetteMode) -> Color {
        switch m {
        case .smartHybrid: return .blue
        case .onDevice: return .green
        case .remoteOnly: return .purple
        }
    }

    private func modeIcon(_ m: AnisetteMode) -> String {
        switch m {
        case .smartHybrid: return "bolt.shield.fill"
        case .onDevice: return "iphone.gen3"
        case .remoteOnly: return "macmini.fill"
        }
    }

    private func modeBannerTitle(_ m: AnisetteMode) -> String {
        switch m {
        case .smartHybrid: return "端内优先 · 远程兜底模式（推荐）"
        case .onDevice: return "纯端内原生引擎模式"
        case .remoteOnly: return "远程 Anisette 服务器模式"
        }
    }

    private func modeBannerSubtitle(_ m: AnisetteMode) -> String {
        m.description
    }
    
    private func cleanURL(_ raw: String) -> String {
        var str = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !str.isEmpty && !str.lowercased().hasPrefix("http://") && !str.lowercased().hasPrefix("https://") {
            str = "http://" + str
        }
        return str
    }
}

// MARK: - 4.1 OTA 清单生成服务器配置卡片

private struct EditManifestServerURLCard: View {
    let initialURL: String
    let onSave: (String) -> Void
    let onDismiss: () -> Void
    
    @State private var serverURL: String = ""
    @FocusState private var isFieldFocused: Bool
    
    init(initialURL: String, onSave: @escaping (String) -> Void, onDismiss: @escaping () -> Void) {
        self.initialURL = initialURL
        self._serverURL = State(initialValue: initialURL)
        self.onSave = onSave
        self.onDismiss = onDismiss
    }
    
    public var body: some View {
        VStack(spacing: 16) {
            Text("OTA 直装清单服务")
                .font(.system(size: 17, weight: .bold))
                .foregroundColor(.primary)
                .padding(.top, 20)
            
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    TextField("https://ipa.gnoix.com/", text: $serverURL)
                        .font(.system(size: 13, design: .monospaced))
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                        .focused($isFieldFocused)
                    
                    if !serverURL.isEmpty {
                        Button(action: { serverURL = "" }) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                                .font(.system(size: 14))
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(UIColor.tertiarySystemGroupedBackground))
                .cornerRadius(10)
                
                HStack(spacing: 8) {
                    Button(action: {
                        serverURL = OTAInstallerService.defaultManifestServerURL
                    }) {
                        Text("Cloudflare 节点")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(serverURL == OTAInstallerService.defaultManifestServerURL ? .white : .primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(serverURL == OTAInstallerService.defaultManifestServerURL ? Color.accentColor : Color(UIColor.tertiarySystemGroupedBackground))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(PlainButtonStyle())
                    
                    Button(action: {
                        serverURL = OTAInstallerService.fallbackManifestServerURL
                    }) {
                        Text("palera1n 节点")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(serverURL == OTAInstallerService.fallbackManifestServerURL ? .white : .primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(serverURL == OTAInstallerService.fallbackManifestServerURL ? Color.accentColor : Color(UIColor.tertiarySystemGroupedBackground))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(PlainButtonStyle())
                    
                    Spacer()
                }
            }
            .padding(.horizontal, 16)
            
            HStack(spacing: 10) {
                Button(action: onDismiss) {
                    Text("取消")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color(UIColor.tertiarySystemGroupedBackground))
                        .cornerRadius(10)
                }
                
                Button(action: {
                    let finalURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    onSave(finalURL.isEmpty ? OTAInstallerService.defaultManifestServerURL : finalURL)
                    onDismiss()
                }) {
                    Text("保存")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color.accentColor)
                        .cornerRadius(10)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                isFieldFocused = true
            }
        }
    }
}

// MARK: - 通用键值显示小组件

private struct DetailRow: View {
    let label: String
    let value: String
    var valueColor: Color = .primary
    
    var body: some View {
        HStack(alignment: .center) {
            Text(label)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundColor(valueColor)
                .lineLimit(1)
        }
    }
}

// MARK: - 5. LiveContainer 免 JIT 开发者证书导出授权卡片

public struct ExportCertificateCard: View {
    let callbackTemplate: String
    let appleID: String
    var onDismiss: () -> Void
    
    @State private var certOptions: [AutoSignManager.ExternalCertOption] = []
    @State private var selectedOptionID: String = ""
    @State private var isExporting: Bool = false
    @State private var statusMessage: String? = nil
    @State private var isError: Bool = false
    
    public init(callbackTemplate: String, appleID: String, onDismiss: @escaping () -> Void) {
        self.callbackTemplate = callbackTemplate
        self.appleID = appleID
        self.onDismiss = onDismiss
    }
    
    private var isDirectSyncMode: Bool {
        callbackTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    
    private var selectedOption: AutoSignManager.ExternalCertOption? {
        certOptions.first(where: { $0.id == selectedOptionID }) ?? certOptions.first
    }
    
    public var body: some View {
        VStack(spacing: 14) {
            Text(isDirectSyncMode ? "同步证书至外部 LiveContainer" : "LiveContainer 证书授权")
                .font(.system(size: 17, weight: .bold))
                .foregroundColor(.primary)
                .padding(.top, 20)
            
            if certOptions.count > 1 {
                VStack(alignment: .leading, spacing: 6) {
                    Text("选择要同步的账号证书")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 2)
                    
                    ForEach(certOptions) { opt in
                        let isSelected = (selectedOption?.id == opt.id)
                        Button {
                            selectedOptionID = opt.id
                            statusMessage = nil
                            isError = false
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 16))
                                    .foregroundColor(isSelected ? .accentColor : .secondary)
                                
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(opt.title)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Text("Team: \(opt.teamID ?? "未知")")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }
                                
                                Spacer(minLength: 4)
                                
                                HStack(spacing: 4) {
                                    if opt.isLiveContainerOwner {
                                        certBadge("LC 签名账号", color: .indigo)
                                    }
                                    if opt.isHostTeam {
                                        certBadge("宿主", color: .purple)
                                    }
                                    certBadge(opt.hasLocalCache ? "已缓存" : "需拉取", color: opt.hasLocalCache ? .green : .orange)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 9)
                            .background(isSelected ? Color.accentColor.opacity(0.10) : Color(UIColor.tertiarySystemGroupedBackground))
                            .cornerRadius(10)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(isSelected ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isExporting)
                    }
                }
                .padding(.horizontal, 16)
            }
            
            VStack(spacing: 8) {
                DetailRow(label: "开发者账号", value: selectedOption?.title ?? (appleID.isEmpty ? "当前账号" : appleID))
                Divider().opacity(0.3)
                DetailRow(label: "团队 ID (Team)", value: selectedOption?.teamID ?? "待获取")
                Divider().opacity(0.3)
                DetailRow(label: "证书格式", value: "PKCS#12 (.p12)")
            }
            .padding(12)
            .background(Color(UIColor.tertiarySystemGroupedBackground))
            .cornerRadius(12)
            .padding(.horizontal, 16)
            
            if let msg = statusMessage {
                Text(msg)
                    .font(.system(size: 12))
                    .foregroundColor(isError ? .red : .green)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
            }
            
            HStack(spacing: 10) {
                Button(action: onDismiss) {
                    Text("取消")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color(UIColor.tertiarySystemGroupedBackground))
                        .cornerRadius(10)
                }
                
                Button(action: performExportAndCallback) {
                    HStack(spacing: 6) {
                        if isExporting {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                .scaleEffect(0.8)
                        }
                        Text(isExporting ? (isDirectSyncMode ? "同步中..." : "导出中...") : (isDirectSyncMode ? "同步证书" : "授权导出"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(Color.accentColor)
                    .cornerRadius(10)
                }
                .disabled(isExporting)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .onAppear {
            let options = AutoSignManager.shared.availableExternalCertOptions()
            self.certOptions = options
            let targetLower = appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !targetLower.isEmpty,
               let matched = options.first(where: {
                   if case .appleAccount(let email) = $0.source {
                       return email.lowercased() == targetLower
                   }
                   return $0.title.lowercased() == targetLower
               }) {
                self.selectedOptionID = matched.id
            } else {
                self.selectedOptionID = options.first?.id ?? ""
            }
        }
    }
    
    private func certBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(color.opacity(0.14))
            .clipShape(Capsule())
    }
    
    private func performExportAndCallback() {
        guard !isExporting else { return }
        let chosenOption = selectedOption
        isExporting = true
        statusMessage = (chosenOption?.hasLocalCache == false)
            ? "正在向 Apple 拉取所选账号证书..."
            : "正在按所选账号提取证书私钥..."
        isError = false
        
        Task {
            do {
                let resolved = try await AutoSignManager.shared.resolveP12ForExternalSync(option: chosenOption)
                let certBase64 = resolved.p12Data.base64EncodedString()
                let password = resolved.password
                
                var allowedChars = CharacterSet.urlQueryAllowed
                allowedChars.remove(charactersIn: ";/?:@&=+$, ")
                let encodedCert = certBase64.addingPercentEncoding(withAllowedCharacters: allowedChars) ?? certBase64
                let encodedPassword = password.addingPercentEncoding(withAllowedCharacters: allowedChars) ?? password
                
                if isDirectSyncMode {
                    await MainActor.run {
                        AutoSignManager.shared.syncJITLessCertIfHostTeam(
                            p12Data: resolved.p12Data,
                            password: password,
                            invalidateContainers: false
                        )
                    }
                    let lcURLString = "livecontainer://certificate?cert=\(encodedCert)&password=\(encodedPassword)"
                    guard let lcURL = URL(string: lcURLString) else {
                        await MainActor.run {
                            self.isExporting = false
                            self.isError = true
                            self.statusMessage = "LiveContainer 证书同步链接格式异常"
                        }
                        return
                    }
                    await MainActor.run {
                        self.statusMessage = "证书已就绪 (Team: \(resolved.teamID ?? "未知"))，正在跳转 LiveContainer..."
                        self.isError = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            UIApplication.shared.open(lcURL, options: [:]) { success in
                                self.isExporting = false
                                self.onDismiss()
                                if !success {
                                    AutoSignManager.shared.exportCertificateAndShare(
                                        option: chosenOption,
                                        preResolved: (resolved.p12Data, password, resolved.teamID)
                                    )
                                }
                            }
                        }
                    }
                    return
                }
                
                var targetURLString = callbackTemplate
                if targetURLString.contains("$(BASE64_CERT)") {
                    targetURLString = targetURLString.replacingOccurrences(of: "$(BASE64_CERT)", with: encodedCert)
                    targetURLString = targetURLString.replacingOccurrences(of: "$(PASSWORD)", with: encodedPassword)
                } else {
                    let separator = targetURLString.contains("?") ? "&" : "?"
                    targetURLString += "\(separator)p12=\(encodedCert)&password=\(encodedPassword)"
                }
                
                guard let callbackURL = URL(string: targetURLString) else {
                    await MainActor.run {
                        self.isExporting = false
                        self.isError = true
                        self.statusMessage = "生成回调 URL 格式异常"
                    }
                    return
                }
                
                await MainActor.run {
                    self.statusMessage = "证书已就绪 (Team: \(resolved.teamID ?? "未知"))，正在返回 LiveContainer..."
                    self.isError = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        UIApplication.shared.open(callbackURL, options: [:]) { success in
                            NSLog("[ExportCert] 回调 LiveContainer 结果: %d (Team: %@)", success, resolved.teamID ?? "未知")
                            self.isExporting = false
                            self.onDismiss()
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    self.isExporting = false
                    self.isError = true
                    self.statusMessage = "导出失败: \(error.localizedDescription)"
                }
            }
        }
    }
}

/// 全能签同款极客风签名终端控制台黑窗口卡片
public struct SigningConsoleCard: View {
    @ObservedObject var manager = AutoSignManager.shared
    public let appName: String
    public var onDismiss: () -> Void
    public var onInstallToSpringboard: (() -> Void)?
    public var onExportIPA: ((URL) -> Void)?
    
    public init(
        appName: String,
        onDismiss: @escaping () -> Void,
        onInstallToSpringboard: (() -> Void)? = nil,
        onExportIPA: ((URL) -> Void)? = nil
    ) {
        self.appName = appName
        self.onDismiss = onDismiss
        self.onInstallToSpringboard = onInstallToSpringboard
        self.onExportIPA = onExportIPA
    }
    
    public var body: some View {
        VStack(spacing: 0) {
            // 1. 仿 macOS Terminal 标题栏 (纯实色深黑灰，完全不透明)
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34)).frame(width: 10, height: 10)
                    Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18)).frame(width: 10, height: 10)
                    Circle().fill(Color(red: 0.15, green: 0.79, blue: 0.25)).frame(width: 10, height: 10)
                }
                
                Spacer()
                
                HStack(spacing: 5) {
                    Image(systemName: "terminal.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.green)
                    Text("控制台")
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                }
                
                Spacer()
                
                Button(action: {
                    manager.isProcessing = false
                    onDismiss()
                }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundColor(Color(white: 0.6))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Color(red: 0.11, green: 0.11, blue: 0.12))
            
            Divider().background(Color(white: 0.2))
            
            // 2. 当前应用与进度栏 (纯实色深黑背景，完全不透明)
            VStack(spacing: 8) {
                HStack {
                    HStack(spacing: 6) {
                        Image(systemName: "cube.box.fill")
                            .font(.system(size: 13))
                            .foregroundColor(.green)
                        Text(manager.currentSigningAppName.isEmpty ? appName : manager.currentSigningAppName)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                    }
                    
                    Spacer()
                    
                    if manager.isProcessing {
                        HStack(spacing: 4) {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .green))
                                .scaleEffect(0.65)
                            Text("\(Int(manager.progress * 100))%")
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .foregroundColor(.green)
                        }
                    } else if manager.signingCompletedSuccessfully {
                        Text("100% · 就绪")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(.green)
                    } else {
                        Text("已中断")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(.red)
                    }
                }
                
                ProgressView(value: manager.progress, total: 1.0)
                    .progressViewStyle(LinearProgressViewStyle(tint: manager.signingCompletedSuccessfully ? .green : .accentColor))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(red: 0.07, green: 0.07, blue: 0.08))
            
            Divider().background(Color(white: 0.18))
            
            // 3. 核心控制台黑窗口 (Terminal Body - 纯黑实色背景，完全不透明)
            VStack(alignment: .leading, spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 5) {
                            if manager.signingLogs.isEmpty {
                                HStack(spacing: 6) {
                                    Text(">")
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundColor(.green)
                                    Text("正在启动签名引擎与解析容器...")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.white.opacity(0.85))
                                }
                            } else {
                                ForEach(Array(manager.signingLogs.enumerated()), id: \.offset) { idx, log in
                                    HStack(alignment: .top, spacing: 5) {
                                        Text(">")
                                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                                            .foregroundColor(log.contains("✔") || log.contains("成功") ? .green : (log.contains("❌") ? .red : .teal))
                                        Text(log)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(log.contains("✔") || log.contains("成功") ? .green : (log.contains("❌") ? .red : .white))
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Color.clear.frame(height: 1).id("terminal_bottom")
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: manager.signingLogs.count) { _ in
                        withAnimation {
                            proxy.scrollTo("terminal_bottom", anchor: .bottom)
                        }
                    }
                }
            }
            .frame(height: 220)
            .background(Color.black)
            
            Divider().background(Color(white: 0.2))
            
            // 4. 底部操作区 (纯实色黑灰背景，完全不透明)
            VStack(spacing: 8) {
                if manager.isProcessing {
                    VStack(spacing: 8) {
                        HStack(spacing: 6) {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                .scaleEffect(0.7)
                            Text(manager.statusMessage)
                                .font(.system(size: 12))
                                .foregroundColor(Color(white: 0.8))
                                .lineLimit(1)
                        }
                        
                        Button(action: {
                            manager.isProcessing = false
                            onDismiss()
                        }) {
                            Text("取消任务")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundColor(Color(red: 1.0, green: 0.45, blue: 0.45))
                                .padding(.vertical, 5)
                                .padding(.horizontal, 18)
                                .background(Color(red: 0.22, green: 0.16, blue: 0.16))
                                .cornerRadius(8)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                } else if manager.signingCompletedSuccessfully {
                    // 签名成功操作组
                    let isLastSignCustomCert: Bool = {
                        if let app = manager.lastSignedApp {
                            return manager.signingRoute(for: app) == .customCertificate
                        }
                        return manager.hasCustomCertificate
                    }()
                    HStack(spacing: 10) {
                        if let url = manager.lastSignedPackageURL {
                            Button(action: {
                                onExportIPA?(url)
                            }) {
                                HStack(spacing: 6) {
                                    Image(systemName: "square.and.arrow.up.fill")
                                        .font(.system(size: 13, weight: .bold))
                                    Text("导出已签名 IPA")
                                        .font(.system(size: 13.5, weight: .bold))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(Color.accentColor)
                                .foregroundColor(.white)
                                .cornerRadius(10)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                        
                        Button(action: {
                            onInstallToSpringboard?()
                        }) {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.down.app.fill")
                                    .font(.system(size: 13, weight: .bold))
                                Text(isLastSignCustomCert ? "本地 OTA 直装" : "写入桌面")
                                    .font(.system(size: 13.5, weight: .bold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(Color.green)
                            .foregroundColor(.white)
                            .cornerRadius(10)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    
                    if isLastSignCustomCert {
                        Button(action: {
                            OTAInstallerService.shared.openSafariInstallPage()
                        }) {
                            HStack(spacing: 5) {
                                Image(systemName: "safari.fill")
                                    .font(.system(size: 12))
                                Text("若未弹出安装确认，点击在 Safari 中打开安装页")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundColor(Color.accentColor)
                            .padding(.top, 2)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    
                    Button(action: onDismiss) {
                        Text("完成并关闭控制台")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(Color(white: 0.65))
                            .padding(.vertical, 3)
                    }
                    .buttonStyle(PlainButtonStyle())
                } else {
                    // 签名失败
                    Button(action: onDismiss) {
                        Text("关闭控制台")
                            .font(.system(size: 13.5, weight: .bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(Color(red: 0.22, green: 0.22, blue: 0.24))
                            .foregroundColor(.white)
                            .cornerRadius(10)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Color(red: 0.11, green: 0.11, blue: 0.12))
        }
        .frame(width: min(UIScreen.main.bounds.width - 32, 380))
        .background(Color(red: 0.08, green: 0.08, blue: 0.09))
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.65), radius: 28, x: 0, y: 12)
    }
}


