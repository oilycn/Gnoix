import SwiftUI
import UIKit

// MARK: - Gnoix 统一视觉设计系统（表面层级 / 同心圆角 / 顶部环境光 / 静态卡片阴影 / 触感反馈）

public enum GnoixDS {
    // 同心连续圆角规范
    public static let heroRadius: CGFloat = 22
    public static let cardRadius: CGFloat = 18
    public static let rowCardRadius: CGFloat = 16
    public static let controlRadius: CGFloat = 12
    public static let iconRadius: CGFloat = 11

    // 标准交互弹簧动画
    public static let select = Animation.spring(response: 0.30, dampingFraction: 0.85)
    public static let press = Animation.spring(response: 0.22, dampingFraction: 0.80)

    /// 瓷白晨雾 / 深墨曜石双态自适应调色板
    public static func adaptive(
        light: (CGFloat, CGFloat, CGFloat),
        dark: (CGFloat, CGFloat, CGFloat)
    ) -> Color {
        Color(UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }

    public static let canvas = adaptive(
        light: (0.961, 0.965, 0.978),
        dark: (0.045, 0.048, 0.062)
    )

    public static let cardSurface = adaptive(
        light: (1.0, 1.0, 1.0),
        dark: (0.095, 0.100, 0.125)
    )

    public static let elevatedFill = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.075)
            : UIColor(red: 0.06, green: 0.09, blue: 0.16, alpha: 0.055)
    })

    public static let cardBorder = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.085)
            : UIColor(red: 0.06, green: 0.09, blue: 0.16, alpha: 0.065)
    })

    public static let cardShadowLight = Color(red: 0.06, green: 0.09, blue: 0.16).opacity(0.055)
}

// MARK: - 顶部柔和环境光画布背景

private struct GnoixAmbientBackgroundModifier: ViewModifier {
    let tint: Color
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .background {
                ZStack(alignment: .top) {
                    GnoixDS.canvas
                    RadialGradient(
                        stops: [
                            .init(color: tint.opacity(scheme == .dark ? 0.15 : 0.09), location: 0),
                            .init(color: tint.opacity(scheme == .dark ? 0.04 : 0.025), location: 0.45),
                            .init(color: .clear, location: 1.0)
                        ],
                        center: UnitPoint(x: 0.28, y: -0.05),
                        startRadius: 10,
                        endRadius: 340
                    )
                    .frame(height: 320)
                    .allowsHitTesting(false)
                }
                .ignoresSafeArea()
            }
    }
}

// MARK: - 静态阴影 + 极细高光描边卡片容器（浅色加静态阴影，深色靠精细描边区隔，零离屏渲染卡顿）

private struct GnoixCardGroundModifier: ViewModifier {
    let radius: CGFloat
    let accentBorder: Color?
    let tintWash: Color?
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                ZStack {
                    if scheme == .light {
                        shape.fill(
                            GnoixDS.cardSurface.shadow(
                                .drop(color: GnoixDS.cardShadowLight, radius: 12, x: 0, y: 5)
                            )
                        )
                    } else {
                        shape.fill(GnoixDS.cardSurface)
                    }

                    if let tintWash {
                        shape.fill(
                            LinearGradient(
                                colors: [
                                    tintWash.opacity(scheme == .dark ? 0.11 : 0.06),
                                    .clear
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    }

                    shape.strokeBorder(
                        accentBorder ?? GnoixDS.cardBorder,
                        lineWidth: accentBorder != nil ? 1.0 : 0.6
                    )
                }
            }
            .clipShape(shape)
    }
}

public extension View {
    /// 统一双态环境光画布背景
    func gnoixAmbientBackground(tint: Color = .blue) -> some View {
        modifier(GnoixAmbientBackgroundModifier(tint: tint))
    }

    /// 统一连续圆角卡片底座（支持可选微渐变染色与高亮描边）
    func gnoixCard(
        radius: CGFloat = GnoixDS.cardRadius,
        accentBorder: Color? = nil,
        tintWash: Color? = nil
    ) -> some View {
        modifier(GnoixCardGroundModifier(radius: radius, accentBorder: accentBorder, tintWash: tintWash))
    }
}

// MARK: - 轻量触感按压反馈按钮样式

public struct GnoixPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.978 : 1.0)
            .opacity(configuration.isPressed ? 0.92 : 1.0)
            .animation(reduceMotion ? .linear(duration: 0.1) : GnoixDS.press, value: configuration.isPressed)
    }
}

// MARK: - 通用图标徽标 / 分组区块标题 / 自定义分组卡片容器

