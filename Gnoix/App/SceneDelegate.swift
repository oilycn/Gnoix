import UIKit
import GnoixPluginKit
import SwiftUI
import Darwin

final class GnoixHostingController<Content: View>: UIHostingController<Content> {
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        // 1. 优先满足模块声明的方向诉求（外壳不 import 播放器）
        if let moduleMask = ShellOrientationArbiter.shared.resolvedOrientation(),
           moduleMask != .portrait {
            return moduleMask
        }
        // 2. 仅在存在多任务活跃会话时，才遵循多任务窗口的方向约束（开启跟随系统旋转时直接由手机底层旋转控制）
        if !GnoixMultitaskManager.shared.sessions.isEmpty,
           !GnoixMultitaskManager.shared.followSystemOrientation,
           let multitaskMask = GnoixMultitaskOverlayController.shared.multitaskPreferredOrientationMask {
            return multitaskMask
        }
        if UIDevice.current.userInterfaceIdiom == .pad {
            return .all
        }
        // iPhone Duo 等折叠屏展开态（宽画布）支持四方向自由旋转
        if traitCollection.horizontalSizeClass == .regular && traitCollection.verticalSizeClass == .regular {
            return .all
        }
        let activeBounds = view.window?.windowScene?.coordinateSpace.bounds ?? view.bounds
        if min(activeBounds.width, activeBounds.height) >= 600 {
            return .all
        }
        return .allButUpsideDown
    }
}

final class HostLaunchSplashView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .systemBackground
        autoresizingMask = [.flexibleWidth, .flexibleHeight]

        let container = UIView()
        container.translatesAutoresizingMaskIntoConstraints = false
        addSubview(container)

        let logoImageView = UIImageView()
        logoImageView.translatesAutoresizingMaskIntoConstraints = false
        logoImageView.contentMode = .scaleAspectFit
        logoImageView.image = UIImage(named: "AppLogo") ?? UIImage(systemName: "app.fill")
        container.addSubview(logoImageView)

        let titleLabel = UILabel()
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.text = "Gnoix"
        titleLabel.font = .systemFont(ofSize: 24, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.textAlignment = .center
        container.addSubview(titleLabel)

        let subtitleLabel = UILabel()
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.text = "智能沙盒 · 影音 · 多任务"
        subtitleLabel.font = .systemFont(ofSize: 13, weight: .regular)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.textAlignment = .center
        container.addSubview(subtitleLabel)

        let bottomLabel = UILabel()
        bottomLabel.translatesAutoresizingMaskIntoConstraints = false
        bottomLabel.text = "Powered by Gnoix Engine"
        bottomLabel.font = .systemFont(ofSize: 12, weight: .medium)
        bottomLabel.textColor = .tertiaryLabel
        bottomLabel.textAlignment = .center
        addSubview(bottomLabel)

        NSLayoutConstraint.activate([
            logoImageView.topAnchor.constraint(equalTo: container.topAnchor),
            logoImageView.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            logoImageView.widthAnchor.constraint(equalToConstant: 84),
            logoImageView.heightAnchor.constraint(equalToConstant: 84),

            titleLabel.topAnchor.constraint(equalTo: logoImageView.bottomAnchor, constant: 16),
            titleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            titleLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            subtitleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            subtitleLabel.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            container.centerXAnchor.constraint(equalTo: centerXAnchor),
            container.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -27),
            container.widthAnchor.constraint(equalToConstant: 240),

            bottomLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            bottomLabel.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -34),
            bottomLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            bottomLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

final class GuestLaunchOverlayViewController: UIViewController {
    private let appName: String
    private let iconImage: UIImage?

    init(appName: String, iconImage: UIImage?) {
        self.appName = appName
        self.iconImage = iconImage
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        let iconContainer = UIView()
        iconContainer.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.layer.shadowColor = UIColor.black.cgColor
        iconContainer.layer.shadowOpacity = 0.15
        iconContainer.layer.shadowOffset = CGSize(width: 0, height: 6)
        iconContainer.layer.shadowRadius = 14

        let iconImageView = UIImageView()
        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        iconImageView.layer.cornerRadius = 18
        iconImageView.layer.cornerCurve = .continuous
        iconImageView.clipsToBounds = true
        iconImageView.contentMode = .scaleAspectFill

        if let icon = iconImage {
            iconImageView.image = icon
        } else {
            iconImageView.image = UIImage(systemName: "app.fill")
            iconImageView.tintColor = .systemBlue
        }
        iconContainer.addSubview(iconImageView)

        NSLayoutConstraint.activate([
            iconImageView.leadingAnchor.constraint(equalTo: iconContainer.leadingAnchor),
            iconImageView.trailingAnchor.constraint(equalTo: iconContainer.trailingAnchor),
            iconImageView.topAnchor.constraint(equalTo: iconContainer.topAnchor),
            iconImageView.bottomAnchor.constraint(equalTo: iconContainer.bottomAnchor),
            iconContainer.widthAnchor.constraint(equalToConstant: 76),
            iconContainer.heightAnchor.constraint(equalToConstant: 76)
        ])

        stack.addArrangedSubview(iconContainer)

        let titleLabel = UILabel()
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.text = appName
        titleLabel.font = .systemFont(ofSize: 18, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.textAlignment = .center
        stack.addArrangedSubview(titleLabel)

        let indicator = UIActivityIndicatorView(style: .medium)
        indicator.translatesAutoresizingMaskIntoConstraints = false
        indicator.startAnimating()
        indicator.hidesWhenStopped = true
        stack.addArrangedSubview(indicator)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -24)
        ])
    }

    override var prefersStatusBarHidden: Bool {
        return false
    }
}

