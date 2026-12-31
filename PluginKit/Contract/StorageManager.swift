import Foundation
import SwiftUI
import Kingfisher
import Darwin

// MARK: - 存储分类定义
public enum StorageCategory: String, CaseIterable, Identifiable {
    case app = "app"
    case ipas = "ipas"
    case container = "container"
    case books = "books"
    case media = "media"
    case logs = "logs"
    case temp = "temp"
    case other = "other"
    case system = "system"
    case appGroup = "appGroup"
    
    public var id: String { rawValue }
    
    public var title: String {
        switch self {
        case .app: return "应用本体与框架"
        case .ipas: return "应用安装包"
        case .container: return "多开容器应用"
        case .books: return "本地书籍与漫画"
        case .media: return "媒体与网络缓存"
        case .logs: return "系统运行日志"
        case .temp: return "临时构建与残留"
        case .other: return "配置与数据库"
        case .system: return "系统与应用数据"
        case .appGroup: return "App Group 共享容器"
        }
    }
    
    public var iconName: String {
        switch self {
        case .app: return "app.badge.fill"
        case .ipas: return "shippingbox.fill"
        case .container: return "square.stack.3d.up.fill"
        case .books: return "books.vertical.fill"
        case .media: return "photo.stack.fill"
        case .logs: return "doc.text.magnifyingglass"
        case .temp: return "arrow.triangle.2.circlepath"
        case .other: return "folder.fill"
        case .system: return "gearshape.2.fill"
        case .appGroup: return "link.circle.fill"
        }
    }
    
    public var color: Color {
        switch self {
        case .app: return Color.indigo
        case .ipas: return Color.orange
        case .container: return Color.blue
        case .books: return Color.purple
        case .media: return Color.green
        case .logs: return Color.gray
        case .temp: return Color.yellow
        case .other: return Color.teal
        case .system: return Color.gray
        case .appGroup: return Color.cyan
        }
    }
    
    public var canQuickClean: Bool {
        switch self {
        case .temp, .media, .logs: return true
        default: return false
        }
    }
}

// MARK: - 单个文件/目录条目模型
public struct StorageItem: Identifiable, Hashable {
    public let id: String
    public let name: String
    public let url: URL
    public let size: Int64
    public let isDirectory: Bool
    public let category: StorageCategory
    public let modificationDate: Date?
    public let isSystemProtected: Bool
    
    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
    
    private static let itemDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    public var formattedDate: String {
        guard let date = modificationDate else { return "未知日期" }
        return Self.itemDateFormatter.string(from: date)
    }
    
    public var fileExtension: String {
        url.pathExtension.lowercased()
    }
    
    public var iconName: String {
        if isDirectory {
            return "folder.fill"
        }
        switch fileExtension {
        case "ipa": return "shippingbox.fill"
        case "deb": return "archivebox.fill"
        case "dylib": return "puzzlepiece.extension.fill"
        case "txt", "log": return "doc.text.fill"
        case "pdf": return "doc.richtext.fill"
        case "epub", "mobi", "azw3": return "book.closed.fill"
        case "png", "jpg", "jpeg", "webp", "gif": return "photo.fill"
        case "mp4", "mkv", "mov", "avi": return "film.fill"
        case "mp3", "m4a", "flac", "wav": return "music.note"
        case "db", "sqlite", "sqlite3": return "cylinder.split.1x2.fill"
        case "plist", "json", "xml": return "curlybraces"
        case "mobileprovision": return "signature"
        case "p12": return "key.fill"
        default: return "doc.fill"
        }
    }
    
    public var iconColor: Color {
        if isDirectory { return .blue }
        switch fileExtension {
        case "ipa", "deb": return .orange
        case "dylib": return .indigo
        case "txt", "log": return .gray
        case "pdf": return .red
        case "epub", "mobi": return .purple
        case "png", "jpg", "jpeg", "webp", "gif": return .green
        case "mp4", "mkv", "mov": return .pink
        case "mobileprovision", "p12": return .yellow
        default: return .secondary
        }
    }
}

// MARK: - 分类汇总统计
public struct CategorySummary: Identifiable {
    public let category: StorageCategory
    public let size: Int64
    public let itemCount: Int
    public let percentage: Double // 0.0 ~ 1.0
    
    public var id: String { category.id }
    
    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

// MARK: - 存储总览概况
public struct StorageOverview {
    /// 含 Library/Caches 与 tmp 的沙盒全部占用（供应用内分类、清理参考）
    public var totalAppUsageBytes: Int64 = 0
    /// 对齐系统设置的占用口径：App 大小 + 文稿与数据（含专属 App Group、Caches 与 tmp）
    public var settingsAlignedBytes: Int64 = 0
    /// 被标记为可清理/可回收的 Library/Caches 与 tmp 数据大小
    public var purgeableExcludedBytes: Int64 = 0
    /// App Group 共享容器占用
    public var sharedGroupBytes: Int64 = 0
    /// 应用本体（App Bundle）体积，对应系统设置「App 大小」
    public var appBundleBytes: Int64 = 0
    /// 沙盒与附属扩展容器合计体积，对应系统设置「文稿与数据」
    public var documentsAndDataBytes: Int64 = 0
    /// 附属扩展（LiveProcess / VPN / Share 等）回报的独立沙盒容器合计体积
    public var extensionContainerBytes: Int64 = 0
    public var deviceTotalBytes: Int64 = 0
    public var deviceFreeBytes: Int64 = 0
    public var safeCleanableBytes: Int64 = 0
    public var summaries: [CategorySummary] = []

    public var formattedAppUsage: String {
        ByteCountFormatter.string(fromByteCount: totalAppUsageBytes, countStyle: .file)
    }

    public var formattedSettingsAligned: String {
        ByteCountFormatter.string(fromByteCount: settingsAlignedBytes, countStyle: .file)
    }

    public var formattedPurgeableExcluded: String {
        ByteCountFormatter.string(fromByteCount: purgeableExcludedBytes, countStyle: .file)
    }

