//
//  GnoixMultitaskOverlayController.swift
//  Gnoix
//
//  原生 UIKit 透明穿透浮窗覆盖层与可拖拽/缩放/最小化 Dock 系统
//

import UIKit
import GnoixPluginKit
import Combine

// MARK: - 透传触摸事件的多任务覆盖层 Window

final class GnoixPassthroughOverlayWindow: UIWindow {
    override var canBecomeKey: Bool {
        return false
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if !GnoixMultitaskManager.shared.sessions.isEmpty {
            GnoixMultitaskOverlayController.shared.notifyScreenUserInteraction()
        }
        guard let hit = super.hitTest(point, with: event) else {
            LCMultitaskSceneViewController.setActiveStatusBarTargetVC(nil)
            return nil
        }
        if hit === self || hit === rootViewController?.view || hit.tag == 99900 {
            LCMultitaskSceneViewController.setActiveStatusBarTargetVC(nil)
            return nil
        }
        return hit
    }

    override func sendEvent(_ event: UIEvent) {
        if event.type == .touches {
            GnoixMultitaskOverlayController.shared.notifyScreenUserInteraction()
        }
        super.sendEvent(event)
    }
}

// MARK: - 全局触摸感知：确保屏幕任何位置的触摸与操作都能 100% 唤醒折叠侧边栏

extension UIApplication {
    private static var didSwizzleMultitaskSendEvent = false

    @MainActor
    public static func enableMultitaskScreenInteractionTracking() {
        guard !didSwizzleMultitaskSendEvent else { return }
        didSwizzleMultitaskSendEvent = true
        let originalSelector = #selector(UIApplication.sendEvent(_:))
        let swizzledSelector = #selector(UIApplication.gnoix_multitask_sendEvent(_:))
        guard let origMethod = class_getInstanceMethod(UIApplication.self, originalSelector),
              let swizzMethod = class_getInstanceMethod(UIApplication.self, swizzledSelector) else {
            return
        }
        method_exchangeImplementations(origMethod, swizzMethod)
    }

    @objc func gnoix_multitask_sendEvent(_ event: UIEvent) {
        if event.type == .touches {
            // 只要屏幕上有任何手指触摸（无论落在哪个窗口、宿主、沙盒或全屏子进程），立即感知唤醒
            GnoixMultitaskOverlayController.shared.notifyScreenUserInteraction()
        }
        gnoix_multitask_sendEvent(event)
    }
}

// MARK: - 多任务总控视图控制器

@MainActor
public final class GnoixMultitaskOverlayController: UIViewController {
    public static let shared = GnoixMultitaskOverlayController()

    var overlayWindow: GnoixPassthroughOverlayWindow?
    var cardViews: [String: GnoixFloatingWindowCardView] = [:]
    var taskSwitcherView: GnoixTaskSwitcherView?
    var taskSwitcherWindow: GnoixTaskSwitcherWindow?
    var isTaskSwitcherPresented = false
    var isTaskSwitcherDismissing = false
    var switcherCardStates: [String: GnoixSwitcherCardState] = [:]
    /// 切换器关闭时临时隐藏、等新会话卡片就位后再恢复的卡片（Dock 启动新应用）
    var switcherDeferredVisibleIDs: [String] = []
    /// Dock 启动新应用时，切换器保持背景覆盖，等新卡片 present 后再收起
    var pendingLaunchDismissal = false
    var launchDismissalFallbackWorkItem: DispatchWorkItem?
    var switcherPausedSessionIDs: Set<String> = []
    var switcherSavedDockHidden = false
    var switcherSavedMaskHidden = true
    var switcherSavedEdgeInput = false
    let dockPillView = GnoixMultitaskDockView()
    var dockPinnedRight: Bool = true {
        didSet {
            screenEdgePanGesture?.edges = dockPinnedRight ? .right : .left
            dockPillView.isPinnedRight = dockPinnedRight
        }
    }
    var screenEdgePanGesture: UIScreenEdgePanGestureRecognizer?
    let rightEdgeCaptureView = UIView()
    let edgeGlowView = GnoixEdgeGlowHintView()
    var rightEdgePanGesture: UIPanGestureRecognizer?
    var rightEdgeLongPressGesture: UILongPressGestureRecognizer?
    var isRightEdgeGestureSetup: Bool = false
    var isInteractiveEdgeDragging: Bool = false
    var hasPassedInteractiveThreshold: Bool = false
    var sidebarDismissMaskView: GnoixMultitaskDismissMaskView?
    let sidebarOpenHaptic = UIImpactFeedbackGenerator(style: .medium)
    let sidebarCloseHaptic = UIImpactFeedbackGenerator(style: .light)
    let snapZoneHaptic = UIImpactFeedbackGenerator(style: .rigid)
    var snapPreviewContainerView: UIVisualEffectView?
    var snapPreviewIconView: UIImageView?
    var snapPreviewLabel: UILabel?
    var touchActivityDarwinObserverRegistered: Bool = false
    var dockCenterYRatio: CGFloat? {
        get {
            let ud = UserDefaults.standard
            let val = ud.double(forKey: "GnoixMultitask_DockCenterYRatio")
            if val > 0.05 && val < 0.95 {
                return CGFloat(val)
            }
            let oldTop = ud.double(forKey: "GnoixMultitask_DockTopY")
            if oldTop > 0 {
                let sh = UIScreen.main.bounds.height
                if sh > 0 {
                    let inferredRatio = (CGFloat(oldTop) + 40) / sh
                    return min(max(inferredRatio, 0.20), 0.80)
                }
            }
            return nil
        }
        set {
            let ud = UserDefaults.standard
            if let val = newValue {
                ud.set(Double(val), forKey: "GnoixMultitask_DockCenterYRatio")
            } else {
                ud.removeObject(forKey: "GnoixMultitask_DockCenterYRatio")
                ud.removeObject(forKey: "GnoixMultitask_DockTopY")
            }
        }
    }
    var isDockEdgeHidden: Bool = true
    // MARK: - 屏幕 7 秒无操作自动隐藏折叠侧边栏微珠按钮
    var isFoldedDockHiddenByInactivity: Bool = false
    var foldedDockInactivityTimer: Timer? = nil
    var lastUserActivityTimestamp: TimeInterval = 0
    var isDraggingDock: Bool = false
    var lastFullscreenMode: Bool = false
    var windowCascadeCount: Int = 0
    var portraitRestoreGeneration: Int = 0
    var isRestoringPortrait: Bool = false
    public var didHostEnterBackground: Bool = false
    var lastExitFullscreenTimestamp: Date = .distantPast
    public internal(set) var multitaskPreferredOrientationMask: UIInterfaceOrientationMask? = nil
    var scaleSliderPopupView: GnoixMultitaskScaleSliderPopupView?
    /// 缩放面板弹出时刻：用于过滤"打开面板的那一次触摸"误触遮罩导致的闪现即关
    var scaleSliderPresentedAt: CFTimeInterval = 0
    var scaleSliderDismissMaskView: GnoixMultitaskDismissMaskView?
    /// 记录每张全屏卡片上一次实际应用的尺寸，避免每次布局都重排 + 重发场景帧
    var lastCardLayoutSizes: [String: CGSize] = [:]
    var isEdgeRevealedTemporarily: Bool = false
    var dockAutoHideTimer: Timer?
    var deviceOrientationObserver: NSObjectProtocol?

