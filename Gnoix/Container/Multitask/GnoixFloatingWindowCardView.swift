//
//  GnoixFloatingWindowCardView.swift
//  Gnoix
//
//  单个可拖拽 / 缩放 / 全屏的多任务窗口卡片视图
//

import UIKit

/// 拖拽窗口标题栏靠近屏幕边缘时的磁吸分屏目标
struct GnoixWindowSnapTarget: Equatable {
    enum Zone: Equatable {
        case topHalf
        case bottomHalf
        case leftHalf
        case rightHalf
    }
    let zone: Zone
    let frame: CGRect

    var title: String {
        switch zone {
        case .topHalf: return "上半屏分屏"
        case .bottomHalf: return "下半屏分屏"
        case .leftHalf: return "左半屏分屏"
        case .rightHalf: return "右半屏分屏"
        }
    }

    var symbolName: String {
        switch zone {
        case .topHalf: return "rectangle.tophalf.inset.filled"
        case .bottomHalf: return "rectangle.bottomhalf.inset.filled"
        case .leftHalf: return "rectangle.lefthalf.inset.filled"
        case .rightHalf: return "rectangle.righthalf.inset.filled"
        }
    }
}

/// 最小化且已挂起（无有效画面帧缓冲）会话的占位卡：避免展示白屏/旧帧
final class GnoixSwitcherPlaceholderView: UIView {
    private let iconView = UIImageView()
    private let nameLabel = UILabel()
    private let detailLabel = UILabel()

    init(app: ContainerAppItem, detail: String = "已最小化 · 轻点恢复") {
        super.init(frame: .zero)
        backgroundColor = UIColor(white: 0.10, alpha: 1.0)
        layer.cornerRadius = 28
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor
        clipsToBounds = true
        isUserInteractionEnabled = false

        iconView.image = app.iconImage ?? UIImage(systemName: "app.fill")
        iconView.contentMode = .scaleAspectFill
        iconView.layer.cornerRadius = 14
        iconView.layer.cornerCurve = .continuous
        iconView.clipsToBounds = true
        addSubview(iconView)

        nameLabel.text = app.name
        nameLabel.textColor = UIColor.white.withAlphaComponent(0.94)
        nameLabel.textAlignment = .center
        nameLabel.lineBreakMode = .byTruncatingTail
        addSubview(nameLabel)

        detailLabel.text = detail
        detailLabel.textColor = UIColor.white.withAlphaComponent(0.48)
        detailLabel.textAlignment = .center
        detailLabel.adjustsFontSizeToFitWidth = true
        detailLabel.minimumScaleFactor = 0.7
        addSubview(detailLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        let iconSide = min(w * 0.26, 76)
        iconView.frame = CGRect(x: (w - iconSide) / 2,
                                y: h * 0.32 - iconSide / 2,
                                width: iconSide,
                                height: iconSide)
        nameLabel.font = .systemFont(ofSize: max(11, min(20, h * 0.042)), weight: .semibold)
        nameLabel.frame = CGRect(x: w * 0.08,
                                 y: iconView.frame.maxY + h * 0.035,
                                 width: w * 0.84,
                                 height: max(18, h * 0.055))
        detailLabel.font = .systemFont(ofSize: max(9, min(13, h * 0.027)), weight: .medium)
        detailLabel.frame = CGRect(x: w * 0.08,
                                   y: nameLabel.frame.maxY + 2,
                                   width: w * 0.84,
                                   height: max(14, h * 0.04))
    }
}

// MARK: - 单个可拖拽/缩放/全屏的多任务窗口卡片

@MainActor
final class GnoixFloatingWindowCardView: UIView {
    let session: MultitaskMultitaskRef
    typealias MultitaskMultitaskRef = GnoixMultitaskSession

    var onFocus: ((String) -> Void)?
    var onMinimize: ((String) -> Void)?
    var onToggleMaximize: ((String) -> Void)?
    var onClose: ((String) -> Void)?
    var onSnapPreviewChanged: ((GnoixWindowSnapTarget?, GnoixFloatingWindowCardView) -> Void)?
    var onFloatingFrameCommitted: ((GnoixMultitaskSession, CGRect, CGRect) -> Void)?

    private var activeSnapTarget: GnoixWindowSnapTarget?

