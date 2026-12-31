//
//  GnoixMultitaskOverlayController+TaskSwitcher.swift
//  Gnoix
//
//  后台卡片切换器的宿主侧调度：
//  不移动任何真实窗口，只安全地通过 center/transform 预览，关闭时严格先归零 transform 再还原 bounds/center。
//

import UIKit

extension GnoixMultitaskOverlayController {

    // MARK: - 展示

    func presentTaskSwitcher() {
        guard !isTaskSwitcherPresented, !isTaskSwitcherDismissing, view.window != nil else { return }

        let manager = GnoixMultitaskManager.shared
        let eligible: [GnoixFloatingWindowCardView] = manager.sessions.compactMap { session in
            // 正在初始化/恢复的会话跳过：卡片在 didInitialize 之前就存在，
            // 此时更新 FBScene 设置或写协同暂停会打断场景握手，导致 Interruption/白屏。
            // 启动初期允许切换器立即打开，避免刚打开应用时滑动无响应；
            // 快照请求与暂停信号仍保留 !session.isLoading 守卫，不打断场景握手。
            // 后台已退出但需要保留卡片的会话也要出现在切换器中，点击后重新拉起。
            guard session.isRunning || session.isTerminatedInBackground,
                  let card = cardViews[session.id], card.superview != nil else { return nil }
            return card
        }
        guard !eligible.isEmpty else {
            NSLog("[TaskSwitcher] 没有可展示的运行卡片")
            return
        }

        isTaskSwitcherPresented = true
        switcherCardStates.removeAll()
        switcherDeferredVisibleIDs.removeAll()
        switcherPausedSessionIDs.removeAll()

        var originalCenters: [CGPoint] = []
        var originalTransforms: [CGAffineTransform] = []
        var snapshots: [UIImage?] = []
        originalCenters.reserveCapacity(eligible.count)
        originalTransforms.reserveCapacity(eligible.count)
        snapshots.reserveCapacity(eligible.count)

        // 先用上一次的快照把卡片铺满，打开瞬间就有画面，不用等客态回传
        for card in eligible {
            snapshots.append(GnoixGuestSnapshotService.shared.cachedSnapshot(for: card.session.id))
        }

        // 画面刷新策略：只有焦点会话的内容会变化，其余会话失焦后画面已静止，直接沿用上次快照。
        // 这样反复打开切换器时基本只有 1 次客态抓图，不再出现缓存淘汰导致的反复重抓。
        let focusedSessionID = manager.focusedSessionID
        for (index, card) in eligible.enumerated() {
            let sessionID = card.session.id
            guard card.session.isRunning, !card.session.isTerminatedInBackground, !card.session.isLoading else { continue }
            let isFocused = (sessionID == focusedSessionID)
            let hasSnapshot = snapshots[index] != nil
            guard isFocused || !hasSnapshot else { continue }
            // 焦点会话 1.5 秒内的缓存直接复用，避免连续开合切换器时重复抓图
            GnoixGuestSnapshotService.shared.request(dataUUID: sessionID,
                                                     allowCache: true,
                                                     maxCacheAge: isFocused ? 1.5 : nil) { [weak self] image in
                guard let self, let image else { return }
                NSLog("[TaskSwitcher] 客态快照 %@: 已回填", card.session.app.folderName)
                self.taskSwitcherView?.updateSnapshot(sessionID: sessionID, image: image)
            }
        }

        for card in eligible {
            // 关键：必须保存 bounds + center + transform，绝不可在 transform != .identity 时写 frame，
            // 否则会导致 card.bounds 被缩放比例永久破坏，造成卡片莫名变小/消失。
            switcherCardStates[card.session.id] = GnoixSwitcherCardState(
                bounds: card.bounds,
                center: card.center,
                transform: card.transform,
                alpha: card.alpha,
                hidden: card.isHidden
            )
            originalCenters.append(card.center)
            originalTransforms.append(card.transform)
            card.isUserInteractionEnabled = false
            card.setSwitcherPreviewing(true)

            // 进入后台卡片切换器后仅下发 AppSwitcher 去激活信号（保持 foreground=YES 保留画面不白屏，同时暂停音视频播放）
            if card.session.isRunning,
               !card.session.isLoading,
               !card.session.sceneVC.isSuspendedToBackground {
                switcherPausedSessionIDs.insert(card.session.id)
                card.session.sceneVC.setSceneSwitcherDeactivated(true)
            }
        }

        // 暂时隐藏宿主自身的 Dock / 遮罩 / 边缘热区，避免浮在切换器上
        switcherSavedDockHidden = dockPillView.isHidden
        dockPillView.isHidden = true
        if let mask = sidebarDismissMaskView {
            switcherSavedMaskHidden = mask.isHidden
            mask.isHidden = true
        }
        switcherSavedEdgeInput = rightEdgeCaptureView.isUserInteractionEnabled
        rightEdgeCaptureView.isUserInteractionEnabled = false

        let switcher = GnoixTaskSwitcherView(frame: view.bounds)
        switcher.hostView = view
        switcher.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        switcher.onDismiss = { [weak self] in
            self?.dismissTaskSwitcher()
        }
        switcher.onSelectSession = { [weak self] sessionID in
            self?.dismissTaskSwitcher(selected: sessionID)
        }
        switcher.onCloseSession = { [weak self] sessionID in
            // 先移除恢复快照，避免切换器关闭时对正在飞出的卡片做无效还原
            self?.switcherCardStates.removeValue(forKey: sessionID)
            // 等上滑飞出动画播完再终止会话：terminateSession 会立刻摘掉 scene 并播放 0.18s
            // 的缩小淡出，如果立即执行会覆盖掉切换器的向上飞出动画。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
                GnoixMultitaskManager.shared.terminateSession(sessionID)
                GnoixGuestSnapshotService.shared.forget(dataUUID: sessionID)
                self?.taskSwitcherView?.refreshDock()
            }
        }
        switcher.onSelectApp = { [weak self] app in
            guard let self else { return }
            let manager = GnoixMultitaskManager.shared
            // 运行中的应用到前台，绝不能再走 launchOrToggleApp 的「当前前台 → 最小化」分支
            if let existing = manager.sessions.first(where: {
                $0.id == app.dataUUID
            }) {
                let sessionID = existing.id
                // 直接以目标会话为落点关闭切换器：避免先飞回旧焦点卡片、再播一次聚焦，形成两次过渡
                self.dismissTaskSwitcher(selected: sessionID)
            } else {
                // 切换器保持背景覆盖，新会话卡片 present 后再收起，避免中途闪出容器页
                self.dismissTaskSwitcherForLaunch {
                    GnoixMultitaskBridge.shared.launchOrToggleApp(folderName: app.folderName,
                                                                  dataUUID: app.dataUUID)
                }
            }
        }
        switcher.onHome = { [weak self] in
            self?.dismissTaskSwitcher(animateToTarget: false,
                                      keepCardsHiddenAfterDismiss: true) {
                for session in GnoixMultitaskManager.shared.sessions where session.isRunning && !session.isMinimized {
                    GnoixMultitaskManager.shared.setMinimized(true, for: session.id)
                }
                NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
            }
        }
        switcher.onTerminateAll = { [weak self] in
            self?.dismissTaskSwitcher(animateToTarget: false,
                                      keepCardsHiddenAfterDismiss: true) {
                GnoixMultitaskManager.shared.terminateAllSessions()
                NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
            }
        }

