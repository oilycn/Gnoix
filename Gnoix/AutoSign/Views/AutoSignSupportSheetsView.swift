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
    @Published var recentLogs: String = ""
    
    func runCheck() {
        guard !isTesting else { return }
        // ⚠️ 安装/续签与「断网卡点通道」进行期间禁止探测：并发 TCP 会抢占 62078/49152，
        // 把断网瞬间那一次性的握手窗口挤掉。
        if AutoSignManager.shared.isProcessing {
            self.probeKind = nil
            self.vpnSuccess = false
            self.vpnVerified = false
            self.vpnStatusText = "安装/续签进行中，已暂停通道探测"
            self.vpnHintText = "请在当前任务结束后再检测，避免打断断网卡点握手。"
            return
        }
        isTesting = true
        vpnStatusText = "正在检测本地与局域网通道..."
        vpnHintText = ""
        recentLogs = "当前已切换为纯开源 IDevice.framework 原生通道，详细通信日志请前往「设置 → 系统日志」查看。"
        
        DispatchQueue.global(qos: .userInitiated).async {
            // 用户主动触发，才允许发起真实 TCP 探测（含本机 IP 自连候选）
            let probe = LoopbackVPNManager.shared.probeChannel(includeSelfCandidates: true)
            
            DispatchQueue.main.async {
                self.isTesting = false
                self.probeKind = probe.kind
                self.vpnSuccess = probe.isReady
                self.vpnVerified = probe.verified
                self.vpnStatusText = Self.statusText(for: probe)
                self.vpnHintText = Self.hintText(for: probe)
                LoopbackVPNManager.shared.recordProbeResult(probe)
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
    @StateObject private var viewModel = HealthCheckViewModel()
    
    /// 指示点颜色：灰=未检测，绿=免 VPN 直连/标准回环已验证，蓝=非标准自连，橙=接口在但未握手，红=未就绪
    private var channelIndicatorColor: Color {
        guard let kind = viewModel.probeKind else { return .secondary }
        switch kind {
        case .none:
            return .red
        case .directMapped:
            return .green
        case .loopbackVPN, .routerReflect:
            return viewModel.vpnVerified ? .green : .orange
        case .selfLAN, .selfLoopback:
            return .blue
        }
    }
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(spacing: 0) {
                        // 1. 本地直连/局域网通道
                        HStack(spacing: 12) {
                            Circle()
                                .fill(channelIndicatorColor)
                                .frame(width: 8, height: 8)
                            
                            VStack(alignment: .leading, spacing: 3) {
                                Text("本地直连与局域网通道")
                                    .font(.system(size: 15, weight: .medium))
                                Text(viewModel.vpnStatusText)
                                    .font(.system(size: 13))
                                    .foregroundColor(viewModel.probeKind == nil
                                                     ? .secondary
                                                     : (viewModel.vpnSuccess ? .primary : .red))
                                if let kind = viewModel.probeKind, kind != .none {
                                    Text(kind.rawValue)
                                        .font(.system(size: 12))
                                        .foregroundColor(.secondary)
                                }
                                if !viewModel.vpnHintText.isEmpty {
                                    Text(viewModel.vpnHintText)
                                        .font(.system(size: 12))
                                        .foregroundColor(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            
                            Spacer()
                            
                            if viewModel.isTesting {
                                ProgressView().scaleEffect(0.8)
                            } else {
                                Button(action: { viewModel.runCheck() }) {
                                    Text("检测")
                                        .font(.system(size: 13, weight: .medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color(UIColor.tertiarySystemFill))
                                        .foregroundColor(.primary)
                                        .cornerRadius(8)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                        
                        Divider().padding(.leading, 16)
                        
                        // 2. 配对凭证
                        HStack(spacing: 12) {
                            Circle()
                                .fill(manager.pairingFile == nil ? Color.orange : (manager.pairingCredentialRejected ? Color.red : Color.green))
                                .frame(width: 8, height: 8)
                            
                            VStack(alignment: .leading, spacing: 3) {
                                Text("配对凭证")
                                    .font(.system(size: 15, weight: .medium))
                                if let p = manager.pairingFile {
                                    Text(p.udid)
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if manager.pairingCredentialRejected {
                                        Text("配对记录已被设备清除或电脑重连覆盖 (InvalidHostID)，请用新版 GnoixPair 重新生成并导入")
                                            .font(.system(size: 12))
                                            .foregroundColor(.red)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                } else {
                                    Text("未导入")
                                        .font(.system(size: 13))
                                        .foregroundColor(.orange)
                                }
                            }
                            
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                        
                        Divider().padding(.leading, 16)
                        
                        // 3. 网络环境
                        HStack(spacing: 12) {
                            Circle()
                                .fill(CellularNetworkChecker.shared.isConnected ? Color.green : Color.secondary)
                                .frame(width: 8, height: 8)
                            
                            VStack(alignment: .leading, spacing: 3) {
                                Text("网络环境")
                                    .font(.system(size: 15, weight: .medium))
                                Text(CellularNetworkChecker.shared.isWiFi ? "Wi-Fi 局域网" : (CellularNetworkChecker.shared.isCellularOnly ? "蜂窝网络 (免Wi-Fi通道已就绪)" : "网络已连接"))
                                    .font(.system(size: 13))
                                    .foregroundColor(.secondary)
                            }
                            
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                    }
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(14)

                    Text("• Wi-Fi 或个人热点下自动免 VPN 直连（需 GnoixPair 配对文件）\n• 纯蜂窝未开热点时自动回退 10.7.0.1 回环 VPN")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)

                    if !viewModel.recentLogs.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("日志")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(.secondary)
                                .padding(.horizontal, 4)
                            
                            ScrollView(.horizontal, showsIndicators: false) {
                                Text(viewModel.recentLogs)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(UIColor.secondarySystemGroupedBackground))
                            .cornerRadius(12)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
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
                    isSuccessMessage = true
                    statusMessage = "手机配对成功"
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
                    manager.savePairingFile(pairing)
                    inputUDID = pairing.udid
                    isSuccessMessage = true
                    statusMessage = "配对文件已导入"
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
                    if let url = URL(string: "https://github.com/Movesxml/GnoixPair/releases/tag/v1.0.2") {
                        UIApplication.shared.open(url)
                    }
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
