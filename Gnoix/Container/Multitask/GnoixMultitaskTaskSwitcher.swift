//
//  GnoixMultitaskTaskSwitcher.swift
//  Gnoix
//
//  多任务后台卡片切换器（仿 iPhone 原生堆叠式 App Switcher）：
//  - 真实 UIScrollView 驱动横向滑动（.normal 惯性减速 + 原生边缘回弹），丝滑跟手
//  - 卡片呈 iPhone 堆叠扇形排列：左侧旧卡片层层叠放并微缩，右侧新卡片平滑覆盖滑入
//  - 卡片保持应用原始 bounds 与比例，仅通过 center + transform 等比缩放，绝不修改 frame
//  - 顶部图标标题随堆叠位置智能淡隐，杜绝文字重叠；上滑卡片带震动反馈飞出关闭并平滑补位
//  - 底部 Dock 栏采用 .normal 顺滑惯性滚动，手指落在图标上也能直接流畅拖滑
//

import UIKit

extension Notification.Name {
    static let gnoixTaskSwitcherDidDismiss = Notification.Name("GnoixTaskSwitcherDidDismiss")
}

/// 切换器专用触控窗口：位于所有多任务窗口之上，保证客态应用完全收不到触摸
final class GnoixTaskSwitcherWindow: UIWindow {
    override var canBecomeKey: Bool { false }
}

/// 快照卡片双层容器：外层承载带固定 shadowPath 的轻量投影（零离屏渲染），内层负责圆角裁剪与细描边
private final class GnoixSwitcherSnapshotCardView: UIView {
    let clipView = UIView()
    private var lastShadowBounds: CGRect = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
        isUserInteractionEnabled = false

        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.42
        layer.shadowRadius = 18
        layer.shadowOffset = CGSize(width: 0, height: 10)

        clipView.backgroundColor = UIColor(white: 0.10, alpha: 1.0)
        clipView.layer.cornerRadius = 28
        clipView.layer.cornerCurve = .continuous
        clipView.layer.borderWidth = 0.5
        clipView.layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor
        clipView.clipsToBounds = true
        clipView.isUserInteractionEnabled = false
        clipView.frame = bounds
        clipView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(clipView)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds != lastShadowBounds, bounds.width > 1, bounds.height > 1 {
            lastShadowBounds = bounds
            layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: clipView.layer.cornerRadius).cgPath
        }
    }

    func setContent(_ subview: UIView) {
        for view in clipView.subviews { view.removeFromSuperview() }
        subview.frame = clipView.bounds
        subview.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        clipView.addSubview(subview)
    }

    func prepareForDismiss(cornerRadius: CGFloat) {
        clipView.layer.cornerRadius = cornerRadius
        clipView.layer.borderWidth = 0
        layer.shadowOpacity = 0
    }
}

/// 确保手指按在图标按钮上拖动时也能立即顺滑滚动，不卡滞
private final class GnoixSmoothScrollView: UIScrollView {
    override func touchesShouldCancel(in view: UIView) -> Bool {
        true
    }
}

struct GnoixSwitcherCardState {
    var bounds: CGRect
    var center: CGPoint
    var transform: CGAffineTransform
    var alpha: CGFloat
    var hidden: Bool
}

@MainActor
final class GnoixTaskSwitcherView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {

    var onDismiss: (() -> Void)?
    var onSelectSession: ((String) -> Void)?
    var onCloseSession: ((String) -> Void)?
    var onSelectApp: ((ContainerAppItem) -> Void)?
    var onHome: (() -> Void)?
    var onTerminateAll: (() -> Void)?

    /// 由宿主插入到卡片下方，负责毛玻璃与压暗
    let backgroundView = UIView()
    /// 卡片所在的宿主视图（卡片从未离开这棵视图树）
    weak var hostView: UIView?

