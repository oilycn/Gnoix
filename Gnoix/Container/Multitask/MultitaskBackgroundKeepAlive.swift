//
//  MultitaskBackgroundKeepAlive.swift
//  Gnoix
//
//  多任务宿主后台保活。
//
//  背景：多任务客态（LiveProcess App Extension）依附于宿主进程。宿主一旦被 iOS
//  挂起，RunningBoard 很快就会把扩展一起杀掉，表现为「切到后台一会儿应用就没了」。
//  只设置 FBScene.foreground 并不足以让宿主继续运行，宿主必须持有合法的后台执行能力。
//
//  做法：当任意多任务会话开启「后台保活」时，前台即预热静音 PCM 播放器与 .playback + .mixWithOthers
//  音频类别（不抢占焦点）；宿主进入后台后循环播放静音 PCM（Info.plist 已声明 UIBackgroundModes=audio），
//  把宿主保持为后台音频进程。同时监听蓝牙/耳机断开、音频中断与系统音频服务重置，确保保活不断链；
//  没有会话开启保活时立即停止并释放 AVAudioSession，不额外耗电。
//

import AVFoundation
import UIKit

@MainActor
final class MultitaskBackgroundKeepAlive {
    static let shared = MultitaskBackgroundKeepAlive()

    private static let audioSessionQueue = DispatchQueue(label: "cn.oily.gnoix.keepalive.audio", qos: .userInitiated)

    private var player: AVAudioPlayer?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var autoStopTimer: Timer?
    private var guestAudioWatchTimer: Timer?
    private(set) var isActive = false
    private var activationToken: UInt64 = 0
    private var isPlaybackCategoryPrepared = false
    private var didHostActivateAudioSession = false
    private var isYieldedToGuestAudio = false
    private var lastLoggedUpdateSignature: String = ""

    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?
    private var secondaryAudioHintObserver: NSObjectProtocol?
    /// 仅在系统真实硬中断（如来电/闹钟触发 AVAudioSession.interruptionNotification(.began)）期间暂停静音保活，
    /// 绝不因 secondaryAudioShouldBeSilencedHint 退让：容器内客态音乐 App（运行在 LiveProcess 子进程）
    /// 自身就会使用独占 .playback 音频会话，从而触发宿主的 secondaryAudioShouldBeSilencedHint=true；
    /// 而宿主静音保活采用 .playback + .mixWithOthers + 0 音量，与客态独占音频天然混音共存、不会打断播放。
    private var isInterruptedBySystemAudio = false

    private func hasAnyForegroundActiveScene(excluding excludedScene: UIScene? = nil) -> Bool {
        UIApplication.shared.connectedScenes.contains { scene in
            guard scene !== excludedScene, let ws = scene as? UIWindowScene else { return false }
            return ws.activationState == .foregroundActive
        }
    }

    /// 原生系统窗口模式下只要存在运行中且开启保活的多任务会话，就保持静音保活提前就绪：
    /// 避免用户在系统多任务切换器中快速上滑划掉当前活跃卡片（<250ms）时，
    /// 后台音频会话尚未激活完毕导致宿主被系统挂起，连累其余后台卡片失去保活而重新启动。
    private func shouldKeepPreArmedForNativeWindow(runningSessions: [GnoixMultitaskSession]) -> Bool {
        guard !runningSessions.isEmpty else { return false }
        let manager = GnoixMultitaskManager.shared
        guard manager.multitaskMode == .nativeWindow && manager.supportsNativeWindowMode else { return false }
        return runningSessions.contains { $0.keepAliveInBackground || $0.isInPiP }
    }

