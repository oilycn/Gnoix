import SwiftUI

/// 代理子页面统一的顶部胶囊工具条（配合隐藏系统导航栏使用）。
struct ProxyTopBar<Trailing: View>: View {
    let leadingSystemName: String
    let leadingAccessibilityLabel: String
    let leadingAction: () -> Void
    let trailing: () -> Trailing

    init(
        leadingSystemName: String,
        leadingAccessibilityLabel: String,
        leadingAction: @escaping () -> Void,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.leadingSystemName = leadingSystemName
        self.leadingAccessibilityLabel = leadingAccessibilityLabel
        self.leadingAction = leadingAction
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: leadingAction) {
                ProxyCircleIconLabel(systemName: leadingSystemName, iconSize: 14)
            }
            .buttonStyle(GnoixPressButtonStyle())
            .accessibilityLabel(leadingAccessibilityLabel)

            Spacer(minLength: 8)

            trailing()
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity)
    }
}

/// 代理子页面顶部圆形容器图标（返回 / 添加 / 刷新等）。
struct ProxyCircleIconLabel: View {
    let systemName: String
    let size: CGFloat
    let iconSize: CGFloat

    init(systemName: String, size: CGFloat = 36, iconSize: CGFloat = 15) {
        self.systemName = systemName
        self.size = size
        self.iconSize = iconSize
    }

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: iconSize, weight: .semibold))
            .foregroundColor(.primary)
            .frame(width: size, height: size)
            .background(Circle().fill(GnoixDS.cardSurface))
            .overlay(Circle().strokeBorder(GnoixDS.cardBorder, lineWidth: 0.6))
            .contentShape(Circle())
    }
}
