import Foundation
import GnoixPluginKit
import SwiftUI
import Combine
import UserNotifications

public enum MarketInstallDestination: String, Codable, CaseIterable {
    case sandbox = "sandbox"
    case springboard = "springboard"
    
    public var title: String {
        switch self {
        case .sandbox: return "沙盒容器"
        case .springboard: return "桌面应用"
        }
    }
    
    public var badge: String {
        switch self {
        case .sandbox: return "免 JIT · 0 桌面名额"
        case .springboard: return "写入系统主屏幕"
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

// MARK: - 下载任务底层上下文 (支持 iOS 原生后台 URLSessionDownloadTask 与系统级断点续传)
final class MarketDownloadTaskContext: @unchecked Sendable {
    let appId: Int
    var app: IPAMarketApp
    let dest: MarketInstallDestination
    var currentURL: URL
    
    var downloadedBytes: Int64 = 0
    var totalExpectedBytes: Int64 = 0
    
    var downloadTask: URLSessionDownloadTask? = nil
    var resumeData: Data? = nil
    var usedResumeData: Bool = false
    var hasRetriedFreshAfterResumeFailure: Bool = false
    
    var isSwitchingNode: Bool = false
    var isPaused: Bool = false
    var isCancelled: Bool = false
    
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
}

/// 持久化后台下载任务元数据（用于 App 被系统挂起/杀掉后由后台 URLSession 唤醒时恢复安装上下文）
struct PersistedMarketDownloadMeta: Codable {
    let app: IPAMarketApp
    let dest: MarketInstallDestination
    let currentURLString: String
    let targetBundleIDOverride: String?
    let downloadedBytes: Int64
    let totalExpectedBytes: Int64
    let isPaused: Bool
}

// MARK: - 跨线程/非隔离任务注册表与文件管理器
final class MarketDownloadRegistry: @unchecked Sendable {
    static let shared = MarketDownloadRegistry()
    private let lock = NSLock()
    private var contexts: [Int: MarketDownloadTaskContext] = [:]
    private var pendingBackgroundInstallIds: Set<Int> = []
    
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

    func beginPendingBackgroundInstall(for appId: Int) {
        lock.lock()
        pendingBackgroundInstallIds.insert(appId)
        lock.unlock()
    }

    func endPendingBackgroundInstall(for appId: Int) {
        lock.lock()
        pendingBackgroundInstallIds.remove(appId)
        lock.unlock()
    }

    func hasPendingBackgroundInstalls() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !pendingBackgroundInstallIds.isEmpty
    }
    
    static func tempDirectoryURL() -> URL {
        // 使用 Application Support/MarketDownloads 持久化断点与元数据，避免系统清理 /tmp 导致长耗时后台下载中断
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
    
    static func finalIPAURL(for appId: Int) -> URL {
        return tempDirectoryURL().appendingPathComponent("MarketApp_\(appId).ipa")
    }
    
    static func metadataFileURL() -> URL {
        return tempDirectoryURL().appendingPathComponent("MarketDownloadsMetadata.json")
    }

    static func hasPersistedMetadata() -> Bool {
        return FileManager.default.fileExists(atPath: metadataFileURL().path)
    }
    
    static func saveResumeData(_ data: Data?, for appId: Int) {
        let url = resumeDataURL(for: appId)
        if let data = data, !data.isEmpty {
            try? data.write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }
    
    static func loadResumeData(for appId: Int) -> Data? {
        let url = resumeDataURL(for: appId)
        return try? Data(contentsOf: url)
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
    
    // 全局活跃任务看板 (供主界面灵动岛横幅联动展示后台进度)
    @Published public var activeTaskTitle: String? = nil
    @Published public var activeTaskProgress: Double = 0.0
    @Published public var isAnyTaskRunning: Bool = false
    
    // 活跃下载元数据缓存，便于快速读取
    private var activeDownloadsMetadata: [Int: (app: IPAMarketApp, dest: MarketInstallDestination, lastBytes: Int64, lastTime: TimeInterval)] = [:]
    private var taskProgressMap: [Int: Double] = [:]
    private var installingTaskIds: Set<Int> = []
    private var activeInstallBackgroundTasks: [Int: UIBackgroundTaskIdentifier] = [:]
    private var backgroundCompletionHandler: (() -> Void)? = nil
    private var hasPendingBackgroundSessionFinishEvent: Bool = false
    private var session: URLSession!
    
    override private init() {
        super.init()
        let savedMetas = preloadPersistedContexts()
        let config = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 7200 // 支持大体积 IPA 在系统后台持续传输
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = 6
        config.allowsCellularAccess = true
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        restoreBackgroundTasksOnLaunch(savedMetas: savedMetas)
    }
    
    /// AppDelegate 收到系统后台 URLSession 事件唤醒时注入 completionHandler
    public func handleBackgroundSessionEvents(completionHandler: @escaping () -> Void) {
        self.hasPendingBackgroundSessionFinishEvent = false
        self.backgroundCompletionHandler = completionHandler
    }

    private func flushBackgroundCompletionHandlerIfReady() {
        guard hasPendingBackgroundSessionFinishEvent else { return }
        guard !MarketDownloadRegistry.shared.hasPendingBackgroundInstalls() else { return }
        hasPendingBackgroundSessionFinishEvent = false
        if let completion = self.backgroundCompletionHandler {
            self.backgroundCompletionHandler = nil
            completion()
        }
    }
    
    /// 将当前活跃/暂停的任务元数据落盘，防止后台切换或挂起重建丢失目标安装方式与 Bundle ID
    private func persistAllTaskMetadata() {
        var metas: [Int: PersistedMarketDownloadMeta] = [:]
        for (appId, info) in activeDownloadsMetadata {
            let ctx = getContext(for: appId)
            let isPaused = downloadStates[appId]?.isPaused ?? (ctx?.isPaused ?? false)
            let downloadedBytes = ctx?.downloadedBytes ?? info.lastBytes
            let totalExpected = ctx?.totalExpectedBytes ?? Int64(info.app.size)
            let urlString = ctx?.currentURL.absoluteString ?? info.app.directDownloadURL.absoluteString
            metas[appId] = PersistedMarketDownloadMeta(
                app: info.app,
                dest: info.dest,
                currentURLString: urlString,
                targetBundleIDOverride: targetBundleIDOverrides[appId],
                downloadedBytes: downloadedBytes,
                totalExpectedBytes: totalExpected,
                isPaused: isPaused
            )
        }
        MarketDownloadRegistry.persistMetadata(metas)
    }
    
    /// 在创建后台 URLSession 之前同步预加载持久化上下文，避免后台唤醒后立即触发的代理回调丢失上下文
    private func preloadPersistedContexts() -> [Int: PersistedMarketDownloadMeta] {
        let savedMetas = MarketDownloadRegistry.loadMetadata()
        guard !savedMetas.isEmpty else { return [:] }
        
        for (appId, meta) in savedMetas {
            guard let url = URL(string: meta.currentURLString) else { continue }
            let ctx = MarketDownloadTaskContext(app: meta.app, dest: meta.dest, currentURL: url)
            ctx.downloadedBytes = meta.downloadedBytes
            ctx.totalExpectedBytes = max(meta.totalExpectedBytes, Int64(meta.app.size))
            ctx.isPaused = meta.isPaused
            ctx.resumeData = MarketDownloadRegistry.loadResumeData(for: appId)
            setContext(ctx, for: appId)
            
            if let override = meta.targetBundleIDOverride, !override.isEmpty {
                targetBundleIDOverrides[appId] = override
            }
            activeDownloadsMetadata[appId] = (meta.app, meta.dest, meta.downloadedBytes, CACurrentMediaTime())
        }
        return savedMetas
    }
    
    /// 启动或后台唤醒时重新绑定系统后台 session 中仍在执行的下载任务及已暂停的断点任务
    private func restoreBackgroundTasksOnLaunch(savedMetas: [Int: PersistedMarketDownloadMeta]) {
        guard !savedMetas.isEmpty else { return }
        
        session.getAllTasks { [weak self] tasks in
            Task { @MainActor [weak self] in
                guard let self else { return }
                var activeTaskByAppId: [Int: URLSessionDownloadTask] = [:]
                for case let downloadTask as URLSessionDownloadTask in tasks {
                    if let idStr = downloadTask.taskDescription, let appId = Int(idStr) {
                        activeTaskByAppId[appId] = downloadTask
                    }
                }
                
                var changed = false
                for (appId, meta) in savedMetas {
                    // 若后台事件已在 getAllTasks 返回前完成下载并进入安装/终态，则不覆盖当前状态
                    if self.installingTaskIds.contains(appId) { continue }
                    if let currentState = self.downloadStates[appId] {
                        switch currentState {
                        case .installing, .installed, .failed:
                            continue
                        default:
                            break
                        }
                    }
                    
                    guard let ctx = self.getContext(for: appId) else { continue }
                    
                    if let runningTask = activeTaskByAppId[appId], runningTask.state != .canceling {
                        ctx.stateLock.lock()
                        ctx.downloadTask = runningTask
                        let received = max(runningTask.countOfBytesReceived, meta.downloadedBytes)
                        let expected = runningTask.countOfBytesExpectedToReceive > 0
                            ? runningTask.countOfBytesExpectedToReceive
                            : ctx.totalExpectedBytes
                        ctx.downloadedBytes = received
                        ctx.totalExpectedBytes = expected
                        ctx.isPaused = false
                        ctx.stateLock.unlock()
                        
                        let prog = expected > 0 ? min(max(Double(received) / Double(expected), 0.02), 0.99) : 0.02
                        let downloadedMB = String(format: "%.1f MB", Double(received) / 1048576.0)
                        let totalMB = expected > 0 ? String(format: "%.1f MB", Double(expected) / 1048576.0) : meta.app.formattedSize
                        
                        self.activeDownloadsMetadata[appId] = (meta.app, meta.dest, received, CACurrentMediaTime())
                        self.taskProgressMap[appId] = prog
                        self.downloadStates[appId] = .downloading(progress: prog, speed: "", downloaded: downloadedMB, total: totalMB)
                        changed = true
                        NSLog("[IPAMarketDownload] 🔄 已接管系统后台下载任务《%@》(%lld/%lld 字节)", meta.app.title, received, expected)
                    } else if meta.isPaused || MarketDownloadRegistry.loadResumeData(for: appId) != nil {
                        let resumeData = MarketDownloadRegistry.loadResumeData(for: appId)
                        ctx.stateLock.lock()
                        ctx.isPaused = true
                        ctx.resumeData = resumeData
                        let expected = ctx.totalExpectedBytes
                        ctx.stateLock.unlock()
                        
                        let prog = expected > 0 ? min(max(Double(meta.downloadedBytes) / Double(expected), 0.0), 0.99) : 0.0
                        let downloadedMB = String(format: "%.1f MB", Double(meta.downloadedBytes) / 1048576.0)
                        let totalMB = expected > 0 ? String(format: "%.1f MB", Double(expected) / 1048576.0) : meta.app.formattedSize
                        
                        self.activeDownloadsMetadata[appId] = (meta.app, meta.dest, meta.downloadedBytes, CACurrentMediaTime())
                        self.downloadStates[appId] = .paused(progress: prog, downloaded: downloadedMB, total: totalMB)
                        changed = true
                    } else if !FileManager.default.fileExists(atPath: MarketDownloadRegistry.finalIPAURL(for: appId).path) {
                        // 既无系统运行中任务、也无暂停断点与已落盘 IPA，清理过期元数据防止看板残留
                        self.setContext(nil, for: appId)
                        self.activeDownloadsMetadata.removeValue(forKey: appId)
                        self.targetBundleIDOverrides.removeValue(forKey: appId)
                        self.taskProgressMap.removeValue(forKey: appId)
                        changed = true
                    }
                }
                
                if changed {
                    self.refreshGlobalBanner()
                    self.persistAllTaskMetadata()
                }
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
    
    /// 开始下载并安装指定应用
    public func startDownloadAndInstall(
        app: IPAMarketApp,
        destination: MarketInstallDestination,
        targetBundleIDOverride: String? = nil
    ) {
        if let current = downloadStates[app.id], current.isDownloadingOrInstalling {
            return
        }
        if let cleanOverride = targetBundleIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanOverride.isEmpty {
            targetBundleIDOverrides[app.id] = cleanOverride
        } else {
            targetBundleIDOverrides.removeValue(forKey: app.id)
        }
        
        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.prepare()
        gen.impactOccurred()
        
        // 初始 UI 状态
        let existingBytes: Int64 = getContext(for: app.id)?.downloadedBytes ?? 0
        let totalExpected = Int64(app.size)
        let initialProg: Double
        if totalExpected > 0 && existingBytes > 0 {
            initialProg = min(max(Double(existingBytes) / Double(totalExpected), 0.02), 0.99)
        } else {
            initialProg = 0.02
        }
        
        let initialDownloadedText = String(format: "%.1f MB", Double(existingBytes) / 1048576.0)
        let totalMB = totalExpected > 0 ? String(format: "%.1f MB", Double(totalExpected) / 1048576.0) : app.formattedSize
        downloadStates[app.id] = .downloading(progress: initialProg, speed: "", downloaded: initialDownloadedText, total: totalMB)
        taskProgressMap[app.id] = initialProg
        activeDownloadsMetadata[app.id] = (app, destination, existingBytes, CACurrentMediaTime())
        refreshGlobalBanner()
        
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
                    self.refreshGlobalBanner()
                }
                return
            }
            
            await MainActor.run {
                let context = MarketDownloadTaskContext(app: targetApp, dest: destination, currentURL: downloadURL)
                self.setContext(context, for: targetApp.id)
                self.activeDownloadsMetadata[targetApp.id] = (targetApp, destination, existingBytes, CACurrentMediaTime())
                self.startOrResumeTask(for: context)
            }
        }
    }
    
    /// 核心发起器：通过系统后台 URLSessionDownloadTask 发起或从 resumeData 断点恢复下载
    private func startOrResumeTask(for context: MarketDownloadTaskContext) {
        let existingResumeData = context.resumeData ?? MarketDownloadRegistry.loadResumeData(for: context.appId)
        let willUseResumeData = (existingResumeData != nil && !(existingResumeData!.isEmpty))
        
        context.stateLock.lock()
        context.isSwitchingNode = false
        context.isPaused = false
        context.isCancelled = false
        context.usedResumeData = willUseResumeData
        context.resumeData = nil
        context.speedCalcBytes = context.downloadedBytes
        context.speedCalcTime = CACurrentMediaTime()
        let appTitle = context.app.title
        let sourceName = context.app.sourceName
        let currentURL = context.currentURL
        let downloadedBytes = context.downloadedBytes
        context.stateLock.unlock()
        
        MarketDownloadRegistry.saveResumeData(nil, for: context.appId)
        
        let task: URLSessionDownloadTask
        if let resumeData = existingResumeData, !resumeData.isEmpty {
            task = session.downloadTask(withResumeData: resumeData)
            NSLog("[IPAMarketDownload] ⚡️ 后台会话断点续传《%@》，已就绪 %lld 字节 (resumeData: %d B)", appTitle, downloadedBytes, resumeData.count)
        } else {
            var request = URLRequest(url: currentURL)
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) GnoixStore/1.0", forHTTPHeaderField: "User-Agent")
            task = session.downloadTask(with: request)
            NSLog("[IPAMarketDownload] 🚀 启动后台下载《%@》(源: %@, URL: %@)...", appTitle, sourceName, currentURL.absoluteString)
        }
        
        task.taskDescription = "\(context.appId)"
        context.stateLock.lock()
        context.downloadTask = task
        context.stateLock.unlock()
        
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
    
    /// 暂停下载 (通过 cancel(byProducingResumeData:) 生成系统级断点数据并落盘)
    public func pauseDownload(appId: Int) {
        guard let context = getContext(for: appId) else { return }
        let gen = UIImpactFeedbackGenerator(style: .light)
        gen.prepare()
        gen.impactOccurred()
        
        context.stateLock.lock()
        context.isPaused = true
        context.hasRetriedFreshAfterResumeFailure = false
        let currentTask = context.downloadTask
        context.downloadTask = nil
        let downloadedBytes = context.downloadedBytes
        let totalBytes = context.totalExpectedBytes > 0 ? context.totalExpectedBytes : Int64(context.app.size)
        let appTitle = context.app.title
        let formattedSize = context.app.formattedSize
        context.stateLock.unlock()
        
        currentTask?.cancel(byProducingResumeData: { [weak self] data in
            guard let data = data, !data.isEmpty else { return }
            context.stateLock.lock()
            let shouldSave = !context.isCancelled && context.isPaused
            if shouldSave {
                context.resumeData = data
            }
            context.stateLock.unlock()
            if shouldSave {
                MarketDownloadRegistry.saveResumeData(data, for: appId)
                Task { @MainActor [weak self] in
                    self?.persistAllTaskMetadata()
                }
            }
        })
        
        let progress = downloadStates[appId]?.currentProgress ?? 0.0
        let downloadedMB = String(format: "%.1f MB", Double(downloadedBytes) / 1048576.0)
        let totalMB = totalBytes > 0 ? String(format: "%.1f MB", Double(totalBytes) / 1048576.0) : formattedSize
        downloadStates[appId] = .paused(progress: progress, downloaded: downloadedMB, total: totalMB)
        taskProgressMap.removeValue(forKey: appId)
        refreshGlobalBanner()
        persistAllTaskMetadata()
        NSLog("[IPAMarketDownload] ⏸️ 已暂停《%@》(已保留断点 %lld 字节)", appTitle, downloadedBytes)
    }
    
    /// 恢复下载
    public func resumeDownload(app: IPAMarketApp) {
        guard let context = getContext(for: app.id) else {
            let defaultDest: MarketInstallDestination = AutoSignManager.shared.hasCustomCertificate ? .springboard : .sandbox
            startDownloadAndInstall(app: app, destination: defaultDest)
            return
        }
        
        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.prepare()
        gen.impactOccurred()
        
        context.stateLock.lock()
        let downloadedBytes = context.downloadedBytes
        let totalBytes = context.totalExpectedBytes > 0 ? context.totalExpectedBytes : Int64(app.size)
        let newURL = app.directDownloadURL
        let urlChanged = context.currentURL != newURL
        if urlChanged {
            context.currentURL = newURL
            context.resumeData = nil
            context.downloadedBytes = 0
        }
        context.stateLock.unlock()
        
        if urlChanged {
            MarketDownloadRegistry.saveResumeData(nil, for: app.id)
        }
        
        let currentProgress = urlChanged ? 0.02 : (downloadStates[app.id]?.currentProgress ?? 0.0)
        let downloadedMB = String(format: "%.1f MB", Double(urlChanged ? 0 : downloadedBytes) / 1048576.0)
        let totalMB = totalBytes > 0 ? String(format: "%.1f MB", Double(totalBytes) / 1048576.0) : app.formattedSize
        downloadStates[app.id] = .downloading(progress: currentProgress, speed: "", downloaded: downloadedMB, total: totalMB)
        taskProgressMap[app.id] = currentProgress
        refreshGlobalBanner()
        
        startOrResumeTask(for: context)
        NSLog("[IPAMarketDownload] ▶️ 恢复后台断点续传《%@》(自 %@ 处继续)...", app.title, downloadedMB)
    }
    
    /// 取消下载并彻底重置
    public func cancelDownload(appId: Int) {
        let gen = UIImpactFeedbackGenerator(style: .light)
        gen.prepare()
        gen.impactOccurred()
        
        if let context = getContext(for: appId) {
            context.stateLock.lock()
            context.isCancelled = true
            let task = context.downloadTask
            context.downloadTask = nil
            context.resumeData = nil
            context.stateLock.unlock()
            task?.cancel()
        }
        
        setContext(nil, for: appId)
        activeDownloadsMetadata.removeValue(forKey: appId)
        taskProgressMap.removeValue(forKey: appId)
        installingTaskIds.remove(appId)
        targetBundleIDOverrides.removeValue(forKey: appId)
        downloadStates[appId] = .idle
        refreshGlobalBanner()
        persistAllTaskMetadata()
        
        // 彻底删除本地断点与临时 IPA 文件
        MarketDownloadRegistry.saveResumeData(nil, for: appId)
        try? FileManager.default.removeItem(at: MarketDownloadRegistry.downloadingFileURL(for: appId))
        try? FileManager.default.removeItem(at: MarketDownloadRegistry.finalIPAURL(for: appId))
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
    
    // MARK: - 切换加速节点 (真正无缝跨源断点续传，彻底告别从0重新下载)
    
    public func switchAccelerationNode(to node: AccelerationNode) {
        GitHubAccelerationHelper.currentNode = node
        NSLog("[IPAMarketDownload] 🌐 已切换全局加速节点至: %@ (%@)", node.name, node.prefix)
        
        let activeContexts = MarketDownloadRegistry.shared.allContexts()
        
        for context in activeContexts {
            let st = status(for: context.appId)
            if st.isDownloading {
                context.stateLock.lock()
                context.isSwitchingNode = true
                let oldTask = context.downloadTask
                context.downloadTask = nil
                let oldURL = context.currentURL
                let newURL = context.app.directDownloadURL
                let isSameURL = (oldURL == newURL)
                context.currentURL = newURL
                if !isSameURL {
                    context.resumeData = nil
                    context.downloadedBytes = 0
                }
                context.stateLock.unlock()
                
                if isSameURL {
                    oldTask?.cancel(byProducingResumeData: { [weak self] data in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            if let data = data, !data.isEmpty {
                                context.stateLock.lock()
                                context.resumeData = data
                                context.stateLock.unlock()
                            }
                            self.startOrResumeTask(for: context)
                        }
                    })
                } else {
                    oldTask?.cancel()
                    MarketDownloadRegistry.saveResumeData(nil, for: context.appId)
                    self.startOrResumeTask(for: context)
                }
                
                NSLog("[IPAMarketDownload] 🔀 《%@》正在切换下载节点: %@", context.app.title, newURL.absoluteString)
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
                self.activeTaskTitle = "正在安装《\(meta.app.title)》到沙盒..."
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
        defer {
            MarketDownloadRegistry.shared.endPendingBackgroundInstall(for: appId)
            self.flushBackgroundCompletionHandlerIfReady()
        }
        let finalIPA = MarketDownloadRegistry.finalIPAURL(for: appId)
        let fm = FileManager.default
        
        guard fm.fileExists(atPath: finalIPA.path) else {
            self.downloadStates[appId] = .failed(message: "安装包保存失败: 临时文件已丢失")
            self.cleanupTask(appId: appId)
            return
        }
        
        // 1. 严格校验下载文件大小 (IPA 文件不应小于 10KB)
        if let fileAttributes = try? fm.attributesOfItem(atPath: finalIPA.path),
           let fileSize = fileAttributes[.size] as? Int64 {
            if fileSize < 10240 {
                let title = context.app.title
                self.downloadStates[appId] = .failed(message: "下载文件损坏或直链已失效")
                self.alertMessage = "下载《\(title)》失败:\n服务器返回的文件异常（大小仅 \(fileSize) 字节），可能源下载链接已失效或防盗链拦截。"
                self.showAlert = true
                self.cleanupTask(appId: appId)
                return
            }
            // 真实下载完成，校准实际包体大小反哺回写
            context.downloadedBytes = fileSize
            context.totalExpectedBytes = fileSize
            context.app.size = fileSize
            MarketSourceManager.shared.updateAppSize(appId: appId, realSize: fileSize)
            if var meta = self.activeDownloadsMetadata[appId] {
                meta.app.size = fileSize
                self.activeDownloadsMetadata[appId] = meta
            }
        }
        
        // 2. 严格校验文件头部 ZIP 魔数 (前两字节必须为 "PK" 即 0x50, 0x4B)
        if let handle = try? FileHandle(forReadingFrom: finalIPA) {
            let header = handle.readData(ofLength: 2)
            try? handle.close()
            if header != Data([0x50, 0x4B]) {
                let title = context.app.title
                self.downloadStates[appId] = .failed(message: "非有效 IPA 安装包")
                self.alertMessage = "下载《\(title)》失败:\n下载的内容并非标准 IPA 安装包（服务器可能返回了网页错误页面）。"
                self.showAlert = true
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
            switch context.dest {
            case .sandbox:
                NSLog("[IPAMarketDownload] 📦 下载完成，正在将《%@》安装到沙盒容器...", context.app.title)
                let (success, message) = await GnoixContainerManager.shared.installIPAIntoContainer(ipaURL: finalIPA)
                try? fm.removeItem(at: finalIPA)
                
                await MainActor.run {
                    if success {
                        self.downloadStates[appId] = .installed(destination: .sandbox)
                        self.sendNotification(title: "安装完成", body: "🎉 《\(context.app.title)》已成功安装至沙盒容器！")
                        GnoixContainerManager.shared.scanInstalledApps(force: true)
                    } else {
                        self.downloadStates[appId] = .failed(message: message)
                        self.alertMessage = "安装《\(context.app.title)》至沙盒容器失败:\n\(message)"
                        self.showAlert = true
                        self.sendNotification(title: "安装失败", body: "《\(context.app.title)》沙盒安装未完成: \(message)")
                    }
                    self.cleanupTask(appId: appId)
                }
                
            case .springboard:
                let explicitOverride = await MainActor.run { () -> String? in
                    if let bound = self.targetBundleIDOverrides[appId], !bound.isEmpty {
                        return bound
                    }
                    // 若用户未通过弹窗显式指定其他借壳 ID，则自动检查该应用此前是否以借壳方式自签安装
                    let manualPending = AutoSignManager.shared.pendingTargetBundleIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if manualPending.isEmpty {
                        return MarketAppInstallHelper.matchedSideloadedBundleID(for: context.app)
                    }
                    return nil
                }
                if let explicitOverride {
                    NSLog("[IPAMarketDownload] 🔏 下载完成，识别到借壳 Bundle ID (%@)，正在为《%@》原位覆盖自签更新...", explicitOverride, context.app.title)
                } else {
                    NSLog("[IPAMarketDownload] 🔏 下载完成，正在将《%@》自签安装到桌面...", context.app.title)
                }
                let (success, _, message) = await AutoSignManager.shared.installExternalIPA(
                    url: finalIPA,
                    targetBundleIDOverride: explicitOverride
                )
                try? fm.removeItem(at: finalIPA)
                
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
        self.setContext(nil, for: appId)
        MarketDownloadRegistry.saveResumeData(nil, for: appId)
        self.refreshGlobalBanner()
        self.persistAllTaskMetadata()
    }
}

// MARK: - URLSessionDownloadDelegate (iOS 原生后台保活下载 + resumeData 断点续传)
extension IPAMarketDownloadManager: URLSessionDownloadDelegate {
    public nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let idStr = downloadTask.taskDescription, let appId = Int(idStr) else { return }
        guard let context = getContext(for: appId) else { return }
        
        let now = CACurrentMediaTime()
        var shouldUpdateUI = false
        var currentBytes: Int64 = 0
        var totalBytes: Int64 = 0
        var speedText = ""
        var newTotalToPersist: Int64? = nil
        
        context.stateLock.lock()
        context.downloadedBytes = totalBytesWritten
        if totalBytesExpectedToWrite > 0 {
            if context.totalExpectedBytes != totalBytesExpectedToWrite {
                context.totalExpectedBytes = totalBytesExpectedToWrite
                context.app.size = totalBytesExpectedToWrite
                newTotalToPersist = totalBytesExpectedToWrite
            }
        }
        
        if now - context.lastUIUpdateTime >= 0.25 {
            context.lastUIUpdateTime = now
            let elapsed = now - context.speedCalcTime
            if elapsed >= 0.5 {
                let speedBps = Double(totalBytesWritten - context.speedCalcBytes) / elapsed
                let speedMB = speedBps / 1048576.0
                context.currentSpeedText = String(format: "%.1f MB/s", max(speedMB, 0))
                context.speedCalcBytes = totalBytesWritten
                context.speedCalcTime = now
            }
            currentBytes = context.downloadedBytes
            totalBytes = context.totalExpectedBytes > 0 ? context.totalExpectedBytes : Int64(context.app.size)
            speedText = context.currentSpeedText
            shouldUpdateUI = true
        }
        let formattedSize = context.app.formattedSize
        context.stateLock.unlock()
        
        if let realSize = newTotalToPersist {
            Task { @MainActor in
                MarketSourceManager.shared.updateAppSize(appId: appId, realSize: realSize)
                if var meta = self.activeDownloadsMetadata[appId] {
                    meta.app.size = realSize
                    self.activeDownloadsMetadata[appId] = meta
                }
            }
        }
        
        guard shouldUpdateUI else { return }
        
        let prog: Double
        if totalBytes > 0 {
            prog = min(max(Double(currentBytes) / Double(totalBytes), 0.02), 0.99)
        } else {
            prog = 0.5
        }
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
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let idStr = downloadTask.taskDescription, let appId = Int(idStr) else { return }
        guard let context = getContext(for: appId) else { return }
        
        if let httpResponse = downloadTask.response as? HTTPURLResponse, httpResponse.statusCode >= 400 {
            let statusCode = httpResponse.statusCode
            context.stateLock.lock()
            let title = context.app.title
            let shouldRetryFresh = (statusCode == 403 || statusCode == 416) && context.usedResumeData && !context.hasRetriedFreshAfterResumeFailure
            if shouldRetryFresh {
                context.hasRetriedFreshAfterResumeFailure = true
                context.resumeData = nil
                context.downloadedBytes = 0
                context.usedResumeData = false
            }
            context.stateLock.unlock()
            
            if shouldRetryFresh {
                MarketDownloadRegistry.saveResumeData(nil, for: appId)
                NSLog("[IPAMarketDownload] ⚠️ 断点续传返回 HTTP %ld，已丢弃过期 resumeData 并自动回退全量重下《%@》", statusCode, title)
                Task { @MainActor in
                    guard self.getContext(for: appId) != nil else { return }
                    self.startOrResumeTask(for: context)
                }
                return
            }
            
            NSLog("[IPAMarketDownload] ❌ 节点响应异常 (HTTP %ld)", statusCode)
            Task { @MainActor in
                self.downloadStates[appId] = .failed(message: "服务器异常 (HTTP \(statusCode))")
                self.alertMessage = "下载《\(title)》失败:\n服务器返回异常状态码 HTTP \(statusCode)。"
                self.showAlert = true
                self.cleanupTask(appId: appId)
            }
            return
        }
        
        // 必须在回调返回前同步将系统临时下载文件移出，否则系统会在返回后立即清理 location
        let finalIPA = MarketDownloadRegistry.finalIPAURL(for: appId)
        let fm = FileManager.default
        try? fm.removeItem(at: finalIPA)
        do {
            try fm.moveItem(at: location, to: finalIPA)
        } catch {
            NSLog("[IPAMarketDownload] ❌ 移动后台下载文件失败: %@", error.localizedDescription)
            Task { @MainActor in
                self.downloadStates[appId] = .failed(message: "安装包保存失败: \(error.localizedDescription)")
                self.cleanupTask(appId: appId)
            }
            return
        }
        
        MarketDownloadRegistry.saveResumeData(nil, for: appId)
        context.stateLock.lock()
        let title = context.app.title
        let downloaded = context.downloadedBytes
        context.resumeData = nil
        context.stateLock.unlock()
        
        // 在离开 didFinishDownloadingTo 前先登记挂起安装态，防止 urlSessionDidFinishEvents 抢在 beginBackgroundTask 之前释放系统唤醒锁
        MarketDownloadRegistry.shared.beginPendingBackgroundInstall(for: appId)
        NSLog("[IPAMarketDownload] 🎉 《%@》后台下载已完成 (%lld 字节)，进入校验与安装流程", title, downloaded)
        Task { @MainActor in
            self.completeDownloadAndDispatchInstall(for: context)
        }
    }
    
    public nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let idStr = task.taskDescription, let appId = Int(idStr) else { return }
        guard let context = getContext(for: appId) else { return }
        
        // 1. 若有错误，优先提取系统附带的 resumeData 落盘，支持后续断点续传
        if let error = error {
            let nsErr = error as NSError
            context.stateLock.lock()
            let isSwitching = context.isSwitchingNode
            let isPaused = context.isPaused
            let isCancelled = context.isCancelled
            let shouldRetryFresh = !isSwitching && !isPaused && !isCancelled
                && nsErr.code != NSURLErrorCancelled
                && context.usedResumeData
                && !context.hasRetriedFreshAfterResumeFailure
            if isSwitching { context.isSwitchingNode = false }
            if shouldRetryFresh {
                context.hasRetriedFreshAfterResumeFailure = true
                context.resumeData = nil
                context.downloadedBytes = 0
                context.usedResumeData = false
            }
            let downloadedBytes = context.downloadedBytes
            let totalExpected = context.totalExpectedBytes > 0 ? context.totalExpectedBytes : Int64(context.app.size)
            let formattedSize = context.app.formattedSize
            let title = context.app.title
            context.stateLock.unlock()
            
            if shouldRetryFresh {
                MarketDownloadRegistry.saveResumeData(nil, for: appId)
                NSLog("[IPAMarketDownload] ⚠️ resumeData 续传失败 (%@)，自动清理断点并回退从头下载《%@》", error.localizedDescription, title)
                Task { @MainActor in
                    guard self.getContext(for: appId) != nil else { return }
                    self.startOrResumeTask(for: context)
                }
                return
            }
            
            if let resumeData = nsErr.userInfo[NSURLSessionDownloadTaskResumeData] as? Data, !resumeData.isEmpty {
                context.stateLock.lock()
                let canSave = !context.isCancelled && !isSwitching
                if canSave {
                    context.resumeData = resumeData
                }
                context.stateLock.unlock()
                if canSave {
                    MarketDownloadRegistry.saveResumeData(resumeData, for: appId)
                }
            }
            
            if isSwitching || isPaused || isCancelled {
                return
            }
            if nsErr.code == NSURLErrorCancelled {
                return
            }
            
            NSLog("[IPAMarketDownload] ⚠️ 后台下载中断: %@", error.localizedDescription)
            Task { @MainActor in
                let prog = self.downloadStates[appId]?.currentProgress ?? 0.0
                let downloadedMB = String(format: "%.1f MB", Double(downloadedBytes) / 1048576.0)
                let totalMB = totalExpected > 0 ? String(format: "%.1f MB", Double(totalExpected) / 1048576.0) : formattedSize
                self.downloadStates[appId] = .paused(progress: prog, downloaded: downloadedMB, total: totalMB)
                self.taskProgressMap.removeValue(forKey: appId)
                self.refreshGlobalBanner()
                self.persistAllTaskMetadata()
            }
            return
        }
        
        // 下载成功路径已由 didFinishDownloadingTo 接管并启动安装，此处无需重复调度
    }
    
    public nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            self.hasPendingBackgroundSessionFinishEvent = true
            self.flushBackgroundCompletionHandlerIfReady()
        }
    }
}
