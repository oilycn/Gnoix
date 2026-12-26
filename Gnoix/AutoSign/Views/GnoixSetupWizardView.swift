//
//  GnoixSetupWizardView.swift
//  Gnoix
//
//  SideStore 风格全屏分步引导与实时环境检测向导
//

import SwiftUI
import UIKit

public struct GnoixSetupWizardView: View {
    @Environment(\.presentationMode) private var presentationMode
    @Environment(\.scenePhase) private var scenePhase

    @ObservedObject private var autoSignManager = AutoSignManager.shared
    @ObservedObject private var loopbackVPN = LoopbackVPNManager.shared
    @ObservedObject private var builtInLoopback = BuiltInLoopbackVPNManager.shared

    private let isExternalBootstrapMode: Bool
    private let onFinish: (() -> Void)?

    @State private var currentStep: Int = 0
    @State private var showingAppleLoginSheet = false
    @State private var showingOnDevicePairing = false
    @State private var showingWireGuardShareSheet = false
    @State private var wireGuardShareURL: URL? = nil

    @State private var isCloningHost = false
    @State private var cloneSucceeded = false
    @State private var cloneErrorMessage: String? = nil

    @State private var toastMessage: String? = nil

    private let totalSteps = 5

    public init(
        isExternalBootstrapMode: Bool = false,
        onFinish: (() -> Void)? = nil
    ) {
        self.isExternalBootstrapMode = isExternalBootstrapMode
        self.onFinish = onFinish
    }

    private var isVPNReady: Bool {
        loopbackVPN.is10_7_LoopbackActive
    }

    private var isPairingReady: Bool {
        autoSignManager.pairingFile?.hasValidCredentials == true
    }

    private var isAppleIDReady: Bool {
        autoSignManager.isLoggedInApple && !autoSignManager.config.appleID.isEmpty
    }

    private var stepAccentColor: Color {
        switch currentStep {
        case 0:
            return isExternalBootstrapMode ? .orange : .blue
        case 1:
            return isVPNReady ? .green : .blue
        case 2:
            return isPairingReady ? .green : .teal
        case 3:
            return isAppleIDReady ? .green : .indigo
        default:
            if isExternalBootstrapMode {
                return cloneSucceeded ? .green : .orange
            }
            return .green
        }
    }