    public var formattedSharedGroup: String {
        ByteCountFormatter.string(fromByteCount: sharedGroupBytes, countStyle: .file)
    }

    public var formattedAppBundle: String {
        ByteCountFormatter.string(fromByteCount: appBundleBytes, countStyle: .file)
    }

    public var formattedDocumentsAndData: String {
        ByteCountFormatter.string(fromByteCount: documentsAndDataBytes, countStyle: .file)
    }

    public var formattedExtensionContainer: String {
        ByteCountFormatter.string(fromByteCount: extensionContainerBytes, countStyle: .file)
    }

    public var formattedDeviceTotal: String {
        ByteCountFormatter.string(fromByteCount: deviceTotalBytes, countStyle: .file)
    }

    public var formattedDeviceFree: String {
        ByteCountFormatter.string(fromByteCount: deviceFreeBytes, countStyle: .file)
    }

    public var formattedSafeCleanable: String {
        ByteCountFormatter.string(fromByteCount: safeCleanableBytes, countStyle: .file)
    }
}

private struct FileInodeKey: Hashable {
    let dev: dev_t
    let ino: ino_t
}

// MARK: - 核心存储管理服务
@MainActor
public final class StorageManager: ObservableObject {
    public static let shared = StorageManager()
    
    @Published public var overview = StorageOverview()
    @Published public var containerCacheBytes: Int64 = 0
    @Published public var isScanning = false
    @Published public var scanStatusText = "就绪"
    
    // 各分类下的文件明细
    @Published public var appItems: [StorageItem] = []
    @Published public var systemItems: [StorageItem] = []
    @Published public var appGroupItems: [StorageItem] = []
    @Published public var ipaItems: [StorageItem] = []
    @Published public var containerItems: [StorageItem] = []
    @Published public var bookItems: [StorageItem] = []
    @Published public var logItems: [StorageItem] = []
    @Published public var tempItems: [StorageItem] = []
    @Published public var otherItems: [StorageItem] = []
    
    private let fileManager = FileManager.default
    private var pendingRefresh = false
    private var lastScanCompletedAt: Date?
    
    private init() {
        refreshStorage()
    }

    /// 带 TTL 的按需刷新：扫描进行中或仍在缓存有效期内直接复用结果，避免切页重复全盘扫描
    public func refreshStorageIfStale(maxAge: TimeInterval = 60) {
        if isScanning { return }
        if let last = lastScanCompletedAt,
           overview.settingsAlignedBytes > 0,
           Date().timeIntervalSince(last) < maxAge {
            return
        }
        refreshStorage()
    }
    