@objc(GnoixSceneDelegate)
class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var launchOverlayWindow: UIWindow?
    private var windowObservers: [NSObjectProtocol] = []
    private var hasInstalledHostInterface = false
    private var guestSceneDelegate: (NSObject & UISceneDelegate)?
    private var hasActivatedGuestLifecycle = false

    deinit {
        stopGuestWindowBindingObservers()
    }

    private func stopGuestWindowBindingObservers() {
        guard !windowObservers.isEmpty else { return }
        let nc = NotificationCenter.default
        for obs in windowObservers {
            nc.removeObserver(obs)
        }
        windowObservers.removeAll()
        NSLog("[GnoixContainer] 🛑 客态主窗口已就绪并完成绑定，已成功注销所有窗口监听观察者，避免干扰视频全屏与弹窗")
    }

    private func isIgnoredNonGuestWindow(_ window: UIWindow?) -> Bool {
        guard let window else { return true }
        if window === self.launchOverlayWindow { return true }
        let cls = NSStringFromClass(type(of: window))
        if cls.hasPrefix("_") ||
           cls.contains("RemoteKeyboard") ||
           cls.contains("TextEffect") ||
           cls.contains("SingleTask") ||
           cls.contains("OverlayWindow") ||
           window.accessibilityIdentifier == "GuestLaunchOverlayWindow" ||
           window.accessibilityIdentifier == "GnoixSingleTaskOverlayWindow" {
            return true
        }
        return false
    }

    private func logSceneState(_ phase: String, scene: UIWindowScene, requestID: String?, selected: String?) {
        let windows = scene.windows.map { window in
            let root = window.rootViewController.map { String(describing: type(of: $0)) } ?? "nil"
            return "key=\(window.isKeyWindow),hidden=\(window.isHidden),alpha=\(String(format: "%.2f", window.alpha)),frame=\(window.frame),root=\(root)"
        }.joined(separator: "; ")
        let guestWindow = (LCMachOHelper.findPrimaryGuestWindow() as? UIWindow)
            ?? ((!isIgnoredNonGuestWindow(self.window)) ? self.window : nil)
        let guestState: String
        if let guestWindow {
            let root = guestWindow.rootViewController.map { String(describing: type(of: $0)) } ?? "nil"
            guestState = "key=\(guestWindow.isKeyWindow),hidden=\(guestWindow.isHidden),alpha=\(String(format: "%.2f", guestWindow.alpha)),frame=\(guestWindow.frame),root=\(root)"
        } else {
            guestState = "nil"
        }
        GnoixWriteContainerBootLog("Scene \(phase) pid=\(getpid()) requestID=\(requestID ?? "nil") selected=\(selected ?? "nil") sceneState=\(scene.activationState.rawValue) bounds=\(scene.coordinateSpace.bounds) windows=[\(windows)] guestWindow=[\(guestState)] guestAppPath=\(LCMachOHelper.currentGuestAppPath() ?? "nil")")
    }

    private func scheduleGuestWindowBinding(to scene: UIWindowScene, requestID: String?, selected: String?) {
        // 若客态主窗口已经绑定就绪，直接返回，不再注册任何观察者和轮询
        if let currentWin = self.window, !isIgnoredNonGuestWindow(currentWin), currentWin.rootViewController != nil {
            dismissLaunchOverlayIfNeeded()
            stopGuestWindowBindingObservers()
            return
        }

        // 1. 注册原生 UIKit 窗口与应用生命周期通知：客态窗口一旦 makeKeyAndVisible / 激活，0 毫秒捕获交接
        if windowObservers.isEmpty {
            let nc = NotificationCenter.default
            let notifs: [Notification.Name] = [
                UIWindow.didBecomeVisibleNotification,
                UIWindow.didBecomeKeyNotification,
                UIApplication.didFinishLaunchingNotification
            ]
            for name in notifs {
                let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self, weak scene] _ in
                    guard let self, let scene else { return }
                    self.checkAndBindGuestWindow(to: scene, requestID: requestID, selected: selected)
                }
                windowObservers.append(obs)
            }
        }

        // 2. 细粒度轮询兜底，覆盖老架构客态应用在 didFinishLaunching 异步构建 UI 的时差
        for delay in [0.0, 0.1, 0.25, 0.5, 0.8, 1.2, 1.8, 2.5, 3.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak scene] in
                guard let self, let scene else { return }
                // 若主窗口已被成功捕获，提前终止后续轮询，避免对运行态产生干扰
                if let currentWin = self.window, !self.isIgnoredNonGuestWindow(currentWin), currentWin.rootViewController != nil {
                    self.dismissLaunchOverlayIfNeeded()
                    self.stopGuestWindowBindingObservers()
                    return
                }
                LCMachOHelper.reconcilePrimaryGuestWindowGeometry()
                self.checkAndBindGuestWindow(to: scene, requestID: requestID, selected: selected)
                self.logSceneState("guestWindowBind+\(Int(delay * 1000))ms", scene: scene, requestID: requestID, selected: selected)
            }
        }

        // 3. 最大 1.5 秒安全超时兜底：无论客态发生何种延迟，强制平滑撤除启动过渡遮罩，彻底杜绝黑屏死锁
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.dismissLaunchOverlayIfNeeded()
            if let win = self.window, !self.isIgnoredNonGuestWindow(win) {
                self.stopGuestWindowBindingObservers()
            }
        }
    }

    private func reconcileGuestWindowGeometry(window: UIWindow, in scene: UIWindowScene) {
        // 对齐官方 LiveContainer 与 UIKit 原生规范：
        // 只要客态 UIWindow 正确绑定到当前 UIWindowScene，UIKit 会自动处理横竖屏旋转动画、
        // SafeArea、以及 iPhone Duo 折叠/展开时的尺寸自适应。
        // 严禁手动覆盖 window.bounds 或 rootViewController.view.bounds（改 bounds 不改 center 会导致整个界面偏移错乱，
        // 且会与 UIKit 的旋转过渡动画冲突）。
        if window.windowScene !== scene {
            window.windowScene = scene
        }
        if window.frame.isEmpty {
            let sceneBounds = scene.coordinateSpace.bounds
            if sceneBounds.width > 10 && sceneBounds.height > 10 {
                window.frame = sceneBounds
            }
        }
    }

    private func activateGuestAppDelegateLifecycleIfNeeded(appDelegate: UIApplicationDelegate) {
        // 当系统存在 SceneDelegate 时，UIKit 会自动压制对老架构客态 UIApplicationDelegate 的生命周期分发。
        // 这里仅在首次冷启动就绪时向客态 AppDelegate 主动推送活跃状态，彻底杜绝高频重复广播导致客态重复弹窗！
        guard !hasActivatedGuestLifecycle else { return }
        hasActivatedGuestLifecycle = true
        NSLog("[GnoixContainer] 🚀 首次为老架构客态分发 applicationDidBecomeActive 生命周期通知")
        if appDelegate.responds(to: #selector(UIApplicationDelegate.applicationDidBecomeActive(_:))) {
            appDelegate.applicationDidBecomeActive?(UIApplication.shared)
        }
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: UIApplication.shared)
    }

    private func checkAndBindGuestWindow(to scene: UIWindowScene, requestID: String?, selected: String?) {
        LCMachOHelper.bindAllDanglingWindows(toScene: scene)
        
        // 1. 优先捕获客态原生 UISceneDelegate 所持有的主 UIWindow (如 YouTube 等)
        if let guestDel = self.guestSceneDelegate,
           let guestWin = (guestDel as AnyObject).value(forKey: "window") as? UIWindow,
           !isIgnoredNonGuestWindow(guestWin) {
            if guestWin.windowScene !== scene {
                guestWin.windowScene = scene
            }
            guestWin.isHidden = false
            guestWin.alpha = 1.0
            if self.window !== guestWin {
                self.window = guestWin
                guestWin.makeKeyAndVisible()
            }
            reconcileGuestWindowGeometry(window: guestWin, in: scene)
            dismissLaunchOverlayIfNeeded()
            stopGuestWindowBindingObservers()
            return
        }

        // 2. 优先检查客态 AppDelegate 所持有的主 UIWindow (Flutter / AniCh / 企业微信等老架构应用的核心)
        if let appDelegate = UIApplication.shared.delegate,
           let appDelWin = (appDelegate as AnyObject).value(forKey: "window") as? UIWindow,
           !isIgnoredNonGuestWindow(appDelWin) {
            if appDelWin.windowScene !== scene {
                appDelWin.windowScene = scene
            }
            appDelWin.isHidden = false
            appDelWin.alpha = 1.0
            if self.window !== appDelWin {
                self.window = appDelWin
                appDelWin.makeKeyAndVisible()
            }
            reconcileGuestWindowGeometry(window: appDelWin, in: scene)
            activateGuestAppDelegateLifecycleIfNeeded(appDelegate: appDelegate)
            dismissLaunchOverlayIfNeeded()
            stopGuestWindowBindingObservers()
            return
        }

        // 3. 扫描客态全局创建的主窗口 (如其他客态扩展组件等)
        if let bestWindow = LCMachOHelper.findPrimaryGuestWindow() as? UIWindow,
           !isIgnoredNonGuestWindow(bestWindow) {
            if bestWindow.windowScene !== scene {
                bestWindow.windowScene = scene
            }
            bestWindow.isHidden = false
            bestWindow.alpha = 1.0
            if self.window !== bestWindow {
                self.window = bestWindow
                bestWindow.makeKeyAndVisible()
            }
            reconcileGuestWindowGeometry(window: bestWindow, in: scene)
            if let appDelegate = UIApplication.shared.delegate {
                activateGuestAppDelegateLifecycleIfNeeded(appDelegate: appDelegate)
            }
            dismissLaunchOverlayIfNeeded()
            stopGuestWindowBindingObservers()
            return
        }

        // 4. 老架构客态兼容：当客态无 SceneManifest 且未显式创建 window 时，
        // 由于宿主开启了 UIApplicationSceneManifest，UIKit 会静默忽略客态 Info.plist 的 UIMainStoryboardFile / NSMainNibFile。
        // 此处主动解析客态 Main Storyboard / Nib / FlutterViewController 并挂载主窗口，彻底根治 Flutter (AniCh) 等黑屏！
        if self.guestSceneDelegate == nil, (self.window == nil || isIgnoredNonGuestWindow(self.window)) {
            if let hydratedWindow = hydrateGuestWindowFromStoryboardOrNib(for: scene, guestAppPath: LCMachOHelper.currentGuestAppPath(), selected: selected) {
                if self.window !== hydratedWindow {
                    self.window = hydratedWindow
                    hydratedWindow.makeKeyAndVisible()
                }
                reconcileGuestWindowGeometry(window: hydratedWindow, in: scene)
                if let appDelegate = UIApplication.shared.delegate {
                    activateGuestAppDelegateLifecycleIfNeeded(appDelegate: appDelegate)
                }
                dismissLaunchOverlayIfNeeded()
                stopGuestWindowBindingObservers()
                return
            }
        }
    }

    private func hydrateGuestWindowFromStoryboardOrNib(for scene: UIWindowScene, guestAppPath: String?, selected: String?) -> UIWindow? {
        var appPath = guestAppPath
        if appPath == nil || appPath?.isEmpty == true {
            if let sel = selected, !sel.isEmpty {
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let candidate = docs.appendingPathComponent("Applications").appendingPathComponent(sel).path
                if FileManager.default.fileExists(atPath: candidate) {
                    appPath = candidate
                }
            }
        }
        guard let path = appPath, FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        
        let bundleURL = URL(fileURLWithPath: path)
        let guestBundle = Bundle(url: bundleURL) ?? Bundle.main
        let infoPlistURL = bundleURL.appendingPathComponent("Info.plist")
        let plistData = try? Data(contentsOf: infoPlistURL)
        let plist = (plistData != nil) ? ((try? PropertyListSerialization.propertyList(from: plistData!, options: [], format: nil)) as? [String: Any]) : nil
        
        // 1. 尝试从客态 Info.plist 中获取主 Storyboard 名称
        var storyboardName: String? = nil
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        if isPad {
            storyboardName = (plist?["UIMainStoryboardFile~ipad"] as? String)
                ?? (plist?["NSMainStoryboardFile~ipad"] as? String)
        }
        if storyboardName == nil {
            storyboardName = (plist?["UIMainStoryboardFile~iphone"] as? String)
                ?? (plist?["NSMainStoryboardFile~iphone"] as? String)
                ?? (plist?["UIMainStoryboardFile"] as? String)
                ?? (plist?["NSMainStoryboardFile"] as? String)
        }
        
        // 兜底：若 Info.plist 未显式配置但 Bundle 内部存在 Main.storyboardc
        if storyboardName == nil {
            if guestBundle.path(forResource: "Main", ofType: "storyboardc") != nil ||
               FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent("Main.storyboardc").path) ||
               FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent("Base.lproj/Main.storyboardc").path) {
                storyboardName = "Main"
            }
        }
        
        var initialVC: UIViewController? = nil
        if let sbName = storyboardName {
            let candidates: [Bundle] = [guestBundle, Bundle.main]
            for b in candidates {
                let hasSb = b.path(forResource: sbName, ofType: "storyboardc") != nil ||
                    FileManager.default.fileExists(atPath: b.bundleURL.appendingPathComponent("\(sbName).storyboardc").path) ||
                    FileManager.default.fileExists(atPath: b.bundleURL.appendingPathComponent("Base.lproj/\(sbName).storyboardc").path)
                if hasSb {
                    let sb = UIStoryboard(name: sbName, bundle: b)
                    initialVC = sb.instantiateInitialViewController()
                    if initialVC != nil {
                        GnoixWriteContainerBootLog("🎨 成功从客态 Storyboard [\(sbName)] 实例化初始视图控制器: \(type(of: initialVC!))")
                        break
                    }
                }
            }
        }
        
        // 2. 若无 Storyboard，尝试从客态主 Nib 加载
        if initialVC == nil {
            var nibName: String? = nil
            if isPad {
                nibName = plist?["NSMainNibFile~ipad"] as? String
            }
            if nibName == nil {
                nibName = (plist?["NSMainNibFile~iphone"] as? String) ?? (plist?["NSMainNibFile"] as? String)
            }
            if let nbName = nibName {
                let candidates: [Bundle] = [guestBundle, Bundle.main]
                for b in candidates {
                    let hasNib = b.path(forResource: nbName, ofType: "nib") != nil ||
                        b.path(forResource: nbName, ofType: "nib-2") != nil ||
                        FileManager.default.fileExists(atPath: b.bundleURL.appendingPathComponent("\(nbName).nib").path)
                    if hasNib {
                        let nib = UINib(nibName: nbName, bundle: b)
                        let topObjects = nib.instantiate(withOwner: UIApplication.shared.delegate, options: nil)
                        for obj in topObjects {
                            if let win = obj as? UIWindow {
                                win.windowScene = scene
                                win.isHidden = false
                                win.alpha = 1.0
                                if let appDel = UIApplication.shared.delegate {
                                    if appDel.responds(to: NSSelectorFromString("setWindow:")) {
                                        (appDel as AnyObject).perform(NSSelectorFromString("setWindow:"), with: win)
                                    } else {
                                        (appDel as AnyObject).setValue(win, forKey: "window")
                                    }
                                }
                                GnoixWriteContainerBootLog("🎨 成功从客态 Nib [\(nbName)] 还原主窗口: \(win)")
                                return win
                            } else if let vc = obj as? UIViewController, initialVC == nil {
                                initialVC = vc
                            }
                        }
                        if initialVC != nil { break }
                    }
                }
            }
        }
        
        // 3. 终极 Flutter 兜底：若为 Flutter 客态应用（如 AniCh）且上述方式未构建出控制器
        if initialVC == nil {
            if let appDel = UIApplication.shared.delegate {
                if appDel.responds(to: Selector(("rootFlutterViewController"))) {
                    if let flutterVC = (appDel as AnyObject).perform(Selector(("rootFlutterViewController")))?.takeUnretainedValue() as? UIViewController {
                        initialVC = flutterVC
                        GnoixWriteContainerBootLog("🎯 成功从客态 AppDelegate 获取 rootFlutterViewController: \(type(of: flutterVC))")
                    }
                }
            }
            if initialVC == nil, let flutterCls = NSClassFromString("FlutterViewController") as? UIViewController.Type {
                initialVC = flutterCls.init()
                GnoixWriteContainerBootLog("🎯 成功通过 FlutterViewController 类反射直接创建客态渲染控制器")
            }
        }
        
        guard let rootVC = initialVC else {
            return nil
        }
        
        let newWindow = UIWindow(windowScene: scene)
        newWindow.frame = scene.coordinateSpace.bounds
        newWindow.rootViewController = rootVC
        newWindow.isHidden = false
        newWindow.alpha = 1.0
        
        if let appDel = UIApplication.shared.delegate {
            if appDel.responds(to: NSSelectorFromString("setWindow:")) {
                (appDel as AnyObject).perform(NSSelectorFromString("setWindow:"), with: newWindow)
            } else {
                (appDel as AnyObject).setValue(newWindow, forKey: "window")
            }
        }
        GnoixWriteContainerBootLog("🪟 成功为老架构客态应用创建并绑定主窗口: \(newWindow), rootVC=\(type(of: rootVC))")
        return newWindow
    }

    private func showGuestLaunchOverlay(on scene: UIWindowScene, guestAppPath: String?, selected: String?) {
        let (appName, iconImage) = resolveGuestDisplayInfo(guestAppPath: guestAppPath, selected: selected)
        let overlay = UIWindow(windowScene: scene)
        overlay.accessibilityIdentifier = "GuestLaunchOverlayWindow"
        let currentTheme = ThemeManager.shared.getCurrentTheme()
        switch currentTheme {
        case .light:
            overlay.overrideUserInterfaceStyle = .light
        case .dark:
            overlay.overrideUserInterfaceStyle = .dark
        case .system:
            overlay.overrideUserInterfaceStyle = .unspecified
        }
        // 降低 windowLevel，不再以 999 压制客态层级，保持在普通窗口上方作为平滑过渡
        overlay.windowLevel = UIWindow.Level(1.0)
        overlay.rootViewController = GuestLaunchOverlayViewController(appName: appName, iconImage: iconImage)
        overlay.isHidden = false
        self.launchOverlayWindow = overlay
    }

    private func dismissLaunchOverlayIfNeeded() {
        guard let overlay = self.launchOverlayWindow else { return }
        self.launchOverlayWindow = nil
        overlay.isHidden = true
        overlay.rootViewController = nil
        
        // 客态窗口已成功渲染，清理启动进行中标记，避免后续冷启动被 CrashGuard 误判
        let docs = LCMachOHelper.realHostDocumentsDirectory()
        if !docs.isEmpty {
            let flagPath = (docs as NSString).appendingPathComponent("container_launch_in_progress.flag")
            try? FileManager.default.removeItem(atPath: flagPath)
        }
    }

    private func resolveGuestSceneDelegateClass(guestAppPath: String?, selected: String?) -> AnyClass? {
        if let className = LCMachOHelper.currentGuestSceneDelegateClassName(), !className.isEmpty {
            if let cls = NSClassFromString(className) {
                return cls
            }
        }
        var appPath = guestAppPath
        if appPath == nil || appPath?.isEmpty == true {
            if let sel = selected, !sel.isEmpty {
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let candidate = docs.appendingPathComponent("Applications").appendingPathComponent(sel).path
                if FileManager.default.fileExists(atPath: candidate) {
                    appPath = candidate
                }
            }
        }
        guard let path = appPath, FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        let bundleURL = URL(fileURLWithPath: path)
        let infoPlistURL = bundleURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: infoPlistURL),
              let plist = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
              let sceneManifest = plist["UIApplicationSceneManifest"] as? [String: Any],
              let sceneConfigs = sceneManifest["UISceneConfigurations"] as? [String: Any],
              let appConfigs = sceneConfigs["UIWindowSceneSessionRoleApplication"] as? [[String: Any]] else {
            return nil
        }
        for item in appConfigs {
            if let className = item["UISceneDelegateClassName"] as? String, !className.isEmpty {
                if let cls = NSClassFromString(className) {
                    return cls
                }
            }
        }
        return nil
    }

    private func resolveGuestDisplayInfo(guestAppPath: String?, selected: String?) -> (name: String, icon: UIImage?) {
        var appPath = guestAppPath
        if appPath == nil || appPath?.isEmpty == true {
            if let sel = selected, !sel.isEmpty {
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let candidate = docs.appendingPathComponent("Applications").appendingPathComponent(sel).path
                if FileManager.default.fileExists(atPath: candidate) {
                    appPath = candidate
                }
            }
        }
        guard let path = appPath, FileManager.default.fileExists(atPath: path) else {
            return (selected ?? "应用", nil)
        }
        let bundleURL = URL(fileURLWithPath: path)
        let infoPlistURL = bundleURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: infoPlistURL),
              let plist = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] else {
            return (bundleURL.deletingPathExtension().lastPathComponent, nil)
        }
        let name = (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
            ?? bundleURL.deletingPathExtension().lastPathComponent

        let icon = LCMachOHelper.extractAppIcon(forBundleURL: bundleURL)
        return (name, icon)
    }
    
    private static var hasScheduledQuickActionsUpdate = false
    
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = (scene as? UIWindowScene) else { return }

        // 对齐 LiveContainer 原生多窗口：独立系统 UIWindowScene 直接挂载或自动恢复目标多任务客态会话
        let activity = connectionOptions.userActivities.first(where: { $0.activityType == GnoixMultitaskManager.nativeWindowActivityType })
            ?? session.stateRestorationActivity
        let isExplicitNativeActivity = (activity?.activityType == GnoixMultitaskManager.nativeWindowActivityType)
        let activitySessionID = isExplicitNativeActivity ? (activity?.userInfo?["sessionID"] as? String) : nil
        let activityBundleID = isExplicitNativeActivity ? (activity?.userInfo?["bundleId"] as? String) : nil
        let hasPersistedRecord = GnoixMultitaskManager.shared.persistedNativeSceneRecord(for: session.persistentIdentifier) != nil
        let hasMemoryMapping = GnoixMultitaskManager.shared.sessionID(forPersistentSceneIdentifier: session.persistentIdentifier) != nil

        if isExplicitNativeActivity || hasPersistedRecord || hasMemoryMapping {
            if let nativeWin = GnoixMultitaskManager.shared.restoreOrAttachSessionToNativeScene(
                sessionID: activitySessionID,
                bundleId: activityBundleID,
                persistentSceneIdentifier: session.persistentIdentifier,
                windowScene: windowScene
            ) {
                self.window = nativeWin
                return
            }
            // 若对应应用已被卸载且存在其它宿主窗口，直接回收失效卡片
            if UIApplication.shared.connectedScenes.count > 1 {
                UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { _ in }
                return
            }
        }
        
        // 核心支持：从桌面长按 Gnoix 图标启动（冷启动快捷项）
        var deferredHostShortcutItem: UIApplicationShortcutItem? = nil
        if let shortcutItem = connectionOptions.shortcutItem {
            if ContainerShortcutManager.shared.requiresHostInterface(shortcutItem) {
                // 「一键续签」等需要宿主窗口的快捷项，必须先完成 installHostInterface 建窗，再触发动作，杜绝冷启动黑屏
                deferredHostShortcutItem = shortcutItem
            } else if ContainerShortcutManager.shared.handleShortcutItem(shortcutItem) {
                // 已触发经典单开直达启动交接，直接返回，避免构建宿主复杂界面层级，实现 0 闪烁
                return
            }
        }
        
        let defaults = UserDefaults.standard
        let selected = defaults.string(forKey: UDKey.Container.selected)
        let requestID = defaults.string(forKey: UDKey.Container.launchRequestID)
        let isContainerMode = LCMachOHelper.isContainerGuestRunning() || (selected != nil && selected != "ui" && !(selected?.isEmpty ?? true))
        print("[GnoixContainer] Scene connected pid=\(getpid()) requestID=\(requestID ?? "nil") selected=\(selected ?? "nil") isContainerMode=\(isContainerMode)")
        GnoixWriteContainerBootLog("Scene connected pid=\(getpid()) requestID=\(requestID ?? "nil") selected=\(selected ?? "nil") isContainerMode=\(isContainerMode)")
        
        // 仅为尚未关联 Scene 的 guest window 提供活动 Scene。
        LCMachOHelper.setActiveWindowScene(windowScene)
        
        if isContainerMode {
            let skipLaunchOverlay = defaults.bool(forKey: "GnoixSkipGuestLaunchOverlay")
            if skipLaunchOverlay {
                defaults.removeObject(forKey: "GnoixSkipGuestLaunchOverlay")
                defaults.synchronize()
            }
            ContainerShortcutManager.shared.switchToGuestQuickAction()
            if !skipLaunchOverlay {
                print("[GnoixContainer] 容器模式连接 Scene，立即呈现原生启动过渡遮罩并等待 guest 完成首帧绘制")
                showGuestLaunchOverlay(on: windowScene, guestAppPath: LCMachOHelper.currentGuestAppPath(), selected: selected)
            } else {
                print("[GnoixContainer] 单任务侧边栏快捷切换直达客态，跳过启动屏过渡遮罩")
            }
            
            // 核心对齐：检测纯横屏游戏 (如 Unity 游戏等)，一启动立即将宿主场景转为横屏，消除老引擎以竖屏尺寸初始化造成的画面变扁/错位
            let effectiveAppPath = LCMachOHelper.currentGuestAppPath() ?? resolveGuestAppPath(selected: selected)
            if let effectiveAppPath,
               let infoDict = NSDictionary(contentsOfFile: (effectiveAppPath as NSString).appendingPathComponent("Info.plist")),
               let supportedOrientations = infoDict["UISupportedInterfaceOrientations"] as? [String] {
                let hasPortrait = supportedOrientations.contains("UIInterfaceOrientationPortrait") || supportedOrientations.contains("UIInterfaceOrientationPortraitUpsideDown")
                let hasLandscape = supportedOrientations.contains("UIInterfaceOrientationLandscapeLeft") || supportedOrientations.contains("UIInterfaceOrientationLandscapeRight")
                if hasLandscape && !hasPortrait {
                    if #available(iOS 16.0, *) {
                        let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: .landscape)
                        windowScene.requestGeometryUpdate(prefs) { _ in }
                    }
                }
            }
            
            // 核心对齐：为现代基于 UISceneDelegate 的客态（如 YouTube）动态实例化并建立事件桥接
            if self.guestSceneDelegate == nil {
                if let guestClass = resolveGuestSceneDelegateClass(guestAppPath: LCMachOHelper.currentGuestAppPath(), selected: selected) as? (NSObject & UISceneDelegate).Type {
                    let guestDel = guestClass.init()
                    self.guestSceneDelegate = guestDel
                    print("[GnoixContainer] 🎯 成功实例化客态原生 UISceneDelegate: \(guestClass)")
                    GnoixWriteContainerBootLog("🎯 成功实例化客态原生 UISceneDelegate: \(guestClass)")
                }
            }
            
            // 立即唤醒客态 SceneDelegate 构建其原生窗口层级
            if let guestDel = self.guestSceneDelegate {
                guestDel.scene?(scene, willConnectTo: session, options: connectionOptions)
                if let guestWin = (guestDel as AnyObject).value(forKey: "window") as? UIWindow {
                    self.window = guestWin
                    guestWin.makeKeyAndVisible()
                    dismissLaunchOverlayIfNeeded()
                    stopGuestWindowBindingObservers()
                }
            } else if let appDel = UIApplication.shared.delegate {
                // 核心对齐：为老架构客态应用补齐 UIApplicationDelegate 启动前台生命周期推进；
                // 绝不在 willConnectTo 阶段抢跑水合 Storyboard/Flutter 窗口，严格让客态 didFinishLaunching 先行完成。
                if appDel.responds(to: #selector(UIApplicationDelegate.applicationWillEnterForeground(_:))) {
                    appDel.applicationWillEnterForeground?(UIApplication.shared)
                }
                NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: UIApplication.shared)
            }
            
            LCMachOHelper.bindAllDanglingWindows(toScene: windowScene)
            scheduleGuestWindowBinding(to: windowScene, requestID: requestID, selected: selected)
            if let bestWindow = LCMachOHelper.findPrimaryGuestWindow() as? UIWindow, !isIgnoredNonGuestWindow(bestWindow) {
                self.window = bestWindow
                dismissLaunchOverlayIfNeeded()
                stopGuestWindowBindingObservers()
            }
            logSceneState("connected/container", scene: windowScene, requestID: requestID, selected: selected)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak windowScene] in
                guard let self, let windowScene else { return }
                self.logSceneState("settled/container", scene: windowScene, requestID: requestID, selected: selected)
            }

            // 启动屏兜底：若超时仍未绑定到客态窗口，仅做安全凭据维护与遮罩撤除，绝不强行杀死正在运行的客态进程！
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self, weak windowScene] in
                guard let self, let windowScene else { return }
                self.dismissLaunchOverlayIfNeeded()
                let guestBound = self.window != nil
                    && !self.isIgnoredNonGuestWindow(self.window)
                if guestBound { return }
                NSLog("[GnoixContainer] ⚠️ 容器模式 6 秒兜底检查完毕，保持客态沙盒进程持续运行")
                GnoixWriteContainerBootLog("⚠️ 容器模式 6 秒兜底检查完毕，保持客态沙盒进程持续运行")
                let defaults = UserDefaults.standard
                defaults.removeObject(forKey: UDKey.Container.selected)
                defaults.removeObject(forKey: UDKey.Container.selectedContainer)
                defaults.removeObject(forKey: UDKey.Container.lastLaunchDataUUID)
                defaults.removeObject(forKey: UDKey.Container.launchRequestID)
                defaults.removeObject(forKey: UDKey.Container.launchRequestTime)
                defaults.synchronize()
                
                // 再次尝试绑定可能慢启动的客态窗口
                self.checkAndBindGuestWindow(to: windowScene, requestID: requestID, selected: selected)
                
                // 关键防御：客态进程正在运行时，绝不退出(exit)进程，也绝不在其上构建宿主 UI
                if !LCMachOHelper.isContainerGuestRunning() {
                    self.installHostInterface(on: windowScene)
                }
            }
            return
        }
        
        installHostInterface(on: windowScene, launchURL: connectionOptions.urlContexts.first?.url)
        if let shortcutItem = deferredHostShortcutItem {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                _ = ContainerShortcutManager.shared.handleShortcutItem(shortcutItem)
            }
        }
    }
    
    private func installHostInterface(on windowScene: UIWindowScene, launchURL: URL? = nil) {
        guard !hasInstalledHostInterface else { return }
        hasInstalledHostInterface = true
        GnoixWriteContainerBootLog("Scene installHostInterface: 开始构建宿主 UI")
        let window = UIWindow(windowScene: windowScene)
        
        let initialTheme = ThemeManager.shared.getCurrentTheme()
        switch initialTheme {
        case .light:
            window.overrideUserInterfaceStyle = .light
            window.backgroundColor = .systemBackground
        case .dark:
            window.overrideUserInterfaceStyle = .dark
            window.backgroundColor = .black
        case .system:
            window.overrideUserInterfaceStyle = .unspecified
            window.backgroundColor = .systemBackground
        }
        
        // 模块装配必须早于视图构建：确保环境对象与 Tab 在首帧就绪
        // 先加载运行时插件：同名插件优先于内置实现（内置注册器会检测并让位）
        ModulePluginLoader.shared.loadAll()

        GnoixRouterAccess.router = ShellModuleRouter.shared
        GnoixPlayerSurfaceRegistry.provider = WebPlayerSurfaceProvider.shared
        GnoixModuleBootstrap.registrars = BuiltinModules.registrars
        GnoixModuleBootstrap.registerBuiltInModules(routing: ShellModuleRouter.shared)

        // 启动自检：把装配结果写进系统日志，便于真机排障（宿主不假设任何固定插件）
        #if DEBUG
        ModuleSelfCheck.run(expecting: [])
        #endif

        // 由模块自行提供需要注入 SwiftUI 环境的对象（外壳不 import 模块类型）
        // 通过 AnyView 抹平链式 modifier 导致的类型变化
        var rootView: AnyView = AnyView(
            ContentView()
                .environmentObject(ThemeManager.shared)
                .environmentObject(UserPreferencesManager.shared)
        )
        for entry in ModuleRegistry.shared.aggregatedEnvironmentObjects() {
            rootView = AnyView(rootView.environmentObject(entry.object))
        }
        
        let hosting = GnoixHostingController(rootView: rootView)
        hosting.view.backgroundColor = (initialTheme == .dark) ? .black : .systemBackground
        window.rootViewController = hosting
        self.window = window
        window.makeKeyAndVisible()
        GlobalSwipeBackManager.shared.install(on: window)
        GnoixWriteContainerBootLog("Scene installHostInterface: 宿主窗口已显示")
        // 首帧显示后立即后台异步预热需要重签的常规外部插件（避免证书轮换后冷启动冻结 UI）
        ModulePluginLoader.shared.preloadEagerDeferredPluginsInBackground()
        // 宿主 UI 就绪后立即准备侧边栏插件，避免首个多任务会话才加载时与场景握手抢时序
        GnoixSwitcherPluginManager.shared.loadHostSwitcherPluginIfNeeded()
        // 延迟插件（如影核 TvboxRuntimePlugin）改为按需加载：
        // 进入影幕/相关设置时再加载，避免每次冷启动都拉起 HotSpot JVM Worker 抢占 CPU/内存，
        // 拖慢容器应用和其余宿主动画（见 #48 / #44）。
        
        // 关键性能优化：将桌面快捷菜单更新和重量级沙盒扫描移至异步后台执行，绝不阻塞主线程首帧渲染！
        if !Self.hasScheduledQuickActionsUpdate {
            Self.hasScheduledQuickActionsUpdate = true
            DispatchQueue.global(qos: .utility).async {
                let apps = GnoixContainerManager.shared.installedApps
                DispatchQueue.main.async {
                    ContainerShortcutManager.shared.updateQuickActions(apps: apps)
                }
            }
        }
        
        // 处理冷启动时的 URL Scheme 或外部「用 Gnoix 打开」的文件 (支持 .gnoixplugin / .ipa / .mobiledevicepairing / .p12 / .mobileprovision)
        if let url = launchURL {
            if url.host != "livecontainer-relaunch" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    if url.isFileURL {
                        if url.pathExtension.lowercased() == "gnoixplugin" {
                            self?.handleExternalPluginFile(url: url)
                        } else {
                            AutoSignManager.shared.handleExternalOpenFile(url: url)
                        }
                    } else if !GnoixContainerManager.shared.handleLaunchURL(url) &&
                              !GnoixContainerManager.shared.routeGuestURL(url) {
                        AutoSignManager.shared.handleURLScheme(url: url)
                    }
                }
            }
        }
    }
    
    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let url = URLContexts.first?.url else { return }
        if url.host == "livecontainer-relaunch" {
            print("[GnoixContainer] 收到 livecontainer-relaunch 唤醒信号")
            return
        }
        // 分享扩展「用 Gnoix 打开」及小组件深链必须由宿主处理，不能转发给正在运行的客态应用
        if url.scheme?.lowercased() == "gnoix",
           let host = url.host?.lowercased(),
           host == "open-in-gnoix" || host == "widget" {
            AutoSignManager.shared.handleURLScheme(url: url)
            return
        }
        // 桌面快捷方式 / WebClip 的宿主级启动指令必须由 Gnoix 处理。
        // 若当前有沙盒应用在运行，原逻辑会把所有 URL 先转交给客态，
        // 导致「从桌面切到另一个沙盒应用」毫无反应。
        if GnoixContainerManager.isHostOnlyURL(url), GnoixContainerManager.shared.handleLaunchURL(url) {
            return
        }
        if let guestDel = guestSceneDelegate, guestDel.responds(to: #selector(UISceneDelegate.scene(_:openURLContexts:))) {
            guestDel.scene?(scene, openURLContexts: URLContexts)
            return
        }
        if url.isFileURL {
            if url.pathExtension.lowercased() == "gnoixplugin" {
                handleExternalPluginFile(url: url)
            } else {
                AutoSignManager.shared.handleExternalOpenFile(url: url)
            }
            return
        }
        if GnoixContainerManager.shared.handleLaunchURL(url) {
            return
        }
        if GnoixContainerManager.shared.routeGuestURL(url) {
            return
        }
        AutoSignManager.shared.handleURLScheme(url: url)
    }

    /// 系统级「用 Gnoix 打开 .gnoixplugin」一键导入处理
    @MainActor
    private func handleExternalPluginFile(url: URL) {
        let fm = FileManager.default
        let stageSubdir = "IncomingPlugin-\(UUID().uuidString)"
        let stageDir = fm.temporaryDirectory.appendingPathComponent(stageSubdir, isDirectory: true)
        let stagedURL: URL
        do {
            stagedURL = try DocumentPickerHelper.stageFileToSandboxSafely(from: url, subdirectory: stageSubdir)
        } catch {
            try? fm.removeItem(at: stageDir)
            presentPluginAlert(title: "无法读取插件文件", message: error.localizedDescription)
            return
        }

        let filename = url.lastPathComponent
        let alert = UIAlertController(
            title: "安装 Gnoix 插件",
            message: "是否将 Gnoix 插件「\(filename)」导入到宿主？导入后需重启 Gnoix 生效。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            try? fm.removeItem(at: stageDir)
        })
        alert.addAction(UIAlertAction(title: "安装", style: .default) { [weak self] _ in
            // 解压 + 拷贝 + ZSign 递归重签全量耗时操作放后台线程，避免大插件导入阻塞主线程
            Task { @MainActor [weak self] in
                defer { try? fm.removeItem(at: stageDir) }
                do {
                    let manifest = try await ModulePluginLoader.shared.installPluginAsync(from: stagedURL)
                    var msg = ModulePluginLoader.shared.requiresBundleEmbedToLoadPlugins
                        ? "已暂存 Gnoix 插件「\(manifest.name)」(v\(manifest.version))。\n由于当前为分发证书（无 get-task-allow），请前往「设置 → Gnoix 插件」，点击顶部的「内嵌插件并重签安装」将插件写入安装包并覆盖安装后加载。"
                        : "已安装 Gnoix 插件「\(manifest.name)」(v\(manifest.version))。\n请彻底关闭并重新打开 Gnoix 以加载该插件。"
                    if let notice = ModulePluginLoader.shared.lastInstallResignNotice,
                       !notice.isEmpty,
                       !ModulePluginLoader.shared.requiresBundleEmbedToLoadPlugins {
                        msg += "\n\n" + notice
                    }
                    self?.presentPluginAlert(
                        title: "插件导入成功",
                        message: msg
                    )
                } catch {
                    self?.presentPluginAlert(title: "插件导入失败", message: error.localizedDescription)
                }
            }
        })
        topMostPresenter()?.present(alert, animated: true)
    }

    @MainActor
    private func presentPluginAlert(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "确定", style: .default))
        topMostPresenter()?.present(alert, animated: true)
    }

    @MainActor
    private func topMostPresenter() -> UIViewController? {
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
    
    func stateRestorationActivity(for scene: UIScene) -> NSUserActivity? {
        guard let winScene = scene as? UIWindowScene else { return nil }
        return GnoixMultitaskManager.shared.stateRestorationActivity(forPersistentSceneIdentifier: winScene.session.persistentIdentifier)
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        if let winScene = scene as? UIWindowScene,
           let sessionID = GnoixMultitaskManager.shared.sessionID(forPersistentSceneIdentifier: winScene.session.persistentIdentifier) {
            GnoixMultitaskManager.shared.handleNativeSceneDidBecomeActive(for: sessionID)
            return
        }
        guestSceneDelegate?.sceneDidBecomeActive?(scene)
        if let appDel = UIApplication.shared.delegate {
            if appDel.responds(to: #selector(UIApplicationDelegate.applicationDidBecomeActive(_:))) {
                appDel.applicationDidBecomeActive?(UIApplication.shared)
            }
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: UIApplication.shared)
        }
        guard let windowScene = scene as? UIWindowScene else { return }
        LCMachOHelper.setActiveWindowScene(windowScene)
        let defaults = UserDefaults.standard
        let selected = defaults.string(forKey: UDKey.Container.selected)
        
        // 关键防御：如果当前宿主已经持有正常的主界面 (GnoixHostingController)，绝不能被误判为单开容器模式而篡改 self.window！
        let isHostUIRunning = (self.window?.rootViewController is GnoixHostingController<ContentView>)
        let isContainerMode = !isHostUIRunning && (LCMachOHelper.isContainerGuestRunning() || (selected != nil && selected != "ui" && !(selected?.isEmpty ?? true)))
        
        if !isContainerMode {
            AppDelegate.clearApplicationBadge()
            // 宿主回到前台：恢复未最小化的多任务会话运行与重绘
            GnoixMultitaskManager.shared.handleSceneDidBecomeActive()
        }
        if isContainerMode {
            LCMachOHelper.setActiveWindowScene(windowScene)
            let requestID = defaults.string(forKey: UDKey.Container.launchRequestID)
            let hasBoundGuestWindow = (self.window != nil && !isIgnoredNonGuestWindow(self.window) && self.window?.rootViewController != nil)
            if !hasBoundGuestWindow {
                scheduleGuestWindowBinding(to: windowScene, requestID: requestID, selected: selected)
                if let win = LCMachOHelper.findPrimaryGuestWindow() as? UIWindow, !isIgnoredNonGuestWindow(win) {
                    self.window = win
                    self.dismissLaunchOverlayIfNeeded()
                    self.stopGuestWindowBindingObservers()
                }
            } else if let currentWin = self.window {
                reconcileGuestWindowGeometry(window: currentWin, in: windowScene)
            }
            logSceneState("becameActive/container", scene: windowScene, requestID: requestID, selected: selected)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak windowScene] in
                guard let self, let windowScene else { return }
                self.logSceneState("activeSettled/container", scene: windowScene, requestID: requestID, selected: selected)
            }
        }
    }
    
    func sceneWillResignActive(_ scene: UIScene) {
        // 一旦离开前台（例如上滑呼出多任务切换器准备划卡），若已无其他活跃前台窗口，
        // 立刻预先武装后台静音保活，避免在划掉当前活跃卡片的瞬间宿主被系统挂起连累其余卡片！
        let hasOtherForegroundActive = UIApplication.shared.connectedScenes.contains { other in
            guard other !== scene, let ws = other as? UIWindowScene else { return false }
            return ws.activationState == .foregroundActive
        }
        if !hasOtherForegroundActive && !GnoixMultitaskManager.shared.sessions.isEmpty {
            MultitaskBackgroundKeepAlive.shared.update(for: GnoixMultitaskManager.shared.sessions, excludingScene: scene)
        }
        if let winScene = scene as? UIWindowScene,
           GnoixMultitaskManager.shared.sessionID(forPersistentSceneIdentifier: winScene.session.persistentIdentifier) != nil {
            return
        }
        guestSceneDelegate?.sceneWillResignActive?(scene)
        if let appDel = UIApplication.shared.delegate {
            if appDel.responds(to: #selector(UIApplicationDelegate.applicationWillResignActive(_:))) {
                appDel.applicationWillResignActive?(UIApplication.shared)
            }
            NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: UIApplication.shared)
        }
    }
    
    func sceneWillEnterForeground(_ scene: UIScene) {
        if let winScene = scene as? UIWindowScene,
           let sessionID = GnoixMultitaskManager.shared.sessionID(forPersistentSceneIdentifier: winScene.session.persistentIdentifier) {
            GnoixMultitaskManager.shared.handleNativeSceneDidBecomeActive(for: sessionID)
            return
        }
        guestSceneDelegate?.sceneWillEnterForeground?(scene)
        if let appDel = UIApplication.shared.delegate {
            if appDel.responds(to: #selector(UIApplicationDelegate.applicationWillEnterForeground(_:))) {
                appDel.applicationWillEnterForeground?(UIApplication.shared)
            }
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: UIApplication.shared)
        }
    }
    
    func sceneDidDisconnect(_ scene: UIScene) {
        // 重要：iOS/iPadOS 在后台内存紧张或切换卡片时也会调用 sceneDidDisconnect（并不代表用户上滑关闭了卡片）！
        // 真正的上滑划除卡片由 AppDelegate.application(_:didDiscardSceneSessions:) 精准处理并终止对应子进程；
        // 此处仅释放临时 UIWindow 引用，绝不误杀其它仍在后台保活的沙盒应用！
        if let winScene = scene as? UIWindowScene {
            GnoixMultitaskManager.shared.handleNativeSceneTemporarilyDisconnected(forPersistentSceneIdentifier: winScene.session.persistentIdentifier)
        }
        guestSceneDelegate?.sceneDidDisconnect?(scene)
    }
    
    // MARK: - 桌面 3D Touch / Haptic Touch 动态快捷菜单点击 (热启动/后台唤醒)
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem, completionHandler: @escaping (Bool) -> Void) {
        let handled = ContainerShortcutManager.shared.handleShortcutItem(shortcutItem)
        completionHandler(handled)
    }
    
    func sceneDidEnterBackground(_ scene: UIScene) {
        let isNativeGuestScene: Bool = {
            guard let winScene = scene as? UIWindowScene else { return false }
            return GnoixMultitaskManager.shared.sessionID(forPersistentSceneIdentifier: winScene.session.persistentIdentifier) != nil
        }()

        // 检查是否仍有其它处于前台活跃态的 UIWindowScene（多窗口并行时，切后台一个窗口绝不能把全进程标记为后台！）
        let hasOtherForegroundScene = UIApplication.shared.connectedScenes.contains { other in
            guard other !== scene, let ws = other as? UIWindowScene else { return false }
            return ws.activationState == .foregroundActive || ws.activationState == .foregroundInactive
        }

        if isNativeGuestScene {
            if !hasOtherForegroundScene {
                GnoixMultitaskManager.shared.handleSceneDidEnterBackground()
            }
            return
        }

        guestSceneDelegate?.sceneDidEnterBackground?(scene)
        if !hasOtherForegroundScene {
            if let appDel = UIApplication.shared.delegate {
                if appDel.responds(to: #selector(UIApplicationDelegate.applicationDidEnterBackground(_:))) {
                    appDel.applicationDidEnterBackground?(UIApplication.shared)
                }
                NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: UIApplication.shared)
            }
            // 仅当全部窗口均进入后台时，开启后台静音保活防止子进程被挂起
            GnoixMultitaskManager.shared.handleSceneDidEnterBackground()
        }
        // 进入后台时自动同步刷新桌面快捷菜单，保证用户回到桌面长按时应用列表绝对最新
        ContainerShortcutManager.shared.updateQuickActions()
    }
    
    // MARK: - 场景几何尺寸与屏幕旋转动态更新 (自适应 Unity 游戏及 iPhone Duo 折叠/展开窗口几何)
    func windowScene(_ windowScene: UIWindowScene, didUpdate previousCoordinateSpace: UICoordinateSpace, interfaceOrientation previousInterfaceOrientation: UIInterfaceOrientation, traitCollection previousTraitCollection: UITraitCollection) {
        GnoixMultitaskOverlayController.shared.handleWindowSceneDidUpdate(windowScene)
        (guestSceneDelegate as? UIWindowSceneDelegate)?.windowScene?(windowScene, didUpdate: previousCoordinateSpace, interfaceOrientation: previousInterfaceOrientation, traitCollection: previousTraitCollection)
        let isHostUIRunning = (self.window?.rootViewController is GnoixHostingController<ContentView>)
        let defaults = UserDefaults.standard
        let selected = defaults.string(forKey: UDKey.Container.selected)
        let isContainerMode = !isHostUIRunning && (LCMachOHelper.isContainerGuestRunning() || (selected != nil && selected != "ui" && !(selected?.isEmpty ?? true)))
        if isContainerMode {
            // 仅确保悬空窗口已绑定到当前 UIWindowScene，不再强行干预已挂载窗口的 frame/bounds，
            // 避免与 UIKit 旋转过渡动画打架导致画面错乱或递归布局。
            LCMachOHelper.bindAllDanglingWindows(toScene: windowScene)
        }
    }

    private func resolveGuestAppPath(selected: String?) -> String? {
        guard let sel = selected, !sel.isEmpty, sel != "ui" else { return nil }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let candidate = docs.appendingPathComponent("Applications").appendingPathComponent(sel).path
        return FileManager.default.fileExists(atPath: candidate) ? candidate : nil
    }
}