    var activeCanvasBounds: CGRect {
        if let sceneBounds = (overlayWindow?.windowScene ?? view.window?.windowScene)?.coordinateSpace.bounds,
           sceneBounds.width > 0, sceneBounds.height > 0 {
            return sceneBounds
        }
        if isViewLoaded, view.bounds.width > 0, view.bounds.height > 0 {
            return view.bounds
        }
        return UIScreen.main.bounds
    }

    var duoRightBarInset: CGFloat {
        let canvas = activeCanvasBounds
        // 若当前窗口场景明确汇报了系统侧边操作栏 (verticalBarEdge != 0，例如 iPhone Duo 展开内屏)，
        // 则避让 safeAreaInsets.right；外屏/常规竖屏手机下返回 0，确保贴紧物理右边缘。
        if let scene = (overlayWindow?.windowScene ?? view.window?.windowScene),
           scene.responds(to: NSSelectorFromString("verticalBarEdge")),
           let edge = scene.value(forKey: "verticalBarEdge") as? Int,
           edge != 0 {
            return max(view.safeAreaInsets.right, 0)
        }
        if canvas.width < canvas.height || !isWideCanvas {
            return 0
        }
        return max(view.safeAreaInsets.right, 0)
    }

    var isWideCanvas: Bool {
        let canvas = activeCanvasBounds
        let shortEdge = min(canvas.width, canvas.height)
        // iPad mini 6 短边为 744pt，典型折叠屏展开态短边 >= 600pt。
        // 任何普通 iPhone 及 iPhone Duo 折叠状态短边均在 375~440pt 之间。
        // 直接基于活跃 WindowScene 短边判定，绝不先验信任 userInterfaceIdiom 或 UIScreen.main.bounds，防止折叠屏切换外屏时误判
        return shortEdge >= 600
    }

    public override var shouldAutorotate: Bool {
        return true
    }

