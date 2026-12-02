//
//  GnoixConfirmationSheet.swift
//  Gnoix
//
//  统一高质感底部确认与操作列表组件（替代 iOS 26/27 底部取消按钮偏移的系统 confirmationDialog / actionSheet）
//

import SwiftUI
import UIKit

// MARK: - 数据模型

public struct GnoixConfirmationItem: Identifiable {
    public let id = UUID()
    public let title: String
    public var subtitle: String?
    public var icon: String?
    public var iconColor: Color?
    public var role: ButtonRole?
    public var isChecked: Bool
    public let action: () -> Void

    public init(
        title: String,
        subtitle: String? = nil,
        icon: String? = nil,
        iconColor: Color? = nil,
        role: ButtonRole? = nil,
        isChecked: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.iconColor = iconColor
        self.role = role
        self.isChecked = isChecked
        self.action = action
    }
}

// MARK: - 智能图标与配色推断

private enum GnoixSheetIconResolver {
    static func resolve(title: String, explicitIcon: String?, explicitColor: Color?, role: ButtonRole?) -> (cleanTitle: String, icon: String, color: Color) {
        var clean = title.trimmingCharacters(in: .whitespacesAndNewlines)

        // 剥离常见的前缀 Emoji 并映射为精致 SF Symbol
        let emojiPrefixes: [(prefix: String, icon: String, color: Color)] = [
            ("📁", "folder.fill", .blue),
            ("📋", "doc.on.clipboard.fill", .purple),
            ("🌐", "globe", .teal),
            ("🗑️", "trash.fill", .red),
            ("⚠️", "exclamationmark.triangle.fill", .orange)
        ]
        for entry in emojiPrefixes {
            if clean.hasPrefix(entry.prefix) {
                clean = clean.dropFirst(entry.prefix.count).trimmingCharacters(in: .whitespaces)
                let finalIcon = explicitIcon ?? entry.icon
                let finalColor = explicitColor ?? (role == .destructive ? .red : entry.color)
                return (clean, finalIcon, finalColor)
            }
        }

        if role == .destructive {
            return (clean, explicitIcon ?? "trash.fill", explicitColor ?? .red)
        }

        if let explicitIcon {
            return (clean, explicitIcon, explicitColor ?? .accentColor)
        }

        // 基于标题关键字智能匹配 SF Symbol
        if clean.contains("文件") || clean.contains("相册") {
            return (clean, clean.contains("相册") ? "photo.on.rectangle" : "folder.fill", explicitColor ?? .blue)
        } else if clean.contains("剪贴板") || clean.contains("复制") {
            return (clean, "doc.on.clipboard.fill", explicitColor ?? .purple)
        } else if clean.contains("URL") || clean.contains("网络") || clean.contains("网页") {
            return (clean, "globe", explicitColor ?? .teal)
        } else if clean.contains("导出") {
            return (clean, "square.and.arrow.up.fill", explicitColor ?? .indigo)
        } else if clean.contains("导入") || clean.contains("恢复") {
            return (clean, "square.and.arrow.down.fill", explicitColor ?? .blue)
        } else if clean.contains("刷新") || clean.contains("重新加载") {
            return (clean, "arrow.clockwise", explicitColor ?? .blue)
        } else if clean.contains("缓存") {
            return (clean, "arrow.down.circle.fill", explicitColor ?? .cyan)
        } else if clean.contains("编辑") {
            return (clean, "pencil", explicitColor ?? .orange)
        } else if clean.contains("测试") {
            return (clean, "play.circle.fill", explicitColor ?? .green)
        } else if clean.contains("禁用") || clean.contains("启用") {
            return (clean, "power", explicitColor ?? .orange)
        } else if clean.contains("书架") {
            return (clean, "books.vertical.fill", explicitColor ?? .blue)
        } else if clean.contains("书签") {
            return (clean, "bookmark.fill", explicitColor ?? .orange)
        } else if clean.contains("净化") || clean.contains("规则") {
            return (clean, "wand.and.stars", explicitColor ?? .purple)
        } else if clean.contains("RSS") || clean.contains("订阅") {
            return (clean, "dot.radiowaves.up.and.down", explicitColor ?? .orange)
        } else if clean.contains("记录") || clean.contains("历史") {
            return (clean, "clock.arrow.circlepath", explicitColor ?? .indigo)
        } else if clean.contains("分组") || clean.contains("收藏") {
            return (clean, "folder.badge.gearshape", explicitColor ?? .blue)
        } else if clean.contains("投屏") || clean.contains("AirPlay") {
            return (clean, "airplayvideo", explicitColor ?? .blue)
        } else if clean.contains("画中画") {
            return (clean, "pip.enter", explicitColor ?? .indigo)
        } else if clean.contains("画面") || clean.contains("黑边") {
            return (clean, "aspectratio.fill", explicitColor ?? .teal)
        } else if clean.contains("皮肤") || clean.contains("主题") {
            return (clean, "paintpalette.fill", explicitColor ?? .purple)
        } else if clean.contains("并发") || clean.contains("线程") {
            return (clean, "bolt.fill", explicitColor ?? .orange)
        } else if clean.contains("文章") {
            return (clean, "doc.text.fill", explicitColor ?? .blue)
        } else {
            return (clean, "circle.grid.2x2.fill", explicitColor ?? .accentColor)
        }
    }
}

