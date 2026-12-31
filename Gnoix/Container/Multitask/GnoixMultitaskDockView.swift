//
//  GnoixMultitaskDockView.swift
//  Gnoix
//
//  多任务侧边微珠抽屉、点击遮罩、垂直缩放滑块面板与边缘弧形微光视图
//

import UIKit

// MARK: - 侧边微珠抽屉与多任务中心 (对齐 LCFloatingMenu 侧边微珠，集成快速启动与多任务切换)

final class GnoixDockTileGestureTarget: NSObject {
    private let action: () -> Void
    init(action: @escaping () -> Void) {
        self.action = action
    }
    @objc func handleGesture(_ gesture: UIGestureRecognizer) {
        if gesture.state == .began {
            action()
        }
    }
}
private var gnoixDockTileActionKey: UInt8 = 0

@MainActor
final class GnoixMultitaskDockView: UIView {
    var onSelectSession: ((String) -> Void)?
    var onMinimizeFocused: ((String) -> Void)?
    var onToggleMaximizeFocused: ((String) -> Void)?
    var onScaleButtonTapped: ((String, UIButton) -> Void)?
    var onToggleKeepAliveFocused: ((String) -> Void)?
    var onTogglePiPFocused: ((String) -> Void)?
    var onCloseFocused: ((String) -> Void)?
    var onTerminateAll: (() -> Void)?
    var onToggleCollapse: (() -> Void)?
    var onFoldToStrip: (() -> Void)?
    var onRevealFromEdge: (() -> Void)?
    var onUserInteraction: (() -> Void)?
    var onReturnHome: (() -> Void)?
    var onLaunchApp: ((ContainerAppItem) -> Void)?

    var activeScaleSessionID: String? {
        didSet {
            if activeScaleSessionID != oldValue {
                updateScaleButtonAppearance()
            }
        }
    }
    private weak var currentScaleButton: UIButton?

    private let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
    private let stackView = UIStackView()
    private let appsScrollView = UIScrollView()
    private let appsStackView = UIStackView()
    private var appsScrollHeightConstraint: NSLayoutConstraint?
    private let stripGrabberView = UIView()
    private let edgeRevealButton = UIButton(type: .custom)
    private var beadLongPressGesture: UILongPressGestureRecognizer?
    private var currentSessions: [GnoixMultitaskSession] = []
    private var focusedSession: GnoixMultitaskSession?

    private static let expandedContentWidth: CGFloat = 164.0
    private static let expandedTotalWidth: CGFloat = 184.0
    private static let contentInsetH: CGFloat = 10.0
    private static let contentInsetV: CGFloat = 10.0
    private static let homeButtonHeight: CGFloat = 42.0
    private static let bottomActionHeight: CGFloat = 34.0
    private static let stackSpacing: CGFloat = 8.0
    private static let appRowHeight: CGFloat = 44.0
    private static let appRowSpacing: CGFloat = 6.0

    private var lastAvailableCanvasHeight: CGFloat?
    private var lastSafeAreaTop: CGFloat = 0
    private var lastSafeAreaBottom: CGFloat = 0

    func updateCanvasMetrics(canvasHeight: CGFloat, safeTop: CGFloat, safeBottom: CGFloat) {
        lastAvailableCanvasHeight = canvasHeight
        lastSafeAreaTop = safeTop
        lastSafeAreaBottom = safeBottom
        refreshAppsScrollHeight()
        invalidateIntrinsicContentSize()
    }

    private func computeFixedElementsHeight() -> CGFloat {
        let paddingV: CGFloat = Self.contentInsetV * 2.0
        let topBarH: CGFloat = Self.homeButtonHeight
        let bottomActionsH: CGFloat = Self.bottomActionHeight
        let hasApps = !currentSessions.isEmpty
        // 3x 屏下 0.5pt 分割线在像素对齐时会上取整至 ~0.67pt，按每条 1.0pt 预留，杜绝底部像素裁切
        let dividersH: CGFloat = hasApps ? 2.0 : 1.0
        // stackView 项数：有应用时 5 项 (4 个 spacing)；无应用时 3 项 (2 个 spacing)
        let spacingCount: CGFloat = hasApps ? 4.0 : 2.0
        let totalSpacing: CGFloat = spacingCount * Self.stackSpacing
        return ceil(paddingV + topBarH + bottomActionsH + dividersH + totalSpacing)
    }

    private func computeClampedAppsHeight(canvasHeight: CGFloat, safeTop: CGFloat, safeBottom: CGFloat) -> CGFloat {
        let appsCount = currentSessions.count
        guard appsCount > 0 else { return 0 }

        let naturalAppsH = CGFloat(appsCount) * Self.appRowHeight + CGFloat(max(appsCount - 1, 0)) * Self.appRowSpacing
        let fixedH = computeFixedElementsHeight()
        let availableScreenH = max(canvasHeight - safeTop - safeBottom - 24.0, fixedH + Self.appRowHeight)
        let maxAllowedAppsH = max(availableScreenH - fixedH, Self.appRowHeight)
        return ceil(min(naturalAppsH, min(maxAllowedAppsH, 320.0)))
    }

    private func refreshAppsScrollHeight() {
        let canvasH = lastAvailableCanvasHeight ?? (superview?.bounds.height ?? UIScreen.main.bounds.height)
        let clampedH = computeClampedAppsHeight(canvasHeight: canvasH, safeTop: lastSafeAreaTop, safeBottom: lastSafeAreaBottom)

        let appsCount = currentSessions.count
        let naturalAppsH = CGFloat(appsCount) * Self.appRowHeight + CGFloat(max(appsCount - 1, 0)) * Self.appRowSpacing

        appsScrollView.isScrollEnabled = (naturalAppsH > clampedH + 1.0)
        if let constraint = appsScrollHeightConstraint {
            constraint.constant = clampedH
        } else {
            let c = appsScrollView.heightAnchor.constraint(equalToConstant: clampedH)
            // 使用 defaultHigh (750)：即便极端横屏或窗口高度紧缩，也优先收缩应用滚动区，绝不裁切底部操作栏
            c.priority = .defaultHigh
            c.isActive = true
            appsScrollHeightConstraint = c
        }
    }

    var isPinnedRight: Bool = true {
        didSet {
            if isPinnedRight != oldValue {
                setNeedsLayout()
            }
        }
    }

    var isEdgeSwipeMode: Bool = true {
        didSet {
            if isEdgeSwipeMode != oldValue {
                syncEdgeVisualState()
            }
        }
    }

    var isEdgeHidden: Bool = true {
        didSet {
            syncEdgeVisualState()
        }
    }