    // MARK: - 刷新全量存储数据
    public func refreshStorage() {
        guard !isScanning else {
            pendingRefresh = true
            return
        }
        pendingRefresh = false
        isScanning = true
        scanStatusText = "正在扫描沙盒与存储占用..."
        
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self = self else { return }
            
            // 1. 获取真机磁盘总容量与剩余空间
            let (deviceTotal, deviceFree) = Self.getDeviceStorageInfo()
            let fm = FileManager.default
            let docsURL = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            let libraryURL = fm.urls(for: .libraryDirectory, in: .userDomainMask).first
            let cachesURL = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            let tmpURL = fm.temporaryDirectory
            let homeURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            let docsPrefix = docsURL.map { $0.standardizedFileURL.resolvingSymlinksInPath().path + "/" } ?? ""
            let libraryPrefix = libraryURL.map { $0.standardizedFileURL.resolvingSymlinksInPath().path + "/" } ?? ""

            // 2. 深度扫描各分类
            let ipas = Self.scanIPAFiles()
            let (containers, brokenContainers, matchedDataDirs) = Self.scanContainerApplications()
            let books = Self.scanBookFiles()
            let logs = Self.scanLogFiles()
            let temps = (Self.scanTempFiles() + brokenContainers).sorted { $0.size > $1.size }
            let brokenContainerSize = brokenContainers.reduce(Int64(0)) { $0 + $1.size }
            let (mediaSize, mediaCount) = Self.calculateMediaCaches()
            var others = Self.scanOtherDocuments(ipaItems: ipas, matchedDataDirNames: matchedDataDirs)
            let apps = Self.scanAppBundle()
            let groupItems = Self.scanAppGroupContainers()
            let containerCacheSize = Self.calculateContainerCachesSize()

            // 按 inode 全局去重统计真实沙盒物理占用（覆盖 Documents / Library / tmp / SystemData 及隐藏文件）
            #if targetEnvironment(macCatalyst)
            let docsTotal: Int64 = 0
            let sandboxTotal: Int64 = 0
            let cachesSize: Int64 = 0
            let tmpDirSize = temps.reduce(Int64(0)) { $0 + $1.size }
            #else
            var sandboxInodes = Set<FileInodeKey>()
            let sandboxTotal = Self.calculateDirectorySize(homeURL, seenInodes: &sandboxInodes)
            let docsTotal = docsURL.map { Self.calculateDirectorySize($0) } ?? 0
            let cachesSize = cachesURL.map { Self.calculateDirectorySize($0) } ?? 0
            let tmpDirSize = Self.calculateDirectorySize(tmpURL)
            #endif

            // 区分位于 Documents 与 Library/Application Support 下的安装包体积，确保分类之和精确闭合
            let docsIPASize = ipas
                .filter { !docsPrefix.isEmpty && $0.url.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(docsPrefix) }
                .reduce(Int64(0)) { $0 + $1.size }
            let libraryIPASize = ipas
                .filter { !libraryPrefix.isEmpty && $0.url.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(libraryPrefix) }
                .reduce(Int64(0)) { $0 + $1.size }

            // 补齐 Documents 中尚未被分类覆盖的剩余字节
            if let docsURL {
                let accountedDocs = docsIPASize
                    + containers.reduce(Int64(0)) { $0 + $1.size }
                    + brokenContainerSize
                    + books.reduce(Int64(0)) { $0 + $1.size }
                    + logs.reduce(Int64(0)) { $0 + $1.size }
                    + others.reduce(Int64(0)) { $0 + $1.size }
                let residual = max(0, docsTotal - accountedDocs)
                if residual > 0 {
                    others.append(StorageItem(
                        id: docsURL.path + "/__residual__",
                        name: "其它文档与残留数据",
                        url: docsURL,
                        size: residual,
                        isDirectory: true,
                        category: .other,
                        modificationDate: nil,
                        isSystemProtected: true
                    ))
                }
            }

            // 3. 计算各类别体积
            let ipaSize = ipas.reduce(Int64(0)) { $0 + $1.size }
            let containerSize = containers.reduce(Int64(0)) { $0 + $1.size }
            let bookSize = books.reduce(Int64(0)) { $0 + $1.size }
            let logSize = logs.reduce(Int64(0)) { $0 + $1.size }
            let tempSize = tmpDirSize + brokenContainerSize
            let otherSize = others.reduce(Int64(0)) { $0 + $1.size }
            let appSize = apps.reduce(Int64(0)) { $0 + $1.size }
            let groupSize = groupItems.reduce(Int64(0)) { $0 + $1.size }

            let systemSize = max(0, sandboxTotal - docsTotal - tmpDirSize - mediaSize - libraryIPASize)
            let extItems = Self.scanExtensionStorageReports()
            let extContainerBytes = extItems.reduce(Int64(0)) { $0 + $1.size }
            var systems: [StorageItem] = []
            if systemSize > 0, let libraryURL {
                systems.append(StorageItem(
                    id: libraryURL.path,
                    name: "Library 系统与应用数据",
                    url: libraryURL,
                    size: systemSize,
                    isDirectory: true,
                    category: .system,
                    modificationDate: nil,
                    isSystemProtected: true
                ))
            }
            systems.append(contentsOf: extItems)
            let totalSystemAndExtSize = systemSize + extContainerBytes

            // 经真机实测对照：iOS「设置 → 储存空间 → Gnoix」计入 App 本体 + 沙盒全量（含 Caches/tmp/SystemData）+ 附属扩展容器，
            // 但将共享 App Group 归入「系统数据」，因此顶部口径与「文稿与数据」仅统计本 App 沙盒 + 扩展容器。
            let documentsAndDataBytes = sandboxTotal + extContainerBytes
            let settingsAligned = appSize + documentsAndDataBytes
            let totalAppUsage = settingsAligned + groupSize
            let purgeableExcluded = min(documentsAndDataBytes, cachesSize + tmpDirSize)
            let safeCleanable = mediaSize + tempSize + logSize

            NSLog(
                "[StorageManager] 📊 对齐总计=%@ (App本体=%@ | 文稿与数据=%@ [Docs=%@, Lib=%@, tmp=%@, 沙盒其它=%@, 扩展容器=%@]) | AppGroup=%@",
                ByteCountFormatter.string(fromByteCount: settingsAligned, countStyle: .file),
                ByteCountFormatter.string(fromByteCount: appSize, countStyle: .file),
                ByteCountFormatter.string(fromByteCount: documentsAndDataBytes, countStyle: .file),
                ByteCountFormatter.string(fromByteCount: docsTotal, countStyle: .file),
                ByteCountFormatter.string(fromByteCount: mediaSize + libraryIPASize + systemSize, countStyle: .file),
                ByteCountFormatter.string(fromByteCount: tmpDirSize, countStyle: .file),
                ByteCountFormatter.string(fromByteCount: max(0, sandboxTotal - docsTotal - tmpDirSize - mediaSize - libraryIPASize - systemSize), countStyle: .file),
                ByteCountFormatter.string(fromByteCount: extContainerBytes, countStyle: .file),
                ByteCountFormatter.string(fromByteCount: groupSize, countStyle: .file)
            )

            // 计算本 App 分类百分比（不含系统归入「系统数据」的 App Group，确保占比条总和为 100%）
            var summaries: [CategorySummary] = []
            let catData: [(StorageCategory, Int64, Int)] = [
                (.app, appSize, apps.count),
                (.ipas, ipaSize, ipas.count),
                (.container, containerSize, containers.count),
                (.books, bookSize, books.count),
                (.media, mediaSize, mediaCount),
                (.temp, tempSize, temps.count),
                (.logs, logSize, logs.count),
                (.other, otherSize, others.count),
                (.system, totalSystemAndExtSize, systems.count)
            ]

            let safeTotal = max(settingsAligned, 1)
            for (cat, size, count) in catData where size > 0 || (cat == .temp && !brokenContainers.isEmpty) {
                let pct = Double(size) / Double(safeTotal)
                summaries.append(CategorySummary(category: cat, size: size, itemCount: count, percentage: pct))
            }
            summaries.sort { $0.size > $1.size }

            let newOverview = StorageOverview(
                totalAppUsageBytes: totalAppUsage,
                settingsAlignedBytes: settingsAligned,
                purgeableExcludedBytes: purgeableExcluded,
                sharedGroupBytes: groupSize,
                appBundleBytes: appSize,
                documentsAndDataBytes: documentsAndDataBytes,
                extensionContainerBytes: extContainerBytes,
                deviceTotalBytes: deviceTotal,
                deviceFreeBytes: deviceFree,
                safeCleanableBytes: safeCleanable,
                summaries: summaries
            )
            
            await MainActor.run {
                self.overview = newOverview
                self.containerCacheBytes = containerCacheSize
                self.appItems = apps
                self.systemItems = systems
                self.appGroupItems = groupItems
                self.ipaItems = ipas
                self.containerItems = containers
                self.bookItems = books
                self.logItems = logs
                self.tempItems = temps
                self.otherItems = others
                self.isScanning = false
                self.lastScanCompletedAt = Date()
                self.scanStatusText = "扫描完成"
                if self.pendingRefresh {
                    self.pendingRefresh = false
                    self.refreshStorage()
                }
            }
        }
    }
    
