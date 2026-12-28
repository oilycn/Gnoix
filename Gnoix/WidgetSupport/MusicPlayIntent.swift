import AppIntents
import Foundation
import GnoixPluginKit

/// 快捷指令 / URL 触发音乐播放的宿主协调器：
/// 负责记录待切换的「音乐」Tab，等待插件就绪，再调用音乐插件的一键播放能力。
@MainActor
enum GnoixMusicShortcutCoordinate {
    static let pendingMusicTabKey = "gnoix_pending_shortcut_music_tab"
    private static let pendingMusicTabMaxAge: TimeInterval = 20

    /// 标记下一次宿主界面出现时切到音乐 Tab，同时通知已在前台的界面立即切换。
    static func requestMusicTab() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: pendingMusicTabKey)
        NotificationCenter.default.post(
            name: GnoixCrossModuleEvents.switchToModuleTabRequested,
            object: nil,
            userInfo: ["moduleID": GnoixBuiltinModuleID.music]
        )
    }

    static func consumePendingMusicTabRequest() -> Bool {
        let timestamp = UserDefaults.standard.double(forKey: pendingMusicTabKey)
        guard timestamp > 0 else { return false }
        UserDefaults.standard.removeObject(forKey: pendingMusicTabKey)
        return Date().timeIntervalSince1970 - timestamp <= pendingMusicTabMaxAge
    }

    static func clearPendingMusicTabRequest() {
        UserDefaults.standard.removeObject(forKey: pendingMusicTabKey)
    }

    /// 让宿主切到音乐 Tab 并调用插件开始播放（冷启动时等待插件加载完成）。
    /// 复用既有 GnoixMusicWidgetProviding 契约，保证新宿主兼容旧版音乐插件。
    @discardableResult
    static func playMusicFromShortcut() async -> Bool {
        requestMusicTab()
        for _ in 0..<50 {
            // 若音乐模块尚未实例化，主动创建一次（已加载插件才会生效）
            _ = ModuleRegistry.shared.instance(for: GnoixBuiltinModuleID.music)
            if let provider = ModuleRegistry.shared.nowPlaying as? GnoixMusicWidgetProviding {
                if let state = provider.widgetMusicState, state.hasTrack {
                    // 已有歌曲：正在播放则保持，暂停/中断则恢复播放
                    if !state.isPlaying {
                        provider.widgetTogglePlayPause()
                    }
                } else {
                    // 冷启动无歌曲/队列：触发播放队列或自动加载推荐歌单开播
                    provider.widgetPlayNext()
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }
}

/// 系统「快捷指令」App 中的一键播放音乐动作：打开 Gnoix 音乐页并开始播放。
@available(iOS 16.0, *)
public struct GnoixMusicPlayIntent: AppIntent {
    public static var title: LocalizedStringResource = "播放 Gnoix 音乐"

    public static var description = IntentDescription(
        "打开 Gnoix 并切换到音乐页面立即开始播放：已有歌曲时恢复播放，没有播放队列时自动加载推荐歌单开播。"
    )

    /// 打开 App 才能确保插件完成加载并展示正在播放的音乐页。
    public static var openAppWhenRun: Bool = true

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let started = await GnoixMusicShortcutCoordinate.playMusicFromShortcut()
        let message = started
            ? "正在播放 Gnoix 音乐"
            : "未能开始播放，请检查 Gnoix 音乐插件与音源是否可用"
        return .result(value: message, dialog: IntentDialog(stringLiteral: message))
    }
}