    func cancelEdgeRevealTracking() {
        edgeRevealButton.cancelTracking(with: nil)
        edgeRevealButton.isHighlighted = false
    }

    private func syncEdgeVisualState() {
        let showBead = !isEdgeSwipeMode && isEdgeHidden
        if !showBead {
            edgeRevealButton.cancelTracking(with: nil)
            edgeRevealButton.isHighlighted = false
        }
        blurView.isHidden = showBead
        edgeRevealButton.isHidden = !showBead
        edgeRevealButton.isUserInteractionEnabled = showBead
        stripGrabberView.isHidden = !showBead
        stackView.isHidden = showBead
        if showBead {
            applyBeadStyle(GnoixMultitaskManager.shared.beadStyle)
            applyTriggerGuard()
        }
        updateDockOpacityAndShadow()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    func applyBeadStyle(_ style: GnoixBeadStyle) {
        stripGrabberView.layer.sublayers?.filter { $0.name == "gnoixBeadGrad" }.forEach { $0.removeFromSuperlayer() }
        stripGrabberView.layer.borderWidth = 0.0
        switch style {
        case .minimalLine:
            stripGrabberView.backgroundColor = UIColor.white.withAlphaComponent(0.84)
            stripGrabberView.layer.cornerRadius = 2.25
        case .glassCapsule:
            stripGrabberView.backgroundColor = UIColor(white: 0.14, alpha: 0.62)
            stripGrabberView.layer.cornerRadius = 6.0
        case .neonGlow:
            stripGrabberView.backgroundColor = .clear
            stripGrabberView.layer.cornerRadius = 3.0
            let grad = CAGradientLayer()
            grad.name = "gnoixBeadGrad"
            grad.frame = stripGrabberView.bounds.isEmpty ? CGRect(x: 0, y: 0, width: 6, height: 42) : stripGrabberView.bounds
            grad.colors = [UIColor.systemCyan.cgColor, UIColor.systemPurple.cgColor]
            grad.startPoint = CGPoint(x: 0.5, y: 0)
            grad.endPoint = CGPoint(x: 0.5, y: 1)
            grad.cornerRadius = 3.0
            stripGrabberView.layer.insertSublayer(grad, at: 0)
        case .obsidianDot:
            stripGrabberView.backgroundColor = UIColor(white: 0.08, alpha: 0.80)
            stripGrabberView.layer.cornerRadius = 9.0
        case .auroraPill:
            stripGrabberView.backgroundColor = .clear
            stripGrabberView.layer.cornerRadius = 5.0
            let grad = CAGradientLayer()
            grad.name = "gnoixBeadGrad"
            grad.frame = stripGrabberView.bounds.isEmpty ? CGRect(x: 0, y: 0, width: 10, height: 40) : stripGrabberView.bounds
            grad.colors = [
                UIColor(red: 0.30, green: 0.65, blue: 1.0, alpha: 0.85).cgColor,
                UIColor(red: 0.58, green: 0.40, blue: 1.0, alpha: 0.85).cgColor
            ]
            grad.startPoint = CGPoint(x: 0, y: 0)
            grad.endPoint = CGPoint(x: 1, y: 1)
            grad.cornerRadius = 5.0
            stripGrabberView.layer.insertSublayer(grad, at: 0)
        }
        setNeedsLayout()
    }

    func resetContentVisibility() {
        stackView.alpha = 1.0
        for v in stackView.arrangedSubviews {
            v.alpha = 1.0
            v.transform = .identity
        }
        for v in appsStackView.arrangedSubviews {
            v.alpha = 1.0
            v.transform = .identity
        }
    }

    /// 展开态灵动岛式错落级联浮现动效
    func animateContentRevealCascade() {
        stackView.alpha = 1.0
        var items: [UIView] = []
        for v in stackView.arrangedSubviews {
            if v === appsScrollView {
                items.append(contentsOf: appsStackView.arrangedSubviews)
            } else {
                items.append(v)
            }
        }
        let slideOffset: CGFloat = (isPinnedRight || isEdgeSwipeMode) ? 10 : -10
        for (idx, item) in items.enumerated() {
            item.alpha = 0.0
            item.transform = CGAffineTransform(translationX: slideOffset, y: 0).scaledBy(x: 0.90, y: 0.90)
            let delay = min(Double(idx) * 0.018, 0.12)
            UIView.animate(
                withDuration: 0.30,
                delay: delay,
                usingSpringWithDamping: 0.78,
                initialSpringVelocity: 0.7,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                item.alpha = 1.0
                item.transform = .identity
            }
        }
    }

    /// 收缩态内容轻快淡出，消除硬切感
    func animateContentFadeOutForCollapse() {
        UIView.animate(withDuration: 0.14, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.stackView.alpha = 0.0
        }
    }

    private func updateGlassBorderColor() {
        blurView.layer.borderColor = UIColor { tc in
            tc.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.20)
                : UIColor.black.withAlphaComponent(0.08)
        }.cgColor
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateGlassBorderColor()
    }
    var collapsedAlpha: CGFloat = 0.8 {
        didSet {
            updateDockOpacityAndShadow()
        }
    }
    private let hapticLight = UIImpactFeedbackGenerator(style: .light)
    private let hapticMedium = UIImpactFeedbackGenerator(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 22
        layer.cornerCurve = .continuous
        layer.borderWidth = 0
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.24
        layer.shadowRadius = 14
        layer.shadowOffset = CGSize(width: 0, height: 6)

        blurView.layer.cornerRadius = 22
        blurView.layer.cornerCurve = .continuous
        blurView.layer.borderWidth = 0.5
        blurView.clipsToBounds = true
        updateGlassBorderColor()
        addSubview(blurView)

        stackView.axis = .vertical
        stackView.alignment = .fill
        stackView.spacing = 8
        blurView.contentView.addSubview(stackView)

        appsScrollView.showsVerticalScrollIndicator = false
        appsScrollView.showsHorizontalScrollIndicator = false
        appsScrollView.bounces = true
        appsScrollView.alwaysBounceVertical = false
        appsScrollView.translatesAutoresizingMaskIntoConstraints = false
        appsStackView.axis = .vertical
        appsStackView.alignment = .fill
        appsStackView.spacing = Self.appRowSpacing
        appsStackView.translatesAutoresizingMaskIntoConstraints = false
        appsScrollView.addSubview(appsStackView)

        NSLayoutConstraint.activate([
            appsStackView.topAnchor.constraint(equalTo: appsScrollView.contentLayoutGuide.topAnchor),
            appsStackView.bottomAnchor.constraint(equalTo: appsScrollView.contentLayoutGuide.bottomAnchor),
            appsStackView.leadingAnchor.constraint(equalTo: appsScrollView.contentLayoutGuide.leadingAnchor),
            appsStackView.trailingAnchor.constraint(equalTo: appsScrollView.contentLayoutGuide.trailingAnchor),
            appsStackView.widthAnchor.constraint(equalTo: appsScrollView.frameLayoutGuide.widthAnchor),
            appsScrollView.widthAnchor.constraint(equalToConstant: Self.expandedContentWidth),
        ])

        // 苹果 Home Indicator 同款极简贴边光条（折叠微珠态直接呈现，无冗余灰框）
        stripGrabberView.backgroundColor = UIColor.white.withAlphaComponent(0.82)
        stripGrabberView.layer.cornerRadius = 2.25
        stripGrabberView.layer.cornerCurve = .continuous
        stripGrabberView.layer.shadowColor = UIColor.black.cgColor
        stripGrabberView.layer.shadowOpacity = 0.36
        stripGrabberView.layer.shadowRadius = 3.5
        stripGrabberView.layer.shadowOffset = .zero
        stripGrabberView.isHidden = true
        stripGrabberView.isUserInteractionEnabled = false
        addSubview(stripGrabberView)

        edgeRevealButton.backgroundColor = .clear
        edgeRevealButton.isHidden = true
        stackView.isHidden = false
        edgeRevealButton.addAction(UIAction { [weak self] _ in
            guard GnoixMultitaskManager.shared.sidebarTriggerGuard == .standard else { return }
            // 仅在「灵敏」模式下允许轻点即呼出；推荐与严格模式需长按或明确内滑
            self?.onRevealFromEdge?()
        }, for: .touchUpInside)
        let beadLongPress = UILongPressGestureRecognizer(target: self, action: #selector(handleBeadLongPress(_:)))
        beadLongPress.minimumPressDuration = 0.35
        edgeRevealButton.addGestureRecognizer(beadLongPress)
        self.beadLongPressGesture = beadLongPress
        applyTriggerGuard()
        addSubview(edgeRevealButton)
    }

    @objc private func handleBeadLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        guard !isEdgeSwipeMode, isEdgeHidden else { return }
        onRevealFromEdge?()
    }