    private init() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if type == .began {
                self.isInterruptedBySystemAudio = true
                if self.isActive {
                    self.isActive = false
                }
                NSLog("[MultitaskKeepAlive] 📞 检测到系统音频中断（来电/闹钟），暂停宿主静音保活")
            } else if type == .ended {
                self.isInterruptedBySystemAudio = false
                if !AVAudioSession.sharedInstance().isOtherAudioPlaying {
                    NSLog("[MultitaskKeepAlive] 🎧 系统音频中断结束，按需恢复宿主静音保活")
                    self.update(for: GnoixMultitaskManager.shared.sessions)
                } else {
                    NSLog("[MultitaskKeepAlive] 🎵 音频中断结束但客态/系统音频仍在播放，继续退让宿主焦点")
                    self.isYieldedToGuestAudio = true
                    self.scheduleGuestAudioWatcherIfNeeded()
                }
            }
        }

        // 关键修复：拔耳机 / 断开蓝牙耳机时 iOS 会自动暂停进程内所有 AVAudioPlayer，
        // 若不立即续播，几秒后宿主就会被 RunningBoard 挂起导致后台保活断链。
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
            guard reason == .oldDeviceUnavailable || reason == .categoryChange else { return }
            guard self.isActive, !self.isInterruptedBySystemAudio else { return }
            if self.player?.isPlaying != true {
                NSLog("[MultitaskKeepAlive] 🔌 检测到音频路由变更 (reason=%lu)，自动续播静音保活", raw)
                if self.player?.play() != true {
                    self.isActive = false
                    self.update(for: GnoixMultitaskManager.shared.sessions)
                }
            }
        }

        // 关键修复：mediaserverd 重置后旧 AVAudioPlayer 会永久失效，必须重建播放器并按需恢复
        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            NSLog("[MultitaskKeepAlive] 🔄 系统音频服务已重置，重建静音保活播放器")
            self.player?.stop()
            self.player = nil
            self.isActive = false
            self.isPlaybackCategoryPrepared = false
            self.isInterruptedBySystemAudio = false
            self.update(for: GnoixMultitaskManager.shared.sessions)
        }

        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.update(for: GnoixMultitaskManager.shared.sessions)
            }
        }

        secondaryAudioHintObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt,
                  let type = AVAudioSession.SilenceSecondaryAudioHintType(rawValue: raw) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if type == .end, self.isYieldedToGuestAudio, !AVAudioSession.sharedInstance().isOtherAudioPlaying {
                    NSLog("[MultitaskKeepAlive] 🔇 系统次级音频提示结束，恢复宿主静音保活")
                    self.isYieldedToGuestAudio = false
                    self.cancelGuestAudioWatcher()
                    self.update(for: GnoixMultitaskManager.shared.sessions)
                }
            }
        }
    }

    deinit {
        [interruptionObserver, routeChangeObserver, mediaResetObserver, backgroundObserver, secondaryAudioHintObserver]
            .compactMap { $0 }
            .forEach { NotificationCenter.default.removeObserver($0) }
    }

    /// 根据当前会话集合与宿主前后台状态刷新保活。
    ///
    /// - `excludingScene`: 在 `sceneWillResignActive(_:)` 回调中传入正在失活的场景（此时其 `activationState` 尚未变为 `.foregroundInactive`），
    ///   防止误判为「仍有前台活跃窗口」而错过保活武装时机。
    func update(for sessions: [GnoixMultitaskSession], excludingScene: UIScene? = nil) {
        let running = sessions.filter { $0.isRunning }
        let keepAliveRunning = running.filter { $0.keepAliveInBackground || $0.isInPiP }
        let appState = UIApplication.shared.applicationState
        let hasActive = hasAnyForegroundActiveScene(excluding: excludingScene)
        let preArmNative = shouldKeepPreArmedForNativeWindow(runningSessions: keepAliveRunning)

        // 只要存在开启保活的会话，前台即提前备好 .playback + .mixWithOthers 与播放器，
        // 避免退后台瞬间才冷切换 category 被 iOS 拒绝 (AVAudioSessionErrorCodeCannotStartPlaying)。
        if !keepAliveRunning.isEmpty {
            prewarmAudioPipelineIfNeeded()
        }

        let shouldRun = !keepAliveRunning.isEmpty && (preArmNative || appState == .background || !hasActive)
        // 仅在存在多任务/保活会话且状态签名发生变化时输出日志，避免普通切前后台刷屏
        let stateSignature = "\(running.count)|\(keepAliveRunning.count)|\(appState.rawValue)|\(hasActive)|\(preArmNative)|\(shouldRun)"
        if (!running.isEmpty || isActive || shouldRun), stateSignature != lastLoggedUpdateSignature {
            lastLoggedUpdateSignature = stateSignature
            NSLog("[MultitaskKeepAlive] update: 运行中会话=%ld, 保活会话=%ld, 宿主状态=%ld, hasActiveScene=%d, preArmNative=%d, shouldRun=%@",
                  running.count, keepAliveRunning.count, appState.rawValue, hasActive ? 1 : 0, preArmNative ? 1 : 0,
                  shouldRun ? "YES" : "NO")
        }
        setActive(shouldRun)
        if shouldRun && (appState == .background || !hasActive) {
            scheduleAutoStopTimerIfNeeded()
        } else if !shouldRun || (appState == .active && hasActive) {
            cancelAutoStopTimer()
        }
    }

    func refreshAutoStopTimerIfNeeded() {
        guard isActive else { return }
        if UIApplication.shared.applicationState == .background || !hasAnyForegroundActiveScene() {
            scheduleAutoStopTimerIfNeeded()
        } else {
            cancelAutoStopTimer()
        }
    }

    func cancelAutoStopTimer() {
        autoStopTimer?.invalidate()
        autoStopTimer = nil
    }

    private func scheduleAutoStopTimerIfNeeded() {
        cancelAutoStopTimer()
        let minutes = GnoixMultitaskManager.shared.keepAliveTimeoutMinutes
        guard minutes > 0 else { return }
        let interval = TimeInterval(minutes * 60)
        autoStopTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                guard UIApplication.shared.applicationState == .background || !self.hasAnyForegroundActiveScene() else {
                    self.cancelAutoStopTimer()
                    return
                }
                // 若容器内音频应用仍在播放音乐/播客（isOtherAudioPlaying），自动顺延保活而不中途掐断播放
                if AVAudioSession.sharedInstance().isOtherAudioPlaying {
                    NSLog("[MultitaskKeepAlive] 🎵 检测到音频仍在播放中，顺延后台保活定时器 (%d 分钟)", minutes)
                    self.scheduleAutoStopTimerIfNeeded()
                    return
                }
                NSLog("[MultitaskKeepAlive] ⏰ 后台保活已达定时上限（%d 分钟），自动停止静音保活以节省电量", minutes)
                GnoixWriteContainerBootLog("⏰ 后台保活已达 \(minutes) 分钟上限，自动停止省电")
                self.stop()
            }
        }
    }

    func setActive(_ active: Bool) {
        if !active {
            if isActive || isYieldedToGuestAudio || guestAudioWatchTimer != nil || player != nil || backgroundTask != .invalid {
                stop()
            }
            return
        }

        if isYieldedToGuestAudio {
            if !AVAudioSession.sharedInstance().isOtherAudioPlaying {
                isYieldedToGuestAudio = false
                cancelGuestAudioWatcher()
            } else {
                scheduleGuestAudioWatcherIfNeeded()
                return
            }
        }

        if isActive {
            if player?.isPlaying != true, !isInterruptedBySystemAudio {
                start()
            }
            return
        }
        start()
    }

    private func cancelGuestAudioWatcher() {
        guestAudioWatchTimer?.invalidate()
        guestAudioWatchTimer = nil
    }

    private func scheduleGuestAudioWatcherIfNeeded() {
        guard isYieldedToGuestAudio else { return }
        guard guestAudioWatchTimer == nil else { return }
        guestAudioWatchTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let running = GnoixMultitaskManager.shared.sessions.filter { $0.isRunning }
                let keepAliveRunning = running.filter { $0.keepAliveInBackground || $0.isInPiP }
                let appState = UIApplication.shared.applicationState
                let hasActive = self.hasAnyForegroundActiveScene()
                let preArmNative = self.shouldKeepPreArmedForNativeWindow(runningSessions: keepAliveRunning)
                let stillNeedsKeepAlive = !keepAliveRunning.isEmpty && (preArmNative || appState == .background || !hasActive)
                guard stillNeedsKeepAlive, self.isYieldedToGuestAudio else {
                    self.isYieldedToGuestAudio = false
                    self.cancelGuestAudioWatcher()
                    return
                }
                if !AVAudioSession.sharedInstance().isOtherAudioPlaying {
                    NSLog("[MultitaskKeepAlive] 🔇 检测到客态/系统音频已停止播放，恢复宿主静音保活接管")
                    self.isYieldedToGuestAudio = false
                    self.cancelGuestAudioWatcher()
                    self.update(for: GnoixMultitaskManager.shared.sessions)
                }
            }
        }
    }

    private func prewarmAudioPipelineIfNeeded() {
        ensurePlayerCreated()
        guard !isPlaybackCategoryPrepared else { return }
        isPlaybackCategoryPrepared = true
        Self.audioSessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            // 仅预先配置混音播放类别，不调用 setActive(true)，不会打断任何正在播放的第三方音视频
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            _ = session.secondaryAudioShouldBeSilencedHint
        }
    }

    private func ensurePlayerCreated() {
        guard player == nil else { return }
        do {
            let silent = Self.makeSilentWAV(seconds: 1.0, sampleRate: 44100)
            let p = try AVAudioPlayer(data: silent)
            p.numberOfLoops = -1
            p.volume = 0.0
            p.prepareToPlay()
            player = p
        } catch {
            NSLog("[MultitaskKeepAlive] ⚠️ 创建静音播放器失败: %@", error.localizedDescription)
        }
    }

    private func start() {
        // 先用 beginBackgroundTask 兜住启动静音的几百毫秒，避免切换或划卡瞬间被挂起。
        beginTransitionTask()

        activationToken &+= 1
        let token = activationToken

        ensurePlayerCreated()
        guard player != nil else {
            endTransitionTask()
            return
        }

        // 将 AVAudioSession 激活移至后台串行队列，避免阻塞主线程触发 UI unresponsiveness
        Self.audioSessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            if session.isOtherAudioPlaying {
                Task { @MainActor [weak self] in
                    guard let self, self.activationToken == token else { return }
                    self.isYieldedToGuestAudio = true
                    self.isActive = false
                    self.didHostActivateAudioSession = false
                    self.endTransitionTask()
                    self.scheduleGuestAudioWatcherIfNeeded()
                    NSLog("[MultitaskKeepAlive] 🎵 检测到客态/系统音频正在播放中，退让宿主音频焦点以避免打断音乐播放")
                    GnoixWriteContainerBootLog("🎵 检测到客态音乐正在播放，宿主跳过静音保活防止抢占焦点")
                }
                return
            }

            // 使用 .playback + .mixWithOthers + 0 音量静音保活，防止宿主被 iOS 挂起连累 LiveProcess
            var sessionActivated = false
            do {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setActive(true)
                sessionActivated = true
            } catch {
                NSLog("[MultitaskKeepAlive] ⚠️ 配置/激活后台音频会话失败: %@", error.localizedDescription)
            }

            Task { @MainActor [weak self] in
                guard let self,
                      self.activationToken == token,
                      let player = self.player else {
                    return
                }
                self.isInterruptedBySystemAudio = false
                self.isYieldedToGuestAudio = false
                self.isPlaybackCategoryPrepared = true
                self.didHostActivateAudioSession = sessionActivated
                let started = player.play()
                self.isActive = started
                if started {
                    NSLog("[MultitaskKeepAlive] ✅ 后台音频保活已启动 (多任务宿主保持运行)")
                    GnoixWriteContainerBootLog("🎧 多任务后台保活已启动 (静音音频)")
                    // 静音真正跑起来后，结束过渡后台任务，避免占用后台任务配额。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                        self?.endTransitionTask()
                    }
                } else {
                    NSLog("[MultitaskKeepAlive] ⚠️ 静音播放器启动失败，保留 beginBackgroundTask 兜底")
                }
            }
        }
    }

    private func stop() {
        cancelAutoStopTimer()
        cancelGuestAudioWatcher()
        activationToken &+= 1
        let token = activationToken
        let hadActiveAudio = isActive || player != nil || didHostActivateAudioSession
        let shouldDeactivateSession = didHostActivateAudioSession
        guard hadActiveAudio || backgroundTask != .invalid || isYieldedToGuestAudio else { return }
        player?.stop()
        player = nil
        isActive = false
        didHostActivateAudioSession = false
        isYieldedToGuestAudio = false
        isInterruptedBySystemAudio = false
        endTransitionTask()

        if shouldDeactivateSession {
            Self.audioSessionQueue.async { [weak self] in
                Task { @MainActor in
                    // 若期间又被重新激活，跳过释放避免误伤新会话
                    guard let self, self.activationToken == token, !self.isActive else { return }
                    Self.audioSessionQueue.async {
                        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                    }
                }
            }
        }

        if hadActiveAudio {
            NSLog("[MultitaskKeepAlive] ⏹️ 后台音频保活已停止")
            GnoixWriteContainerBootLog("⏹️ 多任务后台保活已停止")
        }
    }

    // MARK: - 过渡后台任务

    private func beginTransitionTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "GnoixMultitaskKeepAliveTransition") { [weak self] in
            self?.endTransitionTask()
        }
    }

    private func endTransitionTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - 生成静音 PCM WAV

    private static func makeSilentWAV(seconds: Double, sampleRate: UInt32) -> Data {
        let frames = UInt32(max(1, seconds * Double(sampleRate)))
        let dataSize = frames * 2 // 16-bit mono
        var data = Data(capacity: 44 + Int(dataSize))

        func appendUInt32(_ value: UInt32) {
            var v = value.littleEndian
            data.append(Data(bytes: &v, count: 4))
        }
        func appendUInt16(_ value: UInt16) {
            var v = value.littleEndian
            data.append(Data(bytes: &v, count: 2))
        }

        data.append(contentsOf: Array("RIFF".utf8))
        appendUInt32(36 + dataSize)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        appendUInt32(16)
        appendUInt16(1)               // PCM
        appendUInt16(1)               // mono
        appendUInt32(sampleRate)
        appendUInt32(sampleRate * 2)  // byte rate
        appendUInt16(2)               // block align
        appendUInt16(16)              // bits per sample
        data.append(contentsOf: Array("data".utf8))
        appendUInt32(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
