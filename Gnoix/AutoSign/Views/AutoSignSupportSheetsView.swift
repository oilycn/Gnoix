import SwiftUI

/// 增强版 Apple ID 双重认证输入弹窗 (支持自动提交、导航栏确认、键盘工具栏及轻点收起)
struct TwoFactorSheetView: View {
    @ObservedObject var manager: AutoSignManager
    @FocusState private var isFocused: Bool
    
    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer().frame(height: 24)
                
                Text("输入 6 位验证码")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.secondary)
                
                TextField("000000", text: $manager.twoFactorCode)
                    .focused($isFocused)
                    .font(.system(size: 34, weight: .bold, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .keyboardType(.numberPad)
                    .padding(.vertical, 16)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(14)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
                    )
                    .padding(.horizontal, 36)
                
                VStack(spacing: 5) {
                    if manager.statusMessage.contains("过期") || manager.statusMessage.contains("失效") || manager.statusMessage.contains("不正确") || manager.statusMessage.contains("重新获取") || manager.statusMessage.contains("短信发送失败") {
                        Text(manager.statusMessage)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(.orange)
                            .multilineTextAlignment(.center)
                            .padding(8)
                            .background(Color.orange.opacity(0.12))
                            .cornerRadius(8)
                            .padding(.horizontal, 20)
                    }
                    Text("💡 请留意屏幕弹出的官方「Apple ID 登录请求」6 位验证码")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.accentColor)
                    Text("若当前设备未直接弹窗，请查看您的其他受信任设备 (iPad/Mac/Apple Watch)")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 28)
                    .onChange(of: manager.twoFactorCode) { newValue in
                        let filtered = newValue.filter { $0.isNumber }
                        if filtered.count > 6 {
                            manager.twoFactorCode = String(filtered.prefix(6))
                        } else if filtered != newValue {
                            manager.twoFactorCode = filtered
                        }
                        if filtered.count == 6 && !manager.isProcessing {
                            submitCode()
                        }
                    }
                
                HStack(spacing: 10) {
                    Button {
                        manager.resendTrustedDeviceTwoFactor()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "iphone.radiowaves.left.and.right")
                            Text("设备弹窗")
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(manager.twoFactorMethod == "trusteddevice" ? Color.accentColor.opacity(0.16) : Color(UIColor.secondarySystemGroupedBackground))
                        .foregroundColor(manager.twoFactorMethod == "trusteddevice" ? .accentColor : .secondary)
                        .cornerRadius(9)
                    }
                    .disabled(manager.isSendingTwoFactorCode || manager.isProcessing || !manager.twoFactorSMSAllowsTrustedDevice)

                    if manager.twoFactorTrustedPhones.count > 1 {
                        Menu {
                            ForEach(manager.twoFactorTrustedPhones, id: \.id) { phone in
                                Button(phone.display) {
                                    manager.requestTwoFactorSMS(phoneID: phone.id)
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "message.fill")
                                Text(manager.isSendingTwoFactorCode ? "发送中..." : "短信验证")
                            }
                            .font(.system(size: 12.5, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(manager.twoFactorMethod == "sms" ? Color.accentColor.opacity(0.16) : Color(UIColor.secondarySystemGroupedBackground))
                            .foregroundColor(manager.twoFactorMethod == "sms" ? .accentColor : .secondary)
                            .cornerRadius(9)
                        }
                        .disabled(manager.isSendingTwoFactorCode || manager.isProcessing)
                    } else {
                        Button {
                            manager.requestTwoFactorSMS()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "message.fill")
                                Text(manager.isSendingTwoFactorCode ? "发送中..." : (manager.twoFactorMethod == "sms" ? "重发短信" : "改用短信验证"))
                            }
                            .font(.system(size: 12.5, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(manager.twoFactorMethod == "sms" ? Color.accentColor.opacity(0.16) : Color(UIColor.secondarySystemGroupedBackground))
                            .foregroundColor(manager.twoFactorMethod == "sms" ? .accentColor : .secondary)
                            .cornerRadius(9)
                        }
                        .disabled(manager.isSendingTwoFactorCode || manager.isProcessing)
                    }
                }

                Spacer()
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("双重认证")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        isFocused = false
                        manager.cancelTwoFactor()
                    }
                }
                
                ToolbarItem(placement: .confirmationAction) {
                    if manager.isProcessing {
                        ProgressView().scaleEffect(0.8)
                    } else {
                        Button("确定") {
                            submitCode()
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .disabled(manager.twoFactorCode.count < 6)
                    }
                }
            }
        }
        .onAppear {
            manager.loadTwoFactorTrustedPhones()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                isFocused = true
            }
        }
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
        if manager.twoFactorSMSAttemptsRemaining > 0 {
            ForEach(manager.twoFactorTrustedPhones, id: \.id) { phone in
                Button("重试 \(phone.display)") {
                    manager.retryTwoFactorSMSAfterRecovery(phoneID: phone.id)
                }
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
    
    private func submitCode() {
        guard manager.twoFactorCode.count >= 6, !manager.isProcessing else { return }
        isFocused = false
        manager.submitTwoFactorCode()
    }
}

/// 通道体检与诊断 ViewModel
@MainActor
final class HealthCheckViewModel: ObservableObject {
    @Published var isTesting: Bool = false
    @Published var vpnStatusText: String = "未检测"
    @Published var vpnHintText: String = ""
    @Published var vpnSuccess: Bool = false
    /// 是否完成过真实 TCP 握手（网卡存在但握手失败时为 false）
    @Published var vpnVerified: Bool = false
    /// 命中的通道类型（决定指示点颜色与文案），nil 表示尚未检测
    @Published var probeKind: LoopbackVPNManager.ChannelKind? = nil
    /// RemotePairing-only 配对但缺少本地回环 VPN：用橙色提示需补齐回环
    @Published var needsLoopback: Bool = false
    @Published var recentLogs: String = ""
    
    func runCheck() {
        guard !isTesting else { return }
        // ⚠️ 安装/续签与「断网卡点通道」进行期间禁止探测：并发 TCP 会抢占 62078/49152，
        // 把断网瞬间那一次性的握手窗口挤掉。
        if AutoSignManager.shared.isProcessing {
            self.probeKind = nil
            self.needsLoopback = false
            self.vpnSuccess = false
            self.vpnVerified = false
            self.vpnStatusText = "安装/续签进行中，已暂停通道探测"
            self.vpnHintText = "请在当前任务结束后再检测，避免打断断网卡点握手。"
            return
        }
        isTesting = true
        needsLoopback = false
        vpnStatusText = "正在检测本地与局域网通道..."
        vpnHintText = ""
        recentLogs = "当前已切换为纯开源 IDevice.framework 原生通道，详细通信日志请前往「设置 → 系统日志」查看。"

        let pairingSnapshot = AutoSignManager.shared.pairingFile
        let pairingRejected = AutoSignManager.shared.pairingCredentialRejected
        
        DispatchQueue.global(qos: .userInitiated).async {
            // 用户主动触发，才允许发起真实 TCP 探测（含本机 IP 自连候选）
            let probe = LoopbackVPNManager.shared.probeChannel(includeSelfCandidates: true)
            // 按当前配对文件协议做通道判定：RemotePairing-only 不把免 VPN 62078 直连算作就绪
            let assessment = LoopbackVPNManager.shared.assessInstallChannel(for: pairingSnapshot)
            // 检测到回环接口但端口未通时，额外做一次带失败原因的 62078 诊断（不增加正常路径开销）
            let needsLoopbackDiagnostic = (assessment.loopbackDetected && !assessment.ready)
                || (probe.kind == .loopbackVPN && !probe.verified)
            let loopbackDiag: LoopbackVPNManager.HostPortProbeDiagnostic? = needsLoopbackDiagnostic
                ? LoopbackVPNManager.probeHostPortDiagnostic(host: "10.7.0.1", port: 62078, timeoutSeconds: 0.6)
                : nil
            let interfaceSummary = LoopbackVPNManager.shared.activeLoopbackInterfaceSummary() ?? "utun (10.7.*)"
            let wifiActive = NetworkInterface.isWiFiActive()
            let pairingModeDescription: String = {
                guard let pairing = pairingSnapshot, pairing.hasValidCredentials else { return "未导入有效配对文件" }
                if pairing.hasLockdownCredentials && pairing.hasRemotePairingCredentials {
                    return "双协议（Lockdown + RemotePairing）"
                }
                if pairing.hasLockdownCredentials { return "Lockdown" }
                if pairing.hasRemotePairingCredentials { return "RemotePairing" }
                return "未导入有效配对文件"
            }()
            let isDualPairing = pairingSnapshot?.hasLockdownCredentials == true
                && pairingSnapshot?.hasRemotePairingCredentials == true
            let diagSuffix = loopbackDiag.map { "（\($0.reason)）" } ?? ""
            let loopbackFailureTitle: String = {
                let reason = loopbackDiag?.reason ?? ""
                if reason.contains("连接被拒绝") { return "回环未打通：10.7.0.1 连接被拒绝" }
                if reason.contains("超时") { return "回环未打通：10.7.0.1 握手超时" }
                if reason.contains("无路由") { return "回环未打通：10.7.0.1 无路由" }
                if reason.contains("操作不允许") { return "回环未打通：10.7.0.1 访问被拒绝" }
                return "回环未打通：10.7.0.1 未响应"
            }()
            let localDevVPNTip: String = wifiActive
                ? "请打开 LocalDevVPN → 设置，将 Device IP 设为 10.7.0.0/24（不要填成本机 Tunnel IP 10.7.1.1/32），保存后断开再重连；并确认系统当前 VPN 确实是 LocalDevVPN，而非其它代理。"
                : "iOS 在蜂窝数据开启时会拒绝 LocalDevVPN 的回环新连接；请连接 Wi‑Fi/热点后重测，或保持 LocalDevVPN 连接并在控制中心临时关闭蜂窝数据后再重测（LocalDevVPN 在断网瞬间仍可用）。"
            let loopbackFailureHint: String = {
                let head = "配对：\(pairingModeDescription)。检测到回环接口 \(interfaceSummary)（LocalDevVPN 隧道已建立），但 10.7.0.1:62078 不可用\(diagSuffix)。"
                if wifiActive {
                    return "\(head)\n当前已连接 Wi‑Fi/热点：\(localDevVPNTip)\n并确认「设置 → 隐私与安全性 → 本地网络」中 Gnoix 已开启。"
                }
                let dualNote = isDualPairing
                    ? "双协议任一通道都需要可用网络：Wi‑Fi/热点下 Lockdown 可走免 VPN 直连；纯蜂窝/5G 下只能走 10.7.0.1 回环。"
                    : "纯蜂窝/5G 下只能走 10.7.0.1 回环。"
                return "\(head)\n当前为蜂窝网络且未连接 Wi‑Fi/热点。\(dualNote)\(localDevVPNTip)\n若关闭蜂窝后仍不稳定，再把 LocalDevVPN 的 Device IP 改为 10.7.0.0/24 保存并重连；同时确认「本地网络」中 Gnoix 已开启。"
            }()

            DispatchQueue.main.async {
                self.isTesting = false
                LoopbackVPNManager.shared.recordProbeResult(probe)
                LoopbackVPNManager.shared.applyPairingShield(
                    assessment: assessment,
                    pairing: pairingSnapshot,
                    rejected: pairingRejected
                )
                let pairingNote: String = {
                    if pairingSnapshot == nil {
                        return " 尚未导入配对文件，导入后即可使用该通道。"
                    }
                    return " 当前配对文件缺少有效密钥材料，请重新导入。"
                }()
                if let pairing = pairingSnapshot, pairing.hasValidCredentials {
                    if pairingRejected {
                        self.probeKind = .none
                        self.needsLoopback = false
                        self.vpnSuccess = false
                        self.vpnVerified = false
                        self.vpnStatusText = "配对凭证已失效"
                        self.vpnHintText = "请重新导入或重新配对当前设备的配对文件。"
                    } else if assessment.ready {
                        let isDirect = assessment.label.contains("免 VPN")
                        self.probeKind = isDirect ? .directMapped : .loopbackVPN
                        self.needsLoopback = false
                        self.vpnSuccess = true
                        self.vpnVerified = true
                        if assessment.isCellularGlitch {
                            self.probeKind = .loopbackVPN
                            self.needsLoopback = false
                            self.vpnSuccess = true
                            self.vpnVerified = true
                            self.vpnStatusText = "回环 VPN 已就绪（5G 断网卡点）"
                            self.vpnHintText = "已检测到回环接口 \(interfaceSummary)。当前为纯蜂窝网络，安装或续签时会自动引导临时关闭蜂窝完成握手；后台自动续签请使用快捷指令「免 Wi‑Fi 两段续签」（也可连 Wi‑Fi 或开热点直通）。"
                        } else if isDirect {
                            self.vpnStatusText = "免 VPN 直连已就绪"
                            self.vpnHintText = assessment.loopbackVerified
                                ? "Lockdown 62078 直连与 10.7.0.1 回环 VPN 均已握手，当前优先走免 VPN 直连。"
                                : "Lockdown 62078 通道已通过真实握手。"
                        } else if pairing.hasRemotePairingCredentials && !pairing.hasLockdownCredentials {
                            self.vpnStatusText = "回环 VPN 已就绪"
                            self.vpnHintText = assessment.label.contains("RSD")
                                ? "RemotePairing RSD 已通过 10.7.0.1 回环握手。"
                                : "10.7.0.1 回环通道已握手，安装时将自动匹配 RemotePairing 端口。"
                        } else {
                            self.vpnStatusText = "回环 VPN 已就绪"
                            self.vpnHintText = "本机通道已通过 10.7.0.1 回环握手。"
                        }
                    } else {
                        let remoteOnly = pairing.hasRemotePairingCredentials && !pairing.hasLockdownCredentials
                        let loopbackDetected = assessment.loopbackDetected
                        self.needsLoopback = remoteOnly && !loopbackDetected
                        self.vpnSuccess = false
                        self.vpnVerified = probe.verified
                        if loopbackDetected {
                            // 已建起回环接口但 10.7.0.1 握手未通：区分失败原因与双协议前提
                            self.probeKind = .loopbackVPN
                            self.vpnStatusText = remoteOnly
                                ? "RemotePairing 未就绪：\(loopbackFailureTitle)"
                                : loopbackFailureTitle
                            self.vpnHintText = loopbackFailureHint
                        } else if remoteOnly {
                            self.probeKind = .none
                            self.vpnStatusText = "需要本地回环 VPN"
                            self.vpnHintText = "RemotePairing 模式必须开启本地回环 VPN；或导入 GnoixPair Lockdown 配对文件自动合并后走 Wi‑Fi 免 VPN 直连。"
                        } else {
                            self.probeKind = probe.kind == .none ? nil : probe.kind
                            self.vpnStatusText = "通道未就绪"
                            self.vpnHintText = "连接 Wi‑Fi/热点可免 VPN 直连；纯蜂窝请开启本地回环 VPN。"
                        }
                    }
                } else {
                    // 本机通道体检应如实展示 VPN/直连探测结果，不能因为尚未导入配对文件就忽略探测结果
                    self.needsLoopback = false
                    self.vpnVerified = probe.verified
                    switch probe.kind {
                    case .directMapped:
                        self.probeKind = .directMapped
                        self.vpnSuccess = probe.verified
                        self.vpnStatusText = "免 VPN 直连已就绪"
                        self.vpnHintText = "Lockdown 62078 通道已通过真实握手。" + pairingNote
                    case .loopbackVPN, .routerReflect:
                        self.probeKind = .loopbackVPN
                        if probe.verified {
                            self.vpnSuccess = true
                            self.vpnVerified = true
                            self.vpnStatusText = "回环 VPN 已就绪"
                            let addr = probe.utunAddress ?? probe.endpoint
                            self.vpnHintText = "已通过 10.7.0.1 回环握手（\(addr)）。" + pairingNote
                        } else if assessment.isCellularGlitch {
                            self.vpnSuccess = true
                            self.vpnVerified = true
                            self.vpnStatusText = "回环 VPN 已就绪（5G 断网卡点）"
                            self.vpnHintText = "已检测到回环接口 \(interfaceSummary)。当前为纯蜂窝网络，安装或续签时会自动引导临时关闭蜂窝完成握手；后台自动续签请使用快捷指令「免 Wi‑Fi 两段续签」。" + pairingNote
                        } else if probe.utunAddress?.hasPrefix("10.7.") == true {
                            self.vpnSuccess = false
                            self.vpnStatusText = "\(loopbackFailureTitle)（回环接口已建立）"
                            self.vpnHintText = loopbackFailureHint + pairingNote
                        } else {
                            self.vpnSuccess = false
                            self.vpnStatusText = "VPN 接口未打通 10.7.0.1 回环"
                            let addrInfo = probe.utunAddress.map { "（\($0)）" } ?? ""
                            self.vpnHintText = "检测到非 10.7.* 的代理/VPN 接口\(addrInfo)，未放行 10.7.0.1 回环。请切换至 LocalDevVPN / WireGuard / 内置回环，或在当前代理配置中放行 10.7.0.1。" + pairingNote
                        }
                    case .selfLAN, .selfLoopback:
                        self.probeKind = probe.kind
                        self.vpnSuccess = probe.verified
                        self.vpnStatusText = probe.verified ? "检测到本机自连通道" : "本机自连通道未握手"
                        self.vpnHintText = "当前为非标准通道，iOS 升级后可能失效，建议使用 10.7.0.1 回环 VPN。" + pairingNote
                    case .none:
                        self.probeKind = nil
                        self.vpnSuccess = false
                        self.vpnStatusText = "未检测到可用通道"
                        self.vpnHintText = "连接 Wi‑Fi/热点可免 VPN 直连；纯蜂窝请开启 10.7.0.1 回环 VPN（Clash Mi / WireGuard / 内置回环）。" + pairingNote
                    }
                }
            }
        }
    }
    
    /// 状态文案必须如实反映探测结果，禁止在失败时回落成"已就绪"
    private static func statusText(for probe: LoopbackVPNManager.ChannelProbe) -> String {
        switch probe.kind {
        case .directMapped:
            return "免 VPN 直连就绪 · \(probe.endpoint)"
        case .none:
            return "未就绪：10.7.0.1 不可达，且无本机自连"
        case .loopbackVPN, .routerReflect, .selfLAN, .selfLoopback:
            return probe.verified
                ? "握手成功 · \(probe.endpoint)"
                : "接口存在但未握手 · \(probe.endpoint)"
        }
    }
    
    private static func hintText(for probe: LoopbackVPNManager.ChannelProbe) -> String {
        if probe.kind == .directMapped {
            return "已自动启用免 VPN 本机直连，无需开启回环 VPN。"
        }
        if probe.kind == .none {
            return "连 Wi-Fi 或蜂窝下开个人热点即可免 VPN 直连；纯蜂窝不开热点时请开启 10.7.0.1 回环 VPN。"
        }
        if !probe.verified {
            return "回环 VPN 接口已建立，但 10.7.0.1 未响应：请断开重连 VPN，或确认代理软件放行 10.7.0.1。"
        }
        switch probe.kind {
        case .selfLAN, .selfLoopback:
            return "当前走的是非标准通道，iOS 升级后可能失效；建议同时保留回环通道兜底。"
        default:
            return ""
        }
    }
}

/// 通道体检与诊断弹窗
struct HealthCheckSheetView: View {
    @Environment(\.presentationMode) var presentationMode
    @ObservedObject var manager = AutoSignManager.shared
    @ObservedObject private var ddiManager = GnoixDeveloperDiskImageManager.shared
    @ObservedObject private var network = CellularNetworkChecker.shared
    @StateObject private var viewModel = HealthCheckViewModel()

    private var statusColor: Color {
        if viewModel.isTesting { return .accentColor }
        if viewModel.needsLoopback { return .orange }
        if viewModel.probeKind == nil && !viewModel.vpnSuccess { return .secondary }
        return viewModel.vpnSuccess ? .green : .red
    }

    private var statusIconName: String {
        if viewModel.isTesting { return "arrow.triangle.2.circlepath" }
        if viewModel.needsLoopback { return "exclamationmark.triangle.fill" }
        if viewModel.vpnSuccess { return "checkmark.circle.fill" }
        if viewModel.probeKind == nil { return "circle.dashed" }
        return "xmark.circle.fill"
    }

    private var statusBadgeText: String {
        if viewModel.isTesting { return "检测中" }
        if viewModel.needsLoopback { return "需回环 VPN" }
        if viewModel.vpnSuccess { return "已就绪" }
        if viewModel.probeKind == nil { return "待检测" }
        return "未就绪"
    }

    private var pairingMode: LoopbackVPNManager.PairingChannelMode {
        LoopbackVPNManager.pairingChannelMode(manager.pairingFile)
    }

    private var pairingModeTitle: String {
        if manager.pairingCredentialRejected { return "已失效" }
        switch pairingMode {
        case .dual: return "双协议"
        case .lockdownOnly: return "Lockdown"
        case .remoteOnly: return "RemotePairing"
        case .none: return "未导入"
        }
    }

    private var pairingModeColor: Color {
        if manager.pairingCredentialRejected { return .red }
        switch pairingMode {
        case .dual: return .purple
        case .lockdownOnly: return .blue
        case .remoteOnly: return .teal
        case .none: return .orange
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    channelHeroCard
                    pairingCard
                    environmentCard
                    rulesCard
                    Text("通信诊断日志可在「设置 → 系统日志」查看")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .padding(.top, 2)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("本机通道")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        presentationMode.wrappedValue.dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
            .onAppear {
                viewModel.runCheck()
            }
        }
    }

    // MARK: - 当前通道

    private var channelHeroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(statusColor.opacity(0.14))
                        .frame(width: 44, height: 44)
                    Image(systemName: statusIconName)
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundColor(statusColor)
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text("当前通道")
                            .font(.system(size: 16, weight: .semibold))
                        Text(statusBadgeText)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(statusColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(statusColor.opacity(0.12))
                            .clipShape(Capsule())
                    }
                    Text(viewModel.vpnStatusText)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(viewModel.vpnSuccess ? .primary : statusColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            if !viewModel.vpnHintText.isEmpty {
                Text(viewModel.vpnHintText)
                    .font(.system(size: 12.5))
                    .foregroundColor(.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(UIColor.tertiarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            Button {
                viewModel.runCheck()
            } label: {
                HStack(spacing: 6) {
                    if viewModel.isTesting {
                        ProgressView()
                            .scaleEffect(0.75)
                            .tint(.white)
                        Text("检测中…")
                    } else {
                        Image(systemName: "arrow.clockwise")
                        Text("重新检测")
                    }
                }
                .font(.system(size: 13.5, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background(Color.accentColor.opacity(viewModel.isTesting ? 0.55 : 1))
                .foregroundColor(.white)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
            .disabled(viewModel.isTesting)
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 配对凭证

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("配对凭证", systemImage: "key.fill")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(.primary)
                Spacer()
                Text(pairingModeTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(pairingModeColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(pairingModeColor.opacity(0.12))
                    .clipShape(Capsule())
            }

            if let pairing = manager.pairingFile {
                Text(pairing.udid)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(UIColor.tertiarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                Text(pairing.channelSupportSummary)
                    .font(.system(size: 12.5))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if manager.pairingCredentialRejected {
                    Label("凭证已失效，请重新导入或重新配对", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(.red)
                }
            } else {
                Text("未导入配对文件")
                    .font(.system(size: 13))
                    .foregroundColor(.orange)
            }
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 设备环境

    private var environmentCard: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.blue.opacity(0.12))
                        .frame(width: 34, height: 34)
                    Image(systemName: network.isWiFi ? "wifi" : "antenna.radiowaves.left.and.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.blue)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("网络环境")
                        .font(.system(size: 14, weight: .medium))
                    Text(network.isWiFi ? "Wi‑Fi 局域网" : (network.isCellularOnly ? "蜂窝网络" : "网络已连接"))
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().padding(.leading, 60)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill((ddiManager.isMounted ? Color.green : (ddiManager.isFailed ? Color.red : Color.purple)).opacity(0.12))
                            .frame(width: 34, height: 34)
                        Image(systemName: "memorychip.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(ddiManager.isMounted ? .green : (ddiManager.isFailed ? .red : .purple))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("JIT 开发者镜像")
                            .font(.system(size: 14, weight: .medium))
                        Text(ddiManager.statusText)
                            .font(.system(size: 12))
                            .foregroundColor(ddiManager.isMounted ? .green : (ddiManager.isFailed ? .orange : .secondary))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if ddiManager.isBusy {
                        ProgressView().scaleEffect(0.8)
                    } else if ddiManager.isMounted {
                        Button("重检") {
                            Task { _ = await ddiManager.refreshStatus() }
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color(UIColor.tertiarySystemFill))
                        .foregroundColor(.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    } else {
                        Button("挂载") {
                            Task {
                                do { try await ddiManager.ensureMounted(force: true) } catch {}
                            }
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.purple.opacity(0.12))
                        .foregroundColor(.purple)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                if ddiManager.isBusy {
                    ProgressView(value: ddiManager.progress)
                        .progressViewStyle(.linear)
                        .tint(.purple)
                } else if !ddiManager.isMounted, !ddiManager.hintText.isEmpty {
                    Text(ddiManager.hintText)
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 46)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 通道规则

    private var rulesCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("通道规则")
                .font(.system(size: 14.5, weight: .semibold))

            ruleRow(icon: "bolt.fill", color: .blue, text: "Lockdown：Wi‑Fi/热点免 VPN 直连，回环可兜底")
            ruleRow(icon: "infinity", color: .teal, text: "RemotePairing：需本地回环 VPN（5G 下支持断网卡点）")
            ruleRow(icon: "square.stack.3d.up.fill", color: .purple, text: "双协议：任一可用通道即可")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func ruleRow(icon: String, color: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(color)
                .frame(width: 18, height: 18)
                .background(color.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            Text(text)
                .font(.system(size: 12.5))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 独立 OTA 无线直装设置与根证书管理面板 (供自签页面快捷图标弹出)
struct OTASettingsSheetView: View {
    @Environment(\.presentationMode) var presentationMode
    @ObservedObject var otaService = OTAInstallerService.shared
    @State private var inputServerURL: String = ""
    @State private var isTestingServer: Bool = false
    @State private var testResult: (success: Bool, latency: Int, message: String)? = nil
    @State private var showShareSheet: Bool = false
    @State private var shareURL: URL? = nil
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // 1. 服务状态指示卡片
                    VStack(alignment: .leading, spacing: 10) {
                        Text("本地直装服务状态")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.secondary)
                            .padding(.leading, 4)
                        
                        VStack(spacing: 0) {
                            HStack {
                                Circle()
                                    .fill(otaService.isServerRunning ? Color.green : Color.red)
                                    .frame(width: 8, height: 8)
                                Text("HTTP 核心直装传输")
                                    .font(.system(size: 14.5))
                                Spacer()
                                Text("端口 \(otaService.activeHttpPort)")
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            
                            Divider().padding(.horizontal, 16)
                            
                            HStack {
                                Circle()
                                    .fill(otaService.isServerRunning ? Color.green : Color.red)
                                    .frame(width: 8, height: 8)
                                Text("下发主机地址")
                                    .font(.system(size: 14.5))
                                Spacer()
                                Text(otaService.getPreferredHost())
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            
                            if let lanIP = otaService.getPrimaryLANIP(), !lanIP.isEmpty {
                                Divider().padding(.horizontal, 16)
                                
                                Toggle(isOn: $otaService.preferLANIP) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("优先局域网 IP 直连")
                                            .font(.system(size: 14))
                                        Text("当前 Wi-Fi: \(lanIP)，可穿透小火箭/VPN 回环拦截")
                                            .font(.system(size: 11.5))
                                            .foregroundColor(.secondary)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                            }
                            
                            Divider().padding(.horizontal, 16)
                            
                            Button(action: {
                                otaService.ensureServersRunning()
                            }) {
                                HStack {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 13))
                                    Text("重新启动本地直装监听器")
                                        .font(.system(size: 14, weight: .medium))
                                    Spacer()
                                }
                                .foregroundColor(.accentColor)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                            }
                        }
                        .background(Color(UIColor.secondarySystemGroupedBackground))
                        .cornerRadius(14)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(Color.primary.opacity(0.04), lineWidth: 0.5)
                        )
                    }
                    
                    // 2. OTA 清单分发服务器
                    VStack(alignment: .leading, spacing: 10) {
                        Text("OTA 清单服务 (Manifest Server)")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.secondary)
                            .padding(.leading, 4)
                        
                        VStack(spacing: 12) {
                            TextField("https://ipa.gnoix.com/", text: $inputServerURL)
                                .font(.system(size: 13, design: .monospaced))
                                .autocapitalization(.none)
                                .disableAutocorrection(true)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .background(Color(UIColor.tertiarySystemGroupedBackground))
                                .cornerRadius(10)
                            
                            HStack(spacing: 8) {
                                ForEach([
                                    ("官方节点", OTAInstallerService.defaultManifestServerURL),
                                    ("备用节点", OTAInstallerService.fallbackManifestServerURL)
                                ], id: \.1) { item in
                                    Button(action: {
                                        inputServerURL = item.1
                                        otaService.manifestServerURL = item.1
                                    }) {
                                        Text(item.0)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundColor(inputServerURL == item.1 ? .white : .primary)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 6)
                                            .background(inputServerURL == item.1 ? Color.accentColor : Color(UIColor.tertiarySystemGroupedBackground))
                                            .clipShape(Capsule())
                                    }
                                    .buttonStyle(PlainButtonStyle())
                                }
                                Spacer()
                            }
                            
                            Divider()
                            
                            HStack {
                                Button(action: {
                                    guard !isTestingServer else { return }
                                    isTestingServer = true
                                    let target = inputServerURL.isEmpty ? otaService.manifestServerURL : inputServerURL
                                    otaService.manifestServerURL = target
                                    Task {
                                        let result = await otaService.testManifestServer(urlString: target)
                                        await MainActor.run {
                                            isTestingServer = false
                                            testResult = result
                                        }
                                    }
                                }) {
                                    HStack(spacing: 6) {
                                        if isTestingServer {
                                            ProgressView().scaleEffect(0.8)
                                        } else {
                                            Image(systemName: "bolt.horizontal.fill")
                                                .font(.system(size: 12))
                                        }
                                        Text(isTestingServer ? "正在测试连通性..." : "测试清单服务器连通性")
                                            .font(.system(size: 13, weight: .medium))
                                    }
                                    .foregroundColor(.accentColor)
                                }
                                .disabled(isTestingServer)
                                
                                Spacer()
                            }
                            
                            if let result = testResult {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(result.success ? Color.green : Color.red)
                                        .frame(width: 8, height: 8)
                                    Text(result.success ? "测速成功 (\(result.latency) ms): \(result.message)" : "连接受阻: \(result.message)")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(result.success ? .green : .red)
                                    Spacer()
                                }
                                .padding(10)
                                .background(Color(UIColor.tertiarySystemGroupedBackground))
                                .cornerRadius(8)
                            }
                        }
                        .padding(16)
                        .background(Color(UIColor.secondarySystemGroupedBackground))
                        .cornerRadius(14)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(Color.primary.opacity(0.04), lineWidth: 0.5)
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 24)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("OTA 直装设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        if !inputServerURL.isEmpty && inputServerURL != otaService.manifestServerURL {
                            otaService.manifestServerURL = inputServerURL
                        }
                        presentationMode.wrappedValue.dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
            .onAppear {
                otaService.ensureServersRunning()
                inputServerURL = otaService.manifestServerURL
            }
            .sheet(isPresented: $showShareSheet) {
                if let u = shareURL {
                    ShareSheetView(activityItems: [u])
                }
            }
        }
    }
}

/// 设备配对凭证与 UDID 详情管理弹窗 (分层清晰：免电脑自建 + 系统文件导入 + 原生文件导出 + UDID手动修订)
struct EditUDIDSheetView: View {
    @ObservedObject var manager = AutoSignManager.shared
    @Environment(\.presentationMode) var presentationMode
    
    @State private var inputUDID: String = ""
    @State private var statusMessage: String? = nil
    @State private var isSuccessMessage: Bool = false
    @State private var showOnDevicePairing: Bool = false
    @State private var showClearConfirm: Bool = false
    @State private var copiedUDID: Bool = false
    @State private var showExportActionSheet: Bool = false
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    // MARK: - 1. 状态提示反馈横幅
                    if let msg = statusMessage {
                        HStack(spacing: 8) {
                            Image(systemName: isSuccessMessage ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundColor(isSuccessMessage ? .green : .orange)
                            Text(msg)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(isSuccessMessage ? .green : .orange)
                            Spacer()
                        }
                        .padding(12)
                        .background((isSuccessMessage ? Color.green : Color.orange).opacity(0.12))
                        .cornerRadius(12)
                    }
                    
                    // MARK: - 2. 当前已配对凭证卡片 (若已就绪，含导出与管理功能)
                    if let pairing = manager.pairingFile {
                        currentPairingCard(pairing)
                    }
                    
                    // MARK: - 3. 推荐方式：手机免电脑自建配对 (Hero Card)
                    recommendedHeroCard

                    // MARK: - 3.5 安卓设备 OTG 免电脑生成 Lockdown 配对文件
                    androidPairingCard
                    
                    // MARK: - 4. 备用方式：从电脑/外部文件导入
                    externalImportSection
                    
                    // MARK: - 5. 设备标识符 (UDID) 查看与修改
                    udidSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 32)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("设备配对与 UDID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") {
                        let clean = inputUDID.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !clean.isEmpty {
                            manager.updatePairingFileUDID(clean)
                        }
                        presentationMode.wrappedValue.dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
            .onAppear {
                if let saved = manager.pairingFile?.udid, saved != "未绑定设备UDID", !saved.isEmpty {
                    inputUDID = saved
                } else {
                    inputUDID = ""
                }
            }
            .sheet(isPresented: $showOnDevicePairing) {
                OnDevicePairingSheetView { pairedUDID in
                    inputUDID = pairedUDID
                    if let persistError = manager.pairingPersistenceError {
                        isSuccessMessage = false
                        statusMessage = "配对已生效，但持久化失败: \(persistError)"
                    } else {
                        isSuccessMessage = true
                        statusMessage = "手机配对成功"
                    }
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
            }
            .alert(isPresented: $showClearConfirm) {
                Alert(
                    title: Text("确定清空配对凭证？"),
                    message: Text("清空后将无法使用端内直装与自签服务，您可随时重新自建或导入。"),
                    primaryButton: .destructive(Text("清空")) {
                        manager.removePairingFile()
                        statusMessage = "已清空配对凭证"
                        isSuccessMessage = true
                    },
                    secondaryButton: .cancel(Text("取消"))
                )
            }
        }
    }
    
    // MARK: - 子视图组件
    
    /// 当前配对凭证卡片 (含导出 <UDID>.plist 与管理)
    private func currentPairingCard(_ pairing: PairingFile) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.green)
                Text("配对已就绪")
                    .font(.system(size: 14.5, weight: .bold))
                
                Spacer()
            }

            Text(pairing.channelSupportSummary)
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()
            
            // UDID 快速展示与复制
            VStack(alignment: .leading, spacing: 4) {
                Text("设备 UDID")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.secondary)
                
                HStack {
                    Text(pairing.udid)
                        .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        UIPasteboard.general.string = pairing.udid
                        copiedUDID = true
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                            copiedUDID = false
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: copiedUDID ? "checkmark" : "doc.on.doc")
                            Text(copiedUDID ? "已复制" : "复制")
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(copiedUDID ? .green : .accentColor)
                    }
                }
                .padding(9)
                .background(Color(UIColor.tertiarySystemGroupedBackground))
                .cornerRadius(8)
            }
            
            Divider()
            
            // 操作栏：导出配对文件 (<UDID>.plist) 与清空凭证
            HStack(spacing: 10) {
                // 核心需求：导出配对文件 (系统原生存储/分享，绝不空白)
                Menu {
                    Button {
                        exportPairingFileToSystemPicker(pairing)
                    } label: {
                        Label("存储到「文件」App", systemImage: "folder.badge.plus")
                    }
                    
                    Button {
                        exportPairingFileToShareSheet(pairing)
                    } label: {
                        Label("系统分享 (隔空投送 / 微信)", systemImage: "square.and.arrow.up")
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.arrow.up.fill")
                            .font(.system(size: 13, weight: .semibold))
                        Text("导出配对文件 (\(pairing.udid.prefix(8))...plist)")
                            .font(.system(size: 12.5, weight: .bold))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color.blue.opacity(0.12))
                    .foregroundColor(.blue)
                    .cornerRadius(9)
                }
                
                Button {
                    showClearConfirm = true
                } label: {
                    Text("清空凭证")
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color.red.opacity(0.1))
                        .foregroundColor(.red)
                        .cornerRadius(9)
                }
            }
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.green.opacity(0.25), lineWidth: 1)
        )
    }
    
    /// 推荐方式：免电脑自建配对 (Hero Card)
    private var recommendedHeroCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("手机配对")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(.secondary)
                Spacer()
                Text("iOS 27+")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 4)
            
            Button {
                showOnDevicePairing = true
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(LinearGradient(
                                colors: [Color.blue.opacity(0.25), Color.purple.opacity(0.25)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ))
                            .frame(width: 48, height: 48)
                        
                        Image(systemName: "bolt.badge.automatic.fill")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundColor(.white)
                    }
                    
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("免电脑配对")
                                .font(.system(size: 15, weight: .bold))
                        }
                        
                        Text("在开发者模式中输入 PIN")
                            .font(.system(size: 11.5))
                            .opacity(0.9)
                            .lineLimit(2)
                    }
                    
                    Spacer()
                    
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .opacity(0.8)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
                .background(
                    LinearGradient(
                        colors: [Color.blue, Color.purple],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .foregroundColor(.white)
                .cornerRadius(14)
                .shadow(color: Color.blue.opacity(0.25), radius: 6, x: 0, y: 3)
            }
        }
    }
    
    /// 安卓设备配对：安卓手机 / 电视 / 投影仪通过 OTG 连接 iPhone，生成 Classic Lockdown 配对文件
    private var androidPairingCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("安卓设备配对")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(.secondary)
                Spacer()
                Text("无需电脑 · 生成 Lockdown 文件")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 4)

            Button {
                UIApplication.shared.open(GnoixGitHubLinks.gnoixPairAndroidAPKURL)
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.green.opacity(0.12))
                            .frame(width: 42, height: 42)
                        Image(systemName: "square.and.arrow.down.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(.green)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("下载安卓版 GnoixPair APK")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundColor(.primary)
                        Text("安卓手机 / 电视 / 投影仪 OTG 连接 iPhone，生成 Lockdown 配对文件后返回本页导入")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundColor(.green)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(14)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.green.opacity(0.16), lineWidth: 0.8)
                )
            }

            HStack(spacing: 4) {
                Text("电脑配对可使用 macOS / Windows 桌面版")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                Button {
                    UIApplication.shared.open(GnoixGitHubLinks.gnoixPairReleasesURL)
                } label: {
                    Text("GitHub Releases")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.accentColor)
                }
            }
            .padding(.horizontal, 4)
        }
    }

    /// 外部配对文件导入 (纯净系统文件 App 调用)
    private var externalImportSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("导入配对文件")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(.secondary)
                Spacer()
                Text(".mobiledevicepairing / .plist")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 4)
            
            Button {
                DocumentPickerHelper.pickPairingFile { pairing in
                    let persisted = manager.savePairingFile(pairing)
                    inputUDID = pairing.udid
                    if persisted {
                        isSuccessMessage = true
                        statusMessage = "配对文件已导入"
                    } else {
                        isSuccessMessage = false
                        statusMessage = "配对文件已生效，但持久化失败: \(manager.pairingPersistenceError ?? "Keychain 写入失败")"
                    }
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                } onError: { err in
                    isSuccessMessage = false
                    statusMessage = err
                }
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.blue.opacity(0.12))
                            .frame(width: 40, height: 40)
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(.blue)
                    }
                    
                    VStack(alignment: .leading, spacing: 3) {
                        Text("从文件中选择")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundColor(.primary)
                        Text("选择配对文件")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                    }
                    
                    Spacer()
                    
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Color(UIColor.tertiaryLabel))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(14)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.primary.opacity(0.04), lineWidth: 0.5)
                )
            }

            HStack(spacing: 4) {
                Text("免 VPN 直连需使用")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                Button {
                    UIApplication.shared.open(GnoixGitHubLinks.gnoixPairReleasesURL)
                } label: {
                    Text("GnoixPair 1.0.2+")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.accentColor)
                }
                Text("导出配对文件")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 4)
        }
    }
    
    /// 设备标识符 UDID 查看与修改
    private var udidSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("设备 UDID")
                .font(.system(size: 12.5, weight: .bold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 4)
            
            VStack(spacing: 10) {
                TextField("输入或粘贴 UDID", text: $inputUDID)
                    .font(.system(size: 13, design: .monospaced))
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
                    .background(Color(UIColor.tertiarySystemGroupedBackground))
                    .cornerRadius(10)
                
                HStack {
                    Button("粘贴") {
                        if let paste = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !paste.isEmpty {
                            inputUDID = paste
                        }
                    }
                    .font(.system(size: 12))
                    
                    Spacer()
                    
                    if !inputUDID.isEmpty {
                        Button("清空") {
                            inputUDID = ""
                        }
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 4)
            }
            .padding(14)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(14)
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.primary.opacity(0.04), lineWidth: 0.5)
            )
        }
    }
    
    // MARK: - 原生文件导出与存储逻辑 (杜绝 SwiftUI 嵌套 Sheet 空白 Bug)
    
    /// 直接调用系统「存储到文件」选择器 (原生官方保存通道)
    private func exportPairingFileToSystemPicker(_ pairing: PairingFile) {
        do {
            let targetURL = try generateTemporaryExportFile(pairing)
            Task { @MainActor in
                let (topVC, _) = DocumentPickerHelper.getTopViewController()
                guard let presenter = topVC else { return }
                
                let docPicker = UIDocumentPickerViewController(forExporting: [targetURL], asCopy: true)
                presenter.present(docPicker, animated: true) {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                }
            }
        } catch {
            self.isSuccessMessage = false
            self.statusMessage = "生成导出文件失败: \(error.localizedDescription)"
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }
    
    /// 调用顶层系统分享控制器 (支持 AirDrop、隔空投送、微信及第三方应用)
    private func exportPairingFileToShareSheet(_ pairing: PairingFile) {
        do {
            let targetURL = try generateTemporaryExportFile(pairing)
            Task { @MainActor in
                let (topVC, _) = DocumentPickerHelper.getTopViewController()
                guard let presenter = topVC else { return }
                
                let activityVC = UIActivityViewController(activityItems: [targetURL], applicationActivities: nil)
                if let popover = activityVC.popoverPresentationController {
                    popover.sourceView = presenter.view
                    popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
                    popover.permittedArrowDirections = []
                }
                
                presenter.present(activityVC, animated: true) {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                }
            }
        } catch {
            self.isSuccessMessage = false
            self.statusMessage = "生成导出文件失败: \(error.localizedDescription)"
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }
    
    private func generateTemporaryExportFile(_ pairing: PairingFile) throws -> URL {
        let cleanUDID = pairing.udid.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeFileName = cleanUDID.isEmpty || cleanUDID == "未绑定设备UDID" ? "device_pairing.plist" : "\(cleanUDID).plist"
        let tempDir = FileManager.default.temporaryDirectory
        let targetURL = tempDir.appendingPathComponent(safeFileName)
        
        let exportData = try pairing.generateExportData()
        try exportData.write(to: targetURL, options: .atomic)
        NSLog("[PairingExport] ✅ 成功生成导出配对文件: %@ (大小: %ld 字节)", targetURL.path, exportData.count)
        return targetURL
    }
}