    func applyTriggerGuard() {
        let guardMode = GnoixMultitaskManager.shared.sidebarTriggerGuard
        switch guardMode {
        case .standard:
            beadLongPressGesture?.isEnabled = false
        case .balanced:
            beadLongPressGesture?.minimumPressDuration = 0.35
            beadLongPressGesture?.isEnabled = true
        case .strict:
            beadLongPressGesture?.minimumPressDuration = 0.45
            beadLongPressGesture?.isEnabled = true
        }
        setNeedsLayout()
    }

    private func setupPulseAnimation() {
        stripGrabberView.layer.removeAnimation(forKey: "beadPulse")
    }

    private func updateDockOpacityAndShadow() {
        stripGrabberView.layer.removeAnimation(forKey: "beadPulse")
        layer.shadowOpacity = isEdgeHidden ? 0.0 : 0.28
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setCollapsed(_ collapsed: Bool) {
        if isEdgeHidden != collapsed {
            isEdgeHidden = collapsed
        }
    }

    func update(sessions: [GnoixMultitaskSession], focusedSession: GnoixMultitaskSession?) {
        currentSessions = sessions
        self.focusedSession = focusedSession
        rebuildStackContents()
    }

    private func updateScaleButtonAppearance() {
        guard let btn = currentScaleButton, let focused = focusedSession else { return }
        let isScaled = abs(focused.scaleRatio - 1.0) >= 0.02
        let scalePercent = Int(round(focused.scaleRatio * 100))
        let isPopupOpen = (activeScaleSessionID == focused.id)
        btn.setTitle("\(scalePercent)%", for: .normal)
        let activeTint: UIColor = (isPopupOpen || isScaled) ? .systemBlue : .label
        let activeBg: UIColor = isPopupOpen
            ? UIColor.systemBlue.withAlphaComponent(0.24)
            : (isScaled ? UIColor.systemBlue.withAlphaComponent(0.14) : UIColor.tertiarySystemFill.withAlphaComponent(0.6))
        let activeBorder: UIColor = isPopupOpen
            ? UIColor.systemBlue
            : (isScaled ? UIColor.systemBlue.withAlphaComponent(0.45) : UIColor.label.withAlphaComponent(0.18))
        btn.setTitleColor(activeTint, for: .normal)
        btn.backgroundColor = activeBg
        btn.layer.borderColor = activeBorder.cgColor
    }

    func refreshScaleTitleOnly() {
        updateScaleButtonAppearance()
    }

    private func rebuildStackContents() {
        stackView.arrangedSubviews.forEach {
            stackView.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        appsStackView.arrangedSubviews.forEach {
            appsStackView.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        // 1. 顶部操作栏：液态玻璃质感「返回首页」卡片（轻点返回，长按关闭全部）
        let homeBtn = UIButton(type: .custom)
        homeBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            homeBtn.widthAnchor.constraint(equalToConstant: Self.expandedContentWidth),
            homeBtn.heightAnchor.constraint(equalToConstant: Self.homeButtonHeight),
        ])
        homeBtn.backgroundColor = UIColor { tc in
            tc.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.10)
                : UIColor.black.withAlphaComponent(0.045)
        }
        homeBtn.layer.cornerRadius = 12.5
        homeBtn.layer.cornerCurve = .continuous
        homeBtn.layer.borderWidth = 0.5
        homeBtn.layer.borderColor = UIColor { tc in
            tc.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.20)
                : UIColor.black.withAlphaComponent(0.08)
        }.cgColor
        homeBtn.accessibilityLabel = "返回 Gnoix 首页"

        // 左侧渐变圆角图标徽章
        let badgeContainer = UIView()
        badgeContainer.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.isUserInteractionEnabled = false
        badgeContainer.layer.cornerRadius = 8.5
        badgeContainer.layer.cornerCurve = .continuous
        badgeContainer.clipsToBounds = true
        let badgeGrad = CAGradientLayer()
        badgeGrad.colors = [
            UIColor(red: 0.23, green: 0.51, blue: 0.96, alpha: 1.0).cgColor,
            UIColor(red: 0.39, green: 0.40, blue: 0.95, alpha: 1.0).cgColor
        ]
        badgeGrad.startPoint = CGPoint(x: 0, y: 0)
        badgeGrad.endPoint = CGPoint(x: 1, y: 1)
        badgeGrad.frame = CGRect(x: 0, y: 0, width: 28, height: 28)
        badgeContainer.layer.addSublayer(badgeGrad)

