import Foundation
import Combine
import UIKit
import WidgetKit
import MediaPlayer
import GnoixPluginKit

/// 宿主侧 Widget 快照发布器：
/// 监听自签/容器/插件/证书状态变化，把聚合快照写入 App Group 并刷新 Widget 时间线。
@MainActor
public final class GnoixWidgetSnapshotPublisher: ObservableObject {
    public static let shared = GnoixWidgetSnapshotPublisher()

    /// App Group 快照写入与 Widget 时间线刷新全部走串行后台队列：
    /// WidgetKit / 文件系统在后台唤醒、存储紧张或长时间退后台时可能阻塞，
    /// 留在主线程会拖慢冷启动甚至在切回前台时触发看门狗闪退。
    private static let snapshotWriteQueue = DispatchQueue(label: "cn.oily.gnoix.widget.snapshot.write", qos: .utility)

    private struct LastMusicProgressAnchor {
        let title: String
        let duration: Double
        let currentTime: Double
        let isPlaying: Bool
        let at: Date
    }

    private var started = false
    private var widgetCommandObserverRegistered = false
    private var lastMusicProgressAnchor: LastMusicProgressAnchor?
    private var cancellables = Set<AnyCancellable>()
    private var refreshTimer: Timer?
    private var lastComparableSnapshot: GnoixWidgetSnapshot?
    /// 小组件续签反馈的权威状态（宿主内存持有，buildSnapshot 时注入快照，
    /// 避免续签过程中的常规 publish 把「续签中/成功/失败」冲掉）。
    private var renewFeedbackState: GnoixWidgetRenewState?
    private var renewFeedbackMessage: String?
    private var renewFeedbackAt: Date?
    /// 续签当前阶段短文案 + 进度分数（环内打印/动态弧长），随阶段变化节流发布。
    private var renewFeedbackStage: String?
    private var renewFeedbackProgress: Double?
    private var lastRenewStagePublishAt: Date?
    private var lastPublishedRenewStage: String?
    /// 终态延迟清反馈任务（双保险：timeline 定点回落为主，宿主存活时到时清快照）。
    private var renewFeedbackClearTask: Task<Void, Never>?
    /// 小组件续签进行中标记，防连点/命令桥与直调并发重复执行。
    private var widgetRenewInFlight = false
    /// 上一次真正开始续签的时间（跨命令桥/串行 Intent 的短时防重）。
    private var lastWidgetRenewStartedAt: Date?
    private var lastConsumedRenewCommandID: String?
    /// 已写入 App Group 的封面对应曲目键，切歌才重写缩略图。
    private var lastArtworkTrackKey: String?
    /// 歌词/切歌轻量轮询：仅前台运行；有曲目时 1 秒，空闲时 5 秒，切后台立即停止。
    private var musicPollTimer: Timer?
    private var currentMusicPollInterval: TimeInterval = 0
    private var isAppInBackground = false
    private var trackChangeCancellable: AnyCancellable?
    private var lastMusicPollSignature: String?
    /// provider 给的封面 URL（MPNowPlaying artwork 未下载完时的兜底下载源）。
    private var lastProviderArtworkURL: String?
    private var artworkDownloadKey: String?

    private init() {}

    public func start() {
        guard !started else {
            publish(forceReload: false)
            return
        }
        started = true

        // Widget 音乐控制：优先由宿主进程直接执行 AppIntent；跨进程时通过 Darwin 通知唤醒处理。
        GnoixWidgetMusicCommandBridge.hostHandler = { [weak self] action in
            self?.performMusicWidgetCommand(action) ?? false
        }
        registerWidgetCommandObserver()
        consumeSharedWidgetCommandIfNeeded()
        GnoixShareBridge.publishCurrent()

        NotificationCenter.default.addObserver(
            forName: GnoixCrossModuleEvents.widgetMusicSnapshotDirty,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.publish(forceReload: true)
            }
        }

        let auto = AutoSignManager.shared
        let container = GnoixContainerManager.shared
        let loader = ModulePluginLoader.shared