    var portraitFrameBeforeLandscape: CGRect?
    var isTemporaryFullscreenForLandscape: Bool = false
    /// 合并触摸期间的焦点接管任务，避免 hitTest 内同步变更窗口/场景状态
    private var pendingFocusWorkItem: DispatchWorkItem?
    private var savedFloatingFrame: CGRect
    private(set) var canonicalFloatingFrame: CGRect
    private let titleBar = UIView()
    private let titleBlur = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
    private let titleSeparator = UIView()
    private let iconView = UIImageView()
    private let statusDot = UIView()
    private let titleLabel = UILabel()
    private let menuButton = UIButton(type: .system)
    private let pipButton = UIButton(type: .system)
    private let minimizeButton = UIButton(type: .system)
    private let maximizeButton = UIButton(type: .system)
    private let closeButton = UIButton(type: .system)

    private let contentHostView = UIView()

    private let errorContainer = UIView()
    private let errorLabel = UILabel()
    private let errorCloseBtn = UIButton(type: .system)

    private let resizeGrip = UIView()
    private let resizeGripIcon = UIImageView()
    private var appliedMinimized: Bool = false
    private var appliedPiPHidden: Bool = false
    private(set) var isSwitcherPreviewing = false
    /// 最小化且已挂起会话在切换器中的占位封面（作为卡片子视图，随卡片一起参与堆叠/缩放）
    private var switcherPlaceholder: GnoixSwitcherPlaceholderView?
    /// 未开启后台保活、在后台被系统回收后的占位封面
    private var terminatedPlaceholder: GnoixSwitcherPlaceholderView?
    private weak var mountedSceneView: UIView?

    /// 切换器占位封面：作为卡片子视图存在，zPosition 与卡片完全一致，不会浮到其他卡片上方
    func setSwitcherPlaceholder(_ on: Bool) {
        if on {
            if switcherPlaceholder == nil {
                let view = GnoixSwitcherPlaceholderView(app: session.app)
                view.frame = bounds
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                addSubview(view)
                switcherPlaceholder = view
            }
            switcherPlaceholder?.isHidden = false
        } else {
            switcherPlaceholder?.removeFromSuperview()
            switcherPlaceholder = nil
        }
    }

    /// 切换到「后台卡片切换器」预览态：隐藏标题栏/缩放手柄，场景铺满整张卡片
    @objc func setSwitcherPreviewing(_ on: Bool) {
        isSwitcherPreviewing = on
        if !on {
            setSwitcherPlaceholder(false)
        }
        titleBar.isHidden = on || session.isMaximized || isTemporaryFullscreenForLandscape
        resizeGrip.isHidden = on || session.isMaximized || isTemporaryFullscreenForLandscape
        layer.cornerRadius = on ? 28 : 16
        contentHostView.layer.cornerRadius = on ? 28 : 16
        layer.borderWidth = on ? 0 : 0.75
        layer.shadowOpacity = on ? Float(0.36) : Float(0.28)
        layer.shadowRadius = on ? 20 : 18
        layer.shadowOffset = on ? CGSize(width: 0, height: 10) : CGSize(width: 0, height: 8)
        if bounds.width > 1, bounds.height > 1 {
            layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: layer.cornerRadius).cgPath
        }
        setNeedsLayout()
    }