    private let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterialDark))
    private let dimView = UIView()
    /// 透明的原生 UIScrollView，提供 100% 原生 iOS 惯性减速与边缘回弹来驱动堆叠卡片
    private let cardScroll = UIScrollView()
    private let dockGlass = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
    private let dockViewport = UIView()
    private let dockScroll = GnoixSmoothScrollView()
    private let homeButton = UIButton(type: .custom)
    private let dockFadeMask = CAGradientLayer()

    private(set) var cards: [GnoixFloatingWindowCardView] = []
    private var sessionIDs: [String] = []
    private var originalCenters: [CGPoint] = []
    private var originalTransforms: [CGAffineTransform] = []
    private var headerViews: [UIView] = []
    private let snapshotContainer = UIView()
    private var snapshotCards: [GnoixSwitcherSnapshotCardView] = []
    private var apps: [ContainerAppItem] = []
    private var lastRunningIDs: Set<String> = []
    private var pendingSnapshotImages: [String: UIImage] = [:]
    private var snapshotImages: [String: UIImage] = [:]
    private var snapshotTints: [String: UIColor] = [:]

    private var cardWidth: CGFloat = 250
    private var cardHeight: CGFloat = 520
    private var pageSpacing: CGFloat = 155
    private var cardTop: CGFloat = 100
    private let headerHeight: CGFloat = 32

    private var selectedIndex: Int = 0
    private var isDismissing = false
    private var isPresenting = false

    // 上滑关闭单张卡片手势状态
    private var swipingIndex: Int?
    private var swipePanGesture: UIPanGestureRecognizer!
    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func removeFromSuperview() {
        NotificationCenter.default.removeObserver(self)
        for card in cards { card.setSwitcherPlaceholder(false) }
        super.removeFromSuperview()
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupUI()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupUI() {
        // 使用肉眼不可见的非零 alpha 强制参与命中测试，防止触摸穿透到下层客态进程
        backgroundColor = UIColor(white: 0.0, alpha: 0.004)
        overrideUserInterfaceStyle = .dark
        // 切换器打开时让 VoiceOver 只停留在切换器窗口，不再遍历下层客态应用
        accessibilityViewIsModal = true

        backgroundView.backgroundColor = .clear
        blurView.frame = backgroundView.bounds
        blurView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        blurView.isUserInteractionEnabled = false
        backgroundView.addSubview(blurView)

        dimView.frame = backgroundView.bounds
        dimView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dimView.backgroundColor = UIColor.black.withAlphaComponent(0.28)
        dimView.isUserInteractionEnabled = false
        backgroundView.addSubview(dimView)

        // 原生横向滚动容器（不承载真实卡片子视图，只用其 contentOffset 实时驱动卡片矩阵）
        cardScroll.backgroundColor = .clear
        cardScroll.showsHorizontalScrollIndicator = false
        cardScroll.showsVerticalScrollIndicator = false
        cardScroll.alwaysBounceHorizontal = true
        cardScroll.alwaysBounceVertical = false
        cardScroll.isDirectionalLockEnabled = true
        cardScroll.contentInsetAdjustmentBehavior = .never
        cardScroll.decelerationRate = .normal
        cardScroll.delegate = self
        addSubview(cardScroll)

        // 静态快照卡片层：真实卡片在切换器打开期间隐藏，这里只合成静态图片
        snapshotContainer.backgroundColor = .clear
        snapshotContainer.isUserInteractionEnabled = false
        addSubview(snapshotContainer)

        dockGlass.layer.cornerRadius = 24
        dockGlass.layer.cornerCurve = .continuous
        dockGlass.clipsToBounds = true
        dockGlass.layer.borderWidth = 0.5
        dockGlass.layer.borderColor = UIColor.white.withAlphaComponent(0.16).cgColor
        dockGlass.isUserInteractionEnabled = false
        addSubview(dockGlass)

        dockViewport.backgroundColor = .clear
        dockViewport.clipsToBounds = true
        dockFadeMask.colors = [UIColor.clear.cgColor,
                               UIColor.black.cgColor,
                               UIColor.black.cgColor,
                               UIColor.clear.cgColor]
        dockFadeMask.locations = [0.0, 0.075, 0.925, 1.0]
        dockFadeMask.startPoint = CGPoint(x: 0.0, y: 0.5)
        dockFadeMask.endPoint = CGPoint(x: 1.0, y: 0.5)
        dockViewport.layer.mask = dockFadeMask
        addSubview(dockViewport)
        dockViewport.addSubview(dockScroll)

        setupHomeButton()
        dockScroll.showsHorizontalScrollIndicator = false
        dockScroll.showsVerticalScrollIndicator = false
        dockScroll.alwaysBounceHorizontal = true
        dockScroll.alwaysBounceVertical = false
        dockScroll.isDirectionalLockEnabled = true
        dockScroll.contentInsetAdjustmentBehavior = .never
        dockScroll.decelerationRate = .normal
        dockScroll.delaysContentTouches = false
        dockScroll.canCancelContentTouches = true

        // 仅响应向上拖动的关闭手势，与 cardScroll 横滑完全解耦
        swipePanGesture = UIPanGestureRecognizer(target: self, action: #selector(handleVerticalSwipe(_:)))
        swipePanGesture.delegate = self
        cardScroll.addGestureRecognizer(swipePanGesture)

        // 点按手势挂在外层而不是 UIScrollView：惯性减速中第一次点按只会停止滚动，
        // 挂在 scrollView 上会吞掉这次点击，表现为要连点两次才生效。
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)
    }

    // MARK: - 展示（仿 iPhone 堆叠弹性缩放入场）

    func present(cards: [GnoixFloatingWindowCardView],
                 snapshots: [UIImage?],
                 originalCenters: [CGPoint],
                 originalTransforms: [CGAffineTransform],
                 apps: [ContainerAppItem],
                 focusedID: String?) {
        self.cards = cards
        self.sessionIDs = cards.map { $0.session.id }
        pendingSnapshotImages.removeAll()
        self.originalCenters = originalCenters
        self.originalTransforms = originalTransforms
        self.apps = apps
        self.isPresenting = true

        if let focusedID, let idx = sessionIDs.firstIndex(of: focusedID) {
            selectedIndex = idx
        } else {
            selectedIndex = max(cards.count - 1, 0)
        }

        setNeedsLayout()
        layoutIfNeeded()
        buildDock()
        rebuildHeaders()
        rebuildSnapshotCards(snapshots: snapshots)
        syncCardScrollContentSize()

        // 切换器打开期间监听会话变化：客态崩溃 / 被系统回收 / 进入 PiP 时及时移除对应卡片与标题
        NotificationCenter.default.removeObserver(self, name: .gnoixMultitaskSessionsDidChange, object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(handleSessionsChanged),
                                               name: .gnoixMultitaskSessionsDidChange,
                                               object: nil)
        lastRunningIDs = Set(GnoixMultitaskManager.shared.sessions.filter { $0.isRunning }.map(\.id))

        let initialOffsetX = CGFloat(selectedIndex) * pageSpacing
        cardScroll.setContentOffset(CGPoint(x: initialOffsetX, y: 0), animated: false)

        // 背景模糊立刻生效，避免打开瞬间露出宿主容器页；压暗从半透明缓慢加深，让过渡更柔和
        blurView.alpha = 1
        dimView.alpha = 0.55
        dockGlass.alpha = 0
        dockViewport.alpha = 0
        homeButton.alpha = 0
        let dockShift = CGAffineTransform(translationX: 0, y: 24)
        dockGlass.transform = dockShift
        dockViewport.transform = dockShift
        homeButton.transform = dockShift

        let progress = currentProgress()
        for card in cards {
            // 真实卡片全部隐藏，切换器只显示静态快照，避免打开期间继续渲染远程场景
            card.isHidden = true
            card.alpha = 0
        }

        // 焦点卡片的快照从原窗口位置开始，缩进 deck；其余卡片固定 bounds + center/scale transform，
        // 避免滚动和动画过程中反复改变 bounds 触发子视图重绘
        let baseCardSize = CGSize(width: cardWidth, height: cardHeight)
        for (index, snapshot) in snapshotCards.enumerated() {
            let layout = deckLayout(for: index, progress: progress)
            if index == selectedIndex, index < cards.count, index < originalCenters.count {
                snapshot.transform = index < originalTransforms.count ? originalTransforms[index] : .identity
                snapshot.bounds = CGRect(origin: .zero, size: cards[index].bounds.size)
                snapshot.center = originalCenters[index]
                snapshot.alpha = 1
            } else {
                snapshot.transform = .identity
                snapshot.bounds = CGRect(origin: .zero, size: baseCardSize)
                snapshot.center = layout.center
                snapshot.transform = CGAffineTransform(scaleX: layout.scale, y: layout.scale)
                // 不做透明度过渡：其余卡片直接以最终不透明度出现，只动画位置与尺寸
                snapshot.alpha = layout.alpha
            }
            snapshot.isHidden = false
            snapshot.layer.zPosition = layout.zPosition
        }
        for header in headerViews {
            header.alpha = 0
        }

        // 入场使用纯 ease-out：弹簧即使阻尼很高，收尾也会有一点点回弹，
        // 与快照回填叠加时容易看成“最后抖一下”。ease-out 会干净地停在终点。
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0.01 : 0.46,
                       delay: 0,
                       options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]) {
            self.dimView.alpha = 1
            self.dockGlass.alpha = 1
            self.dockViewport.alpha = 1
            self.homeButton.alpha = 1
            self.dockGlass.transform = .identity
            self.dockViewport.transform = .identity
            self.homeButton.transform = .identity

            for (index, snapshot) in self.snapshotCards.enumerated() {
                let layout = self.deckLayout(for: index, progress: progress)
                snapshot.transform = .identity
                snapshot.bounds = CGRect(origin: .zero, size: baseCardSize)
                snapshot.center = layout.center
                snapshot.transform = CGAffineTransform(scaleX: layout.scale, y: layout.scale)
            }
            for (index, header) in self.headerViews.enumerated() {
                guard index < self.cards.count else { continue }
                let layout = self.deckLayout(for: index, progress: progress)
                header.frame = CGRect(x: layout.rect.minX,
                                      y: layout.rect.minY - self.headerHeight - 6,
                                      width: layout.rect.width,
                                      height: self.headerHeight)
                header.alpha = layout.headerAlpha
            }
        } completion: { _ in
            // 入场期间用户已经点了卡片/空白时，dismiss 已接管，不能再把 deck 布局盖回去
            guard !self.isDismissing else { return }
            self.isPresenting = false
            self.applyDeckLayout(animated: false)
            self.flushPendingSnapshotUpdates()
        }
    }

    /// 入场结束后再替换入场期间回传的快照，避免动画收尾时抖动
    private func flushPendingSnapshotUpdates() {
        guard !pendingSnapshotImages.isEmpty else { return }
        let pending = pendingSnapshotImages
        pendingSnapshotImages.removeAll()
        for (sessionID, image) in pending {
            guard let index = sessionIDs.firstIndex(of: sessionID) else { continue }
            applySnapshotImage(image, at: index)
        }
    }

    // MARK: - 关闭动画（选中卡片弹性放大回前台）

    func animateDismiss(targetSessionID: String?,
                        targetState: GnoixSwitcherCardState?,
                        completion: @escaping () -> Void) {
        guard !isDismissing else { return }
        isDismissing = true
        isPresenting = false
        // 停止正在惯性滚动的 scrollView
        cardScroll.setContentOffset(cardScroll.contentOffset, animated: false)

        let targetIndex = targetSessionID.flatMap { sessionIDs.firstIndex(of: $0) }
        if let idx = targetIndex, idx < cards.count {
            cards[idx].layer.zPosition = 600
        }

        // 非目标卡片立即隐藏：不做透明度过渡，也不能让它们停留在原位等动画结束。
        // 屏幕上只保留飞向落点的那一张快照。
        for (index, snapshot) in snapshotCards.enumerated() {
            if let targetIndex, index == targetIndex { continue }
            snapshot.isHidden = true
            snapshot.alpha = 0
        }
        for header in headerViews {
            header.isHidden = true
            header.alpha = 0
        }

        let dockShift = CGAffineTransform(translationX: 0, y: 20)
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0.01 : 0.26,
                       delay: 0,
                       usingSpringWithDamping: 0.92,
                       initialSpringVelocity: 0.3,
                       options: [.beginFromCurrentState]) {
            // 关键：背景模糊/压暗此时不能淡出，否则动画过程中会直接露出宿主容器列表页。
            // 背景保持到快照落位后，由宿主在最终阶段和快照一起揭掉。
            self.dockGlass.alpha = 0
            self.dockViewport.alpha = 0
            self.homeButton.alpha = 0
            self.dockGlass.transform = dockShift
            self.dockViewport.transform = dockShift
            self.homeButton.transform = dockShift
            for header in self.headerViews {
                header.alpha = 0
            }

            for (index, snapshot) in self.snapshotCards.enumerated() {
                if let targetIndex, index == targetIndex, let st = targetState, index < self.cards.count {
                    let size = self.cards[index].bounds.size
                    snapshot.transform = .identity
                    snapshot.bounds = CGRect(origin: .zero, size: size)
                    snapshot.center = st.center
                    // 圆角与真实卡片对齐并去掉描边与投影，避免回位时四周出现白边
                    snapshot.prepareForDismiss(cornerRadius: self.cards[index].layer.cornerRadius)
                    snapshot.alpha = 1
                }
            }
        } completion: { _ in
            completion()
        }
    }

    // MARK: - 仿 iPhone 堆叠卡片几何算法

    private struct DeckCardLayout {
        let center: CGPoint
        let scale: CGFloat
        let alpha: CGFloat
        let headerAlpha: CGFloat
        let zPosition: CGFloat
        let rect: CGRect
    }

    private func currentProgress() -> CGFloat {
        guard pageSpacing > 1 else { return 0 }
        return cardScroll.contentOffset.x / pageSpacing
    }

    private func baseScale(for index: Int) -> CGFloat {
        guard index < cards.count else { return 1 }
        let size = cards[index].bounds.size
        guard size.width > 1, size.height > 1 else { return 1 }
        return min(cardWidth / size.width, cardHeight / size.height)
    }

    private func deckLayout(for index: Int, progress: CGFloat) -> DeckCardLayout {
        let delta = CGFloat(index) - progress
        let centerY = cardTop + cardHeight / 2
        // 基准居中位置略偏右，给左侧堆叠露出的卡片留出自然呼吸空间（与 iPhone 原生后台一致）
        let baseX = bounds.midX + (cards.count > 1 ? min(bounds.width * 0.035, 14) : 0)

        let offsetX: CGFloat
        let scale: CGFloat
        let alpha: CGFloat
        let headerAlpha: CGFloat

        if delta <= 0 {
            // 左侧堆叠卡片：非线性收拢，越往左露边越紧凑并轻微缩小，呈扇形叠在下方
            let absD = -delta
            offsetX = -cardWidth * 0.34 * pow(absD, 0.76)
            scale = max(0.76, 1.0 - absD * 0.068)
            alpha = max(0.0, min(1.0, 1.0 - max(0, absD - 2.8) * 0.45))
            headerAlpha = max(0.0, min(1.0, 1.0 - max(0, absD - 0.55) * 1.1))
        } else {
            // 右侧新卡片：顺滑展开，滑动时从右侧叠加覆盖到前一张卡片之上
            offsetX = cardWidth * 0.88 * delta
            scale = min(1.03, 1.0 + delta * 0.015)
            alpha = max(0.0, min(1.0, 1.0 - max(0, delta - 1.5) * 0.7))
            headerAlpha = max(0.0, min(1.0, 1.0 - max(0, delta - 1.1) * 0.9))
        }

        let cx = baseX + offsetX
        let w = cardWidth * scale
        let h = cardHeight * scale
        let rect = CGRect(x: cx - w / 2, y: centerY - h / 2, width: w, height: h)
        // 索引越靠后（越新）层级越高，自然压在前一张卡片上方
        let zPos = CGFloat(index + 1) * 10

        return DeckCardLayout(center: CGPoint(x: cx, y: centerY),
                              scale: scale,
                              alpha: alpha,
                              headerAlpha: headerAlpha,
                              zPosition: zPos,
                              rect: rect)
    }

    private func cardTransform(for index: Int, depthScale: CGFloat, ty: CGFloat = 0) -> CGAffineTransform {
        let s = baseScale(for: index) * depthScale
        var t = CGAffineTransform(scaleX: s, y: s)
        t.ty = ty
        return t
    }

    private func applyDeckLayout(animated: Bool) {
        guard !cards.isEmpty else { return }
        let progress = currentProgress()
        let baseCardSize = CGSize(width: cardWidth, height: cardHeight)
        let apply = {
            for (index, card) in self.cards.enumerated() {
                if self.swipingIndex == index { continue }
                let layout = self.deckLayout(for: index, progress: progress)
                card.isHidden = true
                card.alpha = 0

                if index < self.snapshotCards.count {
                    let snapshot = self.snapshotCards[index]
                    // 仅在卡片基准尺寸变更（如旋转/分屏）时改 bounds，120Hz 滚动期间只做纯 GPU center + scale 变换
                    if snapshot.bounds.size != baseCardSize {
                        snapshot.transform = .identity
                        snapshot.bounds = CGRect(origin: .zero, size: baseCardSize)
                    }
                    snapshot.center = layout.center
                    snapshot.transform = CGAffineTransform(scaleX: layout.scale, y: layout.scale)
                    snapshot.alpha = layout.alpha
                    snapshot.isHidden = layout.alpha <= 0.02
                    if snapshot.layer.zPosition != layout.zPosition {
                        snapshot.layer.zPosition = layout.zPosition
                    }
                }

                if index < self.headerViews.count {
                    let header = self.headerViews[index]
                    header.frame = CGRect(x: layout.rect.minX,
                                          y: layout.rect.minY - self.headerHeight - 6,
                                          width: layout.rect.width,
                                          height: self.headerHeight)
                    header.alpha = layout.headerAlpha
                }
            }
        }
        if animated {
            UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0.01 : 0.34,
                           delay: 0,
                           usingSpringWithDamping: 0.88,
                           initialSpringVelocity: 0.3,
                           options: [.allowUserInteraction, .beginFromCurrentState],
                           animations: apply)
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            apply()
            CATransaction.commit()
        }
    }

    // MARK: - UIScrollViewDelegate（使用系统默认帧率驱动原生惯性）

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === cardScroll, !isPresenting, !isDismissing else { return }
        applyDeckLayout(animated: false)
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView,
                                   withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard scrollView === cardScroll, !cards.isEmpty, pageSpacing > 1 else { return }
        // 允许自然惯性继续滑移一段距离，但最终温柔停靠在最近的卡片槽位，避免卡在两张卡片正中间
        let maxOffsetX = CGFloat(max(cards.count - 1, 0)) * pageSpacing
        let rawTarget = min(max(targetContentOffset.pointee.x, 0), maxOffsetX)
        let nearest = round(rawTarget / pageSpacing)
        selectedIndex = min(max(Int(nearest), 0), cards.count - 1)
        targetContentOffset.pointee.x = CGFloat(selectedIndex) * pageSpacing
    }

    // MARK: - 底部 Dock

    private func setupHomeButton() {
        let buttonSide: CGFloat = 52
        let iconSide: CGFloat = 46
        homeButton.tag = -1
        homeButton.accessibilityLabel = "主页"
        homeButton.frame = CGRect(x: 0, y: 0, width: buttonSide, height: buttonSide)

        let homeCircle = UIView(frame: CGRect(x: (buttonSide - iconSide) / 2, y: (buttonSide - iconSide) / 2,
                                              width: iconSide, height: iconSide))
        homeCircle.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        homeCircle.layer.cornerRadius = iconSide * 0.24
        homeCircle.layer.cornerCurve = .continuous
        homeCircle.layer.borderWidth = 0.5
        homeCircle.layer.borderColor = UIColor.white.withAlphaComponent(0.18).cgColor
        homeCircle.isUserInteractionEnabled = false
        let homeIcon = UIImageView(image: UIImage(systemName: "house.fill"))
        homeIcon.tintColor = UIColor.white.withAlphaComponent(0.9)
        homeIcon.contentMode = .scaleAspectFit
        homeIcon.frame = CGRect(x: iconSide * 0.26, y: iconSide * 0.26, width: iconSide * 0.48, height: iconSide * 0.48)
        homeIcon.isUserInteractionEnabled = false
        homeCircle.addSubview(homeIcon)
        homeButton.addSubview(homeCircle)

        let homeTap = UITapGestureRecognizer(target: self, action: #selector(handleHomeTap))
        homeButton.addGestureRecognizer(homeTap)
        let homeLongPress = UILongPressGestureRecognizer(target: self, action: #selector(handleHomeLongPress(_:)))
        homeLongPress.minimumPressDuration = 0.55
        homeButton.addGestureRecognizer(homeLongPress)
        homeTap.require(toFail: homeLongPress)

        addSubview(homeButton)
    }

    /// 会话终止后刷新 Dock 运行点（卡片关闭动画结束后由宿主调用）
    func refreshDock() {
        buildDock()
    }

    @objc private func handleSessionsChanged() {
        reconcileSessions()
    }

    /// 切换器打开期间客态可能崩溃或被系统回收：把已不在会话列表中的卡片从 deck 里摘掉，
    /// 避免留下空卡位、标题和无法释放的卡片引用。
    private func reconcileSessions() {
        guard !isDismissing else { return }
        let manager = GnoixMultitaskManager.shared
        let liveIDs = Set(manager.sessions.filter {
            ($0.isRunning || $0.isTerminatedInBackground) && !$0.isInPiP && !$0.isLoading
        }.map(\.id))

        var removedAny = false
        var index = cards.count - 1
        while index >= 0 {
            let card = cards[index]
            if !liveIDs.contains(sessionIDs[index]) || card.superview == nil {
                card.alpha = 0
                card.isHidden = true
                if index < headerViews.count {
                    headerViews[index].removeFromSuperview()
                    headerViews.remove(at: index)
                }
                if index < snapshotCards.count {
                    snapshotCards[index].removeFromSuperview()
                    snapshotCards.remove(at: index)
                }
                cards.remove(at: index)
                sessionIDs.remove(at: index)
                if index < originalCenters.count { originalCenters.remove(at: index) }
                if index < originalTransforms.count { originalTransforms.remove(at: index) }
                removedAny = true
            }
            index -= 1
        }

        if removedAny {
            swipingIndex = nil
            selectedIndex = min(max(selectedIndex, 0), max(cards.count - 1, 0))
            syncCardScrollContentSize()
            let maxOffsetX = CGFloat(max(cards.count - 1, 0)) * pageSpacing
            let clampedX = min(max(cardScroll.contentOffset.x, 0), maxOffsetX)
            if abs(clampedX - cardScroll.contentOffset.x) > 0.5 {
                cardScroll.setContentOffset(CGPoint(x: clampedX, y: 0), animated: false)
            }
        }

        if removedAny, !isPresenting {
            applyDeckLayout(animated: false)
        }

        let runningIDsNow = Set(manager.sessions.filter { $0.isRunning }.map(\.id))
        if removedAny || runningIDsNow != lastRunningIDs {
            lastRunningIDs = runningIDsNow
            buildDock()
        }

        if cards.isEmpty {
            onDismiss?()
        }
    }

    private func buildDock() {
        for view in dockScroll.subviews { view.removeFromSuperview() }
        let buttonSide: CGFloat = 52
        let iconSide: CGFloat = 46
        let gap: CGFloat = 18
        let pad: CGFloat = 18
        let width = CGFloat(apps.count) * buttonSide + CGFloat(max(apps.count - 1, 0)) * gap
        let startX = max(pad, (dockScroll.bounds.width - width) / 2)
        dockScroll.contentSize = CGSize(width: max(width + startX * 2, dockScroll.bounds.width + 1), height: 74)

        let runningIDs = Set(GnoixMultitaskManager.shared.sessions.filter { $0.isRunning }.map { $0.id })
        for (index, app) in apps.enumerated() {
            let button = UIButton(type: .custom)
            button.tag = index
            button.frame = CGRect(x: startX + CGFloat(index) * (buttonSide + gap), y: 11, width: buttonSide, height: buttonSide)
            button.accessibilityLabel = app.name

            let icon = UIImageView(image: app.iconImage ?? UIImage(systemName: "app.fill"))
            icon.contentMode = .scaleAspectFill
            icon.layer.cornerRadius = iconSide * 0.24
            icon.layer.cornerCurve = .continuous
            icon.clipsToBounds = true
            icon.frame = CGRect(x: (buttonSide - iconSide) / 2, y: (buttonSide - iconSide) / 2, width: iconSide, height: iconSide)
            icon.isUserInteractionEnabled = false
            button.addSubview(icon)

            if runningIDs.contains(app.dataUUID) {
                let dot = UIView(frame: CGRect(x: icon.frame.maxX - 8, y: icon.frame.minY + 1, width: 7, height: 7))
                dot.backgroundColor = UIColor(red: 0.30, green: 0.82, blue: 0.42, alpha: 1)
                dot.layer.cornerRadius = 3.5
                dot.layer.borderWidth = 1.5
                dot.layer.borderColor = UIColor.black.withAlphaComponent(0.5).cgColor
                dot.isUserInteractionEnabled = false
                button.addSubview(dot)
            }

            button.addTarget(self, action: #selector(handleDockTap(_:)), for: .touchUpInside)
            dockScroll.addSubview(button)
        }
    }

    private func rebuildSnapshotCards(snapshots: [UIImage?]) {
        for view in snapshotCards { view.removeFromSuperview() }
        snapshotCards.removeAll()
        snapshotImages.removeAll()
        snapshotTints.removeAll()

        for (index, card) in cards.enumerated() {
            let container = GnoixSwitcherSnapshotCardView(frame: CGRect(origin: .zero, size: CGSize(width: cardWidth, height: cardHeight)))
            container.isHidden = true

            if index < snapshots.count, let image = snapshots[index] {
                if index < sessionIDs.count {
                    snapshotImages[sessionIDs[index]] = image
                }
                let imageView = UIImageView(image: image)
                imageView.contentMode = .scaleAspectFill
                imageView.clipsToBounds = true
                container.setContent(imageView)
            } else {
                let detail: String
                if card.session.isTerminatedInBackground {
                    detail = "应用已退出 · 轻点重新打开"
                } else if card.session.isMinimized {
                    detail = "已最小化 · 轻点恢复"
                } else {
                    detail = "静态预览"
                }
                let placeholder = GnoixSwitcherPlaceholderView(app: card.session.app, detail: detail)
                container.setContent(placeholder)
            }

            snapshotContainer.addSubview(container)
            snapshotCards.append(container)
        }
    }

    /// 某张卡片快照的主色（按需懒计算，避免打开切换器时在主线程批量绘制所有卡片）
    func averageColor(forSessionID sessionID: String) -> UIColor? {
        if let cached = snapshotTints[sessionID] {
            return cached
        }
        guard let image = snapshotImages[sessionID],
              let tint = Self.averageColor(of: image) else {
            return nil
        }
        snapshotTints[sessionID] = tint
        return tint
    }

    /// 客态进程回传的静态画面到达后原地替换（占位或旧快照），不打断当前滚动 / 堆叠状态
    func updateSnapshot(sessionID: String, image: UIImage) {
        guard let index = sessionIDs.firstIndex(of: sessionID), index < snapshotCards.count else { return }
        // 入场动画进行中替换子视图，会因为父视图 bounds 仍在动画而出现错位抖动，
        // 先排队，等入场结束、布局稳定后再替换
        if isPresenting {
            pendingSnapshotImages[sessionID] = image
            return
        }
        applySnapshotImage(image, at: index)
    }

    private func applySnapshotImage(_ image: UIImage, at index: Int) {
        guard index < snapshotCards.count else { return }
        let container = snapshotCards[index]
        if index < sessionIDs.count {
            let sid = sessionIDs[index]
            snapshotImages[sid] = image
            snapshotTints.removeValue(forKey: sid)
        }

        // 直接替换，不做透明度过渡
        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        container.setContent(imageView)
    }

    /// Dock 启动新应用：进入关闭态（忽略后续手势）并立即隐藏 deck，
    /// 但保留切换器窗口和背景，等新卡片就位后再由宿主收起。
    func prepareForLaunchDismissal() {
        isDismissing = true
        hideDeckImmediately()
        // 把背景（模糊 + 压暗）移到切换器窗口最上层，
        // 这样新应用卡片加载、旧卡片恢复都不会在背景后面被看见
        backgroundView.removeFromSuperview()
        blurView.alpha = 1
        dimView.alpha = 1
        backgroundView.frame = bounds
        backgroundView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backgroundView.alpha = 1
        addSubview(backgroundView)
    }

    /// 关闭切换器时立即隐藏整个 deck（不做透明度过渡），
    /// 背景由宿主继续淡出，卡片本身不会出现半透明状态。
    func hideDeckImmediately() {
        for snapshot in snapshotCards {
            snapshot.isHidden = true
            snapshot.alpha = 0
        }
        for header in headerViews {
            header.isHidden = true
            header.alpha = 0
        }
        dockGlass.alpha = 0
        dockViewport.alpha = 0
        homeButton.alpha = 0
    }

    private static func averageColor(of image: UIImage) -> UIColor? {
        guard let cg = image.cgImage else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = pixel.withUnsafeMutableBytes({ raw -> CGContext? in
            CGContext(data: raw.baseAddress, width: 1, height: 1,
                      bitsPerComponent: 8, bytesPerRow: 4, space: space, bitmapInfo: info)
        }) else { return nil }
        context.interpolationQuality = .medium
        context.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return UIColor(red: CGFloat(pixel[0]) / 255.0,
                       green: CGFloat(pixel[1]) / 255.0,
                       blue: CGFloat(pixel[2]) / 255.0,
                       alpha: 1)
    }

    private func rebuildHeaders() {
        for view in headerViews { view.removeFromSuperview() }
        headerViews.removeAll()

        for card in cards {
            let header = UIView(frame: .zero)
            header.backgroundColor = .clear
            header.isUserInteractionEnabled = false

            let icon = UIImageView(image: card.session.app.iconImage ?? UIImage(systemName: "app.fill"))
            icon.contentMode = .scaleAspectFill
            icon.layer.cornerRadius = 6
            icon.layer.cornerCurve = .continuous
            icon.clipsToBounds = true
            icon.frame = CGRect(x: 0, y: 4, width: 24, height: 24)
            header.addSubview(icon)

            let label = UILabel(frame: .zero)
            label.text = card.session.displayName
            label.font = .systemFont(ofSize: 14, weight: .semibold)
            label.textColor = UIColor.white.withAlphaComponent(0.94)
            label.lineBreakMode = .byTruncatingTail
            label.frame = CGRect(x: 32, y: 0, width: max(cardWidth - 32, 10), height: headerHeight)
            header.addSubview(label)

            // 放在 cardScroll 下方视觉层（或之上但禁用交互），确保不拦截触摸
            insertSubview(header, belowSubview: dockGlass)
            headerViews.append(header)
        }
    }

    // MARK: - 布局

    private func syncCardScrollContentSize() {
        let extra = CGFloat(max(cards.count - 1, 0)) * pageSpacing
        cardScroll.contentSize = CGSize(width: max(cardScroll.bounds.width + extra, cardScroll.bounds.width + 1),
                                        height: cardScroll.bounds.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 1, bounds.height > 1 else { return }

        let safe = hostView?.safeAreaInsets ?? safeAreaInsets
        let dockHeight: CGFloat = 74
        let dockBottom = bounds.height - max(safe.bottom, 14) - 8
        let dockY = dockBottom - dockHeight
        let dockFrame = CGRect(x: 14, y: dockY, width: bounds.width - 28, height: dockHeight)
        dockGlass.frame = dockFrame

        let homeSide: CGFloat = 52
        let homeInset: CGFloat = 14
        homeButton.frame = CGRect(x: dockFrame.minX + homeInset,
                                  y: dockFrame.midY - homeSide / 2,
                                  width: homeSide, height: homeSide)

        let scrollX = homeButton.frame.maxX + 8
        let scrollWidth = max(dockFrame.maxX - 14 - scrollX, 0)
        let scrollFrame = CGRect(x: scrollX, y: dockFrame.minY, width: scrollWidth, height: dockHeight)
        dockViewport.frame = scrollFrame
        dockScroll.frame = CGRect(origin: .zero, size: scrollFrame.size)
        dockFadeMask.frame = CGRect(origin: .zero, size: scrollFrame.size)
        backgroundView.frame = bounds

        // 交互层覆盖全屏：卡片区域可点选，Dock 下方/周围空白也能点击返回前台
        cardScroll.frame = bounds
        snapshotContainer.frame = bounds

        let top = max(safe.top, 20) + headerHeight + 12
        let bottom = dockY - 16
        let available = max(bottom - top, 240)

        // 仿 iPhone 后台卡片尺寸：宽度约占屏幕 68%，保持真机原始宽高比
        let screenAspect = bounds.width / max(bounds.height, 1)
        cardWidth = min(bounds.width * 0.68, available * 0.80 * screenAspect)
        cardHeight = min(cardWidth / max(screenAspect, 0.1), available * 0.84)
        cardWidth = cardHeight * screenAspect
        cardTop = top + (available - cardHeight) / 2
        pageSpacing = cardWidth * 0.62

        syncCardScrollContentSize()

        guard !isPresenting, !isDismissing else { return }

        // 旋转 / 折叠 / 分屏会改变 pageSpacing：把 contentOffset 按当前选中卡片重新对齐，
        // 否则 progress = oldOffset / newSpacing 不再是整数，当前卡片会漂到两张卡中间。
        if !cards.isEmpty, !cardScroll.isDragging, !cardScroll.isDecelerating {
            selectedIndex = min(max(selectedIndex, 0), cards.count - 1)
            let maxOffsetX = CGFloat(max(cards.count - 1, 0)) * pageSpacing
            let targetX = min(CGFloat(selectedIndex) * pageSpacing, maxOffsetX)
            if abs(cardScroll.contentOffset.x - targetX) > 0.5 {
                cardScroll.setContentOffset(CGPoint(x: targetX, y: 0), animated: false)
            }
        }

        applyDeckLayout(animated: false)
    }

    // MARK: - 命中测试与手势

    private func cardIndex(at pointInSelf: CGPoint) -> Int? {
        let progress = currentProgress()
        // 从高层级（最新）往低层级遍历，保证点中堆叠最上层或露边卡片都精准命中
        for index in (0..<cards.count).reversed() {
            let layout = deckLayout(for: index, progress: progress)
            guard layout.alpha > 0.05 else { continue }
            let headerRect = CGRect(x: layout.rect.minX,
                                    y: layout.rect.minY - headerHeight - 6,
                                    width: layout.rect.width,
                                    height: headerHeight)
            if layout.rect.contains(pointInSelf) || (layout.headerAlpha > 0.1 && headerRect.contains(pointInSelf)) {
                return index
            }
        }
        return nil
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === swipePanGesture {
            let v = swipePanGesture.velocity(in: self)
            // 仅在明显向上滑动且起点落在卡片上时接管，避免干扰横向惯性滑动
            guard v.y < 0, abs(v.y) > abs(v.x) * 1.15 else { return false }
            let loc = swipePanGesture.location(in: self)
            return cardIndex(at: loc) != nil
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var view: UIView? = touch.view
        while let current = view {
            if current === dockScroll || current === dockViewport || current is UIControl { return false }
            view = current.superview
        }
        return true
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        // 入场动画期间也允许点击：animateDismiss 会立即接管并把入场收尾，不再让第一次点击落空
        guard !isDismissing else { return }
        let point = gesture.location(in: self)
        if let index = cardIndex(at: point) {
            selectedIndex = index
            onSelectSession?(sessionIDs[index])
        } else {
            onDismiss?()
        }
    }

    @objc private func handleDockTap(_ sender: UIButton) {
        guard sender.tag >= 0, sender.tag < apps.count else { return }
        onSelectApp?(apps[sender.tag])
    }

    @objc private func handleHomeTap() {
        onHome?()
    }

    @objc private func handleHomeLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        onTerminateAll?()
    }

    @objc private func handleVerticalSwipe(_ gesture: UIPanGestureRecognizer) {
        guard !isDismissing, !isPresenting, !cards.isEmpty else { return }
        let translation = gesture.translation(in: self)
        let velocity = gesture.velocity(in: self)

        switch gesture.state {
        case .began:
            if let index = cardIndex(at: gesture.location(in: self)) {
                swipingIndex = index
                cards[index].layer.zPosition = 500
                if index < snapshotCards.count {
                    snapshotCards[index].layer.zPosition = 500
                }
                // 取消已经开始的横向滚动，避免纵向关闭时卡片继续横向滑
                cardScroll.panGestureRecognizer.isEnabled = false
                cardScroll.panGestureRecognizer.isEnabled = true
            }

        case .changed:
            guard let index = swipingIndex, index < cards.count, index < snapshotCards.count else { return }
            let layout = deckLayout(for: index, progress: currentProgress())
            let dy = min(0, translation.y)
            let snapshot = snapshotCards[index]
            // 保留当前堆叠缩放比例再叠加上滑位移，避免在左侧微缩卡上起拖时尺寸突然跳变
            snapshot.transform = CGAffineTransform(translationX: 0, y: dy * 0.95)
                .scaledBy(x: layout.scale, y: layout.scale)
            snapshot.alpha = max(0.12, layout.alpha * (1 + dy / 520))
            if index < headerViews.count {
                headerViews[index].alpha = max(0, layout.headerAlpha * (1 + dy / 280))
            }

        case .ended, .cancelled:
            guard let index = swipingIndex, index < cards.count else {
                swipingIndex = nil
                return
            }
            swipingIndex = nil
            let shouldClose = (translation.y < -95 || velocity.y < -560) && translation.y < -20
            if shouldClose {
                closeCard(at: index)
            } else {
                applyDeckLayout(animated: true)
            }

        default:
            swipingIndex = nil
        }
    }

    private func closeCard(at index: Int) {
        guard index < cards.count else { return }
        let header = index < headerViews.count ? headerViews[index] : nil
        let snapshot = index < snapshotCards.count ? snapshotCards[index] : nil
        let id = sessionIDs[index]

        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        let flyScale = deckLayout(for: index, progress: currentProgress()).scale
        // 1. 静态快照卡向上飞出淡出
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0.01 : 0.24,
                       delay: 0,
                       options: [.curveEaseIn]) {
            snapshot?.transform = CGAffineTransform(translationX: 0, y: -self.bounds.height * 0.82)
                .scaledBy(x: flyScale, y: flyScale)
            snapshot?.alpha = 0
            header?.alpha = 0
        } completion: { _ in
            header?.removeFromSuperview()
            snapshot?.removeFromSuperview()
        }

        // 2. 立即从列表移除，更新 UIScrollView 范围并让其余卡片平滑补位
        cards.remove(at: index)
        sessionIDs.remove(at: index)
        if index < headerViews.count { headerViews.remove(at: index) }
        if index < snapshotCards.count { snapshotCards.remove(at: index) }
        if index < originalCenters.count { originalCenters.remove(at: index) }
        if index < originalTransforms.count { originalTransforms.remove(at: index) }

        syncCardScrollContentSize()
        let maxOffsetX = CGFloat(max(cards.count - 1, 0)) * pageSpacing
        let clampedX = min(max(cardScroll.contentOffset.x, 0), maxOffsetX)
        if abs(clampedX - cardScroll.contentOffset.x) > 0.5 {
            cardScroll.setContentOffset(CGPoint(x: clampedX, y: 0), animated: true)
        }
        selectedIndex = min(selectedIndex, max(cards.count - 1, 0))

        applyDeckLayout(animated: true)
        // 立即通知宿主移除恢复快照并安排延迟终止；deferred terminate 不会覆盖飞出动画
        onCloseSession?(id)

        if cards.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { [weak self] in
                self?.onDismiss?()
            }
        }
    }
}