    // MARK: - 一键安全清理 (缓存、临时解包、网络图片、日志)
    public func cleanSafeCaches() async -> Int64 {
        let freedBytes = overview.safeCleanableBytes
        
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                // 1. 清理 Kingfisher 磁盘与内存缓存
                ImageCache.default.clearDiskCache()
                ImageCache.default.clearMemoryCache()
                
                // 2. 清理 URLCache
                URLCache.shared.removeAllCachedResponses()
                
                #if !targetEnvironment(macCatalyst)
                // 3. 清理 Library/Caches 目录下的各类网络与多媒体缓存
                // 注意：Mac Catalyst 未沙盒时该路径是用户级 ~/Library/Caches，绝不能批量删除。
                if let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
                   let cacheFiles = try? FileManager.default.contentsOfDirectory(at: cachesDir, includingPropertiesForKeys: nil) {
                    for file in cacheFiles {
                        // 保留系统级偏好或快照
                        let name = file.lastPathComponent
                        if !name.hasPrefix("com.apple.") {
                            try? FileManager.default.removeItem(at: file)
                        }
                    }
                }
                
                // 4. 清理 tmp 目录全部临时文件
                let tmpURL = FileManager.default.temporaryDirectory
                if let contents = try? FileManager.default.contentsOfDirectory(at: tmpURL, includingPropertiesForKeys: nil) {
                    for item in contents {
                        try? FileManager.default.removeItem(at: item)
                    }
                }
                
                // 5. 清理 Logs 目录旧日志 (保留最后一条或直接清空)
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
                let sysLogsDir = docs.appendingPathComponent("SystemLogs", isDirectory: true)
                if let logs = try? FileManager.default.contentsOfDirectory(at: sysLogsDir, includingPropertiesForKeys: nil) {
                    for log in logs {
                        try? FileManager.default.removeItem(at: log)
                    }
                }
                
                // 6. 清理根目录残留的导出日志文件 Gnoix_System_Logs_*.txt
                if let rootFiles = try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil) {
                    for file in rootFiles {
                        let name = file.lastPathComponent
                        if name.hasPrefix("Gnoix_System_Logs_") && name.hasSuffix(".txt") {
                            try? FileManager.default.removeItem(at: file)
                        }
                    }
                }
                
                // 7. 清理 Documents/Applications 下缺少有效 Info.plist 的残留损坏 .app 条目（不触碰合法应用与用户数据）
                let appsDir = docs.appendingPathComponent("Applications", isDirectory: true)
                if let appEntries = try? FileManager.default.contentsOfDirectory(at: appsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    for item in appEntries where item.pathExtension.lowercased() == "app" {
                        if !Self.isValidContainerAppBundle(item) {
                            try? FileManager.default.removeItem(at: item)
                        }
                    }
                }
                #endif
                
