//
//  GnoixMultitaskOverlayController+DockAndEdge.swift
//  Gnoix
//
//  多任务侧边栏展开/收起、边缘无痕手势交互、跨进程触摸感知与缩放滑块浮窗
//

import UIKit

extension GnoixMultitaskOverlayController {
    var isEdgeSwipeStyle: Bool {
        GnoixMultitaskManager.shared.sidebarStyle == .edgeSwipe
    }

    public func refreshDockAppearance() {
        dockPillView.collapsedAlpha = CGFloat(GnoixMultitaskManager.shared.collapsedDockOpacity)
        dockPillView.applyBeadStyle(GnoixMultitaskManager.shared.beadStyle)
        dockPillView.applyTriggerGuard()
        if !isEdgeSwipeStyle && isDockEdgeHidden && !GnoixMultitaskManager.shared.sessions.isEmpty {
            dockPillView.alpha = dockPillView.collapsedAlpha
        }
    }

    public func refreshSidebarStyle() {
        dockPillView.isEdgeSwipeMode = isEdgeSwipeStyle
        guard isViewLoaded else { return }
        if GnoixSwitcherPluginManager.shared.isPluginOwningMultitaskSidebar {
            dockPillView.isHidden = true
            dockPillView.alpha = 0.0
            edgeGlowView.isHidden = true
            rightEdgeCaptureView.isUserInteractionEnabled = false
            removeSidebarDismissMask()
            return
        }
        if GnoixMultitaskManager.shared.sessions.isEmpty {
            dockPillView.isHidden = true
            updateRightEdgeCaptureFrame()
            return
        }
        if isDockEdgeHidden {
            if isEdgeSwipeStyle {
                // 切到边缘手势模式：折叠态立刻完全隐形，启用右边缘热区
                dockPillView.isEdgeHidden = true
                dockPillView.alpha = 0.0
                dockPillView.isHidden = true
                dockPillView.transform = .identity
            } else {
                // 切到折叠微珠模式：显现贴边灵动微珠按钮
                dockPillView.isEdgeHidden = true
                dockPillView.isHidden = false
                dockPillView.transform = .identity
                layoutDockPill()
                dockPillView.layoutIfNeeded()
                dockPillView.alpha = dockPillView.collapsedAlpha
                view.bringSubviewToFront(dockPillView)
            }
        } else {
            layoutDockPill()
            dockPillView.layoutIfNeeded()
        }
        updateRightEdgeCaptureFrame()
    }


