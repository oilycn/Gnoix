//
//  GnoixHeadlessWorkerHost.swift
//  Gnoix
//
//  通用无界面 LiveProcess 后台插件子进程宿主桥接（零 GPL 耦合）：
//  - 允许运行时插件通过 NSClassFromString("GnoixHeadlessWorkerHost") 零耦合拉起独立扩展进程
//  - 支持可选端内真 JIT 挂载（非 TXM 设备直接 CS_DEBUGGED，iOS 26+ TXM 启动常驻调试器响应 brk #0xf00d / #0x69）
//  - 进程隔离：子进程崩溃或 OOM 绝不会拖垮宿主主 App
//

import Foundation
import Darwin
import GnoixPluginKit

@objc(GnoixHeadlessWorkerHost)
public final class GnoixHeadlessWorkerHost: NSObject {
    private struct WorkerRecord {
        let extensionObject: AnyObject
        let requestID: UUID
        let pid: Int32
    }

    private static let lock = NSLock()
    private static var activeWorkers: [Int32: WorkerRecord] = [:]

    @objc public static func isSupported() -> Bool {
        LCMultitaskSceneViewController.isLiveProcessAvailable()
    }

    @objc public static func canEnableInAppJIT() -> Bool {
        guard isSupported() else { return false }
        let hasPairing: Bool
        if Thread.isMainThread {
            hasPairing = MainActor.assumeIsolated {
                AutoSignManager.shared.pairingFile != nil
            }
        } else {
            let sema = DispatchSemaphore(value: 0)
            var result = false
            DispatchQueue.main.async {
                result = AutoSignManager.shared.pairingFile != nil
                sema.signal()
            }
            _ = sema.wait(timeout: .now() + 1.0)
            hasPairing = result
        }
        return hasPairing
    }

    @objc public static func hasTXM() -> Bool {
        ProcessInfo.processInfo.gnoixHasTXM
    }

    private static func appendWorkerStatus(_ path: String?, _ line: String) {
        guard let path, !path.isEmpty else { return }
        let fm = FileManager.default
        let dir = (path as NSString).deletingLastPathComponent
        if !dir.isEmpty && !fm.fileExists(atPath: dir) {
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        let ts = String(format: "%.3f", Date().timeIntervalSince1970)
        let text = "[\(ts)] \(line)\n"
        guard let data = text.data(using: .utf8) else { return }
        if !fm.fileExists(atPath: path) {
            fm.createFile(atPath: path, contents: data)
        } else if let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {}
        }
    }

    @objc(spawnWorkerWithDylibPath:entrySymbol:configJSON:bookmarkPaths:enableJIT:jitAbortPath:)
    public static func spawnWorker(
        dylibPath: String,
        entrySymbol: String,
        configJSON: String,
        bookmarkPaths: [String],
        enableJIT: Bool,
        jitAbortPath: String?
    ) -> Int32 {
        guard isSupported(), !dylibPath.isEmpty, !entrySymbol.isEmpty else {
            return 0
        }

        let fm = FileManager.default
        let docsPath = fm.urls(for: .documentDirectory, in: .userDomainMask).first?.path ?? ""
        let lcHomePath = (docsPath as NSString).deletingLastPathComponent

        var statusFilePath: String?
        if let cfgData = configJSON.data(using: .utf8),
           let cfgObj = (try? JSONSerialization.jsonObject(with: cfgData)) as? [String: Any],
           let rawStatus = cfgObj["statusFilePath"] as? String,
           !rawStatus.isEmpty {
            statusFilePath = rawStatus
        }

        // 先加入宿主 Documents/，确保 LiveProcess 侧 container_boot.log 与插件目录书签可稳定解析
        var orderedPaths: [String] = []
        var seenPaths = Set<String>()
        if !docsPath.isEmpty {
            let std = (docsPath as NSString).standardizingPath
            if seenPaths.insert(std).inserted {
                orderedPaths.append(docsPath)
            }
        }
        for path in bookmarkPaths where !path.isEmpty {
            let std = (path as NSString).standardizingPath
            if seenPaths.insert(std).inserted {
                orderedPaths.append(path)
            }
        }

        var bookmarks: [Data] = []
        for path in orderedPaths {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDir) {
                let url = URL(fileURLWithPath: path, isDirectory: isDir.boolValue)
                if let bm = LCMultitaskSceneViewController.createWorkerSecurityScopedBookmark(for: url) {
                    bookmarks.append(bm)
                }
            }
        }

