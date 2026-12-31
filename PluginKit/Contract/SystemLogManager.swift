//
//  SystemLogManager.swift
//  Gnoix
//
//  系统运行与崩溃日志管理服务：自动限容轮转、全局崩溃捕获、多级别日志记录与导出
//

import Foundation
import UIKit

@objc public enum SystemLogLevel: Int, Sendable {
    case info = 0
    case warn = 1
    case error = 2
    case crash = 3
    
    public var label: String {
        switch self {
        case .info: return "INFO"
        case .warn: return "WARN"
        case .error: return "ERROR"
        case .crash: return "CRASH"
        }
    }
    
    public var symbol: String {
        switch self {
        case .info: return "ℹ️"
        case .warn: return "⚠️"
        case .error: return "🚨"
        case .crash: return "💥"
        }
    }
}

public struct SystemLogEntry: Identifiable, Equatable {
    public let id = UUID()
    public let timestamp: Date
    public let level: SystemLogLevel
    public let tag: String
    public let message: String
    
    private static let formatterLock = NSLock()
    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        return df
    }()
    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    public var formattedTime: String {
        Self.formatterLock.lock()
        defer { Self.formatterLock.unlock() }
        return Self.timeFormatter.string(from: timestamp)
    }
    
    public var formattedDate: String {
        Self.formatterLock.lock()
        defer { Self.formatterLock.unlock() }
        return Self.dateFormatter.string(from: timestamp)
    }
    
    public var exportLine: String {
        return "[\(formattedDate)] [\(level.label)] [\(tag)] \(message)"
    }
}

private nonisolated(unsafe) var gCrashMarkerPathCStr: UnsafeMutablePointer<CChar>? = nil
private nonisolated(unsafe) var gSystemLogPathCStr: UnsafeMutablePointer<CChar>? = nil
private nonisolated(unsafe) var gInSignalHandler: sig_atomic_t = 0

private typealias CrashStackFrames64 = (
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?
)

/// 纯 async-signal-safe 写入崩溃记录（严禁 Swift 分配、ObjC 消息发送、DateFormatter 或 dladdr）
private func writeAsyncSignalCrashFile(
    path: UnsafePointer<CChar>,
    flags: Int32,
    sig: Int32,
    framesPtr: UnsafePointer<UnsafeMutableRawPointer?>,
    frameCount: Int32
) {
    let fd = open(path, flags, mode_t(0o644))
    guard fd >= 0 else { return }
    let prefix: StaticString = "[CRASH] 💥 [FATAL SIGNAL] Caught signal "
    _ = write(fd, prefix.utf8Start, prefix.utf8CodeUnitCount)

    var numBuf: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
    var n = sig
    var digits = 0
    if n <= 0 {
        numBuf.0 = 48
        digits = 1
    } else {
        var tmp: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
        withUnsafeMutableBytes(of: &tmp) { raw in
            var idx = 0
            while n > 0 && idx < 4 {
                raw[idx] = UInt8(48 + (n % 10))
                n /= 10
                idx += 1
            }
            digits = idx
        }
        withUnsafeMutableBytes(of: &numBuf) { dst in
            withUnsafeBytes(of: &tmp) { src in
                for i in 0..<digits {
                    dst[i] = src[digits - 1 - i]
                }
            }
        }
    }
    withUnsafeBytes(of: &numBuf) { raw in
        if let base = raw.baseAddress {
            _ = write(fd, base, digits)
        }
    }

    let suffix: StaticString = "\nStack backtrace:\n"
    _ = write(fd, suffix.utf8Start, suffix.utf8CodeUnitCount)
    backtrace_symbols_fd(framesPtr, frameCount, fd)
    let newline: StaticString = "\n"
    _ = write(fd, newline.utf8Start, newline.utf8CodeUnitCount)
    close(fd)
}

@objcMembers
public final class SystemLogManager: NSObject, ObservableObject {
    public static let shared = SystemLogManager()

    /// 日志根目录：iOS 在沙盒 Documents；Mac Catalyst 无沙盒，改放
    /// ~/Library/Application Support/GnoixMac，避免污染用户文稿目录。
    static var baseDirectory: URL {
        #if targetEnvironment(macCatalyst)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("GnoixMac", isDirectory: true)
        #else
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        #endif
    }
    
