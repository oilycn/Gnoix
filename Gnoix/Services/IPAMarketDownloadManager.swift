import Foundation
import GnoixPluginKit
import SwiftUI
import Combine
import UserNotifications

public enum MarketInstallDestination: String, Codable, CaseIterable {
    case sandbox = "sandbox"
    case springboard = "springboard"
    case plugin = "plugin"

    public var title: String {
        switch self {
        case .sandbox: return "沙盒容器"
        case .springboard: return "桌面应用"
        case .plugin: return "Gnoix 插件"
        }
    }

    public var badge: String {
        switch self {
        case .sandbox: return "免 JIT · 0 桌面名额"
        case .springboard: return "写入系统主屏幕"
        case .plugin: return "校验并安装到插件目录"
        }
    }
}

public enum MarketDownloadStatus: Equatable {
    case idle
    case downloading(progress: Double, speed: String, downloaded: String, total: String)
    case paused(progress: Double, downloaded: String, total: String)
    case installing(destination: MarketInstallDestination)
    case installed(destination: MarketInstallDestination)
    case failed(message: String)

    public var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }

    public var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }

    public var isInstalling: Bool {
        if case .installing = self { return true }
        return false
    }

    public var isDownloadingOrInstalling: Bool {
        switch self {
        case .downloading, .installing:
            return true
        default:
            return false
        }
    }

    public var currentProgress: Double {
        switch self {
        case .downloading(let progress, _, _, _):
            return progress
        case .paused(let progress, _, _):
            return progress
        case .installing:
            return 1.0
        default:
            return 0.0
        }
    }
}

// MARK: - 下载管理面板任务模型
public struct DownloadTaskItem: Identifiable, Equatable {
    public var id: Int { app.id }
    public let app: IPAMarketApp
    public let dest: MarketInstallDestination
    public let status: MarketDownloadStatus
    public let progress: Double
    public let downloadedText: String
    public let totalText: String
    public let isPaused: Bool
    public let isDownloading: Bool
    public let isInstalling: Bool

    public static func == (lhs: DownloadTaskItem, rhs: DownloadTaskItem) -> Bool {
        return lhs.id == rhs.id && lhs.progress == rhs.progress && lhs.isPaused == rhs.isPaused && lhs.isDownloading == rhs.isDownloading && lhs.isInstalling == rhs.isInstalling
    }
}

// MARK: - 下载任务底层上下文 (基于 HTTP Range 的跨节点/跨网络字节级断点续传)
final class MarketDownloadTaskContext: @unchecked Sendable {
    let appId: Int
    var app: IPAMarketApp
    let dest: MarketInstallDestination
    var currentURL: URL

    var downloadedBytes: Int64 = 0
    var totalExpectedBytes: Int64 = 0

    var fileHandle: FileHandle? = nil
    var dataTask: URLSessionDataTask? = nil

    var isSwitchingNode: Bool = false
    var isPaused: Bool = false
    var isCancelled: Bool = false
    var pausedBySystemBackground: Bool = false
    var hasRetriedAfter416: Bool = false

    var lastUIUpdateTime: TimeInterval = 0
    var speedCalcBytes: Int64 = 0
    var speedCalcTime: TimeInterval = CACurrentMediaTime()
    var currentSpeedText: String = ""

    let stateLock = NSLock()

    init(app: IPAMarketApp, dest: MarketInstallDestination, currentURL: URL) {
        self.appId = app.id
        self.app = app
        self.dest = dest
        self.currentURL = currentURL
        self.totalExpectedBytes = Int64(app.size)
    }

    func closeFileHandle() {
        stateLock.lock()
        let handle = fileHandle
        fileHandle = nil
        stateLock.unlock()
        if let handle {
            try? handle.synchronize()
            try? handle.close()
        }
    }

    /// 获取并清空当前绑定的 task（确保先于 cancel 修改，避免旧回调污染新任务）
    func detachTask() -> URLSessionDataTask? {
        stateLock.lock()
        let task = dataTask
        dataTask = nil
        stateLock.unlock()
        return task
    }
}

/// 持久化下载元数据（用于冷启动 / 切后台被挂起后恢复精确字节断点与安装目标）
struct PersistedMarketDownloadMeta: Codable {
    let app: IPAMarketApp
    let dest: MarketInstallDestination
    let currentURLString: String
    let targetBundleIDOverride: String?
    let targetAppleIDOverride: String?
    let targetSigningRouteRawValue: String?
    let downloadedBytes: Int64
    let totalExpectedBytes: Int64
    let isPaused: Bool
}

// MARK: - 跨线程/非隔离任务注册表与持久化文件管理器
final class MarketDownloadRegistry: @unchecked Sendable {
    static let shared = MarketDownloadRegistry()
    private let lock = NSLock()
    private var contexts: [Int: MarketDownloadTaskContext] = [:]

    private init() {}

    func get(_ appId: Int) -> MarketDownloadTaskContext? {
        lock.lock()
        defer { lock.unlock() }
        return contexts[appId]
    }

    func set(_ context: MarketDownloadTaskContext?, for appId: Int) {
        lock.lock()
        defer { lock.unlock() }
        if let ctx = context {
            contexts[appId] = ctx
        } else {
            contexts.removeValue(forKey: appId)
        }
    }

    func allContexts() -> [MarketDownloadTaskContext] {
        lock.lock()
        defer { lock.unlock() }
        return Array(contexts.values)
    }

    static func tempDirectoryURL() -> URL {
        // 使用 Application Support/MarketDownloads 持久化 .downloading 分片，防止系统清理 /tmp 丢失已下载断点
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("MarketDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func downloadingFileURL(for appId: Int) -> URL {
        return tempDirectoryURL().appendingPathComponent("MarketApp_\(appId).downloading")
    }

    static func resumeDataURL(for appId: Int) -> URL {
        return tempDirectoryURL().appendingPathComponent("MarketApp_\(appId).resumedata")
    }

    static func finalPackageURL(for appId: Int, isPlugin: Bool) -> URL {
        let ext = isPlugin ? "gnoixplugin" : "ipa"
        return tempDirectoryURL().appendingPathComponent("MarketApp_\(appId).\(ext)")
    }

    static func finalIPAURL(for appId: Int) -> URL {
        return finalPackageURL(for: appId, isPlugin: false)
    }

    static func finalPluginURL(for appId: Int) -> URL {
        return finalPackageURL(for: appId, isPlugin: true)
    }

    static func metadataFileURL() -> URL {
        return tempDirectoryURL().appendingPathComponent("MarketDownloadsMetadata.json")
    }

    static func hasPersistedMetadata() -> Bool {
        return FileManager.default.fileExists(atPath: metadataFileURL().path)
    }

    static func diskFileSize(at url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return 0
        }
        return size.int64Value
    }

    static func persistMetadata(_ metas: [Int: PersistedMarketDownloadMeta]) {
        let url = metadataFileURL()
        if metas.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        if let data = try? JSONEncoder().encode(metas) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func loadMetadata() -> [Int: PersistedMarketDownloadMeta] {
        let url = metadataFileURL()
        guard let data = try? Data(contentsOf: url),
              let metas = try? JSONDecoder().decode([Int: PersistedMarketDownloadMeta].self, from: data) else {
            return [:]
        }
        return metas
    }
}

@MainActor
public final class IPAMarketDownloadManager: NSObject, ObservableObject {
    public static let shared = IPAMarketDownloadManager()
    public nonisolated static let backgroundSessionIdentifier = "cn.oily.gnoix.ipa-market.background-download"

    @Published public var downloadStates: [Int: MarketDownloadStatus] = [:]
    @Published public var alertMessage: String? = nil
    @Published public var showAlert: Bool = false
    /// 借壳更新/安装时绑定的目标 Bundle ID Override（按 app.id 隔离，避免并发下载串台）
    private var targetBundleIDOverrides: [Int: String] = [:]
    /// 安装弹窗临时选中的签名账号 Override（按 app.id 隔离，仅作用于该次安装）
    private var targetAppleIDOverrides: [Int: String] = [:]
    /// 安装弹窗临时选中的签名通道 Override（按 app.id 隔离）
    private var targetSigningRouteOverrides: [Int: SigningRoute] = [:]
    /// 沙盒目的地安装前设置（由安装弹窗「安装设置」透传，下载完成后应用到容器安装）
    private var targetSandboxSettings: [Int: PreInstallSettings] = [:]
    /// 沙盒目的地安装显示名覆盖（由安装弹窗「安装设置 → 软件名称」透传）
    private var targetSandboxDisplayNames: [Int: String] = [:]