        var userInfo: [AnyHashable: Any] = [
            "GnoixHeadlessWorkerMode": true,
            "lcHomePath": lcHomePath,
            "workerDylibPath": dylibPath,
            "workerEntrySymbol": entrySymbol,
            "workerConfigJSON": configJSON,
            "workerBookmarks": bookmarks,
            "GnoixHasTXM": hasTXM(),
            "GnoixWaitForJIT": enableJIT,
        ]
        if let statusFilePath {
            userInfo["workerStatusPath"] = statusFilePath
        }

        let resolvedAbortURL: URL?
        if let jitAbortPath, !jitAbortPath.isEmpty {
            resolvedAbortURL = URL(fileURLWithPath: jitAbortPath)
            let abortDir = resolvedAbortURL!.deletingLastPathComponent().path
            if !abortDir.isEmpty && !fm.fileExists(atPath: abortDir) {
                try? fm.createDirectory(atPath: abortDir, withIntermediateDirectories: true)
            }
            try? fm.removeItem(at: resolvedAbortURL!)
            userInfo["jitAbortPath"] = jitAbortPath
        } else {
            resolvedAbortURL = nil
        }

        var extObj: AnyObject?
        var reqID: NSUUID?
        let pid = Int32(
            LCMultitaskSceneViewController.spawnHeadlessWorkerExtension(
                userInfo: userInfo,
                onTermination: { exitedPID in
                    let p = Int32(exitedPID)
                    lock.lock()
                    activeWorkers.removeValue(forKey: p)
                    lock.unlock()
                    if p > 0 {
                        GnoixMultitaskJITBridge.stopTXMDebugger(forPID: p)
                    }
                },
                outExtension: &extObj,
                outRequestID: &reqID
            )
        )

        guard pid > 0, let extObj else {
            let errLine = "host_spawn_failed:bookmarks=\(bookmarks.count)/\(orderedPaths.count)"
            appendWorkerStatus(statusFilePath, errLine)
            SystemLogManager.shared.log("启动无界面 LiveProcess 子进程失败 (bookmarks=\(bookmarks.count)/\(orderedPaths.count))", level: .error, tag: "HeadlessWorker")
            return 0
        }
        let recordUUID = (reqID as UUID?) ?? UUID()
        lock.lock()
        activeWorkers[pid] = WorkerRecord(extensionObject: extObj, requestID: recordUUID, pid: pid)
        lock.unlock()

        let txmFlag = hasTXM() ? 1 : 0
        let jitFlag = enableJIT ? 1 : 0
        appendWorkerStatus(statusFilePath, "host_spawned:pid=\(pid),bookmarks=\(bookmarks.count),txm=\(txmFlag),jit=\(jitFlag)")
        let spawnMsg = "已启动无界面 LiveProcess 子进程 (pid=\(pid), bookmarks=\(bookmarks.count)/\(orderedPaths.count), enableJIT=\(jitFlag), hasTXM=\(txmFlag))"
        NSLog("[HeadlessWorker] ✅ %@", spawnMsg)
        SystemLogManager.shared.log(spawnMsg, level: .info, tag: "HeadlessWorker")