    init(session: GnoixMultitaskSession, initialFrame: CGRect, defaultFloatingFrame: CGRect? = nil) {
        self.session = session
        let baseFloating = defaultFloatingFrame ?? initialFrame
        self.savedFloatingFrame = baseFloating
        self.canonicalFloatingFrame = baseFloating
        super.init(frame: initialFrame)
        setupUI()
        apply(session: session)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        backgroundColor = UIColor.secondarySystemBackground
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.75
        layer.borderColor = UIColor.separator.withAlphaComponent(0.55).cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.28
        layer.shadowRadius = 18
        layer.shadowOffset = CGSize(width: 0, height: 8)
        clipsToBounds = false

        // 内部圆角裁剪容器 (随白天/黑夜主题自适应过渡底色：浅色白屏、深色黑屏)
        contentHostView.backgroundColor = .systemBackground
        contentHostView.clipsToBounds = true
        contentHostView.layer.cornerRadius = 16
        contentHostView.layer.cornerCurve = .continuous
        addSubview(contentHostView)

        // 标题栏
        titleBar.backgroundColor = .clear
        titleBar.clipsToBounds = true
        titleBar.layer.cornerRadius = 16
        titleBar.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        titleBar.addSubview(titleBlur)
        titleSeparator.backgroundColor = UIColor.separator.withAlphaComponent(0.35)
        titleBar.addSubview(titleSeparator)
        contentHostView.addSubview(titleBar)

        let dragTitle = UIPanGestureRecognizer(target: self, action: #selector(handleTitleBarPan(_:)))
        titleBar.addGestureRecognizer(dragTitle)
        let doubleTapTitle = UITapGestureRecognizer(target: self, action: #selector(handleMaximizeTap))
        doubleTapTitle.numberOfTapsRequired = 2
        titleBar.addGestureRecognizer(doubleTapTitle)

        iconView.image = session.app.iconImage ?? UIImage(systemName: "app.fill")
        iconView.contentMode = .scaleAspectFit
        iconView.layer.cornerRadius = 5
        iconView.clipsToBounds = true

        statusDot.layer.cornerRadius = 3.5
        statusDot.backgroundColor = .systemOrange

        titleLabel.text = session.displayName
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingTail

        configureBarButton(menuButton, systemName: "ellipsis.circle.fill", tint: .secondaryLabel)
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.menu = buildWindowMenu()

        configureBarButton(pipButton, systemName: "pip.enter", tint: .systemBlue)
        pipButton.addTarget(self, action: #selector(handlePiPTap), for: .touchUpInside)
        pipButton.isHidden = !GnoixMultitaskManager.shared.isPiPSupported

        configureBarButton(minimizeButton, systemName: "minus.circle.fill", tint: .systemYellow)
        minimizeButton.addTarget(self, action: #selector(handleMinimizeTap), for: .touchUpInside)

        configureBarButton(maximizeButton, systemName: "arrow.up.left.and.arrow.down.right.circle.fill", tint: .systemGreen)
        maximizeButton.addTarget(self, action: #selector(handleMaximizeTap), for: .touchUpInside)

        configureBarButton(closeButton, systemName: "xmark.circle.fill", tint: .systemRed)
        closeButton.addTarget(self, action: #selector(handleCloseTap), for: .touchUpInside)

        [iconView, statusDot, titleLabel, menuButton, pipButton, minimizeButton, maximizeButton, closeButton].forEach {
            titleBar.addSubview($0)
        }

        // Error 遮罩
        errorContainer.isHidden = true
        errorContainer.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.95)
        errorLabel.font = .systemFont(ofSize: 13)
        errorLabel.textColor = .label
        errorLabel.numberOfLines = 0
        errorLabel.textAlignment = .center
        errorCloseBtn.setTitle("关闭窗口", for: .normal)
        errorCloseBtn.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        errorCloseBtn.addTarget(self, action: #selector(handleCloseTap), for: .touchUpInside)
        errorContainer.addSubview(errorLabel)
        errorContainer.addSubview(errorCloseBtn)
        contentHostView.addSubview(errorContainer)

        // 右下角缩放拖拽手柄
        resizeGrip.backgroundColor = .clear
        resizeGripIcon.image = UIImage(systemName: "arrow.up.left.and.arrow.down.right")
        resizeGripIcon.tintColor = UIColor.white.withAlphaComponent(0.75)
        resizeGripIcon.contentMode = .scaleAspectFit
        let gripBg = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
        gripBg.layer.cornerRadius = 10
        gripBg.clipsToBounds = true
        gripBg.isUserInteractionEnabled = false
        gripBg.frame = CGRect(x: 4, y: 4, width: 24, height: 24)
        resizeGripIcon.frame = CGRect(x: 5, y: 5, width: 14, height: 14)
        gripBg.contentView.addSubview(resizeGripIcon)
        resizeGrip.addSubview(gripBg)
        let resizePan = UIPanGestureRecognizer(target: self, action: #selector(handleResizePan(_:)))
        resizeGrip.addGestureRecognizer(resizePan)
        contentHostView.addSubview(resizeGrip)
    }

    private func configureBarButton(_ button: UIButton, systemName: String, tint: UIColor) {
        let cfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        button.setImage(UIImage(systemName: systemName, withConfiguration: cfg), for: .normal)
        button.tintColor = tint
        if #available(iOS 13.4, *) {
            button.isPointerInteractionEnabled = true
        }
    }

    private func buildWindowMenu() -> UIMenu {
        let deferred = UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self else {
                completion([])
                return
            }
            let session = self.session
            let manager = GnoixMultitaskManager.shared
            let pid = session.sceneVC.pid
            var elements: [UIMenuElement] = []

            let copyPID = UIAction(
                title: pid > 0 ? "复制 PID (\(pid))" : "进程初始化中...",
                image: UIImage(systemName: "doc.on.doc"),
                attributes: pid > 0 ? [] : .disabled
            ) { _ in
                if pid > 0 {
                    UIPasteboard.general.string = "\(pid)"
                }
            }
            elements.append(copyPID)

            if pid > 0 {
                let stikDebugAction = UIAction(
                    title: "StikDebug 一键挂载 JIT",
                    image: UIImage(systemName: "bolt.circle")
                ) { _ in
                    if let url = URL(string: "stikdebug://enable-jit?pid=\(pid)") {
                        UIApplication.shared.open(url)
                    }
                }
                elements.append(stikDebugAction)
            }

            if UIApplication.shared.supportsMultipleScenes && session.isRunning {
                let nativeWinAction = UIAction(
                    title: "在独立系统窗口打开 (原生分屏)",
                    image: UIImage(systemName: "macwindow.badge.plus")
                ) { _ in
                    manager.openInNativeWindow(sessionID: session.id)
                }
                elements.append(nativeWinAction)
            }

            if manager.isPiPSupported && session.isRunning {
                let inPiP = (manager.activePiPSessionId == session.id)
                let pipAction = UIAction(
                    title: inPiP ? "退出系统画中画" : "系统画中画 (PiP)",
                    image: UIImage(systemName: inPiP ? "pip.exit" : "pip.enter")
                ) { _ in
                    manager.togglePiP(for: session.id)
                }
                elements.append(pipAction)
            }

            let keepAliveAction = UIAction(
                title: "后台保活运行",
                image: UIImage(systemName: session.keepAliveInBackground ? "bolt.fill" : "bolt.slash"),
                state: session.keepAliveInBackground ? .on : .off
            ) { _ in
                manager.toggleBackgroundKeepAlive(for: session.id)
            }
            elements.append(keepAliveAction)

            let scaleValues: [CGFloat] = [0.50, 0.70, 0.75, 0.85, 0.90, 1.00, 1.25, 1.50, 1.75, 2.00]
            let scaleActions = scaleValues.map { ratio in
                let pct = Int(round(ratio * 100))
                let isCurrent = abs(session.scaleRatio - ratio) < 0.02
                return UIAction(title: "\(pct)%", state: isCurrent ? .on : .off) { _ in
                    manager.setScale(ratio, for: session.id)
                }
            }
            let currentPct = Int(round(session.scaleRatio * 100))
            let scaleSubmenu = UIMenu(
                title: "画面缩放 (\(currentPct)%)",
                image: UIImage(systemName: "aspectratio"),
                children: scaleActions
            )
            elements.append(scaleSubmenu)

            let rotateAction = UIAction(
                title: "切换横竖屏比例",
                image: UIImage(systemName: "rotate.right")
            ) { _ in
                manager.toggleOrientation(for: session.id)
            }
            elements.append(rotateAction)

            let restartAction = UIAction(
                title: "重启此应用进程",
                image: UIImage(systemName: "arrow.clockwise"),
                attributes: .destructive
            ) { _ in
                manager.restartSession(session.id)
            }
            elements.append(restartAction)

            completion(elements)
        }
        return UIMenu(title: session.displayName, children: [deferred])
    }

    func mountSceneViewController(_ sceneVC: LCMultitaskSceneViewController) {
        mountedSceneView = sceneVC.view
        contentHostView.insertSubview(sceneVC.view, at: 0)
        setNeedsLayout()
    }

    /// 用新的 Scene VC 替换已经退出的旧场景，保留卡片及其位置/顺序
    func remountSceneViewController(_ sceneVC: LCMultitaskSceneViewController) {
        mountedSceneView?.removeFromSuperview()
        mountedSceneView = sceneVC.view
        contentHostView.insertSubview(sceneVC.view, at: 0)
        setNeedsLayout()
    }

    /// 后台退出时摘掉已经失效的场景视图，由占位封面接管
    func detachMountedSceneView() {
        mountedSceneView?.removeFromSuperview()
        mountedSceneView = nil
    }

    /// 后台退出占位：应用已退出，轻点卡片重新启动
    func setTerminatedPlaceholder(_ on: Bool) {
        if on {
            if terminatedPlaceholder == nil {
                let view = GnoixSwitcherPlaceholderView(app: session.app, detail: "应用已退出 · 轻点重新打开")
                view.frame = contentHostView.bounds
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                contentHostView.addSubview(view)
                terminatedPlaceholder = view
            }
            terminatedPlaceholder?.isHidden = false
        } else {
            terminatedPlaceholder?.removeFromSuperview()
            terminatedPlaceholder = nil
        }
    }

    func setPiPHidden(_ hidden: Bool) {
        appliedPiPHidden = hidden
        if hidden {
            isUserInteractionEnabled = false
            UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                self.alpha = 0
            } completion: { _ in
                if self.appliedPiPHidden {
                    self.isHidden = true
                }
            }
        } else {
            if !session.isMinimized {
                isHidden = false
                isUserInteractionEnabled = true
                UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                    self.alpha = 1
                }
            }
        }
    }

    /// 切换器回位过渡期间，把场景背后露出的底色改成快照主色，
    /// 避免客态重新渲染前四周露出 systemBackground 的白色（尤其是白界面切黑界面的应用）
    func setSwitcherTransitionBackground(_ color: UIColor?) {
        contentHostView.backgroundColor = color ?? .systemBackground
    }

    func apply(session: GnoixMultitaskSession) {
        setTerminatedPlaceholder(session.isTerminatedInBackground)
        if session.isTerminatedInBackground {
            statusDot.backgroundColor = .systemGray
            errorContainer.isHidden = true
        } else if let err = session.errorMessage {
            statusDot.backgroundColor = .systemRed
            errorContainer.isHidden = false
            errorLabel.text = "⚠️ 多任务启动失败\n\n\(err)"
        } else if session.isLoading {
            statusDot.backgroundColor = .systemOrange
            errorContainer.isHidden = true
        } else {
            statusDot.backgroundColor = .systemGreen
            errorContainer.isHidden = true
        }

        contentHostView.backgroundColor = .systemBackground

        let isMax = session.isMaximized || isTemporaryFullscreenForLandscape
        titleBar.isHidden = isMax || isSwitcherPreviewing
        resizeGrip.isHidden = isMax || isSwitcherPreviewing

        let inPiP = (GnoixMultitaskManager.shared.activePiPSessionId == session.id)
        pipButton.isHidden = !GnoixMultitaskManager.shared.isPiPSupported
        configureBarButton(pipButton, systemName: inPiP ? "pip.exit" : "pip.enter", tint: inPiP ? .systemOrange : .systemBlue)

        let scalePct = Int(round(session.scaleRatio * 100))
        if abs(session.scaleRatio - 1.0) >= 0.02 {
            titleLabel.text = "\(session.displayName) · \(scalePct)%"
        } else {
            titleLabel.text = session.displayName
        }

        layer.cornerRadius = isMax ? 0 : 16
        layer.borderWidth = isMax ? 0 : 0.75
        contentHostView.layer.cornerRadius = isMax ? 0 : 16

        if appliedPiPHidden {
            setNeedsLayout()
            return
        }

        if session.isMinimized && !appliedMinimized {
            appliedMinimized = true
            isUserInteractionEnabled = false
            UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                self.alpha = 0
                self.transform = CGAffineTransform(scaleX: 0.28, y: 0.28)
            } completion: { _ in
                guard self.session.isMinimized else { return }
                self.isHidden = true
                self.transform = .identity
                self.alpha = 1
                self.superview?.sendSubviewToBack(self)
            }
        } else if !session.isMinimized && appliedMinimized {
            appliedMinimized = false
            isUserInteractionEnabled = true
            if isHidden {
                isHidden = false
                alpha = 0
                transform = CGAffineTransform(scaleX: 0.88, y: 0.88)
            }
            UIView.animate(withDuration: 0.24, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0.4, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.alpha = 1
                self.transform = .identity
            }
        }

        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        contentHostView.frame = bounds
        switcherPlaceholder?.frame = bounds
        terminatedPlaceholder?.frame = contentHostView.bounds
        if bounds.width > 1, bounds.height > 1 {
            layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: layer.cornerRadius).cgPath
        }

        let isMax = session.isMaximized || isTemporaryFullscreenForLandscape
        let bottomBar = GnoixMultitaskManager.shared.bottomWindowBar
        let headerH: CGFloat = (isMax || isSwitcherPreviewing) ? 0 : 38

        if bottomBar && !isMax {
            titleBar.frame = CGRect(x: 0, y: bounds.height - headerH, width: bounds.width, height: headerH)
            titleBar.layer.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            titleSeparator.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 0.5)
        } else {
            titleBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: headerH)
            titleBar.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            titleSeparator.frame = CGRect(x: 0, y: headerH - 0.5, width: bounds.width, height: 0.5)
        }
        titleBlur.frame = titleBar.bounds

