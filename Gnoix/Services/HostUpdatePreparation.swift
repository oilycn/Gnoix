import Foundation
import UIKit
import AVFoundation
import MediaPlayer
import GnoixPluginKit

/// 宿主覆盖更新前的统一环境清理：
/// 音乐/音频后台播放、多任务保活与 PiP、位置后台保活、残留 OTA 保活音频、VPN 等
/// 都可能让旧进程持续活跃或占用系统资源，导致系统安装阶段卡住等待旧进程退出。
@MainActor
public enum HostUpdatePreparation {
    public static func prepareForHostUpdate(stopVPN: Bool) async {
        // 1. 暂停宿主进程内的音乐播放并清除锁屏 Now Playing
        if let provider = ModuleRegistry.shared.nowPlaying as? GnoixMusicWidgetProviding,
           let state = provider.widgetMusicState, state.isPlaying {
            provider.widgetTogglePlayPause()
            NSLog("[HostUpdatePreparation] 🔇 已暂停正在播放的 Gnoix 音乐")
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        // 2. 通知动态插件停止各自的保活能力（如定位插件 RelocPlugin 的 CoreLocation 后台保活）
        NotificationCenter.default.post(name: NSNotification.Name("GnoixPrepareForHostUpdate"), object: nil)

        // 3. 关闭全部多任务客态会话、画中画与宿主静音音频保活，避免客态音频/位置/扩展进程拖住旧宿主
        let manager = GnoixMultitaskManager.shared
        if manager.activePiPSessionId != nil {
            manager.stopPiP()
        }
        if !manager.sessions.isEmpty {
            NSLog("[HostUpdatePreparation] 🧹 更新前关闭 %ld 个多任务会话", manager.sessions.count)
            manager.terminateAllSessions()
        }
        MultitaskBackgroundKeepAlive.shared.cancelAutoStopTimer()
        MultitaskBackgroundKeepAlive.shared.update(for: [])

        // 4. 停止上一次 OTA/安装可能残留的保活音频、后台任务和本地服务
        InstallKeepAlive.shared.stop()
        OTAInstallerService.shared.endBackgroundKeepAlive()
        OTAInstallerService.shared.stopServers()

        // 5. 释放宿主 AVAudioSession，避免音乐/静音保活音频把进程维持在后台活跃态
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        // 6. 仅在签名完成、真正写入安装前才断开内置 VPN，避免影响前面的 Apple ID 联网签名流程
        if stopVPN {
            if await BuiltInLoopbackVPNManager.shared.stopAndWaitUntilDisconnected() {
                NSLog("[HostUpdatePreparation] 🔌 更新前已断开内置回环/代理 VPN")
            }
            if await ProxyVPNManager.shared.stopAndWaitUntilDisconnected() {
                NSLog("[HostUpdatePreparation] 🔌 更新前已断开代理 VPN")
            }
        }

        try? await Task.sleep(nanoseconds: 300_000_000)
    }
}