    public override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        if GnoixMultitaskManager.shared.followSystemOrientation {
            return isWideCanvas ? .all : .allButUpsideDown
        }
        if let mask = multitaskPreferredOrientationMask {
            return mask
        }
        // 1:1 对齐官方 LiveContainer：
        // 仅当客态明确是纯横屏应用时锁横屏；绝不因为 Flutter/视频类应用首屏上报了 .portrait
        // 就把整个宿主锁死在竖屏，否则真机横握旋转时宿主与客态永远无法横屏（BUG-20261119-010323-08992E）。
        if let active = activeAppearanceSession, active.isMaximized, active.sceneVC.isLandscapeOnlyApp {
            return .landscape
        }
        return isWideCanvas ? .all : .allButUpsideDown
    }

    var multitaskPreferredLandscapeSide: UIInterfaceOrientation = .landscapeRight

    public override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        if multitaskPreferredOrientationMask == .landscape {
            return multitaskPreferredLandscapeSide
        }
        return .portrait
    }

    var activeAppearanceSession: GnoixMultitaskSession? {
        let manager = GnoixMultitaskManager.shared
        if let focusedID = manager.focusedSessionID,
           let focused = manager.sessions.first(where: { $0.id == focusedID && $0.isRunning && !$0.isMinimized && !$0.isInPiP }) {
            return focused
        }
        return manager.sessions.first(where: { $0.isRunning && !$0.isMinimized && !$0.isInPiP && $0.isMaximized })
    }

    public override var childForStatusBarHidden: UIViewController? {
        if let active = activeAppearanceSession,
           active.isMaximized,
           !GnoixMultitaskManager.shared.hideStatusBarInFullscreen,
           active.sceneVC.usesHostingControllerAPI {
            return active.sceneVC
        }
        return nil
    }

    public override var childForStatusBarStyle: UIViewController? {
        if let active = activeAppearanceSession,
           active.isMaximized,
           !GnoixMultitaskManager.shared.hideStatusBarInFullscreen,
           active.sceneVC.usesHostingControllerAPI {
            return active.sceneVC
        }
        return nil
    }

    public override var childForHomeIndicatorAutoHidden: UIViewController? {
        if let active = activeAppearanceSession,
           active.isMaximized,
           active.sceneVC.usesHostingControllerAPI {
            return active.sceneVC
        }
        return nil
    }

    public override var childForScreenEdgesDeferringSystemGestures: UIViewController? {
        if let active = activeAppearanceSession,
           active.sceneVC.usesHostingControllerAPI {
            return active.sceneVC
        }
        return nil
    }

    public override var canBecomeFirstResponder: Bool {
        return !GnoixMultitaskManager.shared.sessions.isEmpty
    }

    public override var keyCommands: [UIKeyCommand]? {
        guard activeAppearanceSession != nil else { return nil }
        let closeCmd = UIKeyCommand(title: "关闭当前多任务窗口", action: #selector(handleKeyboardCloseActiveSession), input: "w", modifierFlags: .command)
        let minimizeCmd = UIKeyCommand(title: "最小化当前多任务窗口", action: #selector(handleKeyboardMinimizeActiveSession), input: "m", modifierFlags: .command)
        let fullscreenCmd = UIKeyCommand(title: "切换全屏/浮窗", action: #selector(handleKeyboardToggleFullscreen), input: "f", modifierFlags: [.command, .control])
        let nextCmd = UIKeyCommand(title: "切换下一个多任务应用", action: #selector(handleKeyboardCycleNextSession), input: "]", modifierFlags: .command)
        return [closeCmd, minimizeCmd, fullscreenCmd, nextCmd]
    }

    @objc func handleKeyboardCloseActiveSession() {
        guard let active = activeAppearanceSession else { return }
        GnoixMultitaskManager.shared.terminateSession(active.id)
    }

    @objc func handleKeyboardMinimizeActiveSession() {
        guard let active = activeAppearanceSession else { return }
        GnoixMultitaskManager.shared.setMinimized(true, for: active.id)
    }

    @objc func handleKeyboardToggleFullscreen() {
        guard let active = activeAppearanceSession else { return }
        GnoixMultitaskManager.shared.toggleMaximize(for: active.id)
    }

    @objc func handleKeyboardCycleNextSession() {
        let sessions = GnoixMultitaskManager.shared.sessions.filter { $0.isRunning }
        guard sessions.count > 1 else { return }
        if let active = activeAppearanceSession,
           let idx = sessions.firstIndex(where: { $0.id == active.id }) {
            let next = sessions[(idx + 1) % sessions.count]
            GnoixMultitaskManager.shared.restoreAndFocus(sessionID: next.id)
        } else if let first = sessions.first {
            GnoixMultitaskManager.shared.restoreAndFocus(sessionID: first.id)
        }
    }

    public override var prefersStatusBarHidden: Bool {
        if let active = activeAppearanceSession, active.isMaximized {
            if GnoixMultitaskManager.shared.hideStatusBarInFullscreen {
                return true
            }
            if active.sceneVC.isLandscapeOnlyApp || active.sceneVC.guestPreferredOrientation.isLandscape {
                return active.sceneVC.guestStatusBarHidden
            }
            return false
        }
        return false
    }

    public override var preferredStatusBarStyle: UIStatusBarStyle {
        if let active = activeAppearanceSession, active.isMaximized {
            return active.sceneVC.guestStatusBarStyle
        }
        return super.preferredStatusBarStyle
    }

    public override var prefersHomeIndicatorAutoHidden: Bool {
        if let active = activeAppearanceSession, active.isMaximized {
            return active.sceneVC.guestHomeIndicatorAutoHidden
        }
        return super.prefersHomeIndicatorAutoHidden
    }

    public override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        if let active = activeAppearanceSession {
            return active.sceneVC.guestScreenEdgesDeferringSystemGestures
        }
        return super.preferredScreenEdgesDeferringSystemGestures
    }

    public func refreshSystemAppearance() {
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        setNeedsUpdateOfSupportedInterfaceOrientations()
        if let scene = overlayWindow?.windowScene ?? view.window?.windowScene {
            for win in scene.windows where win !== overlayWindow && !win.isHidden {
                win.rootViewController?.setNeedsStatusBarAppearanceUpdate()
            }
        }
    }

    var wasDevicePhysicallyLandscape: Bool = false
    var lastEnterLandscapeTimestamp: Date = .distantPast

    private init() {
        super.init(nibName: nil, bundle: nil)
        let ud = UserDefaults.standard
        if GnoixMultitaskManager.shared.rememberDockPosition {
            if ud.object(forKey: "GnoixMultitask_DockPinnedRight") != nil {
                self.dockPinnedRight = ud.bool(forKey: "GnoixMultitask_DockPinnedRight")
            }
        }
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePhysicalDeviceOrientationDidChange),
            name: UIDevice.orientationDidChangeNotification,
            object: nil
        )
    }

    public override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        setupTouchActivityDarwinObserver()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.tag = 99900
        setupTouchActivityDarwinObserver()
        setupScreenEdgePanGesture()

        dockPillView.isHidden = true
        dockPillView.onSelectSession = { sessionID in
            let manager = GnoixMultitaskManager.shared
            if let target = manager.sessions.first(where: { $0.id == sessionID }) {
                if target.isTerminatedInBackground || !target.isRunning {
                    manager.restoreAndFocus(sessionID: sessionID)
                } else if target.isInPiP {
                    manager.restoreAndFocus(sessionID: sessionID)
                } else if !target.isMinimized && manager.focusedSessionID == sessionID {
                    manager.setMinimized(true, for: sessionID)
                } else {
                    manager.restoreAndFocus(sessionID: sessionID)
                }
            }
        }
        dockPillView.onMinimizeFocused = { sessionID in
            GnoixMultitaskManager.shared.setMinimized(true, for: sessionID)
        }
        dockPillView.onToggleMaximizeFocused = { sessionID in
            GnoixMultitaskManager.shared.toggleMaximize(for: sessionID)
        }
        dockPillView.onScaleButtonTapped = { [weak self] sessionID, sourceButton in
            self?.toggleScaleSliderPopup(for: sessionID, sourceButton: sourceButton)
        }
        dockPillView.onToggleKeepAliveFocused = { sessionID in
            GnoixMultitaskManager.shared.toggleBackgroundKeepAlive(for: sessionID)
        }
        dockPillView.onTogglePiPFocused = { sessionID in
            GnoixMultitaskManager.shared.togglePiP(for: sessionID)
        }
        dockPillView.onCloseFocused = { sessionID in
            GnoixMultitaskManager.shared.terminateSession(sessionID)
        }
        dockPillView.onTerminateAll = {
            GnoixMultitaskManager.shared.terminateAllSessions()
        }
        dockPillView.onReturnHome = { [weak self] in
            guard let self else { return }
            // 1. 最小化所有正在运行的沙盒任务
            for session in GnoixMultitaskManager.shared.sessions where session.isRunning {
                if !session.isMinimized {
                    session.isMinimized = true
                    self.syncSessionUI(session)
                }
            }
            // 2. 解除横屏强制锁定
            self.multitaskPreferredOrientationMask = nil
            self.refreshSystemAppearance()

            // 3. 将宿主场景主窗口置为 KeyWindow（仅转交焦点，绝不用 makeKeyAndVisible 避免主窗口压制浮动层）
            if let scene = self.overlayWindow?.windowScene ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }),
               let hostWindow = scene.windows.first(where: { $0 !== self.overlayWindow && !($0 is GnoixPassthroughOverlayWindow) }) {
                hostWindow.makeKey()
            }

            // 4. 发送通知切换到容器首页
            NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)

            // 5. 侧边栏带动画平滑缩进隐形，有运行中会话时保持覆盖层激活以便右边缘滑出
            self.setDockEdgeHidden(true, animated: true)
            if !GnoixMultitaskManager.shared.sessions.isEmpty {
                self.overlayWindow?.isHidden = false
            } else {
                self.overlayWindow?.isHidden = true
            }
            self.updateRightEdgeCaptureFrame()
        }
        dockPillView.onLaunchApp = { [weak self] app in
            guard let self else { return }
            GnoixContainerService.shared.launchApp(app)
            self.setDockEdgeHidden(true, animated: true)
        }
        dockPillView.onToggleCollapse = { [weak self] in
            guard let self else { return }
            UIView.animate(withDuration: 0.24, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0.6, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.layoutDockPill()
                self.dockPillView.layoutIfNeeded()
            }
        }
        dockPillView.onFoldToStrip = { [weak self] in
            self?.setDockEdgeHidden(true, animated: true)
        }
        dockPillView.onRevealFromEdge = { [weak self] in
            self?.setDockEdgeHidden(false, animated: true)
        }
        dockPillView.onUserInteraction = { [weak self] in
            self?.notifyDockUserActivity()
        }
        let dockPan = UIPanGestureRecognizer(target: self, action: #selector(handleDockPan(_:)))
        dockPan.delaysTouchesBegan = false
        dockPan.cancelsTouchesInView = false
        dockPan.delegate = self
        dockPillView.addGestureRecognizer(dockPan)

        view.addSubview(dockPillView)
        setupRightEdgeGestures()
        setDockEdgeHidden(true, animated: false)
    }


    public func refreshWindowBarsLayout() {
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
            for card in self.cardViews.values {
                card.setNeedsLayout()
                card.layoutIfNeeded()
                card.session.sceneVC.updateSceneFrame()
            }
        }
    }

    public func setPiPHidden(_ hidden: Bool, for sessionID: String) {
        guard let card = cardViews[sessionID] else { return }
        card.setPiPHidden(hidden)
        if !hidden {
            card.setNeedsLayout()
            card.layoutIfNeeded()
        }
        updateDockVisibility()
        if hidden {
            let hasLandscapeSession = GnoixMultitaskManager.shared.sessions.contains {
                $0.isRunning && !$0.isMinimized && !$0.isInPiP && !$0.sceneVC.isPeerOrientationLocked && ($0.isMaximized || cardViews[$0.id]?.isTemporaryFullscreenForLandscape == true) && $0.sceneVC.guestPreferredOrientation.isLandscape
            }
            if !hasLandscapeSession && multitaskPreferredOrientationMask == .landscape {
                applyHostOrientationMask(nil, restorePortraitOnPhone: true)
            }
        }
    }


    public func ensureWindowAttached() {
        setupTouchActivityDarwinObserver()
        let activeScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first

        guard let scene = activeScene else { return }
        let currentTheme = ThemeManager.shared.getCurrentTheme()
        let targetStyle: UIUserInterfaceStyle
        switch currentTheme {
        case .light: targetStyle = .light
        case .dark: targetStyle = .dark
        case .system: targetStyle = .unspecified
        }

        if let existing = overlayWindow {
            if existing.windowScene !== scene {
                existing.windowScene = scene
            }
            existing.overrideUserInterfaceStyle = targetStyle
            existing.windowLevel = UIWindow.Level.normal + 1.0
            existing.isHidden = false
            setupScreenEdgePanGesture()
            return
        }

        let win = GnoixPassthroughOverlayWindow(windowScene: scene)
        win.backgroundColor = .clear
        win.overrideUserInterfaceStyle = targetStyle
        // 使用 .normal + 1.0 级别窗口，既确保微珠与多任务抽屉始终悬浮在宿主主界面上方，
        // 又保证未达 .statusBar 级别，完全遵守原生状态栏外观与旋转仲裁。
        win.windowLevel = UIWindow.Level.normal + 1.0
        win.rootViewController = self
        win.isHidden = false
        self.overlayWindow = win
        setupScreenEdgePanGesture()
    }

    func syncOverlayWindowFrameIfNeeded() {
        // UIWindow(windowScene:) 由 UIKit 原生同步旋转与折叠/展开画布；
        // 严禁手动把 scene.coordinateSpace.bounds（方向相关）赋给 win.frame（屏幕固定坐标）或篡改旋转中的 view.frame！
        guard let win = overlayWindow, let scene = win.windowScene else { return }
        if win.windowScene !== scene {
            win.windowScene = scene
        }
    }

    public func handleWindowSceneDidUpdate(_ windowScene: UIWindowScene) {
        // 严禁在后台（如 App Switcher 截屏快照）触发场景重排与方向刷新
        guard UIApplication.shared.applicationState == .active else { return }
        // 无活跃多任务卡片且悬浮窗口未挂载时直接跳过，避免对单任务模式产生任何多余开销
        guard !cardViews.isEmpty || overlayWindow != nil else { return }
        if let win = overlayWindow, win.windowScene !== windowScene {
            win.windowScene = windowScene
        }
        let sceneBounds = windowScene.coordinateSpace.bounds
        if sceneBounds.height >= sceneBounds.width && multitaskPreferredOrientationMask == nil {
            isRestoringPortrait = false
        }
        guard isViewLoaded else { return }
        // iPhone Duo 折叠/展开（外屏 <-> 内屏）或窗口场景尺寸变化时，清空缓存并立即刷新所有浮窗/全屏卡片与客态 FBScene
        lastCardLayoutSizes.removeAll()
        layoutAllFloatingCardsOnRotationOrResize(overrideCanvasSize: sceneBounds.isEmpty ? nil : sceneBounds.size)
        layoutDockPill(overrideCanvasSize: sceneBounds.isEmpty ? nil : sceneBounds.size)
        for card in cardViews.values where !card.session.isMinimized && !card.session.isInPiP {
            card.session.sceneVC.shouldSkipDebounceOnce = true
            card.session.sceneVC.updateSceneFrame(withDebounce: false)
        }
        refreshSystemAppearance()
    }

    public func present(session: GnoixMultitaskSession) {
        ensureWindowAttached()
        _ = view // ensure viewDidLoad runs

        if let existingCard = cardViews[session.id] {
            existingCard.apply(session: session)
            view.bringSubviewToFront(existingCard)
            maintainDockOverlayZOrder()
            updateDockVisibility()
            return
        }

        let effectiveBounds = view.bounds.isEmpty ? activeCanvasBounds : view.bounds
        let floatingFrame = computeInitialFrame(for: session.app)
        let initialFrame = session.isMaximized ? effectiveBounds : floatingFrame
        let card = GnoixFloatingWindowCardView(
            session: session,
            initialFrame: initialFrame,
            defaultFloatingFrame: floatingFrame
        )
        card.onFocus = { [weak self] id in
            GnoixMultitaskManager.shared.restoreAndFocus(sessionID: id)
            self?.maintainDockOverlayZOrder()
            self?.updateRightEdgeCaptureFrame()
        }
        card.onMinimize = { id in
            GnoixMultitaskManager.shared.setMinimized(true, for: id)
        }
        card.onToggleMaximize = { id in
            GnoixMultitaskManager.shared.toggleMaximize(for: id)
        }
        card.onClose = { id in
            GnoixMultitaskManager.shared.terminateSession(id)
        }
        card.onSnapPreviewChanged = { [weak self] target, draggingCard in
            self?.updateSnapPreview(target, below: draggingCard)
        }
        card.onFloatingFrameCommitted = { session, rect, containerBounds in
            guard containerBounds.width > 10, containerBounds.height > 10 else { return }
            let normalized = CGRect(
                x: rect.origin.x / containerBounds.width,
                y: rect.origin.y / containerBounds.height,
                width: rect.size.width / containerBounds.width,
                height: rect.size.height / containerBounds.height
            )
            GnoixMultitaskManager.shared.saveWindowPreference(for: session, normalizedFrame: normalized)
        }

        self.addChild(session.sceneVC)
        card.mountSceneViewController(session.sceneVC)
        session.sceneVC.didMove(toParent: self)

        if cardViews.isEmpty {
            setDockEdgeHidden(true, animated: false)
        }

        cardViews[session.id] = card
        let topOverlayAnchor = sidebarDismissMaskView ?? dockPillView
        view.insertSubview(card, belowSubview: topOverlayAnchor)
        maintainDockOverlayZOrder()
        updateRightEdgeCaptureFrame()

        card.alpha = 0
        if !session.isMaximized {
            card.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
        }
        UIView.animate(withDuration: 0.15, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0.6) {
            card.alpha = 1
            card.transform = .identity
        }

        if session.sceneVC.isLandscapeOnlyApp {
            handleGuestOrientationRequest(.landscapeRight, for: session)
        }
        syncSessionUI(session)

        // Dock 启动新应用时，切换器会先把旧卡片临时隐藏，等新卡片就位后再恢复，
        // 避免中途先露出当前应用的整屏页面
        restoreDeferredVisibleCards()
        if pendingLaunchDismissal, !session.isLoading {
            completeLaunchDismissalIfNeeded()
        }
    }

    public func bringToFront(sessionID: String) {
        if isTaskSwitcherPresented { return }
        if let card = cardViews[sessionID] {
            let topOverlayAnchor = sidebarDismissMaskView ?? dockPillView
            if let anchorIndex = view.subviews.firstIndex(of: topOverlayAnchor),
               let cardIndex = view.subviews.firstIndex(of: card),
               cardIndex != anchorIndex - 1 {
                view.insertSubview(card, belowSubview: topOverlayAnchor)
            }
            maintainDockOverlayZOrder()
            LCMultitaskSceneViewController.setActiveStatusBarTargetVC(card.session.sceneVC)
        }
    }

    /// 始终保证外部点击/滑动关闭遮罩位于全部应用卡片之上、侧边栏本体之下，
    /// 防止用户在侧边栏切换/缩放/全屏应用后，卡片被置顶反盖遮罩导致外部点击失效。
    func maintainDockOverlayZOrder() {
        if isTaskSwitcherPresented { return }
        if let mask = sidebarDismissMaskView, mask.superview === view {
            view.bringSubviewToFront(mask)
        }
        if dockPillView.superview === view {
            view.bringSubviewToFront(dockPillView)
        }
        if let scaleMask = scaleSliderDismissMaskView, scaleMask.superview === view {
            view.bringSubviewToFront(scaleMask)
        }
        if let popup = scaleSliderPopupView, popup.superview === view {
            view.bringSubviewToFront(popup)
        }
        if let win = overlayWindow {
            for sub in win.subviews {
                if NSStringFromClass(type(of: sub)).contains("LCSwitcherPassthroughView") {
                    win.bringSubviewToFront(sub)
                }
            }
        }
    }

    func refreshActiveStatusBarTarget() {
        let manager = GnoixMultitaskManager.shared
        if let focusedID = manager.focusedSessionID,
           let session = manager.sessions.first(where: { $0.id == focusedID && $0.isRunning && !$0.isMinimized && !$0.isInPiP }) {
            LCMultitaskSceneViewController.setActiveStatusBarTargetVC(session.sceneVC)
        } else if let visible = manager.sessions.last(where: { $0.isRunning && !$0.isMinimized && !$0.isInPiP }) {
            LCMultitaskSceneViewController.setActiveStatusBarTargetVC(visible.sceneVC)
        } else {
            LCMultitaskSceneViewController.setActiveStatusBarTargetVC(nil)
        }
    }

    /// 缩放拖动过程中的轻量刷新：只更新卡片标题/标签与 Dock 百分比，
    /// 绝不做 makeKey / becomeFirstResponder / 卡片动画 / 场景帧下发，避免整窗闪烁。
    public func refreshScaleIndicators(for session: GnoixMultitaskSession) {
        if let card = cardViews[session.id] {
            card.apply(session: session)
        }
        dockPillView.refreshScaleTitleOnly()
    }

    public func syncSessionUI(_ session: GnoixMultitaskSession) {
        guard let card = cardViews[session.id] else {
            updateDockVisibility()
            refreshActiveStatusBarTarget()
            return
        }
        card.apply(session: session)

        // 后台退出等待重开的卡片只有占位封面；正在启动的新场景也等 didInitialize 后再布局
        if session.isTerminatedInBackground || !session.isRunning || session.isLoading {
            updateDockVisibility()
            refreshActiveStatusBarTarget()
            return
        }

        if !session.isMinimized && !session.isInPiP {
            if let win = overlayWindow, !win.isKeyWindow {
                win.makeKey()
            }
            if !session.sceneVC.isFirstResponder {
                session.sceneVC.becomeFirstResponder()
            }
            let effectiveBounds = view.bounds.isEmpty ? activeCanvasBounds : view.bounds
            let effectiveSafe = view.safeAreaInsets != .zero ? view.safeAreaInsets : UIEdgeInsets(top: 48, left: 0, bottom: 34, right: 0)
            let targetRect: CGRect
            if session.isMaximized {
                targetRect = effectiveBounds
            } else {
                targetRect = card.clampedFloatingFrame(in: effectiveBounds, safeInsets: effectiveSafe)
            }
            let currentRect = CGRect(
                x: card.center.x - card.bounds.width * 0.5,
                y: card.center.y - card.bounds.height * 0.5,
                width: card.bounds.width,
                height: card.bounds.height
            )
            if abs(currentRect.origin.x - targetRect.origin.x) > 1.5 ||
               abs(currentRect.origin.y - targetRect.origin.y) > 1.5 ||
               abs(currentRect.size.width - targetRect.size.width) > 1.5 ||
               abs(currentRect.size.height - targetRect.size.height) > 1.5 {
                // 使用 bounds + center 代替直接赋值 frame，避免恢复缩放动画 (transform != .identity) 期间撑大 bounds
                UIView.animate(withDuration: session.isMaximized ? 0.24 : 0.2, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                    card.bounds = CGRect(origin: .zero, size: targetRect.size)
                    card.center = CGPoint(x: targetRect.midX, y: targetRect.midY)
                    card.layoutIfNeeded()
                } completion: { _ in
                    session.sceneVC.updateSceneFrame(withDebounce: false)
                }
            } else {
                card.setNeedsLayout()
                card.layoutIfNeeded()
                session.sceneVC.updateSceneFrame(withDebounce: true)
            }
        }

        updateDockVisibility()
        refreshActiveStatusBarTarget()
        refreshSystemAppearance()
        if scaleSliderPopupView?.sessionID == session.id {
            scaleSliderPopupView?.syncExternalScale(session.scaleRatio)
        }

        let hasLandscapeOnlyGame = GnoixMultitaskManager.shared.sessions.contains {
            $0.isRunning && !$0.isMinimized && !$0.isInPiP && $0.sceneVC.isLandscapeOnlyApp
        }
        let hasLandscapeSession = GnoixMultitaskManager.shared.sessions.contains {
            $0.isRunning && !$0.isMinimized && !$0.isInPiP && !$0.sceneVC.isPeerOrientationLocked && ($0.isMaximized || cardViews[$0.id]?.isTemporaryFullscreenForLandscape == true) && $0.sceneVC.guestPreferredOrientation.isLandscape
        }
        if hasLandscapeOnlyGame {
            if multitaskPreferredOrientationMask != .landscape {
                applyHostOrientationMask(.landscape, restorePortraitOnPhone: false)
            }
        } else if !hasLandscapeSession && multitaskPreferredOrientationMask == .landscape {
            for other in GnoixMultitaskManager.shared.sessions where other.isRunning {
                other.sceneVC.unlockOrientationFromPeerSession()
            }
            applyHostOrientationMask(nil, restorePortraitOnPhone: true)
        }
    }

    /// 后台退出后重新拉起：用新的 Scene VC 替换旧场景，卡片位置/顺序保持不变
    @discardableResult
    func replaceSceneViewController(for session: GnoixMultitaskSession,
                                    oldSceneVC: LCMultitaskSceneViewController,
                                    with sceneVC: LCMultitaskSceneViewController) -> Bool {
        guard let card = cardViews[session.id] else { return false }
        if oldSceneVC !== sceneVC {
            oldSceneVC.willMove(toParent: nil)
            oldSceneVC.view.removeFromSuperview()
            oldSceneVC.removeFromParent()
        }
        addChild(sceneVC)
        card.remountSceneViewController(sceneVC)
        sceneVC.didMove(toParent: self)
        return true
    }

    /// 后台退出时先摘掉失效的旧场景，占位封面接管卡片内容
    func detachSceneViewController(for sessionID: String) {
        guard let card = cardViews[sessionID] else { return }
        let vc = card.session.sceneVC
        vc.willMove(toParent: nil)
        vc.view.removeFromSuperview()
        vc.removeFromParent()
        card.detachMountedSceneView()
    }

    public func dismissWindow(for sessionID: String) {
        if let card = cardViews.removeValue(forKey: sessionID) {
            let vc = card.session.sceneVC
            vc.willMove(toParent: nil)
            vc.view.removeFromSuperview()
            vc.removeFromParent()

            UIView.animate(withDuration: 0.18, animations: {
                card.alpha = 0
                card.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)
            }) { _ in
                card.removeFromSuperview()
            }
        }
        updateDockVisibility()
        refreshActiveStatusBarTarget()
        refreshSystemAppearance()
        if scaleSliderPopupView?.sessionID == sessionID {
            dismissScaleSliderPopup(animated: false)
        }
        if cardViews.isEmpty {
            setDockEdgeHidden(true, animated: false)
            applyHostOrientationMask(nil, restorePortraitOnPhone: true)
            if let win = overlayWindow, let scene = win.windowScene,
               let mainWin = scene.windows.first(where: { $0 !== win && !$0.isHidden && $0.windowLevel == .normal }) {
                mainWin.makeKey()
            }
            overlayWindow?.isHidden = true
        } else {
            let hasLandscapeSession = GnoixMultitaskManager.shared.sessions.contains {
                $0.isRunning && !$0.isMinimized && !$0.isInPiP && !$0.sceneVC.isPeerOrientationLocked && ($0.isMaximized || cardViews[$0.id]?.isTemporaryFullscreenForLandscape == true) && $0.sceneVC.guestPreferredOrientation.isLandscape
            }
            if !hasLandscapeSession && multitaskPreferredOrientationMask == .landscape {
                for other in GnoixMultitaskManager.shared.sessions where other.isRunning {
                    other.sceneVC.unlockOrientationFromPeerSession()
                }
                applyHostOrientationMask(nil, restorePortraitOnPhone: true)
            }
        }
    }


    func computeInitialFrame(for app: ContainerAppItem) -> CGRect {
        let bounds = view.bounds.isEmpty ? activeCanvasBounds : view.bounds
        let safe: UIEdgeInsets
        if view.safeAreaInsets != .zero {
            safe = view.safeAreaInsets
        } else if let windowSafe = overlayWindow?.safeAreaInsets, windowSafe != .zero {
            safe = windowSafe
        } else if let scene = (overlayWindow?.windowScene ?? view.window?.windowScene),
                  let keyWindow = scene.windows.first(where: { $0.isKeyWindow }) {
            safe = keyWindow.safeAreaInsets
        } else {
            safe = UIEdgeInsets(top: 48, left: 0, bottom: 34, right: 0)
        }

        let usableW = max(bounds.width - safe.left - safe.right - 24, 240)
        let usableH = max(bounds.height - safe.top - safe.bottom - 32, 320)

        // 优先还原该容器 App 上次保存的浮窗位置与大小
        if let pref = GnoixMultitaskManager.shared.windowPreference(for: app.folderName),
           let nx = pref.normalizedX, let ny = pref.normalizedY,
           let nw = pref.normalizedW, let nh = pref.normalizedH,
           bounds.width > 100, bounds.height > 100 {
            let maxW = max(bounds.width - safe.left - safe.right - 12, 220)
            let maxH = max(bounds.height - safe.top - safe.bottom - 12, 220)
            let w = min(max(CGFloat(nw) * bounds.width, 220), maxW)
            let h = min(max(CGFloat(nh) * bounds.height, 220), maxH)
            let x = min(max(CGFloat(nx) * bounds.width, safe.left + 6), bounds.width - safe.right - w - 6)
            let y = min(max(CGFloat(ny) * bounds.height, safe.top + 6), bounds.height - safe.bottom - h - 6)
            return CGRect(x: x, y: y, width: w, height: h)
        }

        let isPadLike = bounds.width >= 560
        let width = isPadLike ? min(420, usableW * 0.62) : min(usableW * 0.92, 365)
        let height = isPadLike ? min(680, usableH * 0.80) : min(usableH * 0.68, 560)

        let step = CGFloat(windowCascadeCount % 4) * 16
        windowCascadeCount += 1

        var x = safe.left + (bounds.width - safe.left - safe.right - width) * 0.5 + step - 8
        var y = safe.top + max((usableH - height) * 0.42, 16) + step
        x = min(max(x, safe.left + 8), bounds.width - safe.right - width - 8)
        y = min(max(y, safe.top + 8), bounds.height - safe.bottom - height - 8)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    func layoutAllFloatingCardsOnRotationOrResize(overrideCanvasSize: CGSize? = nil) {
        if isTaskSwitcherPresented { return }
        let effectiveContainerBounds: CGRect
        if let overrideSize = overrideCanvasSize, overrideSize.width > 10, overrideSize.height > 10 {
            effectiveContainerBounds = CGRect(origin: .zero, size: overrideSize)
        } else {
            effectiveContainerBounds = view.bounds.isEmpty ? activeCanvasBounds : view.bounds
        }

        for card in cardViews.values {
            guard !card.session.isMinimized && !card.session.isInPiP else { continue }
            if card.session.isMaximized || card.isTemporaryFullscreenForLandscape {
                // 被其它子进程横屏全屏锁定的子进程：即使它是全屏卡片，也必须保持
                // 竖屏尺寸并在横屏宿主里居中，绝不能跟着铺满成横屏。
                // 注意：正在旋转过渡中的当前卡片必须严格等于 effectiveContainerBounds.size（由 viewWillTransition 驱动），
                // 严禁在窗口尚处于横屏时提前把卡片设为竖屏尺寸（或在窗口尚处于竖屏时提前把卡片设为横屏尺寸），
                // 否则 _UISceneHostingView 与 UIWindow 宽高比倒置会触发 UIKit Conversion error ({{0, 932}, {430, 0}} -> 2020.05) 与两段式跳变！
                let peerLockedPortrait = card.session.sceneVC.isPeerOrientationLocked
                let targetSize: CGSize
                if peerLockedPortrait {
                    targetSize = portraitScreenBounds().size
                } else {
                    targetSize = effectiveContainerBounds.size
                }
                if lastCardLayoutSizes[card.session.id] != targetSize {
                    lastCardLayoutSizes[card.session.id] = targetSize
                    if card.transform != .identity {
                        card.transform = .identity
                    }
                    card.bounds = CGRect(origin: .zero, size: targetSize)
                    if peerLockedPortrait {
                        card.center = CGPoint(x: effectiveContainerBounds.midX, y: effectiveContainerBounds.midY)
                    } else {
                        card.center = CGPoint(x: targetSize.width * 0.5, y: targetSize.height * 0.5)
                    }
                    card.layoutIfNeeded()
                    card.session.sceneVC.updateSceneFrame(withDebounce: true)
                }
            } else {
                let target = card.clampedFloatingFrame(in: effectiveContainerBounds, safeInsets: view.safeAreaInsets)
                card.transform = .identity
                card.bounds = CGRect(origin: .zero, size: target.size)
                card.center = CGPoint(x: target.midX, y: target.midY)
                card.layoutIfNeeded()
                card.session.sceneVC.updateSceneFrame(withDebounce: false)
            }
        }
    }

    // MARK: - 拖拽贴边磁吸分屏毛玻璃预览

    func updateSnapPreview(_ target: GnoixWindowSnapTarget?, below draggingCard: GnoixFloatingWindowCardView) {
        guard let target else {
            guard let preview = snapPreviewContainerView, !preview.isHidden else { return }
            UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                preview.alpha = 0
                preview.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
            } completion: { _ in
                if preview.alpha < 0.05 {
                    preview.isHidden = true
                }
            }
            return
        }

        let preview: UIVisualEffectView
        if let existing = snapPreviewContainerView {
            preview = existing
        } else {
            let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
            blur.isUserInteractionEnabled = false
            blur.layer.cornerRadius = 20
            blur.layer.cornerCurve = .continuous
            blur.clipsToBounds = true
            blur.layer.borderWidth = 2.0
            blur.layer.borderColor = UIColor.systemBlue.withAlphaComponent(0.72).cgColor
            blur.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.10)

            let stack = UIStackView()
            stack.axis = .vertical
            stack.alignment = .center
            stack.spacing = 6
            stack.translatesAutoresizingMaskIntoConstraints = false

            let icon = UIImageView()
            icon.tintColor = .systemBlue
            icon.contentMode = .scaleAspectFit
            icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 28, weight: .semibold)

            let label = UILabel()
            label.font = .systemFont(ofSize: 13, weight: .semibold)
            label.textColor = .label

            stack.addArrangedSubview(icon)
            stack.addArrangedSubview(label)
            blur.contentView.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: blur.contentView.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: blur.contentView.centerYAnchor)
            ])

            snapPreviewContainerView = blur
            snapPreviewIconView = icon
            snapPreviewLabel = label
            preview = blur
        }

        snapPreviewIconView?.image = UIImage(systemName: target.symbolName)
        snapPreviewLabel?.text = target.title

        view.insertSubview(preview, belowSubview: draggingCard)

        snapZoneHaptic.prepare()
        snapZoneHaptic.impactOccurred(intensity: 0.78)

        if preview.isHidden || preview.alpha < 0.05 {
            preview.frame = target.frame
            preview.isHidden = false
            preview.alpha = 0
            preview.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
            UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0.5, options: [.beginFromCurrentState]) {
                preview.alpha = 1
                preview.transform = .identity
            }
        } else {
            UIView.animate(withDuration: 0.20, delay: 0, usingSpringWithDamping: 0.88, initialSpringVelocity: 0.4, options: [.beginFromCurrentState]) {
                preview.frame = target.frame
            }
        }
    }
}