        if !titleBar.isHidden {
            let btnSize: CGFloat = 24
            let spacing: CGFloat = 3
            let showPiP = !pipButton.isHidden && bounds.width >= 260
            pipButton.alpha = showPiP ? 1.0 : 0.0
            pipButton.isUserInteractionEnabled = showPiP

            var orderedButtons: [UIButton] = [closeButton, maximizeButton, minimizeButton]
            if showPiP {
                orderedButtons.append(pipButton)
            }
            orderedButtons.append(menuButton)

            if bottomBar {
                // 底部窗口栏：按钮置左，避免与右下角缩放手柄冲突
                var leftX: CGFloat = 8
                for btn in orderedButtons {
                    btn.frame = CGRect(x: leftX, y: (headerH - btnSize) * 0.5, width: btnSize, height: btnSize)
                    leftX += btnSize + spacing
                }
                let reservedRight: CGFloat = 32
                let availableRight = bounds.width - reservedRight
                let titleW = max(availableRight - leftX - 34, 24)
                iconView.frame = CGRect(x: leftX + 4, y: 8, width: 20, height: 20)
                statusDot.frame = CGRect(x: iconView.frame.maxX + 5, y: 15.5, width: 7, height: 7)
                titleLabel.frame = CGRect(x: statusDot.frame.maxX + 5, y: 0, width: titleW, height: headerH)
            } else {
                iconView.frame = CGRect(x: 10, y: 9, width: 20, height: 20)
                statusDot.frame = CGRect(x: 35, y: 15.5, width: 7, height: 7)
                var rightX = bounds.width - 8
                for btn in orderedButtons {
                    rightX -= btnSize
                    btn.frame = CGRect(x: rightX, y: (headerH - btnSize) * 0.5, width: btnSize, height: btnSize)
                    rightX -= spacing
                }
                let titleX: CGFloat = 47
                titleLabel.frame = CGRect(x: titleX, y: 0, width: max(rightX - titleX - 4, 24), height: headerH)
            }
        }

