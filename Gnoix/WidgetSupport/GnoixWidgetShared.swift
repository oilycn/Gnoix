import Foundation
import WidgetKit
import AppIntents

/// 宿主与 Widget 扩展共享的状态快照模型。
/// 数据写入宿主有权限的 App Group 容器；Widget 通过同一 App Group 读取。
public struct GnoixWidgetApp: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var daysRemaining: Int
    public var expirationDate: Date?
    public var colorIndex: Int

    public init(id: String, name: String, daysRemaining: Int, expirationDate: Date?, colorIndex: Int) {
        self.id = id
        self.name = name
        self.daysRemaining = daysRemaining
        self.expirationDate = expirationDate
        self.colorIndex = colorIndex
    }
}

/// 歌词行（歌曲内秒数 + 文案），宿主把当前行之后的若干行随快照下发，
/// widget 按行时间预生成 timeline 条目逐行切换，不靠高频 reload。
public struct GnoixWidgetLyricLine: Codable, Equatable, Sendable {
    public var time: Double
    public var text: String
    public init(time: Double, text: String) { self.time = time; self.text = text }
}

public struct GnoixWidgetMusicSnapshot: Codable, Equatable, Sendable {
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
    /// 真封面缩略图在 App Group 容器内的文件名（宿主写入，widget 读取）；nil=占位图。
    public var artworkFileName: String?
    /// 当前行之后的歌词行（含当前行），按 time 升序；nil/空=只有 lyricLine 单行。
    public var upcomingLyrics: [GnoixWidgetLyricLine]?

    public init(
        hasTrack: Bool = false,
        title: String = "",
        artist: String = "",
        album: String = "",
        lyricLine: String? = nil,
        currentTime: Double = 0,
        duration: Double = 0,
        isPlaying: Bool = false,
        qualityLabel: String = "320K",
        artworkSeed: Int = 0,
        artworkFileName: String? = nil,
        upcomingLyrics: [GnoixWidgetLyricLine]? = nil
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
        self.artworkFileName = artworkFileName
        self.upcomingLyrics = upcomingLyrics
    }

    public var progress: Double {
        guard duration > 0 else { return 0 }
        return min(1, max(0, currentTime / duration))
    }
}

public struct GnoixWidgetSnapshot: Codable, Equatable, Sendable {
    public var hasData: Bool
    public var updatedAt: Date
    public var certDaysRemaining: Int
    public var certIsValid: Bool
    public var certExpiryDate: Date?
    public var certChannelLabel: String
    public var nextRenewAppName: String?
    public var nextRenewDate: Date?
    public var pendingRenewCount: Int
    public var sideloadedActiveCount: Int
    /// Apple ID 7 天签名桌面应用数量（包含宿主自身）
    public var appleIDActiveCount: Int?
    /// 独立 P12 证书桌面应用数量（不占免费 Apple ID 3 槽位）
    public var p12ActiveCount: Int?
    public var sideloadedLimit: Int
    public var containerCount: Int
    public var enabledPluginCount: Int
    public var autoRenewEnabled: Bool
    public var autoRenewSubtitle: String
    public var apps: [GnoixWidgetApp]
    public var music: GnoixWidgetMusicSnapshot?
    public var hostVersion: String
    /// 小组件一键续签反馈：nil=无反馈，"running"/"succeeded"/"failed"（见 GnoixWidgetRenewState）。
    /// 可选字段，旧快照 JSON 缺失时解码为 nil，向后兼容。
    public var renewState: String?
    /// 续签反馈文案（成功摘要或失败原因首行），小组件大号可展示、通知携带全文。
    public var renewMessage: String?
    /// 反馈写入时间；小组件按时间窗过期展示，避免宿主被杀后「续签中」永久残留。
    public var renewUpdatedAt: Date?
    /// 续签当前阶段短文案（环内打印，如「请求描述文件」）；可选字段，旧快照缺失为 nil。
    public var renewStage: String?
    /// 续签进度分数 0...1（来自 AutoSignManager.progress）；可选字段，旧快照缺失为 nil。
    public var renewProgress: Double?