        let badgeIcon = UIImageView(image: UIImage(systemName: "house.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)))
        badgeIcon.tintColor = .white
        badgeIcon.contentMode = .scaleAspectFit
        badgeIcon.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.addSubview(badgeIcon)
        homeBtn.addSubview(badgeContainer)

        // 中部标题与极简副文案
        let titleStack = UIStackView()
        titleStack.axis = .vertical
        titleStack.spacing = 1
        titleStack.translatesAutoresizingMaskIntoConstraints = false
        titleStack.isUserInteractionEnabled = false

        let homeTitle = UILabel()
        homeTitle.text = "返回首页"
        homeTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        homeTitle.textColor = .label

        let homeSub = UILabel()
        homeSub.text = currentSessions.isEmpty ? "Gnoix 主界面" : "长按结束全部"
        homeSub.font = .systemFont(ofSize: 9.5, weight: .medium)
        homeSub.textColor = .secondaryLabel

        titleStack.addArrangedSubview(homeTitle)
        titleStack.addArrangedSubview(homeSub)
        homeBtn.addSubview(titleStack)

        // 右侧精致圆形指示箭头
        let chevronBg = UIView()
        chevronBg.translatesAutoresizingMaskIntoConstraints = false
        chevronBg.isUserInteractionEnabled = false
        chevronBg.backgroundColor = UIColor.tertiarySystemFill.withAlphaComponent(0.75)
        chevronBg.layer.cornerRadius = 10
        chevronBg.layer.cornerCurve = .continuous

        let chevronIcon = UIImageView(image: UIImage(systemName: "chevron.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 9.5, weight: .bold)))
        chevronIcon.tintColor = .secondaryLabel
        chevronIcon.contentMode = .scaleAspectFit
        chevronIcon.translatesAutoresizingMaskIntoConstraints = false
        chevronBg.addSubview(chevronIcon)
        homeBtn.addSubview(chevronBg)

        NSLayoutConstraint.activate([
            badgeContainer.leadingAnchor.constraint(equalTo: homeBtn.leadingAnchor, constant: 7),
            badgeContainer.centerYAnchor.constraint(equalTo: homeBtn.centerYAnchor),
            badgeContainer.widthAnchor.constraint(equalToConstant: 28),
            badgeContainer.heightAnchor.constraint(equalToConstant: 28),

            badgeIcon.centerXAnchor.constraint(equalTo: badgeContainer.centerXAnchor),
            badgeIcon.centerYAnchor.constraint(equalTo: badgeContainer.centerYAnchor),

            chevronBg.trailingAnchor.constraint(equalTo: homeBtn.trailingAnchor, constant: -8),
            chevronBg.centerYAnchor.constraint(equalTo: homeBtn.centerYAnchor),
            chevronBg.widthAnchor.constraint(equalToConstant: 20),
            chevronBg.heightAnchor.constraint(equalToConstant: 20),

            chevronIcon.centerXAnchor.constraint(equalTo: chevronBg.centerXAnchor, constant: 0.5),
            chevronIcon.centerYAnchor.constraint(equalTo: chevronBg.centerYAnchor),

            titleStack.leadingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: 9),
            titleStack.trailingAnchor.constraint(lessThanOrEqualTo: chevronBg.leadingAnchor, constant: -6),
            titleStack.centerYAnchor.constraint(equalTo: homeBtn.centerYAnchor),
        ])

        homeBtn.addAction(UIAction { [weak homeBtn] _ in
            UIView.animate(withDuration: 0.12) {
                homeBtn?.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
                homeBtn?.alpha = 0.82
            }
        }, for: [.touchDown, .touchDragEnter])
        homeBtn.addAction(UIAction { [weak homeBtn] _ in
            UIView.animate(withDuration: 0.2, delay: 0, usingSpringWithDamping: 0.72, initialSpringVelocity: 0.5) {
                homeBtn?.transform = .identity
                homeBtn?.alpha = 1.0
            }
        }, for: [.touchUpOutside, .touchCancel, .touchDragExit])
        homeBtn.addAction(UIAction { [weak self, weak homeBtn] _ in
            UIView.animate(withDuration: 0.2, delay: 0, usingSpringWithDamping: 0.72, initialSpringVelocity: 0.5) {
                homeBtn?.transform = .identity
                homeBtn?.alpha = 1.0
            }
            self?.hapticLight.impactOccurred()
            self?.onReturnHome?()
        }, for: .touchUpInside)

        let longPressCloseAll = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPressCloseAll(_:)))
        longPressCloseAll.minimumPressDuration = 0.5
        homeBtn.addGestureRecognizer(longPressCloseAll)

        stackView.addArrangedSubview(homeBtn)
        stackView.addArrangedSubview(makeHorizontalDivider())

        // 2. 运行中任务 (Running Sessions)：宽行卡片展示「图标 + 应用名称 + 右侧快捷关闭按钮」
        if !currentSessions.isEmpty {
            for session in currentSessions {
                let isFocused = (focusedSession?.id == session.id && !session.isMinimized)
                let tile = createGlassAppTile(
                    appName: session.displayName,
                    iconImage: session.app.iconImage,
                    isFocused: isFocused,
                    isRunning: true,
                    isMinimized: session.isMinimized,
                    onTap: { [weak self] in
                        self?.hapticLight.impactOccurred()
                        self?.onSelectSession?(session.id)
                    },
                    onClose: { [weak self] in
                        self?.hapticMedium.impactOccurred()
                        self?.onCloseFocused?(session.id)
                    }
                )
                appsStackView.addArrangedSubview(tile)
            }

            refreshAppsScrollHeight()
            appsScrollView.setContentHuggingPriority(.defaultLow, for: .vertical)
            appsScrollView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

            stackView.addArrangedSubview(appsScrollView)
            stackView.addArrangedSubview(makeHorizontalDivider())
        }

        // 3. 底部横向功能按钮栏（切换全屏/浮窗 · 缩放 · 后台保活 · 画中画）
        if let focused = focusedSession {
            let id = focused.id

            let actionRow = UIStackView()
            actionRow.axis = .horizontal
            actionRow.alignment = .fill
            actionRow.distribution = .fillEqually
            actionRow.spacing = 6
            actionRow.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                actionRow.widthAnchor.constraint(equalToConstant: Self.expandedContentWidth),
                actionRow.heightAnchor.constraint(equalToConstant: 34),
            ])