        if enableJIT {
            appendWorkerStatus(statusFilePath, "host_jit_attaching")
            GnoixMultitaskJITBridge.enableJIT(forPID: pid) { success, errorMessage in
                if success {
                    lock.lock()
                    let stillActive = activeWorkers[pid] != nil
                    lock.unlock()
                    if !stillActive {
                        GnoixMultitaskJITBridge.stopTXMDebugger(forPID: pid)
                    } else {
                        appendWorkerStatus(statusFilePath, "host_jit_attached")
                        NSLog("[HeadlessWorker] ⚡️ 已为 Worker 子进程 (pid=%d) 挂载端内 JIT/TXM 调试通道", pid)
                        SystemLogManager.shared.log("已为 Worker 子进程 (pid=\(pid)) 挂载端内 JIT/TXM 调试通道", level: .info, tag: "HeadlessWorker")
                    }
                } else {
                    let msg = errorMessage?.isEmpty == false ? errorMessage! : "1"
                    appendWorkerStatus(statusFilePath, "host_jit_failed:\(msg)")
                    NSLog("[HeadlessWorker] ⚠️ Worker 子进程 (pid=%d) 挂载 JIT 失败: %@", pid, msg)
                    SystemLogManager.shared.log("Worker 子进程 (pid=\(pid)) 挂载 JIT 失败: \(msg)", level: .warn, tag: "HeadlessWorker")
                    if let resolvedAbortURL {
                        try? msg.write(to: resolvedAbortURL, atomically: true, encoding: .utf8)
                    }
                }
            }
        }

        return pid
    }

    @objc public static func isWorkerAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        lock.lock()
        let tracked = activeWorkers[pid] != nil
        lock.unlock()
        guard tracked else { return false }
        if Darwin.kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    @objc public static func terminateWorker(_ pid: Int32) {
        guard pid > 0 else { return }
        lock.lock()
        let record = activeWorkers.removeValue(forKey: pid)
        lock.unlock()
        GnoixMultitaskJITBridge.stopTXMDebugger(forPID: pid)
        if let record {
            LCMultitaskSceneViewController.killHeadlessWorkerExtension(record.extensionObject)
        } else {
            _ = Darwin.kill(pid, SIGKILL)
        }
        NSLog("[HeadlessWorker] 🧹 已终止 Worker 子进程 (pid=%d)", pid)
    }
}

// MARK: - 单开内置 TXM / JIT 辅助调试器入口（运行于 LiveProcess.appex 扩展进程内）