    // 内存中保留的最大日志条数（滚动保留最近排障窗口，避免长时运行无限占用内存与拖慢渲染）
    static let maxMemoryLogCount = 500
    // 日志文件最大体积 (256 KB，超过后自动截断只保留最新 400 行)
    static let maxLogFileSizeBytes: Int64 = 256 * 1024
    // 截断时保留的行数
    static let trimRetainLines = 400
    
    @Published public private(set) var logs: [SystemLogEntry] = []
    @Published public private(set) var hasLastCrash: Bool = false
    @Published public private(set) var lastCrashDetails: String? = nil
    
    private let logQueue = DispatchQueue(label: "cn.oily.gnoix.systemlog", qos: .utility)

    // 批量合并缓冲（仅在 logQueue 访问）：减少高频日志触发主线程 UI 重绘与逐行磁盘开关文件开销
    private var pendingUIEntries: [SystemLogEntry] = []
    private var pendingDiskLines: [String] = []
    private var flushScheduled = false
    private var writesSinceLastTrimCheck = 0
    private static let flushDebounceInterval: TimeInterval = 0.25
    private static let immediateFlushBatchSize = 16
    private static let trimCheckEveryFlushCount = 32

    // 文件体积缓存（避免 UI 每帧 stat 磁盘）
    private let sizeCacheLock = NSLock()
    private var sizeCachedDescription: String = "0 KB"
    private var sizeCachedAt: Date = .distantPast
    private static let sizeCacheTTL: TimeInterval = 5
    
    private lazy var logDirectory: URL = {
        let dir = Self.baseDirectory.appendingPathComponent("SystemLogs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    
    private lazy var logFileURL: URL = {
        return logDirectory.appendingPathComponent("system_app.log")
    }()
    
    private lazy var crashMarkerURL: URL = {
        return logDirectory.appendingPathComponent("last_fatal_crash.txt")
    }()
    
    // MARK: - 控制台输出重定向捕获
    private var stdoutPipe: Pipe?
    private var origStdout: Int32 = -1
    private var origStderr: Int32 = -1
    private var isCapturingConsole = false

    private override init() {
        super.init()
        setupCrashHandlers()
        startConsoleCapture()

        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let buildNum = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "5"
        let sysName = UIDevice.current.systemName
        let sysVer = UIDevice.current.systemVersion
        // 将历史日志加载与崩溃探测完全移至后台队列，杜绝启动主线程同步磁盘读取与解析
        logQueue.async { [weak self] in
            guard let self = self else { return }
            self.loadHistoricalLogs()
            self.detectPreviousCrash()
            self.log("Gnoix 系统就绪 (v\(appVer) Build \(buildNum), \(sysName) \(sysVer))", level: .info, tag: "System")
        }
    }
    
    /// 自动捕获底层标准输出与核心模块运行诊断 (无需在各个模块重复侵入式埋点)
    public func startConsoleCapture() {
        guard !isCapturingConsole else { return }

        #if targetEnvironment(macCatalyst)
        #if !DEBUG
        // Catalyst Release 默认关闭 dup2 劫持 stdout/stderr，避免启动开销与终端输出被吞；
        // 仅保留显式 SystemLogManager 日志与崩溃捕获，需要排查时可通过环境变量或调试开关显式开启。
        let envEnabled = ProcessInfo.processInfo.environment["GNOIX_ENABLE_CONSOLE_CAPTURE"] == "1"
        let defaultsEnabled = UserDefaults.standard.bool(forKey: "GnoixMacEnableConsoleCapture")
        guard envEnabled || defaultsEnabled else { return }
        #endif
        #endif

        isCapturingConsole = true
        
        origStdout = dup(STDOUT_FILENO)
        origStderr = dup(STDERR_FILENO)
        
        let pipe = Pipe()
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)
        
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            
            // 实时镜像回原生终端，确保 Xcode 调试依然可见
            if let orig = self?.origStdout, orig >= 0 {
                data.withUnsafeBytes { ptr in
                    if let base = ptr.baseAddress {
                        _ = write(orig, base, data.count)
                    }
                }
            }
            
            if let str = String(data: data, encoding: .utf8) {
                self?.handleConsoleLines(str)
            }
        }
        
        self.stdoutPipe = pipe
    }
    