            // 1) 切换全屏 / 浮窗（高对比度配色：全屏态白图标+实心主题蓝底，浮窗态深/浅自适应高对比图标+描边，在任意毛玻璃背景下清晰可辨）
            let isMaximized = focused.isMaximized
            let maxBtn = makeHorizontalIconButton(
                systemName: isMaximized
                    ? "arrow.down.right.and.arrow.up.left"
                    : "arrow.up.left.and.arrow.down.right",
                pointSize: 13.5,
                tint: isMaximized ? .white : .label,
                bgColor: isMaximized ? .systemBlue : UIColor.secondarySystemFill.withAlphaComponent(0.75)
            ) { [weak self] in
                self?.hapticLight.impactOccurred()
                self?.onToggleMaximizeFocused?(id)
            }
            maxBtn.layer.borderWidth = isMaximized ? 0 : 0.8
            maxBtn.layer.borderColor = UIColor.label.withAlphaComponent(0.18).cgColor
            maxBtn.accessibilityLabel = isMaximized ? "切换为悬浮窗" : "切换为全屏"
            actionRow.addArrangedSubview(maxBtn)

            // 2) 画面缩放比例
            let isScaled = abs(focused.scaleRatio - 1.0) >= 0.02
            let scalePercent = Int(round(focused.scaleRatio * 100))
            let isPopupOpen = (activeScaleSessionID == id)
            let scaleBtn = UIButton(type: .custom)
            scaleBtn.translatesAutoresizingMaskIntoConstraints = false
            scaleBtn.setTitle("\(scalePercent)%", for: .normal)
            scaleBtn.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .bold)
            scaleBtn.titleLabel?.adjustsFontSizeToFitWidth = true
            scaleBtn.titleLabel?.minimumScaleFactor = 0.78

            let activeTint: UIColor = (isPopupOpen || isScaled) ? .systemBlue : .label
            let activeBg: UIColor = isPopupOpen
                ? UIColor.systemBlue.withAlphaComponent(0.24)
                : (isScaled ? UIColor.systemBlue.withAlphaComponent(0.14) : UIColor.tertiarySystemFill.withAlphaComponent(0.6))
            let activeBorder: UIColor = isPopupOpen
                ? UIColor.systemBlue
                : (isScaled ? UIColor.systemBlue.withAlphaComponent(0.45) : UIColor.label.withAlphaComponent(0.16))

            scaleBtn.setTitleColor(activeTint, for: .normal)
            scaleBtn.backgroundColor = activeBg
            scaleBtn.layer.cornerRadius = 10
            scaleBtn.layer.cornerCurve = .continuous
            scaleBtn.layer.borderWidth = 0.8
            scaleBtn.layer.borderColor = activeBorder.cgColor
            scaleBtn.addAction(UIAction { [weak self, weak scaleBtn] _ in
                guard let self, let scaleBtn else { return }
                self.hapticLight.impactOccurred()
                self.onScaleButtonTapped?(id, scaleBtn)
            }, for: .touchUpInside)
            self.currentScaleButton = scaleBtn
            actionRow.addArrangedSubview(scaleBtn)

            // 3) 后台保活
            let keepAlive = focused.keepAliveInBackground
            let aliveBtn = makeHorizontalIconButton(
                systemName: keepAlive ? "bolt.fill" : "bolt.slash",
                pointSize: 13.5,
                tint: keepAlive ? .systemOrange : .secondaryLabel,
                bgColor: keepAlive ? UIColor.systemOrange.withAlphaComponent(0.15) : UIColor.tertiarySystemFill.withAlphaComponent(0.5)
            ) { [weak self] in
                self?.hapticLight.impactOccurred()
                self?.onToggleKeepAliveFocused?(id)
            }
            actionRow.addArrangedSubview(aliveBtn)

            // 4) 画中画 PiP
            if GnoixMultitaskManager.shared.isPiPSupported {
                let inPiP = (GnoixMultitaskManager.shared.activePiPSessionId == id)
                let pipBtn = makeHorizontalIconButton(
                    systemName: inPiP ? "pip.exit" : "pip.enter",
                    pointSize: 13,
                    tint: inPiP ? .systemBlue : .label,
                    bgColor: inPiP ? UIColor.systemBlue.withAlphaComponent(0.15) : UIColor.tertiarySystemFill.withAlphaComponent(0.5)
                ) { [weak self] in
                    self?.hapticLight.impactOccurred()
                    self?.onTogglePiPFocused?(id)
                }
                actionRow.addArrangedSubview(pipBtn)
            }

            stackView.addArrangedSubview(actionRow)
        } else {
            let closeAllBtn = UIButton(type: .system)
            closeAllBtn.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                closeAllBtn.widthAnchor.constraint(equalToConstant: Self.expandedContentWidth),
                closeAllBtn.heightAnchor.constraint(equalToConstant: 34),
            ])
            var closeConfig = UIButton.Configuration.plain()
            closeConfig.image = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
            closeConfig.title = "全部关闭"
            closeConfig.imagePadding = 5
            closeConfig.baseForegroundColor = .systemRed
            closeConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = .systemFont(ofSize: 12.5, weight: .semibold)
                return out
            }
            closeAllBtn.configuration = closeConfig
            closeAllBtn.backgroundColor = UIColor.systemRed.withAlphaComponent(0.12)
            closeAllBtn.layer.cornerRadius = 10
            closeAllBtn.layer.cornerCurve = .continuous
            closeAllBtn.addAction(UIAction { [weak self] _ in
                self?.hapticMedium.impactOccurred()
                self?.onTerminateAll?()
            }, for: .touchUpInside)
            stackView.addArrangedSubview(closeAllBtn)
        }

        updateDockOpacityAndShadow()
        invalidateIntrinsicContentSize()
    }

    private func createGlassAppTile(
        appName: String,
        iconImage: UIImage?,
        isFocused: Bool,
        isRunning: Bool,
        isMinimized: Bool,
        onTap: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) -> UIView {
        let btn = UIButton(type: .custom)
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: Self.expandedContentWidth),
            btn.heightAnchor.constraint(equalToConstant: Self.appRowHeight),
        ])
        btn.backgroundColor = isFocused
            ? UIColor.systemBlue.withAlphaComponent(0.16)
            : UIColor { tc in
                tc.userInterfaceStyle == .dark
                    ? UIColor.white.withAlphaComponent(0.08)
                    : UIColor.black.withAlphaComponent(0.045)
            }
        btn.layer.cornerRadius = 12
        btn.layer.cornerCurve = .continuous
        btn.layer.borderWidth = isFocused ? 1.2 : 0.5
        btn.layer.borderColor = (isFocused
            ? UIColor.systemBlue.withAlphaComponent(0.65)
            : UIColor { tc in tc.userInterfaceStyle == .dark ? UIColor.white.withAlphaComponent(0.16) : UIColor.black.withAlphaComponent(0.09) }
        ).cgColor

        let iconContainer = UIView()
        iconContainer.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.isUserInteractionEnabled = false
        btn.addSubview(iconContainer)

        let iconView = UIImageView(image: iconImage ?? UIImage(systemName: "app.fill"))
        iconView.contentMode = .scaleAspectFit
        iconView.layer.cornerRadius = 7.5
        iconView.layer.cornerCurve = .continuous
        iconView.clipsToBounds = true
        iconView.isUserInteractionEnabled = false
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.addSubview(iconView)

        let nameLabel = UILabel()
        nameLabel.text = appName
        nameLabel.font = .systemFont(ofSize: 13, weight: isFocused ? .semibold : .medium)
        nameLabel.textColor = isFocused ? .label : .label.withAlphaComponent(0.88)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.numberOfLines = 1
        nameLabel.isUserInteractionEnabled = false
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        btn.addSubview(nameLabel)

        let closeBtn = UIButton(type: .system)
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        let closeCfg = UIImage.SymbolConfiguration(pointSize: 10.5, weight: .bold)
        closeBtn.setImage(UIImage(systemName: "xmark", withConfiguration: closeCfg), for: .normal)
        closeBtn.tintColor = .secondaryLabel
        closeBtn.backgroundColor = UIColor.tertiarySystemFill.withAlphaComponent(0.75)
        closeBtn.layer.cornerRadius = 11
        closeBtn.layer.cornerCurve = .continuous
        closeBtn.accessibilityLabel = "关闭 \(appName)"
        closeBtn.addAction(UIAction { _ in onClose() }, for: .touchUpInside)
        btn.addSubview(closeBtn)

        NSLayoutConstraint.activate([
            iconContainer.leadingAnchor.constraint(equalTo: btn.leadingAnchor, constant: 7),
            iconContainer.centerYAnchor.constraint(equalTo: btn.centerYAnchor),
            iconContainer.widthAnchor.constraint(equalToConstant: 30),
            iconContainer.heightAnchor.constraint(equalToConstant: 30),

            iconView.topAnchor.constraint(equalTo: iconContainer.topAnchor),
            iconView.bottomAnchor.constraint(equalTo: iconContainer.bottomAnchor),
            iconView.leadingAnchor.constraint(equalTo: iconContainer.leadingAnchor),
            iconView.trailingAnchor.constraint(equalTo: iconContainer.trailingAnchor),

            closeBtn.trailingAnchor.constraint(equalTo: btn.trailingAnchor, constant: -7),
            closeBtn.centerYAnchor.constraint(equalTo: btn.centerYAnchor),
            closeBtn.widthAnchor.constraint(equalToConstant: 22),
            closeBtn.heightAnchor.constraint(equalToConstant: 22),

            nameLabel.leadingAnchor.constraint(equalTo: iconContainer.trailingAnchor, constant: 8),
            nameLabel.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -6),
            nameLabel.centerYAnchor.constraint(equalTo: btn.centerYAnchor),
        ])

        if isRunning {
            let dot = UIView()
            dot.translatesAutoresizingMaskIntoConstraints = false
            dot.backgroundColor = isMinimized
                ? UIColor.systemOrange
                : UIColor(red: 0.20, green: 0.78, blue: 0.35, alpha: 1.0)
            dot.layer.cornerRadius = 3.5
            dot.layer.borderWidth = 1.0
            dot.layer.borderColor = UIColor.white.cgColor
            dot.isUserInteractionEnabled = false
            iconContainer.addSubview(dot)
            NSLayoutConstraint.activate([
                dot.widthAnchor.constraint(equalToConstant: 7),
                dot.heightAnchor.constraint(equalToConstant: 7),
                dot.trailingAnchor.constraint(equalTo: iconContainer.trailingAnchor, constant: 1.5),
                dot.bottomAnchor.constraint(equalTo: iconContainer.bottomAnchor, constant: 1.5),
            ])
        }

        btn.alpha = isMinimized ? 0.62 : 1.0
        btn.addAction(UIAction { _ in onTap() }, for: .touchUpInside)

        return btn
    }

    @objc private func handleLongPressCloseAll(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        hapticMedium.impactOccurred()
        onTerminateAll?()
    }

    private func toggleCollapseState() {
        onFoldToStrip?()
    }

    private func makeHorizontalIconButton(
        systemName: String,
        pointSize: CGFloat,
        tint: UIColor,
        bgColor: UIColor = .clear,
        action: @escaping () -> Void
    ) -> UIButton {
        let btn = UIButton(type: .system)
        btn.translatesAutoresizingMaskIntoConstraints = false
        let cfg = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        btn.setImage(UIImage(systemName: systemName, withConfiguration: cfg), for: .normal)
        btn.tintColor = tint
        btn.backgroundColor = bgColor
        btn.layer.cornerRadius = 10
        btn.layer.cornerCurve = .continuous
        btn.addAction(UIAction { [weak btn] _ in
            UIView.animate(withDuration: 0.10, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                btn?.transform = CGAffineTransform(scaleX: 0.88, y: 0.88)
            }
        }, for: .touchDown)
        btn.addAction(UIAction { [weak btn] _ in
            UIView.animate(withDuration: 0.24, delay: 0, usingSpringWithDamping: 0.65, initialSpringVelocity: 0.8, options: [.allowUserInteraction, .beginFromCurrentState]) {
                btn?.transform = .identity
            }
        }, for: [.touchUpInside, .touchUpOutside, .touchCancel])
        btn.addAction(UIAction { [weak self] _ in
            self?.hapticLight.impactOccurred(intensity: 0.7)
            action()
        }, for: .touchUpInside)
        return btn
    }

    private func makeHorizontalDivider() -> UIView {
        let line = UIView()
        line.translatesAutoresizingMaskIntoConstraints = false
        line.backgroundColor = UIColor.separator.withAlphaComponent(0.32)
        NSLayoutConstraint.activate([
            line.widthAnchor.constraint(equalToConstant: Self.expandedContentWidth),
            line.heightAnchor.constraint(equalToConstant: 0.5),
        ])
        return line
    }

    private func makeMiniDotDivider() -> UIView {
        let dot = UIView()
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.backgroundColor = UIColor.separator.withAlphaComponent(0.45)
        dot.layer.cornerRadius = 1.5
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 24),
            dot.heightAnchor.constraint(equalToConstant: 3),
        ])
        return dot
    }

    override var intrinsicContentSize: CGSize {
        if !isEdgeSwipeMode && isEdgeHidden {
            // 极简 Home 条同款贴边光条外框：10 x 60pt 紧贴物理屏幕最边缘
            return CGSize(width: 10, height: 60)
        }
        let canvasH = lastAvailableCanvasHeight ?? (superview?.bounds.height ?? UIScreen.main.bounds.height)
        let clampedAppsH = computeClampedAppsHeight(canvasHeight: canvasH, safeTop: lastSafeAreaTop, safeBottom: lastSafeAreaBottom)
        let fixedH = computeFixedElementsHeight()
        let contentH = fixedH + clampedAppsH
        return CGSize(width: Self.expandedTotalWidth, height: contentH)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if !isEdgeSwipeMode && isEdgeHidden {
            // 折叠态：纯白极简贴边光条（无厚重毛玻璃灰壳）
            let grabberW: CGFloat = 4.5
            let grabberH: CGFloat = 52
            let grabberX: CGFloat = isPinnedRight
                ? (bounds.width - grabberW - 2.5)
                : 2.5
            stripGrabberView.frame = CGRect(
                x: grabberX,
                y: (bounds.height - grabberH) * 0.5,
                width: grabberW,
                height: grabberH
            )
            stripGrabberView.layer.sublayers?.forEach { sub in
                if sub.name == "gnoixBeadGrad" {
                    sub.frame = stripGrabberView.bounds
                }
            }
            // alpha = 0.012 高于 CoreAnimation 0.01 透明穿透阈值（肉眼几乎不可见），确保跨进程触摸稳定捕获
            let dxInset: CGFloat = (GnoixMultitaskManager.shared.sidebarTriggerGuard == .standard) ? -16 : -10
            let dyInset: CGFloat = (GnoixMultitaskManager.shared.sidebarTriggerGuard == .standard) ? -12 : -8
            edgeRevealButton.backgroundColor = UIColor(white: 0.5, alpha: 0.012)
            edgeRevealButton.frame = bounds.insetBy(dx: dxInset, dy: dyInset)
            bringSubviewToFront(stripGrabberView)
            bringSubviewToFront(edgeRevealButton)
        } else {
            let radius: CGFloat = 22
            let allCorners: CACornerMask = [
                .layerMinXMinYCorner, .layerMinXMaxYCorner,
                .layerMaxXMinYCorner, .layerMaxXMaxYCorner
            ]
            layer.cornerRadius = radius
            layer.maskedCorners = allCorners
            blurView.frame = bounds
            blurView.layer.cornerRadius = radius
            blurView.layer.maskedCorners = allCorners

            stackView.frame = bounds.insetBy(dx: Self.contentInsetH, dy: Self.contentInsetV)
            stackView.layoutIfNeeded()
            if !currentSessions.isEmpty {
                let naturalAppsH = CGFloat(currentSessions.count) * Self.appRowHeight + CGFloat(max(currentSessions.count - 1, 0)) * Self.appRowSpacing
                appsScrollView.isScrollEnabled = (naturalAppsH > appsScrollView.bounds.height + 1.0)
            }
            edgeRevealButton.backgroundColor = .clear
            edgeRevealButton.frame = bounds
        }

        CATransaction.commit()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if isEdgeHidden {
            if isEdgeSwipeMode {
                return nil
            }
            // 按防误触级别收窄热区：防误触/严格模式下仅保留紧凑热区，避免日常边缘操作误触
            let dxInset: CGFloat = (GnoixMultitaskManager.shared.sidebarTriggerGuard == .standard) ? -16 : -10
            let dyInset: CGFloat = (GnoixMultitaskManager.shared.sidebarTriggerGuard == .standard) ? -12 : -8
            let touchFrame = bounds.insetBy(dx: dxInset, dy: dyInset)
            if touchFrame.contains(point) {
                return edgeRevealButton
            }
            return nil
        }
        let hit = super.hitTest(point, with: event)
        if hit != nil {
            notifyActivity()
        }
        return hit
    }

    private func notifyActivity() {
        onUserInteraction?()
    }
}


