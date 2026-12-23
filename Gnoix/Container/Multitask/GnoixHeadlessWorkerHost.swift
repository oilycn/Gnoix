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