// MARK: - 核心确认列表面板视图

public struct GnoixConfirmationSheetView: View {
    public let title: String?
    public let message: String?
    public let headerIcon: String?
    public let headerTint: Color?
    public let items: [GnoixConfirmationItem]
    public let cancelTitle: String
    public let onSelect: (GnoixConfirmationItem) -> Void
    public let onCancel: () -> Void

    @State private var isAppeared: Bool = false

    private var isSingleDestructiveConfirm: Bool {
        items.count == 1 && items[0].role == .destructive && items[0].subtitle == nil
    }

    private var resolvedHeaderIcon: (icon: String, tint: Color)? {
        if let headerIcon {
            return (headerIcon, headerTint ?? (isSingleDestructiveConfirm ? .red : .accentColor))
        }
        if isSingleDestructiveConfirm {
            return ("exclamationmark.triangle.fill", .red)
        }
        return nil
    }

    private var hasHeader: Bool {
        let hasTitle = !(title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasMsg = !(message?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return hasTitle || hasMsg
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                // 1. 全屏柔和暗调遮罩
                Color.black.opacity(isAppeared ? 0.44 : 0.0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        triggerDismiss(action: nil)
                    }

                // 2. 底部对称居中的高质感卡片容器（彻底解决系统 confirmationDialog 最后按钮偏移问题）
                VStack(spacing: 0) {
                    // 顶部视觉指示短横条
                    Capsule()
                        .fill(Color.primary.opacity(0.14))
                        .frame(width: 36, height: 4)
                        .padding(.top, 10)
                        .padding(.bottom, hasHeader ? 12 : 10)

                    // 头部标题与说明区域
                    if hasHeader {
                        VStack(spacing: 6) {
                            if let headerBadge = resolvedHeaderIcon {
                                ZStack {
                                    Circle()
                                        .fill(headerBadge.tint.opacity(0.13))
                                        .frame(width: 44, height: 44)
                                    Image(systemName: headerBadge.icon)
                                        .font(.system(size: 20, weight: .bold))
                                        .foregroundColor(headerBadge.tint)
                                }
                                .padding(.bottom, 4)
                            }

                            if let title, !title.isEmpty {
                                Text(title)
                                    .font(.system(size: 16.5, weight: .bold))
                                    .foregroundColor(.primary)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            if let message, !message.isEmpty {
                                Text(message)
                                    .font(.system(size: 13))
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                                    .lineSpacing(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 14)

                        Divider()
                            .opacity(0.65)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 12)
                    }

                    // 选项列表区域（超过 6 项时自动可滚动，常规确认直接自适应高度）
                    Group {
                        if items.count > 6 {
                            ScrollView(showsIndicators: false) {
                                optionListContent
                            }
                            .frame(maxHeight: min(geo.size.height * 0.48, 340))
                        } else {
                            optionListContent
                        }
                    }
                    .padding(.horizontal, 14)

                    // 底部取消按钮（与上方选项处于同一对称垂直栈中，宽度 100% 对齐，绝不偏移）
                    Button {
                        triggerDismiss(action: nil)
                    } label: {
                        Text(cancelTitle)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundColor(.primary)
                            .frame(maxWidth: .infinity, minHeight: 50, alignment: .center)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Color(UIColor.tertiarySystemFill))
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(GnoixSheetScaleButtonStyle())
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 14)
                }
                .frame(maxWidth: min(geo.size.width - 24, 430))
                .background(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(Color(UIColor.secondarySystemGroupedBackground))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
                .shadow(color: Color.black.opacity(0.22), radius: 24, x: 0, y: 10)
                .padding(.horizontal, 12)
                .padding(.bottom, max(geo.safeAreaInsets.bottom, 12))
                .offset(y: isAppeared ? 0 : 48)
                .opacity(isAppeared ? 1.0 : 0.0)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .bottom)
        }
        .ignoresSafeArea()
        .onAppear {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isAppeared = true
            }
        }
    }

    @ViewBuilder
    private var optionListContent: some View {
        VStack(spacing: 8) {
            ForEach(items) { item in
                optionButton(for: item)
            }
        }
    }

    @ViewBuilder
    private func optionButton(for item: GnoixConfirmationItem) -> some View {
        let resolved = GnoixSheetIconResolver.resolve(
            title: item.title,
            explicitIcon: item.icon,
            explicitColor: item.iconColor,
            role: item.role
        )
        let isDestructive = (item.role == .destructive)

        Button {
            triggerDismiss(action: item)
        } label: {
            if isSingleDestructiveConfirm {
                // 单项确认按钮（居中高亮危险操作按钮，例如“清空日志”、“全部取消”）
                HStack(spacing: 8) {
                    Image(systemName: resolved.icon)
                        .font(.system(size: 15, weight: .bold))
                    Text(resolved.cleanTitle)
                        .font(.system(size: 15.5, weight: .bold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity, minHeight: 50, alignment: .center)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.red, Color.red.opacity(0.88)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .shadow(color: Color.red.opacity(0.25), radius: 8, x: 0, y: 4)
                )
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                // 多项功能/确认列表行（带左侧精致图标徽章、主副标题与右侧指示）
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(resolved.color.opacity(0.14))
                            .frame(width: 36, height: 36)
                        Image(systemName: resolved.icon)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(resolved.color)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(resolved.cleanTitle)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(isDestructive ? .red : .primary)
                            .multilineTextAlignment(.leading)

                        if let subtitle = item.subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                    }

                    Spacer(minLength: 6)

                    if item.isChecked {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(.accentColor)
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(isDestructive ? Color.red.opacity(0.45) : Color(UIColor.tertiaryLabel))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, item.subtitle == nil ? 9 : 11)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(isDestructive ? Color.red.opacity(0.10) : Color(UIColor.tertiarySystemGroupedBackground))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(isDestructive ? Color.red.opacity(0.18) : Color.primary.opacity(0.05), lineWidth: 0.5)
                )
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .buttonStyle(GnoixSheetScaleButtonStyle())
    }

    private func triggerDismiss(action: GnoixConfirmationItem?) {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()

        withAnimation(.easeOut(duration: 0.16)) {
            isAppeared = false
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            if let action {
                onSelect(action)
            } else {
                onCancel()
            }
        }
    }
}

private struct GnoixSheetScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .opacity(configuration.isPressed ? 0.86 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - 独立顶层悬浮窗口管理器（不干扰主窗口控制器层级与后续 DocumentPicker / Alert 弹出）

@MainActor
public final class GnoixConfirmationWindowManager {
    public static let shared = GnoixConfirmationWindowManager()
    private var overlayWindow: UIWindow?

    private init() {}

    public func present(
        title: String?,
        message: String?,
        headerIcon: String? = nil,
        headerTint: Color? = nil,
        items: [GnoixConfirmationItem],
        cancelTitle: String = "取消",
        onDismissed: (() -> Void)? = nil
    ) {
        dismissImmediately()

        let activeScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first

        guard let scene = activeScene else { return }

        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert - 1
        window.backgroundColor = .clear

        let sheetView = GnoixConfirmationSheetView(
            title: title,
            message: message,
            headerIcon: headerIcon,
            headerTint: headerTint,
            items: items,
            cancelTitle: cancelTitle,
            onSelect: { [weak self] selected in
                self?.dismissImmediately()
                onDismissed?()
                selected.action()
            },
            onCancel: { [weak self] in
                self?.dismissImmediately()
                onDismissed?()
            }
        )

        let hostingVC = UIHostingController(rootView: sheetView)
        hostingVC.view.backgroundColor = .clear
        window.rootViewController = hostingVC
        window.isHidden = false
        self.overlayWindow = window
    }

    public func dismissImmediately() {
        overlayWindow?.isHidden = true
        overlayWindow?.rootViewController = nil
        overlayWindow = nil
    }
}

// MARK: - SwiftUI View 修饰符 (.gnoixConfirmationDialog)

private struct GnoixConfirmationDialogModifier: ViewModifier {
    let title: String
    @Binding var isPresented: Bool
    let message: String?
    let headerIcon: String?
    let headerTint: Color?
    let cancelTitle: String
    let items: () -> [GnoixConfirmationItem]

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented) { presented in
                if presented {
                    GnoixConfirmationWindowManager.shared.present(
                        title: title,
                        message: message,
                        headerIcon: headerIcon,
                        headerTint: headerTint,
                        items: items(),
                        cancelTitle: cancelTitle,
                        onDismissed: {
                            if isPresented {
                                isPresented = false
                            }
                        }
                    )
                } else {
                    GnoixConfirmationWindowManager.shared.dismissImmediately()
                }
            }
    }
}

public extension View {
    /// 现代化底部确认列表弹窗修饰符（完美替代系统 `.confirmationDialog`）
    func gnoixConfirmationDialog(
        _ title: String,
        isPresented: Binding<Bool>,
        message: String? = nil,
        headerIcon: String? = nil,
        headerTint: Color? = nil,
        cancelTitle: String = "取消",
        items: @escaping () -> [GnoixConfirmationItem]
    ) -> some View {
        modifier(
            GnoixConfirmationDialogModifier(
                title: title,
                isPresented: isPresented,
                message: message,
                headerIcon: headerIcon,
                headerTint: headerTint,
                cancelTitle: cancelTitle,
                items: items
            )
        )
    }
}

// MARK: - UIKit 无缝替代控制器 (GnoixActionSheetController & GnoixSheetAction)

public final class GnoixSheetAction: NSObject {
    public let title: String?
    public let style: UIAlertAction.Style
    public let icon: String?
    public let subtitle: String?
    public var isChecked: Bool
    public let handler: ((GnoixSheetAction) -> Void)?

