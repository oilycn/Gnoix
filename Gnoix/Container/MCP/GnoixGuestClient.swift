//
//  GnoixGuestClient.swift
//  Gnoix
//  Summary (EN): HTTP client for the guest-process sidecar: view tree, taps, text, screenshot, OCR.
//
//  The guest app runs GnoixGuestSidecar (inside LiveProcess) on 127.0.0.1:8850. The host talks to it
//  over loopback, so anything the guest is really showing - UIKit, SwiftUI, WebKit, Flutter - can be
//  read and touched, which the host's own view hierarchy cannot see.
//
//  Auth: the host owns the token. It is written to <LC_HOME_PATH>/Documents/.gnoix-sidecar-token,
//  a path both processes can resolve (the host publishes LC_HOME_PATH to the guest).
//

import Foundation
import Security

public struct GnoixGuestError: LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}

public final class GnoixGuestClient {
    public static let shared = GnoixGuestClient()

    public static let port: UInt16 = 8850

    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        cfg.connectionProxyDictionary = [:]      // loopback: never go through a proxy
        session = URLSession(configuration: cfg)
    }

    // MARK: - Shared token

    /// Documents directory of the host app; the guest resolves the same path through LC_HOME_PATH.
    public static var sharedDocumentsURL: URL {
        if let home = ProcessInfo.processInfo.environment["LC_HOME_PATH"], !home.isEmpty {
            return URL(fileURLWithPath: home).appendingPathComponent("Documents", isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
    }

    public static var tokenFileURL: URL {
        sharedDocumentsURL.appendingPathComponent(".gnoix-sidecar-token")
    }

    /// Creates the token on first use and returns it. Both sides re-read it per request, so a
    /// rotated token takes effect without restarting the guest.
    @discardableResult
    public static func ensureToken() -> String {
        let url = tokenFileURL
        if let existing = try? String(contentsOf: url, encoding: .utf8) {
            let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 16 { return trimmed }
        }
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? token.write(to: url, atomically: true, encoding: .utf8)
        return token
    }

    // MARK: - Transport

    private func url(_ path: String) -> URL {
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = Int(GnoixGuestClient.port)
        let parts = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        comps.path = String(parts[0])
        if parts.count == 2 { comps.percentEncodedQuery = String(parts[1]) }
        return comps.url ?? URL(string: "http://127.0.0.1:\(GnoixGuestClient.port)/guest/info")!
    }

    @discardableResult
    public func request(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Data {
        var req = URLRequest(url: url(path))
        req.httpMethod = method
        req.setValue("Bearer " + GnoixGuestClient.ensureToken(), forHTTPHeaderField: "Authorization")
        if let body = body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 { throw GnoixGuestError("客态侧车拒绝了令牌（401），请重启该应用") }
            if code >= 400 {
                let text = String(data: data, encoding: .utf8) ?? ""
                throw GnoixGuestError("客态侧车返回 \(code): \(text.prefix(200))")
            }
            return data
        } catch let err as GnoixGuestError {
            throw err
        } catch {
            throw GnoixGuestError("连不上客态侧车 127.0.0.1:\(GnoixGuestClient.port)（应用是否在多任务窗口里运行？）: \(error.localizedDescription)")
        }
    }

    public func json(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> [String: Any] {
        let data = try await request(path, method: method, body: body)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? ["raw": String(data: data, encoding: .utf8) ?? ""]
    }

    // MARK: - Endpoints

    public func info() async throws -> [String: Any] {
        let result = try await json("/guest/info")
        // Learn where this guest keeps its log before it dies, so /guest/logs still works afterwards.
        if let env = result["env"] as? [String: Any],
           let dir = env["logDir"] as? String,
           let path = env["logPath"] as? String, !dir.isEmpty {
            GnoixGuestClient.cacheLogDir(dir, fileName: (path as NSString).lastPathComponent)
        }
        return result
    }

    public func tree() async throws -> [String: Any] {
        try await json("/guest/ui/tree")
    }

    public func activate(_ spec: [String: Any]) async throws -> [String: Any] {
        try await json("/guest/ui/activate", method: "POST", body: spec)
    }

    public func tap(x: Double, y: Double) async throws -> [String: Any] {
        try await json("/guest/ui/tap", method: "POST", body: ["x": x, "y": y])
    }

    public func taps(steps: [[String: Any]], detectChange: Bool = true) async throws -> [String: Any] {
        try await json("/guest/ui/taps", method: "POST", body: ["steps": steps, "detectChange": detectChange])
    }

    public func text(_ value: String, replace: Bool = false) async throws -> [String: Any] {
        try await json("/guest/ui/text", method: "POST", body: ["text": value, "replace": replace])
    }

    public func ocr() async throws -> [String: Any] {
        try await json("/guest/ocr")
    }

    public func ocrHistory(limit: Int = 20) async throws -> [String: Any] {
        try await json("/guest/ocr/history?limit=\(limit)")
    }

    /// 客态日志：不传 name 时读当前 pid 的文件；list=true 时列出可读的日志文件。
    // MARK: - host-side log mirror
    //
    // A guest's PluginKit container can disappear with the process, so reading its log off disk after
    // a crash is not dependable (verified on device: the file is there while the app runs, gone after).
    // We therefore pull the tail while the guest is alive and keep our own copy in the host Documents,
    // which always outlives the child.
    public final class LogMirror {
        public static let shared = LogMirror()
        private var timers: [Int: Timer] = [:]
        private var offsets: [Int: Int] = [:]
        private let lock = NSLock()

        public static var directory: URL {
            let dir = GnoixGuestClient.sharedDocumentsURL.appendingPathComponent("GnoixRemoteControl", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        public static func path(pid: Int) -> URL {
            directory.appendingPathComponent("mirror-\(pid).log")
        }

        public func start(pid: Int) {
            guard pid > 0 else { return }
            lock.lock()
            let already = timers[pid] != nil
            lock.unlock()
            if already { return }
            let timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { _ in
                Task { await self.pull(pid: pid) }
            }
            lock.lock()
            timers[pid] = timer
            offsets[pid] = 0
            lock.unlock()
        }

        public func stop(pid: Int) {
            lock.lock()
            timers.removeValue(forKey: pid)?.invalidate()
            lock.unlock()
        }

        public func stopAll() {
            lock.lock()
            timers.values.forEach { $0.invalidate() }
            timers.removeAll()
            lock.unlock()
        }

        /// 读回镜像内容（进程已死时用它兜底）
        public static func text(pid: Int) -> String? {
            try? String(contentsOf: path(pid: pid), encoding: .utf8)
        }

        public static func latestPid() -> Int? {
            guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
            let mirrors = files.filter { $0.lastPathComponent.hasPrefix("mirror-") }
                .compactMap { url -> (Int, Date)? in
                    let name = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "mirror-", with: "")
                    guard let pid = Int(name) else { return nil }
                    let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return (pid, date)
                }
                .sorted { $0.1 > $1.1 }
            return mirrors.first?.0
        }

        private func pull(pid: Int) async {
            lock.lock()
            let offset = offsets[pid] ?? 0
            lock.unlock()
            do {
                let result = try await GnoixGuestClient.shared.guestLogs(name: "guest-\(pid).log",
                                                                        offset: offset, limit: 200_000)
                let text = result["text"] as? String ?? ""
                let size = result["size"] as? Int ?? 0
                if !text.isEmpty {
                    let url = LogMirror.path(pid: pid)
                    if let handle = try? FileHandle(forWritingTo: url) {
                        handle.seekToEndOfFile()
                        handle.write(Data(text.utf8))
                        try? handle.close()
                    } else {
                        try? Data(text.utf8).write(to: url)
                    }
                }
                lock.lock()
                offsets[pid] = offset + Int(text.utf8.count)
                if result["eof"] as? Bool == false && text.isEmpty { /* nothing new yet */ }
                lock.unlock()
                _ = size
            } catch {
                stop(pid: pid)
            }
        }
    }

    // MARK: - guest log mirror cache
    //
    // A crashed guest takes its log file with it: the sidecar that served /guest/logs is gone and
    // the host cannot list the guest container. Remembering where that file lives (reported as "dir"
    // by the sidecar) lets us read it straight off disk after the process dies, which is exactly the
    // moment the log matters.
    private static let logDirCacheKey = "gnoix.guest.logDirCache"

    static func cacheLogDir(_ dir: String, fileName: String) {
        guard !dir.isEmpty, !fileName.isEmpty else { return }
        var cache = UserDefaults.standard.dictionary(forKey: logDirCacheKey) as? [String: String] ?? [:]
        cache[fileName] = dir
        if cache.count > 40 {
            cache = Dictionary(uniqueKeysWithValues: Array(cache).suffix(40))
        }
        UserDefaults.standard.set(cache, forKey: logDirCacheKey)
    }

    static func cachedLogDir(for fileName: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: logDirCacheKey) as? [String: String])?[fileName]
    }

    /// 没有缓存时（比如客态 2 秒内就崩了、还没来得及调 /guest/info）直接扫盘找日志文件。
    /// 宿主对 PluginKitPlugin 容器有读权限，所以客态死了日志依然在。
    static func discoverLogFiles() -> [(name: String, dir: String, modified: Date)] {
        let fm = FileManager.default
        var roots: [URL] = [sharedDocumentsURL.appendingPathComponent("GnoixRemoteControl", isDirectory: true)]
        if let pluginRoot = URL(string: "file:///var/mobile/Containers/Data/PluginKitPlugin/"),
           let dirs = try? fm.contentsOfDirectory(at: pluginRoot, includingPropertiesForKeys: nil) {
            for d in dirs {
                roots.append(d.appendingPathComponent("Documents/GnoixRemoteControl", isDirectory: true))
            }
        }
        var out: [(String, String, Date)] = []
        for root in roots {
            guard let files = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for f in files where f.pathExtension == "log" {
                let modified = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                out.append((f.lastPathComponent, root.path, modified))
            }
        }
        return out.sorted { $0.2 > $1.2 }
    }

    static func cachedLogNames() -> [String] {
        let cache = UserDefaults.standard.dictionary(forKey: logDirCacheKey) as? [String: String] ?? [:]
        return cache.keys.sorted()
    }

    public func guestLogs(name: String? = nil, offset: Int = 0, limit: Int = 20000,
                          list: Bool = false, match: String? = nil) async throws -> [String: Any] {
        var query = "offset=\(offset)&limit=\(limit)"
        if let match, !match.isEmpty {
            query += "&match=" + (match.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? match)
        }
        if let name, !name.isEmpty {
            query += "&name=" + (name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name)
        }
        if list { query += "&list=1" }

        do {
            let result = try await json("/guest/logs?" + query)
            if let dir = result["dir"] as? String, let name = result["name"] as? String {
                GnoixGuestClient.cacheLogDir(dir, fileName: name)
            }
            return result
        } catch {
            // Guest is gone (crash, user close, or iOS killed it) - fall back to the last known path.
            if list {
                let found = GnoixGuestClient.discoverLogFiles()
                return ["ok": true, "count": found.count, "offline": true,
                        "logs": found.map { ["name": $0.name, "dir": $0.dir,
                                             "modified": ISO8601DateFormatter().string(from: $0.modified)] },
                        "hint": "客态已不在运行，以下是磁盘上找到的日志文件（按修改时间倒序）"]
            }
            // 1) 宿主镜像最可靠：它一直活到客态死后
            if let pid = GnoixGuestClient.LogMirror.latestPid(),
               let mirrored = GnoixGuestClient.LogMirror.text(pid: pid), !mirrored.isEmpty {
                let data = Data(mirrored.utf8)
                let total = data.count
                let start = max(0, min(offset, total))
                let len = max(0, min(limit, total - start))
                var text = String(data: data.subdata(in: start..<(start + len)), encoding: .utf8) ?? ""
                if let match, !match.isEmpty {
                    text = text.components(separatedBy: "\n")
                        .filter { $0.range(of: match, options: .caseInsensitive) != nil }
                        .joined(separator: "\n")
                }
                if !text.isEmpty {
                    return ["ok": true, "name": "mirror-\(pid).log",
                            "dir": GnoixGuestClient.LogMirror.directory.path,
                            "size": total, "offset": start, "text": text,
                            "eof": start + len >= total,
                            "source": "host-mirror (pulled while the guest was alive)"]
                }
            }
            let discovered = GnoixGuestClient.discoverLogFiles()
            var fileName = name ?? ""
            var dir = fileName.isEmpty ? nil : GnoixGuestClient.cachedLogDir(for: fileName)
            if fileName.isEmpty || dir == nil {
                if !fileName.isEmpty, let hit = discovered.first(where: { $0.name == fileName }) {
                    dir = hit.dir
                } else if let newest = discovered.first {
                    fileName = newest.name
                    dir = newest.dir
                }
            }
            guard !fileName.isEmpty, let dir else { throw error }
            let url = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(fileName)
            guard let data = try? Data(contentsOf: url) else { throw error }
            let total = data.count
            let start = max(0, min(offset, total))
            let len = max(0, min(limit, total - start))
            var text = String(data: data.subdata(in: start..<(start + len)), encoding: .utf8) ?? ""
            if let match, !match.isEmpty {
                text = text.components(separatedBy: "\n")
                    .filter { $0.range(of: match, options: .caseInsensitive) != nil }
                    .joined(separator: "\n")
            }
            return ["ok": true, "name": fileName, "dir": dir, "size": total, "offset": start,
                    "text": text, "eof": start + len >= total,
                    "source": "host-fallback (guest already exited)"]
        }
    }

    public func inspect(index: Int) async throws -> [String: Any] {
        try await json("/guest/inspect?index=\(index)")
    }

    /// Returns the JPEG bytes; the MCP layer decides whether to hand back a path or an inline image.
    public func screenshot(maxWidth: Int = 600, quality: Int = 70) async throws -> Data {
        try await request("/guest/screenshot?maxWidth=\(maxWidth)&quality=\(quality)")
    }

    /// Saves a screenshot to the host's Documents so callers can pull it with a file manager
    /// (and so the MCP response stays small).
    public func saveScreenshot(maxWidth: Int = 600, quality: Int = 70) async throws -> URL {
        let data = try await screenshot(maxWidth: maxWidth, quality: quality)
        let dir = GnoixGuestClient.sharedDocumentsURL.appendingPathComponent("GnoixRemoteControl", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970)
        let target = dir.appendingPathComponent("guest-\(stamp).jpg")
        try data.write(to: target)
        return target
    }
}