// MARK: - 点击/滑动外部空白遮罩视图 (支持跨进程 CALayerHost 触摸捕获，点击或滑动外部任意位置自动收起)

@MainActor
final class GnoixMultitaskDismissMaskView: UIView {
    var onDismiss: (() -> Void)?
    var passthroughViews: [UIView] = []
    private var hasTriggeredDismiss: Bool = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        // 关键：必须设置高于 CoreAnimation 0.01 透明穿透阈值的非零 alpha（肉眼几乎不可见），否则 BackBoardd / CoreAnimation 会跳过透明层，
        // 将点击/滑动直接穿透到下层 LiveProcess 客态进程导致外部无法关闭侧边栏。
        backgroundColor = UIColor(white: 0.0, alpha: 0.012)
        isUserInteractionEnabled = true

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleOutsideGesture(_:)))
        pan.cancelsTouchesInView = false
        addGestureRecognizer(pan)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleOutsideGesture(_:)))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        hasTriggeredDismiss = false
    }

    private func triggerDismissOnce() {
        guard !hasTriggeredDismiss else { return }
        hasTriggeredDismiss = true
        DispatchQueue.main.async { [weak self] in
            self?.onDismiss?()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            if self?.superview != nil {
                self?.hasTriggeredDismiss = false
            }
        }
    }

    @objc private func handleOutsideGesture(_ gesture: UIGestureRecognizer) {
        if gesture.state == .began || gesture.state == .ended {
            triggerDismissOnce()
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        triggerDismissOnce()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        for v in passthroughViews {
            guard !v.isHidden, v.alpha > 0.01 else { continue }
            let pt = v.convert(point, from: self)
            if v.point(inside: pt, with: event) {
                return nil
            }
        }
        return super.hitTest(point, with: event)
    }
}