    public func setDockEdgeHidden(_ hidden: Bool, animated: Bool, fromInteractiveDrag: Bool = false) {
        let changed = (isDockEdgeHidden != hidden)
        isDraggingDock = false
        isDockEdgeHidden = hidden
        dockPillView.isEdgeSwipeMode = isEdgeSwipeStyle

        if hidden {
            isEdgeRevealedTemporarily = false
            cancelDockAutoHideTimer()
            dismissScaleSliderPopup(animated: false)
            removeSidebarDismissMask()

            if (changed || fromInteractiveDrag) && animated {
                sidebarCloseHaptic.prepare()
                sidebarCloseHaptic.impactOccurred(intensity: 0.85)
            }

            if isEdgeSwipeStyle {
                // 边缘手势模式：整体带着内容干脆利落地滑入屏幕右缘并柔和淡出（不掏空、不发飘）
                if animated && !dockPillView.isHidden {
                    let slideOutX = max(dockPillView.bounds.width, 68) + 18
                    UIView.animate(
                        withDuration: 0.26,
                        delay: 0,
                        usingSpringWithDamping: 0.92,
                        initialSpringVelocity: 0.35,
                        options: [.allowUserInteraction, .beginFromCurrentState]
                    ) {
                        self.dockPillView.transform = CGAffineTransform(translationX: slideOutX, y: 0).scaledBy(x: 0.86, y: 0.96)
                        self.dockPillView.alpha = 0.0
                    } completion: { _ in
                        if self.isDockEdgeHidden && self.isEdgeSwipeStyle && !self.isInteractiveEdgeDragging {
                            self.dockPillView.isEdgeHidden = true
                            self.dockPillView.isHidden = true
                            self.dockPillView.transform = .identity
                            self.dockPillView.resetContentVisibility()
                        }
                    }
                } else {
                    dockPillView.isEdgeHidden = true
                    dockPillView.alpha = 0.0
                    dockPillView.isHidden = true
                    dockPillView.transform = .identity
                    dockPillView.resetContentVisibility()
                }
            } else {
                // 折叠微珠模式：优雅二段交接 — 玻璃抽屉向停靠边收拢压缩淡出，随即极简贴边光条弹性舒展浮现
                let hasSessions = !GnoixMultitaskManager.shared.sessions.isEmpty
                dockPillView.isHidden = !hasSessions
                if animated && hasSessions && changed {
                    let dir: CGFloat = dockPinnedRight ? 1.0 : -1.0
                    UIView.animate(
                        withDuration: 0.19,
                        delay: 0,
                        options: [.curveEaseIn, .allowUserInteraction, .beginFromCurrentState]
                    ) {
                        self.dockPillView.transform = CGAffineTransform(translationX: dir * 26, y: 0).scaledBy(x: 0.42, y: 0.72)
                        self.dockPillView.alpha = 0.0
                    } completion: { _ in
                        guard self.isDockEdgeHidden && !self.isEdgeSwipeStyle else { return }
                        self.dockPillView.isEdgeHidden = true
                        self.dockPillView.transform = .identity
                        self.layoutDockPill()
                        self.dockPillView.layoutIfNeeded()
                        self.dockPillView.transform = CGAffineTransform(scaleX: 0.85, y: 0.45)
                        self.dockPillView.alpha = 0.0
                        UIView.animate(
                            withDuration: 0.28,
                            delay: 0,
                            usingSpringWithDamping: 0.76,
                            initialSpringVelocity: 0.65,
                            options: [.allowUserInteraction, .beginFromCurrentState]
                        ) {
                            self.dockPillView.transform = .identity
                            self.dockPillView.alpha = self.dockPillView.collapsedAlpha
                        }
                    }
                } else {
                    dockPillView.isEdgeHidden = true
                    dockPillView.transform = .identity
                    layoutDockPill()
                    dockPillView.alpha = hasSessions ? dockPillView.collapsedAlpha : 0.0
                    dockPillView.layoutIfNeeded()
                }
            }
        } else {
            // 呼出展开侧边栏
            cancelDockAutoHideTimer()
            dockPillView.isPinnedRight = dockPinnedRight
            dockPillView.isEdgeHidden = false
            dockPillView.isHidden = false
            view.bringSubviewToFront(dockPillView)
            overlayWindow?.isHidden = false
            addSidebarDismissMask()

            let bounds = view.bounds.isEmpty ? activeCanvasBounds : view.bounds
            let safe = view.safeAreaInsets
            dockPillView.updateCanvasMetrics(canvasHeight: bounds.height, safeTop: safe.top, safeBottom: safe.bottom)

            if !fromInteractiveDrag {
                dockPillView.transform = .identity
                layoutDockPill()
                dockPillView.layoutIfNeeded()
            }

            if changed && !fromInteractiveDrag && animated {
                sidebarOpenHaptic.prepare()
                sidebarOpenHaptic.impactOccurred(intensity: 1.0)
            }

            if animated {
                if !fromInteractiveDrag && changed {
                    if isEdgeSwipeStyle {
                        let slideInX = max(dockPillView.bounds.width, 68) + 18
                        dockPillView.transform = CGAffineTransform(translationX: slideInX, y: 0).scaledBy(x: 0.88, y: 0.96)
                        dockPillView.alpha = 0.0
                    } else {
                        let dir: CGFloat = dockPinnedRight ? 1.0 : -1.0
                        dockPillView.transform = CGAffineTransform(translationX: dir * 26, y: 0).scaledBy(x: 0.58, y: 0.78)
                        dockPillView.alpha = 0.0
                    }
                }
                UIView.animate(
                    withDuration: 0.36,
                    delay: 0,
                    usingSpringWithDamping: 0.76,
                    initialSpringVelocity: 0.7,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    self.dockPillView.transform = .identity
                    self.dockPillView.alpha = 1.0
                }
                if changed && !fromInteractiveDrag {
                    dockPillView.animateContentRevealCascade()
                } else {
                    dockPillView.resetContentVisibility()
                }
            } else {
                dockPillView.transform = .identity
                dockPillView.alpha = 1.0
                dockPillView.resetContentVisibility()
            }

            resetDockAutoHideTimer()
        }
        updateRightEdgeCaptureFrame()
    }

    // MARK: - 侧边栏遮罩点击收起机制