        let triggers: [AnyPublisher<Void, Never>] = [
            auto.$sideloadedApps.map { _ in () }.eraseToAnyPublisher(),
            auto.$certInfo.map { _ in () }.eraseToAnyPublisher(),
            auto.$config.map { _ in () }.eraseToAnyPublisher(),
            auto.$registeredAppIDs.map { _ in () }.eraseToAnyPublisher(),
            container.$installedApps.map { _ in () }.eraseToAnyPublisher(),
            loader.$records.map { _ in () }.eraseToAnyPublisher()
        ]

        Publishers.MergeMany(triggers)
            .debounce(for: .milliseconds(450), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.publish(forceReload: false)
            }
            .store(in: &cancellables)

        container.$installedApps
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { _ in
                GnoixShareBridge.publishCurrent()
            }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAppInBackground = false
                self.subscribeNowPlayingIfNeeded()
                self.startTimersIfForeground()
                self.consumeSharedWidgetCommandIfNeeded()
                GnoixShareBridge.publishCurrent()
                self.publish(forceReload: false)
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAppInBackground = true
                self.stopTimers()
                GnoixShareBridge.publishCurrent()
                self.publish(forceReload: false)
            }
        }

        isAppInBackground = (UIApplication.shared.applicationState == .background)
        subscribeNowPlayingIfNeeded()
        startTimersIfForeground()

        publish(forceReload: true)
        // 插件可能稍晚加载完成（动态 framework 异步加载），延迟再生成一次音乐快照。
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.subscribeNowPlayingIfNeeded()
                self.startTimersIfForeground()
                self.consumeSharedWidgetCommandIfNeeded()
                self.publish(forceReload: true)
            }
        }
    }

    private func subscribeNowPlayingIfNeeded() {
        guard trackChangeCancellable == nil,
              let provider = ModuleRegistry.shared.nowPlaying else {
            return
        }
        trackChangeCancellable = provider.trackChangedPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hasTrack in
                guard let self else { return }
                if !self.isAppInBackground {
                    self.scheduleMusicPollTimer(interval: hasTrack ? 1.0 : 5.0)
                }
                self.publish(forceReload: false)
            }
    }

    private func hasActiveMusicTrack() -> Bool {
        if let provider = ModuleRegistry.shared.nowPlaying as? GnoixMusicWidgetProviding,
           let state = provider.widgetMusicState, state.hasTrack {
            return true
        }
        if let info = MPNowPlayingInfoCenter.default().nowPlayingInfo,
           let title = info[MPMediaItemPropertyTitle] as? String,
           !title.isEmpty {
            return true
        }
        return false
    }

    private func startTimersIfForeground() {
        guard !isAppInBackground else { return }
        if refreshTimer == nil {
            refreshTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.publish(forceReload: false)
                }
            }
        }
        scheduleMusicPollTimer(interval: hasActiveMusicTrack() ? 1.0 : 5.0)
    }

    private func scheduleMusicPollTimer(interval: TimeInterval) {
        guard !isAppInBackground else { return }
        if musicPollTimer != nil, abs(currentMusicPollInterval - interval) < 0.01 {
            return
        }
        musicPollTimer?.invalidate()
        currentMusicPollInterval = interval
        musicPollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollMusicChangeIfNeeded()
            }
        }
    }

    private func stopTimers() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        musicPollTimer?.invalidate()
        musicPollTimer = nil
        currentMusicPollInterval = 0
    }

    private func registerWidgetCommandObserver() {
        guard !widgetCommandObserverRegistered else { return }
        widgetCommandObserverRegistered = true
        let observer = Unmanaged.passUnretained(self).toOpaque()
        // 音乐命令与续签兜底命令共用同一消费入口（consumeSharedWidgetCommandIfNeeded 内分流）。
        for name in [GnoixWidgetMusicCommandBridge.darwinNotificationName,
                     GnoixWidgetRenewCommandBridge.darwinNotificationName] {
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                observer,
                { _, observer, _, _, _ in
                    guard let observer else { return }
                    let instance = Unmanaged<GnoixWidgetSnapshotPublisher>.fromOpaque(observer).takeUnretainedValue()
                    Task { @MainActor in
                        instance.consumeSharedWidgetCommandIfNeeded()
                    }
                },
                name as CFString,
                nil,
                .deliverImmediately
            )
        }
    }

    private func consumeSharedWidgetCommandIfNeeded() {
        if let action = GnoixWidgetMusicCommandBridge.consumePendingCommand(maxAge: 15),
           performMusicWidgetCommand(action) {
            NSLog("[WidgetCommand] ✅ 已执行跨进程 Widget 音乐命令: %@", action.rawValue)
        }
        // 续签兜底命令（perform 意外落在扩展进程时写入）：时效内补执行一次。
        if let commandID = GnoixWidgetRenewCommandBridge.consumePendingCommand(maxAge: 180),
           commandID != lastConsumedRenewCommandID {
            lastConsumedRenewCommandID = commandID
            NSLog("[WidgetCommand] ✅ 收到跨进程 Widget 续签命令，开始后台续签")
            Task { @MainActor [weak self] in
                await self?.performWidgetRenew()
            }
        }
    }

    // MARK: - 小组件一键续签（宿主侧执行）

    /// 写入续签反馈并立即刷新小组件（按钮文案/圆环随快照 renewState 变化）。
    public func setRenewFeedback(_ state: GnoixWidgetRenewState?, message: String?,
                                 stage: String? = nil, progress: Double? = nil) {
        renewFeedbackState = state
        renewFeedbackMessage = message
        renewFeedbackAt = state == nil ? nil : Date()
        renewFeedbackStage = state == nil ? nil : stage
        renewFeedbackProgress = state == nil ? nil : progress
        if state == .running {
            lastRenewStagePublishAt = Date()
            lastPublishedRenewStage = stage
        }
        publish(forceReload: true)
        scheduleRenewFeedbackClearIfTerminal()
    }

    /// 成功/失败停留 terminalDisplaySeconds 后清反馈回空闲（宿主被系统挂起时
    /// 此任务会冻结，故仅作双保险；主回落靠 widget timeline 的定点条目）。
    private func scheduleRenewFeedbackClearIfTerminal() {
        renewFeedbackClearTask?.cancel()
        renewFeedbackClearTask = nil
        guard let state = renewFeedbackState, state != .running,
              let at = renewFeedbackAt else { return }
        let delay = state.terminalDisplaySeconds + 1
        renewFeedbackClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self,
                  !self.widgetRenewInFlight,
                  self.renewFeedbackAt == at else { return }
            self.setRenewFeedback(nil, message: nil)
        }
    }

    /// 把 AutoSignManager.statusMessage 的真实流水线文案收成环内短阶段。
    /// 阶段来源（AutoSignManager+Signing.swift）：请求描述文件 progress 0.25 →
    /// misagent 注入 0.65 → 完成 1.0；全量重签保底 0.05 准备安装包 → 0.40 申请
    /// 签名证书 → 0.52 申请描述文件 → 0.62 准备结构 → 0.75 ZSign → 0.85 重打包
    /// → 0.92 安装确认。此处只做文案映射，不编造不存在的阶段。
    private func shortRenewStage(from statusMessage: String) -> String? {
        let raw = statusMessage
            .components(separatedBy: "\n").first?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !raw.isEmpty else { return nil }
        // 提取《应用名》作第二行，环内多行居中打印。
        var appLine: String?
        if let start = raw.range(of: "《"), let end = raw.range(of: "》"),
           start.upperBound < end.lowerBound {
            appLine = String(raw[start.lowerBound..<end.upperBound])
        }
        let stage: String
        if raw.contains("向苹果服务器请求") || raw.contains("专属描述文件") {
            stage = "请求描述文件"
        } else if raw.contains("注入") && raw.contains("描述文件") {
            stage = "注入描述文件"
        } else if raw.contains("本地预存描述文件") {
            stage = "读取预存描述文件"
        } else if raw.contains("全量重签") {
            stage = "全量重签安装"
        } else if raw.contains("准备") && raw.contains("安装包") {
            stage = "准备安装包"
        } else if raw.contains("申请签名证书") {
            stage = "申请签名证书"
        } else if raw.contains("解压并准备") {
            stage = "准备应用结构"
        } else if raw.contains("代码签名") {
            stage = "代码签名中"
        } else if raw.contains("重新打包") {
            stage = "重新打包"
        } else if raw.contains("安装确认") {
            stage = "等待安装确认"
        } else if raw.contains("执行") && appLine != nil {
            stage = "续签中"
        } else if raw.contains("后台执行") || raw.contains("开始") {
            stage = "准备续签…"
        } else {
            var text = raw
            for prefix in ["快捷指令正在后台", "快捷指令正在", "正在"] where text.hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count))
                break
            }
            text = text.trimmingCharacters(in: CharacterSet(charactersIn: " .…"))
            stage = String(text.prefix(12))
        }
        guard !stage.isEmpty else { return nil }
        if let appLine {
            return stage + "\n" + appLine
        }
        return stage
    }

    /// 续签进行中订阅 statusMessage/progress，阶段变化（或进度跨 5% 且距上次
    /// 发布 ≥1 秒）才 publish，避免 reloadAllTimelines 过频耗系统刷新预算。
    private func handleRenewStageUpdate() {
        guard widgetRenewInFlight, renewFeedbackState == .running else { return }
        let manager = AutoSignManager.shared
        guard let stage = shortRenewStage(from: manager.statusMessage) else { return }
        let rawProgress = manager.progress
        // 单应用完成时 progress=1.0 但整轮未结束，钳到 0.95 防圆环提前满圈；
        // 门禁检查期 progress=0 时不给分数，widget 走呼吸弧。
        let progress: Double? = rawProgress > 0 ? min(0.95, max(0.05, rawProgress)) : nil
        let stageChanged = stage != lastPublishedRenewStage
        let progressMoved: Bool = {
            guard let progress, let last = renewFeedbackProgress else { return progress != nil }
            return abs(progress - last) >= 0.05
        }()
        guard stageChanged || progressMoved else { return }
        if !stageChanged, let lastAt = lastRenewStagePublishAt,
           Date().timeIntervalSince(lastAt) < 1.0 {
            return
        }
        renewFeedbackStage = stage
        renewFeedbackProgress = progress ?? renewFeedbackProgress
        renewFeedbackAt = Date()
        lastRenewStagePublishAt = Date()
        lastPublishedRenewStage = stage
        publish(forceReload: true)
    }

    /// 小组件一键续签：手动强制（绕过续签阈值门禁，配对/VPN/Team 等
    /// 前置门禁不绕过），全程不打开 App；完成通知由续签流水线按
    /// config.sendNotificationOnComplete 既有逻辑发送，此处不重复发。
    public func performWidgetRenew() async {
        let startNow = Date()
        guard !widgetRenewInFlight else {
            NSLog("[WidgetRenew] 已有小组件续签在执行，忽略重复触发")
            WidgetCenter.shared.reloadTimelines(ofKind: GnoixWidgetKinds.status)
            return
        }
        if let last = lastWidgetRenewStartedAt,
           startNow.timeIntervalSince(last) < GnoixWidgetRenewCommandBridge.tapDebounceSeconds {
            NSLog("[WidgetRenew] 距离上次点击过短，忽略重复触发并用权威快照恢复状态")
            publish(forceReload: true)
            return
        }
        widgetRenewInFlight = true
        lastWidgetRenewStartedAt = startNow
        renewFeedbackClearTask?.cancel()
        renewFeedbackClearTask = nil
        setRenewFeedback(.running, message: "正在后台续签全部应用…",
                         stage: "准备续签…", progress: 0.05)
        NSLog("[WidgetRenew] 开始后台续签全部应用")
        // 订阅真实流水线阶段（statusMessage/progress），驱动小组件圆环动态显示；
        // dropFirst 跳过订阅即发的旧值，续签结束随 cancellables 释放自动退订。
        var stageCancellables = Set<AnyCancellable>()
        AutoSignManager.shared.$statusMessage
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in self?.handleRenewStageUpdate() }
            .store(in: &stageCancellables)
        AutoSignManager.shared.$progress
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in self?.handleRenewStageUpdate() }
            .store(in: &stageCancellables)
        defer { stageCancellables.removeAll() }

        // 后台执行窗口保护：宿主被小组件冷启动/锁屏触发时，尽量争取
        // 完整续签时长；到期被系统回收则反馈失败，避免「续签中」悬空。
        // 用引用盒持有 task id：到期回调与 defer 谁先结束谁负责 end，避免重复 end。
        final class BackgroundTaskBox { var id: UIBackgroundTaskIdentifier = .invalid }
        let backgroundTask = BackgroundTaskBox()
        backgroundTask.id = UIApplication.shared.beginBackgroundTask(withName: "GnoixWidgetRenew") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.widgetRenewInFlight else { return }
                self.widgetRenewInFlight = false
                self.setRenewFeedback(.failed, message: "后台执行时间不足，续签未完成，请打开 Gnoix 重试",
                                      stage: nil, progress: nil)
                if backgroundTask.id != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTask.id)
                    backgroundTask.id = .invalid
                }
            }
        }
        defer {
            widgetRenewInFlight = false
            if backgroundTask.id != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask.id)
                backgroundTask.id = .invalid
            }
        }

        let result = await AutoSignManager.shared.renewAllManagedAppsInBackground(
            phase: .full, isManual: true, manualForce: true
        )
        // 若后台到期回调已先行置失败并清 inFlight，不再用迟到结果覆盖反馈。
        guard widgetRenewInFlight else { return }
        let firstLine = result.message
            .components(separatedBy: "\n").first?
            .trimmingCharacters(in: .whitespaces) ?? result.message
        setRenewFeedback(result.success ? .succeeded : .failed, message: firstLine,
                         stage: nil, progress: result.success ? 1.0 : nil)
        NSLog("[WidgetRenew] %@：%@", result.success ? "✅ 续签完成" : "❌ 续签失败", result.message)
    }

    /// 处理来自桌面 Widget 的音乐深链路由（music/*），返回 true 表示已消费。
    public func handleWidgetMusicURL(path: String) -> Bool {
        let normalized = path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        guard normalized.hasPrefix("music") else { return false }

        if normalized.contains("play") {
            Task { @MainActor in
                let ok = await GnoixMusicShortcutCoordinate.playMusicFromShortcut()
                NSLog("[MusicShortcut] URL 触发播放音乐: %@", ok ? "成功" : "失败")
                self.publish(forceReload: true)
            }
            return true
        }

        let provider = ModuleRegistry.shared.nowPlaying as? GnoixMusicWidgetProviding
        if normalized.contains("toggle") {
            provider?.widgetTogglePlayPause()
        } else if normalized.contains("next") {
            provider?.widgetPlayNext()
        } else if normalized.contains("previous") {
            provider?.widgetPlayPrevious()
        } else {
            NotificationCenter.default.post(
                name: GnoixCrossModuleEvents.switchToModuleTabRequested,
                object: nil,
                userInfo: ["moduleID": GnoixBuiltinModuleID.music]
            )
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            Task { @MainActor [weak self] in
                self?.publish(forceReload: true)
            }
        }
        return true
    }

    /// 在当前宿主进程直接控制音乐插件并立刻刷新 Widget 快照。
    @discardableResult
    public func performMusicWidgetCommand(_ action: GnoixWidgetMusicCommandAction) -> Bool {
        guard let provider = ModuleRegistry.shared.nowPlaying as? GnoixMusicWidgetProviding else { return false }
        switch action {
        case .toggle:
            provider.widgetTogglePlayPause()
        case .next:
            provider.widgetPlayNext()
        case .previous:
            provider.widgetPlayPrevious()
        }
        // 给音乐插件极短状态同步时间后立即写快照并刷新 Widget 时间线
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            Task { @MainActor [weak self] in
                self?.publish(forceReload: true)
            }
        }
        return true
    }

    public func publish(forceReload: Bool = false) {
        let snapshot = buildSnapshot()
        var comparable = snapshot
        comparable.updatedAt = .distantPast
        // 播放进度本身不需要每 20 秒触发一次 Widget 刷新（会耗尽系统刷新预算）；
        // Widget 侧会基于快照时间锚点生成未来时间线条目自行推进进度条。
        // 但快照文件仍持续写入最新 currentTime/updatedAt，确保系统稍后重建时间线时锚点准确。
        if var music = comparable.music {
            music.currentTime = 0
            // upcomingLyrics 随播放窗口滑动，不作为 reload 判据（timeline 条目逐行切换）；
            // lyricLine 本身变化仍会触发 meaningfulChange。
            music.upcomingLyrics = nil
            comparable.music = music
        }
        // 播放进度正常流逝无需 reload；但拖动进度条/单曲循环回跳等异常跳变需要及时重建时间线。
        var progressJumped = false
        if let prev = lastMusicProgressAnchor, let cur = snapshot.music,
           cur.title == prev.title, abs(cur.duration - prev.duration) < 0.5 {
            let expected: Double
            if prev.isPlaying && cur.isPlaying {
                expected = prev.currentTime + max(0, snapshot.updatedAt.timeIntervalSince(prev.at))
            } else {
                expected = prev.currentTime
            }
            if abs(cur.currentTime - expected) > 5.0 {
                progressJumped = true
            }
        }
        if let cur = snapshot.music {
            lastMusicProgressAnchor = LastMusicProgressAnchor(
                title: cur.title,
                duration: cur.duration,
                currentTime: cur.currentTime,
                isPlaying: cur.isPlaying,
                at: snapshot.updatedAt
            )
        } else {
            lastMusicProgressAnchor = nil
        }
        var prevStatusOnly = lastComparableSnapshot
        var nextStatusOnly: GnoixWidgetSnapshot? = comparable
        prevStatusOnly?.music = nil
        nextStatusOnly?.music = nil
        let statusChanged = (prevStatusOnly != nextStatusOnly)
        let musicChanged = (lastComparableSnapshot?.music != comparable.music) || progressJumped
        lastComparableSnapshot = comparable
        let reloadStatus = forceReload || statusChanged
        let reloadMusic = forceReload || musicChanged
        Self.snapshotWriteQueue.async {
            guard GnoixWidgetShared.writeSnapshot(snapshot) else { return }
            if reloadStatus && reloadMusic {
                WidgetCenter.shared.reloadTimelines(ofKind: GnoixWidgetKinds.status)
                WidgetCenter.shared.reloadTimelines(ofKind: GnoixWidgetKinds.music)
            } else if reloadStatus {
                WidgetCenter.shared.reloadTimelines(ofKind: GnoixWidgetKinds.status)
            } else if reloadMusic {
                WidgetCenter.shared.reloadTimelines(ofKind: GnoixWidgetKinds.music)
            }
        }
    }

    /// 封面同步：曲目键未变且已写过则直接复用文件名，避免每 20 秒重压图。
    private func syncArtworkFile(title: String, artist: String, album: String) -> String? {
        let key = "\(title)|\(artist)|\(album)"
        guard let info = MPNowPlayingInfoCenter.default().nowPlayingInfo,
              (info[MPMediaItemPropertyTitle] as? String) == title,
              let artwork = info[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork,
              let image = artwork.image(at: CGSize(width: 240, height: 240)) else {
            // MP 封面还没下载完：用 provider 的 coverURL 兜底下载，
            // 完成后 publish 刷新（带曲目键校验，快速切歌旧图不覆盖）。
            if key != lastArtworkTrackKey, key != artworkDownloadKey,
               let urlString = lastProviderArtworkURL,
               let url = URL(string: urlString) {
                artworkDownloadKey = key
                Task { @MainActor [weak self] in
                    defer { if self?.artworkDownloadKey == key { self?.artworkDownloadKey = nil } }
                    guard let (data, _) = try? await URLSession.shared.data(from: url),
                          let img = UIImage(data: data) else { return }
                    let target = CGSize(width: 240, height: 240)
                    let thumb = UIGraphicsImageRenderer(size: target).image { _ in
                        img.draw(in: CGRect(origin: .zero, size: target))
                    }
                    guard let jpeg = thumb.jpegData(compressionQuality: 0.72),
                          let self,
                          (MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String) == title,
                          GnoixWidgetShared.writeArtworkData(jpeg) else { return }
                    self.lastArtworkTrackKey = key
                    self.publish(forceReload: true)
                }
            }
            return key == lastArtworkTrackKey ? GnoixWidgetShared.artworkFileName : nil
        }
        if key == lastArtworkTrackKey {
            return GnoixWidgetShared.artworkFileName
        }
        // 缩到 240px JPEG 0.72，单图约几十 KB，widget 读取无压力。
        let target = CGSize(width: 240, height: 240)
        let renderer = UIGraphicsImageRenderer(size: target)
        let thumb = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        guard let data = thumb.jpegData(compressionQuality: 0.72),
              GnoixWidgetShared.writeArtworkData(data) else { return nil }
        lastArtworkTrackKey = key
        return GnoixWidgetShared.artworkFileName
    }

    /// 1 秒轻量轮询：仅在曲目/播放态/封面变化时定点刷新音乐小组件（歌词逐行切换由 timeline 预生成驱动，不消耗 reload 预算）。
    private func pollMusicChangeIfNeeded() {
        let signature: String?
        if let provider = ModuleRegistry.shared.nowPlaying as? GnoixMusicWidgetProviding,
           let state = provider.widgetMusicState, state.hasTrack {
            let hasArtwork = (MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] != nil)
            signature = "\(state.title)|\(state.artist)|\(state.isPlaying)|\(hasArtwork)"
        } else if let info = MPNowPlayingInfoCenter.default().nowPlayingInfo,
                  let title = info[MPMediaItemPropertyTitle] as? String, !title.isEmpty {
            let rate = (info[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.doubleValue ?? 0
            signature = "\(title)|\(rate > 0.01)|\(info[MPMediaItemPropertyArtwork] != nil)"
        } else {
            signature = nil
        }
        let desiredInterval: TimeInterval = (signature != nil) ? 1.0 : 5.0
        if !isAppInBackground, abs(currentMusicPollInterval - desiredInterval) >= 0.01 {
            scheduleMusicPollTimer(interval: desiredInterval)
        }
        guard signature != lastMusicPollSignature else { return }
        let first = lastMusicPollSignature == nil && signature != nil
        lastMusicPollSignature = signature
        if !first {
            publish(forceReload: false)
        }
    }

    private func buildSnapshot() -> GnoixWidgetSnapshot {
        let now = Date()
        let manager = AutoSignManager.shared
        let container = GnoixContainerManager.shared
        let loader = ModulePluginLoader.shared

        let cert = manager.certInfo
        let certExpiry = cert.expirationDate
        let certDays = max(0, cert.daysRemaining)
        let certValid: Bool = {
            if let expiry = certExpiry { return expiry > now }
            return false
        }()
        let channelLabel: String = manager.hasCustomCertificate ? "P12 独立证书" : "Apple ID 7 天签名"

        // 桌面自签统计：包含宿主自身与独立 P12 安装的桌面应用，排除休眠应用
        let activeApps = manager.sideloadedApps
            .filter { !$0.isInactive }
            .sorted { $0.expirationDate < $1.expirationDate }
        let appleIDActiveCount = activeApps.filter { manager.signingRoute(for: $0) == .appleID }.count
        let p12ActiveCount = activeApps.filter { manager.signingRoute(for: $0) == .customCertificate }.count
        let threshold = max(1, manager.config.renewThresholdDays)
        let pending = activeApps.filter { $0.daysRemaining <= threshold }
        let nextApp = activeApps.first

        let widgetApps: [GnoixWidgetApp] = activeApps.prefix(3).map { app in
            let hash = app.bundleID.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
            return GnoixWidgetApp(
                id: app.bundleID,
                name: app.appName,
                daysRemaining: app.daysRemaining,
                expirationDate: app.expirationDate,
                colorIndex: abs(hash) % 4
            )
        }

        var music: GnoixWidgetMusicSnapshot? = {
            if let provider = ModuleRegistry.shared.nowPlaying as? GnoixMusicWidgetProviding,
               let state = provider.widgetMusicState {
                // 封面/后续歌词走独立可选协议，旧插件不实现时降级占位+单行。
                let extras = (provider as? GnoixMusicWidgetExtrasProviding)?.widgetMusicExtras
                lastProviderArtworkURL = extras?.artworkURL
                return GnoixWidgetMusicSnapshot(
                    hasTrack: state.hasTrack,
                    title: state.title,
                    artist: state.artist,
                    album: state.album,
                    lyricLine: state.lyricLine,
                    currentTime: state.currentTime,
                    duration: state.duration,
                    isPlaying: state.isPlaying,
                    qualityLabel: state.qualityLabel,
                    artworkSeed: state.artworkSeed,
                    upcomingLyrics: (extras?.upcomingLyrics.isEmpty ?? true) ? nil
                        : extras?.upcomingLyrics.map { GnoixWidgetLyricLine(time: $0.time, text: $0.text) }
                )
            }
            // 兼容尚未更新到新协议的音乐插件：直接读取宿主进程的 MPNowPlayingInfoCenter。
            if let info = MPNowPlayingInfoCenter.default().nowPlayingInfo,
               let title = info[MPMediaItemPropertyTitle] as? String,
               !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let artist = (info[MPMediaItemPropertyArtist] as? String) ?? ""
                let album = (info[MPMediaItemPropertyAlbumTitle] as? String) ?? ""
                let elapsed = (info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? NSNumber)?.doubleValue ?? 0
                let duration = (info[MPMediaItemPropertyPlaybackDuration] as? NSNumber)?.doubleValue ?? 0
                let rate = (info[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.doubleValue ?? 0
                let seedSource = "\(title)|\(artist)"
                let seed = abs(seedSource.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) })
                return GnoixWidgetMusicSnapshot(
                    hasTrack: true,
                    title: title,
                    artist: artist,
                    album: album,
                    lyricLine: nil,
                    currentTime: elapsed,
                    duration: duration,
                    isPlaying: rate > 0.01,
                    qualityLabel: "Gnoix 音乐",
                    artworkSeed: seed
                )
            }
            return nil
        }()

        // 真封面：从 MPNowPlayingInfoCenter 取当前封面缩略图写 App Group，
        // 切歌（曲目键变化）才重写；无封面时 artworkFileName=nil 走占位图。
        if var m = music, m.hasTrack {
            m.artworkFileName = syncArtworkFile(title: m.title, artist: m.artist, album: m.album)
            music = m
        }

        // 终态过停留窗后快照不再携带反馈（双保险，防后续常规 publish 把
        // 「续签成功」重新刷回小组件）；running 超 10 分钟无阶段更新视为悬空一并清。
        let renewFeedbackExpired: Bool = {
            guard let state = renewFeedbackState, let at = renewFeedbackAt else { return true }
            return now.timeIntervalSince(at) > state.terminalDisplaySeconds
        }()

        let autoEnabled = manager.isLoggedInApple || !manager.config.appleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? ""

        return GnoixWidgetSnapshot(
            hasData: true,
            updatedAt: now,
            certDaysRemaining: certDays,
            certIsValid: certValid,
            certExpiryDate: certExpiry,
            certChannelLabel: channelLabel,
            nextRenewAppName: nextApp?.appName,
            nextRenewDate: nextApp?.expirationDate,
            pendingRenewCount: pending.count,
            sideloadedActiveCount: activeApps.count,
            appleIDActiveCount: appleIDActiveCount,
            p12ActiveCount: p12ActiveCount,
            sideloadedLimit: 3,
            containerCount: container.installedApps.count,
            enabledPluginCount: loader.records.filter { $0.isEnabled }.count,
            autoRenewEnabled: autoEnabled,
            autoRenewSubtitle: autoEnabled ? "快捷指令与 URL 续签已就绪" : "尚未配置 Apple ID",
            apps: widgetApps,
            music: music,
            hostVersion: version,
            renewState: renewFeedbackExpired ? nil : renewFeedbackState?.rawValue,
            renewMessage: renewFeedbackExpired ? nil : renewFeedbackMessage,
            renewUpdatedAt: renewFeedbackExpired ? nil : renewFeedbackAt,
            renewStage: renewFeedbackExpired ? nil : renewFeedbackStage,
            renewProgress: renewFeedbackExpired ? nil : renewFeedbackProgress
        )
    }
}