// MARK: - 垂直滑块手势容器

@MainActor
final class VerticalSliderContainer: UIView {
    let slider = UISlider()

    override init(frame: CGRect) {
        super.init(frame: frame)
        slider.transform = CGAffineTransform(rotationAngle: -.pi / 2)
        addSubview(slider)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 旋转 90 度后，slider.bounds.width 对应纵向高度，height 对应横向宽度
        let length = max(bounds.height, 40)
        slider.bounds = CGRect(x: 0, y: 0, width: length, height: 32)
        slider.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if bounds.insetBy(dx: -10, dy: -4).contains(point) {
            return slider
        }
        return super.hitTest(point, with: event)
    }
}

// MARK: - 多任务侧边栏垂直缩放滑块浮动面板

@MainActor
final class GnoixMultitaskScaleSliderPopupView: UIView {
    var onScaleChanged: ((CGFloat) -> Void)?
    var onDismiss: (() -> Void)?

    let sessionID: String
    private(set) var currentScale: CGFloat

    private let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private let percentLabel = UILabel()
    private let sliderContainer = VerticalSliderContainer()
    private let resetBtn = UIButton(type: .system)

    private let snapHaptic = UIImpactFeedbackGenerator(style: .light)
    private var hasSnappedToNormal: Bool = false

