import SwiftUI

/// 蜂窝网络免 Wi-Fi 续签交互式卡点引导弹窗
/// 仅在等待用户关闭蜂窝网络期间展示，固定渲染引导态以避免退场动画期间重绘为空白卡片或空圈。
public struct CellularGlitchModalView: View {
    @ObservedObject private var manager = AutoSignManager.shared

    @State private var pulseScale: CGFloat = 1.0

    public init() {}

    public var body: some View {
        ZStack {
            // 1. 全屏柔和暗调遮罩
            Color.black.opacity(0.55)
                .ignoresSafeArea()
                .transition(.opacity)

            // 2. 居中微质感卡片（固定展示等待关闭蜂窝引导态，杜绝退场动画塌缩为空白）
            VStack(spacing: 0) {
                HStack {
                    Capsule()
                        .fill(Color.orange.opacity(0.18))
                        .frame(height: 24)
                        .overlay(
                            Text("等待断网感知")
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundColor(.orange)
                                .padding(.horizontal, 10)
                        )

                    Spacer()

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
                .padding(.horizontal, 20)
                .padding(.top, 18)

                VStack(spacing: 16) {
                    ZStack {
                        Circle()
                            .fill(Color.orange.opacity(0.15))
                            .frame(width: 80, height: 80)
                            .scaleEffect(pulseScale)

                        Circle()
                            .fill(Color.orange.opacity(0.25))
                            .frame(width: 64, height: 64)

                        Image(systemName: "antenna.radiowaves.left.and.right.slash")
                            .font(.system(size: 28, weight: .bold))
                            .foregroundColor(.orange)
                    }
                    .padding(.top, 4)

                    Text("请轻点关闭「蜂窝网络」")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundColor(.primary)
                        .multilineTextAlignment(.center)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("当前处于 5G 断网卡点模式，请保持本地回环 VPN 开启，切勿关闭 VPN。保持 Gnoix 在前台，在控制中心关闭「蜂窝网络」；检测到断网后会自动完成注入并收起此窗口（多个应用会一次批量注入），届时可重新开启蜂窝网络。".localized)
                            .font(.system(size: 13, weight: .regular))
                            .foregroundColor(.secondary)
                            .lineSpacing(3.5)

                        turnOffGuideSnippet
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
            let gen = UIImpactFeedbackGenerator(style: .light)
            gen.prepare()
            gen.impactOccurred()
            withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                pulseScale = 1.15
            }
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
}