    public init(
        hasData: Bool = true,
        updatedAt: Date = Date(),
        certDaysRemaining: Int = 0,
        certIsValid: Bool = true,
        certExpiryDate: Date? = nil,
        certChannelLabel: String = "Apple ID 7 天签名",
        nextRenewAppName: String? = nil,
        nextRenewDate: Date? = nil,
        pendingRenewCount: Int = 0,
        sideloadedActiveCount: Int = 0,
        appleIDActiveCount: Int? = nil,
        p12ActiveCount: Int? = nil,
        sideloadedLimit: Int = 3,
        containerCount: Int = 0,
        enabledPluginCount: Int = 0,
        autoRenewEnabled: Bool = false,
        autoRenewSubtitle: String = "快捷指令与 URL 续签已就绪",
        apps: [GnoixWidgetApp] = [],
        music: GnoixWidgetMusicSnapshot? = nil,
        hostVersion: String = "",
        renewState: String? = nil,
        renewMessage: String? = nil,
        renewUpdatedAt: Date? = nil,
        renewStage: String? = nil,
        renewProgress: Double? = nil
    ) {
        self.hasData = hasData
        self.updatedAt = updatedAt
        self.certDaysRemaining = certDaysRemaining
        self.certIsValid = certIsValid
        self.certExpiryDate = certExpiryDate
        self.certChannelLabel = certChannelLabel
        self.nextRenewAppName = nextRenewAppName
        self.nextRenewDate = nextRenewDate
        self.pendingRenewCount = pendingRenewCount
        self.sideloadedActiveCount = sideloadedActiveCount
        self.appleIDActiveCount = appleIDActiveCount
        self.p12ActiveCount = p12ActiveCount
        self.sideloadedLimit = sideloadedLimit
        self.containerCount = containerCount
        self.enabledPluginCount = enabledPluginCount
        self.autoRenewEnabled = autoRenewEnabled
        self.autoRenewSubtitle = autoRenewSubtitle
        self.apps = apps
        self.music = music
        self.hostVersion = hostVersion
        self.renewState = renewState
        self.renewMessage = renewMessage
        self.renewUpdatedAt = renewUpdatedAt
        self.renewStage = renewStage
        self.renewProgress = renewProgress
    }

    public static let empty = GnoixWidgetSnapshot(
        hasData: false,
        certDaysRemaining: 0,
        certIsValid: false
    )

    public static let preview = GnoixWidgetSnapshot(
        hasData: true,
        certDaysRemaining: 6,
        certIsValid: true,
        certChannelLabel: "Apple ID 7 天签名",
        nextRenewAppName: "Facet",
        nextRenewDate: Date().addingTimeInterval(6 * 3600),
        pendingRenewCount: 1,
        sideloadedActiveCount: 2,
        appleIDActiveCount: 2,
        p12ActiveCount: 0,
        sideloadedLimit: 3,
        containerCount: 12,
        enabledPluginCount: 4,
        autoRenewEnabled: true,
        autoRenewSubtitle: "快捷指令与 URL 续签已就绪",
        apps: [
            GnoixWidgetApp(id: "com.example.facet", name: "Facet", daysRemaining: 6, expirationDate: Date().addingTimeInterval(6 * 86400), colorIndex: 0),
            GnoixWidgetApp(id: "com.example.chelaile", name: "车来了", daysRemaining: 2, expirationDate: Date().addingTimeInterval(2 * 86400), colorIndex: 1)
        ],
        music: GnoixWidgetMusicSnapshot(
            hasTrack: true,
            title: "晴天",
            artist: "周杰伦 · 洛雪音源",
            album: "叶惠美",
            lyricLine: "童年的荡秋千，随记忆一直晃到现在",
            currentTime: 84,
            duration: 269,
            isPlaying: true,
            qualityLabel: "50ms 预检 · 无损",
            artworkSeed: 2
        ),
        hostVersion: "1.3.36"
    )
}