    private func handleConsoleLines(_ text: String) {
        let lines = text.components(separatedBy: "\n")
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            
            // 过滤系统底层无意义网络噪音与调试冗余
            if line.contains("nw_resolver_") ||
               line.contains("Query fired: did not receive all answers") ||
               line.contains("nw_connection_") ||
               line.contains("boringssl_") ||
               line.contains("TIC Read Status") ||
               line.contains("kCFStreamErrorDomain") ||
               line.contains("Message from debugger: killed") ||
               line.contains("Metal API Validation") {
                continue
            }
            
            // 解析核心模块标签: 如 [SigningEngine] ... 或 [ContainerCertDiagnosis] ...
            var tag = "Core"
            var cleanMsg = line
            
            if line.hasPrefix("[") && line.contains("]") {
                if let endIdx = line.firstIndex(of: "]") {
                    let startIdx = line.index(after: line.startIndex)
                    tag = String(line[startIdx..<endIdx])
                    cleanMsg = String(line[line.index(after: endIdx)...]).trimmingCharacters(in: .whitespaces)
                }
            }
            
            var level: SystemLogLevel = .info
            let isFalseError = cleanMsg.contains("error: (null)") || cleanMsg.contains("error: nil") || cleanMsg.contains("error = (null)")
            if !isFalseError && (cleanMsg.contains("❌") || cleanMsg.contains("error") || cleanMsg.contains("Error") || cleanMsg.contains("失败") || cleanMsg.contains("FATAL") || cleanMsg.contains("无法")) {
                level = .error
            } else if cleanMsg.contains("⚠️") || cleanMsg.contains("warn") || cleanMsg.contains("Warn") || cleanMsg.contains("警告") || cleanMsg.contains("不同源") {
                level = .warn
            }
            
            // 重点收录高价值核心业务诊断日志
            let highValueTags = [
                "AutoSignManager", "SigningEngine", "SideSignerService", "SideRust",
                "SideFFI", "ContainerCertDiagnosis", "GnoixContainer", "LCMachOHelper",
                "OTAInstaller", "AppUpdateService", "AppleAuthService", "LocalNetworkAuthorizer",
                "JITLess", "Badge", "System", "Spider", "ZSign", "DocumentPicker",
                "TXMDebugger", "SideRemoteInstaller", "Multitask", "MultitaskKeepAlive", "ALTAppleAPI", "LiveProcess", "LP-Crash"
            ]

            let isHighValue = highValueTags.contains(where: { tag.contains($0) || cleanMsg.contains("[\($0)]") }) ||
                              cleanMsg.contains("证书") || cleanMsg.contains("签名") ||
                              cleanMsg.contains("沙盒") || cleanMsg.contains("OTA") ||
                              cleanMsg.contains("UDID") || cleanMsg.contains("Profile") ||
                              cleanMsg.contains("Anisette") || cleanMsg.contains("内存扩展") ||
                              cleanMsg.contains("INCREASED_MEMORY_LIMIT") || level == .error || level == .warn
            
            if isHighValue {
                log(cleanMsg, level: level, tag: tag)
            }
        }
    }
    
    // MARK: - 日志记录对外接口
    
    public func log(_ message: String, level: SystemLogLevel = .info, tag: String = "App") {
        let entry = SystemLogEntry(
            timestamp: Date(),
            level: level,
            tag: tag,
            message: message
        )
        
        // 统一进入后台串行队列做批量合并，避免突发日志逐条冲击主线程与频繁开关磁盘文件
        logQueue.async { [weak self] in
            guard let self = self else { return }
            self.pendingUIEntries.append(entry)
            if self.pendingUIEntries.count > Self.maxMemoryLogCount {
                self.pendingUIEntries.removeFirst(self.pendingUIEntries.count - Self.maxMemoryLogCount)
            }
            self.pendingDiskLines.append(entry.exportLine)
            
            if level == .error || level == .crash || self.pendingDiskLines.count >= Self.immediateFlushBatchSize {
                self.flushPendingLocked()
            } else if !self.flushScheduled {
                self.flushScheduled = true
                self.logQueue.asyncAfter(deadline: .now() + Self.flushDebounceInterval) { [weak self] in
                    self?.flushPendingLocked()
                }
            }
        }
    }

    /// 必须在 logQueue 上调用：将缓冲日志一次性推送到主线程与磁盘
    private func flushPendingLocked() {
        flushScheduled = false
        let uiBatch = pendingUIEntries
        let diskBatch = pendingDiskLines
        pendingUIEntries.removeAll(keepingCapacity: true)
        pendingDiskLines.removeAll(keepingCapacity: true)

        if !uiBatch.isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.logs.append(contentsOf: uiBatch)
                if self.logs.count > Self.maxMemoryLogCount {
                    self.logs.removeFirst(self.logs.count - Self.maxMemoryLogCount)
                }
            }
        }

        if !diskBatch.isEmpty {
            appendLinesToFile(diskBatch)
        }
    }
    
    @objc public static func recordLog(tag: String, message: String, isError: Bool = false) {
        shared.log(message, level: isError ? .error : .info, tag: tag)
    }
    
    // MARK: - 清空与文件管理
    
    public func clearLogs() {
        invalidateSizeCache()
        logQueue.async { [weak self] in
            guard let self = self else { return }
            self.pendingUIEntries.removeAll()
            self.pendingDiskLines.removeAll()
            self.flushScheduled = false
            self.writesSinceLastTrimCheck = 0
            let fm = FileManager.default
            try? fm.removeItem(at: self.logFileURL)
            try? fm.removeItem(at: self.crashMarkerURL)
            let doc = Self.baseDirectory
            try? fm.removeItem(at: doc.appendingPathComponent("container_boot.log"))
            try? fm.removeItem(at: doc.appendingPathComponent("GnoixGuestCrash.txt"))
            try? fm.removeItem(at: doc.appendingPathComponent("GnoixLiveProcessCrash.txt"))
            DispatchQueue.main.async {
                self.logs.removeAll()
                self.hasLastCrash = false
                self.lastCrashDetails = nil
            }
            Task { @MainActor in
                StorageManager.shared.refreshStorage()
            }
        }
    }
    
    /// 获取包含待刷缓冲在内的最新日志快照（保证导出与问题上报一条不漏）
    private func snapshotAllLogs() -> [SystemLogEntry] {
        var pending: [SystemLogEntry] = []
        logQueue.sync {
            pending = self.pendingUIEntries
        }
        if pending.isEmpty {
            return logs
        }
        let combined = logs + pending
        if combined.count > Self.maxMemoryLogCount {
            return Array(combined.suffix(Self.maxMemoryLogCount))
        }
        return combined
    }

    public func getExportText() -> String {
        var result = snapshotAllLogs().map { $0.exportLine }.joined(separator: "\n")
        let bootLogURL = Self.baseDirectory.appendingPathComponent("container_boot.log")
        if let bootData = try? Data(contentsOf: bootLogURL), !bootData.isEmpty {
            let maxBytes = 256 * 1024
            let slice = bootData.count > maxBytes ? bootData.suffix(maxBytes) : bootData
            if let bootContent = String(data: slice, encoding: .utf8) ?? String(decoding: slice, as: UTF8.self) as String?,
               !bootContent.isEmpty {
                let prefix = bootData.count > maxBytes ? "...(已裁剪历史旧日志，仅保留最近 256 KB)...\n" : ""
                result += "\n\n========== [容器启动黑匣子日志 (container_boot.log)] ==========\n" + prefix + bootContent
            }
        }
        return result
    }
    
    /// 文件体积描述（带 TTL 缓存）
    /// 调用方位于 SwiftUI body 中，直接 stat 会造成每帧同步磁盘 IO，故缓存数秒
    public func getLogFileSizeDescription() -> String {
        sizeCacheLock.lock()
        if Date().timeIntervalSince(sizeCachedAt) < Self.sizeCacheTTL {
            let cached = sizeCachedDescription
            sizeCacheLock.unlock()
            return cached
        }
        sizeCacheLock.unlock()

        let fresh = computeLogFileSizeDescription()

        sizeCacheLock.lock()
        sizeCachedDescription = fresh
        sizeCachedAt = Date()
        sizeCacheLock.unlock()
        return fresh
    }

    private func computeLogFileSizeDescription() -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logFileURL.path),
              let size = attrs[.size] as? Int64 else {
            return "0 KB"
        }
        let kb = Double(size) / 1024.0
        if kb >= 1024.0 {
            return String(format: "%.2f MB", kb / 1024.0)
        }
        return String(format: "%.1f KB", kb)
    }

    /// 使体积缓存失效（清空 / 大幅裁剪后调用）
    private func invalidateSizeCache() {
        sizeCacheLock.lock()
        sizeCachedAt = .distantPast
        sizeCacheLock.unlock()
    }
    
    // MARK: - 内部持久化与文件裁剪
    
    private func appendLinesToFile(_ lines: [String]) {
        let text = lines.joined(separator: "\n") + "\n"
        guard let data = text.data(using: .utf8) else { return }
        
        if let handle = try? FileHandle(forWritingTo: logFileURL) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: logFileURL, options: .atomic)
        }
        
        writesSinceLastTrimCheck += 1
        if writesSinceLastTrimCheck >= Self.trimCheckEveryFlushCount {
            writesSinceLastTrimCheck = 0
            trimLogFileIfNeeded()
        }
    }
    
    private func trimLogFileIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logFileURL.path),
              let size = attrs[.size] as? Int64,
              size > Self.maxLogFileSizeBytes else {
            return
        }
        
        guard let content = try? String(contentsOf: logFileURL, encoding: .utf8) else { return }
        let lines = content.components(separatedBy: "\n").filter { !$0.isEmpty }
        guard lines.count > Self.trimRetainLines else { return }
        
        let retained = Array(lines.suffix(Self.trimRetainLines)).joined(separator: "\n") + "\n"
        let trimmedHeader = "[系统运维] 日志文件已达到上限 (256KB)，已自动滚动保留最新 \(Self.trimRetainLines) 行。\n"
        try? (trimmedHeader + retained).write(to: logFileURL, atomically: true, encoding: .utf8)
        invalidateSizeCache()
    }
    
    private func loadHistoricalLogs() {
        trimLogFileIfNeeded()
        guard let content = try? String(contentsOf: logFileURL, encoding: .utf8) else { return }
        let lines = content.components(separatedBy: "\n").filter { !$0.isEmpty }
        
        var loaded: [SystemLogEntry] = []
        for line in lines.suffix(Self.maxMemoryLogCount) {
            loaded.append(parseLogLine(line))
        }
        
        DispatchQueue.main.async {
            let merged = loaded + self.logs
            if merged.count > Self.maxMemoryLogCount {
                self.logs = Array(merged.suffix(Self.maxMemoryLogCount))
            } else {
                self.logs = merged
            }
        }
    }
    
    private func parseLogLine(_ line: String) -> SystemLogEntry {
        // [2026-10-23 23:00:00] [INFO] [Tag] Message
        var level: SystemLogLevel = .info
        if line.contains("[CRASH]") {
            level = .crash
        } else if line.contains("[ERROR]") {
            level = .error
        } else if line.contains("[WARN]") {
            level = .warn
        }
        
        return SystemLogEntry(
            timestamp: Date(),
            level: level,
            tag: "History",
            message: line
        )
    }
    
    // MARK: - 崩溃检测与信号处理
    
    private func detectPreviousCrash() {
        guard FileManager.default.fileExists(atPath: crashMarkerURL.path),
              let crashText = try? String(contentsOf: crashMarkerURL, encoding: .utf8),
              !crashText.isEmpty else {
            return
        }
        
        DispatchQueue.main.async {
            self.hasLastCrash = true
            self.lastCrashDetails = crashText
            self.log("⚠️ 发现上次应用闪退日志:\n\(crashText)", level: .crash, tag: "CrashGuard")
        }
    }
    
    private func setupCrashHandlers() {
        // 预分配静态 C 字符串路径，确保致命信号回调期间不触碰 Swift 运行时、FileManager 或堆锁
        if gCrashMarkerPathCStr == nil {
            gCrashMarkerPathCStr = strdup(crashMarkerURL.path)
        }
        if gSystemLogPathCStr == nil {
            gSystemLogPathCStr = strdup(logFileURL.path)
        }

        // 1. 未捕获的 ObjC/Swift 异常拦截
        NSSetUncaughtExceptionHandler { exception in
            let symbols = exception.callStackSymbols.joined(separator: "\n  ")
            let crashReport = """
            💥 [FATAL EXCEPTION] \(exception.name.rawValue): \(exception.reason ?? "无原因描述")
            堆栈追踪:
              \(symbols)
            """
            SystemLogManager.recordCrashSync(crashReport)
        }
        
        // 2. 致命 Unix 信号捕获 (SIGSEGV/SIGBUS/SIGABRT/SIGTRAP/SIGILL)
        // 必须保持严格 async-signal-safe：禁止调用 backtrace_symbols(dladdr/malloc)、String、FileManager 等会加 os_unfair_lock 的操作
        let signalAction: @convention(c) (Int32) -> Void = { sig in
            if gInSignalHandler != 0 {
                signal(sig, SIG_DFL)
                raise(sig)
                return
            }
            gInSignalHandler = 1

            var callstack: CrashStackFrames64 = (
                nil, nil, nil, nil, nil, nil, nil, nil,
                nil, nil, nil, nil, nil, nil, nil, nil,
                nil, nil, nil, nil, nil, nil, nil, nil,
                nil, nil, nil, nil, nil, nil, nil, nil,
                nil, nil, nil, nil, nil, nil, nil, nil,
                nil, nil, nil, nil, nil, nil, nil, nil,
                nil, nil, nil, nil, nil, nil, nil, nil,
                nil, nil, nil, nil, nil, nil, nil, nil
            )
            withUnsafeMutablePointer(to: &callstack) { rawPtr in
                let framesPtr = UnsafeMutableRawPointer(rawPtr).assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
                let frameCount = backtrace(framesPtr, 64)
                if let crashPath = gCrashMarkerPathCStr {
                    writeAsyncSignalCrashFile(
                        path: crashPath,
                        flags: O_WRONLY | O_CREAT | O_TRUNC,
                        sig: sig,
                        framesPtr: framesPtr,
                        frameCount: frameCount
                    )
                }
                if let logPath = gSystemLogPathCStr {
                    writeAsyncSignalCrashFile(
                        path: logPath,
                        flags: O_WRONLY | O_CREAT | O_APPEND,
                        sig: sig,
                        framesPtr: framesPtr,
                        frameCount: frameCount
                    )
                }
            }

            // 恢复默认处理并重新 raise，让系统生成崩溃记录
            signal(sig, SIG_DFL)
            raise(sig)
        }
        
        signal(SIGABRT, signalAction)
        signal(SIGSEGV, signalAction)
        signal(SIGBUS, signalAction)
        signal(SIGILL, signalAction)
        signal(SIGTRAP, signalAction)
    }
    
    private static func recordCrashSync(_ crashInfo: String) {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let timestamp = df.string(from: Date())
        let fullLog = "[\(timestamp)] [CRASH] \(crashInfo)\n"
        
        // 1. 同步持久化至 last_fatal_crash.txt
        let doc = baseDirectory
        let crashFile = doc.appendingPathComponent("SystemLogs/last_fatal_crash.txt")
        try? FileManager.default.createDirectory(at: crashFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fullLog.write(to: crashFile, atomically: true, encoding: .utf8)
        
        // 2. 同步追加至 system_app.log
        let logFile = doc.appendingPathComponent("SystemLogs/system_app.log")
        if let handle = try? FileHandle(forWritingTo: logFile) {
            handle.seekToEndOfFile()
            if let data = fullLog.data(using: .utf8) {
                handle.write(data)
            }
            try? handle.close()
        } else {
            try? fullLog.write(to: logFile, atomically: true, encoding: .utf8)
        }
    }
    
    // MARK: - 全息排障快报生成
    
    /// 生成全息排障诊断快报（包含系统环境、证书状态、同源比对、应用版本等）
    public func generateFullDiagnosticReport() -> String {
        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "未知"
        let buildNum = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        let deviceModel = UIDevice.current.model
        let sysVer = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        let bundleID = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
        
        var report = """
        ==================================================
        🪐 Gnoix 全息系统运行与诊断快报
        ==================================================
        📅 生成时间: \(DateFormatter.localizedString(from: Date(), dateStyle: .medium, timeStyle: .medium))
        📱 设备环境: \(deviceModel) (\(sysVer))
        📦 应用版本: v\(appVer) (Build \(buildNum))
        🆔 宿主标识: \(bundleID)
        --------------------------------------------------
        """
        
        if hasLastCrash, let crash = lastCrashDetails {
            report += "\n\n💥 上次闪退捕获记录:\n\(crash)"
        }
        
        let currentLogs = snapshotAllLogs()
        report += "\n\n=================================================="
        report += "\n📝 最近核心运行与诊断日志 (\(currentLogs.count) 条):\n"
        report += currentLogs.suffix(150).map { $0.exportLine }.joined(separator: "\n")
        report += "\n=================================================="
        
        return report
    }
}
