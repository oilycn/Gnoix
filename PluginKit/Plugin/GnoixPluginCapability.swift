//
//  GnoixPluginCapability.swift
//  PluginKit
//
//  非 UI 能力型插件契约（例如旧版系统安装组件 Minimuxer）。
//  这类插件不需要注册 Tab 模块，只向宿主提供可调用的本地能力。
//

import Foundation

/// iOS 17.4 以下旧版 Lockdown 安装/描述文件注入能力提供者。
/// 由 MinimuxerPlugin 动态框架实现并注册，宿主主二进制不再静态链接 libminimuxer。
public protocol GnoixMinimuxerProvider: AnyObject {
    func resetState()
    func ensureStarted(pairingXML: String, logDirectory: String, forceRestart: Bool) throws
    func testDeviceConnection() -> Bool
    func targetMinimuxerAddress()
    func installApp(
        packagePath: String,
        bundleID: String,
        pairingXML: String,
        logDirectory: String,
        forceRestart: Bool,
        onProgress: @escaping (String, Double) -> Void
    ) throws
    func installProvisioningProfile(
        profileData: Data,
        pairingXML: String,
        logDirectory: String,
        forceRestart: Bool
    ) throws
}

/// 歌词行（歌曲内秒数 + 文案），供 Widget 按行时间预生成 timeline 逐行切换。
public struct GnoixMusicWidgetLyricLine: Sendable, Equatable {
    public var time: Double
    public var text: String
    public init(time: Double, text: String) { self.time = time; self.text = text }
}

/// 音乐插件向 Widget 暴露的当前播放状态快照。
public struct GnoixMusicWidgetState: Sendable, Equatable {
    public var hasTrack: Bool
    public var title: String
    public var artist: String
    public var album: String
    public var lyricLine: String?
    public var currentTime: Double
    public var duration: Double
    public var isPlaying: Bool
    public var qualityLabel: String
    public var artworkSeed: Int
    // 注意：本结构是已发布插件的二进制契约，字段与 init 签名不可增删，
    // 否则旧 .gnoixplugin dlopen 时符号/布局对不上导致加载失败。
    // 新数据一律走下方 GnoixMusicWidgetExtras 可选协议。

    public init(
        hasTrack: Bool,
        title: String,
        artist: String,
        album: String = "",
        lyricLine: String? = nil,
        currentTime: Double = 0,
        duration: Double = 0,
        isPlaying: Bool = false,
        qualityLabel: String = "320K",
        artworkSeed: Int = 0
    ) {
        self.hasTrack = hasTrack
        self.title = title
        self.artist = artist
        self.album = album
        self.lyricLine = lyricLine
        self.currentTime = currentTime
        self.duration = duration
        self.isPlaying = isPlaying
        self.qualityLabel = qualityLabel
        self.artworkSeed = artworkSeed
    }
}

/// 音乐插件可选能力：向宿主/Widget 提供当前播放状态并响应播放控制。
/// 插件未实现该协议时宿主仍可使用旧的 GnoixNowPlayingProviding 迷你播放器逻辑。
@MainActor
public protocol GnoixMusicWidgetProviding: AnyObject {
    var widgetMusicState: GnoixMusicWidgetState? { get }
    func widgetTogglePlayPause()
    func widgetPlayNext()
    func widgetPlayPrevious()
    /// 从锁屏/灵动岛 Now Playing 点击回到宿主时，直接展开全屏音乐播放器（#28）。
    func widgetPresentFullPlayer()
}

/// Widget 扩展数据（真封面 + 后续歌词行）。独立可选协议：
/// 旧插件不实现时宿主降级为占位封面+单行歌词，不影响加载。
public struct GnoixMusicWidgetExtras: Sendable, Equatable {
    /// 真封面 URL（宿主下载缩略图写 App Group）；nil=无封面走占位。
    public var artworkURL: String?
    /// 当前行起的后续歌词行（按 time 升序，上限由插件截断）。
    public var upcomingLyrics: [GnoixMusicWidgetLyricLine]
    public init(artworkURL: String? = nil, upcomingLyrics: [GnoixMusicWidgetLyricLine] = []) {
        self.artworkURL = artworkURL
        self.upcomingLyrics = upcomingLyrics
    }
}

@MainActor
public protocol GnoixMusicWidgetExtrasProviding: AnyObject {
    var widgetMusicExtras: GnoixMusicWidgetExtras? { get }
}

/// 宿主共享的能力插件注册表。
public final class GnoixPluginCapabilityRegistry: @unchecked Sendable {
    public static let shared = GnoixPluginCapabilityRegistry()

    public static let minimuxerCapabilityID = "minimuxer"

    private let lock = NSLock()
    private var registeredCapabilityIDs: Set<String> = []
    private var minimuxerProvider: GnoixMinimuxerProvider?

    private init() {}

    public func registerMinimuxerProvider(_ provider: GnoixMinimuxerProvider) {
        lock.lock()
        minimuxerProvider = provider
        registeredCapabilityIDs.insert(Self.minimuxerCapabilityID)
        lock.unlock()
    }

    /// 注册通用非 UI 能力插件 ID（供 TVBox 本地运行时等无需 Tab 的插件使用）。
    public func registerCapability(id: String) {
        let key = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        lock.lock()
        registeredCapabilityIDs.insert(key)
        lock.unlock()
    }

    public func hasCapability(id: String) -> Bool {
        let key = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.lock()
        defer { lock.unlock() }
        return registeredCapabilityIDs.contains(key)
    }

    public func currentMinimuxerProvider() -> GnoixMinimuxerProvider? {
        lock.lock()
        defer { lock.unlock() }
        return minimuxerProvider
    }

    public var hasMinimuxerProvider: Bool {
        currentMinimuxerProvider() != nil
    }
}