    func addSidebarDismissMask() {
        let maskBounds = view.bounds.isEmpty ? activeCanvasBounds : view.bounds
        if let existing = sidebarDismissMaskView {
            existing.frame = maskBounds
            maintainDockOverlayZOrder()
            return
        }
        let mask = GnoixMultitaskDismissMaskView(frame: maskBounds)
        mask.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mask.passthroughViews = [dockPillView]
        mask.onDismiss = { [weak self] in
            guard let self else { return }
            self.setDockEdgeHidden(true, animated: true)
        }
        view.insertSubview(mask, belowSubview: dockPillView)
        self.sidebarDismissMaskView = mask
        maintainDockOverlayZOrder()
    }

    func removeSidebarDismissMask() {
        sidebarDismissMaskView?.removeFromSuperview()
        sidebarDismissMaskView = nil
    }

    // MARK: - 侧边栏展开后自动收起定时器

    func resetDockAutoHideTimer() {
        cancelDockAutoHideTimer()
        guard !isDockEdgeHidden else { return }
        dockAutoHideTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: false) { [weak self] _ in
            DispatchQueue.main.async {
                self?.handleDockAutoHideTimer()
            }
        }
    }

    func cancelDockAutoHideTimer() {
        dockAutoHideTimer?.invalidate()
        dockAutoHideTimer = nil
    }

    func handleDockAutoHideTimer() {
        guard !isDockEdgeHidden else { return }
        if scaleSliderPopupView != nil || isDraggingDock {
            resetDockAutoHideTimer()
            return
        }
        setDockEdgeHidden(true, animated: true)
    }

    func notifyDockUserActivity() {
        if !isDockEdgeHidden {
            resetDockAutoHideTimer()
        }
    }

    // MARK: - 屏幕右侧边缘从外往里滑手势捕获

    func setupRightEdgeGestures() {
        if isRightEdgeGestureSetup {
            updateRightEdgeCaptureFrame()
            return
        }
        isRightEdgeGestureSetup = true

        // 核心原理（iOS 多进程 CALayerHost / BackBoardd 触摸路由铁律）：
        // backgroundColor = .clear (alpha == 0) 的 CALayer 会被 Render Server 跳过并直接穿透给下层 LiveProcess 子进程，
        // 导致宿主进程完全收不到边缘触摸事件！
        // 使用 alpha = 0.015（高于 CoreAnimation 0.01 透明穿透阈值，但人眼完全不可见），
        // 既实现视觉上 100% 无痕隐形，又确保 BackBoardd 必将屏幕最右边缘触摸路由给宿主以触发侧边栏呼出！
        rightEdgeCaptureView.backgroundColor = UIColor(white: 0.5, alpha: 0.004)
        rightEdgeCaptureView.tag = 99901
        rightEdgeCaptureView.isUserInteractionEnabled = true
        if rightEdgeCaptureView.superview == nil {
            view.addSubview(rightEdgeCaptureView)
        }
        if edgeGlowView.superview == nil {
            edgeGlowView.isHidden = true
            edgeGlowView.alpha = 0.0
            view.addSubview(edgeGlowView)
        }

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleRightEdgeSwipe(_:)))
        pan.delaysTouchesBegan = false
        pan.cancelsTouchesInView = false
        pan.delegate = self
        rightEdgeCaptureView.addGestureRecognizer(pan)
        self.rightEdgePanGesture = pan

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleRightEdgeLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        longPress.delaysTouchesBegan = false
        longPress.cancelsTouchesInView = false
        longPress.delegate = self
        rightEdgeCaptureView.addGestureRecognizer(longPress)
        self.rightEdgeLongPressGesture = longPress

        let swipeRight = UISwipeGestureRecognizer(target: self, action: #selector(handleDockSwipeRight))
        swipeRight.direction = .right
        dockPillView.addGestureRecognizer(swipeRight)

        updateRightEdgeCaptureFrame()
    }

    @objc func handleRightEdgeLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        guard isEdgeSwipeStyle else { return }
        guard GnoixMultitaskManager.shared.sidebarTriggerGuard == .strict else { return }
        guard !GnoixMultitaskManager.shared.sessions.isEmpty else { return }
        guard isDockEdgeHidden else { return }
        setDockEdgeHidden(false, animated: true)
    }

    @objc func handleRightEdgeSwipe(_ gesture: UIPanGestureRecognizer) {
        guard isEdgeSwipeStyle else { return }
        guard !GnoixMultitaskManager.shared.sessions.isEmpty else { return }
        guard isDockEdgeHidden || isInteractiveEdgeDragging else { return }

        let guardMode = GnoixMultitaskManager.shared.sidebarTriggerGuard
        let trans = gesture.translation(in: view)
        let velocity = gesture.velocity(in: view)
        let touchLoc = gesture.location(in: view)
        let bounds = view.bounds.isEmpty ? activeCanvasBounds : view.bounds
        let slideWidth = max(dockPillView.intrinsicContentSize.width, 68) + 22

        switch gesture.state {
        case .began:
            isInteractiveEdgeDragging = true
            hasPassedInteractiveThreshold = false
            sidebarOpenHaptic.prepare()
            sidebarCloseHaptic.prepare()

            let safe = view.safeAreaInsets
            dockPillView.isEdgeSwipeMode = true
            dockPillView.isPinnedRight = true
            dockPillView.isEdgeHidden = false
            dockPillView.resetContentVisibility()
            dockPillView.updateCanvasMetrics(canvasHeight: bounds.height, safeTop: safe.top, safeBottom: safe.bottom)
            dockPillView.transform = .identity
            layoutDockPill()
            dockPillView.layoutIfNeeded()
            dockPillView.isHidden = false
            dockPillView.alpha = 0.0
            dockPillView.transform = CGAffineTransform(translationX: slideWidth, y: 0).scaledBy(x: 0.90, y: 0.90)

            let clampH: CGFloat = 112
            let clampY = min(max(touchLoc.y, safe.top + clampH * 0.5), bounds.height - safe.bottom - clampH * 0.5)
            edgeGlowView.frame = CGRect(x: bounds.width - 22, y: clampY - clampH * 0.5, width: 22, height: clampH)
            if guardMode == .balanced {
                // 防误触模式：等确认明显向内横滑再显露边缘微光，避免竖滑擦边闪烁
                edgeGlowView.isHidden = true
                edgeGlowView.alpha = 0.0
            } else {
                edgeGlowView.isHidden = false
                edgeGlowView.alpha = 0.35
            }
            view.bringSubviewToFront(edgeGlowView)
            view.bringSubviewToFront(dockPillView)
            view.bringSubviewToFront(rightEdgeCaptureView)

        case .changed:
            guard isInteractiveEdgeDragging else { return }
            let inwardDist = max(0, -trans.x)
            if guardMode == .balanced && !(inwardDist >= 10 && abs(trans.x) >= abs(trans.y)) {
                dockPillView.transform = CGAffineTransform(translationX: slideWidth, y: 0).scaledBy(x: 0.90, y: 0.90)
                dockPillView.alpha = 0.0
                edgeGlowView.isHidden = true
                edgeGlowView.alpha = 0.0
                return
            }

            let progress = min(inwardDist / 68.0, 1.0)
            // 超过完全展开距离时，增加精致橡胶阻尼拉伸感
            let overshoot: CGFloat = inwardDist > 68.0 ? log1p((inwardDist - 68.0) / 36.0) * 7.0 : 0.0
            let tx = slideWidth * (1.0 - progress) - overshoot
            let scale = 0.90 + 0.10 * progress
            dockPillView.transform = CGAffineTransform(translationX: tx, y: 0).scaledBy(x: scale, y: scale)
            dockPillView.alpha = min(1.0, progress * 1.25)

            // 边缘微光跟随手指高度，前段渐亮，侧边栏实体滑出后自然消散
            let safe = view.safeAreaInsets
            let glowH = edgeGlowView.bounds.height
            let clampedY = min(max(touchLoc.y, safe.top + glowH * 0.5), bounds.height - safe.bottom - glowH * 0.5)
            edgeGlowView.center.y = clampedY
            let glowAlpha: CGFloat = progress < 0.42
                ? (0.35 + (progress / 0.42) * 0.60)
                : max(0.0, 0.95 * (1.0 - (progress - 0.42) / 0.45))
            edgeGlowView.isHidden = glowAlpha <= 0.01
            edgeGlowView.alpha = glowAlpha

            // 首次越过临界点时，触发一次极轻的“拉到位”触感反馈
            if progress >= 0.45 && !hasPassedInteractiveThreshold {
                hasPassedInteractiveThreshold = true
                sidebarCloseHaptic.impactOccurred(intensity: 0.55)
            } else if progress < 0.35 && hasPassedInteractiveThreshold {
                hasPassedInteractiveThreshold = false
            }

        case .ended, .cancelled, .failed:
            guard isInteractiveEdgeDragging else { return }
            isInteractiveEdgeDragging = false
            hasPassedInteractiveThreshold = false

            UIView.animate(withDuration: 0.20, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.edgeGlowView.alpha = 0.0
            } completion: { _ in
                if !self.isInteractiveEdgeDragging {
                    self.edgeGlowView.isHidden = true
                }
            }

            let inwardDist = max(0, -trans.x)
            let shouldOpen: Bool
            switch guardMode {
            case .standard:
                shouldOpen = (inwardDist >= 34 && abs(trans.x) >= abs(trans.y) * 1.1) ||
                    (velocity.x < -260 && abs(velocity.x) >= abs(velocity.y) * 1.1)
            case .balanced:
                shouldOpen = (inwardDist >= 46 && abs(trans.x) >= abs(trans.y) * 1.45) ||
                    (velocity.x < -380 && abs(velocity.x) >= abs(velocity.y) * 1.5)
            case .strict:
                shouldOpen = (inwardDist >= 32 && abs(trans.x) >= abs(trans.y) * 1.0) ||
                    (velocity.x < -240 && abs(velocity.x) >= abs(velocity.y) * 1.0)
            }

            if shouldOpen {
                setDockEdgeHidden(false, animated: true, fromInteractiveDrag: true)
            } else {
                // 未拉到位：柔和弹回右侧边缘外隐形
                UIView.animate(
                    withDuration: 0.24,
                    delay: 0,
                    usingSpringWithDamping: 0.88,
                    initialSpringVelocity: 0.4,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    self.dockPillView.transform = CGAffineTransform(translationX: slideWidth, y: 0).scaledBy(x: 0.90, y: 0.90)
                    self.dockPillView.alpha = 0.0
                } completion: { _ in
                    if self.isDockEdgeHidden && !self.isInteractiveEdgeDragging {
                        self.dockPillView.isEdgeHidden = true
                        self.dockPillView.isHidden = true
                        self.dockPillView.transform = .identity
                    }
                }
            }

        default:
            break
        }
    }

    @objc func handleDockSwipeRight() {
        guard !isDockEdgeHidden else { return }
        setDockEdgeHidden(true, animated: true)
    }

    func updateRightEdgeCaptureFrame() {
        guard isViewLoaded else { return }
        let bounds = view.bounds.isEmpty ? activeCanvasBounds : view.bounds
        let safe = view.safeAreaInsets
        let guardMode = GnoixMultitaskManager.shared.sidebarTriggerGuard
        let width: CGFloat
        switch guardMode {
        case .standard:
            width = 12.0
            rightEdgePanGesture?.minimumNumberOfTouches = 1
        case .balanced:
            width = 10.0
            rightEdgePanGesture?.minimumNumberOfTouches = 1
        case .strict:
            width = 14.0
            rightEdgePanGesture?.minimumNumberOfTouches = 2
        }
        let topInset = max(safe.top, 44.0)
        let bottomInset = max(safe.bottom, 30.0)
        let height = max(bounds.height - topInset - bottomInset, 120.0)
        rightEdgeCaptureView.frame = CGRect(x: bounds.width - width, y: topInset, width: width, height: height)
        let hasActiveSessions = !GnoixMultitaskManager.shared.sessions.isEmpty
        // 仅在「边缘手势」模式 + 有运行中会话 + 侧边栏折叠时激活右侧透明捕获热区
        let shouldCapture = isEdgeSwipeStyle && hasActiveSessions && isDockEdgeHidden
        rightEdgeCaptureView.isHidden = !shouldCapture
        rightEdgePanGesture?.isEnabled = shouldCapture
        rightEdgeLongPressGesture?.isEnabled = shouldCapture && (guardMode == .strict)
        if shouldCapture {
            overlayWindow?.isHidden = false
            view.bringSubviewToFront(rightEdgeCaptureView)
        }
    }

    // MARK: - 跨进程触摸感知

    public func setupTouchActivityDarwinObserver() {
        guard !touchActivityDarwinObserverRegistered else { return }
        touchActivityDarwinObserverRegistered = true
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer = observer else { return }
                let controller = Unmanaged<GnoixMultitaskOverlayController>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async {
                    controller.notifyScreenUserInteraction()
                }
            },
            "cn.oily.gnoix.multitask.touch_activity" as CFString,
            nil,
            .deliverImmediately
        )
    }

    func setupScreenEdgePanGesture() {
        setupRightEdgeGestures()
    }

    public func notifyScreenUserInteraction() {
        guard !GnoixMultitaskManager.shared.sessions.isEmpty else { return }
        if !isDockEdgeHidden {
            resetDockAutoHideTimer()
        }
    }


    func updateDockVisibility() {
        let manager = GnoixMultitaskManager.shared
        let sessions = manager.sessions
        let anyMaximized = sessions.contains(where: { $0.isRunning && $0.isMaximized && !$0.isMinimized && !$0.isInPiP })

        if anyMaximized != lastFullscreenMode {
            lastFullscreenMode = anyMaximized
            // 进入全屏时自动缩回；折叠状态下始终保持无痕隐形，不自动弹出
            if anyMaximized && !isDockEdgeHidden {
                setDockEdgeHidden(true, animated: true)
            }
        }
        dockPillView.collapsedAlpha = CGFloat(manager.collapsedDockOpacity)

        let focusedSession = sessions.first(where: { $0.id == manager.focusedSessionID && $0.isRunning && !$0.isMinimized })
            ?? sessions.last(where: { $0.isRunning && !$0.isMinimized })

        dockPillView.update(sessions: sessions.filter { $0.isRunning }, focusedSession: focusedSession)

        if GnoixSwitcherPluginManager.shared.isPluginOwningMultitaskSidebar {
            cancelDockAutoHideTimer()
            removeSidebarDismissMask()
            dockPillView.isHidden = true
            dockPillView.alpha = 0.0
            edgeGlowView.isHidden = true
            rightEdgeCaptureView.isUserInteractionEnabled = false
            if sessions.isEmpty && cardViews.isEmpty {
                overlayWindow?.isHidden = true
            } else {
                overlayWindow?.isHidden = false
            }
            return
        }

        if sessions.isEmpty {
            cancelDockAutoHideTimer()
            removeSidebarDismissMask()
            dockPillView.isHidden = true
            dockPillView.alpha = 0.0
            if cardViews.isEmpty {
                overlayWindow?.isHidden = true
            }
        } else {
            // 有运行中会话时保持覆盖层激活
            overlayWindow?.isHidden = false
            dockPillView.isEdgeSwipeMode = isEdgeSwipeStyle
            if !isDockEdgeHidden {
                dockPillView.isHidden = false
                addSidebarDismissMask()
                maintainDockOverlayZOrder()
            } else if !isEdgeSwipeStyle {
                // 折叠微珠模式：显示紧贴屏幕最边缘的隐藏胶囊
                dockPillView.isEdgeHidden = true
                dockPillView.isHidden = false
                dockPillView.alpha = dockPillView.collapsedAlpha
                maintainDockOverlayZOrder()
            } else if !isInteractiveEdgeDragging {
                dockPillView.isHidden = true
                dockPillView.alpha = 0.0
            }
        }
        if !isDraggingDock && !dockPillView.isHidden && dockPillView.transform == .identity && !isInteractiveEdgeDragging {
            layoutDockPill()
        }
        updateRightEdgeCaptureFrame()
    }

    func layoutDockPill(overrideCanvasSize: CGSize? = nil) {
        guard !isDraggingDock else { return }
        let bounds: CGRect
        if let overrideSize = overrideCanvasSize, overrideSize.width > 10, overrideSize.height > 10 {
            bounds = CGRect(origin: .zero, size: overrideSize)
        } else {
            bounds = view.bounds.isEmpty ? activeCanvasBounds : view.bounds
        }
        let safe = view.safeAreaInsets
        dockPillView.updateCanvasMetrics(canvasHeight: bounds.height, safeTop: safe.top, safeBottom: safe.bottom)
        let size = dockPillView.intrinsicContentSize
        let effectiveRightInset = max(safe.right, duoRightBarInset)
        let effectiveLeftInset = max(safe.left, 0)

        let targetX: CGFloat
        if !isEdgeSwipeStyle && isDockEdgeHidden {
            // 隐藏胶囊直接紧贴物理屏幕最边缘，不考虑安全距离
            targetX = dockPinnedRight ? (bounds.width - size.width) : 0
        } else {
            let drawerMargin: CGFloat = 6
            targetX = (dockPinnedRight || isEdgeSwipeStyle)
                ? (bounds.width - effectiveRightInset - size.width - drawerMargin)
                : (effectiveLeftInset + drawerMargin)
        }
        let defaultCenterY = bounds.height * 0.46
        let targetCenterY: CGFloat
        if let ratio = dockCenterYRatio, GnoixMultitaskManager.shared.rememberDockPosition {
            targetCenterY = bounds.height * ratio
        } else {
            targetCenterY = defaultCenterY
        }
        let maxAllowedHeight = max(bounds.height - safe.top - safe.bottom - 20.0, 112.0)
        let finalHeight = (!isEdgeSwipeStyle && isDockEdgeHidden) ? size.height : min(size.height, maxAllowedHeight)
        let halfH = finalHeight * 0.5
        let minY = safe.top + 8 + halfH
        let maxY = max(minY, bounds.height - safe.bottom - 12 - halfH)
        let clampedCenterY = min(max(targetCenterY, minY), maxY)
        let clampedY = max(safe.top + 8, clampedCenterY - halfH)
        let prevTransform = dockPillView.transform
        dockPillView.transform = .identity
        dockPillView.frame = CGRect(x: targetX, y: clampedY, width: size.width, height: finalHeight)
        dockPillView.transform = prevTransform
        sidebarDismissMaskView?.frame = bounds
        scaleSliderDismissMaskView?.frame = bounds
    }

    @objc func handleDockPan(_ gesture: UIPanGestureRecognizer) {
        guard !GnoixMultitaskManager.shared.sessions.isEmpty else { return }
        notifyScreenUserInteraction()
        syncOverlayWindowFrameIfNeeded()
        let trans = gesture.translation(in: view)
        let velocity = gesture.velocity(in: view)
        let bounds = view.bounds.isEmpty ? activeCanvasBounds : view.bounds
        let safe = view.safeAreaInsets

        // 折叠微珠模式：与单开插件 LCSwitcher 完全一致的直接拖动逻辑
        // - 向内明显水平滑动：立即呼出展开侧边栏；
        // - 直接上下/自由拖动（无需长按等待）：微珠即时跟手移动，松手按速度与位置弹性吸附至左/右边缘并持久化高度。
        if isDockEdgeHidden {
            guard !isEdgeSwipeStyle else { return }
            let loc = gesture.location(in: view)
            switch gesture.state {
            case .began:
                isDraggingDock = false
                cancelDockAutoHideTimer()
                dockPillView.cancelEdgeRevealTracking()
            case .changed:
                if !isDraggingDock {
                    let guardMode = GnoixMultitaskManager.shared.sidebarTriggerGuard
                    if guardMode != .strict {
                        let ratioThreshold: CGFloat = (guardMode == .balanced) ? 1.65 : 1.5
                        let minDist: CGFloat = (guardMode == .balanced) ? 34 : 22
                        let minVel: CGFloat = (guardMode == .balanced) ? 320 : 220
                        let isHorizontalDominant = abs(trans.x) > abs(trans.y) * ratioThreshold
                        let isSwipingInward = dockPinnedRight
                            ? (isHorizontalDominant && (trans.x < -minDist || velocity.x < -minVel))
                            : (isHorizontalDominant && (trans.x > minDist || velocity.x > minVel))
                        if isSwipingInward {
                            gesture.state = .cancelled
                            setDockEdgeHidden(false, animated: true)
                            return
                        }
                    }
                    // 位移超过 6pt 即进入跟手拖动模式（无需长按）
                    if hypot(trans.x, trans.y) < 6 {
                        return
                    }
                    isDraggingDock = true
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    UIView.animate(withDuration: 0.14, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                        self.dockPillView.transform = CGAffineTransform(scaleX: 1.12, y: 1.08)
                        self.dockPillView.alpha = 1.0
                    }
                }
                let clampedY = min(max(loc.y, safe.top + 28), bounds.height - safe.bottom - 28)
                let clampedX = min(max(loc.x, 12), bounds.width - 12)
                dockPillView.center = CGPoint(x: clampedX, y: clampedY)
            case .ended, .cancelled, .failed:
                if isDraggingDock {
                    isDraggingDock = false
                    let projectedX = dockPillView.center.x + velocity.x * 0.08
                    dockPinnedRight = projectedX >= bounds.width * 0.5
                    if bounds.height > 0 {
                        dockCenterYRatio = min(max(dockPillView.center.y / bounds.height, 0.10), 0.90)
                    }
                    UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.7)
                    UIView.animate(
                        withDuration: 0.28,
                        delay: 0,
                        usingSpringWithDamping: 0.80,
                        initialSpringVelocity: 0.45,
                        options: [.allowUserInteraction, .beginFromCurrentState]
                    ) {
                        self.dockPillView.transform = .identity
                        self.layoutDockPill()
                        self.dockPillView.alpha = self.dockPillView.collapsedAlpha
                    }
                }
            default:
                break
            }
            return
        }

        // 展开状态下：禁止拖动移动整个侧边栏（避免干扰应用列表上下滚动），
        // 仅在明显向外侧水平滑动时触发平滑收起。
        let isHorizontalDominant = abs(trans.x) > abs(trans.y) * 1.35
        let isSwipingOutward = (dockPinnedRight || isEdgeSwipeStyle)
            ? (isHorizontalDominant && (trans.x > 22 || velocity.x > 180))
            : (isHorizontalDominant && (trans.x < -22 || velocity.x < -180))
        if isSwipingOutward {
            isDraggingDock = false
            gesture.state = .cancelled
            setDockEdgeHidden(true, animated: true)
            return
        }

        if gesture.state == .began {
            cancelDockAutoHideTimer()
        } else if gesture.state == .ended || gesture.state == .cancelled {
            resetDockAutoHideTimer()
        }
    }

    // MARK: - 侧边栏缩放滑块浮窗

    func toggleScaleSliderPopup(for sessionID: String, sourceButton: UIButton) {
        if let existing = scaleSliderPopupView {
            let isSame = (existing.sessionID == sessionID)
            dismissScaleSliderPopup(animated: true)
            if isSame { return }
        }
        presentScaleSliderPopup(for: sessionID, sourceButton: sourceButton)
    }

    func presentScaleSliderPopup(for sessionID: String, sourceButton: UIButton) {
        guard let session = GnoixMultitaskManager.shared.sessions.first(where: { $0.id == sessionID }) else { return }
        dismissScaleSliderPopup(animated: false)

        let mask = GnoixMultitaskDismissMaskView(frame: view.bounds)
        mask.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mask.passthroughViews = [dockPillView]
        mask.onDismiss = { [weak self] in
            guard let self else { return }
            // 面板是在缩放按钮的 touchUpInside 里加入视图树的，同一次触摸的 hitTest
            // 很可能紧接着就落到新建的遮罩上，导致面板"闪现即关"，表现为滑块完全失效。
            // 这里加一个极短的静默期，把这一类自触关闭过滤掉。
            guard CACurrentMediaTime() - self.scaleSliderPresentedAt > 0.25 else { return }
            self.dismissScaleSliderPopup(animated: true)
        }
        view.addSubview(mask)
        self.scaleSliderDismissMaskView = mask
        self.scaleSliderPresentedAt = CACurrentMediaTime()

        let popup = GnoixMultitaskScaleSliderPopupView(sessionID: sessionID, initialScale: session.scaleRatio)
        let popupWidth: CGFloat = 46
        let popupHeight: CGFloat = 196

        // 计算贴靠 Dock Pill 的坐标
        let buttonFrame = sourceButton.convert(sourceButton.bounds, to: view)
        let targetX: CGFloat
        if dockPinnedRight {
            targetX = dockPillView.frame.minX - popupWidth - 8
        } else {
            targetX = dockPillView.frame.maxX + 8
        }

        let safe = view.safeAreaInsets
        var targetY = buttonFrame.midY - popupHeight * 0.5
        let minY = safe.top + 8
        let maxY = max(minY, view.bounds.height - safe.bottom - popupHeight - 8)
        targetY = min(max(targetY, minY), maxY)

        popup.frame = CGRect(x: targetX, y: targetY, width: popupWidth, height: popupHeight)

        popup.onScaleChanged = { [weak self] newScale in
            GnoixMultitaskManager.shared.setScale(newScale, for: sessionID)
            self?.dockPillView.activeScaleSessionID = sessionID
            self?.notifyDockUserActivity()
        }
        popup.onDismiss = { [weak self] in
            self?.dismissScaleSliderPopup(animated: true)
        }

        popup.alpha = 0
        popup.transform = CGAffineTransform(scaleX: 0.88, y: 0.88)
        view.addSubview(popup)
        self.scaleSliderPopupView = popup
        maintainDockOverlayZOrder()

        dockPillView.activeScaleSessionID = sessionID

        UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0.6, options: [.allowUserInteraction, .beginFromCurrentState]) {
            popup.alpha = 1
            popup.transform = .identity
        }
    }

    public func dismissScaleSliderPopup(animated: Bool) {
        dockPillView.activeScaleSessionID = nil
        let mask = scaleSliderDismissMaskView
        scaleSliderDismissMaskView = nil

        guard let popup = scaleSliderPopupView else {
            mask?.removeFromSuperview()
            return
        }
        scaleSliderPopupView = nil

        if animated {
            UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseIn, .beginFromCurrentState]) {
                popup.alpha = 0
                popup.transform = CGAffineTransform(scaleX: 0.90, y: 0.90)
            } completion: { _ in
                popup.removeFromSuperview()
                mask?.removeFromSuperview()
            }
        } else {
            popup.removeFromSuperview()
            mask?.removeFromSuperview()
        }
        if isEdgeRevealedTemporarily {
            resetDockAutoHideTimer()
        }
    }
}

// MARK: - UIGestureRecognizerDelegate

extension GnoixMultitaskOverlayController: UIGestureRecognizerDelegate {
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        return true
    }
}