/// 宿主与 Widget 共同使用的 App Group 快照存储工具。
public enum GnoixWidgetShared {
    public static let snapshotFileName = "GnoixWidgetSnapshot.json"
    public static let snapshotSchemaVersion = 1

    private struct SnapshotEnvelope: Codable {
        var version: Int
        var snapshot: GnoixWidgetSnapshot
    }

    /// 当前进程实际被授权的 App Group 标识列表（从自身 embedded.mobileprovision 解析）。
    public static var entitledAppGroups: [String] {
        var result: [String] = []
        if let profileURL = embeddedProvisionURL(),
           let groups = provisionAppGroups(from: profileURL) {
            result = groups
        }
        // 稳定排序：优先自身应用组，其次其余组
        return result.sorted { lhs, rhs in
            let lp = lhs.lowercased().hasPrefix("group.cn.oily.gnoix")
            let rp = rhs.lowercased().hasPrefix("group.cn.oily.gnoix")
            if lp != rp { return lp }
            return lhs < rhs
        }
    }

    /// 可访问的 App Group 容器 URL（宿主/Widget 各自按自身 entitlements 解析）。
    public static var accessibleContainerURLs: [URL] {
        let fm = FileManager.default
        var urls: [URL] = []
        for group in entitledAppGroups {
            if let url = fm.containerURL(forSecurityApplicationGroupIdentifier: group),
               !urls.contains(where: { $0.path == url.path }) {
                urls.append(url)
            }
        }
        return urls
    }

    /// 宿主写入最新状态快照，并保留一份到每个可访问 App Group。
    @discardableResult
    public static func writeSnapshot(_ snapshot: GnoixWidgetSnapshot) -> Bool {
        let envelope = SnapshotEnvelope(version: snapshotSchemaVersion, snapshot: snapshot)
        guard let data = try? JSONEncoder().encode(envelope) else { return false }
        let containers = accessibleContainerURLs
        guard !containers.isEmpty else { return false }
        var wrote = false
        for container in containers {
            let url = container.appendingPathComponent(snapshotFileName)
            do {
                try data.write(to: url, options: [.atomic])
                wrote = true
            } catch {
                // 尝试兼容旧设备：先写临时文件再替换
                let tmp = url.appendingPathExtension("tmp")
                if (try? data.write(to: tmp, options: [.atomic])) != nil {
                    try? FileManager.default.removeItem(at: url)
                    if (try? FileManager.default.moveItem(at: tmp, to: url)) != nil {
                        wrote = true
                    }
                }
            }
        }
        return wrote
    }

    /// Widget 读取宿主写入的状态快照。
    public static func loadSnapshot() -> GnoixWidgetSnapshot? {
        for container in accessibleContainerURLs {
            let url = container.appendingPathComponent(snapshotFileName)
            guard let data = try? Data(contentsOf: url) else { continue }
            if let envelope = try? JSONDecoder().decode(SnapshotEnvelope.self, from: data) {
                return envelope.snapshot
            }
            if let snapshot = try? JSONDecoder().decode(GnoixWidgetSnapshot.self, from: data) {
                return snapshot
            }
        }
        return nil
    }

    public static let artworkFileName = "GnoixWidgetArtwork.jpg"

    /// 宿主写入封面缩略图（JPEG）到每个可访问 App Group 容器。
    @discardableResult
    public static func writeArtworkData(_ data: Data) -> Bool {
        var wrote = false
        for container in accessibleContainerURLs {
            let url = container.appendingPathComponent(artworkFileName)
            if (try? data.write(to: url, options: [.atomic])) != nil { wrote = true }
        }
        return wrote
    }

    /// Widget 读取封面缩略图数据；无文件返回 nil 走占位图。
    public static func loadArtworkData() -> Data? {
        for container in accessibleContainerURLs {
            let url = container.appendingPathComponent(artworkFileName)
            if let data = try? Data(contentsOf: url), !data.isEmpty { return data }
        }
        return nil
    }