// MARK: - 全局屏幕左侧边缘右滑返回手势管理器（统一接管所有 NavigationStack / UINavigationController 与全屏模态页面）
final class GlobalSwipeBackManager: NSObject, UIGestureRecognizerDelegate {
    static let shared = GlobalSwipeBackManager()

    private static var didSwizzleNavController = false
    private weak var hostWindow: UIWindow?
    private weak var modalEdgePanGesture: UIScreenEdgePanGestureRecognizer?
    private var didTriggerDismiss = false
    /// 严格左边缘触发宽度（仅手指落在屏幕最左侧 18pt 内才允许激活返回手势，避免内容区左滑误触）
    private let maxLeftEdgeStartX: CGFloat = 18.0

    func install(on window: UIWindow) {
        guard !LCMachOHelper.isContainerGuestRunning() else { return }
        Self.installNavigationControllerSwizzleOnce()
        self.hostWindow = window

        // 避免在同一个 window 上重复挂载
        if let existing = modalEdgePanGesture, existing.view === window {
            return
        }
        let edgePan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleGlobalLeftEdgePan(_:)))
        edgePan.edges = .left
        edgePan.delegate = self
        edgePan.cancelsTouchesInView = false
        window.addGestureRecognizer(edgePan)
        self.modalEdgePanGesture = edgePan
    }

    private static func installNavigationControllerSwizzleOnce() {
        guard !didSwizzleNavController else { return }
        didSwizzleNavController = true
        let cls = UINavigationController.self
        let origSel = #selector(UINavigationController.viewDidLoad)
        let swizSel = #selector(UINavigationController.gnoix_globalSwipeBack_viewDidLoad)
        guard let origMethod = class_getInstanceMethod(cls, origSel),
              let swizMethod = class_getInstanceMethod(cls, swizSel) else { return }
        // 必须先 class_addMethod，防止 UINavigationController 未重写 viewDidLoad 时误交换父类 UIViewController.viewDidLoad
        if class_addMethod(cls, origSel, method_getImplementation(swizMethod), method_getTypeEncoding(swizMethod)) {
            class_replaceMethod(cls, swizSel, method_getImplementation(origMethod), method_getTypeEncoding(origMethod))
        } else {
            method_exchangeImplementations(origMethod, swizMethod)
        }
    }

    /// 查找当前活跃的最顶层控制器（穿透 TabBar / Navigation / Presented）
    private func topModalController(from root: UIViewController?) -> UIViewController? {
        guard var current = root else { return nil }
        var topPresented: UIViewController?
        while let presented = current.presentedViewController, !presented.isBeingDismissed {
            topPresented = presented
            current = presented
        }
        return topPresented
    }

    private func activeNavigationController(from vc: UIViewController?) -> UINavigationController? {
        guard let vc else { return nil }
        if let nav = vc as? UINavigationController {
            return nav
        }
        if let tab = vc as? UITabBarController {
            return activeNavigationController(from: tab.selectedViewController)
        }
        for child in vc.children.reversed() {
            if let nav = activeNavigationController(from: child), nav.viewControllers.count > 1 {
                return nav
            }
        }
        return nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // 在手指刚触碰屏幕时即严格校验起始 X 坐标，确保必须贴近屏幕最左边缘（<= 18pt）才触发返回，
        // 避免 iOS 26/27 较宽的默认边缘感应区或页面左侧正常滑动误触返回。
        if gestureRecognizer === modalEdgePanGesture {
            let coordView = hostWindow ?? gestureRecognizer.view
            if let coordView, touch.location(in: coordView).x > maxLeftEdgeStartX {
                return false
            }
            return true
        }
        if let nav = gestureRecognizer.view?.next as? UINavigationController,
           gestureRecognizer === nav.interactivePopGestureRecognizer {
            let coordView = nav.view.window ?? nav.view
            if let coordView, touch.location(in: coordView).x > maxLeftEdgeStartX {
                return false
            }
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // 1. 系统 UINavigationController 原生边缘右滑返回：只要栈深度 > 1 且确实从左边缘向右滑动
        if let nav = gestureRecognizer.view?.next as? UINavigationController,
           gestureRecognizer === nav.interactivePopGestureRecognizer {
            guard nav.viewControllers.count > 1 && nav.transitionCoordinator == nil else {
                return false
            }
            if let pan = gestureRecognizer as? UIPanGestureRecognizer {
                let vel = pan.velocity(in: nav.view)
                if vel.x <= 0 || vel.x < abs(vel.y) * 1.4 {
                    return false
                }
            }
            return true
        }

        // 2. 全局模态页面（如 fullScreenCover 播放详情页）左边缘右滑关闭
        guard gestureRecognizer === modalEdgePanGesture, let window = hostWindow else {
            return true
        }
        if let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let vel = pan.velocity(in: window)
            if vel.x <= 0 || vel.x < abs(vel.y) * 1.5 {
                return false
            }
        }
        // 全屏视频播放期间（横屏或 PlayerFullScreenViewController 在顶层）一律交由播放器自身手势处理，
        // 绝不能直接 dismiss PlayerFullScreenViewController，否则会跳过播放器的方向恢复导致方向乱跳！
        // 有模块声明了非竖屏诉求（如全屏播放）时，把手势让给模块自己处理
        if let moduleMask = ShellOrientationArbiter.shared.resolvedOrientation(),
           moduleMask != .portrait {
            return false
        }
        // 存在最大化多任务沙盒窗口时不拦截
        if GnoixMultitaskManager.shared.sessions.contains(where: { $0.isMaximized && !$0.isMinimized && !$0.isInPiP }) {
            return false
        }
        guard let modal = topModalController(from: window.rootViewController) else {
            return false
        }
        if modal is UIAlertController {
            return false
        }
        let modalClassName = NSStringFromClass(type(of: modal))
        if modalClassName.contains("PlayerFullScreen") || modalClassName.contains("AVFullScreen") {
            return false
        }
        // 若当前窗口处于横屏（例如播放器刚切全屏或正在旋转中），也不触发全局模态关闭
        if UIDevice.current.userInterfaceIdiom == .phone,
           let ws = window.windowScene,
           ws.interfaceOrientation.isLandscape {
            return false
        }
        // 若模态页面内部本身正处于多级 push 导航栈中，优先交给系统原生 interactivePopGestureRecognizer
        if let innerNav = activeNavigationController(from: modal), innerNav.viewControllers.count > 1 {
            return false
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === modalEdgePanGesture {
            return false
        }
        return false
    }

    @objc private func handleGlobalLeftEdgePan(_ gesture: UIScreenEdgePanGestureRecognizer) {
        guard let window = hostWindow,
              let modal = topModalController(from: window.rootViewController),
              !(modal is UIAlertController) else {
            return
        }
        let translation = gesture.translation(in: window)
        let velocity = gesture.velocity(in: window)

        switch gesture.state {
        case .began:
            didTriggerDismiss = false
        case .changed:
            let isHorizontalIntent = translation.x > abs(translation.y) * 1.5
            if !didTriggerDismiss && isHorizontalIntent && (translation.x > 85 || (velocity.x > 420 && translation.x > 40)) {
                didTriggerDismiss = true
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                modal.dismiss(animated: true)
            }
        case .ended, .cancelled, .failed:
            didTriggerDismiss = false
        default:
            break
        }
    }
}

private extension UINavigationController {
    @objc func gnoix_globalSwipeBack_viewDidLoad() {
        gnoix_globalSwipeBack_viewDidLoad()
        if !LCMachOHelper.isContainerGuestRunning() {
            interactivePopGestureRecognizer?.isEnabled = true
            interactivePopGestureRecognizer?.delegate = GlobalSwipeBackManager.shared
        }
    }
}