    // 全局活跃任务看板 (供主界面横幅展示)
    @Published public var activeTaskTitle: String? = nil
    @Published public var activeTaskProgress: Double = 0.0
    @Published public var isAnyTaskRunning: Bool = false

    private var activeDownloadsMetadata: [Int: (app: IPAMarketApp, dest: MarketInstallDestination, lastBytes: Int64, lastTime: TimeInterval)] = [:]
    private var taskProgressMap: [Int: Double] = [:]
    private var installingTaskIds: Set<Int> = []
    private var activeInstallBackgroundTasks: [Int: UIBackgroundTaskIdentifier] = [:]
    private var activeDownloadBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var foregroundObserver: NSObjectProtocol?
    private var session: URLSession!

    override private init() {
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 7200
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = 6
        config.allowsCellularAccess = true
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: nil)

        restorePersistedTasksOnLaunch()

        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.resumeSystemBackgroundPausedTasksIfNeeded()
            }
        }
    }

    deinit {
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
    }

    /// 兼容 AppDelegate 后台 URLSession 唤醒接口（已切换至流式 HTTP Range 引擎，直接释放回调）
    public func handleBackgroundSessionEvents(completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    // MARK: - 持久化元数据与后台保活

    private func persistAllTaskMetadata() {
        var metas: [Int: PersistedMarketDownloadMeta] = [:]
        for (appId, info) in activeDownloadsMetadata {
            // 已进入安装阶段或已完成的任务不再持久化（防止自签覆盖 Gnoix 自身强杀进程后，新版本重启残留幽灵任务）
            if installingTaskIds.contains(appId) {
                continue
            }
            if let st = downloadStates[appId] {
                switch st {
                case .installing, .installed:
                    continue
                default:
                    break
                }
            }
            let ctx = getContext(for: appId)
            let isPaused = downloadStates[appId]?.isPaused ?? (ctx?.isPaused ?? true)
            let diskBytes = MarketDownloadRegistry.diskFileSize(at: MarketDownloadRegistry.downloadingFileURL(for: appId))
            let downloadedBytes = max(diskBytes, ctx?.downloadedBytes ?? info.lastBytes)
            let totalExpected = ctx?.totalExpectedBytes ?? Int64(info.app.size)
            let urlString = ctx?.currentURL.absoluteString ?? info.app.directDownloadURL.absoluteString
            metas[appId] = PersistedMarketDownloadMeta(
                app: info.app,
                dest: info.dest,
                currentURLString: urlString,
                targetBundleIDOverride: targetBundleIDOverrides[appId],
                targetAppleIDOverride: targetAppleIDOverrides[appId],
                targetSigningRouteRawValue: targetSigningRouteOverrides[appId]?.rawValue,
                downloadedBytes: downloadedBytes,
                totalExpectedBytes: totalExpected,
                isPaused: isPaused
            )
        }
        MarketDownloadRegistry.persistMetadata(metas)
    }

    private func restorePersistedTasksOnLaunch() {
        // 清理上一次进程遗留的孤立完整临时包 MarketApp_*.ipa / MarketApp_*.gnoixplugin（如通过 URL 覆盖更新 Gnoix 自身时旧进程被强杀导致未来得及清理）
        let fm = FileManager.default
        let downloadDir = MarketDownloadRegistry.tempDirectoryURL()
        if let files = try? fm.contentsOfDirectory(at: downloadDir, includingPropertiesForKeys: nil) {
            for fileURL in files {
                let name = fileURL.lastPathComponent
                if name.hasPrefix("MarketApp_") && (name.hasSuffix(".ipa") || name.hasSuffix(".gnoixplugin")) {
                    try? fm.removeItem(at: fileURL)
                }
            }
        }

        let savedMetas = MarketDownloadRegistry.loadMetadata()
        guard !savedMetas.isEmpty else { return }

        var restoredAny = false
        for (appId, meta) in savedMetas {
            let partialFile = MarketDownloadRegistry.downloadingFileURL(for: appId)
            let diskBytes = MarketDownloadRegistry.diskFileSize(at: partialFile)

            // 仅当未完成的 .downloading 分片确实存在时才恢复断点；已完成并移交安装的记录直接丢弃
            if diskBytes <= 0 {
                try? fm.removeItem(at: MarketDownloadRegistry.finalIPAURL(for: appId))
                try? fm.removeItem(at: MarketDownloadRegistry.finalPluginURL(for: appId))
                continue
            }

            let targetURL = URL(string: meta.currentURLString) ?? meta.app.directDownloadURL
            let ctx = MarketDownloadTaskContext(app: meta.app, dest: meta.dest, currentURL: targetURL)
            ctx.downloadedBytes = diskBytes
            ctx.totalExpectedBytes = max(meta.totalExpectedBytes, Int64(meta.app.size))
            ctx.isPaused = true
            setContext(ctx, for: appId)

            if let override = meta.targetBundleIDOverride, !override.isEmpty {
                targetBundleIDOverrides[appId] = override
            }
            if let appleID = meta.targetAppleIDOverride, !appleID.isEmpty {
                targetAppleIDOverrides[appId] = appleID
            }
            if let routeRaw = meta.targetSigningRouteRawValue,
               let route = SigningRoute(rawValue: routeRaw),
               route != .automatic {
                targetSigningRouteOverrides[appId] = route
            }

            let expected = ctx.totalExpectedBytes
            let prog = expected > 0 ? min(max(Double(diskBytes) / Double(expected), 0.0), 0.99) : 0.0
            let downloadedMB = String(format: "%.1f MB", Double(diskBytes) / 1048576.0)
            let totalMB = expected > 0 ? String(format: "%.1f MB", Double(expected) / 1048576.0) : meta.app.formattedSize

            activeDownloadsMetadata[appId] = (meta.app, meta.dest, diskBytes, CACurrentMediaTime())
            taskProgressMap[appId] = prog
            downloadStates[appId] = .paused(progress: prog, downloaded: downloadedMB, total: totalMB)
            restoredAny = true
            NSLog("[IPAMarketDownload] 💾 已恢复本地断点《%@》(%lld / %lld 字节)", meta.app.title, diskBytes, expected)
        }

        if restoredAny {
            refreshGlobalBanner()
        }
        persistAllTaskMetadata()
    }

    private func ensureDownloadBackgroundTask() {
        guard activeDownloadBackgroundTask == .invalid else { return }
        activeDownloadBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "GnoixMarketRangeDownload") { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleDownloadBackgroundTaskExpiring()
            }
        }
    }

    private func endDownloadBackgroundTaskIfIdle() {
        let hasActiveDownloading = downloadStates.values.contains { $0.isDownloading }
        guard !hasActiveDownloading, activeDownloadBackgroundTask != .invalid else { return }
        let bgId = activeDownloadBackgroundTask
        activeDownloadBackgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(bgId)
    }

    private func handleDownloadBackgroundTaskExpiring() {
        var suspendedCount = 0
        for (appId, st) in downloadStates where st.isDownloading {
            guard let context = getContext(for: appId) else { continue }
            context.stateLock.lock()
            context.isPaused = true
            context.pausedBySystemBackground = true
            context.stateLock.unlock()

            let oldTask = context.detachTask()
            oldTask?.cancel()
            context.closeFileHandle()

            let diskBytes = MarketDownloadRegistry.diskFileSize(at: MarketDownloadRegistry.downloadingFileURL(for: appId))
            let totalBytes = context.totalExpectedBytes > 0 ? context.totalExpectedBytes : Int64(context.app.size)
            let prog = totalBytes > 0 ? min(max(Double(diskBytes) / Double(totalBytes), 0.0), 0.99) : st.currentProgress
            let dlText = String(format: "%.1f MB", Double(diskBytes) / 1048576.0)
            let totalText = totalBytes > 0 ? String(format: "%.1f MB", Double(totalBytes) / 1048576.0) : context.app.formattedSize

            downloadStates[appId] = .paused(progress: prog, downloaded: dlText, total: totalText)
            taskProgressMap[appId] = prog
            suspendedCount += 1
        }
        if suspendedCount > 0 {
            refreshGlobalBanner()
            persistAllTaskMetadata()
            NSLog("[IPAMarketDownload] 🌙 后台保活时间即将到期，已安全刷盘暂停 %d 个下载任务，切回前台将自动续传", suspendedCount)
        }
        if activeDownloadBackgroundTask != .invalid {
            let bgId = activeDownloadBackgroundTask
            activeDownloadBackgroundTask = .invalid
            UIApplication.shared.endBackgroundTask(bgId)
        }
    }

    private func resumeSystemBackgroundPausedTasksIfNeeded() {
        for (appId, info) in activeDownloadsMetadata {
            guard status(for: appId).isPaused, let context = getContext(for: appId) else { continue }
            context.stateLock.lock()
            let shouldAutoResume = context.pausedBySystemBackground && !context.isCancelled
            context.pausedBySystemBackground = false
            context.stateLock.unlock()
            if shouldAutoResume {
                resumeDownload(app: info.app)
            }
        }
    }

    nonisolated private func getContext(for appId: Int) -> MarketDownloadTaskContext? {
        return MarketDownloadRegistry.shared.get(appId)
    }

    nonisolated private func setContext(_ context: MarketDownloadTaskContext?, for appId: Int) {
        MarketDownloadRegistry.shared.set(context, for: appId)
    }

    public func status(for appId: Int) -> MarketDownloadStatus {
        return downloadStates[appId] ?? .idle
    }

    // MARK: - 开始 / 恢复下载

    /// 开始下载并安装指定应用（若磁盘已有 .downloading 分片则自动通过 Range 续传）
    public func startDownloadAndInstall(
        app: IPAMarketApp,
        destination: MarketInstallDestination,
        targetBundleIDOverride: String? = nil,
        signingRouteOverride: SigningRoute? = nil,
        appleIDOverride: String? = nil,
        isUpdate: Bool = false
    ) {
        if let current = downloadStates[app.id], current.isDownloadingOrInstalling {
            return
        }
        let destination: MarketInstallDestination = app.isGnoixPluginAsset ? .plugin : destination
        let pendingRoute = AutoSignManager.shared.takePendingInstallSigningRoute()
        let pendingAppleID = AutoSignManager.shared.pendingInstallAppleID?.trimmingCharacters(in: .whitespacesAndNewlines)
        AutoSignManager.shared.pendingInstallAppleID = nil

        if destination == .springboard {
            let trimmedOverride = targetBundleIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
            var resolvedBundleIDOverride: String? = (trimmedOverride?.isEmpty == false) ? trimmedOverride : nil
            var resolvedRoute: SigningRoute? = {
                if let explicit = signingRouteOverride, explicit != .automatic {
                    return explicit
                }
                if let pendingRoute, pendingRoute != .automatic {
                    return pendingRoute
                }
                return nil
            }()
            let trimmedAppleID = appleIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
            var resolvedAppleID: String? = {
                if let trimmedAppleID, !trimmedAppleID.isEmpty, resolvedRoute != .customCertificate {
                    return trimmedAppleID
                }
                if let pendingAppleID, !pendingAppleID.isEmpty, resolvedRoute != .customCertificate {
                    return pendingAppleID
                }
                return nil
            }()

            // 商店更新或未显式指定账号/通道时，自动匹配本地已安装应用的归属账号与签名通道，防止误用当前活跃账号浪费配额；
            // 全新安装仅在 Bundle ID 精确命中时才绑定，避免名称前缀兜底把「Music」误绑到「Music-X」的借壳 ID 与旧账号
            if isUpdate || (resolvedRoute == nil && resolvedAppleID == nil) {
                if let owner = MarketAppInstallHelper.matchedSideloadedInstallOwner(for: app, exactBundleIDOnly: !isUpdate) {
                    if resolvedRoute == nil && owner.route != .automatic {
                        resolvedRoute = owner.route
                    }
                    if resolvedBundleIDOverride == nil {
                        resolvedBundleIDOverride = owner.bundleIDOverride
                    }
                    if (resolvedRoute ?? owner.route) == .appleID && resolvedAppleID == nil {
                        if let email = owner.appleID, !email.isEmpty {
                            resolvedAppleID = email
                        } else if let reason = owner.blockReason, !reason.isEmpty {
                            downloadStates[app.id] = .failed(message: reason)
                            alertMessage = "无法更新《\(app.title)》：\n\(reason)"
                            showAlert = true
                            return
                        }
                    }
                    NSLog("[IPAMarketDownload] 👤 商店更新/安装自动匹配原归属: 《%@》 通道=%@ 账号=%@ Team=%@", app.title, resolvedRoute?.title ?? "自动", resolvedAppleID ?? "当前默认", owner.expectedTeamID ?? "未知")
                }
            }

            if let resolvedBundleIDOverride, !resolvedBundleIDOverride.isEmpty {
                targetBundleIDOverrides[app.id] = resolvedBundleIDOverride
            } else {
                targetBundleIDOverrides.removeValue(forKey: app.id)
            }
            if let resolvedRoute, resolvedRoute != .automatic {
                targetSigningRouteOverrides[app.id] = resolvedRoute
            } else {
                targetSigningRouteOverrides.removeValue(forKey: app.id)
            }
            if let resolvedAppleID, !resolvedAppleID.isEmpty, resolvedRoute != .customCertificate {
                targetAppleIDOverrides[app.id] = resolvedAppleID
            } else {
                targetAppleIDOverrides.removeValue(forKey: app.id)
            }
        } else {
            targetBundleIDOverrides.removeValue(forKey: app.id)
            targetSigningRouteOverrides.removeValue(forKey: app.id)
            targetAppleIDOverrides.removeValue(forKey: app.id)
            // 沙盒目的地消费安装弹窗配置：捕获后立即清空全局 pending，避免配置被静默丢弃或残留污染下一次安装
            if let settings = AutoSignManager.shared.pendingInstallSettings {
                if let old = targetSandboxSettings[app.id] {
                    old.cleanupStagedTweaks()
                }
                targetSandboxSettings[app.id] = settings
                AutoSignManager.shared.pendingInstallSettings = nil
            }
            let pendingName = AutoSignManager.shared.pendingInstallDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            AutoSignManager.shared.pendingInstallDisplayName = nil
            let resolvedName: String? = {
                if let pendingName, !pendingName.isEmpty { return pendingName }
                return targetSandboxSettings[app.id]?.trimmedDisplayName
            }()
            if let resolvedName, !resolvedName.isEmpty {
                targetSandboxDisplayNames[app.id] = resolvedName
            } else {
                targetSandboxDisplayNames.removeValue(forKey: app.id)
            }
        }

        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.prepare()
        gen.impactOccurred()

        // 若本地已存有之前未完成的 .downloading 文件，直接保留进度准备 Range 续传
        let partialFile = MarketDownloadRegistry.downloadingFileURL(for: app.id)
        let existingBytes = MarketDownloadRegistry.diskFileSize(at: partialFile)
        let totalExpected = Int64(app.size)
        let initialProg: Double = (totalExpected > 0 && existingBytes > 0)
            ? min(max(Double(existingBytes) / Double(totalExpected), 0.02), 0.99)
            : 0.02

        let initialDownloadedText = String(format: "%.1f MB", Double(existingBytes) / 1048576.0)
        let totalMB = totalExpected > 0 ? String(format: "%.1f MB", Double(totalExpected) / 1048576.0) : app.formattedSize
        downloadStates[app.id] = .downloading(progress: initialProg, speed: "", downloaded: initialDownloadedText, total: totalMB)
        taskProgressMap[app.id] = initialProg
        activeDownloadsMetadata[app.id] = (app, destination, existingBytes, CACurrentMediaTime())
        refreshGlobalBanner()
        ensureDownloadBackgroundTask()

        Task {
            var targetApp = app

            // 若应用尚未填充 IPA 下载直链，先进行按需解析
            if (targetApp.customDownloadURL == nil || targetApp.customDownloadURL?.isEmpty == true) {
                if targetApp.sourceID == MarketSourceManager.builtinHiWikiID || targetApp.bundleID?.hasPrefix("org.github.") == true {
                    let (resolvedURL, resolvedSize) = await HiWikiMarketHelper.resolveDirectIPA(for: targetApp)
                    if let rURL = resolvedURL, !rURL.isEmpty {
                        targetApp.customDownloadURL = rURL
                        targetApp.downloadUrl = rURL
                        if resolvedSize > 0 {
                            targetApp.size = resolvedSize
                        }
                        await MainActor.run {
                            if var list = MarketSourceManager.shared.sourceAppsMap[targetApp.sourceID],
                               let idx = list.firstIndex(where: { $0.id == targetApp.id }) {
                                list[idx] = targetApp
                                MarketSourceManager.shared.sourceAppsMap[targetApp.sourceID] = list
                            }
                        }
                    }
                }
            }

            let downloadURL = targetApp.directDownloadURL
            guard downloadURL.absoluteString != "https://github.com", downloadURL.scheme != nil, !downloadURL.absoluteString.isEmpty else {
                await MainActor.run {
                    self.downloadStates[targetApp.id] = .failed(message: "未能获取到该开源项目的 IPA 下载直链")
                    self.showAlert = true
                    self.alertMessage = "未能获取到《\(targetApp.title)》的有效 IPA 下载直链，请检查网络或稍后重试。"
                    self.activeDownloadsMetadata.removeValue(forKey: targetApp.id)
                    self.taskProgressMap.removeValue(forKey: targetApp.id)
                    self.refreshGlobalBanner()
                    self.endDownloadBackgroundTaskIfIdle()
                }
                return
            }

            await MainActor.run {
                // 若用户在解析直链期间已取消，则不再启动
                guard self.activeDownloadsMetadata[targetApp.id] != nil else { return }
                let context = MarketDownloadTaskContext(app: targetApp, dest: destination, currentURL: downloadURL)
                context.downloadedBytes = MarketDownloadRegistry.diskFileSize(at: partialFile)
                self.setContext(context, for: targetApp.id)
                self.activeDownloadsMetadata[targetApp.id] = (targetApp, destination, context.downloadedBytes, CACurrentMediaTime())
                self.startOrResumeTask(for: context)
            }
        }
    }

    /// 核心发起器：始终以磁盘实际 `.downloading` 文件字节数为准发送 HTTP `Range: bytes=<N>-` 续传
    private func startOrResumeTask(for context: MarketDownloadTaskContext) {
        let partialFile = MarketDownloadRegistry.downloadingFileURL(for: context.appId)
        let existingBytes = MarketDownloadRegistry.diskFileSize(at: partialFile)

        context.stateLock.lock()
        context.isSwitchingNode = false
        context.isPaused = false
        context.isCancelled = false
        context.pausedBySystemBackground = false
        context.downloadedBytes = existingBytes
        context.speedCalcBytes = existingBytes
        context.speedCalcTime = CACurrentMediaTime()
        context.lastUIUpdateTime = 0
        let appTitle = context.app.title
        let sourceName = context.app.sourceName
        let currentURL = context.currentURL
        context.stateLock.unlock()

        var request = URLRequest(url: currentURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) GnoixStore/1.0", forHTTPHeaderField: "User-Agent")

        if existingBytes > 0 {
            request.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
            NSLog("[IPAMarketDownload] ⚡️ 字节级断点续传《%@》，已就绪 %lld 字节，发送 Range: bytes=%lld- (URL: %@)", appTitle, existingBytes, existingBytes, currentURL.absoluteString)
        } else {
            NSLog("[IPAMarketDownload] 🚀 启动全量下载《%@》(源: %@, URL: %@)...", appTitle, sourceName, currentURL.absoluteString)
        }

        let task = session.dataTask(with: request)
        task.taskDescription = "\(context.appId)"

        context.stateLock.lock()
        context.dataTask = task
        context.stateLock.unlock()

        ensureDownloadBackgroundTask()
        persistAllTaskMetadata()
        task.resume()
    }

    /// 切换暂停 / 恢复下载
    public func toggleDownloadPause(for app: IPAMarketApp) {
        let current = status(for: app.id)
        if current.isDownloading {
            pauseDownload(appId: app.id)
        } else if current.isPaused {
            resumeDownload(app: app)
        }
    }

    /// 暂停下载（刷盘关闭文件句柄并完整保留已下载分片，支持随时或切换节点后从断点续传）
    public func pauseDownload(appId: Int) {
        guard let context = getContext(for: appId) else { return }
        let gen = UIImpactFeedbackGenerator(style: .light)
        gen.prepare()
        gen.impactOccurred()

        context.stateLock.lock()
        context.isPaused = true
        context.pausedBySystemBackground = false
        let totalBytes = context.totalExpectedBytes > 0 ? context.totalExpectedBytes : Int64(context.app.size)
        let appTitle = context.app.title
        let formattedSize = context.app.formattedSize
        context.stateLock.unlock()

        let currentTask = context.detachTask()
        currentTask?.cancel()
        context.closeFileHandle()

        let diskBytes = MarketDownloadRegistry.diskFileSize(at: MarketDownloadRegistry.downloadingFileURL(for: appId))
        context.stateLock.lock()
        context.downloadedBytes = diskBytes
        context.stateLock.unlock()

        let progress = totalBytes > 0
            ? min(max(Double(diskBytes) / Double(totalBytes), 0.0), 0.99)
            : (downloadStates[appId]?.currentProgress ?? 0.0)
        let downloadedMB = String(format: "%.1f MB", Double(diskBytes) / 1048576.0)
        let totalMB = totalBytes > 0 ? String(format: "%.1f MB", Double(totalBytes) / 1048576.0) : formattedSize

        downloadStates[appId] = .paused(progress: progress, downloaded: downloadedMB, total: totalMB)
        taskProgressMap[appId] = progress
        if var info = activeDownloadsMetadata[appId] {
            info.lastBytes = diskBytes
            activeDownloadsMetadata[appId] = info
        }
        refreshGlobalBanner()
        persistAllTaskMetadata()
        endDownloadBackgroundTaskIfIdle()
        NSLog("[IPAMarketDownload] ⏸️ 已暂停《%@》(已保留断点 %lld 字节)", appTitle, diskBytes)
    }

    /// 恢复下载（即使在暂停期间切换了加速节点，也绝不清零本地分片，直接以 Range 请求新节点）
    public func resumeDownload(app: IPAMarketApp) {
        guard let context = getContext(for: app.id) else {
            let defaultDest: MarketInstallDestination = AutoSignManager.shared.isAdHocDirectSignMode ? .springboard : .sandbox
            startDownloadAndInstall(app: app, destination: defaultDest)
            return
        }

        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.prepare()
        gen.impactOccurred()

        let diskBytes = MarketDownloadRegistry.diskFileSize(at: MarketDownloadRegistry.downloadingFileURL(for: app.id))
        let newURL = context.app.directDownloadURL

        context.stateLock.lock()
        context.currentURL = newURL
        context.downloadedBytes = diskBytes
        context.hasRetriedAfter416 = false
        let totalBytes = context.totalExpectedBytes > 0 ? context.totalExpectedBytes : Int64(context.app.size)
        context.stateLock.unlock()

        let currentProgress = totalBytes > 0
            ? min(max(Double(diskBytes) / Double(totalBytes), 0.02), 0.99)
            : (downloadStates[app.id]?.currentProgress ?? 0.02)
        let downloadedMB = String(format: "%.1f MB", Double(diskBytes) / 1048576.0)
        let totalMB = totalBytes > 0 ? String(format: "%.1f MB", Double(totalBytes) / 1048576.0) : app.formattedSize

        downloadStates[app.id] = .downloading(progress: currentProgress, speed: "", downloaded: downloadedMB, total: totalMB)
        taskProgressMap[app.id] = currentProgress
        refreshGlobalBanner()

        startOrResumeTask(for: context)
        NSLog("[IPAMarketDownload] ▶️ 恢复 HTTP Range 断点续传《%@》(自 %@ / %lld 字节处继续)...", app.title, downloadedMB, diskBytes)
    }

    /// 取消下载并彻底重置
    public func cancelDownload(appId: Int) {
        let gen = UIImpactFeedbackGenerator(style: .light)
        gen.prepare()
        gen.impactOccurred()

        if let context = getContext(for: appId) {
            context.stateLock.lock()
            context.isCancelled = true
            context.pausedBySystemBackground = false
            context.stateLock.unlock()
            let task = context.detachTask()
            task?.cancel()
            context.closeFileHandle()
        }

        setContext(nil, for: appId)
        activeDownloadsMetadata.removeValue(forKey: appId)
        taskProgressMap.removeValue(forKey: appId)
        installingTaskIds.remove(appId)
        targetBundleIDOverrides.removeValue(forKey: appId)
        downloadStates[appId] = .idle
        refreshGlobalBanner()
        persistAllTaskMetadata()
        endDownloadBackgroundTaskIfIdle()

        // 彻底删除本地断点与临时安装包文件
        try? FileManager.default.removeItem(at: MarketDownloadRegistry.resumeDataURL(for: appId))
        try? FileManager.default.removeItem(at: MarketDownloadRegistry.downloadingFileURL(for: appId))
        try? FileManager.default.removeItem(at: MarketDownloadRegistry.finalIPAURL(for: appId))
        try? FileManager.default.removeItem(at: MarketDownloadRegistry.finalPluginURL(for: appId))
        NSLog("[IPAMarketDownload] 🛑 已彻底取消下载任务《%d》并清除临时文件", appId)
    }

    /// 获取当前所有活跃或暂停的任务项清单 (供下载中心面板使用)
    public var activeTaskList: [DownloadTaskItem] {
        return activeDownloadsMetadata.values.map { meta in
            let st = downloadStates[meta.app.id] ?? .idle
            let prog = taskProgressMap[meta.app.id] ?? (st.currentProgress)
            let context = getContext(for: meta.app.id)
            let currentBytes = context?.downloadedBytes ?? meta.lastBytes
            let dlText = String(format: "%.1f MB", Double(currentBytes) / 1048576.0)
            let totalBytes = (context?.totalExpectedBytes ?? 0) > 0 ? context!.totalExpectedBytes : Int64(meta.app.size)
            let totalText = totalBytes > 0 ? String(format: "%.1f MB", Double(totalBytes) / 1048576.0) : meta.app.formattedSize
            return DownloadTaskItem(
                app: meta.app,
                dest: meta.dest,
                status: st,
                progress: prog,
                downloadedText: dlText,
                totalText: totalText,
                isPaused: st.isPaused,
                isDownloading: st.isDownloading,
                isInstalling: st.isInstalling
            )
        }.sorted { $0.app.title < $1.app.title }
    }

    /// 全部暂停
    public func pauseAll() {
        for (appId, _) in activeDownloadsMetadata {
            let st = status(for: appId)
            if st.isDownloading {
                pauseDownload(appId: appId)
            }
        }
    }

    /// 全部恢复
    public func resumeAll() {
        for (_, meta) in activeDownloadsMetadata {
            let st = status(for: meta.app.id)
            if st.isPaused {
                resumeDownload(app: meta.app)
            }
        }
    }

    /// 全部取消
    public func cancelAll() {
        let appIds = Array(activeDownloadsMetadata.keys)
        for appId in appIds {
            cancelDownload(appId: appId)
        }
    }

    // MARK: - 切换加速节点 (真正无缝跨源 HTTP Range 断点续传，绝不清零重下)

    public func switchAccelerationNode(to node: AccelerationNode) {
        GitHubAccelerationHelper.currentNode = node
        NSLog("[IPAMarketDownload] 🌐 已切换全局加速节点至: %@ (%@)", node.name, node.prefix)

        let activeContexts = MarketDownloadRegistry.shared.allContexts()

        for context in activeContexts {
            let st = status(for: context.appId)
            if st.isDownloading {
                // 先在锁外刷新/关闭旧文件句柄，并解除旧 dataTask 引用再取消，杜绝旧节点晚到的回调误写新任务
                context.stateLock.lock()
                context.isSwitchingNode = true
                context.hasRetriedAfter416 = false
                let newURL = context.app.directDownloadURL
                context.currentURL = newURL
                context.stateLock.unlock()

                let oldTask = context.detachTask()
                oldTask?.cancel()
                context.closeFileHandle()

                let diskBytes = MarketDownloadRegistry.diskFileSize(at: MarketDownloadRegistry.downloadingFileURL(for: context.appId))
                context.stateLock.lock()
                context.downloadedBytes = diskBytes
                context.stateLock.unlock()

                startOrResumeTask(for: context)
                NSLog("[IPAMarketDownload] 🔀 《%@》已保留 %lld 字节，切换至新节点续传: %@", context.app.title, diskBytes, newURL.absoluteString)
            } else if st.isPaused {
                // 已暂停的任务也同步更新目标 URL，恢复时直接按新节点 Range 续传
                context.stateLock.lock()
                context.currentURL = context.app.directDownloadURL
                context.hasRetriedAfter416 = false
                context.stateLock.unlock()
                persistAllTaskMetadata()
            }
        }
    }

    // MARK: - 全局看板与通知

    private func refreshGlobalBanner() {
        let activeCount = activeDownloadsMetadata.count
        if activeCount == 0 && installingTaskIds.isEmpty {
            self.isAnyTaskRunning = false
            self.activeTaskTitle = nil
            self.activeTaskProgress = 0.0
            return
        }

        self.isAnyTaskRunning = true

        if let installingId = installingTaskIds.first, let meta = activeDownloadsMetadata[installingId] {
            if activeCount > 1 {
                self.activeTaskTitle = "正在安装《\(meta.app.title)》(其余 \(activeCount - 1) 个下载中)..."
            } else {
                switch meta.dest {
                case .plugin:
                    self.activeTaskTitle = "正在安装插件《\(meta.app.title)》..."
                case .springboard:
                    self.activeTaskTitle = "正在安装《\(meta.app.title)》..."
                case .sandbox:
                    self.activeTaskTitle = "正在安装《\(meta.app.title)》到沙盒..."
                }
            }
            self.activeTaskProgress = 0.98
            return
        }

        if activeCount == 1, let (appId, meta) = activeDownloadsMetadata.first {
            let prog = taskProgressMap[appId] ?? 0.02
            let percent = Int(prog * 100)
            self.activeTaskTitle = "正在下载《\(meta.app.title)》(\(percent)%)..."
            self.activeTaskProgress = prog
            return
        }

        if activeCount > 1 {
            var sumProg: Double = 0.0
            for (id, _) in activeDownloadsMetadata {
                sumProg += (taskProgressMap[id] ?? 0.02)
            }
            let avgProg = sumProg / Double(activeCount)
            let percent = Int(avgProg * 100)
            self.activeTaskTitle = "正在同时下载 \(activeCount) 个应用 (\(percent)%)..."
            self.activeTaskProgress = avgProg
        }
    }

    private func sendNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    // MARK: - 内部辅助：完成校验与安装调度

    private func endInstallBackgroundTask(for appId: Int) {
        if let bgId = activeInstallBackgroundTasks.removeValue(forKey: appId), bgId != .invalid {
            UIApplication.shared.endBackgroundTask(bgId)
        }
    }

    private func completeDownloadAndDispatchInstall(for context: MarketDownloadTaskContext) {
        let appId = context.appId
        let isPlugin = context.dest == .plugin || context.app.isGnoixPluginAsset
        let partialFile = MarketDownloadRegistry.downloadingFileURL(for: appId)
        let finalPackage = MarketDownloadRegistry.finalPackageURL(for: appId, isPlugin: isPlugin)
        let fm = FileManager.default

        context.closeFileHandle()
        endDownloadBackgroundTaskIfIdle()

        // 若是正常完成（而非由 416 已先移位），将 .downloading 重命名为对应扩展名（.gnoixplugin / .ipa）
        if fm.fileExists(atPath: partialFile.path) {
            try? fm.removeItem(at: finalPackage)
            do {
                try fm.moveItem(at: partialFile, to: finalPackage)
            } catch {
                self.downloadStates[appId] = .failed(message: "安装包保存失败: \(error.localizedDescription)")
                self.cleanupTask(appId: appId)
                return
            }
        }

        guard fm.fileExists(atPath: finalPackage.path) else {
            self.downloadStates[appId] = .failed(message: "安装包保存失败: 临时文件已丢失")
            self.cleanupTask(appId: appId)
            return
        }

        // 1. 严格校验下载文件大小（插件包至少 2KB，IPA 包至少 10KB）
        let minPackageSize: Int64 = isPlugin ? 2048 : 10240
        if let fileAttributes = try? fm.attributesOfItem(atPath: finalPackage.path),
           let fileSize = fileAttributes[.size] as? Int64 {
            if fileSize < minPackageSize {
                let title = context.app.title
                self.downloadStates[appId] = .failed(message: "下载文件损坏或直链已失效")
                self.alertMessage = "下载《\(title)》失败:\n服务器返回的文件异常（大小仅 \(fileSize) 字节），可能源下载链接已失效或防盗链拦截。"
                self.showAlert = true
                try? fm.removeItem(at: finalPackage)
                self.cleanupTask(appId: appId)
                return
            }
            context.stateLock.lock()
            context.downloadedBytes = fileSize
            context.totalExpectedBytes = fileSize
            context.app.size = fileSize
            context.stateLock.unlock()
            MarketSourceManager.shared.updateAppSize(appId: appId, realSize: fileSize)
            if var meta = self.activeDownloadsMetadata[appId] {
                meta.app.size = fileSize
                self.activeDownloadsMetadata[appId] = meta
            }
        }

        // 2. 严格校验文件头部 ZIP 魔数 (前两字节必须为 "PK" 即 0x50, 0x4B)
        if let handle = try? FileHandle(forReadingFrom: finalPackage) {
            let header = handle.readData(ofLength: 2)
            try? handle.close()
            if header != Data([0x50, 0x4B]) {
                let title = context.app.title
                self.downloadStates[appId] = .failed(message: isPlugin ? "非有效 Gnoix 插件包" : "非有效 IPA 安装包")
                self.alertMessage = isPlugin
                    ? "下载插件《\(title)》失败:\n下载的内容并非有效 Gnoix 插件包（服务器可能返回了网页错误页面）。"
                    : "下载《\(title)》失败:\n下载的内容并非标准 IPA 安装包（服务器可能返回了网页错误页面）。"
                self.showAlert = true
                try? fm.removeItem(at: finalPackage)
                self.cleanupTask(appId: appId)
                return
            }
        }

        // 3. 移交安装 (申请后台任务额度，确保后台下载完成后有充足时间完成容器安装或重签)
        self.downloadStates[appId] = .installing(destination: context.dest)
        self.installingTaskIds.insert(appId)
        self.refreshGlobalBanner()
        self.persistAllTaskMetadata()

        endInstallBackgroundTask(for: appId)
        let bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "GnoixMarketInstall-\(appId)") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endInstallBackgroundTask(for: appId)
            }
        }
        if bgTaskId != .invalid {
            activeInstallBackgroundTasks[appId] = bgTaskId
        }

        Task {
            // GitHub 来源 IPA：下载完成后解析真实 Bundle ID，用于订阅源/本地源与已安装应用精确匹配
            if context.dest != .plugin,
               let repoFullName = context.app.githubRepoFullName
                ?? GitHubRepoSubscriptionManager.repoFullName(fromGitHubPlaceholderBundleID: context.app.bundleID) {
                let learnedMeta = await Task.detached(priority: .utility) {
                    try? IPAParserService.shared.inspectIPA(at: finalPackage)
                }.value
                if let learnedMeta {
                    GitHubRepoSubscriptionManager.shared.recordInstalledMetadata(
                        repoFullName: repoFullName,
                        assetName: context.app.githubAssetName,
                        bundleID: learnedMeta.bundleID,
                        appName: learnedMeta.appName,
                        version: learnedMeta.version
                    )
                }
            }
            switch context.dest {
            case .plugin:
                NSLog("[IPAMarketDownload] 🧩 下载完成，正在校验并安装 Gnoix 插件《%@》...", context.app.title)
                do {
                    let manifest = try await ModulePluginLoader.shared.installPluginAsync(from: finalPackage)
                    try? fm.removeItem(at: finalPackage)
                    await MainActor.run {
                        if let repoFullName = context.app.githubRepoFullName {
                            GitHubRepoSubscriptionManager.shared.recordInstalledMetadata(
                                repoFullName: repoFullName,
                                assetName: context.app.githubAssetName,
                                bundleID: "gnoix.plugin.\(manifest.id)",
                                appName: manifest.name,
                                version: manifest.version
                            )
                        }
                        ModulePluginLoader.shared.refreshDiscoveredRecords()
                        self.downloadStates[appId] = .installed(destination: .plugin)
                        let needsEmbed = ModulePluginLoader.shared.requiresBundleEmbedToLoadPlugins
                        var toastMsg = needsEmbed
                            ? "「\(manifest.name)」v\(manifest.version) 已下载暂存。当前为分发证书，请前往「Gnoix 插件 → 已安装」内嵌重签后生效。"
                            : "「\(manifest.name)」v\(manifest.version) 已校验并安装，彻底退出重开 Gnoix 后生效。"
                        if let notice = ModulePluginLoader.shared.lastInstallResignNotice,
                           !notice.isEmpty,
                           !needsEmbed {
                            toastMsg += "\n" + notice
                        }
                        GnoixToastCenter.shared.showSuccess(toastMsg, title: "插件安装完成")
                        self.sendNotification(title: "插件安装完成", body: "「\(manifest.name)」v\(manifest.version) 已安装")
                        self.cleanupTask(appId: appId)
                    }
                } catch {
                    try? fm.removeItem(at: finalPackage)
                    await MainActor.run {
                        let msg = error.localizedDescription
                        self.downloadStates[appId] = .failed(message: msg)
                        self.alertMessage = "安装插件《\(context.app.title)》失败:\n\(msg)"
                        self.showAlert = true
                        GnoixToastCenter.shared.showNotice(msg, title: "插件安装失败", isSuccess: false)
                        self.sendNotification(title: "插件安装失败", body: "《\(context.app.title)》安装未完成: \(msg)")
                        self.cleanupTask(appId: appId)
                    }
                }

            case .sandbox:
                NSLog("[IPAMarketDownload] 📦 下载完成，正在将《%@》安装到沙盒容器...", context.app.title)
                let (sandboxSettings, sandboxDisplayName) = await MainActor.run {
                    (self.targetSandboxSettings[appId], self.targetSandboxDisplayNames[appId])
                }
                let (success, message) = await GnoixContainerService.shared.installIPAIntoContainer(
                    ipaURL: finalPackage,
                    overrideDisplayName: sandboxDisplayName,
                    installSettings: sandboxSettings
                )
                try? fm.removeItem(at: finalPackage)

                await MainActor.run {
                    if success {
                        self.downloadStates[appId] = .installed(destination: .sandbox)
                        self.sendNotification(title: "安装完成", body: "🎉 《\(context.app.title)》已成功安装至沙盒容器！")
                        GnoixContainerService.shared.scanInstalledApps(force: true)
                    } else {
                        self.downloadStates[appId] = .failed(message: message)
                        self.alertMessage = "安装《\(context.app.title)》至沙盒容器失败:\n\(message)"
                        self.showAlert = true
                        self.sendNotification(title: "安装失败", body: "《\(context.app.title)》沙盒安装未完成: \(message)")
                    }
                    self.cleanupTask(appId: appId)
                }

            case .springboard:
                let (explicitOverride, routeOverride, appleIDOverride, blockError) = await MainActor.run { () -> (String?, SigningRoute?, String?, String?) in
                    var resolvedOverride: String? = {
                        if let bound = self.targetBundleIDOverrides[appId], !bound.isEmpty {
                            return bound
                        }
                        // 若用户未通过弹窗显式指定其他借壳 ID，则自动检查该应用此前是否以借壳方式自签安装
                        let manualPending = AutoSignManager.shared.pendingTargetBundleIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if manualPending.isEmpty {
                            // 下载完成兜底同样只允许 Bundle ID 精确命中，名称前缀不参与借壳绑定
                            return MarketAppInstallHelper.matchedSideloadedBundleID(for: context.app, exactBundleIDOnly: true)
                        }
                        return nil
                    }()
                    var resolvedRoute = self.targetSigningRouteOverrides[appId]
                    var resolvedAppleID = self.targetAppleIDOverrides[appId]
                    if resolvedRoute == nil && resolvedAppleID == nil {
                        if let owner = MarketAppInstallHelper.matchedSideloadedInstallOwner(for: context.app, exactBundleIDOnly: true) {
                            if owner.route != .automatic {
                                resolvedRoute = owner.route
                            }
                            if resolvedOverride == nil {
                                resolvedOverride = owner.bundleIDOverride
                            }
                            if owner.route == .appleID {
                                if let email = owner.appleID, !email.isEmpty {
                                    resolvedAppleID = email
                                } else if let reason = owner.blockReason, !reason.isEmpty {
                                    return (resolvedOverride, resolvedRoute, nil, reason)
                                }
                            }
                        }
                    }
                    return (resolvedOverride, resolvedRoute, resolvedAppleID, nil)
                }
                if let blockError {
                    try? fm.removeItem(at: finalPackage)
                    await MainActor.run {
                        self.downloadStates[appId] = .failed(message: blockError)
                        self.alertMessage = "无法更新《\(context.app.title)》：\n\(blockError)"
                        self.showAlert = true
                        self.sendNotification(title: "自签更新已中止", body: "《\(context.app.title)》: \(blockError)")
                        self.cleanupTask(appId: appId)
                    }
                    return
                }
                if let explicitOverride {
                    NSLog("[IPAMarketDownload] 🔏 下载完成，识别到借壳 Bundle ID (%@)，正在为《%@》原位覆盖自签更新 (账号: %@)...", explicitOverride, context.app.title, appleIDOverride ?? "当前默认")
                } else {
                    NSLog("[IPAMarketDownload] 🔏 下载完成，正在将《%@》自签安装到桌面 (账号: %@)...", context.app.title, appleIDOverride ?? "当前默认")
                }
                let (success, _, message) = await AutoSignManager.shared.installExternalIPA(
                    url: finalPackage,
                    targetBundleIDOverride: explicitOverride,
                    signingRouteOverride: routeOverride,
                    appleIDOverride: appleIDOverride
                )
                try? fm.removeItem(at: finalPackage)

                await MainActor.run {
                    if success {
                        self.downloadStates[appId] = .installed(destination: .springboard)
                        self.sendNotification(title: "自签安装完成", body: "🎉 《\(context.app.title)》已写入桌面！")
                    } else {
                        self.downloadStates[appId] = .failed(message: message)
                        self.alertMessage = "自签安装《\(context.app.title)》失败:\n\(message)"
                        self.showAlert = true
                        self.sendNotification(title: "自签安装失败", body: "《\(context.app.title)》自签未完成: \(message)")
                    }
                    self.cleanupTask(appId: appId)
                }
            }
        }
    }

    private func cleanupTask(appId: Int) {
        self.endInstallBackgroundTask(for: appId)
        self.installingTaskIds.remove(appId)
        self.taskProgressMap.removeValue(forKey: appId)
        self.activeDownloadsMetadata.removeValue(forKey: appId)
        self.targetBundleIDOverrides.removeValue(forKey: appId)
        self.targetAppleIDOverrides.removeValue(forKey: appId)
        self.targetSigningRouteOverrides.removeValue(forKey: appId)
        if let sandboxSettings = self.targetSandboxSettings.removeValue(forKey: appId) {
            sandboxSettings.cleanupStagedTweaks()
        }
        self.targetSandboxDisplayNames.removeValue(forKey: appId)
        self.setContext(nil, for: appId)
        try? FileManager.default.removeItem(at: MarketDownloadRegistry.resumeDataURL(for: appId))
        self.refreshGlobalBanner()
        self.persistAllTaskMetadata()
        self.endDownloadBackgroundTaskIfIdle()
    }

    nonisolated private static func isCurrentTask(_ task: URLSessionTask, on context: MarketDownloadTaskContext) -> Bool {
        context.stateLock.lock()
        let match = (context.dataTask === task)
        context.stateLock.unlock()
        return match
    }

    nonisolated private static func parseContentRangeTotal(_ headerValue: String?) -> Int64? {
        guard let headerValue, let slashIndex = headerValue.lastIndex(of: "/") else { return nil }
        let totalStr = headerValue[headerValue.index(after: slashIndex)...].trimmingCharacters(in: .whitespaces)
        return Int64(totalStr)
    }

    nonisolated private static func fileStartsWithZIPMagic(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        let header = handle.readData(ofLength: 2)
        try? handle.close()
        return header == Data([0x50, 0x4B])
    }
}