        let sceneY: CGFloat = bottomBar ? 0 : headerH
        let sceneFrame = CGRect(x: 0, y: sceneY, width: bounds.width, height: max(bounds.height - headerH, 0))
        if !session.isInPiP {
            session.sceneVC.view.frame = sceneFrame
        }

        errorContainer.frame = sceneFrame
        errorLabel.frame = CGRect(x: 20, y: sceneFrame.height * 0.28, width: sceneFrame.width - 40, height: 140)
        errorCloseBtn.frame = CGRect(x: (sceneFrame.width - 120) * 0.5, y: errorLabel.frame.maxY + 14, width: 120, height: 36)

        resizeGrip.frame = CGRect(x: bounds.width - 30, y: bounds.height - 30, width: 30, height: 30)
        contentHostView.bringSubviewToFront(resizeGrip)
    }

    func updateSavedFloatingFrame(_ rect: CGRect) {
        savedFloatingFrame = rect
        if !session.isMaximized && !isTemporaryFullscreenForLandscape {
            if rect.height > rect.width && rect.width >= 200 && rect.height >= 240 {
                canonicalFloatingFrame = rect
            }
        }
    }

    func validPortraitFloatingFrame() -> CGRect {
        // 关键保护：如果当前处于最大化全屏或横屏全屏状态，严禁抓取当前被拉伸/动画中的 frame，避免污染基准尺寸
        if !session.isMaximized && !isTemporaryFullscreenForLandscape {
            if frame.height > frame.width && frame.width >= 200 && frame.height >= 240 {
                canonicalFloatingFrame = frame
                savedFloatingFrame = frame
                return frame
            }
        }
        if canonicalFloatingFrame.height > canonicalFloatingFrame.width && canonicalFloatingFrame.width >= 200 && canonicalFloatingFrame.height >= 240 {
            savedFloatingFrame = canonicalFloatingFrame
            return canonicalFloatingFrame
        }
        let screen = UIScreen.main.bounds
        let sw = min(screen.width, screen.height)
        let sh = max(screen.width, screen.height)
        let fallbackW = min(max(sw * 0.85, 260), 360)
        let fallbackH = min(max(sh * 0.60, 360), 540)
        let fallbackRect = CGRect(x: (sw - fallbackW) * 0.5, y: max((sh - fallbackH) * 0.35, 60), width: fallbackW, height: fallbackH)
        canonicalFloatingFrame = fallbackRect
        savedFloatingFrame = fallbackRect
        return fallbackRect
    }

    func clampRect(_ base: CGRect, in containerBounds: CGRect, safeInsets: UIEdgeInsets) -> CGRect {
        let maxW = max(containerBounds.width - safeInsets.left - safeInsets.right - 8, 220)
        let maxH = max(containerBounds.height - safeInsets.top - safeInsets.bottom - 16, 260)
        let w = min(max(base.width, 220), maxW)
        let h = min(max(base.height, 260), maxH)
        let x = min(max(base.origin.x, safeInsets.left + 4), containerBounds.width - safeInsets.right - w - 4)
        let y = min(max(base.origin.y, safeInsets.top + 4), containerBounds.height - safeInsets.bottom - h - 4)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    func clampedFloatingFrame(in containerBounds: CGRect, safeInsets: UIEdgeInsets) -> CGRect {
        clampRect(savedFloatingFrame, in: containerBounds, safeInsets: safeInsets)
    }

    // MARK: - 手势交互

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let result = super.hitTest(point, with: event)
        if let hit = result {
            LCMultitaskSceneViewController.setActiveStatusBarTargetVC(session.sceneVC)
            let controlButtons: [UIView] = [closeButton, minimizeButton, maximizeButton, pipButton, menuButton]
            let isControlButton = controlButtons.contains { hit === $0 || hit.isDescendant(of: $0) }
            if !isControlButton {
                scheduleFocusAcquisitionIfNeeded()
            }
        }
        return result
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        layer.borderColor = UIColor.separator.withAlphaComponent(0.55).cgColor
        contentHostView.backgroundColor = .systemBackground
    }

    /// 焦点 / 键盘接管必须在 hitTest 结束之后异步合并执行。
    ///
    /// 严禁在 hitTest 内部同步调用 `makeKey()` 或向客态 FBScene 下发 settings 更新：
    /// 1. 一次触摸 UIKit 会把 hitTest 调度多次，同步 makeKey 会在窗口栈遍历途中切换 key window，
    ///    导致客态 App 读到的 keyWindow 与真正接收到这次触摸的窗口不是同一个。
    ///    企业微信 / 微信 这类重度依赖 keyWindow 处理手势、表情面板与输入法的 App 会因此直接闪退
    ///    （表现为"页面能渲染出来，但一碰就闪退"）。
    /// 2. 触摸投递过程中给子进程 FBScene 下发设置更新，会让客态 UI 在手势进行中被强制重建。
    private func scheduleFocusAcquisitionIfNeeded() {
        guard pendingFocusWorkItem == nil else { return }
        let needsWork = (self.window?.isKeyWindow == false)
            || (GnoixMultitaskManager.shared.focusedSessionID != session.id)
        guard needsWork else { return }

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingFocusWorkItem = nil
            if self.window?.isKeyWindow == false {
                self.window?.makeKey()
            }
            if GnoixMultitaskManager.shared.focusedSessionID != self.session.id {
                // 会话重新获得焦点：允许再授权一次键盘焦点，避免切换窗口后无法输入
                self.session.sceneVC.resetKeyboardFocusRequestFlag()
                self.onFocus?(self.session.id)
            }
            self.session.sceneVC.requestKeyboardFocus()
        }
        pendingFocusWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    @objc private func handlePiPTap() {
        GnoixMultitaskManager.shared.togglePiP(for: session.id)
    }

    @objc private func handleMinimizeTap() {
        onMinimize?(session.id)
    }

    @objc private func handleMaximizeTap() {
        if !session.isMaximized {
            savedFloatingFrame = frame
        }
        onToggleMaximize?(session.id)
    }

    @objc private func handleCloseTap() {
        onClose?(session.id)
    }

    private func resolveSnapTarget(fingerPoint: CGPoint, in parent: UIView) -> GnoixWindowSnapTarget? {
        let bounds = parent.bounds
        guard bounds.width > 200, bounds.height > 200 else { return nil }
        let safe = parent.safeAreaInsets
        let pad: CGFloat = 6
        let gap: CGFloat = 8

        let usableX = safe.left + pad
        let usableY = safe.top + pad
        let usableW = max(bounds.width - safe.left - safe.right - pad * 2, 220)
        let usableH = max(bounds.height - safe.top - safe.bottom - pad * 2, 220)

        if bounds.width >= bounds.height {
            // 横屏 / 折叠屏宽屏：左右 5:5 磁吸分屏
            let halfW = floor((usableW - gap) * 0.5)
            if fingerPoint.x <= safe.left + 44 {
                return GnoixWindowSnapTarget(
                    zone: .leftHalf,
                    frame: CGRect(x: usableX, y: usableY, width: halfW, height: usableH)
                )
            }
            if fingerPoint.x >= bounds.width - safe.right - 44 {
                return GnoixWindowSnapTarget(
                    zone: .rightHalf,
                    frame: CGRect(x: usableX + halfW + gap, y: usableY, width: halfW, height: usableH)
                )
            }
        } else {
            // 竖屏手机：上下 5:5 磁吸分屏
            let halfH = floor((usableH - gap) * 0.5)
            if fingerPoint.y <= safe.top + 38 {
                return GnoixWindowSnapTarget(
                    zone: .topHalf,
                    frame: CGRect(x: usableX, y: usableY, width: usableW, height: halfH)
                )
            }
            if fingerPoint.y >= bounds.height - safe.bottom - 52 {
                return GnoixWindowSnapTarget(
                    zone: .bottomHalf,
                    frame: CGRect(x: usableX, y: usableY + halfH + gap, width: usableW, height: halfH)
                )
            }
        }
        return nil
    }

    @objc private func handleTitleBarPan(_ gesture: UIPanGestureRecognizer) {
        guard !session.isMaximized, let parent = superview else { return }
        if gesture.state == .began {
            onFocus?(session.id)
            activeSnapTarget = nil
        }
        let trans = gesture.translation(in: parent)
        gesture.setTranslation(.zero, in: parent)

        var next = frame
        next.origin.x += trans.x
        next.origin.y += trans.y
        let safe = parent.safeAreaInsets
        next.origin.x = min(max(next.origin.x, safe.left - next.width * 0.4), parent.bounds.width - safe.right - next.width * 0.6)
        next.origin.y = min(max(next.origin.y, safe.top + 2), parent.bounds.height - safe.bottom - 44)
        frame = next
        savedFloatingFrame = next
        if next.height > next.width {
            canonicalFloatingFrame = next
        }

        let finger = gesture.location(in: parent)
        if gesture.state == .changed {
            let candidate = resolveSnapTarget(fingerPoint: finger, in: parent)
            if candidate != activeSnapTarget {
                activeSnapTarget = candidate
                onSnapPreviewChanged?(candidate, self)
            }
        } else if gesture.state == .ended || gesture.state == .cancelled {
            let snapped = activeSnapTarget
            activeSnapTarget = nil
            onSnapPreviewChanged?(nil, self)

            if let target = snapped, gesture.state == .ended {
                savedFloatingFrame = target.frame
                if target.frame.height > target.frame.width {
                    canonicalFloatingFrame = target.frame
                }
                UIView.animate(
                    withDuration: 0.28,
                    delay: 0,
                    usingSpringWithDamping: 0.84,
                    initialSpringVelocity: 0.4,
                    options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
                ) {
                    self.frame = target.frame
                    self.layoutIfNeeded()
                } completion: { [weak self] _ in
                    guard let self else { return }
                    self.session.sceneVC.updateSceneFrame()
                }
                onFloatingFrameCommitted?(session, target.frame, parent.bounds)
            } else {
                onFloatingFrameCommitted?(session, next, parent.bounds)
            }
        }
    }

    @objc private func handleResizePan(_ gesture: UIPanGestureRecognizer) {
        guard !session.isMaximized, let parent = superview else { return }
        if gesture.state == .began {
            onFocus?(session.id)
        }
        let trans = gesture.translation(in: parent)
        gesture.setTranslation(.zero, in: parent)

        var next = frame
        let safe = parent.safeAreaInsets
        let maxW = max(parent.bounds.width - safe.right - next.origin.x - 4, 220)
        let maxH = max(parent.bounds.height - safe.bottom - next.origin.y - 4, 220)
        next.size.width = min(max(next.size.width + trans.x, 220), maxW)
        next.size.height = min(max(next.size.height + trans.y, 220), maxH)
        frame = next
        savedFloatingFrame = next
        if next.height > next.width {
            canonicalFloatingFrame = next
        }
        // 关键性能优化：拖拽过程中仅改变外层视图物理 Frame，只在手势结束/取消时才下发跨进程 FBScene Settings 更新，彻底消除 120Hz 下的重绘风暴与掉帧
        if gesture.state == .ended || gesture.state == .cancelled {
            session.sceneVC.updateSceneFrame()
            onFloatingFrameCommitted?(session, next, parent.bounds)
        }
    }
}

