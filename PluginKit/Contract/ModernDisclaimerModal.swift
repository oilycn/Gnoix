import SwiftUI

/// 免责声明分项条款数据模型
public struct DisclaimerItem: Identifiable {
    public let id = UUID()
    public let icon: String
    public let iconColor: Color
    public let title: String
    public let description: String
    
    public init(icon: String, iconColor: Color, title: String, description: String) {
        self.icon = icon
        self.iconColor = iconColor
        self.title = title
        self.description = description
    }
}

/// 高质感现代卡片式免责声明模态弹窗 (SwiftUI / UIKit 跨平台通用)
public struct ModernDisclaimerModal: View {
    public let title: String
    public let subtitle: String
    public let items: [DisclaimerItem]
    public let agreeButtonTitle: String
    public let declineButtonTitle: String
    public let onAgree: () -> Void
    public let onDecline: () -> Void
    
    public init(
        title: String = "免责声明与服务条款",
        subtitle: String = "为了保障您的合法权益，请在首次使用前仔细阅读以下说明",
        items: [DisclaimerItem],
        agreeButtonTitle: String = "同意并继续",
        declineButtonTitle: String = "不同意并退出",
        onAgree: @escaping () -> Void,
        onDecline: @escaping () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.items = items
        self.agreeButtonTitle = agreeButtonTitle
        self.declineButtonTitle = declineButtonTitle
        self.onAgree = onAgree
        self.onDecline = onDecline
    }
    
    public var body: some View {
        ZStack {
            // 背景半透明暗色遮罩
            Color.black.opacity(0.48)
                .ignoresSafeArea()
            
            // 居中圆角卡片
            VStack(spacing: 0) {
                // 顶部图标与标题区
                VStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [Color.blue.opacity(0.85), Color.purple.opacity(0.85)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 58, height: 58)
                            .shadow(color: Color.blue.opacity(0.35), radius: 10, x: 0, y: 5)
                        
                        Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    .padding(.top, 6)
                    
                    VStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 19, weight: .bold))
                            .foregroundColor(.primary)
                            .multilineTextAlignment(.center)
                        
                        Text(subtitle)
                            .font(.system(size: 12.5))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .lineSpacing(2)
                            .padding(.horizontal, 10)
                    }
                }
                .padding(.top, 22)
                .padding(.horizontal, 20)
                
                // 条款条目卡片列表
                VStack(spacing: 12) {
                    ForEach(items) { item in
                        HStack(alignment: .top, spacing: 12) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(item.iconColor.opacity(0.12))
                                    .frame(width: 34, height: 34)
                                
                                Image(systemName: item.icon)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(item.iconColor)
                            }
                            
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(.primary)
                                
                                Text(item.description)
                                    .font(.system(size: 12))
                                    .foregroundColor(.secondary)
                                    .lineSpacing(2.5)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .background(Color(UIColor.tertiarySystemGroupedBackground).opacity(0.8))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 18)
                .padding(.bottom, 22)
                
                Divider()
                    .opacity(0.6)
                
                // 底部操作按钮
                VStack(spacing: 10) {
                    Button(action: {
                        let generator = UIImpactFeedbackGenerator(style: .medium)
                        generator.impactOccurred()
                        onAgree()
                    }) {
                        Text(agreeButtonTitle)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .background(
                                LinearGradient(
                                    colors: [Color.blue, Color.blue.opacity(0.85)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .shadow(color: Color.blue.opacity(0.25), radius: 6, x: 0, y: 3)
                    }
                    
                    Button(action: {
                        onDecline()
                    }) {
                        Text(declineButtonTitle)
                            .font(.system(size: 14, weight: .regular))
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 36)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
            .frame(maxWidth: 340)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .shadow(color: Color.black.opacity(0.2), radius: 24, x: 0, y: 12)
            .padding(.horizontal, 24)
        }
    }
}