    /// Widget 按钮点击后先做乐观状态更新，减少等待宿主的延迟；宿主稍后会写回权威快照。
    public static func applyOptimisticMusicCommand(_ action: GnoixWidgetMusicCommandAction) {
        guard var snapshot = loadSnapshot(), var music = snapshot.music, music.hasTrack else { return }
        // 用旧 updatedAt 推算出当前播放进度，再以“现在”为新基准，避免切歌/暂停时进度跳变
        let elapsed = music.isPlaying
            ? min(max(0, music.duration > 0 ? music.duration : Double.greatestFiniteMagnitude),
                  max(0, music.currentTime + max(0, Date().timeIntervalSince(snapshot.updatedAt))))
            : max(0, music.currentTime)
        music.currentTime = music.duration > 0 ? min(elapsed, music.duration) : elapsed
        switch action {
        case .toggle:
            music.isPlaying.toggle()
        case .next, .previous:
            music.isPlaying = true
        }
        snapshot.music = music
        snapshot.updatedAt = Date()
        _ = writeSnapshot(snapshot)
    }

    /// 乐观写入续签反馈（扩展兜底路径先行显示「续签中」）；宿主随后 publish 权威快照覆盖。
    public static func applyOptimisticRenewFeedback(state: String, message: String?,
                                                    stage: String? = nil, progress: Double? = nil) {
        guard var snapshot = loadSnapshot() else { return }
        snapshot.renewState = state
        snapshot.renewMessage = message
        snapshot.renewUpdatedAt = Date()
        snapshot.renewStage = stage
        snapshot.renewProgress = progress
        _ = writeSnapshot(snapshot)
    }

    private static func embeddedProvisionURL() -> URL? {
        let candidates = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Optional(Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision"))
        ].compactMap { $0 }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func provisionAppGroups(from url: URL) -> [String]? {
        guard let data = try? Data(contentsOf: url),
              let xmlStart = "<?xml".data(using: .utf8),
              let plistEnd = "</plist>".data(using: .utf8),
              let start = data.range(of: xmlStart),
              let end = data.range(of: plistEnd, options: .backwards, in: start.lowerBound..<data.count) else {
            return nil
        }
        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else {
            return nil
        }
        return groups
    }
}

/// Widget kind 标识（宿主触发定点刷新时与扩展配置共用）。
public enum GnoixWidgetKinds {
    public static let status = "GnoixStatusWidget"
    public static let music = "GnoixMusicWidget"
}

/// Widget 可直接使用的深链。
public enum GnoixWidgetLinks {
    public static let open = URL(string: "gnoix://widget/open")!
    public static let renew = URL(string: "gnoix://widget/renew")!
    public static let sandbox = URL(string: "gnoix://widget/sandbox")!
    public static let vpn = URL(string: "gnoix://widget/vpn")!
    public static let plugins = URL(string: "gnoix://widget/plugins")!
    public static let importIPA = URL(string: "gnoix://widget/import")!
    public static let musicOpen = URL(string: "gnoix://widget/music")!
    public static let musicPlay = URL(string: "gnoix://widget/music/play")!
    public static let musicToggle = URL(string: "gnoix://widget/music/toggle")!
    public static let musicNext = URL(string: "gnoix://widget/music/next")!
    public static let musicPrevious = URL(string: "gnoix://widget/music/previous")!
}

// MARK: - Widget 音乐控制命令桥（不打开 App 直接控制播放）

public enum GnoixWidgetMusicCommandAction: String, Codable, Sendable {
    case toggle
    case next
    case previous

    public var legacyURL: URL {
        switch self {
        case .toggle: return GnoixWidgetLinks.musicToggle
        case .next: return GnoixWidgetLinks.musicNext
        case .previous: return GnoixWidgetLinks.musicPrevious
        }
    }
}

private struct GnoixWidgetPendingMusicCommand: Codable {
    let id: String
    let action: String
    let timestamp: Date
}

public enum GnoixWidgetMusicCommandBridge {
    public static let darwinNotificationName = "cn.oily.gnoix.widget.music.command"
    public static let pendingFileName = "GnoixWidgetPendingMusicCommand.json"