    init(sessionID: String, initialScale: CGFloat) {
        self.sessionID = sessionID
        self.currentScale = min(max(initialScale, 0.5), 2.0)
        super.init(frame: .zero)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.22
        layer.shadowRadius = 14
        layer.shadowOffset = CGSize(width: 0, height: 6)

        layer.borderWidth = 0.75
        layer.borderColor = UIColor { tc in
            tc.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.24)
                : UIColor.black.withAlphaComponent(0.08)
        }.cgColor

        blurView.translatesAutoresizingMaskIntoConstraints = false
        blurView.layer.cornerRadius = 16
        blurView.layer.cornerCurve = .continuous
        blurView.clipsToBounds = true
        addSubview(blurView)

        // 百分比标签 (顶部)
        percentLabel.translatesAutoresizingMaskIntoConstraints = false
        percentLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .bold)
        percentLabel.textAlignment = .center
        percentLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        // 垂直滑块 (中间) - 范围 0.50 ~ 2.00 (对齐 LiveContainer)
        sliderContainer.translatesAutoresizingMaskIntoConstraints = false
        sliderContainer.slider.minimumValue = 0.50
        sliderContainer.slider.maximumValue = 2.00
        sliderContainer.slider.value = Float(currentScale)
        sliderContainer.slider.tintColor = .systemBlue
        sliderContainer.slider.addTarget(self, action: #selector(handleSliderChange(_:)), for: .valueChanged)

        // 100% 快速重置按钮 (底部)
        let resetCfg = UIImage.SymbolConfiguration(pointSize: 11.5, weight: .bold)
        resetBtn.setImage(UIImage(systemName: "arrow.counterclockwise", withConfiguration: resetCfg), for: .normal)
        resetBtn.tintColor = .secondaryLabel
        resetBtn.backgroundColor = UIColor.tertiarySystemFill.withAlphaComponent(0.6)
        resetBtn.layer.cornerRadius = 13
        resetBtn.layer.cornerCurve = .continuous
        resetBtn.translatesAutoresizingMaskIntoConstraints = false
        resetBtn.accessibilityLabel = "重置为 100%"
        resetBtn.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.snapHaptic.impactOccurred()
            self.applyScale(1.0, notify: true)
        }, for: .touchUpInside)

        let contentStack = UIStackView(arrangedSubviews: [percentLabel, sliderContainer, resetBtn])
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.axis = .vertical
        contentStack.alignment = .center
        contentStack.spacing = 6
        contentStack.distribution = .fill
        blurView.contentView.addSubview(contentStack)

        NSLayoutConstraint.activate([
            blurView.topAnchor.constraint(equalTo: topAnchor),
            blurView.leadingAnchor.constraint(equalTo: leadingAnchor),
            blurView.trailingAnchor.constraint(equalTo: trailingAnchor),
            blurView.bottomAnchor.constraint(equalTo: bottomAnchor),

            percentLabel.heightAnchor.constraint(equalToConstant: 18),
            sliderContainer.widthAnchor.constraint(equalToConstant: 36),
            sliderContainer.heightAnchor.constraint(equalToConstant: 124),

            resetBtn.widthAnchor.constraint(equalToConstant: 26),
            resetBtn.heightAnchor.constraint(equalToConstant: 26),

            contentStack.leadingAnchor.constraint(equalTo: blurView.contentView.leadingAnchor, constant: 4),
            contentStack.trailingAnchor.constraint(equalTo: blurView.contentView.trailingAnchor, constant: -4),
            contentStack.topAnchor.constraint(equalTo: blurView.contentView.topAnchor, constant: 8),
            contentStack.bottomAnchor.constraint(equalTo: blurView.contentView.bottomAnchor, constant: -8),
        ])

        updateLabelAndUI(scale: currentScale)
    }

    @objc private func handleSliderChange(_ sender: UISlider) {
        var val = CGFloat(sender.value)
        // 磁吸 1.0 (100%)：范围 0.96...1.04
        if abs(val - 1.0) < 0.045 {
            val = 1.0
            sender.value = 1.0
            if !hasSnappedToNormal {
                hasSnappedToNormal = true
                snapHaptic.impactOccurred()
            }
        } else {
            hasSnappedToNormal = false
        }
        applyScale(val, notify: true)
    }

    func syncExternalScale(_ scale: CGFloat) {
        let clamped = min(max(scale, 0.5), 2.0)
        if abs(clamped - currentScale) > 0.005 {
            applyScale(clamped, notify: false)
        }
    }

    private func applyScale(_ scale: CGFloat, notify: Bool) {
        currentScale = min(max(scale, 0.5), 2.0)
        sliderContainer.slider.setValue(Float(currentScale), animated: false)
        updateLabelAndUI(scale: currentScale)
        if notify {
            onScaleChanged?(currentScale)
        }
    }

    private func updateLabelAndUI(scale: CGFloat) {
        let pct = Int(round(scale * 100))
        percentLabel.text = "\(pct)%"
        let isScaled = abs(scale - 1.0) >= 0.02
        percentLabel.textColor = isScaled ? .systemBlue : .label
        resetBtn.tintColor = isScaled ? .systemBlue : .secondaryLabel
    }
}

// MARK: - 边缘手势跟手弧形微光提示视图

@MainActor
final class GnoixEdgeGlowHintView: UIView {
    private let radialGlowLayer = CAGradientLayer()
    private let edgeHighlightLine = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear

        radialGlowLayer.type = .radial
        radialGlowLayer.startPoint = CGPoint(x: 1.0, y: 0.5)
        radialGlowLayer.endPoint = CGPoint(x: 0.0, y: 0.05)
        radialGlowLayer.colors = [
            UIColor.systemBlue.withAlphaComponent(0.55).cgColor,
            UIColor.white.withAlphaComponent(0.22).cgColor,
            UIColor.clear.cgColor,
        ]
        radialGlowLayer.locations = [0.0, 0.42, 1.0]
        layer.addSublayer(radialGlowLayer)

        edgeHighlightLine.startPoint = CGPoint(x: 0.5, y: 0.0)
        edgeHighlightLine.endPoint = CGPoint(x: 0.5, y: 1.0)
        edgeHighlightLine.colors = [
            UIColor.clear.cgColor,
            UIColor.white.withAlphaComponent(0.88).cgColor,
            UIColor.clear.cgColor,
        ]
        edgeHighlightLine.locations = [0.0, 0.5, 1.0]
        edgeHighlightLine.cornerRadius = 1.25
        layer.addSublayer(edgeHighlightLine)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        radialGlowLayer.frame = bounds
        let lineW: CGFloat = 2.5
        edgeHighlightLine.frame = CGRect(x: bounds.width - lineW, y: 12, width: lineW, height: max(bounds.height - 24, 10))
        CATransaction.commit()
    }
}