@objc(GnoixTXMHelperEntry)
public final class GnoixTXMHelperEntry: NSObject {
    private static let statusLock = NSLock()
    private static var isStarted = false
    private static let bootLogDateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return fmt
    }()

    private static func appendStatus(_ statusPath: String?, _ message: String) {
        NSLog("[TXMHelper] %@", message)
        let ts = String(format: "%.3f", Date().timeIntervalSince1970)
        let line = "[\(ts)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        let fm = FileManager.default
        statusLock.lock()
        defer { statusLock.unlock() }

        if let statusPath, !statusPath.isEmpty {
            let dir = (statusPath as NSString).deletingLastPathComponent
            if !dir.isEmpty && !fm.fileExists(atPath: dir) {
                try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            }
            if !fm.fileExists(atPath: statusPath) {
                fm.createFile(atPath: statusPath, contents: data)
            } else if let handle = FileHandle(forWritingAtPath: statusPath) {
                defer { try? handle.close() }
                do {
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                } catch {}
            }
        }

        if let homeC = getenv("LC_HOME_PATH"), homeC[0] != 0 {
            let home = String(cString: homeC)
            let bootLog = (home as NSString).appendingPathComponent("Documents/container_boot.log")
            let bootLine = "[\(bootLogDateFormatter.string(from: Date()))] [TXMHelper] \(message)\n"
            if let bootData = bootLine.data(using: .utf8) {
                let fd = Darwin.open(bootLog, O_WRONLY | O_CREAT | O_APPEND, 0o644)
                if fd >= 0 {
                    _ = bootData.withUnsafeBytes { ptr in
                        Darwin.write(fd, ptr.baseAddress, ptr.count)
                    }
                    Darwin.close(fd)
                }
            }
        }
    }

    @objc(startWithTargetPID:requiresResident:pairingJSONData:statusPath:)
    public static func start(
        targetPID: pid_t,
        requiresResident: Bool,
        pairingJSONData: Data,
        statusPath: String?
    ) {
        statusLock.lock()
        if isStarted {
            statusLock.unlock()
            return
        }
        isStarted = true
        statusLock.unlock()

        appendStatus(statusPath, "entry_invoked:target=\(targetPID),resident=\(requiresResident ? 1 : 0),bytes=\(pairingJSONData.count)")

        guard targetPID > 0, targetPID != getpid() else {
            appendStatus(statusPath, "txm_failed:目标 PID 无效 (\(targetPID))")
            usleep(100_000)
            _exit(2)
        }

        let pairing: PairingFile
        do {
            pairing = try JSONDecoder().decode(PairingFile.self, from: pairingJSONData)
        } catch {
            appendStatus(statusPath, "txm_failed:配对凭证解码失败: \(error.localizedDescription)")
            usleep(100_000)
            _exit(1)
        }

        guard pairing.hasValidCredentials else {
            appendStatus(statusPath, "txm_failed:配对凭证解析失败或密钥不完整")
            usleep(100_000)
            _exit(1)
        }
        appendStatus(statusPath, "pairing_parsed:udid=\(pairing.udid),lockdown=\(pairing.hasLockdownCredentials ? 1 : 0),remote=\(pairing.hasRemotePairingCredentials ? 1 : 0)")

        SideRemoteInstallerService.shared.diagnosticLogSink = { msg in
            Self.appendStatus(statusPath, "sri:\(msg)")
        }

        Task.detached(priority: .userInitiated) {
            func runAttach() async throws {
                if requiresResident {
                    try await SideRemoteInstallerService.shared.startTXMDebuggerSession(pid: targetPID, pairing: pairing)
                } else {
                    try await SideRemoteInstallerService.shared.enableJIT(pid: targetPID, pairing: pairing)
                }
            }

            do {
                do {
                    try await runAttach()
                } catch {
                    let ffi = error as? SideRemoteInstallerService.FFIError
                    let lowered = (ffi?.message ?? error.localizedDescription).lowercased()
                    let shouldRetry = ffi?.isInvalidService == true
                        || lowered.contains("debug_proxy")
                        || lowered.contains("servicenotfound")
                        || lowered.contains("service not found")
                    guard shouldRetry else { throw error }
                    appendStatus(statusPath, "ddi_remount_begin:\(error.localizedDescription)")
                    try await GnoixDeveloperDiskImageManager.shared.ensureMounted(pairing: pairing, force: true)
                    appendStatus(statusPath, "ddi_remount_ok")
                    try await runAttach()
                }

                if requiresResident {
                    appendStatus(statusPath, "txm_attached:pid=\(targetPID)")
                    // 守护循环：每 1 秒检测宿主进程及调试会话存活状态，宿主退出或会话结束后自动收尾退出
                    while true {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        let rc = Darwin.kill(targetPID, 0)
                        let alive = (rc == 0) || (errno == EPERM)
                        if !alive && errno == ESRCH {
                            appendStatus(statusPath, "target_exited:pid=\(targetPID)")
                            SideRemoteInstallerService.shared.stopTXMDebuggerSession(pid: targetPID)
                            usleep(100_000)
                            _exit(0)
                        }
                        if !SideRemoteInstallerService.shared.isTXMDebuggerSessionActive(pid: targetPID) {
                            appendStatus(statusPath, "txm_session_ended:pid=\(targetPID)")
                            usleep(100_000)
                            _exit(0)
                        }
                    }
                } else {
                    appendStatus(statusPath, "jit_detached_ok:pid=\(targetPID)")
                    usleep(100_000)
                    _exit(0)
                }
            } catch {
                appendStatus(statusPath, "txm_failed:\(error.localizedDescription)")
                usleep(100_000)
                _exit(1)
            }
        }
    }
}
