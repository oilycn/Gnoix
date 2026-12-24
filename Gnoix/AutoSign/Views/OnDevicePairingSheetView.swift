import SwiftUI

/// 端内免电脑自建配对凭证弹窗视图
public struct OnDevicePairingSheetView: View {
    @Environment(\.presentationMode) var presentationMode
    @ObservedObject var pairingService = OnDevicePairingService.shared
    @ObservedObject private var autoSignManager = AutoSignManager.shared
    
    @State private var copiedPIN = false
    var onComplete: ((String) -> Void)? = nil
    
    public init(onComplete: ((String) -> Void)? = nil) {
        self.onComplete = onComplete
    }
    
    public var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 20) {
                    // MARK: - 顶部 Header
                    VStack(spacing: 8) {
                        ZStack {
                            Circle()
                                .fill(LinearGradient(
                                    colors: [Color.blue.opacity(0.18), Color.purple.opacity(0.18)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ))
                                .frame(width: 76, height: 76)
                            
                            Image(systemName: headerIconName)
                                .font(.system(size: 34, weight: .semibold))
                                .foregroundColor(headerIconColor)
                        }
                        .padding(.top, 12)
                        
                        Text(headerTitle)
                            .font(.system(size: 20, weight: .bold))
                            .multilineTextAlignment(.center)
                        
                        Text(headerSubtitle)
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                    
                    // MARK: - 环境状态提示
                    if pairingService.isVPNActive {
                        vpnWarningView
                            .padding(.horizontal, 16)
                    } else if !pairingService.isOnWiFi {
                        wifiNoticeView
                            .padding(.horizontal, 16)
                    }
                    
                    // MARK: - 动态主体区域
                    VStack(spacing: 16) {
                        switch pairingService.currentStep {
                        case .idle:
                            idleStepView
                        case .starting:
                            startingStepView
                        case .broadcasting(let port):
                            broadcastingStepView(port: port)
                        case .pinGenerated(let pin):
                            pinGeneratedStepView(pin: pin)
                        case .verifying:
                            verifyingStepView
                        case .success(let udid):
                            successStepView(udid: udid)
                        case .failure(let err):
                            failureStepView(error: err)
                        }
                    }
                    .padding(.horizontal, 16)
                    
                }
                .padding(.bottom, 30)
            }
            .navigationBarTitle("免电脑配对", displayMode: .inline)
            .navigationBarItems(
                leading: Button("关闭") {
                    if pairingService.isRunning {
                        pairingService.stopPairing()
                    }
                    presentationMode.wrappedValue.dismiss()
                }
            )
        }
        .onAppear {
            pairingService.refreshEnvironment()
        }
        .onDisappear {
            // 退出视图时若未完成则主动停止后台广播并释放阻塞
            if pairingService.isRunning {
                pairingService.stopPairing()
            }
        }
    }
    
    // MARK: - 步骤视图构建
    
    /// 初始未开始视图
    private var idleStepView: some View {
        VStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                Text("配对步骤")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.primary)
                
                stepRow(num: "1", title: "开始配对", desc: "启动后前往开发者模式")
                stepRow(num: "2", title: "选择 Gnoix", desc: "设置 > 隐私与安全性 > 开发者模式")
                stepRow(num: "3", title: "输入 PIN", desc: "按系统提示确认")
            }
            .padding(14)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(14)
            
            Button {
                pairingService.startPairing()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "bolt.badge.automatic.fill")
                        .font(.system(size: 16, weight: .semibold))
                    Text("开始配对")
                        .font(.system(size: 16, weight: .bold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(
                    LinearGradient(
                        colors: [Color.blue, Color.purple],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .foregroundColor(.white)
                .cornerRadius(12)
                .shadow(color: Color.blue.opacity(0.3), radius: 6, x: 0, y: 3)
            }
        }
    }
    
    /// 启动中视图
    private var startingStepView: some View {
        VStack(spacing: 16) {
            ProgressView()
                .scaleEffect(1.2)
                .padding(.top, 10)
            
            Text("正在启动配对服务…")
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }
    
    /// 广播中，等待用户去系统设置配对
    private func broadcastingStepView(port _: UInt16) -> some View {
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                ProgressView()
                VStack(alignment: .leading, spacing: 3) {
                    Text("等待系统发现 Gnoix…")
                        .font(.system(size: 15, weight: .bold))
                }
                Spacer()
                
                Button {
                    pairingService.rebroadcastCurrentService()
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                        Text("刷新")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.1))
                    .cornerRadius(8)
                }
            }
            .padding(12)
            .background(Color.blue.opacity(0.08))
            .cornerRadius(10)
            
            VStack(alignment: .leading, spacing: 10) {
                Text("设置 > 隐私与安全性 > 开发者模式")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(12)
            
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "questionmark.circle.fill")
                        .foregroundColor(.orange)
                        .font(.system(size: 14))
                    Text("搜不到 Gnoix？")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.primary)
                }
                
                Text("关闭 VPN，连接 Wi-Fi，再点“刷新”。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.orange.opacity(0.08))
            .cornerRadius(12)
            
            HStack(spacing: 10) {
                Button {
                    openSystemSettings()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "gearshape.fill")
                        Text("Gnoix 设置")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.accentColor)
                    .foregroundColor(.white)
                    .cornerRadius(10)
                }
                
                Button {
                    pairingService.stopPairing()
                } label: {
                    Text("取消")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(Color(UIColor.systemGray5))
                        .foregroundColor(.primary)
                        .cornerRadius(10)
                }
            }
        }
    }
    
    /// 已生成 PIN 码，最核心的展示卡片
    private func pinGeneratedStepView(pin: String) -> some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Text("配对 PIN")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.secondary)
                
                // 大字方块展示 6 位 PIN 码
                HStack(spacing: 8) {
                    ForEach(Array(pin.enumerated()), id: \.offset) { _, char in
                        Text(String(char))
                            .font(.system(size: 28, weight: .heavy, design: .monospaced))
                            .foregroundColor(.primary)
                            .frame(width: 44, height: 54)
                            .background(Color(UIColor.tertiarySystemGroupedBackground))
                            .cornerRadius(10)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(Color.accentColor.opacity(0.4), lineWidth: 1.5)
                            )
                    }
                }
                .padding(.vertical, 6)
                
                Button {
                    UIPasteboard.general.string = pin
                    copiedPIN = true
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        copiedPIN = false
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: copiedPIN ? "checkmark" : "doc.on.doc")
                        Text(copiedPIN ? "已复制" : "复制 PIN")
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(copiedPIN ? .green : .accentColor)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(16)
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(LinearGradient(colors: [Color.blue, Color.purple], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1.5)
            )
            
            VStack(alignment: .leading, spacing: 8) {
                Text("在系统配对框输入 PIN 并确认。")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.orange.opacity(0.1))
            .cornerRadius(12)
            
            Button {
                openSystemSettings()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.up.forward.app.fill")
                Text("前往 Gnoix 设置")
                        .font(.system(size: 15, weight: .bold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(Color.accentColor)
                .foregroundColor(.white)
                .cornerRadius(12)
            }
        }
    }
    
    /// 校验中
    private var verifyingStepView: some View {
        VStack(spacing: 16) {
            ProgressView()
                .scaleEffect(1.2)
                .padding(.top, 10)
            
            Text("正在完成配对…")
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }
    
    /// 成功
    private func successStepView(udid: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 52))
                .foregroundColor(.green)
                .padding(.top, 6)
            
            Text("配对成功")
                .font(.system(size: 18, weight: .bold))
            
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("UDID")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                Text(udid)
                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                    .foregroundColor(.primary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(UIColor.tertiarySystemGroupedBackground))
                    .cornerRadius(8)
            }
            .padding(12)
            .background(Color.green.opacity(0.08))
            .cornerRadius(12)
            
            if let persistError = autoSignManager.pairingPersistenceError {
                Text("配对凭证已在本会话生效，但尚未完成持久化：\(persistError)")
                    .font(.system(size: 12.5))
                    .foregroundColor(.orange)
                    .multilineTextAlignment(.center)
            } else {
                Text("配对凭证已保存到本机。")
                    .font(.system(size: 12.5))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            
            Button {
                onComplete?(udid)
                presentationMode.wrappedValue.dismiss()
            } label: {
                Text("完成并返回")
                    .font(.system(size: 15, weight: .bold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(Color.green)
                    .foregroundColor(.white)
                    .cornerRadius(12)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
    
    /// 失败
    private func failureStepView(error: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 44))
                .foregroundColor(.orange)
                .padding(.top, 4)
            
            Text("配对未能完成")
                .font(.system(size: 17, weight: .bold))
            
            Text(error)
                .font(.system(size: 12.5))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 10)
            
            VStack(alignment: .leading, spacing: 6) {
                Text("检查 Wi-Fi 和开发者模式；关闭 VPN 后重试。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }
            .padding(12)
            .background(Color(UIColor.tertiarySystemGroupedBackground))
            .cornerRadius(10)
            
            HStack(spacing: 10) {
                Button {
                    pairingService.startPairing()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise")
                        Text("重新开始")
                    }
                    .font(.system(size: 14, weight: .bold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.accentColor)
                    .foregroundColor(.white)
                    .cornerRadius(10)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
    
    // MARK: - 辅助组件
    
    private func stepRow(num: String, title: String, desc: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(num)
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.accentColor))
            
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .bold))
                Text(desc)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
    }
    
    private func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString), UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }
    
    // MARK: - 标题与图标计算
    
    private var headerIconName: String {
        switch pairingService.currentStep {
        case .idle:
            return "bolt.shield.fill"
        case .starting, .broadcasting:
            return "antenna.radiowaves.left.and.right"
        case .pinGenerated:
            return "key.fill"
        case .verifying:
            return "arrow.triangle.2.circlepath"
        case .success:
            return "checkmark.seal.fill"
        case .failure:
            return "exclamationmark.triangle.fill"
        }
    }
    
    private var headerIconColor: Color {
        switch pairingService.currentStep {
        case .idle:
            return .blue
        case .starting, .broadcasting:
            return .purple
        case .pinGenerated:
            return .orange
        case .verifying:
            return .blue
        case .success:
            return .green
        case .failure:
            return .red
        }
    }
    
    private var headerTitle: String {
        switch pairingService.currentStep {
        case .idle:
            return "手机配对"
        case .starting:
            return "正在准备…"
        case .broadcasting:
            return "等待系统发现 Gnoix"
        case .pinGenerated:
            return "输入配对 PIN"
        case .verifying:
            return "正在验证…"
        case .success:
            return "配对成功"
        case .failure:
            return "配对失败"
        }
    }
    
    private var headerSubtitle: String {
        switch pairingService.currentStep {
        case .idle:
            return "无需电脑 · iOS 27+"
        case .starting, .broadcasting:
            return "在开发者模式中选择 Gnoix。"
        case .pinGenerated:
            return "在系统配对框输入 PIN。"
        case .verifying:
            return "正在保存凭证…"
        case .success:
            return "凭证已保存。"
        case .failure:
            return "检查 Wi-Fi、开发者模式和 VPN。"
        }
    }
    
    // MARK: - 环境感知卡片
    
    private var vpnWarningView: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.shield.fill")
                .foregroundColor(.orange)
                .font(.system(size: 20))
                .padding(.top, 2)
            
            VStack(alignment: .leading, spacing: 3) {
                Text("VPN 或代理已开启")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.orange)
                Text("可能影响设备发现。配对时请暂时关闭。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineSpacing(2)
            }
            Spacer()
        }
        .padding(12)
        .background(Color.orange.opacity(0.12))
        .cornerRadius(12)
    }
    
    private var wifiNoticeView: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "wifi.exclamationmark")
                .foregroundColor(.blue)
                .font(.system(size: 20))
                .padding(.top, 2)
            
            VStack(alignment: .leading, spacing: 3) {
                Text("未连接 Wi-Fi")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.blue)
                Text("请连接 Wi-Fi 或开启个人热点后配对。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineSpacing(2)
            }
            Spacer()
        }
        .padding(12)
        .background(Color.blue.opacity(0.1))
        .cornerRadius(12)
    }
}
