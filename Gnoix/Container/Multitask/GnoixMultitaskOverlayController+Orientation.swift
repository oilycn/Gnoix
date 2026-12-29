//
//  GnoixMultitaskOverlayController+Orientation.swift
//  Gnoix
//
//  多任务覆盖层方向调度：物理方向监听、客态横竖屏请求、临时横屏全屏与竖屏自愈状态机
//

import UIKit

extension GnoixMultitaskOverlayController {
    @objc func handlePhysicalDeviceOrientationDidChange() {
        // 严禁在后台响应物理方向变化并修改窗口方向（杜绝后台疯狂循环转屏）
        guard UIApplication.shared.applicationState == .active else { return }
        // 开启「跟随手机系统旋转」后，多任务子应用与覆盖层绝不强行接管方向，全权交由 iOS 底层传感器与控制中心竖排锁控制
        if GnoixMultitaskManager.shared.followSystemOrientation {
            return
        }
        // 手动横屏锁定期间忽略物理重力回竖，避免手机轻微晃动把用户刚切好的横屏打回竖屏
        if GnoixMultitaskManager.shared.sessions.contains(where: {
            $0.isRunning && !$0.isMinimized && $0.sceneVC.isManualLandscapeForced
        }) {
            return
        }
        let devOrient = UIDevice.current.orientation
        if devOrient.isLandscape {
            wasDevicePhysicallyLandscape = true
            // 横屏全屏播放视频期间，支持手机左右 180° 翻转顺滑切换横屏朝向
            if multitaskPreferredOrientationMask == .landscape {
                let desiredInterfaceSide: UIInterfaceOrientation = (devOrient == .landscapeRight) ? .landscapeLeft : .landscapeRight
                if multitaskPreferredLandscapeSide != desiredInterfaceSide {
                    multitaskPreferredLandscapeSide = desiredInterfaceSide
                    if #available(iOS 16.0, *),
                       let windowScene = overlayWindow?.windowScene
                        ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }) {
                        let sideMask: UIInterfaceOrientationMask = (desiredInterfaceSide == .landscapeLeft) ? .landscapeLeft : .landscapeRight
                        windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: sideMask)) { _ in }
                    }
                }
            }
            return
        }
        guard devOrient == .portrait else { return }
        // 仅当设备之前确实处于物理横握态并主动竖回时，才由重力传感器触发退出横屏；
        // 若用户一直竖持手机、仅由客态程序主动请求横屏（如 Husk 运行安卓应用/视频点全屏），
        // 绝不能因 faceUp <-> portrait 传感器抖动强行拉回竖屏，避免与客态横屏锁互相打架导致横竖屏乱跳。
        guard wasDevicePhysicallyLandscape else { return }
        wasDevicePhysicallyLandscape = false

        let activeSessions = GnoixMultitaskManager.shared.sessions.filter { $0.isRunning && !$0.isMinimized && !$0.isInPiP }
        let hasLandscapeOnlyGame = activeSessions.contains { $0.sceneVC.isLandscapeOnlyApp }
        guard !hasLandscapeOnlyGame else { return }

        // 根治奇偶交替回不去竖屏的核心修复（BUG-20261120-211034-7FFE97）：
        // 无论 multitaskPreferredOrientationMask 是 .landscape 还是 nil，
        // 只要物理方向回到竖屏且当前屏幕/客态仍处于横屏状态，一律统一解除并强制恢复竖屏！
        let canvas = activeCanvasBounds
        let isSceneCurrentlyLandscape = (canvas.width > canvas.height) ||
            ((overlayWindow?.windowScene ?? view.window?.windowScene)?.interfaceOrientation.isLandscape == true)
        let anyGuestPreferredLandscape = activeSessions.contains { $0.sceneVC.guestPreferredOrientation.isLandscape }
        let anyTempLandscapeCard = cardViews.values.contains { $0.isTemporaryFullscreenForLandscape }

        guard multitaskPreferredOrientationMask == .landscape || isSceneCurrentlyLandscape || anyGuestPreferredLandscape || anyTempLandscapeCard else {
            return
        }

        lastExitFullscreenTimestamp = Date()
        for session in activeSessions {
            session.sceneVC.unlockOrientationFromPeerSession()
            if !session.sceneVC.isLandscapeOnlyApp {
                session.sceneVC.resetGuestPreferredOrientation(.portrait)
            }
            if let card = cardViews[session.id], card.isTemporaryFullscreenForLandscape {
                exitTemporaryLandscapeFullscreenIfNeeded(for: session, animateIfVisible: true)
            }
        }
        applyHostOrientationMask(nil, restorePortraitOnPhone: true)
    }

    public func handleSceneDidBecomeActive() {
        let returnedFromBackground = didHostEnterBackground
        didHostEnterBackground = false

        // 仅当宿主真正从后台回到前台时才检查残留方向状态；
        // 控制中心/通知中心收起、系统权限弹窗关闭或子扩展拉起触发的 DidBecomeActive 绝不干预客态方向，
        // 且若客态本身明确处于横屏态 (anyGuestPreferredLandscape / hasLandscapeOnlyApp)，绝不强行打回竖屏！
        if returnedFromBackground && !isWideCanvas && !UIDevice.current.orientation.isLandscape {
            let activeSessions = GnoixMultitaskManager.shared.sessions.filter { $0.isRunning && !$0.isMinimized && !$0.isInPiP }
            let hasLandscapeOnlyApp = activeSessions.contains { $0.sceneVC.isLandscapeOnlyApp }
            let anyGuestPreferredLandscape = activeSessions.contains { $0.sceneVC.guestPreferredOrientation.isLandscape }
            let sceneIsLandscape = (overlayWindow?.windowScene ?? view.window?.windowScene)?.interfaceOrientation.isLandscape == true
                || activeCanvasBounds.width > activeCanvasBounds.height
            let anyTempLandscapeCard = cardViews.values.contains { $0.isTemporaryFullscreenForLandscape }

            if !hasLandscapeOnlyApp && !anyGuestPreferredLandscape && (multitaskPreferredOrientationMask == .landscape || sceneIsLandscape || anyTempLandscapeCard) {
                lastExitFullscreenTimestamp = Date()
                wasDevicePhysicallyLandscape = false
                for session in activeSessions {
                    session.sceneVC.unlockOrientationFromPeerSession()
                    if let card = cardViews[session.id], card.isTemporaryFullscreenForLandscape {
                        exitTemporaryLandscapeFullscreenIfNeeded(for: session, animateIfVisible: false)
                    }
                }
                applyHostOrientationMask(nil, restorePortraitOnPhone: true)
            }
        }

        // 重新同步布局与系统外观
        lastCardLayoutSizes.removeAll()
        layoutAllFloatingCardsOnRotationOrResize()
        layoutDockPill()
        refreshSystemAppearance()
    }

    @available(iOS 16.0, *)
    func scheduleFreeRotationReleaseIfNeeded(on windowScene: UIWindowScene, generation gen: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            guard self.portraitRestoreGeneration == gen, self.multitaskPreferredOrientationMask == nil else { return }
            // 仅解除恢复过渡标志，绝不再主动调用 requestGeometryUpdate(.allButUpsideDown)，
            // 否则在 iPhone Duo 外屏上会与系统方向状态机形成 0.35s 周期的横竖屏往复死循环！
            self.isRestoringPortrait = false
        }
    }

    public func isTemporaryLandscapeFullscreen(sessionID: String) -> Bool {
        return cardViews[sessionID]?.isTemporaryFullscreenForLandscape == true
    }

    public func exitTemporaryLandscapeFullscreenIfNeeded(for session: GnoixMultitaskSession, animateIfVisible: Bool = true) {
        guard !session.sceneVC.isLandscapeOnlyApp else { return }
        guard let card = cardViews[session.id], card.isTemporaryFullscreenForLandscape else { return }

        let targetRect = resolvedPortraitFloatingFrame(for: card)
        card.isTemporaryFullscreenForLandscape = false
        card.portraitFrameBeforeLandscape = nil
        session.isMaximized = false
        session.sceneVC.isNativeWindow = false
        card.updateSavedFloatingFrame(targetRect)

        applyHostOrientationMask(nil, restorePortraitOnPhone: true)

        if !isWideCanvas {
            if #available(iOS 16.0, *) {
                if let scene = view.window?.windowScene {
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
                }
            }
            UIViewController.attemptRotationToDeviceOrientation()
        }

        if animateIfVisible && !session.isInPiP && !session.isMinimized {
            UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                card.bounds = CGRect(origin: .zero, size: targetRect.size)
                card.center = CGPoint(x: targetRect.midX, y: targetRect.midY)
                card.apply(session: session)
                card.layoutIfNeeded()
            } completion: { _ in
                session.sceneVC.updateSceneFrame(withDebounce: false)
            }
        } else {
            card.bounds = CGRect(origin: .zero, size: targetRect.size)
            card.center = CGPoint(x: targetRect.midX, y: targetRect.midY)
            card.apply(session: session)
            card.setNeedsLayout()
            card.layoutIfNeeded()
        }

        session.sceneVC.resetGuestPreferredOrientation(.portrait)
        session.sceneVC.guestStatusBarHidden = false
        updateDockVisibility()
        refreshSystemAppearance()
    }


    /// 当前焦点会话是否已经处于横屏状态（含手动强制横屏、客态视频横屏全屏与纯横屏应用）
    public func isLandscapeActive(for session: GnoixMultitaskSession) -> Bool {
        if session.sceneVC.isLandscapeOnlyApp { return true }
        if session.sceneVC.isManualLandscapeForced { return true }
        if let card = cardViews[session.id], card.isTemporaryFullscreenForLandscape { return true }
        if session.isMaximized && session.sceneVC.guestPreferredOrientation.isLandscape { return true }
        if multitaskPreferredOrientationMask == .landscape &&
            session.isMaximized &&
            !session.sceneVC.isPeerOrientationLocked {
            return true
        }
        return false
    }

    /// 多任务侧边栏手动切换横屏：不依赖客态自己上报转屏请求，
    /// 直接把当前焦点会话强制旋转到横屏全屏，再次触发恢复竖屏（悬浮窗会还原为原悬浮位置与大小）。
    public func toggleForcedLandscape(for session: GnoixMultitaskSession) {
        guard session.isRunning,
              !session.isTerminatedInBackground,
              !session.isMinimized,
              !session.isInPiP,
              let card = cardViews[session.id] else { return }
        if session.sceneVC.isLandscapeOnlyApp { return }

        let currentlyLandscape = isLandscapeActive(for: session)
        if currentlyLandscape {
            lastExitFullscreenTimestamp = Date()
            wasDevicePhysicallyLandscape = false
            if card.isTemporaryFullscreenForLandscape {
                session.sceneVC.endManualLandscapeForced()
                session.sceneVC.resetGuestPreferredOrientation(.portrait)
                for other in GnoixMultitaskManager.shared.sessions where other.id != session.id && other.isRunning {
                    other.sceneVC.unlockOrientationFromPeerSession()
                }
                exitTemporaryLandscapeFullscreenIfNeeded(for: session, animateIfVisible: true)
            } else {
                for other in GnoixMultitaskManager.shared.sessions where other.id != session.id && other.isRunning {
                    other.sceneVC.unlockOrientationFromPeerSession()
                }
                session.sceneVC.endManualLandscapeForced()
                session.sceneVC.resetGuestPreferredOrientation(.portrait)
                session.sceneVC.guestStatusBarHidden = false
                applyHostOrientationMask(nil, restorePortraitOnPhone: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    session.sceneVC.shouldSkipDebounceOnce = true
                    session.sceneVC.updateSceneFrame(withDebounce: false)
                }
                updateDockVisibility()
                refreshSystemAppearance()
            }
            return
        }

        // 同一时刻只允许一个子进程占用横屏全屏，其余子进程统一锁定竖屏
        for other in GnoixMultitaskManager.shared.sessions where other.id != session.id && other.isRunning {
            other.sceneVC.forceLockOrientationForPeerSession()
        }

        let devOrient = UIDevice.current.orientation
        let targetOrientation: UIInterfaceOrientation = (devOrient == .landscapeLeft) ? .landscapeLeft : .landscapeRight
        lastEnterLandscapeTimestamp = Date()
        wasDevicePhysicallyLandscape = false

        if !session.isMaximized {
            if card.portraitFrameBeforeLandscape == nil {
                card.portraitFrameBeforeLandscape = card.validPortraitFloatingFrame()
            }
            card.isTemporaryFullscreenForLandscape = true
            session.isMaximized = true
            session.sceneVC.isNativeWindow = true
        } else {
            card.isTemporaryFullscreenForLandscape = false
            card.portraitFrameBeforeLandscape = nil
            session.isMaximized = true
            session.sceneVC.isNativeWindow = true
        }

        session.sceneVC.beginManualLandscapeForced(targetOrientation)
        applyHostOrientationMask(.landscape, restorePortraitOnPhone: false, preferredOrientation: targetOrientation)

        let currentCanvas = view.bounds.isEmpty ? activeCanvasBounds : view.bounds
        card.transform = .identity
        UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
            card.bounds = CGRect(origin: .zero, size: currentCanvas.size)
            card.center = CGPoint(x: currentCanvas.midX, y: currentCanvas.midY)
            card.apply(session: session)
            card.layoutIfNeeded()
        } completion: { _ in
            session.sceneVC.shouldSkipDebounceOnce = true
            session.sceneVC.updateSceneFrame(withDebounce: false)
        }
        syncSessionUI(session)
        updateDockVisibility()
        refreshSystemAppearance()
    }

    public func toggleWindowAspectOrientation(for session: GnoixMultitaskSession) {
        guard let card = cardViews[session.id] else { return }
        if session.isMaximized {
            let currentlyLandscape = (multitaskPreferredOrientationMask == .landscape) ||
                (!session.sceneVC.isPeerOrientationLocked && session.sceneVC.guestPreferredOrientation.isLandscape)
            // 手动切换横屏也遵守同一套隔离规则：进入横屏时其它子进程锁竖屏，退出时解除
            if currentlyLandscape {
                for other in GnoixMultitaskManager.shared.sessions where other.id != session.id && other.isRunning {
                    other.sceneVC.unlockOrientationFromPeerSession()
                }
            } else {
                for other in GnoixMultitaskManager.shared.sessions where other.id != session.id && other.isRunning {
                    other.sceneVC.forceLockOrientationForPeerSession()
                }
            }
            applyHostOrientationMask(currentlyLandscape ? nil : .landscape, restorePortraitOnPhone: !currentlyLandscape)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                session.sceneVC.updateSceneFrame(withDebounce: false)
            }
            return
        }

        let current = card.frame
        let swappedSize = CGSize(width: current.height, height: current.width)
        let targetCenter = card.center
        var next = CGRect(
            x: targetCenter.x - swappedSize.width * 0.5,
            y: targetCenter.y - swappedSize.height * 0.5,
            width: swappedSize.width,
            height: swappedSize.height
        )
        next = card.clampRect(next, in: view.bounds, safeInsets: view.safeAreaInsets)
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
            card.frame = next
            card.updateSavedFloatingFrame(next)
            card.layoutIfNeeded()
        } completion: { _ in
            session.sceneVC.updateSceneFrame(withDebounce: false)
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutAllFloatingCardsOnRotationOrResize()
        layoutDockPill()
        updateRightEdgeCaptureFrame()
    }

    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        layoutDockPill()
        layoutAllFloatingCardsOnRotationOrResize()
    }

    public override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        dismissScaleSliderPopup(animated: false)
        notifyScreenUserInteraction()
        // 关键修复：绝对不要在 viewWillTransition 里强改 overlayWindow.frame 或 self.view.frame！
        // UIWindow(windowScene:) 会由 UIKit 自动管理旋转坐标系与 rootViewController.view 的变换；
        // 手动给旋转中的 UIWindow 写入横屏 size 会把窗口 frame 写进竖屏固定坐标系，导致 iPhone Duo 内屏和外屏旋转均界面错乱/裁切！
        coordinator.animate(alongsideTransition: { [weak self] _ in
            guard let self else { return }
            self.lastCardLayoutSizes.removeAll()
            self.layoutAllFloatingCardsOnRotationOrResize(overrideCanvasSize: size)
            self.layoutDockPill(overrideCanvasSize: size)
            self.refreshSystemAppearance()
        }, completion: { [weak self] _ in
            guard let self else { return }
            if self.view.bounds.height >= self.view.bounds.width {
                self.isRestoringPortrait = false
            }
            self.lastCardLayoutSizes.removeAll()
            self.layoutAllFloatingCardsOnRotationOrResize()
            self.layoutDockPill()
            for card in self.cardViews.values where !card.session.isMinimized && !card.session.isInPiP {
                card.session.sceneVC.shouldSkipDebounceOnce = true
                card.session.sceneVC.updateSceneFrame(withDebounce: false)
            }
            self.refreshSystemAppearance()
        })
    }


    public func releaseForcedOrientationForSystemMode() {
        wasDevicePhysicallyLandscape = false
        isRestoringPortrait = false
        multitaskPreferredOrientationMask = nil
        for session in GnoixMultitaskManager.shared.sessions where session.isRunning {
            session.sceneVC.unlockOrientationFromPeerSession()
            session.sceneVC.resetGuestPreferredOrientation(.unknown)
            if let card = cardViews[session.id], card.isTemporaryFullscreenForLandscape {
                let targetRect = resolvedPortraitFloatingFrame(for: card)
                card.isTemporaryFullscreenForLandscape = false
                card.portraitFrameBeforeLandscape = nil
                session.isMaximized = false
                session.sceneVC.isNativeWindow = false
                card.updateSavedFloatingFrame(targetRect)
                card.frame = targetRect
                card.apply(session: session)
                card.layoutIfNeeded()
            }
            session.sceneVC.updateSceneFrame(withDebounce: false)
        }
        setNeedsUpdateOfSupportedInterfaceOrientations()
        if let windowScene = overlayWindow?.windowScene
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }) {
            for win in windowScene.windows {
                win.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
        }
        UIViewController.attemptRotationToDeviceOrientation()
        updateDockVisibility()
        refreshSystemAppearance()
    }

    public func handleGuestOrientationRequest(_ orientation: UIInterfaceOrientation, for session: GnoixMultitaskSession) {
        guard !session.isMinimized else { return }
        // 用户手动强制横屏期间，客态自身的竖屏/横屏请求暂不接管宿主方向，由手动横屏按钮统一控制
        guard !session.sceneVC.isManualLandscapeForced else {
            NSLog("[Multitask] ⏭️ 手动横屏锁定中，忽略客态转屏请求: app=%@, orientation=%ld",
                  session.app.folderName, orientation.rawValue)
            return
        }
        // 开启「跟随手机系统旋转」时，多任务内的应用不自动强行接管旋转方向，由手机系统底层与控制中心方向锁决定
        guard !GnoixMultitaskManager.shared.followSystemOrientation else {
            NSLog("[Multitask] 🧭 已开启跟随手机系统旋转，忽略客态自动转屏接管: app=%@, orientation=%ld",
                  session.app.folderName, orientation.rawValue)
            return
        }
        guard let card = cardViews[session.id] else { return }
        // 只有当前焦点子进程（或已经在横屏全屏中的子进程）才有权旋转整个宿主；
        // 后台/非焦点子进程的视频全屏请求不能影响其它子进程。
        guard GnoixMultitaskManager.shared.focusedSessionID == session.id || card.isTemporaryFullscreenForLandscape else {
            NSLog("[Multitask] ⏭️ 忽略非焦点子进程转屏请求: app=%@, orientation=%ld",
                  session.app.folderName, orientation.rawValue)
            return
        }

        if orientation.isLandscape {
            // 防抖冷却：如果刚退出全屏横屏 (< 0.8s) 或正在执行恢复竖屏过渡，坚决拦截反向弹回切横屏
            if isRestoringPortrait || Date().timeIntervalSince(lastExitFullscreenTimestamp) < 0.8 {
                NSLog("[Multitask] 🚫 退出横屏冷却期内 (%.2fs) 拦截客态反弹横屏请求: app=%@",
                      Date().timeIntervalSince(lastExitFullscreenTimestamp), session.app.folderName)
                return
            }
            // 防重复转屏（BUG-20261119-220701-3761CD）：
            // Flutter/视频播放器点全屏时常在 10~100ms 内连续发两次横屏请求（如 setNeedsUpdate + requestGeometryUpdate），
            // 若已在切横屏或已处于横屏全屏态，直接短路避免触发 2 次方向旋转！
            if Date().timeIntervalSince(lastEnterLandscapeTimestamp) < 0.45 {
                return
            }
            if multitaskPreferredOrientationMask == .landscape &&
               session.isMaximized &&
               activeCanvasBounds.width > activeCanvasBounds.height {
                return
            }
            if session.sceneVC.guestPreferredOrientation == orientation && card.isTemporaryFullscreenForLandscape {
                return
            }
            lastEnterLandscapeTimestamp = Date()
            session.sceneVC.resetGuestPreferredOrientation(orientation)

            // 关键：只让当前子进程进入横屏，其它子进程锁定在各自当前方向，
            // 避免「一个子进程播视频，其它子进程跟着转屏」。
            for other in GnoixMultitaskManager.shared.sessions where other.id != session.id && other.isRunning {
                other.sceneVC.lockOrientationForPeerSession()
            }

            let wasAlreadyMaximized = session.isMaximized
            // 核心支持：只要当前卡片处于悬浮小窗形态（无论全局默认启动是否为全屏），
            // 客态视频请求全屏横屏时临时扩展为全屏，并在退出全屏播放后精准还原回原本悬浮小窗！
            if !session.isMaximized {
                if card.portraitFrameBeforeLandscape == nil {
                    card.portraitFrameBeforeLandscape = card.validPortraitFloatingFrame()
                }
                card.isTemporaryFullscreenForLandscape = true
                session.isMaximized = true
                session.sceneVC.isNativeWindow = true
            } else {
                card.isTemporaryFullscreenForLandscape = false
                card.portraitFrameBeforeLandscape = nil
                session.isMaximized = true
                session.sceneVC.isNativeWindow = true
            }

            // 若设备本身已经处于物理横握且会话已全屏，则由系统原生自由旋转接管，不要将宿主锁死在 .landscape，
            // 这样用户将手机竖过来时可瞬间平滑转回竖屏。
            let isPhysicalLandscapeAlready = UIDevice.current.orientation.isLandscape && !session.sceneVC.isLandscapeOnlyApp && !card.isTemporaryFullscreenForLandscape
            if isPhysicalLandscapeAlready {
                wasDevicePhysicallyLandscape = true
                if multitaskPreferredOrientationMask == .landscape {
                    applyHostOrientationMask(nil, restorePortraitOnPhone: false)
                }
            } else {
                // 客态通过软件请求进入横屏且当前手机并非物理横握时，必须清除历史残留的物理横握标记，
                // 防止重力传感器轻微抖动 (.faceUp -> .portrait) 误触发物理回竖屏把刚切好的横屏瞬间打回竖屏！
                if !UIDevice.current.orientation.isLandscape {
                    wasDevicePhysicallyLandscape = false
                }
                applyHostOrientationMask(.landscape, restorePortraitOnPhone: false, preferredOrientation: orientation)
            }

            // 关键修复 (根治 UIKit Conversion error {{0, 932}, {430, 0}} -> {{0, 2020.05}, {932, 0}})：
            // 严禁在 overlayWindow 尚未完成旋转 (view.bounds 仍为 430x932 竖屏) 时提前把 card.bounds 强设为 932x430 横屏！
            // 先让卡片贴合当前容器的实时画布 (currentCanvas)，随后由系统 viewWillTransition(to:with:) 在同一旋转动画栅栏内平滑旋转至 932x430。
            let currentCanvas = view.bounds.isEmpty ? activeCanvasBounds : view.bounds
            card.transform = .identity
            if !wasAlreadyMaximized || currentCanvas.width > currentCanvas.height {
                UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                    card.bounds = CGRect(origin: .zero, size: currentCanvas.size)
                    card.center = CGPoint(x: currentCanvas.midX, y: currentCanvas.midY)
                    card.apply(session: session)
                    card.layoutIfNeeded()
                } completion: { _ in
                    session.sceneVC.updateSceneFrame(withDebounce: false)
                }
            } else {
                card.apply(session: session)
            }
        } else {
            // 如果原本就不是横屏全屏，且客态已经是竖屏，无需重复打断
            if !card.isTemporaryFullscreenForLandscape &&
               !session.sceneVC.guestPreferredOrientation.isLandscape &&
               multitaskPreferredOrientationMask != .landscape {
                session.sceneVC.guestStatusBarHidden = false
                return
            }
            // 非横屏的普通悬浮子进程上报竖屏时（宿主正被别的子进程横屏全屏占用），
            // 它本来就是竖屏，直接忽略，避免误触发全屏卡片回缩/宿主转屏。
            if !card.isTemporaryFullscreenForLandscape &&
               !session.sceneVC.guestPreferredOrientation.isLandscape &&
               !session.isMaximized {
                session.sceneVC.guestStatusBarHidden = false
                return
            }

            lastExitFullscreenTimestamp = Date()
            session.sceneVC.guestStatusBarHidden = false
            session.sceneVC.resetGuestPreferredOrientation(.portrait)

            // 关键：如果还有其它子进程处于横屏全屏，宿主必须保持横屏，
            // 不能因为当前子进程退出视频就整体转回竖屏、把别的子进程也带回去。
            let otherLandscape = GnoixMultitaskManager.shared.sessions.contains {
                $0.id != session.id && $0.isRunning && !$0.isMinimized
                    && !$0.sceneVC.isPeerOrientationLocked
                    && $0.sceneVC.guestPreferredOrientation.isLandscape
            }
            let hostKeepsLandscape = otherLandscape
            if hostKeepsLandscape {
                NSLog("[Multitask] 🎬 其它子进程仍在横屏全屏，保持宿主横屏: app=%@", session.app.folderName)
            } else {
                // 退出全屏：解除对其它子进程的临时方向锁并恢复竖屏
                for other in GnoixMultitaskManager.shared.sessions where other.id != session.id && other.isRunning {
                    other.sceneVC.unlockOrientationFromPeerSession()
                }
                applyHostOrientationMask(nil, restorePortraitOnPhone: true)

                if !isWideCanvas {
                    if #available(iOS 16.0, *) {
                        if let scene = view.window?.windowScene {
                            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
                        }
                    }
                    UIViewController.attemptRotationToDeviceOrientation()
                }
            }

            // 核心判定：若是悬浮窗临时全屏播放视频，退出后必须平滑缩回悬浮窗；若是原本就全屏的子程序，则保持全屏竖屏
            let wasTemporaryFullscreen = card.isTemporaryFullscreenForLandscape
            let shouldStayFullscreen = !wasTemporaryFullscreen && session.isMaximized
            let currentCanvas = view.bounds.isEmpty ? activeCanvasBounds : view.bounds

            if shouldStayFullscreen {
                // 【全屏子程序退出视频播放 -> 保持全屏竖屏子进程，严禁降级为悬浮窗】
                card.portraitFrameBeforeLandscape = nil
                card.isTemporaryFullscreenForLandscape = false
                session.isMaximized = true
                session.sceneVC.isNativeWindow = true

                // 保持与当前窗口坐标系一致，旋转过程交由 viewWillTransition(to:with:) 同步驱动
                UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                    card.bounds = CGRect(origin: .zero, size: currentCanvas.size)
                    card.center = CGPoint(x: currentCanvas.midX, y: currentCanvas.midY)
                    card.apply(session: session)
                    card.layoutIfNeeded()
                } completion: { _ in
                    session.sceneVC.shouldSkipDebounceOnce = true
                    session.sceneVC.updateSceneFrame(withDebounce: false)
                }
            } else {
                // 【悬浮窗子程序退出视频播放 -> 缩回原本悬浮窗】
                let targetRect = resolvedPortraitFloatingFrame(for: card)
                card.portraitFrameBeforeLandscape = nil
                card.isTemporaryFullscreenForLandscape = false
                session.isMaximized = false
                session.sceneVC.isNativeWindow = false
                card.updateSavedFloatingFrame(targetRect)

                let safeTargetRect = card.clampRect(targetRect, in: currentCanvas, safeInsets: view.safeAreaInsets)

                UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                    card.bounds = CGRect(origin: .zero, size: safeTargetRect.size)
                    card.center = CGPoint(x: safeTargetRect.midX, y: safeTargetRect.midY)
                    card.apply(session: session)
                    card.layoutIfNeeded()
                } completion: { _ in
                    session.sceneVC.updateSceneFrame(withDebounce: false)
                }
            }
            updateDockVisibility()
            refreshSystemAppearance()
        }
    }

    func portraitScreenBounds() -> CGRect {
        let screenBounds = activeCanvasBounds
        let w = min(screenBounds.width, screenBounds.height)
        let h = max(screenBounds.width, screenBounds.height)
        return CGRect(x: 0, y: 0, width: w, height: h)
    }

    func resolvedPortraitFloatingFrame(for card: GnoixFloatingWindowCardView) -> CGRect {
        if !isWideCanvas {
            let baseBounds = portraitScreenBounds()
            let safe = (view.bounds.height >= view.bounds.width)
                ? view.safeAreaInsets
                : UIEdgeInsets(top: 48, left: 0, bottom: 34, right: 0)
            if let savedPortrait = card.portraitFrameBeforeLandscape,
               savedPortrait.height > savedPortrait.width && savedPortrait.width >= 200 {
                return card.clampRect(savedPortrait, in: baseBounds, safeInsets: safe)
            }
            let valid = card.validPortraitFloatingFrame()
            return card.clampRect(valid, in: baseBounds, safeInsets: safe)
        } else {
            let currentBounds = view.bounds.isEmpty ? activeCanvasBounds : view.bounds
            if let savedBeforeLandscape = card.portraitFrameBeforeLandscape {
                return card.clampRect(savedBeforeLandscape, in: currentBounds, safeInsets: view.safeAreaInsets)
            }
            return card.clampedFloatingFrame(in: currentBounds, safeInsets: view.safeAreaInsets)
        }
    }

    func applyHostOrientationMask(
        _ mask: UIInterfaceOrientationMask?,
        restorePortraitOnPhone: Bool,
        preferredOrientation: UIInterfaceOrientation? = nil
    ) {
        let isWide = isWideCanvas
        portraitRestoreGeneration += 1
        let gen = portraitRestoreGeneration
        if let mask {
            isRestoringPortrait = (mask == .portrait)
            if mask == .landscape {
                if let preferredOrientation, preferredOrientation.isLandscape {
                    multitaskPreferredLandscapeSide = preferredOrientation
                } else {
                    multitaskPreferredLandscapeSide = .landscapeRight
                }
            }
            multitaskPreferredOrientationMask = mask
        } else {
            isRestoringPortrait = (restorePortraitOnPhone && !isWide)
            multitaskPreferredOrientationMask = nil
        }

        guard let windowScene = overlayWindow?.windowScene
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }) else {
            return
        }
        setNeedsUpdateOfSupportedInterfaceOrientations()
        for win in windowScene.windows {
            win.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        if #available(iOS 16.0, *) {
            let targetPrefMask: UIInterfaceOrientationMask
            if let mask {
                if mask == .landscape {
                    targetPrefMask = (multitaskPreferredLandscapeSide == .landscapeLeft) ? .landscapeLeft : .landscapeRight
                } else {
                    targetPrefMask = mask
                }
            } else if restorePortraitOnPhone && !isWide {
                targetPrefMask = .portrait
            } else {
                targetPrefMask = isWide ? .all : .allButUpsideDown
            }
            let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: targetPrefMask)
            windowScene.requestGeometryUpdate(prefs) { _ in }
            if mask == nil && restorePortraitOnPhone && !isWide {
                scheduleFreeRotationReleaseIfNeeded(on: windowScene, generation: gen)
            }
        } else {
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

}
