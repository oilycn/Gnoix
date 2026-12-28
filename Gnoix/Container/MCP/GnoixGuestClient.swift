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

    /// Guest sidecars bind `8850 + pid % 100`; see LCGuestSidecarPort() on the guest side.
    public static let basePort: UInt16 = 8850
    public static let portSpan: UInt16 = 100

    /// The guest the caller cares about. Tools set this from the window list; without it the first
    /// live sidecar wins (single-app case).
    public var pidHint: Int?

    private var portByPid: [Int: UInt16] = [:]
    private var pidByPort: [UInt16: Int] = [:]

    private func makeURL(port: UInt16, path: String) -> URL {
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = Int(port)
        let parts = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        comps.path = String(parts[0])
        if parts.count == 2 { comps.percentEncodedQuery = String(parts[1]) }
        return comps.url ?? URL(string: "http://127.0.0.1:\(GnoixGuestClient.basePort)/guest/info")!
    }

    private func candidatePorts() -> [UInt16] {
        var ports: [UInt16] = []
        if let hint = pidHint {
            let guess = GnoixGuestClient.basePort + UInt16(abs(hint) % Int(GnoixGuestClient.portSpan))
            ports.append(guess)
            if let cached = portByPid[hint], !ports.contains(cached) { ports.insert(cached, at: 0) }
        } else {
            ports.append(GnoixGuestClient.basePort)
        }
        for i in 0..<Int(GnoixGuestClient.portSpan) {
            let p = GnoixGuestClient.basePort + UInt16(i)
            if !ports.contains(p) { ports.append(p) }
        }
        return ports
    }

    private func send(port: UInt16, path: String, method: String,
                      body: [String: Any]?, timeout: TimeInterval) async throws -> Data {
        var req = URLRequest(url: makeURL(port: port, path: path))
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("Bearer " + GnoixGuestClient.ensureToken(), forHTTPHeaderField: "Authorization")
        if let body = body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { throw GnoixGuestError("guest sidecar rejected the token (401) - relaunch the app to refresh it") }
        if code >= 400 {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw GnoixGuestError("guest sidecar returned \(code): \(text.prefix(200))")
        }
        return data
    }

    /// Cheap "who are you" probe; nil means nothing is listening on that port.
    private func probePid(port: UInt16) async -> Int? {
        guard let data = try? await send(port: port, path: "/guest/info", method: "GET", body: nil, timeout: 1.2),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let pid = obj["pid"] as? Int else { return nil }
        pidByPort[port] = pid
        portByPid[pid] = port
        return pid
    }

    @discardableResult
    public func request(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Data {
        // Fast path: we already know this pid's port.
        if let hint = pidHint, let port = portByPid[hint], let data = try? await send(port: port, path: path, method: method, body: body, timeout: 20) {
            return data
        }
        var firstLive: UInt16?
        for port in candidatePorts() {
            guard let pid = await probePid(port: port) else { continue }
            if firstLive == nil { firstLive = port }
            if let hint = pidHint, pid != hint { continue }
            return try await send(port: port, path: path, method: method, body: body, timeout: 20)
        }
        if let port = firstLive {
            // Hint did not match anything (stale window list) - better to answer from the live guest.
            return try await send(port: port, path: path, method: method, body: body, timeout: 20)
        }
        throw GnoixGuestError("no guest sidecar is listening (is the app running in a multitask window?)")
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
    // MARK: - external agent bridge
    //
    // Two modes are supported side by side:
    //   * sidecar mode - no companion dylib: control goes through the in-process HTTP sidecar
    //   * agent mode   - a companion dylib (GnoixReplayAgent) dials 127.0.0.1:8960 and speaks NDJSON,
    //                    which adds recording/replay and does not depend on the sidecar port layout
    // The tool layer asks this bridge first and falls back to the sidecar when nobody is connected.
    public final class AgentBridge {
        public static let shared = AgentBridge()
        public static let port: UInt16 = 8960

        public final class Agent {
            let fd: Int32
            public var pid: Int = 0
            public var bundle: String = ""
            public var caps: [String] = []
            init(fd: Int32) { self.fd = fd }
        }

        private let lock = NSLock()
        private var agents: [Int: Agent] = [:]
        private var events: [Int: [[String: Any]]] = [:]      // pid -> 最近推送的事件
        private var snapshot: [Int: [String: Any]] = [:]      // pid -> 最近一次 status/stats 回复
        private var started = false
        public private(set) var lastError: String?

        public func agent(pid: Int) -> Agent? {
            lock.lock(); defer { lock.unlock() }
            return agents[pid]
        }

        public var connected: [(pid: Int, bundle: String, caps: [String])] {
            lock.lock(); defer { lock.unlock() }
            return agents.values.map { ($0.pid, $0.bundle, $0.caps) }.sorted { $0.0 < $1.0 }
        }

        public func start() {
            lock.lock()
            if started { lock.unlock(); return }
            started = true
            lock.unlock()
            DispatchQueue.global(qos: .utility).async {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                guard fd >= 0 else { return }
                var yes: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
                var addr = sockaddr_in()
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = Self.port.bigEndian
                addr.sin_addr.s_addr = inet_addr("127.0.0.1")
                let bound = withUnsafePointer(to: &addr) { ptr -> Int32 in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard bound == 0, Darwin.listen(fd, 8) == 0 else {
                    self.lastError = "bind/listen failed: errno \(errno)"
                    close(fd)
                    self.lock.lock(); self.started = false; self.lock.unlock()
                    return
                }
                while true {
                    let client = accept(fd, nil, nil)
                    if client < 0 { continue }
                    DispatchQueue.global(qos: .utility).async { self.serve(client) }
                }
            }
        }

        /// Reads NDJSON lines from one agent connection until it dies.
        private func serve(_ fd: Int32) {
            let agent = Agent(fd: fd)
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let n: Int = chunk.withUnsafeMutableBytes { raw in
                    Darwin.read(fd, raw.baseAddress, raw.count)
                }
                if n <= 0 { break }
                buffer.append(contentsOf: chunk[0..<n])
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[..<nl]
                    buffer = buffer[buffer.index(after: nl)...]
                    guard let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
                    if let kind = obj["event"] as? String, kind != "hello" {
                        // 除 hello 外的都是 agent 主动推上来的数据（录制步骤 / 日志 / 统计）
                        lock.lock()
                        var list = events[agent.pid] ?? []
                        list.append(obj)
                        if list.count > 500 { list.removeFirst(list.count - 500) }
                        events[agent.pid] = list
                        if kind == "status" || kind == "stats" { snapshot[agent.pid] = obj }
                        if kind == "params" {
                            // params_get 回的是 event:"params"，也要并进快照，否则 agent_params 读出来是空
                            var snap = snapshot[agent.pid] ?? [:]
                            snap["params"] = obj["params"] ?? [:]
                            snapshot[agent.pid] = snap
                        }
                        lock.unlock()
                        continue
                    }
                    if (obj["event"] as? String) == "hello" {
                        agent.pid = obj["pid"] as? Int ?? 0
                        agent.bundle = obj["bundle"] as? String ?? ""
                        agent.caps = obj["caps"] as? [String] ?? []
                        lock.lock()
                        if agent.pid > 0 { agents[agent.pid] = agent }
                        lock.unlock()
                    }
                }
            }
            close(fd)
            lock.lock()
            if agent.pid > 0, agents[agent.pid]?.fd == fd { agents.removeValue(forKey: agent.pid) }
            lock.unlock()
        }

        public func events(pid: Int, limit: Int) -> [[String: Any]] {
            lock.lock(); defer { lock.unlock() }
            let list = events[pid] ?? []
            return Array(list.suffix(max(1, limit)))
        }

        public func status(pid: Int) -> [String: Any]? {
            lock.lock(); defer { lock.unlock() }
            return snapshot[pid]
        }

        public func clearEvents(pid: Int) {
            lock.lock(); events.removeValue(forKey: pid); lock.unlock()
        }

        /// Fire-and-forget command; the agent answers asynchronously on the event stream.
        @discardableResult
        public func send(pid: Int, payload: [String: Any]) -> Bool {
            guard let agent = agent(pid: pid) else { return false }
            var line = payload
            if line["id"] == nil { line["id"] = Int(Date().timeIntervalSince1970 * 1000) % 100000 }
            guard let data = try? JSONSerialization.data(withJSONObject: line) else { return false }
            var out = data
            out.append(0x0A)
            let ok = out.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                return Darwin.write(agent.fd, base, raw.count) == raw.count
            }
            return ok
        }
    }

    // MARK: - crash dump receiver
    //
    // The guest pushes its log tail here the moment it is about to die (see LCGuestCrashDump in
    // GnoixGuestSidecar.m). One message per crash, no polling: without this the log dies with the
    // process, because the appex container is reclaimed immediately.
    public final class CrashReceiver {
        public static let shared = CrashReceiver()
        public static let port: UInt16 = 8950
        private var running = false
        public private(set) var state = "idle"
        public private(set) var received = 0

        public func start() {
            guard !running else { return }
            running = true
            DispatchQueue.global(qos: .utility).async {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                guard fd >= 0 else { return }
                var yes: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
                var addr = sockaddr_in()
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = Self.port.bigEndian
                addr.sin_addr.s_addr = inet_addr("127.0.0.1")
                let bound = withUnsafePointer(to: &addr) { ptr -> Int32 in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard bound == 0, Darwin.listen(fd, 4) == 0 else {
                    self.state = "bind failed: errno \(errno)"
                    close(fd)
                    self.running = false
                    return
                }
                self.state = "listening"
                while true {
                    let client = accept(fd, nil, nil)
                    if client < 0 { continue }
                    var data = Data()
                    var buf = [UInt8](repeating: 0, count: 8192)
                    while true {
                        // NB: pass a raw pointer to the element storage - `&buf` would hand read() the
                        // array header and scribble 8 KB over it.
                        let n: Int = buf.withUnsafeMutableBytes { raw in
                            Darwin.read(client, raw.baseAddress, raw.count)
                        }
                        if n <= 0 || data.count > 1_048_576 { break }
                        data.append(contentsOf: buf[0..<n])
                    }
                    close(client)
                    Self.persist(data)
                    self.received += 1
                    self.state = "listening (received \(self.received))"
                }
            }
        }

        static func persist(_ data: Data) {
            guard !data.isEmpty, let nl = data.firstIndex(of: 0x0A) else { return }
            let head = String(decoding: data[..<nl], as: UTF8.self)
            // Only accept our own protocol: stray HTTP probes also land on this port.
            guard head.hasPrefix("GNOIXDUMP ") else { return }
            var pid = 0
            var reason = "unknown"
            for part in head.split(separator: " ") {
                if part.hasPrefix("pid=") { pid = Int(part.dropFirst(4)) ?? 0 }
                if part.hasPrefix("reason=") { reason = String(part.dropFirst(7)) }
            }
            let body = String(decoding: data[data.index(after: nl)...], as: UTF8.self)
            let dir = GnoixGuestClient.sharedDocumentsURL.appendingPathComponent("GnoixRemoteControl", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("crashdump-\(pid)-\(Int(Date().timeIntervalSince1970)).log")
            try? ("reason: \(reason)\n" + body).write(to: url, atomically: true, encoding: .utf8)
        }

        /// Newest dump, if any.
        public static func latest() -> (path: String, text: String)? {
            let dir = GnoixGuestClient.sharedDocumentsURL.appendingPathComponent("GnoixRemoteControl", isDirectory: true)
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
            let dumps = files.filter { $0.lastPathComponent.hasPrefix("crashdump-") }
                .sorted { a, b in
                    let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return da > db
                }
            guard let newest = dumps.first, let text = try? String(contentsOf: newest, encoding: .utf8) else { return nil }
            return (newest.path, text)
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
                          list: Bool = false, match: String? = nil,
                          save: Bool = false) async throws -> [String: Any] {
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
            // 按需快照：调用方显式要才落盘，宿主侧不跑任何定时任务
            if save, let text = result["text"] as? String, !text.isEmpty {
                let dir = GnoixGuestClient.sharedDocumentsURL.appendingPathComponent("GnoixRemoteControl", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let name = (result["name"] as? String) ?? "guest.log"
                let url = dir.appendingPathComponent("snapshot-\(name)")
                if let handle = try? FileHandle(forWritingTo: url) {
                    handle.seekToEndOfFile(); handle.write(Data(text.utf8)); try? handle.close()
                } else {
                    try? Data(text.utf8).write(to: url)
                }
                var out = result
                out["snapshot"] = url.path
                return out
            }
            return result
        } catch {
            // Guest is gone (crash, user close, or iOS killed it) - fall back to the last known path.
            if list {
                let found = GnoixGuestClient.discoverLogFiles()
                return ["ok": true, "count": found.count, "offline": true,
                        "logs": found.map { ["name": $0.name, "dir": $0.dir,
                                             "modified": ISO8601DateFormatter().string(from: $0.modified)] },
                        "hint": "the guest is no longer running; log files found on disk (newest first)"]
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

    /// 录制：action = start / stop / status
    public func record(action: String) async throws -> [String: Any] {
        try await json("/guest/record?action=" + action)
    }

    /// 让 guest 立刻把日志尾部推过来（验证通道 / 手动归档都用它）
    public func dumpLog(reason: String = "manual") async throws -> [String: Any] {
        try await json("/guest/dump?reason=" + (reason.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? reason))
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