        // 背景在卡片下方
        view.insertSubview(switcher.backgroundView, at: 0)
        taskSwitcherView = switcher

        // 交互层放进独立的高层级窗口：任何客态窗口都无法再收到触摸
        if let scene = view.window?.windowScene {
            let window = GnoixTaskSwitcherWindow(windowScene: scene)
            window.windowLevel = UIWindow.Level.normal + 100
            let invisible = UIColor(white: 0.0, alpha: 0.004)
            window.backgroundColor = invisible
            window.isOpaque = false
            let hostController = UIViewController()
            hostController.view.backgroundColor = invisible
            window.rootViewController = hostController
            hostController.view.addSubview(switcher)
            switcher.frame = hostController.view.bounds
            hostController.view.layoutIfNeeded()
            window.isHidden = false
            taskSwitcherWindow = window
        } else {
            view.addSubview(switcher)
        }

        switcher.present(cards: eligible,
                         snapshots: snapshots,
                         originalCenters: originalCenters,
                         originalTransforms: originalTransforms,
                         apps: GnoixContainerManager.shared.installedApps,
                         focusedID: manager.focusedSessionID)
        NSLog("[TaskSwitcher] 已打开：%ld 张运行卡片", eligible.count)
    }

    // MARK: - 关闭

    /// - Parameter animateToTarget: 是否把快照缩放回目标卡片。
    ///   从 Dock 启动新应用 / 回主页 / 全部关闭时没有目标卡片，传 false 直接淡出，避免先飞回当前应用再切走。
    func dismissTaskSwitcher(selected: String? = nil,
                             animateToTarget: Bool = true,
                             keepCardsHiddenAfterDismiss: Bool = false,
                             deferCardRestore: Bool = false,
                             then: (() -> Void)? = nil) {
        guard isTaskSwitcherPresented, !isTaskSwitcherDismissing, let switcher = taskSwitcherView else {
            then?()
            return
        }
        isTaskSwitcherDismissing = true

        // 目标卡片：优先用户点击的卡片，否则回落到当前焦点卡片；不需要落点时直接淡出
        let targetID = animateToTarget ? (selected ?? GnoixMultitaskManager.shared.focusedSessionID) : nil
        let targetState = targetID.flatMap { switcherCardStates[$0] }

        // 目标是已最小化会话时（例如刚按过 Home），先把卡片“静态”还原出来：
        // 否则关闭动画结束后还会再播一次「取消最小化」的淡入，形成二次聚焦并闪出容器页。
        if animateToTarget,
           let selected,
           let session = GnoixMultitaskManager.shared.sessions.first(where: { $0.id == selected }),
           session.isMinimized {
            if let card = cardViews[selected] {
                card.isHidden = false
                card.layer.removeAllAnimations()
                card.alpha = 1
                card.transform = .identity
                card.isUserInteractionEnabled = true
            }
            if var state = switcherCardStates[selected] {
                state.hidden = false
                state.alpha = 1
                state.transform = .identity
                switcherCardStates[selected] = state
            }
            GnoixMultitaskManager.shared.setMinimized(false, for: selected)
            NSLog("[TaskSwitcher] 目标会话处于最小化，已提前静态还原卡片：%@", selected)
        }

        // 关闭动画期间不要提前还原非目标卡片：否则当前焦点应用（尤其全屏卡片）会先整屏出现，
        // 看起来像“先回到当前应用再切走”。所有卡片保持隐藏，只让目标快照飞向落点，
        // 等动画结束、客态聚焦后再统一还原。
        NSLog("[TaskSwitcher] 开始关闭：目标=%@（关闭期间其余卡片保持隐藏）", targetID ?? "无")

        switcher.animateDismiss(targetSessionID: targetID, targetState: targetState) { [weak self] in
            guard let self else { return }
            self.isTaskSwitcherPresented = false
            self.isTaskSwitcherDismissing = false

            // 目标卡片落位后先恢复真实卡片，再激活客态，最后才揭掉静态快照。
            // 回主页 / 全部关闭时所有卡片都会被最小化或销毁，这里直接保持隐藏，
            // 避免先闪一下当前应用的整屏卡片再消失。
            if keepCardsHiddenAfterDismiss {
                self.discardSwitcherCards(hiding: true, deferRestore: deferCardRestore)
            } else {
                self.restoreSwitcherCards()
            }

            let pausedIDs = self.switcherPausedSessionIDs
            self.switcherPausedSessionIDs.removeAll()

            if let selected {
                if let targetSession = GnoixMultitaskManager.shared.sessions.first(where: { $0.id == selected }) {
                    targetSession.sceneVC.setSceneSwitcherDeactivated(false)
                }
                GnoixMultitaskManager.shared.restoreAndFocus(sessionID: selected)
                GnoixMultitaskBridge.shared.notifySessionsChanged()
                NSLog("[TaskSwitcher] 目标卡片已聚焦：%@", selected)
                // 客态首帧重绘前，先把卡片底色改成快照主色，避免四周露出 systemBackground 的白光
                if let card = self.cardViews[selected],
                   let tint = switcher.averageColor(forSessionID: selected) {
                    card.setSwitcherTransitionBackground(tint)
                }
            } else if then == nil {
                // 点击空白取消切换器回到原前台时，恢复此前处于前台且未最小化的会话活跃态
                for session in GnoixMultitaskManager.shared.sessions
                where pausedIDs.contains(session.id) && session.isRunning && !session.isMinimized && !session.isInPiP {
                    session.sceneVC.setSceneSwitcherDeactivated(false)
                }
            }

            let finalize = { [weak self] in
                guard let self else { return }
                if let selected, let card = self.cardViews[selected] {
                    card.setSwitcherTransitionBackground(nil)
                }
                self.restoreSwitcherChrome()
                switcher.removeFromSuperview()
                switcher.backgroundView.removeFromSuperview()
                self.taskSwitcherView = nil
                self.taskSwitcherWindow?.isHidden = true
                self.taskSwitcherWindow?.rootViewController = nil
                self.taskSwitcherWindow = nil
                NotificationCenter.default.post(name: .gnoixTaskSwitcherDidDismiss, object: nil)
                NSLog("[TaskSwitcher] 关闭完成")
                then?()
            }

            // 卡片本身不做透明度过渡：立即隐藏整个 deck，
            // 只让背景模糊/压暗继续淡出，避免卡片出现半透明状态
            switcher.hideDeckImmediately()
            if UIAccessibility.isReduceMotionEnabled {
                finalize()
            } else {
                UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut]) {
                    switcher.backgroundView.alpha = 0
                } completion: { _ in
                    finalize()
                }
            }
        }
    }

    /// 严格先归零 transform，再还原 bounds / center / transform / previewing 状态，杜绝几何失真
    func restoreSwitcherCards() {
        restoreSwitcherCards(ids: Array(switcherCardStates.keys))
        switcherCardStates.removeAll()
    }

    /// Dock 启动新应用：切换器不立刻消失，先隐藏 deck 但保留背景覆盖，
    /// 等新会话卡片真正 present 后再收起，避免中间闪一帧宿主容器页。
    func dismissTaskSwitcherForLaunch(launch: @escaping () -> Void) {
        guard isTaskSwitcherPresented, !isTaskSwitcherDismissing, let switcher = taskSwitcherView else {
            launch()
            return
        }
        isTaskSwitcherDismissing = true
        pendingLaunchDismissal = true
        NSLog("[TaskSwitcher] Dock 启动新应用：隐藏 deck，保留背景等待新卡片")

        switcher.prepareForLaunchDismissal()
        discardSwitcherCards(hiding: true, deferRestore: true)

        launch()

        // 启动失败 / 没有新会话时的可取消兜底，避免连续切换时旧定时器误关新切换器
        launchDismissalFallbackWorkItem?.cancel()
        let fallback = DispatchWorkItem { [weak self] in
            self?.completeLaunchDismissalIfNeeded()
        }
        launchDismissalFallbackWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: fallback)
    }

    /// 新会话场景真正就绪（isLoading=false）后再收起切换器，保证揭开背景时已经是应用画面
    func sessionDidBecomeReady(_ session: GnoixMultitaskSession) {
        guard pendingLaunchDismissal, !session.isLoading else { return }
        completeLaunchDismissalIfNeeded()
    }

    /// 新会话卡片已经 present：开始收起切换器背景
    func completeLaunchDismissalIfNeeded() {
        launchDismissalFallbackWorkItem?.cancel()
        launchDismissalFallbackWorkItem = nil
        guard pendingLaunchDismissal, let switcher = taskSwitcherView else { return }
        pendingLaunchDismissal = false
        isTaskSwitcherPresented = false
        isTaskSwitcherDismissing = false
        NSLog("[TaskSwitcher] 新卡片就位，收起切换器背景")

        restoreDeferredVisibleCards()
        // 清理并恢复未被新会话替代的暂停态（例如新应用启动失败时，原前台会话不卡在去激活态）
        let pausedIDs = switcherPausedSessionIDs
        switcherPausedSessionIDs.removeAll()
        for session in GnoixMultitaskManager.shared.sessions
        where pausedIDs.contains(session.id) && session.isRunning && !session.isMinimized && !session.isInPiP {
            session.sceneVC.setSceneSwitcherDeactivated(false)
        }

        let remove = { [weak self] in
            guard let self else { return }
            self.restoreSwitcherChrome()
            switcher.removeFromSuperview()
            switcher.backgroundView.removeFromSuperview()
            self.taskSwitcherView = nil
            self.taskSwitcherWindow?.isHidden = true
            self.taskSwitcherWindow?.rootViewController = nil
            self.taskSwitcherWindow = nil
            NotificationCenter.default.post(name: .gnoixTaskSwitcherDidDismiss, object: nil)
            NSLog("[TaskSwitcher] 关闭完成")
        }

        if UIAccessibility.isReduceMotionEnabled {
            remove()
        } else {
            UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut]) {
                switcher.backgroundView.alpha = 0
            } completion: { _ in
                remove()
            }
        }
    }

    /// 恢复切换器关闭时临时隐藏的卡片（新会话卡片已经就位，它们应该排在后面继续显示）
    func restoreDeferredVisibleCards() {
        guard !switcherDeferredVisibleIDs.isEmpty else { return }
        for sessionID in switcherDeferredVisibleIDs {
            guard let card = cardViews[sessionID], card.superview != nil else { continue }
            card.isHidden = false
            card.alpha = 1
            card.transform = .identity
            card.isUserInteractionEnabled = true
        }
        NSLog("[TaskSwitcher] 恢复临时隐藏卡片 %ld 张", switcherDeferredVisibleIDs.count)
        switcherDeferredVisibleIDs.removeAll()
    }

    /// 丢弃切换器保存的卡片状态，可选择保持隐藏（回主页 / 全部关闭时卡片即将被最小化）
    func discardSwitcherCards(hiding: Bool, deferRestore: Bool = false) {
        switcherDeferredVisibleIDs = (hiding && deferRestore) ? Array(switcherCardStates.keys) : []
        for (sessionID, state) in switcherCardStates {
            guard let card = cardViews[sessionID] else { continue }
            card.layer.zPosition = 0
            card.transform = .identity
            card.bounds = state.bounds
            card.center = state.center
            card.alpha = 1
            card.isHidden = hiding ? true : state.hidden
            card.setSwitcherPreviewing(false)
            card.isUserInteractionEnabled = true
        }
        switcherCardStates.removeAll()
    }

    /// 只还原非目标卡片：关闭切换器动画一开始就让真实卡片回到原位，
    /// 背景淡出时看到的是真实卡片，而不是下面的宿主容器页。
    func restoreSwitcherCards(exceptTargetID targetID: String?) {
        let ids = switcherCardStates.keys.filter { $0 != targetID }
        restoreSwitcherCards(ids: ids)
        for id in ids {
            switcherCardStates.removeValue(forKey: id)
        }
    }

    private func restoreSwitcherCards(ids: [String]) {
        for sessionID in ids {
            guard let state = switcherCardStates[sessionID],
                  let card = cardViews[sessionID] else { continue }
            card.layer.zPosition = 0
            card.transform = .identity
            card.bounds = state.bounds
            card.center = state.center
            card.transform = state.transform
            card.alpha = state.alpha
            card.isHidden = state.hidden
            card.setSwitcherPreviewing(false)
            card.isUserInteractionEnabled = true
        }
    }

    /// 恢复切换器专属的宿主 UI（Dock / 点击遮罩 / 边缘热区），等静态快照完全揭掉后再显示
    private func restoreSwitcherChrome() {
        dockPillView.isHidden = switcherSavedDockHidden
        if let mask = sidebarDismissMaskView {
            mask.isHidden = switcherSavedMaskHidden
        }
        rightEdgeCaptureView.isUserInteractionEnabled = switcherSavedEdgeInput
        maintainDockOverlayZOrder()
    }
}