    /// 宿主进程内可直接执行的处理器（AppIntent 若在宿主进程执行，可绕过跨进程通知）。
    @MainActor public static var hostHandler: ((GnoixWidgetMusicCommandAction) -> Bool)?

    /// Widget / 宿主可调用：优先在宿主进程直接控制播放；否则写入 App Group 命令文件并发 Darwin 通知。
    @MainActor
    public static func dispatch(_ action: GnoixWidgetMusicCommandAction) {
        if let handler = hostHandler, handler(action) {
            return
        }
        writePendingCommand(action)
        GnoixWidgetShared.applyOptimisticMusicCommand(action)
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(darwinNotificationName as CFString),
            nil,
            nil,
            true
        )
        WidgetCenter.shared.reloadAllTimelines()
    }

    private static func writePendingCommand(_ action: GnoixWidgetMusicCommandAction) {
        let command = GnoixWidgetPendingMusicCommand(
            id: UUID().uuidString,
            action: action.rawValue,
            timestamp: Date()
        )
        guard let data = try? JSONEncoder().encode(command) else { return }
        for container in GnoixWidgetShared.accessibleContainerURLs {
            try? data.write(to: container.appendingPathComponent(pendingFileName), options: [.atomic])
        }
    }

    /// 宿主读取并消费待执行的 Widget 音乐命令；超时命令会被忽略，避免很久以后误播/误停。
    public static func consumePendingCommand(maxAge: TimeInterval = 15) -> GnoixWidgetMusicCommandAction? {
        let fm = FileManager.default
        var result: GnoixWidgetMusicCommandAction?
        for container in GnoixWidgetShared.accessibleContainerURLs {
            let url = container.appendingPathComponent(pendingFileName)
            guard fm.fileExists(atPath: url.path) else { continue }
            defer { try? fm.removeItem(at: url) }
            if result != nil { continue }
            guard let data = try? Data(contentsOf: url),
                  let command = try? JSONDecoder().decode(GnoixWidgetPendingMusicCommand.self, from: data) else { continue }
            let age = Date().timeIntervalSince(command.timestamp)
            guard age >= -60, age <= maxAge else { continue }
            result = GnoixWidgetMusicCommandAction(rawValue: command.action)
        }
        return result
    }
}

@available(iOS 17.0, *)
public struct GnoixWidgetMusicToggleIntent: AppIntent {
    public static var title: LocalizedStringResource { "播放或暂停 Gnoix 音乐" }
    public static var openAppWhenRun: Bool { false }
    public init() {}
    public func perform() async throws -> some IntentResult {
        await MainActor.run { GnoixWidgetMusicCommandBridge.dispatch(.toggle) }
        return .result()
    }
}

@available(iOS 17.0, *)
public struct GnoixWidgetMusicNextIntent: AppIntent {
    public static var title: LocalizedStringResource { "下一首 Gnoix 音乐" }
    public static var openAppWhenRun: Bool { false }
    public init() {}
    public func perform() async throws -> some IntentResult {
        await MainActor.run { GnoixWidgetMusicCommandBridge.dispatch(.next) }
        return .result()
    }
}

@available(iOS 17.0, *)
public struct GnoixWidgetMusicPreviousIntent: AppIntent {
    public static var title: LocalizedStringResource { "上一首 Gnoix 音乐" }
    public static var openAppWhenRun: Bool { false }
    public init() {}
    public func perform() async throws -> some IntentResult {
        await MainActor.run { GnoixWidgetMusicCommandBridge.dispatch(.previous) }
        return .result()
    }
}


// MARK: - Widget 一键续签（不打开 App）