public struct GnoixSoftIconBadge: View {
    public let icon: String
    public let colors: [Color]
    public var size: CGFloat = 32
    public var iconSize: CGFloat = 14.5
    public var cornerRadius: CGFloat = 9
    public var isSoftTint: Bool = false

    public init(
        icon: String,
        color: Color,
        size: CGFloat = 32,
        iconSize: CGFloat = 14.5,
        cornerRadius: CGFloat = 9,
        isSoftTint: Bool = false
    ) {
        self.icon = icon
        self.colors = [color]
        self.size = size
        self.iconSize = iconSize
        self.cornerRadius = cornerRadius
        self.isSoftTint = isSoftTint
    }

    public init(
        icon: String,
        colors: [Color],
        size: CGFloat = 32,
        iconSize: CGFloat = 14.5,
        cornerRadius: CGFloat = 9
    ) {
        self.icon = icon
        self.colors = colors
        self.size = size
        self.iconSize = iconSize
        self.cornerRadius = cornerRadius
        self.isSoftTint = false
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let primary = colors.first ?? .blue
        ZStack {
            if isSoftTint {
                shape.fill(primary.opacity(0.14))
                Image(systemName: icon)
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundColor(primary)
            } else {
                shape.fill(
                    LinearGradient(
                        colors: colors.count > 1 ? colors : [primary, primary.opacity(0.82)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                Image(systemName: icon)
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundColor(.white)
            }
        }
        .frame(width: size, height: size)
    }
}

public struct GnoixSectionHeader: View {
    public let title: String
    public var subtitle: String?

    public init(_ title: String, subtitle: String? = nil) {
        self.title = title
        self.subtitle = subtitle
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.secondary)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundColor(Color(UIColor.tertiaryLabel))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
    }
}

public struct GnoixRowDivider: View {
    public var leadingInset: CGFloat

    public init(leadingInset: CGFloat = 58) {
        self.leadingInset = leadingInset
    }

    public var body: some View {
        Rectangle()
            .fill(GnoixDS.cardBorder)
            .frame(height: 0.5)
            .padding(.leading, leadingInset)
    }
}

public struct GnoixGroupedCard<Content: View>: View {
    public let title: String?
    public let footer: String?
    private let content: Content

    public init(
        title: String? = nil,
        footer: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title, !title.isEmpty {
                GnoixSectionHeader(title)
            }

            VStack(spacing: 0) {
                content
            }
            .gnoixCard(radius: GnoixDS.cardRadius)

            if let footer, !footer.isEmpty {
                Text(footer)
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
            }
        }
    }
}

// MARK: - 紧凑胶囊切换器 & 行内下拉胶囊

public struct GnoixCompactPillToggle<Option: Hashable>: View {
    public let options: [(title: String, value: Option)]
    @Binding public var selection: Option
    public var accent: Color

    @Namespace private var pillNS
    @Environment(\.colorScheme) private var scheme

    public init(
        options: [(title: String, value: Option)],
        selection: Binding<Option>,
        accent: Color = .blue
    ) {
        self.options = options
        self._selection = selection
        self.accent = accent
    }

    public var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let isSelected = selection == option.value
                Button {
                    guard selection != option.value else { return }
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(GnoixDS.select) {
                        selection = option.value
                    }
                } label: {
                    Text(option.title)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundColor(isSelected ? accent : .secondary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5.5)
                        .background {
                            if isSelected {
                                Capsule(style: .continuous)
                                    .fill(scheme == .dark ? Color.white.opacity(0.14) : GnoixDS.cardSurface)
                                    .overlay(
                                        Capsule(style: .continuous)
                                            .strokeBorder(
                                                scheme == .dark ? accent.opacity(0.32) : GnoixDS.cardBorder,
                                                lineWidth: 0.6
                                            )
                                    )
                                    .shadow(
                                        color: scheme == .dark ? .clear : Color.black.opacity(0.08),
                                        radius: 4,
                                        x: 0,
                                        y: 1.5
                                    )
                                    .matchedGeometryEffect(id: "compactPill", in: pillNS)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            Capsule(style: .continuous)
                .fill(GnoixDS.elevatedFill)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(GnoixDS.cardBorder, lineWidth: 0.5)
                )
        )
    }
}

public struct GnoixMenuValueChip: View {
    public let text: String
    public var tint: Color

    public init(text: String, tint: Color = .secondary) {
        self.text = text
        self.tint = tint
    }

    public var body: some View {
        HStack(spacing: 5) {
            Text(text)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(tint == .secondary ? .primary : tint)
                .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5.5)
        .background(
            Capsule(style: .continuous)
                .fill(GnoixDS.elevatedFill)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(GnoixDS.cardBorder, lineWidth: 0.5)
                )
        )
    }
}
