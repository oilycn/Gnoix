//
//  GnoixToastCenter.swift
//  Gnoix
//
//  全局气泡通知中心：
//  - 成功类提示（软件安装 / 沙盒操作 / 续签 / 导入等）以顶部气泡展示，自动消失，无需手动点击确认
//  - 使用独立透明穿透 UIWindow 承载，可覆盖在弹窗 / Sheet 之上且不阻断底层交互
//

import SwiftUI
import UIKit
import Combine

public struct GnoixToastItem: Identifiable, Equatable {
    public let id: UUID
    public let title: String
    public let message: String
    public let isSuccess: Bool
    public let duration: TimeInterval
}

@MainActor
public final class GnoixToastCenter: ObservableObject {
    public static let shared = GnoixToastCenter()

    @Published public private(set) var current: GnoixToastItem?
    private var dismissWorkItem: DispatchWorkItem?
    private var windowController = GnoixToastWindowController()
    private var cancellable: AnyCancellable?
    private var isStarted = false

    private init() {}

    /// 在应用启动后调用一次：接入气泡宿主窗口并监听展示状态
    public func startIfNeeded() {
        guard !isStarted else { return }
        isStarted = true
        cancellable = $current
            .receive(on: DispatchQueue.main)
            .sink { [weak self] item in
                self?.windowController.update(item: item)
            }
    }

    /// 展示成功气泡（自动消失，无需点击确认）
    public func showSuccess(_ message: String, title: String = "操作成功", duration: TimeInterval? = nil) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let autoDuration = duration ?? min(4.6, max(2.4, 1.9 + Double(trimmed.count) * 0.045))
        show(GnoixToastItem(id: UUID(), title: title, message: trimmed, isSuccess: true, duration: autoDuration))
    }

    /// 展示普通提示气泡（非成功类场景可选；color 为橙色提示样式）
    public func showNotice(_ message: String, title: String = "提示", isSuccess: Bool = false, duration: TimeInterval? = nil) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let autoDuration = duration ?? min(5.0, max(2.8, 2.0 + Double(trimmed.count) * 0.05))
        show(GnoixToastItem(id: UUID(), title: title, message: trimmed, isSuccess: isSuccess, duration: autoDuration))
    }

    private func show(_ item: GnoixToastItem) {
        dismissWorkItem?.cancel()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            current = item
        }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.current?.id == item.id else { return }
                self.dismiss(id: item.id)
            }
        }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + item.duration, execute: work)
    }

    public func dismiss(id: UUID? = nil) {
        if let id, current?.id != id { return }
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        withAnimation(.easeOut(duration: 0.2)) {
            current = nil
        }
    }

    /// 根据文案判断是否为成功类提示（沿用“成功/🎉”约定并补充常见成功句式，明确失败语义优先排除）
    nonisolated public static func isSuccessMessage(_ message: String) -> Bool {
        let msg = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !msg.isEmpty else { return false }
        // 明确失败/警示语义优先判定（如“签名已完成，但写入桌面失败”“未能成功运行”）
        let failureTokens = [
            "失败", "错误", "无法", "未能", "未成功", "未找到", "找不到", "未检测", "未包含",
            "未完成", "未通过", "未建立", "未对齐", "未读取", "未导入", "未安装", "未在",
            "未开启", "未就绪", "未生效", "异常", "缺少", "受保护", "受限", "取消", "无效", "不存在", "不支持"
        ]
        if failureTokens.contains(where: { msg.contains($0) }) {
            return false
        }
        if msg.contains("🎉") || msg.contains("✅") || msg.contains("成功") {
            return true
        }
        let successTokens = [
            "已完成", "已安装", "已导入", "已添加", "已修复", "已撤销", "已重置", "已保存",
            "已导出", "已同步", "已移除", "已彻底", "已更新", "已生成", "已启动", "已为",
            "已暂存", "已覆盖", "已重签", "已写入", "已检查并修复", "已识别", "已接收", "已收到",
            "已退出", "已从", "已自动识别"
        ]
        return successTokens.contains(where: { msg.contains($0) })
    }
}

// MARK: - 独立穿透窗口承载

@MainActor
private final class GnoixToastWindowController {
    private var window: UIWindow?

    func update(item: GnoixToastItem?) {
        guard item != nil else {
            // 等待退场动画结束后再隐藏窗口
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { [weak self] in
                guard GnoixToastCenter.shared.current == nil else { return }
                self?.window?.isHidden = true
            }
            return
        }
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }

        if window == nil || window?.windowScene !== scene {
            window?.isHidden = true
            let toastWindow = GnoixToastWindow(windowScene: scene)
            toastWindow.windowLevel = UIWindow.Level.alert + 1
            toastWindow.backgroundColor = .clear
            toastWindow.rootViewController = GnoixToastRootViewController()
            window = toastWindow
        }
        window?.isHidden = false
        UIAccessibility.post(notification: .announcement, argument: "\(item?.title ?? "")：\(item?.message ?? "")")
    }
}

private final class GnoixToastWindow: UIWindow {
    override var canBecomeKey: Bool { false }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        // 命中空白根视图时穿透到底层窗口，仅气泡区域接管触摸
        if hit === rootViewController?.view { return nil }
        return hit
    }
}

@MainActor
private final class GnoixToastRootViewController: UIViewController {
    private var hosting: UIHostingController<GnoixToastBubbleView>?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        let host = UIHostingController(rootView: GnoixToastBubbleView())
        host.view.backgroundColor = .clear
        host.sizingOptions = .intrinsicContentSize
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        let fittingWidth = host.view.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -24)
        fittingWidth.priority = UILayoutPriority(750)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
            host.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            host.view.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 12),
            host.view.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -12),
            host.view.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
            fittingWidth,
        ])
        host.didMove(toParent: self)
        hosting = host
    }
}

private struct GnoixToastBubbleView: View {
    @ObservedObject private var center = GnoixToastCenter.shared

    var body: some View {
        Group {
            if let item = center.current {
                bubble(item)
                    .onTapGesture { center.dismiss() }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.84), value: center.current?.id)
    }

    @ViewBuilder
    private func bubble(_ item: GnoixToastItem) -> some View {
        let tint: Color = item.isSuccess ? .green : .orange
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: item.isSuccess ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 21, weight: .semibold))
                .foregroundColor(tint)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.primary)
                Text(item.message)
                    .font(.system(size: 12.5))
                    .foregroundColor(.secondary)
                    .lineLimit(6)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color(UIColor.secondarySystemGroupedBackground).opacity(0.90))
                )
                .shadow(color: Color.black.opacity(0.18), radius: 14, x: 0, y: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(tint.opacity(0.30), lineWidth: 0.8)
        )
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.title)：\(item.message)")
    }
}