/// 小组件续签反馈状态，写入快照 renewState 字段。
public enum GnoixWidgetRenewState: String, Codable, Sendable {
    case running
    case succeeded
    case failed

    /// 终态在小组件圆环上的停留时长（秒），到时 timeline 自动回落空闲天数显示，
    /// 不再常驻「续签成功」；失败多停 2 秒便于读原因。宿主延迟清反馈与此对齐。
    public var terminalDisplaySeconds: TimeInterval {
        switch self {
        case .succeeded: return 10
        case .failed: return 12
        case .running: return 600
        }
    }
}

private struct GnoixWidgetPendingRenewCommand: Codable {
    let id: String
    let timestamp: Date
}

/// 扩展兜底命令桥：正常路径下 AudioPlaybackIntent 在宿主进程执行、直调续签，
/// 不经过这里；仅当 perform 意外落在 Widget 扩展进程时，写命令文件 + Darwin
/// 通知请宿主代执行（宿主存活时立即消费，冷启动/回前台时在时效内补消费）。
public enum GnoixWidgetRenewCommandBridge {
    public static let darwinNotificationName = "cn.oily.gnoix.widget.renew.command"
    public static let pendingFileName = "GnoixWidgetPendingRenewCommand.json"
    /// 同一轮续签后的防连点保护期（秒）：覆盖「快速失败后马上二次点击」与
    /// 宿主冷启动期间连续点击排队的场景；续签仍在进行时由 running 快照继续拦截。
    public static let tapDebounceSeconds: TimeInterval = 3.0
    private static let tapGuardFolderName = "GnoixWidgetRenewTapGuard"

    private static func canonicalContainerURL() -> URL? {
        GnoixWidgetShared.accessibleContainerURLs.first
    }

    /// 跨进程抢占一次点击租约（mkdir 原子性）。返回 false 表示处于防连点窗口内。
    private static func acquireTapGuard(at now: Date) -> Bool {
        guard let root = canonicalContainerURL() else { return true }
        let fm = FileManager.default
        let guardURL = root.appendingPathComponent(tapGuardFolderName, isDirectory: true)
        if (try? fm.createDirectory(at: guardURL, withIntermediateDirectories: false)) != nil {
            return true
        }
        let attrs = try? fm.attributesOfItem(atPath: guardURL.path)
        let modified = (attrs?[.modificationDate] as? Date) ?? .distantPast
        if now.timeIntervalSince(modified) <= tapDebounceSeconds {
            return false
        }
        // 租约已过期：清理陈旧目录后重试一次（若被另一进程抢先则仍为 false）。
        try? fm.removeItem(at: guardURL)
        return (try? fm.createDirectory(at: guardURL, withIntermediateDirectories: false)) != nil
    }

    /// 快照里是否已有仍有效的「续签中」状态（用于拦截续签期间的重复点击）。
    private static func isRenewRunningVisible(at now: Date) -> Bool {
        guard let snapshot = GnoixWidgetShared.loadSnapshot(),
              snapshot.renewState == GnoixWidgetRenewState.running.rawValue,
              let at = snapshot.renewUpdatedAt else { return false }
        let age = now.timeIntervalSince(at)
        return age >= -60 && age <= GnoixWidgetRenewState.running.terminalDisplaySeconds
    }

    /// 小组件点击统一入口：
    /// 1. 先跨进程检查 running 状态与短时防连点租约，重复点击直接忽略并刷新当前动画；
    /// 2. 通过后立刻写入乐观 running 快照并定点刷新状态组件，保证点击后马上出现环动画与禁用态；
    /// 3. 扩展兜底路径随后写跨进程命令并通知宿主消费。
    @discardableResult
    public static func beginRenewTap(writePendingCommand: Bool) -> Bool {
        let now = Date()
        guard !isRenewRunningVisible(at: now), acquireTapGuard(at: now) else {
            WidgetCenter.shared.reloadTimelines(ofKind: GnoixWidgetKinds.status)
            return false
        }

        GnoixWidgetShared.applyOptimisticRenewFeedback(
            state: GnoixWidgetRenewState.running.rawValue,
            message: "正在后台续签全部应用…",
            stage: "准备续签…",
            progress: 0.05
        )
        WidgetCenter.shared.reloadTimelines(ofKind: GnoixWidgetKinds.status)

        if writePendingCommand {
            let command = GnoixWidgetPendingRenewCommand(id: UUID().uuidString, timestamp: now)
            if let data = try? JSONEncoder().encode(command) {
                for container in GnoixWidgetShared.accessibleContainerURLs {
                    try? data.write(to: container.appendingPathComponent(pendingFileName), options: [.atomic])
                }
            }
        }
        return true
    }

