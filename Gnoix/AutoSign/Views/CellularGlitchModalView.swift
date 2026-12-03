import SwiftUI

/// 蜂窝网络免 Wi-Fi 续签交互式卡点引导弹窗 (类似 WLOC 方案：引导用户下拉控制中心关闭蜂窝并感知断网)
public struct CellularGlitchModalView: View {
    @ObservedObject var manager = AutoSignManager.shared
    @ObservedObject var networkChecker = CellularNetworkChecker.shared
    
    @State private var pulseScale: CGFloat = 1.0
    @State private var iconRotation: Double = 0
    
    public init() {}
    
    public var body: some View {
        ZStack {
            // 1. 全屏柔和暗调遮罩
            Color.black.opacity(0.55)
                .ignoresSafeArea()
                .transition(.opacity)
            
            // 2. 居中微质感卡片
            VStack(spacing: 0) {
                // 顶部卡片装饰栏与关闭按钮（仅在步骤1或步骤3时显示取消/关闭）
                HStack {
                    Capsule()
                        .fill(badgeBackgroundColor)
                        .frame(height: 24)
                        .overlay(
                            Text(stepBadgeText)
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundColor(badgeTextColor)
                                .padding(.horizontal, 10)
                        )
                    
                    Spacer()
                    
                    if manager.cellularGlitchStep == .waitingForTurnOff || manager.cellularGlitchStep == .waitingForTurnOn {
                        Button {
                            let gen = UIImpactFeedbackGenerator(style: .light)
                            gen.prepare()
                            gen.impactOccurred()
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                manager.dismissCellularGlitchPrompt()
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 20))
                                .foregroundColor(.secondary.opacity(0.6))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)
                
                // 核心动态内容
                VStack(spacing: 16) {
                    // 状态图标
                    ZStack {
                        Circle()
                            .fill(iconGlowColor.opacity(0.15))
                            .frame(width: 80, height: 80)
                            .scaleEffect(pulseScale)
                        
                        Circle()
                            .fill(iconGlowColor.opacity(0.25))
                            .frame(width: 64, height: 64)
                        
                        iconView
                    }
                    .padding(.top, 4)
                    
                    // 主标题
                    Text(stepTitle)
                        .font(.system(size: 19, weight: .bold))
                        .foregroundColor(.primary)
                        .multilineTextAlignment(.center)
                    
                    // 说明与步骤卡片
                    VStack(alignment: .leading, spacing: 10) {
                        Text(stepDescription)
                            .font(.system(size: 13, weight: .regular))
                            .foregroundColor(.secondary)
                            .lineSpacing(3.5)
                        
                        if manager.cellularGlitchStep == .waitingForTurnOff {
                            turnOffGuideSnippet
                        } else if manager.cellularGlitchStep == .waitingForTurnOn {
                            turnOnGuideSnippet
                        }
                    }
                    .padding(14)
                    .background(Color(UIColor.tertiarySystemGroupedBackground))
                    .cornerRadius(14)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
                    )
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 20)
                
                // 底部操作按钮栏
                VStack(spacing: 10) {
                    if manager.cellularGlitchStep == .waitingForTurnOff {
                        Button {
                            let gen = UIImpactFeedbackGenerator(style: .medium)
                            gen.prepare()
                            gen.impactOccurred()
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                manager.dismissCellularGlitchPrompt()
                            }
                        } label: {
                            Text("取消续签")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                                .background(Color(UIColor.systemGray5))
                                .cornerRadius(12)
                        }
                        .buttonStyle(.plain)
                    } else if manager.cellularGlitchStep == .capturingHandshake {
                        HStack(spacing: 8) {
                            ProgressView()
                                .scaleEffect(0.9)
                            Text("正在趁隙写入描述文件，请保持停留在本页...")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                    } else if manager.cellularGlitchStep == .waitingForTurnOn {
                        Button {
                            let gen = UINotificationFeedbackGenerator()
                            gen.prepare()
                            gen.notificationOccurred(.success)
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                manager.dismissCellularGlitchPrompt()
                            }
                        } label: {
                            Text("完成")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                                .background(Color.green)
                                .cornerRadius(12)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 18)
            }
            .frame(maxWidth: 345)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(22)
            .shadow(color: Color.black.opacity(0.22), radius: 24, x: 0, y: 12)
            .overlay(
                RoundedRectangle(cornerRadius: 22)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .padding(.horizontal, 24)
            .transition(.scale(scale: 0.92).combined(with: .opacity))
        }
        .onAppear {
            startAnimations()
        }
        .onChange(of: manager.cellularGlitchStep) { newStep in
            handleStepChange(newStep)
        }
    }
    
    // MARK: - 子视图构件
    
    @ViewBuilder
    private var iconView: some View {
        switch manager.cellularGlitchStep {
        case .waitingForTurnOff:
            Image(systemName: "antenna.radiowaves.left.and.right.slash")
                .font(.system(size: 28, weight: .bold))
                .foregroundColor(.orange)
        case .capturingHandshake:
            Image(systemName: "bolt.fill")
                .font(.system(size: 30, weight: .bold))
                .foregroundColor(.blue)
                .rotationEffect(.degrees(iconRotation))
        case .waitingForTurnOn:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 32, weight: .bold))
                .foregroundColor(.green)
        case .idle:
            EmptyView()
        }
    }
    
    private var turnOffGuideSnippet: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.green.opacity(0.18))
                    .frame(width: 36, height: 36)
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.green)
            }
            
            VStack(alignment: .leading, spacing: 2) {
                Text("从屏幕右上角下拉「控制中心」")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.primary)
                Text("轻点关闭绿色「蜂窝网络」图标即可")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundColor(.secondary)
            }
            
            Spacer()
            
            Image(systemName: "hand.tap.fill")
                .font(.system(size: 16))
                .foregroundColor(.orange)
        }
        .padding(10)
        .background(Color(UIColor.systemBackground).opacity(0.7))
        .cornerRadius(10)
    }
    
    private var turnOnGuideSnippet: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.green.opacity(0.18))
                    .frame(width: 36, height: 36)
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.green)
            }
            
            VStack(alignment: .leading, spacing: 2) {
                Text("从屏幕右上角下拉「控制中心」")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.primary)
                Text("轻点重新开启「蜂窝网络」恢复上网")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundColor(.secondary)
            }
            
            Spacer()
            
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.green)
        }
        .padding(10)
        .background(Color(UIColor.systemBackground).opacity(0.7))
        .cornerRadius(10)
    }
    
    // MARK: - 文案与样式配置
    
    private var stepBadgeText: String {
        switch manager.cellularGlitchStep {
        case .waitingForTurnOff:
            return "步骤 1/2 · 等待断网感知"
        case .capturingHandshake:
            return "趁隙注入中 · 约需 1 秒"
        case .waitingForTurnOn:
            return "🎉 注入成功 · 步骤 2/2"
        case .idle:
            return ""
        }
    }
    
    private var badgeBackgroundColor: Color {
        switch manager.cellularGlitchStep {
        case .waitingForTurnOff:
            return Color.orange.opacity(0.18)
        case .capturingHandshake:
            return Color.blue.opacity(0.18)
        case .waitingForTurnOn:
            return Color.green.opacity(0.18)
        case .idle:
            return Color.clear
        }
    }
    
    private var badgeTextColor: Color {
        switch manager.cellularGlitchStep {
        case .waitingForTurnOff:
            return .orange
        case .capturingHandshake:
            return .blue
        case .waitingForTurnOn:
            return .green
        case .idle:
            return .clear
        }
    }
    
    private var iconGlowColor: Color {
        switch manager.cellularGlitchStep {
        case .waitingForTurnOff:
            return .orange
        case .capturingHandshake:
            return .blue
        case .waitingForTurnOn:
            return .green
        case .idle:
            return .clear
        }
    }
    
    private var stepTitle: String {
        switch manager.cellularGlitchStep {
        case .waitingForTurnOff:
            return "请轻点关闭「蜂窝网络」"
        case .capturingHandshake:
            return "已感知断网，正在趁隙注入..."
        case .waitingForTurnOn:
            return "🎉 描述文件已成功注入！"
        case .idle:
            return ""
        }
    }
    
    private var stepDescription: String {
        switch manager.cellularGlitchStep {
        case .waitingForTurnOff:
            return "当前未连接 Wi-Fi，本地配对通道暂不可用。请保持 Gnoix 在前台，在控制中心关闭蜂窝网络；检测到断网后，Gnoix 会尝试注入描述文件。若等待超时或注入失败，请按页面提示检查配对文件和本地通道。".localized
        case .capturingHandshake:
            return "已检测到蜂窝网络断开，正在尝试通过本地配对通道注入描述文件。请保持 Gnoix 在前台；如果注入失败，页面会显示错误原因。".localized
        case .waitingForTurnOn:
            return "描述文件已通过本地配对通道注入。您可以在控制中心重新开启蜂窝网络；如果本次还要续签其他应用，Gnoix 会继续处理剩余项目。".localized
        case .idle:
            return ""
        }
    }
    
    private func startAnimations() {
        withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
            pulseScale = 1.15
        }
    }
    
    private func handleStepChange(_ step: AutoSignManager.CellularGlitchStep) {
        switch step {
        case .waitingForTurnOff:
            let gen = UIImpactFeedbackGenerator(style: .light)
            gen.prepare()
            gen.impactOccurred()
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                pulseScale = 1.0
            }
        case .capturingHandshake:
            let gen = UIImpactFeedbackGenerator(style: .medium)
            gen.prepare()
            gen.impactOccurred()
            withAnimation(.linear(duration: 1.0).repeatForever(autoreverses: false)) {
                iconRotation = 360
            }
        case .waitingForTurnOn:
            let gen = UINotificationFeedbackGenerator()
            gen.prepare()
            gen.notificationOccurred(.success)
        case .idle:
            break
        }
    }
}