                continuation.resume()
            }
        }
        
        SystemLogManager.shared.clearLogs()
        refreshStorage()
        return freedBytes
    }
    
    // MARK: - 清理全部沙盒容器内部缓存 (Library/Caches + tmp，保留用户数据与账号)
    public func cleanContainerCaches() async -> Int64 {
        #if targetEnvironment(macCatalyst)
        // Catalyst 未沙盒时 ~/Documents/Data/Application 可能属于其它容器工具，禁止清理。
        return 0
        #else
        let freed: Int64 = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let total = Self.purgeContainerCaches()
                continuation.resume(returning: total)
            }
        }
        refreshStorage()
        return freed
        #endif
    }

    private nonisolated static func containerDataRoots() -> [URL] {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return [] }
        let candidates = [
            docs.appendingPathComponent("Data/Application", isDirectory: true),
            docs.appendingPathComponent("LiveContainer/Data/Application", isDirectory: true)
        ]
        return candidates.filter { fm.fileExists(atPath: $0.path) }
    }

    private nonisolated static func calculateContainerCachesSize() -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for root in containerDataRoots() {
            guard let containers = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
            for container in containers {
                for rel in ["Library/Caches", "tmp"] {
                    let target = container.appendingPathComponent(rel, isDirectory: true)
                    if fm.fileExists(atPath: target.path) {
                        total += calculateDirectorySize(target)
                    }
                }
            }
        }
        return total
    }

    private nonisolated static func purgeContainerCaches() -> Int64 {
        let fm = FileManager.default
        var freed: Int64 = 0
        for root in containerDataRoots() {
            guard let containers = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
            for container in containers {
                for rel in ["Library/Caches", "tmp"] {
                    let target = container.appendingPathComponent(rel, isDirectory: true)
                    guard let items = try? fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil) else { continue }
                    for item in items {
                        let size = calculateDirectorySize(item)
                        if (try? fm.removeItem(at: item)) != nil {
                            freed += size
                        }
                    }
                }
            }
        }
        // 标记在下次启动 LiveProcess 时顺带清理其扩展私有容器缓存
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let reportDir = docs.appendingPathComponent(".gnoix_ext_storage", isDirectory: true)
            try? fm.createDirectory(at: reportDir, withIntermediateDirectories: true)
            let flagURL = reportDir.appendingPathComponent("clean_liveprocess.flag")
            try? Data("1".utf8).write(to: flagURL, options: [.atomic])
        }
        return freed
    }

    // MARK: - 清理全部已下载/已签名 IPA
    public func cleanAllIPAs() async {
        #if targetEnvironment(macCatalyst)
        // Mac 版不管理 IPA，也不扫描用户文稿。
        return
        #else
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let ipas = Self.scanIPAFiles()
                for item in ipas where !item.isSystemProtected {
                    try? FileManager.default.removeItem(at: item.url)
                }
                continuation.resume()
            }
        }
        refreshStorage()
        #endif
    }
    
    // MARK: - 清理指定单项文件或目录
    public func deleteItem(_ item: StorageItem) -> Bool {
        guard !item.isSystemProtected else { return false }
        do {
            try fileManager.removeItem(at: item.url)
            refreshStorage()
            return true
        } catch {
            NSLog("[StorageManager] ❌ 删除文件失败: %@, 错误: %@", item.url.path, error.localizedDescription)
            return false
        }
    }
    
    // MARK: - 目录文件浏览列表获取
    public func listContents(of directoryURL: URL) -> [StorageItem] {
        Self.listContentsSync(of: directoryURL)
    }

    /// 异步枚举目录并计算子目录大小，避免阻塞主线程（ABI 增量新增，不改动原同步方法签名）。
    public func listContentsAsync(of directoryURL: URL) async -> [StorageItem] {
        await Task.detached(priority: .userInitiated) {
            Self.listContentsSync(of: directoryURL)
        }.value
    }

    private nonisolated static func listContentsSync(of directoryURL: URL) -> [StorageItem] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        
        var items: [StorageItem] = []
        for url in urls {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            let size = isDir ? Self.calculateDirectorySize(url) : Self.getFileSize(url)
            let isProtected = Self.isProtectedPath(url)
            
            let item = StorageItem(
                id: url.path,
                name: url.lastPathComponent,
                url: url,
                size: size,
                isDirectory: isDir,
                category: Self.categorizeURL(url),
                modificationDate: modDate,
                isSystemProtected: isProtected
            )
            items.append(item)
        }
        
        // 排序规则：目录在前，按大小降序
        return items.sorted {
            if $0.isDirectory && !$1.isDirectory { return true }
            if !$0.isDirectory && $1.isDirectory { return false }
            return $0.size > $1.size
        }
    }
    
    // MARK: - 私有静态辅助与扫描实现 (标记为 nonisolated，确保后台高并发执行不占用主线程)
    
    private nonisolated static func getDeviceStorageInfo() -> (total: Int64, free: Int64) {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory())
        do {
            let values = try homeURL.resourceValues(forKeys: [
                .volumeTotalCapacityKey,
                .volumeAvailableCapacityForImportantUsageKey
            ])
            let total = Int64(values.volumeTotalCapacity ?? 0)
            let free = values.volumeAvailableCapacityForImportantUsage ?? 0
            return (total, free)
        } catch {
            return (0, 0)
        }
    }
    
    private nonisolated static func scanIPAFiles() -> [StorageItem] {
        #if targetEnvironment(macCatalyst)
        return []
        #else
        var results: [StorageItem] = []
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        var searchDirs: [(url: URL, isProtected: Bool, includeDownloading: Bool)] = [
            (docs, false, false),
            (docs.appendingPathComponent("IPAs", isDirectory: true), false, false),
            (docs.appendingPathComponent("Downloads", isDirectory: true), false, false),
            (docs.appendingPathComponent("LiveContainer/IPAs", isDirectory: true), false, false),
            (docs.appendingPathComponent("Export", isDirectory: true), false, false)
        ]

        // 额外暴露 Library/Application Support 下可能体积较大的安装包目录（自签续签备份加只读保护防误删）
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            searchDirs.append((appSupport.appendingPathComponent("AutoSignIPAs", isDirectory: true), true, false))
            searchDirs.append((appSupport.appendingPathComponent("AutoSignOutput", isDirectory: true), true, false))
            searchDirs.append((appSupport.appendingPathComponent("MarketDownloads", isDirectory: true), false, true))
        }

        var visitedPaths = Set<String>()

        for entry in searchDirs {
            guard fm.fileExists(atPath: entry.url.path) else { continue }
            if let enumerator = fm.enumerator(
                at: entry.url,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsSubdirectoryDescendants]
            ) {
                for case let fileURL as URL in enumerator {
                    let ext = fileURL.pathExtension.lowercased()
                    let isAllowed = ext == "ipa" || ext == "deb" || ext == "dylib" || (entry.includeDownloading && ext == "downloading")
                    guard isAllowed else { continue }
                    let resolvedPath = fileURL.standardizedFileURL.resolvingSymlinksInPath().path
                    guard visitedPaths.insert(resolvedPath).inserted else { continue }
                    let size = getFileSize(fileURL)
                    let modDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    results.append(StorageItem(
                        id: fileURL.path,
                        name: fileURL.lastPathComponent,
                        url: fileURL,
                        size: size,
                        isDirectory: false,
                        category: .ipas,
                        modificationDate: modDate,
                        isSystemProtected: entry.isProtected
                    ))
                }
            }
        }

        return results.sorted { $0.size > $1.size }
        #endif
    }
    
    private nonisolated static func isValidContainerAppBundle(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              isDir.boolValue else {
            return false
        }
        let infoPlistURL = url.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: infoPlistURL),
              (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] != nil else {
            return false
        }
        return true
    }

    private nonisolated static func scanContainerApplications() -> (items: [StorageItem], brokenItems: [StorageItem], matchedDataDirNames: Set<String>) {
        #if targetEnvironment(macCatalyst)
        return ([], [], [])
        #else
        var results: [StorageItem] = []
        var brokenItems: [StorageItem] = []
        var matchedDataDirNames = Set<String>()
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let appsDir = docs.appendingPathComponent("Applications", isDirectory: true)
        let dataRoot = docs.appendingPathComponent("Data/Application", isDirectory: true)
        
        if fm.fileExists(atPath: appsDir.path),
           let contents = try? fm.contentsOfDirectory(at: appsDir, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]) {
            for appURL in contents where appURL.pathExtension.lowercased() == "app" {
                let modDate = (try? appURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                if !isValidContainerAppBundle(appURL) {
                    let isDir = (try? appURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    let size = isDir ? calculateDirectorySize(appURL) : getFileSize(appURL)
                    brokenItems.append(StorageItem(
                        id: appURL.path,
                        name: "\(appURL.lastPathComponent) (残留损坏容器)",
                        url: appURL,
                        size: size,
                        isDirectory: isDir,
                        category: .temp,
                        modificationDate: modDate,
                        isSystemProtected: false
                    ))
                    continue
                }
                
                let appSize = calculateDirectorySize(appURL)
                // 真实数据目录：Documents/Data/Application/<LCDataUUID>
                var dataUUID: String?
                let lcInfoURL = appURL.appendingPathComponent("LCAppInfo.plist")
                if let data = try? Data(contentsOf: lcInfoURL),
                   let info = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
                   let uuid = info["LCDataUUID"] as? String, !uuid.isEmpty {
                    dataUUID = uuid
                }
                var dataSize: Int64 = 0
                if let uuid = dataUUID {
                    let matchingDataURL = dataRoot.appendingPathComponent(uuid, isDirectory: true)
                    if fm.fileExists(atPath: matchingDataURL.path) {
                        dataSize = calculateDirectorySize(matchingDataURL)
                        matchedDataDirNames.insert(uuid)
                    }
                }
                
                let totalSize = appSize + dataSize
                
                results.append(StorageItem(
                    id: appURL.path,
                    name: appURL.deletingPathExtension().lastPathComponent,
                    url: appURL,
                    size: totalSize,
                    isDirectory: true,
                    category: .container,
                    modificationDate: modDate,
                    isSystemProtected: false
                ))
            }
        }
        
        return (
            results.sorted { $0.size > $1.size },
            brokenItems.sorted { $0.size > $1.size },
            matchedDataDirNames
        )
        #endif
    }
    
    private nonisolated static func scanBookFiles() -> [StorageItem] {
        #if targetEnvironment(macCatalyst)
        return []
        #else
        var results: [StorageItem] = []
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let booksDir = docs.appendingPathComponent("Books", isDirectory: true)
        
        if fm.fileExists(atPath: booksDir.path),
           let contents = try? fm.contentsOfDirectory(at: booksDir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]) {
            for fileURL in contents {
                let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let size = isDir ? calculateDirectorySize(fileURL) : getFileSize(fileURL)
                let modDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                
                results.append(StorageItem(
                    id: fileURL.path,
                    name: fileURL.lastPathComponent,
                    url: fileURL,
                    size: size,
                    isDirectory: isDir,
                    category: .books,
                    modificationDate: modDate,
                    isSystemProtected: false
                ))
            }
        }
        
        return results.sorted { $0.size > $1.size }
        #endif
    }
    
    private nonisolated static func scanLogFiles() -> [StorageItem] {
        #if targetEnvironment(macCatalyst)
        return []
        #else
        var results: [StorageItem] = []
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let sysLogsDir = docs.appendingPathComponent("SystemLogs", isDirectory: true)
        
        // 1. 扫描 SystemLogs 文件夹
        if fm.fileExists(atPath: sysLogsDir.path),
           let contents = try? fm.contentsOfDirectory(at: sysLogsDir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) {
            for logURL in contents {
                let size = getFileSize(logURL)
                let modDate = (try? logURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                results.append(StorageItem(
                    id: logURL.path,
                    name: logURL.lastPathComponent,
                    url: logURL,
                    size: size,
                    isDirectory: false,
                    category: .logs,
                    modificationDate: modDate,
                    isSystemProtected: false
                ))
            }
        }
        
        // 2. 扫描根目录下导出的日志文件
        if let rootContents = try? fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) {
            for file in rootContents {
                let name = file.lastPathComponent
                if name.hasPrefix("Gnoix_System_Logs_") && name.hasSuffix(".txt") {
                    let size = getFileSize(file)
                    let modDate = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    results.append(StorageItem(
                        id: file.path,
                        name: name,
                        url: file,
                        size: size,
                        isDirectory: false,
                        category: .logs,
                        modificationDate: modDate,
                        isSystemProtected: false
                    ))
                }
            }
        }
        
        return results.sorted { $0.size > $1.size }
        #endif
    }
    
    private nonisolated static func scanTempFiles() -> [StorageItem] {
        #if targetEnvironment(macCatalyst)
        return []
        #else
        var results: [StorageItem] = []
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
        
        if let contents = try? fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]) {
            for fileURL in contents {
                let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let size = isDir ? calculateDirectorySize(fileURL) : getFileSize(fileURL)
                let modDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                
                results.append(StorageItem(
                    id: fileURL.path,
                    name: fileURL.lastPathComponent,
                    url: fileURL,
                    size: size,
                    isDirectory: isDir,
                    category: .temp,
                    modificationDate: modDate,
                    isSystemProtected: false
                ))
            }
        }
        
        return results.sorted { $0.size > $1.size }
        #endif
    }
    
    private nonisolated static func calculateMediaCaches() -> (size: Int64, count: Int) {
        #if targetEnvironment(macCatalyst)
        return (0, 0)
        #else
        var total: Int64 = 0
        var count: Int = 0
        // 统一按物理磁盘块统计 Library/Caches 下所有非系统缓存（含 Kingfisher 与 URLCache 对应目录），
        // 避免混用逻辑字节与磁盘分配块大小导致分类偏差。
        if let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
           let cacheFiles = try? FileManager.default.contentsOfDirectory(at: cachesDir, includingPropertiesForKeys: [.isDirectoryKey]) {
            var seenInodes = Set<FileInodeKey>()
            for file in cacheFiles {
                let name = file.lastPathComponent
                if name.hasPrefix("com.apple.") { continue }
                let isDir = (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let s = isDir ? calculateDirectorySize(file, seenInodes: &seenInodes) : getFileSize(file)
                total += s
                if s > 0 { count += 1 }
            }
        }
        return (total, count)
        #endif
    }
    
    private nonisolated static func scanOtherDocuments(ipaItems: [StorageItem] = [], matchedDataDirNames: Set<String> = []) -> [StorageItem] {
        #if targetEnvironment(macCatalyst)
        // Mac 未沙盒时 ~/Documents 是用户文稿目录，不能列入可删除的“其它文件”。
        return []
        #else
        var results: [StorageItem] = []
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        
        let excludedFolderNames: Set<String> = [
            "IPAs", "Downloads", "Applications", "Data", "Books", "SystemLogs", "LiveContainer", "Export"
        ]
        
        if let contents = try? fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]) {
            for fileURL in contents {
                let name = fileURL.lastPathComponent
                if excludedFolderNames.contains(name) { continue }
                if name.hasPrefix("Gnoix_System_Logs_") { continue }
                if ["ipa", "deb", "dylib"].contains(fileURL.pathExtension.lowercased()) { continue }
                
                let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let size = isDir ? calculateDirectorySize(fileURL) : getFileSize(fileURL)
                let modDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                let isProtected = isProtectedPath(fileURL)
                
                results.append(StorageItem(
                    id: fileURL.path,
                    name: name,
                    url: fileURL,
                    size: size,
                    isDirectory: isDir,
                    category: .other,
                    modificationDate: modDate,
                    isSystemProtected: isProtected
                ))
            }
        }
        
        // 3. LiveContainer 运行数据（AppGroup 回退、共享插件等），扣除已在 IPA 分类里统计的文件
        let liveContainerDir = docs.appendingPathComponent("LiveContainer", isDirectory: true)
        if fm.fileExists(atPath: liveContainerDir.path) {
            let total = calculateDirectorySize(liveContainerDir)
            let countedIPAs = ipaItems
                .filter { $0.url.path.contains("/LiveContainer/") }
                .reduce(Int64(0)) { $0 + $1.size }
            let size = max(0, total - countedIPAs)
            if size > 0 {
                results.append(StorageItem(
                    id: liveContainerDir.path,
                    name: "LiveContainer 运行数据",
                    url: liveContainerDir,
                    size: size,
                    isDirectory: true,
                    category: .other,
                    modificationDate: (try? liveContainerDir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate),
                    isSystemProtected: true
                ))
            }
        }

        // 4. 未关联到任何已安装 App 的容器数据目录
        let dataAppsRoot = docs.appendingPathComponent("Data/Application", isDirectory: true)
        if fm.fileExists(atPath: dataAppsRoot.path),
           let dirs = try? fm.contentsOfDirectory(at: dataAppsRoot, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey]) {
            var orphanTotal: Int64 = 0
            var orphanCount = 0
            for dir in dirs where !matchedDataDirNames.contains(dir.lastPathComponent) {
                let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }
                orphanTotal += calculateDirectorySize(dir)
                orphanCount += 1
            }
            if orphanTotal > 0 {
                results.append(StorageItem(
                    id: dataAppsRoot.path,
                    name: "未关联的容器数据（\(orphanCount) 个）",
                    url: dataAppsRoot,
                    size: orphanTotal,
                    isDirectory: true,
                    category: .other,
                    modificationDate: nil,
                    isSystemProtected: true
                ))
            }
        }

        return results.sorted { $0.size > $1.size }
        #endif
    }
    
    // MARK: - 应用本体与系统数据（与 iOS 设置口径对齐）

    private nonisolated static func scanAppBundle() -> [StorageItem] {
        let bundleURL = Bundle.main.bundleURL
        let size = calculateDirectorySize(bundleURL)
        guard size > 0 else { return [] }
        return [StorageItem(
            id: bundleURL.path,
            name: "Gnoix 应用本体与框架",
            url: bundleURL,
            size: size,
            isDirectory: true,
            category: .app,
            modificationDate: nil,
            isSystemProtected: true
        )]
    }

    /// 获取当前进程真实已授权的 App Group 列表（描述文件 Entitlements + SecTask 运行时授权）。
    /// 绝不对未授权组调用 containerURL，避免部分 iOS 17 系统阻塞主线程。
    private nonisolated static func entitledAppGroupIdentifiers() -> [String] {
        var ids: [String] = []
        func add(_ id: String) {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !ids.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else { return }
            ids.append(trimmed)
        }

        // 1. 解析当前 App 内嵌描述文件的 App Group Entitlements
        let bundleURL = Bundle.main.bundleURL
        let profileURLs: [URL] = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            bundleURL.appendingPathComponent("embedded.mobileprovision"),
            bundleURL.deletingLastPathComponent().appendingPathComponent("embedded.mobileprovision")
        ].compactMap { $0 }
        for url in profileURLs {
            guard let data = try? Data(contentsOf: url), !data.isEmpty,
                  let start = data.range(of: Data("<?xml".utf8)),
                  let end = data.range(of: Data("</plist>".utf8), options: .backwards, in: start.lowerBound..<data.count) else { continue }
            let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
            if let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
               let entitlements = plist["Entitlements"] as? [String: Any],
               let groups = entitlements["com.apple.security.application-groups"] as? [String],
               !groups.isEmpty {
                groups.forEach(add)
                break
            }
        }

        // 2. 运行时 SecTask 真实生效 Entitlements
        typealias SecTaskCreateFn = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
        typealias SecTaskCopyFn = @convention(c) (CFTypeRef?, CFString, UnsafeMutablePointer<CFError?>?) -> Unmanaged<CFTypeRef>?
        let handle = UnsafeMutableRawPointer(bitPattern: -2)
        if let createSym = dlsym(handle, "SecTaskCreateFromSelf"),
           let copySym = dlsym(handle, "SecTaskCopyValueForEntitlement") {
            let createFn = unsafeBitCast(createSym, to: SecTaskCreateFn.self)
            let copyFn = unsafeBitCast(copySym, to: SecTaskCopyFn.self)
            if let task = createFn(nil)?.takeRetainedValue() {
                defer { _ = task }
                if let value = copyFn(task, "com.apple.security.application-groups" as CFString, nil)?.takeRetainedValue(),
                   CFGetTypeID(value) == CFArrayGetTypeID() {
                    for case let group as String in (value as? [Any]) ?? [] {
                        add(group)
                    }
                }
            }
        }
        return ids
    }

    private nonisolated static func scanExtensionStorageReports() -> [StorageItem] {
        #if targetEnvironment(macCatalyst)
        return []
        #else
        let fm = FileManager.default
        var reportDirs: [URL] = []
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            reportDirs.append(docs.appendingPathComponent(".gnoix_ext_storage", isDirectory: true))
        }
        for groupID in entitledAppGroupIdentifiers() {
            if let groupURL = fm.containerURL(forSecurityApplicationGroupIdentifier: groupID) {
                reportDirs.append(groupURL.appendingPathComponent(".gnoix_ext_storage", isDirectory: true))
            }
        }

        struct ReportEntry {
            let id: String
            let name: String
            let bytes: Int64
            let updatedAt: TimeInterval
            let fileURL: URL
        }

        var latestByID: [String: ReportEntry] = [:]
        var seenDirs = Set<String>()
        for dir in reportDirs {
            let resolvedDir = dir.standardizedFileURL.resolvingSymlinksInPath()
            guard seenDirs.insert(resolvedDir.path).inserted,
                  let files = try? fm.contentsOfDirectory(at: resolvedDir, includingPropertiesForKeys: nil) else {
                continue
            }
            for file in files where file.pathExtension.lowercased() == "json" {
                guard let data = try? Data(contentsOf: file),
                      let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let id = dict["id"] as? String, !id.isEmpty,
                      let bytesNum = dict["bytes"] as? NSNumber else {
                    continue
                }
                let bytes = bytesNum.int64Value
                guard bytes > 0 else { continue }
                let name = (dict["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
                let updatedAt = (dict["updatedAt"] as? NSNumber)?.doubleValue ?? 0
                if let existing = latestByID[id], existing.updatedAt >= updatedAt {
                    continue
                }
                latestByID[id] = ReportEntry(
                    id: id,
                    name: name,
                    bytes: bytes,
                    updatedAt: updatedAt,
                    fileURL: file
                )
            }
        }

        return latestByID.values
            .sorted { $0.bytes > $1.bytes }
            .map { entry in
                StorageItem(
                    id: "ext_storage_\(entry.id)",
                    name: "\(entry.name)（扩展容器）",
                    url: entry.fileURL,
                    size: entry.bytes,
                    isDirectory: true,
                    category: .system,
                    modificationDate: entry.updatedAt > 0 ? Date(timeIntervalSince1970: entry.updatedAt) : nil,
                    isSystemProtected: true
                )
            }
        #endif
    }

    private nonisolated static func scanAppGroupContainers() -> [StorageItem] {
        #if targetEnvironment(macCatalyst)
        return []
        #else
        var groupItems: [StorageItem] = []
        let fm = FileManager.default
        let homePath = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.resolvingSymlinksInPath().path

        // 当前宿主真实已授权的全部 App Group 共享容器
        var seenGroupPaths = Set<String>()
        var seenInodes = Set<FileInodeKey>()
        for groupID in entitledAppGroupIdentifiers() {
            guard let url = fm.containerURL(forSecurityApplicationGroupIdentifier: groupID) else { continue }
            let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
            // 若系统 Hook 将某共享组映射到了宿主自身沙盒内（已由 sandboxTotal 统计），则不重复计入
            if resolved.path == homePath || resolved.path.hasPrefix(homePath + "/") { continue }
            guard seenGroupPaths.insert(resolved.path).inserted,
                  fm.fileExists(atPath: resolved.path) else { continue }
            let size = calculateDirectorySize(resolved, seenInodes: &seenInodes)
            guard size > 0 else { continue }
            groupItems.append(StorageItem(
                id: resolved.path,
                name: "共享容器 \(groupID)",
                url: resolved,
                size: size,
                isDirectory: true,
                category: .appGroup,
                modificationDate: nil,
                isSystemProtected: true
            ))
        }
        return groupItems.sorted { $0.size > $1.size }
        #endif
    }

    // MARK: - 保护性判定 (禁止误删核心数据)
    public nonisolated static func isProtectedPath(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        if name.contains("legado.db") || name.contains("legado.db-wal") || name.contains("legado.db-shm") {
            return true
        }
        if name == "cert.p12" || name == "pass.txt" || name == "embedded.mobileprovision" {
            return true
        }
        // 目录级保护：这些目录一旦被整目录删除，会连带丢失容器应用、数据容器、书库或插件，
        // 而删除单个文件的诉求在各专用页面里都有入口。
        let protectedDirectories: Set<String> = [
            "applications", "data", "books", "livecontainer", "sibootrescue",
            "plugins", "tweaks", "switcherplugin", "systemlogs", "exports", "export",
            "documents", "library"
        ]
        if protectedDirectories.contains(name),
           (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            return true
        }
        return false
    }
    
    public nonisolated static func categorizeURL(_ url: URL) -> StorageCategory {
        let path = url.path.lowercased()
        let ext = url.pathExtension.lowercased()
        
        if ext == "ipa" || ext == "deb" || ext == "dylib" || path.contains("/ipas") {
            return .ipas
        }
        if path.contains("/applications") || path.contains("/data") {
            return .container
        }
        if path.contains("/books") || ext == "epub" || ext == "txt" {
            return .books
        }
        if path.contains("/systemlogs") || path.contains("gnoix_system_logs_") || ext == "log" {
            return .logs
        }
        if path.contains("/tmp") || path.contains("/caches") {
            return .temp
        }
        return .other
    }
    
    public nonisolated static func getFileSize(_ url: URL) -> Int64 {
        do {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey])
            if values.isSymbolicLink == true {
                return 0
            }
            return Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        } catch {
            return 0
        }
    }

    public nonisolated static func calculateDirectorySize(_ dirURL: URL) -> Int64 {
        var seenInodes = Set<FileInodeKey>()
        return calculateDirectorySize(dirURL, seenInodes: &seenInodes)
    }

    private nonisolated static func calculateDirectorySize(_ dirURL: URL, seenInodes: inout Set<FileInodeKey>) -> Int64 {
        var totalSize: Int64 = 0
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: dirURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey]) else {
                continue
            }
            if values.isSymbolicLink == true || values.isRegularFile != true {
                continue
            }
            var st = stat()
            if lstat(fileURL.path, &st) == 0 {
                let key = FileInodeKey(dev: st.st_dev, ino: st.st_ino)
                guard seenInodes.insert(key).inserted else { continue }
                if let allocated = values.totalFileAllocatedSize {
                    totalSize += Int64(allocated)
                } else if st.st_blocks > 0 {
                    totalSize += Int64(st.st_blocks) * 512
                } else {
                    totalSize += Int64(values.fileSize ?? 0)
                }
            } else {
                totalSize += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
            }
        }
        return totalSize
    }
}