    /// 扩展侧兜底派发：先乐观显示「续签中」并刷新组件，再写命令并通知宿主。
    public static func dispatchFromExtension() {
        guard beginRenewTap(writePendingCommand: true) else { return }
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(darwinNotificationName as CFString),
            nil,
            nil,
            true
        )
    }

    /// 宿主读取并消费待执行的续签命令；超时命令忽略，避免很久以后误触发续签。
    /// 返回命令 id 供宿主去重（同一命令可能被 Darwin 通知与回前台各触发一次消费）。
    public static func consumePendingCommand(maxAge: TimeInterval = 180) -> String? {
        let fm = FileManager.default
        var result: String?
        for container in GnoixWidgetShared.accessibleContainerURLs {
            let url = container.appendingPathComponent(pendingFileName)
            guard fm.fileExists(atPath: url.path) else { continue }
            defer { try? fm.removeItem(at: url) }
            if result != nil { continue }
            guard let data = try? Data(contentsOf: url),
                  let command = try? JSONDecoder().decode(GnoixWidgetPendingRenewCommand.self, from: data) else { continue }
            let age = Date().timeIntervalSince(command.timestamp)
            guard age >= -60, age <= maxAge else { continue }
            result = command.id
        }
        return result
    }
}

/// 小组件一键续签 Intent（B′ 方案）。
///
/// 借用 AudioPlaybackIntent 语义：系统在宿主 App 进程（而非 Widget 扩展进程）
/// 执行 perform，且不把 App 带到前台，从而能在后台直调续签流水线、获得比
/// 扩展进程更长的执行窗口。本 Intent 并不播放音频，这是已知的语义借用风险；
/// 若系统将来收紧该行为，perform 落回扩展进程时走命令文件兜底（见上）。
///
/// 双 target 编译分流：Widget target 定义 GNOIX_WIDGET_EXTENSION，扩展侧
/// 不引用 AutoSignManager / Publisher（那些类型不在扩展 target 内，直引断编译）；
/// 宿主侧（GnoixHostUI）直调 Publisher.performWidgetRenew()，不依赖
/// hostHandler 注册时序，宿主被杀后冷启动执行同样成立。
@available(iOS 17.0, *)
public struct GnoixWidgetRenewIntent: AudioPlaybackIntent {
    public static var title: LocalizedStringResource { "一键续签全部应用" }
    public static var openAppWhenRun: Bool { false }
    /// 不出现在快捷指令/Siri 列表中，仅供小组件按钮调用；
    /// 快捷指令续签仍走既有 AutoRenewAppsIntent。
    public static var isDiscoverable: Bool { false }
    public init() {}
    public func perform() async throws -> some IntentResult {
        #if GNOIX_WIDGET_EXTENSION
        GnoixWidgetRenewCommandBridge.dispatchFromExtension()
        #else
        // 在任何 actor hop / 宿主 await 之前先完成乐观快照与防连点抢占：
        // 点击后小组件立即进入 running 动画态并禁用按钮，避免等待宿主调度造成空窗。
        if GnoixWidgetRenewCommandBridge.beginRenewTap(writePendingCommand: false) {
            await GnoixWidgetSnapshotPublisher.shared.performWidgetRenew()
        }
        #endif
        return .result()
    }
}