    public init(
        title: String?,
        style: UIAlertAction.Style = .default,
        icon: String? = nil,
        subtitle: String? = nil,
        isChecked: Bool = false,
        handler: ((GnoixSheetAction) -> Void)? = nil
    ) {
        self.title = title
        self.style = style
        self.icon = icon
        self.subtitle = subtitle
        self.isChecked = isChecked
        self.handler = handler
        super.init()
    }

    public override func setValue(_ value: Any?, forKey key: String) {
        if key == "checked", let boolVal = value as? Bool {
            self.isChecked = boolVal
        }
    }
}

public final class GnoixActionSheetController: UIViewController {
    private let sheetTitle: String?
    private let sheetMessage: String?
    private var actions: [GnoixSheetAction] = []

    public init(title: String?, message: String?, preferredStyle: UIAlertController.Style = .actionSheet) {
        self.sheetTitle = title
        self.sheetMessage = message
        super.init(nibName: nil, bundle: nil)
        self.modalPresentationStyle = .overFullScreen
        self.modalTransitionStyle = .crossDissolve
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func addAction(_ action: GnoixSheetAction) {
        actions.append(action)
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        let cancelAction = actions.first { $0.style == .cancel }
        let cancelTitle = cancelAction?.title ?? "取消"
        let nonCancelActions = actions.filter { $0.style != .cancel }

        let items: [GnoixConfirmationItem] = nonCancelActions.map { act in
            GnoixConfirmationItem(
                title: act.title ?? "",
                subtitle: act.subtitle,
                icon: act.icon,
                role: act.style == .destructive ? .destructive : nil,
                isChecked: act.isChecked,
                action: {
                    act.handler?(act)
                }
            )
        }

        let sheetView = GnoixConfirmationSheetView(
            title: sheetTitle,
            message: sheetMessage,
            headerIcon: nil,
            headerTint: nil,
            items: items,
            cancelTitle: cancelTitle,
            onSelect: { [weak self] selected in
                guard let self else {
                    selected.action()
                    return
                }
                self.dismiss(animated: false) {
                    selected.action()
                }
            },
            onCancel: { [weak self] in
                guard let self else {
                    cancelAction?.handler?(cancelAction!)
                    return
                }
                self.dismiss(animated: false) {
                    if let cancelAction {
                        cancelAction.handler?(cancelAction)
                    }
                }
            }
        )

        let hostingVC = UIHostingController(rootView: sheetView)
        hostingVC.view.backgroundColor = .clear
        addChild(hostingVC)
        view.addSubview(hostingVC.view)
        hostingVC.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hostingVC.view.topAnchor.constraint(equalTo: view.topAnchor),
            hostingVC.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hostingVC.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostingVC.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        hostingVC.didMove(toParent: self)
    }
}