// MARK: - URLSessionDataDelegate (流式分块落盘 + 跨节点 HTTP Range 断点续传)
extension IPAMarketDownloadManager: URLSessionDataDelegate {
    public nonisolated func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let idStr = dataTask.taskDescription, let appId = Int(idStr),
              let context = getContext(for: appId),
              Self.isCurrentTask(dataTask, on: context),
              let httpResponse = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }

        let statusCode = httpResponse.statusCode
        let partialFile = MarketDownloadRegistry.downloadingFileURL(for: appId)
        let contentRange = (httpResponse.allHeaderFields["Content-Range"] ?? httpResponse.allHeaderFields["content-range"]) as? String

        if statusCode == 206 {
            context.stateLock.lock()
            let existing = MarketDownloadRegistry.diskFileSize(at: partialFile)
            var totalLength: Int64 = Self.parseContentRangeTotal(contentRange) ?? -1
            if totalLength <= 0 && response.expectedContentLength > 0 {
                totalLength = existing + response.expectedContentLength
            }
            if totalLength <= 0 {
                totalLength = Int64(context.app.size)
            }
            context.downloadedBytes = existing
            context.totalExpectedBytes = max(totalLength, existing)
            let realTotal = context.totalExpectedBytes
            if realTotal > 0 {
                context.app.size = realTotal
            }
            context.stateLock.unlock()

            if realTotal > 0 {
                Task { @MainActor in
                    MarketSourceManager.shared.updateAppSize(appId: appId, realSize: realTotal)
                    if var meta = self.activeDownloadsMetadata[appId] {
                        meta.app.size = realTotal
                        self.activeDownloadsMetadata[appId] = meta
                    }
                }
            }

            do {
                let handle = try FileHandle(forWritingTo: partialFile)
                try handle.seekToEnd()
                context.stateLock.lock()
                let stillCurrent = (context.dataTask === dataTask)
                if stillCurrent {
                    context.fileHandle = handle
                }
                context.stateLock.unlock()

                if stillCurrent {
                    completionHandler(.allow)
                    NSLog("[IPAMarketDownload] ✅ 断点续传握手成功 (HTTP 206)！已下载: %lld，总计: %lld 字节", existing, realTotal)
                } else {
                    try? handle.close()
                    completionHandler(.cancel)
                }
            } catch {
                NSLog("[IPAMarketDownload] ❌ 无法以追加模式打开断点文件: %@", error.localizedDescription)
                completionHandler(.cancel)
            }

        } else if statusCode == 200 {
            // 服务器不支持 Range 或首次从 0 开始下载
            context.stateLock.lock()
            context.downloadedBytes = 0
            if response.expectedContentLength > 0 {
                context.totalExpectedBytes = response.expectedContentLength
            } else if context.app.size > 0 {
                context.totalExpectedBytes = Int64(context.app.size)
            }
            let realTotal = context.totalExpectedBytes
            if realTotal > 0 {
                context.app.size = realTotal
            }
            context.stateLock.unlock()

            if realTotal > 0 {
                Task { @MainActor in
                    MarketSourceManager.shared.updateAppSize(appId: appId, realSize: realTotal)
                    if var meta = self.activeDownloadsMetadata[appId] {
                        meta.app.size = realTotal
                        self.activeDownloadsMetadata[appId] = meta
                    }
                }
            }

            context.closeFileHandle()
            try? FileManager.default.removeItem(at: partialFile)
            FileManager.default.createFile(atPath: partialFile.path, contents: nil)

            do {
                let handle = try FileHandle(forWritingTo: partialFile)
                context.stateLock.lock()
                let stillCurrent = (context.dataTask === dataTask)
                if stillCurrent {
                    context.fileHandle = handle
                }
                context.stateLock.unlock()

                if stillCurrent {
                    completionHandler(.allow)
                    NSLog("[IPAMarketDownload] ℹ️ 全量传输建立 (HTTP 200)，总大小: %lld 字节", realTotal)
                } else {
                    try? handle.close()
                    completionHandler(.cancel)
                }
            } catch {
                NSLog("[IPAMarketDownload] ❌ 无法创建本地写入文件: %@", error.localizedDescription)
                completionHandler(.cancel)
            }

        } else if statusCode == 416 {
            // 416 Range Not Satisfiable: 先核对是否其实已完整下载，否则仅在未重试过时清空重下 1 次
            let existing = MarketDownloadRegistry.diskFileSize(at: partialFile)
            let rangeTotal = Self.parseContentRangeTotal(contentRange) ?? Int64(context.app.size)
            let minPackageSize: Int64 = (context.dest == .plugin || context.app.isGnoixPluginAsset) ? 2048 : 10240
            if existing >= minPackageSize && rangeTotal > 0 && existing == rangeTotal && Self.fileStartsWithZIPMagic(at: partialFile) {
                NSLog("[IPAMarketDownload] ✅ 收到 HTTP 416 但本地已完整 (%lld 字节)，直接进入安装", existing)
                _ = context.detachTask()
                context.closeFileHandle()
                completionHandler(.cancel)
                Task { @MainActor in
                    self.completeDownloadAndDispatchInstall(for: context)
                }
                return
            }

            context.stateLock.lock()
            let canRetryFresh = !context.hasRetriedAfter416
            if canRetryFresh {
                context.hasRetriedAfter416 = true
                context.downloadedBytes = 0
            }
            let title = context.app.title
            context.stateLock.unlock()

            _ = context.detachTask()
            context.closeFileHandle()
            completionHandler(.cancel)

            if canRetryFresh {
                NSLog("[IPAMarketDownload] ⚠️ 收到 HTTP 416，重置失效分片并从头重下《%@》...", title)
                try? FileManager.default.removeItem(at: partialFile)
                Task { @MainActor in
                    guard self.getContext(for: appId) != nil else { return }
                    self.startOrResumeTask(for: context)
                }
            } else {
                Task { @MainActor in
                    self.downloadStates[appId] = .failed(message: "服务器拒绝续传 (HTTP 416)")
                    self.cleanupTask(appId: appId)
                }
            }

        } else {
            NSLog("[IPAMarketDownload] ❌ 节点响应异常 (HTTP %ld)", statusCode)
            _ = context.detachTask()
            context.closeFileHandle()
            completionHandler(.cancel)
            let title = context.app.title
            Task { @MainActor in
                self.downloadStates[appId] = .failed(message: "服务器异常 (HTTP \(statusCode))")
                self.alertMessage = "下载《\(title)》失败:\n服务器返回异常状态码 HTTP \(statusCode)。"
                self.showAlert = true
                self.cleanupTask(appId: appId)
            }
        }
    }

    public nonisolated func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        guard let idStr = dataTask.taskDescription, let appId = Int(idStr),
              let context = getContext(for: appId) else {
            return
        }

        var writeError: Error? = nil
        var shouldUpdateUI = false
        var currentBytes: Int64 = 0
        var totalBytes: Int64 = 0
        var speedText = ""
        var formattedSize = ""

        context.stateLock.lock()
        guard context.dataTask === dataTask, let handle = context.fileHandle else {
            context.stateLock.unlock()
            return
        }
        do {
            try handle.write(contentsOf: data)
            context.downloadedBytes += Int64(data.count)
            let now = CACurrentMediaTime()
            if now - context.lastUIUpdateTime >= 0.25 {
                context.lastUIUpdateTime = now
                let elapsed = now - context.speedCalcTime
                if elapsed >= 0.5 {
                    let speedBps = Double(context.downloadedBytes - context.speedCalcBytes) / elapsed
                    let speedMB = speedBps / 1048576.0
                    context.currentSpeedText = String(format: "%.1f MB/s", max(speedMB, 0))
                    context.speedCalcBytes = context.downloadedBytes
                    context.speedCalcTime = now
                }
                currentBytes = context.downloadedBytes
                totalBytes = context.totalExpectedBytes > 0 ? context.totalExpectedBytes : Int64(context.app.size)
                speedText = context.currentSpeedText
                formattedSize = context.app.formattedSize
                shouldUpdateUI = true
            }
        } catch {
            writeError = error
        }
        context.stateLock.unlock()

        if let writeError {
            _ = context.detachTask()
            context.closeFileHandle()
            dataTask.cancel()
            NSLog("[IPAMarketDownload] ❌ 写入下载分片失败: %@", writeError.localizedDescription)
            Task { @MainActor in
                self.downloadStates[appId] = .failed(message: "磁盘写入失败: \(writeError.localizedDescription)")
                self.cleanupTask(appId: appId)
            }
            return
        }

        guard shouldUpdateUI else { return }

        let prog: Double = totalBytes > 0
            ? min(max(Double(currentBytes) / Double(totalBytes), 0.02), 0.99)
            : 0.5
        let downloadedMB = String(format: "%.1f MB", Double(currentBytes) / 1048576.0)
        let totalMB = totalBytes > 0 ? String(format: "%.1f MB", Double(totalBytes) / 1048576.0) : formattedSize

        Task { @MainActor in
            guard self.getContext(for: appId) != nil else { return }
            self.downloadStates[appId] = .downloading(progress: prog, speed: speedText, downloaded: downloadedMB, total: totalMB)
            self.taskProgressMap[appId] = prog
            self.refreshGlobalBanner()
        }
    }

    public nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let idStr = task.taskDescription, let appId = Int(idStr),
              let context = getContext(for: appId) else {
            return
        }

        // 仅当完成回调属于当前活跃任务时才修改上下文；已被切换节点/暂停/取消替换的旧任务直接忽略
        context.stateLock.lock()
        guard context.dataTask === task else {
            context.stateLock.unlock()
            return
        }
        context.dataTask = nil
        let isSwitching = context.isSwitchingNode
        let isPaused = context.isPaused
        let isCancelled = context.isCancelled
        let totalExpected = context.totalExpectedBytes > 0 ? context.totalExpectedBytes : Int64(context.app.size)
        let formattedSize = context.app.formattedSize
        context.stateLock.unlock()

        context.closeFileHandle()

        if let error = error {
            let nsErr = error as NSError
            if isSwitching || isPaused || isCancelled || nsErr.code == NSURLErrorCancelled {
                return
            }

            let diskBytes = MarketDownloadRegistry.diskFileSize(at: MarketDownloadRegistry.downloadingFileURL(for: appId))
            context.stateLock.lock()
            context.downloadedBytes = diskBytes
            context.stateLock.unlock()

            NSLog("[IPAMarketDownload] ⚠️ 网络中断 (%@)，已安全保留本地断点 %lld 字节，可随时续传或切换节点", error.localizedDescription, diskBytes)
            Task { @MainActor in
                let prog = totalExpected > 0
                    ? min(max(Double(diskBytes) / Double(totalExpected), 0.0), 0.99)
                    : (self.downloadStates[appId]?.currentProgress ?? 0.0)
                let downloadedMB = String(format: "%.1f MB", Double(diskBytes) / 1048576.0)
                let totalMB = totalExpected > 0 ? String(format: "%.1f MB", Double(totalExpected) / 1048576.0) : formattedSize
                self.downloadStates[appId] = .paused(progress: prog, downloaded: downloadedMB, total: totalMB)
                self.taskProgressMap[appId] = prog
                self.refreshGlobalBanner()
                self.persistAllTaskMetadata()
                self.endDownloadBackgroundTaskIfIdle()
            }
            return
        }

        // 全部字节接收完成，进入校验与安装调度
        Task { @MainActor in
            self.completeDownloadAndDispatchInstall(for: context)
        }
    }
}