    public var body: some View {
        ZStack {
            // 全屏柔和背景与顶部环境光晕
            Color(UIColor.systemBackground)
                .ignoresSafeArea()

            RadialGradient(
                gradient: Gradient(colors: [
                    stepAccentColor.opacity(0.18),
                    stepAccentColor.opacity(0.04),
                    Color.clear
                ]),
                center: .top,
                startRadius: 20,
                endRadius: 420
            )
            .ignoresSafeArea()
            .animation(.easeInOut(duration: 0.35), value: currentStep)
            .animation(.easeInOut(duration: 0.35), value: stepAccentColor)

            VStack(spacing: 0) {
                topNavigationBar
                    .padding(.horizontal, 20)
                    .padding(.top, 12)

                Spacer(minLength: 24)

                Group {
                    switch currentStep {
                    case 0:
                        welcomeStepView
                    case 1:
                        vpnStepView
                    case 2:
                        pairingStepView
                    case 3:
                        appleIDStepView
                    default:
                        finalStepView
                    }
                }
                .id(currentStep)
                .transition(.asymmetric(
                    insertion: .move(edge: .trailing).combined(with: .opacity),
                    removal: .move(edge: .leading).combined(with: .opacity)
                ))

                Spacer(minLength: 24)
            }
            .padding(.bottom, 28)

            if let toast = toastMessage {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                        Text(toast)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.primary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial)
                    .clipShape(Capsule())
                    .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 4)
                    .padding(.bottom, 28)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onAppear {
            loopbackVPN.refreshStatus()
            builtInLoopback.refreshEligibility()
            builtInLoopback.refreshStatus()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                loopbackVPN.refreshStatus()
            }
        }
        .onReceive(Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()) { _ in
            if currentStep == 1 {
                loopbackVPN.refreshStatus()
            }
        }
        .sheet(isPresented: $showingAppleLoginSheet) {
            AppleLoginSheetView()
        }
        .sheet(isPresented: $showingOnDevicePairing) {
            OnDevicePairingSheetView { _ in
                if let persistError = autoSignManager.pairingPersistenceError {
                    showToast("配对已生效，持久化待重试：\(persistError)")
                } else {
                    showToast("配对文件已就绪")
                }
            }
        }
        .sheet(isPresented: $showingWireGuardShareSheet) {
            if let url = wireGuardShareURL {
                ShareSheetView(activityItems: [url])
            }
        }
    }

    // MARK: - 顶部栏（返回 / 进度点 / 跳过）

    private var topNavigationBar: some View {
        HStack {
            if currentStep > 0 && !isCloningHost {
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                        currentStep -= 1
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(width: 36, height: 36)
                        .background(Color(UIColor.secondarySystemBackground))
                        .clipShape(Circle())
                }
            } else {
                Color.clear.frame(width: 36, height: 36)
            }

            Spacer()

            HStack(spacing: 7) {
                ForEach(0..<totalSteps, id: \.self) { idx in
                    Capsule()
                        .fill(idx == currentStep ? stepAccentColor : Color.primary.opacity(0.15))
                        .frame(width: idx == currentStep ? 22 : 7, height: 7)
                        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: currentStep)
                }
            }

            Spacer()

            Button {
                completeAndDismiss()
            } label: {
                Text("跳过")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color(UIColor.secondarySystemBackground))
                    .clipShape(Capsule())
            }
            .disabled(isCloningHost)
            .opacity(isCloningHost ? 0.4 : 1.0)
        }
    }

    // MARK: - Step 0: 欢迎 / 证书检测

    private var welcomeStepView: some View {
        VStack(spacing: 28) {
            Spacer()

            heroIcon(
                systemName: isExternalBootstrapMode ? "person.badge.shield.checkmark.fill" : "sparkles",
                color: isExternalBootstrapMode ? .orange : .blue
            )

            VStack(spacing: 10) {
                Text(isExternalBootstrapMode ? "转为个人签名版" : "欢迎使用 Gnoix")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .multilineTextAlignment(.center)

                Text(isExternalBootstrapMode ? "检测到外部跳板证书，4 步安装独立个人版" : "只需几步，即可开启端内自签与多开")
                    .font(.system(size: 15.5))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }

            if isExternalBootstrapMode {
                statusPill(text: "外部 / 跳板证书", isReady: false, warningColor: .orange)
            }

            Spacer()

            primaryActionButton(
                title: "开始配置",
                color: isExternalBootstrapMode ? .orange : .blue
            ) {
                goToNextStep()
            }
        }
    }

    // MARK: - Step 1: 本地回环 VPN

    private var vpnStepView: some View {
        VStack(spacing: 26) {
            Spacer()

            heroIcon(
                systemName: "network.badge.shield.half.filled",
                color: isVPNReady ? .green : .blue
            )

            VStack(spacing: 10) {
                Text("本机通道")
                    .font(.system(size: 28, weight: .bold, design: .rounded))

                Text("Wi-Fi / 热点免 VPN 直连，或回环 VPN（Clash Mi / WireGuard / 内置回环）任一就绪即可")
                    .font(.system(size: 15.5))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }

            VStack(spacing: 6) {
                statusPill(
                    text: isVPNReady ? "本机通道已就绪" : "本机通道未就绪",
                    isReady: isVPNReady,
                    warningColor: .orange
                )

                Text(channelDetailText)
                    .font(.system(size: 12.5))
                    .foregroundColor(isVPNReady ? .green : .secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }

            Spacer()

            VStack(spacing: 12) {
                if isVPNReady {
                    primaryActionButton(title: "下一步", color: .blue) {
                        goToNextStep()
                    }
                } else {
                    if builtInLoopback.canEnable {
                        primaryActionButton(
                            title: builtInLoopback.isBusy
                                ? "正在处理内置回环..."
                                : (builtInLoopback.isEnabled ? "关闭内置回环 VPN" : "开启内置回环 VPN"),
                            color: .teal
                        ) {
                            Task {
                                await builtInLoopback.setEnabled(!builtInLoopback.isEnabled)
                                loopbackVPN.refreshStatus()
                            }
                        }

                        if let reason = builtInLoopback.disabledReason {
                            Text(reason)
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                        } else if let err = builtInLoopback.lastError, !err.isEmpty {
                            Text(err)
                                .font(.system(size: 12))
                                .foregroundColor(.orange)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                        }

                        Button {
                            openLocalDevVPN()
                        } label: {
                            Text("改用 LocalDevVPN / 系统 VPN")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(.blue)
                        }
                    } else {
                        primaryActionButton(title: "打开 LocalDevVPN", color: .blue) {
                            openLocalDevVPN()
                        }
                        Text("已支持 LocalDevVPN / WireGuard / 软路由 10.7.0.1 回环；开启后返回本页自动识别，也可连接 Wi‑Fi 或个人热点走免 VPN 直连。")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }

                    HStack(spacing: 16) {
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Text("系统设置")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundColor(.secondary)
                        }

                        Text("·")
                            .foregroundColor(.secondary.opacity(0.5))

                        Button {
                            if let url = LoopbackVPNManager.exportWireGuardConfigFile() {
                                wireGuardShareURL = url
                                showingWireGuardShareSheet = true
                            }
                        } label: {
                            Text("WireGuard 配置")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundColor(.secondary)
                        }

                        Text("·")
                            .foregroundColor(.secondary.opacity(0.5))

                        Button {
                            goToNextStep()
                        } label: {
                            Text("下一步")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundColor(.blue)
                        }
                    }
                }
            }
        }
    }

    private var channelDetailText: String {
        if isVPNReady {
            let name = loopbackVPN.activeVPNName.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty || name == "未连接" ? "已完成真实握手检测" : "当前通道：\(name)"
        }
        if builtInLoopback.canEnable {
            return "可开启内置回环，也可使用外部 LocalDevVPN / WireGuard"
        }
        return "当前安装包未启用内置回环，可使用 LocalDevVPN / WireGuard / 软路由"
    }

    // MARK: - Step 2: 设备配对文件

    private var pairingStepView: some View {
        VStack(spacing: 26) {
            Spacer()

            heroIcon(
                systemName: "cable.connector",
                color: isPairingReady ? .green : .teal
            )

            VStack(spacing: 10) {
                Text("导入配对文件")
                    .font(.system(size: 28, weight: .bold, design: .rounded))

                Text("GnoixPair 导出的 Lockdown 文件支持 Wi‑Fi/热点免 VPN 直连；iOS 27 免电脑配对生成 RemotePairing 凭证，两者同设备会自动合并互补")
                    .font(.system(size: 14.5))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }

            statusPill(
                text: isPairingReady ? "配对文件已就绪" : "尚未导入配对文件",
                isReady: isPairingReady,
                warningColor: .orange
            )

            Spacer()

            VStack(spacing: 12) {
                if isPairingReady {
                    primaryActionButton(title: "下一步", color: .blue) {
                        goToNextStep()
                    }

                    Button {
                        pickPairingFile()
                    } label: {
                        Text("重新选择配对文件")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                } else {
                    primaryActionButton(title: "选择配对文件", color: .teal) {
                        pickPairingFile()
                    }

                    Button {
                        showingOnDevicePairing = true
                    } label: {
                        Text("iOS 27+ 免电脑自建配对")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundColor(.teal)
                    }

                    Button {
                        UIApplication.shared.open(GnoixGitHubLinks.gnoixPairAndroidAPKURL)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "square.and.arrow.down")
                            Text("安卓 GnoixPair（OTG 连接 iPhone 生成 Lockdown 文件）")
                        }
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.blue)
                    }
                }
            }
        }
    }

    // MARK: - Step 3: 登录 Apple ID

    private var appleIDStepView: some View {
        VStack(spacing: 26) {
            Spacer()

            heroIcon(
                systemName: "person.crop.circle.badge.checkmark",
                color: isAppleIDReady ? .green : .indigo
            )

            VStack(spacing: 10) {
                Text("登录 Apple ID")
                    .font(.system(size: 28, weight: .bold, design: .rounded))

                Text("用于签发个人 7 天免费开发者证书")
                    .font(.system(size: 15.5))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }

            statusPill(
                text: isAppleIDReady ? "已登录 · \(autoSignManager.config.appleID)" : "未登录 Apple ID",
                isReady: isAppleIDReady,
                warningColor: .orange
            )

            Spacer()

            VStack(spacing: 12) {
                if isAppleIDReady {
                    primaryActionButton(title: "下一步", color: .blue) {
                        goToNextStep()
                    }

                    Button {
                        showingAppleLoginSheet = true
                    } label: {
                        Text("切换账号")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                } else {
                    primaryActionButton(title: "登录 Apple ID", color: .indigo) {
                        showingAppleLoginSheet = true
                    }
                }
            }
        }
    }

    // MARK: - Step 4: 安装独立个人版 / 完成

    private var finalStepView: some View {
        VStack(spacing: 26) {
            Spacer()

            if isExternalBootstrapMode {
                heroIcon(
                    systemName: cloneSucceeded ? "checkmark.seal.fill" : "arrow.down.app.fill",
                    color: cloneSucceeded ? .green : .orange
                )

                VStack(spacing: 10) {
                    Text(cloneSucceeded ? "个人版已安装" : "安装独立个人版")
                        .font(.system(size: 28, weight: .bold, design: .rounded))

                    Text(cloneSucceeded
                         ? "请返回桌面打开新版 Gnoix，旧版可直接删除"
                         : "将以独立标识安装正式版，不中断当前进程")
                        .font(.system(size: 15.5))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }

                if isCloningHost {
                    VStack(spacing: 10) {
                        ProgressView(value: autoSignManager.progress)
                            .progressViewStyle(.linear)
                            .tint(.orange)
                            .padding(.horizontal, 48)

                        Text(autoSignManager.statusMessage.isEmpty ? "正在签名并安装..." : autoSignManager.statusMessage)
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                } else if let err = cloneErrorMessage {
                    Text(err)
                        .font(.system(size: 12.5))
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 32)
                } else {
                    statusPill(
                        text: cloneSucceeded ? "独立个人版就绪" : "准备就绪，可立即安装",
                        isReady: cloneSucceeded,
                        warningColor: .orange
                    )
                }

                Spacer()

                if cloneSucceeded {
                    primaryActionButton(title: "完成", color: .green) {
                        completeAndDismiss()
                    }
                } else {
                    primaryActionButton(
                        title: isCloningHost ? "正在安装..." : "立即安装个人版",
                        color: .orange,
                        isDisabled: isCloningHost
                    ) {
                        startClonePersonalHost()
                    }
                }
            } else {
                heroIcon(systemName: "checkmark.seal.fill", color: .green)

                VStack(spacing: 10) {
                    Text("一切就绪")
                        .font(.system(size: 28, weight: .bold, design: .rounded))

                    Text("现在可以自由导入 IPA 与运行沙盒多开")
                        .font(.system(size: 15.5))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }

                statusPill(
                    text: (isVPNReady && isPairingReady && isAppleIDReady) ? "全部检查通过" : "已配置完成",
                    isReady: true,
                    warningColor: .green
                )

                Spacer()

                primaryActionButton(title: "开始使用 Gnoix", color: .green) {
                    completeAndDismiss()
                }
            }
        }
    }

    // MARK: - 视觉组件

    private func heroIcon(systemName: String, color: Color) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(color.opacity(0.14))
                .frame(width: 88, height: 88)
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(color.opacity(0.25), lineWidth: 1)
                )

            Image(systemName: systemName)
                .font(.system(size: 40, weight: .semibold))
                .foregroundColor(color)
        }
    }

    private func statusPill(text: String, isReady: Bool, warningColor: Color) -> some View {
        let dotColor = isReady ? Color.green : warningColor
        return HStack(spacing: 7) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
            Text(text)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(isReady ? .green : warningColor)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(dotColor.opacity(0.12))
        .clipShape(Capsule())
    }

    private func primaryActionButton(
        title: String,
        color: Color,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 16.5, weight: .bold))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(isDisabled ? color.opacity(0.55) : color)
                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
        .disabled(isDisabled)
        .padding(.horizontal, 28)
    }

    // MARK: - 交互逻辑

    private func openLocalDevVPN() {
        let appStoreURL = URL(string: "https://apps.apple.com/app/localdevvpn/id6740113175")
        if let schemeURL = URL(string: "localdevvpn://") {
            UIApplication.shared.open(schemeURL) { success in
                if !success, let appStoreURL {
                    UIApplication.shared.open(appStoreURL)
                }
            }
        } else if let appStoreURL {
            UIApplication.shared.open(appStoreURL)
        }
    }

    private func goToNextStep() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            if currentStep < totalSteps - 1 {
                currentStep += 1
            }
        }
    }

    private func pickPairingFile() {
        DocumentPickerHelper.pickPairingFile { pairing in
            if autoSignManager.savePairingFile(pairing) {
                showToast("配对文件导入成功")
            } else {
                showToast("配对已生效，持久化失败: \(autoSignManager.pairingPersistenceError ?? "Keychain 写入失败")")
            }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        } onError: { errMsg in
            showToast(errMsg)
        }
    }

    private func startClonePersonalHost() {
        guard !isCloningHost else { return }
        isCloningHost = true
        cloneErrorMessage = nil
        Task {
            let res = await autoSignManager.clonePersonalSignedHostApp()
            await MainActor.run {
                isCloningHost = false
                if res.success {
                    cloneSucceeded = true
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                } else {
                    cloneErrorMessage = res.message
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
            }
        }
    }

    private func completeAndDismiss() {
        if let onFinish {
            onFinish()
        } else {
            presentationMode.wrappedValue.dismiss()
        }
    }

    private func showToast(_ msg: String) {
        withAnimation {
            toastMessage = msg
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            withAnimation {
                if toastMessage == msg {
                    toastMessage = nil
                }
            }
        }
    }
}
