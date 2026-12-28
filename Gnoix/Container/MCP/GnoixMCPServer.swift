import Foundation
import GnoixPluginKit
import UIKit
import Combine
import Security
import Darwin

/// POSIX fd 连接封装：NWListener 只绑主接口、utun(Tailscale)入站被拒，
/// 改用 BSD socket bind INADDR_ANY 覆盖全部接口（LocalSend 同款做法）。
final class MCPConn {
    let fd: Int32
    let clientIP: String
    private let lock = NSLock()
    private var closed = false
    init(fd: Int32, clientIP: String) { self.fd = fd; self.clientIP = clientIP }
    func send(_ data: Data, completion: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < data.count {
                    let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                    if n <= 0 { break }
                    sent += n
                }
            }
            completion()
        }
    }
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }
}

/// MCP 日志条目
public struct GnoixMCPAuditLog: Identifiable, Equatable {
    public let id = UUID()
    public let timestamp = Date()
    public let clientIP: String
    public let method: String
    public let toolName: String?
    public let summary: String
    public let isError: Bool
}

/// Gnoix MCP 2024-11-05 本地调试服务端
/// 允许宿主机或局域网内的 AI 编码智能体 (Cursor / Claude Desktop / Antigravity / Claude Code)
/// 直接通过标准 MCP 协议调试与管理沙盒应用及其 Dylib 插件。
/// Gnoix MCP 2024-11-05 本地调试服务端
/// 允许宿主机或局域网内的 AI 编码智能体 (Cursor / Claude Desktop / Antigravity / Claude Code)
/// 直接通过标准 MCP 协议调试与管理沙盒应用及其 Dylib 插件。
public final class GnoixMCPServer: ObservableObject {


/// 我们的 MCP 层版本：上游 marketing version + 本分支的远程控制能力版本。
/// 客户端 initialize 时就能看到，便于区分"装的是哪个包"。
public enum GnoixMCPVersion {
    public static let upstream = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    public static let layer = "1.9.3"
    public static var full: String { "\(upstream)+mcp\(layer)" }
}
    public static let shared = GnoixMCPServer()
    
    public static let defaultPort: UInt16 = 8765
    public static let mcpEnabledKey = "Gnoix_MCP_Server_Enabled"
    public static let mcpPortKey = "Gnoix_MCP_Server_Port"
    public static let mcpTokenKey = "Gnoix_MCP_Server_Token"
    
    /// 单个 HTTP 请求体的上限，超出即拒绝，避免内存被打满
    private static let maxRequestBytes = 8 * 1024 * 1024
    
    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var port: UInt16 = defaultPort
    @Published public private(set) var localIP: String = "127.0.0.1"
    /// 全部可达地址（LAN + Tailscale 等 utun），UI 可选端点展示/复制用哪一个；
    /// 监听本身逐地址全绑，选择只影响展示与复制的配置。
    @Published public private(set) var bindIPs: [String] = []
    /// 网卡原始枚举（诊断：utun 是否可见）
    @Published public private(set) var interfaceDump: [String] = []
    private static let selectedIPKey = "Gnoix_MCP_Selected_IP"

    public func selectIP(_ ip: String) {
        localIP = ip
        UserDefaults.standard.set(ip, forKey: Self.selectedIPKey)
    }

    public func refreshBindIPs() {
        interfaceDump = NetworkInterface.ipv4Entries().map { "\($0.name) \($0.address) up=\($0.isUp) run=\($0.isRunning)" }
        bindIPs = Self.allBindableIPv4()
        let saved = UserDefaults.standard.string(forKey: Self.selectedIPKey)
        if let saved, bindIPs.contains(saved) {
            localIP = saved
        } else {
            localIP = Self.getDeviceWiFiOrLocalIP()
        }
    }
    /// 供 UI 展示的访问令牌（实际鉴权读取加锁副本 authToken）
    @Published public private(set) var accessToken: String = ""
    @Published public private(set) var auditLogs: [GnoixMCPAuditLog] = []
    @Published public var errorMessage: String? = nil
    
    private var listenFD: Int32 = -1
    private let serverQueue = DispatchQueue(label: "cn.oily.gnoix.mcp.queue", qos: .userInitiated)
    
    /// 鉴权用令牌副本：跨队列读写需加锁，避免 String 缓冲区的并发访问
    private let tokenLock = NSLock()
    private var authToken: String = ""
    
    /// SSE 长连接会话集合 —— 只允许在 serverQueue 上读写，避免 Dictionary 并发访问崩溃
    private var sseConnections: [ObjectIdentifier: MCPConn] = [:]
    
    private init() {
        self.port = UInt16(UserDefaults.standard.integer(forKey: Self.mcpPortKey))
        if self.port == 0 {
            self.port = Self.defaultPort
        }
        self.localIP = Self.getDeviceWiFiOrLocalIP()
        let token = Self.loadOrCreateAccessToken()
        self.accessToken = token
        self.authToken = token
    }
    
    // MARK: - 访问令牌
    
    private func currentToken() -> String {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        return authToken
    }
    
    /// 重置令牌：已接入的客户端需要重新复制配置
    public func regenerateAccessToken() {
        let token = Self.randomToken()
        tokenLock.lock()
        authToken = token
        tokenLock.unlock()
        Self.keychainWrite(token)
        UserDefaults.standard.removeObject(forKey: Self.mcpTokenKey)
        accessToken = token
        recordLog(clientIP: "Local", method: "SYSTEM", toolName: nil, summary: "MCP 访问令牌已重置，请重新复制客户端配置", isError: false)
    }
    
    private static func loadOrCreateAccessToken() -> String {
        if let saved = keychainRead(), saved.count == 64 {
            return saved
        }

        // 迁移旧版本保存在 UserDefaults 的令牌（UserDefaults 是明文 plist，迁移后立即清除）
        if let legacy = UserDefaults.standard.string(forKey: mcpTokenKey), legacy.count == 64 {
            keychainWrite(legacy)
            UserDefaults.standard.removeObject(forKey: mcpTokenKey)
            return legacy
        }

        let generated = randomToken()
        keychainWrite(generated)
        UserDefaults.standard.removeObject(forKey: mcpTokenKey)
        return generated
    }

    // MARK: - Keychain 存取（第 1 批 hotd0g：统一走 SecureStore 私有组，AFU-ThisDeviceOnly）

    private static let keychainStoreKey = "gnoix_mcp_access_token_v1"

    private static func keychainRead() -> String? {
        if let token = SecureStore.value(for: keychainStoreKey), !token.isEmpty {
            return token
        }
        // 升级迁移：读取旧版直写 Keychain 条目（service=cn.oily.gnoix.mcp / account=mcp-access-token）
        if let legacy = loadLegacyKeychainToken() {
            if SecureStore.setVerified(legacy, for: keychainStoreKey),
               SecureStore.value(for: keychainStoreKey) == legacy {
                deleteLegacyKeychainToken()
                NSLog("[GnoixMCP] ✅ 旧 MCP 访问令牌已迁移至 SecureStore 私有组")
            } else {
                NSLog("[GnoixMCP] ⚠️ 旧 MCP 访问令牌迁移失败，保留旧条目回退读取")
            }
            return legacy
        }
        return nil
    }

    @discardableResult
    private static func keychainWrite(_ token: String) -> Bool {
        let ok = SecureStore.setVerified(token, for: keychainStoreKey)
        if ok {
            deleteLegacyKeychainToken()
            return true
        }
        NSLog("[GnoixMCP] ⚠️ MCP 访问令牌写入 SecureStore 失败")
        return false
    }

    private static func deleteLegacyKeychainToken() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "cn.oily.gnoix.mcp",
            kSecAttrAccount as String: "mcp-access-token"
        ]
        SecItemDelete(query as CFDictionary)
    }

    private static func loadLegacyKeychainToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "cn.oily.gnoix.mcp",
            kSecAttrAccount as String: "mcp-access-token",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecInteractionNotAllowed {
            NSLog("[GnoixMCP] ⚠️ Keychain 锁定，跳过旧令牌读取")
            return nil
        }
        guard status == errSecSuccess,
              let data = item as? Data,
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty else {
            return nil
        }
        return token
    }
    
    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
    
    /// 恒定时间比较，避免通过响应耗时逐字节试探令牌
    private static func secureEquals(_ lhs: String, _ rhs: String) -> Bool {
        let lhsBytes = Array(lhs.utf8)
        let rhsBytes = Array(rhs.utf8)
        guard lhsBytes.count == rhsBytes.count, !lhsBytes.isEmpty else { return false }
        var diff: UInt8 = 0
        for index in lhsBytes.indices { diff |= lhsBytes[index] ^ rhsBytes[index] }
        return diff == 0
    }
    
    // MARK: - 生命周期管理
    
    public func start() {
        guard !isRunning else { return }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            errorMessage = "创建 socket 失败 errno=\(errno)"
            return
        }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY.bigEndian
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 32) == 0 else {
            errorMessage = "监听 \(port) 失败 errno=\(errno)"
            NSLog("[GnoixMCP] ❌ bind/listen 失败 errno=%d", errno)
            close(fd)
            return
        }
        listenFD = fd
        isRunning = true
        refreshBindIPs()
        NSLog("[GnoixMCP] 🚀 MCP 服务已启动 0.0.0.0:%d 地址=%@", port, bindIPs.joined(separator: ","))
        recordLog(clientIP: "Local", method: "SYSTEM", toolName: nil, summary: "MCP 服务已在端口 \(port) 成功启动 (0.0.0.0)", isError: false)
        UserDefaults.standard.set(true, forKey: Self.mcpEnabledKey)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while let self = self, self.listenFD == fd {
                var peer = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let client = withUnsafeMutablePointer(to: &peer) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &len) }
                }
                guard client >= 0 else {
                    if self.listenFD != fd { break }
                    continue
                }
                var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var inAddr = peer.sin_addr
                inet_ntop(AF_INET, &inAddr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
                let conn = MCPConn(fd: client, clientIP: String(cString: ipBuf))
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.readHTTPRequest(from: conn)
                }
            }
        }
    }

    public func stop() {
        guard isRunning || listenFD >= 0 else { return }
        if listenFD >= 0 {
            shutdown(listenFD, SHUT_RDWR)
            close(listenFD)
            listenFD = -1
        }

        // SSE 集合只在 serverQueue 上操作，这里必须切到同一队列，避免并发读写 Dictionary
        serverQueue.async { [weak self] in
            guard let self = self else { return }
            for (_, conn) in self.sseConnections {
                conn.cancel()
            }
            self.sseConnections.removeAll()
        }
        
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.isRunning = false
            UserDefaults.standard.set(false, forKey: Self.mcpEnabledKey)
            self.recordLog(clientIP: "Local", method: "SYSTEM", toolName: nil, summary: "MCP 服务已手动停止", isError: false)
        }
    }
    
    public func setPort(_ newPort: UInt16) {
        guard newPort != port, newPort >= 1024 else { return }
        self.port = newPort
        UserDefaults.standard.set(Int(newPort), forKey: Self.mcpPortKey)
        if isRunning {
            stop()
            start()
        }
    }
    
    public func clearAuditLogs() {
        DispatchQueue.main.async { [weak self] in
            self?.auditLogs.removeAll()
        }
    }
    
    private func recordLog(clientIP: String, method: String, toolName: String?, summary: String, isError: Bool) {
        let item = GnoixMCPAuditLog(clientIP: clientIP, method: method, toolName: toolName, summary: summary, isError: isError)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.auditLogs.insert(item, at: 0)
            if self.auditLogs.count > 150 {
                self.auditLogs.removeLast()
            }
        }
    }
    
    // MARK: - 网络连接处理
    
    /// 累积读取直到补齐 HTTP 头与 Content-Length 声明的请求体，避免分片请求被截断
    private func readHTTPRequest(from connection: MCPConn) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            let n = recv(connection.fd, &chunk, chunk.count, 0)
            if n <= 0 {
                connection.cancel()
                return
            }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.count > Self.maxRequestBytes {
                sendHTTPResponse(connection, status: "413 Payload Too Large", contentType: "text/plain", body: "Request too large".data(using: .utf8) ?? Data())
                return
            }
            if let terminator = Self.headerTerminatorRange(in: buffer) {
                let headerData = buffer.subdata(in: 0..<terminator.lowerBound)
                let bodyStart = terminator.upperBound
                let contentLength = Self.contentLength(in: headerData)
                if buffer.count - bodyStart >= contentLength {
                    let bodyData = buffer.subdata(in: bodyStart..<(bodyStart + contentLength))
                    let headerText = String(data: headerData, encoding: .utf8)
                        ?? String(decoding: headerData, as: UTF8.self)
                    processRequest(headerText: headerText, bodyData: bodyData, connection: connection)
                    return
                }
            }
        }
    }


    /// 直接在原始字节中定位 \r\n\r\n：旧实现用重新编码后的字符串长度推算 body 偏移，非 UTF-8 请求会错位
    private static func headerTerminatorRange(in data: Data) -> Range<Int>? {
        guard data.count >= 4 else { return nil }
        return data.withUnsafeBytes { raw -> Range<Int>? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let limit = data.count - 4
            var index = 0
            while index <= limit {
                if base[index] == 0x0D,
                   base[index + 1] == 0x0A,
                   base[index + 2] == 0x0D,
                   base[index + 3] == 0x0A {
                    return index..<(index + 4)
                }
                index += 1
            }
            return nil
        }
    }
    
    private static func contentLength(in headerData: Data) -> Int {
        guard let headerText = String(data: headerData, encoding: .utf8) else { return 0 }
        for line in headerText.components(separatedBy: "\r\n") {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let key = String(line[line.startIndex..<separator]).trimmingCharacters(in: .whitespaces).lowercased()
            guard key == "content-length" else { continue }
            let value = String(line[line.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
            return max(0, Int(value) ?? 0)
        }
        return 0
    }
    
    /// 校验 Authorization: Bearer <token>；无法自定义请求头的客户端可用 ?token= 回退
    private func isAuthorized(headers: [String: String], fullPath: String) -> Bool {
        let expected = currentToken()
        guard !expected.isEmpty else { return false }
        
        if let raw = headers["authorization"] {
            let value = raw.trimmingCharacters(in: .whitespaces)
            if value.lowercased().hasPrefix("bearer ") {
                let provided = String(value.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                if Self.secureEquals(provided, expected) { return true }
            }
        }
        
        if let token = URLComponents(string: "gnoix://local\(fullPath)")?
            .queryItems?
            .first(where: { $0.name == "token" })?
            .value,
           Self.secureEquals(token, expected) {
            return true
        }
        
        return false
    }
    
    private func processRequest(headerText: String, bodyData: Data, connection: MCPConn) {
        let clientIP = connection.clientIP
        
        let lines = headerText.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else {
            connection.cancel()
            return
        }
        
        let tokens = firstLine.components(separatedBy: " ")
        guard tokens.count >= 2 else {
            connection.cancel()
            return
        }
        
        let method = tokens[0].uppercased()
        let fullPath = tokens[1]
        let path = fullPath.components(separatedBy: "?").first ?? fullPath
        
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let key = String(line[line.startIndex..<separator]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { headers[key] = value }
        }
        
        // CORS 预检无法携带 Authorization，必须在鉴权之前放行
        if method == "OPTIONS" {
            sendCORSResponse(connection)
            return
        }
        
        guard isAuthorized(headers: headers, fullPath: fullPath) else {
            recordLog(clientIP: clientIP, method: "AUTH", toolName: nil, summary: "拒绝未携带有效令牌的请求: \(method) \(path)", isError: true)
            sendUnauthorizedResponse(connection)
            return
        }
        
        // 路由分发
        if method == "GET" && (path == "/" || path == "/status") {
            handleStatusRequest(connection, clientIP: clientIP)
            return
        }
        
        if method == "GET" && path == "/config" {
            handleConfigExport(connection, clientIP: clientIP)
            return
        }
        
        if method == "GET" && path == "/ping" {
            sendHTTPResponse(connection, status: "200 OK", contentType: "application/json", body: "{\"pong\":true}".data(using: .utf8) ?? Data())
            return
        }
        
        if method == "GET" && path == "/sse" {
            handleSSERequest(connection, clientIP: clientIP)
            return
        }
        
        if method == "POST" && (path == "/mcp" || path == "/message" || path == "/") {
            handleJSONRPCRequest(bodyData: bodyData, connection: connection, clientIP: clientIP)
            return
        }
        
        // 404
        sendHTTPResponse(connection, status: "404 Not Found", contentType: "text/plain", body: "Not Found".data(using: .utf8) ?? Data())
    }
    
    // MARK: - HTTP 状态与配置导出
    
    private func handleStatusRequest(_ connection: MCPConn, clientIP: String) {
        Task { @MainActor in
            let apps = GnoixContainerManager.shared.installedApps
            let sharedTweaks = GnoixContainerManager.shared.getSharedTweaks()
            let status: [String: Any] = [
                "status": "online",
                "version": GnoixMCPVersion.full,
                "mcp_layer": GnoixMCPVersion.layer,
                "protocol": "mcp-2024-11-05",
                "installed_apps_count": apps.count,
                "shared_tweaks_count": sharedTweaks.count,
                "device_name": UIDevice.current.name,
                "system_version": UIDevice.current.systemVersion,
                "jit_enabled": LCMachOHelper.isJITEnabled()
            ]
            let jsonData = (try? JSONSerialization.data(withJSONObject: status, options: [.prettyPrinted])) ?? Data()
            self.sendHTTPResponse(connection, status: "200 OK", contentType: "application/json", body: jsonData)
        }
    }
    
    private func handleConfigExport(_ connection: MCPConn, clientIP: String) {
        Task { @MainActor in
            let config = self.generateClaudeAndCursorConfig()
            let jsonData = (try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted])) ?? Data()
            self.sendHTTPResponse(connection, status: "200 OK", contentType: "application/json", body: jsonData)
        }
    }
    
    public func generateClaudeAndCursorConfig() -> [String: Any] {
        let url = "http://\(localIP):\(port)/mcp"
        return [
            "mcpServers": [
                "gnoix-sandbox": [
                    "url": url,
                    "transport": "http",
                    "headers": [
                        "Authorization": "Bearer \(accessToken)"
                    ]
                ]
            ]
        ]
    }
    
    public func generateBridgeCLIConfig() -> String {
        let endpoint = "http://\(localIP):\(port)/mcp"
        return """
        {
          "mcpServers": {
            "gnoix-sandbox": {
              "command": "python3",
              "args": ["scripts/gnoix_mcp_bridge.py", "--endpoint", "\(endpoint)", "--token", "\(accessToken)"]
            }
          }
        }
        """
    }
    
    // MARK: - SSE 长连接流
    
    private func handleSSERequest(_ connection: MCPConn, clientIP: String) {
        let connId = ObjectIdentifier(connection)
        // 本方法始终运行在 serverQueue 上，可直接写入集合
        sseConnections[connId] = connection
        
        let headers = [
            "HTTP/1.1 200 OK",
            "Content-Type: text/event-stream",
            "Cache-Control: no-cache",
            "Connection: keep-alive",
            "Access-Control-Allow-Origin: *",
            "\r\n"
        ].joined(separator: "\r\n")
        
        connection.send(headers.data(using: .utf8) ?? Data()) {}
        
        // 发送 endpoint 引导事件告知客户端向 /message 发送 JSON-RPC POST
        let endpointMsg = "event: endpoint\r\ndata: /message\r\n\r\n"
        connection.send(endpointMsg.data(using: .utf8) ?? Data()) {}
        
        // 监听对端断开，及时把死连接从集合中移除，避免长期运行后连接表只增不减
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var byte: UInt8 = 0
            _ = recv(connection.fd, &byte, 1, 0)
            self?.serverQueue.async {
                self?.sseConnections.removeValue(forKey: connId)
            }
            connection.cancel()
        }
        
        recordLog(clientIP: clientIP, method: "SSE", toolName: nil, summary: "客户端建立 SSE 长连接", isError: false)
    }
    
    // MARK: - JSON-RPC 2.0 处理引擎
    
    private func handleJSONRPCRequest(bodyData: Data, connection: MCPConn, clientIP: String) {
        guard let json = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] else {
            sendJSONRPCError(connection, id: nil, code: -32700, message: "Parse error: Invalid JSON")
            return
        }
        
        let id = json["id"]
        let method = json["method"] as? String ?? ""
        let params = json["params"] as? [String: Any] ?? [:]
        
        Task { @MainActor in
            switch method {
            case "initialize":
                let result: [String: Any] = [
                    "protocolVersion": "2024-11-05",
                    "capabilities": [
                        "tools": [
                            "listChanged": false
                        ]
                    ],
                    "serverInfo": [
                        "name": "Gnoix Sandbox Tweak Debugger",
                        "version": GnoixMCPVersion.full
                    ]
                ]
                self.recordLog(clientIP: clientIP, method: "initialize", toolName: nil, summary: "AI 智能体初始化成功", isError: false)
                self.sendJSONRPCResult(connection, id: id, result: result)
                
            case "notifications/initialized":
                // 客户端通知，无需回复
                break
                
            case "ping":
                self.sendJSONRPCResult(connection, id: id, result: [:])
                
            case "tools/list":
                let tools = self.getAllToolDefinitions()
                self.sendJSONRPCResult(connection, id: id, result: ["tools": tools])
                
            case "tools/call":
                let toolName = params["name"] as? String ?? ""
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                await self.executeToolCall(connection: connection, id: id, toolName: toolName, arguments: arguments, clientIP: clientIP)
                
            default:
                self.sendJSONRPCError(connection, id: id, code: -32601, message: "Method not found: \(method)")
            }
        }
    }
    
    // MARK: - 13 项核心工具执行派发
    
    /// 清洗外部传入的文件名：阻断 `../` 路径穿越、隐藏文件与非法扩展名，确保只会落在临时目录内
    private static func sanitizeTweakFileName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "文件名不能为空"])
        }
        
        // 只取最后一段，彻底丢弃任何目录层级（含 `..`、绝对路径、反斜杠写法）
        let baseName = URL(fileURLWithPath: trimmed).lastPathComponent
        guard !baseName.isEmpty,
              baseName != ".",
              baseName != "..",
              !baseName.hasPrefix("."),
              !baseName.contains("/"),
              !baseName.contains("\\") else {
            throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "非法文件名: \(raw)"])
        }
        
        let ext = (baseName as NSString).pathExtension.lowercased()
        let allowedExtensions: Set<String> = ["dylib", "deb", "zip", "framework"]
        guard allowedExtensions.contains(ext) else {
            throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "不支持的插件类型 .\(ext)，仅允许 dylib/deb/zip/framework"])
        }
        
        // 二次确认解析后的写入点确实位于临时目录内
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL
        let target = tempRoot.appendingPathComponent(baseName).standardizedFileURL
        guard target.path.hasPrefix(tempRoot.path + "/") else {
            throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "非法写入路径"])
        }
        
        return baseName
    }
    
    @MainActor
    private func executeToolCall(connection: MCPConn, id: Any?, toolName: String, arguments: [String: Any], clientIP: String) async {
        let cm = GnoixContainerManager.shared
        
        do {
            let output: String
            switch toolName {
            case "list_sandbox_apps":
                let apps = cm.installedApps.map { app -> [String: Any] in
                    return [
                        "id": app.id,
                        "name": app.name,
                        "bundleId": app.bundleId,
                        "version": app.version,
                        "size": app.sizeString,
                        "isPinned": app.isPinned,
                        "launchMode": cm.launchMode(for: app).displayName,
                        "installedDate": ISO8601DateFormatter().string(from: app.installedDate),
                        "tweaksCount": app.tweaksCount,
                        "enabledTweaksCount": app.enabledTweaksCount
                    ]
                }
                let data = try JSONSerialization.data(withJSONObject: apps, options: [.prettyPrinted])
                output = String(data: data, encoding: .utf8) ?? "[]"
                
            case "get_app_info":
                guard let appId = arguments["app_id"] as? String,
                      let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId || $0.bundleId == appId }) else {
                    throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到应用 ID/名称: \(arguments["app_id"] ?? "")"])
                }
                let tweaks = cm.getTweaks(for: app).map { t -> [String: Any] in
                    return ["id": t.id, "name": t.name, "fileName": t.fileName, "size": t.fileSizeString, "isEnabled": t.isEnabled]
                }
                let sharedEnabled = cm.enabledSharedTweakFileNames(for: app)
                let sharedTweaks = cm.getSharedTweaks().map { t -> [String: Any] in
                    return ["id": t.id, "name": t.name, "fileName": t.fileName, "isEnabledForApp": sharedEnabled.contains(t.fileName)]
                }
                let executablePath = app.appURL.appendingPathComponent((app.appURL.deletingPathExtension().lastPathComponent)).path
                let isDylib = LCMachOHelper.isMachODylib(executablePath)
                let hasTweakLoader = LCMachOHelper.hasTweakLoaderLoadCommand(inExecutable: executablePath)
                let codeSigValid = LCMachOHelper.checkCodeSignature(executablePath)
                
                let info: [String: Any] = [
                    "id": app.id,
                    "name": app.name,
                    "bundleId": app.bundleId,
                    "version": app.version,
                    "folderName": app.folderName,
                    "dataUUID": app.dataUUID,
                    "appURL": app.appURL.path,
                    "size": app.sizeString,
                    "launchMode": cm.launchMode(for: app).displayName,
                    "isJITEnabled": app.isJITEnabled,
                    "machO": [
                        "isPatchedDylib": isDylib,
                        "hasTweakLoader": hasTweakLoader,
                        "codeSignatureValid": codeSigValid
                    ],
                    "localTweaks": tweaks,
                    "sharedTweaks": sharedTweaks
                ]
                let data = try JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted])
                output = String(data: data, encoding: .utf8) ?? "{}"
                
            case "list_tweaks":
                let targetAppId = arguments["app_id"] as? String
                var result: [String: Any] = [:]
                if let appId = targetAppId, let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) {
                    let localTweaks = cm.getTweaks(for: app).map { t -> [String: Any] in
                        return ["id": t.id, "name": t.name, "fileName": t.fileName, "size": t.fileSizeString, "isEnabled": t.isEnabled, "path": t.fileURL.path]
                    }
                    let enabledShared = cm.enabledSharedTweakFileNames(for: app)
                    let sharedTweaks = cm.getSharedTweaks().map { t -> [String: Any] in
                        return ["id": t.id, "name": t.name, "fileName": t.fileName, "size": t.fileSizeString, "isEnabledForApp": enabledShared.contains(t.fileName), "path": t.fileURL.path]
                    }
                    result["app_id"] = app.id
                    result["app_name"] = app.name
                    result["local_tweaks"] = localTweaks
                    result["shared_tweaks"] = sharedTweaks
                } else {
                    let globalShared = cm.getSharedTweaks().map { t -> [String: Any] in
                        return ["id": t.id, "name": t.name, "fileName": t.fileName, "size": t.fileSizeString, "path": t.fileURL.path]
                    }
                    result["global_shared_tweaks"] = globalShared
                    result["shared_tweaks_dir"] = cm.sharedTweaksDirectory.path
                }
                let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted])
                output = String(data: data, encoding: .utf8) ?? "{}"
                
            case "toggle_tweak":
                guard let appId = arguments["app_id"] as? String,
                      let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) else {
                    throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用不存在: \(arguments["app_id"] ?? "")"])
                }
                guard let tweakId = arguments["tweak_id"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 tweak_id 参数"])
                }
                let enabled = arguments["enabled"] as? Bool ?? true
                let isShared = arguments["is_shared"] as? Bool ?? false
                
                if isShared {
                    guard let tweak = cm.getSharedTweaks().first(where: { $0.id == tweakId || $0.name == tweakId || $0.fileName == tweakId }) else {
                        throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "公共插件不存在: \(tweakId)"])
                    }
                    cm.setSharedTweak(tweak, enabled: enabled, for: app)
                    output = "公共插件「\(tweak.name)」在应用「\(app.name)」中已设为: \(enabled ? "启用" : "停用")"
                } else {
                    guard let tweak = cm.getTweaks(for: app).first(where: { $0.id == tweakId || $0.name == tweakId || $0.fileName == tweakId }) else {
                        throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用插件不存在: \(tweakId)"])
                    }
                    try cm.toggleTweak(tweak, isEnabled: enabled, for: app)
                    output = "独立插件「\(tweak.name)」已成功设置为: \(enabled ? "启用 (.dylib)" : "停用 (.disabled)")"
                }
                
            case "delete_tweak":
                guard let tweakId = arguments["tweak_id"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 tweak_id 参数"])
                }
                let isShared = arguments["is_shared"] as? Bool ?? false
                
                if isShared {
                    guard let tweak = cm.getSharedTweaks().first(where: { $0.id == tweakId || $0.name == tweakId || $0.fileName == tweakId }) else {
                        throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "公共插件不存在: \(tweakId)"])
                    }
                    try cm.deleteSharedTweak(tweak)
                    output = "已成功删除公共插件: \(tweak.name)"
                } else {
                    guard let appId = arguments["app_id"] as? String,
                          let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) else {
                        throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "缺少 app_id 或未找到应用"])
                    }
                    guard let tweak = cm.getTweaks(for: app).first(where: { $0.id == tweakId || $0.name == tweakId || $0.fileName == tweakId }) else {
                        throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用插件不存在: \(tweakId)"])
                    }
                    try cm.deleteTweak(tweak, for: app)
                    output = "已成功从应用「\(app.name)」中删除插件: \(tweak.name)"
                }
                
            case "install_tweak":
                guard let rawFileName = arguments["file_name"] as? String,
                      let base64 = arguments["base64_content"] as? String,
                      let tweakData = Data(base64Encoded: base64) else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "无效的文件名或 base64 内容"])
                }
                let safeFileName = try Self.sanitizeTweakFileName(rawFileName)
                let isShared = arguments["is_shared"] as? Bool ?? false
                
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(safeFileName)
                try tweakData.write(to: tempURL)
                defer { try? FileManager.default.removeItem(at: tempURL) }
                
                if isShared {
                    let installed = try await cm.importSharedTweak(from: tempURL)
                    output = "已成功导入公共插件: \(installed.joined(separator: ", "))"
                } else {
                    guard let appId = arguments["app_id"] as? String,
                          let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) else {
                        throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "缺少 app_id 或未找到应用"])
                    }
                    let installed = try await cm.importTweak(from: tempURL, for: app)
                    output = "已成功为应用「\(app.name)」导入插件: \(installed.joined(separator: ", "))"
                }
                
            case "read_boot_log":
                let tailLines = arguments["tail_lines"] as? Int ?? 200
                let docDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
                let bootLogURL = docDir.appendingPathComponent("container_boot.log")
                if FileManager.default.fileExists(atPath: bootLogURL.path),
                   let content = try? String(contentsOf: bootLogURL, encoding: .utf8) {
                    let lines = content.components(separatedBy: "\n")
                    let tail = lines.suffix(tailLines).joined(separator: "\n")
                    output = tail
                } else {
                    output = "（暂无 container_boot.log 日志内容）"
                }
                
            case "read_crash_log":
                let report = SystemLogManager.shared.generateFullDiagnosticReport()
                let tailLines = arguments["limit"] as? Int ?? 300
                let lines = report.components(separatedBy: "\n")
                output = lines.suffix(tailLines).joined(separator: "\n")
                
            case "update_app_config":
                guard let appId = arguments["app_id"] as? String,
                      let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) else {
                    throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用不存在: \(arguments["app_id"] ?? "")"])
                }
                var logs: [String] = []
                if let modeStr = arguments["launch_mode"] as? String {
                    if let mode = ContainerAppLaunchMode(rawValue: modeStr) {
                        cm.setLaunchMode(mode, for: app)
                        logs.append("启动模式更新为: \(mode.displayName)")
                    }
                }
                if let pin = arguments["pin"] as? Bool {
                    if cm.isAppPinned(app) != pin {
                        cm.togglePinApp(app)
                        logs.append("置顶状态设置为: \(pin)")
                    }
                }
                output = logs.isEmpty ? "未指定变更项" : logs.joined(separator: "\n")
                
            case "inspect_macho":
                guard let targetPath = arguments["path"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 path 参数"])
                }
                let resolvedPath: String
                if targetPath.hasPrefix("/") {
                    resolvedPath = targetPath
                } else {
                    // 尝试匹配 app ID
                    if let app = cm.installedApps.first(where: { $0.id == targetPath || $0.name == targetPath }) {
                        resolvedPath = app.appURL.appendingPathComponent(app.appURL.deletingPathExtension().lastPathComponent).path
                    } else {
                        resolvedPath = cm.applicationsDirectory.appendingPathComponent(targetPath).path
                    }
                }
                
                let fm = FileManager.default
                guard fm.fileExists(atPath: resolvedPath) else {
                    throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "文件不存在: \(resolvedPath)"])
                }
                
                let isMachO = LCMachOHelper.isMachOFile(resolvedPath)
                let isDylib = LCMachOHelper.isMachODylib(resolvedPath)
                let isPatched = LCMachOHelper.isMachOProperlyPatchedDylib(resolvedPath)
                let codeSig = LCMachOHelper.checkCodeSignature(resolvedPath)
                let hasTweakLoader = LCMachOHelper.hasTweakLoaderLoadCommand(inExecutable: resolvedPath)
                let jbDeps = LCMachOHelper.unsupportedJailbreakDependencies(inBundle: resolvedPath)
                let attr = (try? fm.attributesOfItem(atPath: resolvedPath)) ?? [:]
                let fileSize = (attr[.size] as? Int64) ?? 0
                let sizeStr = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
                
                let res: [String: Any] = [
                    "path": resolvedPath,
                    "fileSize": sizeStr,
                    "isMachOFile": isMachO,
                    "isMachODylib": isDylib,
                    "isPatchedDylibForContainer": isPatched,
                    "codeSignatureValid": codeSig,
                    "hasTweakLoader": hasTweakLoader,
                    "jailbreakDependencies": jbDeps
                ]
                let data = try JSONSerialization.data(withJSONObject: res, options: [.prettyPrinted])
                output = String(data: data, encoding: .utf8) ?? "{}"
                
            case "resign_app_tweaks":
                guard let appId = arguments["app_id"] as? String,
                      let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) else {
                    throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用不存在: \(arguments["app_id"] ?? "")"])
                }
                cm.resignTweaksDirectory(cm.getTweaksDirectory(for: app), for: app)
                cm.invalidateSignatureTag(for: app)
                output = "应用「\(app.name)」的全部插件目录已完成重新签名与权限校准"
                
            case "launch_app":
                guard let appId = arguments["app_id"] as? String,
                      let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) else {
                    throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用不存在: \(arguments["app_id"] ?? "")"])
                }
                let mode = arguments["mode"] as? String ?? "follow_config"
                if mode == "jit" {
                    Task {
                        await GnoixContainerService.shared.launchAppWithInternalJIT(app)
                    }
                    output = "已触发应用「\(app.name)」JIT 模式启动"
                } else if mode == "multitask" {
                    GnoixContainerService.shared.launchAppInMultitask(app)
                    // Warm the guest-log cache right after launch: if the app dies before anyone calls
                    // a guest_* tool, /guest/logs still needs to know where its log file lives.
                    Task {
                        // 先把目标客态指到刚启动的这个窗口，否则 input_status/record_start 会报 no target guest
                        _ = GnoixMCPHostKit.shared.windows()
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        _ = try? await GnoixGuestClient.shared.info()
                    }
                    output = "已在多任务浮窗中启动应用「\(app.name)」"
                } else if mode == "classic" {
                    GnoixContainerService.shared.launchApp(app, withJIT: false, forceClassic: true)
                    output = "已通过经典全屏单开启动应用「\(app.name)」"
                } else {
                    GnoixContainerService.shared.launchApp(app)
                    output = "已按默认配置启动应用「\(app.name)」"
                }
                
            case "terminate_app":
                GnoixMultitaskManager.shared.terminateAllSessions()
                output = "已关闭全部多任务guest进程"
                
            // MARK: - guest实时控制（guest sidecar，127.0.0.1:8850）
            // 宿主只能看到自己的窗口层级，看不到guest里真正渲染的东西（UIKit / SwiftUI / WebKit / Flutter）。
            // 这些工具把“guest看到的、点得到的”暴露出来，配合截图与 OCR 就能无人值守地验证任意 IPA。
            case "install_replay_agent":
                output = jsonText(GnoixMCPHostKit.shared.installReplayAgent())

            case "player_ua":
                var patch: [String: Any]? = nil
                if arguments["enabled"] != nil || arguments["live_ua"] != nil
                    || arguments["vod_ua"] != nil || arguments["mode"] != nil {
                    var p: [String: Any] = [:]
                    if let v = arguments["enabled"] as? Bool { p["enabled"] = v }
                    if let v = arguments["live_ua"] as? String { p["live_ua"] = v }
                    if let v = arguments["vod_ua"] as? String { p["vod_ua"] = v }
                    if let v = arguments["mode"] as? String { p["mode"] = v }
                    patch = p
                }
                output = jsonText(GnoixMCPHostKit.shared.playerUA(patch))

            case "agent_params":
                output = jsonText(await GnoixMCPHostKit.shared.agentParams(arguments["params"] as? [String: Any]))

            case "agent_ui":
                output = jsonText(GnoixMCPHostKit.shared.agentUI(show: arguments["show"] as? Bool ?? true))

            case "agent_events":
                output = jsonText(GnoixMCPHostKit.shared.agentEvents(limit: arguments["limit"] as? Int ?? 50))

            case "agent_status":
                output = jsonText(await GnoixMCPHostKit.shared.agentStatus())

            case "agent_command":
                var extra = arguments
                extra.removeValue(forKey: "cmd")
                output = jsonText(GnoixMCPHostKit.shared.agentCommand(
                    cmd: arguments["cmd"] as? String ?? "status", args: extra))

            case "input_status":
                output = jsonText(GnoixMCPHostKit.shared.inputStatus())

            case "input_tap":
                output = jsonText(try await GnoixMCPHostKit.shared.inputTap(
                    x: arguments["x"] as? Double ?? 0, y: arguments["y"] as? Double ?? 0))

            case "input_text":
                output = jsonText(try await GnoixMCPHostKit.shared.inputText(arguments["text"] as? String ?? ""))

            case "input_swipe":
                output = jsonText(try await GnoixMCPHostKit.shared.inputSwipe(
                    fromX: arguments["from_x"] as? Double ?? 0, fromY: arguments["from_y"] as? Double ?? 0,
                    toX: arguments["to_x"] as? Double ?? 0, toY: arguments["to_y"] as? Double ?? 0,
                    ms: arguments["ms"] as? Int ?? 300))

            case "record_start":
                output = jsonText(try await GnoixMCPHostKit.shared.recordStart())

            case "record_stop":
                output = jsonText(try await GnoixMCPHostKit.shared.recordStop(saveAs: arguments["name"] as? String))

            case "script_list":
                output = jsonText(GnoixMCPHostKit.shared.scriptList())

            case "script_replay":
                output = jsonText(try await GnoixMCPHostKit.shared.scriptReplay(
                    name: arguments["name"] as? String ?? "",
                    speed: arguments["speed"] as? Double ?? 1.0))

            case "guest_dump":
                output = jsonText(try await GnoixMCPHostKit.shared.guestDump(
                    reason: arguments["reason"] as? String ?? "manual"))

            case "guest_wait":
                output = jsonText(await GnoixMCPHostKit.shared.guestWait(
                    mode: arguments["mode"] as? String ?? "text",
                    text: arguments["text"] as? String,
                    timeout: arguments["timeout"] as? Double ?? 10.0))

            case "guest_target":
                // 多开时同一时刻只有"最近启动"的窗口是默认目标；要指向别的客态就显式指定 pid
                if let pid = arguments["pid"] as? Int {
                    GnoixGuestClient.shared.pidHint = pid
                } else if let bid = arguments["bundle_id"] as? String,
                          let win = GnoixMCPHostKit.shared.windows().first(where: { ($0["bundleId"] as? String) == bid }) {
                    GnoixGuestClient.shared.pidHint = win["pid"] as? Int
                } else if let wid = arguments["id"] as? String,
                          let win = GnoixMCPHostKit.shared.windows().first(where: { ($0["id"] as? String) == wid }) {
                    GnoixGuestClient.shared.pidHint = win["pid"] as? Int
                }
                let info = try await GnoixGuestClient.shared.info()
                output = jsonText(["ok": true, "targetPid": info["pid"] ?? NSNull(),
                                   "bundleId": info["bundleId"] ?? NSNull(),
                                   "width": info["width"] ?? NSNull(),
                                   "height": info["height"] ?? NSNull()])

            case "guest_info":
                output = jsonText(try await GnoixGuestClient.shared.info())

            case "guest_tree":
                let tree = try await GnoixGuestClient.shared.tree()
                output = jsonText(tree)

            case "guest_activate":
                output = jsonText(try await GnoixGuestClient.shared.activate(guestSpec(from: arguments)))

            case "guest_tap":
                guard let x = arguments["x"] as? Double, let y = arguments["y"] as? Double else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 x / y"])
                }
                output = jsonText(try await GnoixGuestClient.shared.tap(x: x, y: y))

            case "guest_taps":
                let steps = (arguments["steps"] as? [[String: Any]]) ?? []
                guard !steps.isEmpty else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "steps 为空"])
                }
                let detect = arguments["detect_change"] as? Bool ?? true
                output = jsonText(try await GnoixGuestClient.shared.taps(steps: steps, detectChange: detect))

            case "guest_text":
                guard let text = arguments["text"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 text"])
                }
                let replace = arguments["replace"] as? Bool ?? false
                output = jsonText(try await GnoixGuestClient.shared.text(text, replace: replace))

            case "guest_screenshot":
                let maxWidth = arguments["max_width"] as? Int ?? 600
                let quality = arguments["quality"] as? Int ?? 70
                let url = try await GnoixGuestClient.shared.saveScreenshot(maxWidth: maxWidth, quality: quality)
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                output = "截图已保存: \(url.path)\n大小: \(size ?? 0) 字节, 宽度 \(maxWidth) px"

            case "guest_ocr":
                output = jsonText(try await GnoixGuestClient.shared.ocr())

            case "guest_ocr_history":
                let limit = arguments["limit"] as? Int ?? 20
                output = jsonText(try await GnoixGuestClient.shared.ocrHistory(limit: limit))

            case "guest_logs":
                output = jsonText(try await GnoixGuestClient.shared.guestLogs(
                    name: arguments["name"] as? String,
                    offset: arguments["offset"] as? Int ?? 0,
                    limit: arguments["limit"] as? Int ?? 20000,
                    list: arguments["list"] as? Bool ?? false,
                    match: arguments["match"] as? String,
                    save: arguments["save"] as? Bool ?? false))

            case "guest_inspect":
                let index = arguments["index"] as? Int ?? -1
                guard index >= 0 else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 index"])
                }
                output = jsonText(try await GnoixGuestClient.shared.inspect(index: index))

            // MARK: - 宿主侧能力（窗口 / 安装 / 截图 / 宿主 UI / 运维）
            case "container_isolation":
                // 多开隔离诊断：每个应用/数据容器的 LCContainerInfo 实际值
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                var rows: [[String: Any]] = []
                for app in cm.installedApps {
                    for profile in ContainerDataProfileManager.shared.listProfiles(for: app) {
                        let infoURL = docs.appendingPathComponent("Data/Application/\(profile.id)/LCContainerInfo.plist")
                        let info = (try? Data(contentsOf: infoURL)).flatMap {
                            (try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil)) as? [String: Any]
                        } ?? [:]
                        rows.append([
                            "app": app.name, "folderName": app.folderName, "bundleId": app.bundleId,
                            "profile": profile.name, "dataUUID": profile.id, "isActive": profile.isActive,
                            "keychainGroupId": info["keychainGroupId"] ?? NSNull(),
                            "isolateAppGroup": info["isolateAppGroup"] ?? NSNull(),
                            "spoofIdentifierForVendor": info["spoofIdentifierForVendor"] ?? NSNull(),
                            "spoofedIdentifierForVendor": info["spoofedIdentifierForVendor"] ?? NSNull()
                        ])
                    }
                }
                output = jsonText(rows)

            case "windows":
                output = jsonText(GnoixMCPHostKit.shared.windows())

            case "window_action":
                guard let winId = (arguments["id"] as? String) ?? (arguments["bundle_id"] as? String),
                      let action = arguments["action"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "需要 id（或 bundle_id）与 action"])
                }
                output = jsonText(try GnoixMCPHostKit.shared.windowAction(winId, action: action,
                                                                         value: arguments["value"] as? Double,
                                                                         text: arguments["text"] as? String,
                                                                         flag: arguments["flag"] as? Bool))

            case "app_detail":
                guard let appId = arguments["app_id"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 app_id"])
                }
                guard let app = GnoixMCPHostKit.shared.findApp(appId) else {
                    throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用不存在: \(appId)"])
                }
                output = jsonText(GnoixMCPHostKit.shared.appDetail(app))

            case "app_config":
                guard let appId = arguments["app_id"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 app_id"])
                }
                output = jsonText(try GnoixMCPHostKit.shared.updateAppConfig(appId, arguments: arguments))

            case "install_ipa":
                if let base64 = arguments["ipa_base64"] as? String, let data = Data(base64Encoded: base64) {
                    let name = arguments["file_name"] as? String ?? "upload.ipa"
                    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(name)
                    try? FileManager.default.removeItem(at: temp)
                    try data.write(to: temp)
                    output = jsonText(await GnoixMCPHostKit.shared.installIPA(fileURL: temp))
                    try? FileManager.default.removeItem(at: temp)
                } else if let path = arguments["ipa_path"] as? String {
                    output = jsonText(await GnoixMCPHostKit.shared.installIPA(fileURL: URL(fileURLWithPath: path)))
                } else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "需要 ipa_base64（+ file_name）或设备上的 ipa_path"])
                }

            case "install_from_url":
                guard let url = arguments["url"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 url"])
                }
                output = jsonText(GnoixMCPHostKit.shared.installFromURL(url))

            case "job_status":
                guard let jobId = arguments["job_id"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 job_id"])
                }
                output = jsonText(GnoixMCPHostKit.shared.job(jobId))

            case "uninstall_app":
                guard let appId = arguments["app_id"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 app_id"])
                }
                output = jsonText(try GnoixMCPHostKit.shared.uninstall(appId,
                                                                      keepData: arguments["keep_data"] as? Bool ?? false))

            case "screenshot":
                let shot = try GnoixMCPHostKit.shared.captureWindow(arguments["window_id"] as? String,
                                                                    maxWidth: CGFloat(arguments["max_width"] as? Int ?? 600))
                output = "截图已保存: \(shot.path)"

            case "ui_tree":
                output = jsonText(GnoixMCPHostKit.shared.uiTree())

            case "ui_activate":
                output = jsonText(GnoixMCPHostKit.shared.uiActivate(guestSpec(from: arguments)))

            case "ui_tap":
                guard let x = arguments["x"] as? Double, let y = arguments["y"] as? Double else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 x / y"])
                }
                output = jsonText(GnoixMCPHostKit.shared.uiTap(x: x, y: y))

            case "ui_text":
                guard let text = arguments["text"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 text"])
                }
                output = jsonText(GnoixMCPHostKit.shared.uiText(text, replace: arguments["replace"] as? Bool ?? false))

            case "ui_taps":
                let steps = (arguments["steps"] as? [[String: Any]]) ?? []
                guard !steps.isEmpty else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "steps 为空"])
                }
                var results: [[String: Any]] = []
                for step in steps {
                    var item: [String: Any]
                    if let x = step["x"] as? Double, let y = step["y"] as? Double {
                        item = GnoixMCPHostKit.shared.uiTap(x: x, y: y)
                    } else {
                        item = GnoixMCPHostKit.shared.uiActivate(step)
                    }
                    results.append(item)
                    let delay = step["delayMs"] as? Int ?? 400
                    if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000) }
                }
                output = jsonText(["count": results.count, "steps": results])

            case "log_push":
                guard let message = arguments["message"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 message"])
                }
                SystemLogManager.shared.log(message, level: .info, tag: arguments["tag"] as? String ?? "MCP")
                output = "已写入宿主日志: \(message)"

            case "keepalive":
                guard let winId = (arguments["id"] as? String) ?? (arguments["bundle_id"] as? String) else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "需要 id（或 bundle_id）"])
                }
                output = jsonText(try GnoixMCPHostKit.shared.setKeepAlive(winId,
                                                                          enabled: arguments["enabled"] as? Bool ?? true))

            case "crash_report":
                output = jsonText(GnoixMCPHostKit.shared.crashReport(
                    kind: arguments["kind"] as? String ?? "all",
                    limit: arguments["limit"] as? Int ?? 200))

            case "logs":
                output = GnoixMCPHostKit.shared.logText(limit: arguments["limit"] as? Int ?? 200)

            case "tweak_sign":
                guard let appId = arguments["app_id"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 app_id"])
                }
                output = jsonText(try GnoixMCPHostKit.shared.signTweaks(appId))

            default:
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "未实现的调试工具: \(toolName)"])
            }
            
            recordLog(clientIP: clientIP, method: "tools/call", toolName: toolName, summary: "调用成功: \(toolName)", isError: false)
            let resultPayload: [String: Any] = [
                "content": [
                    [
                        "type": "text",
                        "text": output
                    ]
                ],
                "isError": false
            ]
            sendJSONRPCResult(connection, id: id, result: resultPayload)
            
        } catch {
            let errorMsg = error.localizedDescription
            recordLog(clientIP: clientIP, method: "tools/call", toolName: toolName, summary: "调用失败: \(errorMsg)", isError: true)
            let resultPayload: [String: Any] = [
                "content": [
                    [
                        "type": "text",
                        "text": "执行错误: \(errorMsg)"
                    ]
                ],
                "isError": true
            ]
            sendJSONRPCResult(connection, id: id, result: resultPayload)
        }
    }
    
    // MARK: - 工具元数据列表 (JSON Schema 规范)
    
    private func getAllToolDefinitions() -> [[String: Any]] {
        return [
            [
                "name": "list_sandbox_apps",
                "description": "列出沙盒容器中安装的所有应用信息（包含包名、版本、大小、启动方式、插件数量等）。",
                "inputSchema": [
                    "type": "object",
                    "properties": [:]
                ]
            ],
            [
                "name": "get_app_info",
                "description": "获取指定沙盒应用的完整详情，包括文件物理路径、Mach-O 架构与补丁状态、签名有效性、已安装独立插件和启用的公共插件。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app_id": [
                            "type": "string",
                            "description": "应用 ID 或 Bundle ID 或名称"
                        ]
                    ],
                    "required": ["app_id"]
                ]
            ],
            [
                "name": "list_tweaks",
                "description": "列出指定应用的所有沙盒插件，或者查看公共沙盒插件库中存放的 Dylib。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app_id": [
                            "type": "string",
                            "description": "可选。如果不传则列出公共沙盒插件库；传入则同时返回该应用的独立沙盒插件与勾选的公共沙盒插件。"
                        ]
                    ]
                ]
            ],
            [
                "name": "toggle_tweak",
                "description": "一键启用或停用沙盒应用的某个插件（瞬间完成重命名 .dylib <-> .disabled，解决插件冲突与闪退自愈）。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app_id": [
                            "type": "string",
                            "description": "目标应用 ID"
                        ],
                        "tweak_id": [
                            "type": "string",
                            "description": "插件文件名或插件名称"
                        ],
                        "enabled": [
                            "type": "boolean",
                            "description": "true 为启用，false 为禁用"
                        ],
                        "is_shared": [
                            "type": "boolean",
                            "description": "是否为公共插件 (默认 false)"
                        ]
                    ],
                    "required": ["app_id", "tweak_id", "enabled"]
                ]
            ],
            [
                "name": "delete_tweak",
                "description": "从应用或公共沙盒插件库中彻底删除指定沙盒插件文件。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "tweak_id": [
                            "type": "string",
                            "description": "插件文件名或插件名称"
                        ],
                        "app_id": [
                            "type": "string",
                            "description": "目标应用 ID (如果是公共插件则无需传)"
                        ],
                        "is_shared": [
                            "type": "boolean",
                            "description": "是否删除公共插件"
                        ]
                    ],
                    "required": ["tweak_id"]
                ]
            ],
            [
                "name": "install_tweak",
                "description": "向指定沙盒应用或公共沙盒插件库中写入并安装新的 Dylib 文件（通过 Base64 编码传递）。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "file_name": [
                            "type": "string",
                            "description": "插件文件名（如 MyTweak.dylib）"
                        ],
                        "base64_content": [
                            "type": "string",
                            "description": "插件二进制文件的 Base64 字符串"
                        ],
                        "app_id": [
                            "type": "string",
                            "description": "目标应用 ID (如果是公共插件则无需传)"
                        ],
                        "is_shared": [
                            "type": "boolean",
                            "description": "是否安装为公共插件"
                        ]
                    ],
                    "required": ["file_name", "base64_content"]
                ]
            ],
            [
                "name": "read_boot_log",
                "description": "读取沙盒容器黑匣子启动与加载日志 (container_boot.log)，分析guest进程与动态库注入过程。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "tail_lines": [
                            "type": "integer",
                            "description": "读取末尾行数，默认 200 行"
                        ]
                    ]
                ]
            ],
            [
                "name": "read_crash_log",
                "description": "获取系统崩溃诊断报告与异常堆栈追踪信息，排查插件引起的 SIGSEGV / EXC_BAD_ACCESS 等问题。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "limit": [
                            "type": "integer",
                            "description": "读取末尾日志行数，默认 300 行"
                        ]
                    ]
                ]
            ],
            [
                "name": "update_app_config",
                "description": "修改沙盒应用的运行配置（包括启动模式 followGlobal/classic/multitask、置顶状态等）。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app_id": [
                            "type": "string",
                            "description": "应用 ID"
                        ],
                        "launch_mode": [
                            "type": "string",
                            "enum": ["followGlobal", "classic", "multitask"],
                            "description": "启动模式"
                        ],
                        "pin": [
                            "type": "boolean",
                            "description": "是否置顶应用"
                        ]
                    ],
                    "required": ["app_id"]
                ]
            ],
            [
                "name": "inspect_macho",
                "description": "深度解析主执行文件或 Dylib 插件的 Mach-O 结构（检测 MH_DYLIB、__PAGEZERO、LC_LOAD_DYLIB、TweakLoader 状态、越狱残留库等）。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": [
                            "type": "string",
                            "description": "应用 ID、或者 Mach-O/Dylib 的绝对路径或相对路径"
                        ]
                    ],
                    "required": ["path"]
                ]
            ],
            [
                "name": "resign_app_tweaks",
                "description": "对指定应用的所有插件文件进行 ad-hoc / 证书重签名与权限 0755 修复，避免 dlopen 报错 errno=1。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app_id": [
                            "type": "string",
                            "description": "目标应用 ID"
                        ]
                    ],
                    "required": ["app_id"]
                ]
            ],
            [
                "name": "launch_app",
                "description": "在设备端启动指定的沙盒应用，支持指定 JIT 极速模式、经典单开或多任务浮窗模式。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app_id": [
                            "type": "string",
                            "description": "目标应用 ID"
                        ],
                        "mode": [
                            "type": "string",
                            "enum": ["follow_config", "classic", "multitask", "jit"],
                            "description": "启动方式，默认 follow_config"
                        ]
                    ],
                    "required": ["app_id"]
                ]
            ],
            [
                "name": "terminate_app",
                "description": "终止当前正在运行的多任务沙盒guest进程，释放内存与窗口。",
                "inputSchema": [
                    "type": "object",
                    "properties": [:]
                ]
            ],
            [
                "name": "install_replay_agent",
                "description": "把随包附带的 GnoixReplayAgent.dylib 复制到共享插件目录（Documents/SharedTweaks），之后用 toggle_tweak 给目标 App 打开即可获得 agent 模式（真触摸/滑动/录制回放）。",
                "inputSchema": [ "type": "object", "properties": [:] as [String: Any] ]
            ],
            [
                "name": "player_ua",
                "description": "读写播放器 User-Agent（直播/点播分开）：enabled / live_ua / vod_ua / mode(auto|live|vod)。不传参数即读取；改动后重新打开播放页生效。",
                "inputSchema": [ "type": "object", "properties": [
                    "enabled": ["type": "boolean"],
                    "live_ua": ["type": "string", "description": "直播播放用的 UA"],
                    "vod_ua": ["type": "string", "description": "点播播放用的 UA"],
                    "mode": ["type": "string", "enum": ["auto", "live", "vod"]]
                ] ]
            ],
            [
                "name": "agent_params",
                "description": "读/写 dylib 的录制参数：speed(倍速) / loop(重复次数) / stepDelayMs(每步间隔) / matchBy(point|label) / onError(continue|abort) / showOverlay / ripple。不传 params 就是读，传了就是写。",
                "inputSchema": [ "type": "object", "properties": [
                    "params": ["type": "object", "description": "要写入的参数子集，省略则只读"]
                ] ]
            ],
            [
                "name": "agent_ui",
                "description": "显隐 dylib 的录制悬浮窗（REC 按钮 / 步骤计数 / 点击涟漪），方便人工边看边录。",
                "inputSchema": [ "type": "object", "properties": [
                    "show": ["type": "boolean", "description": "默认 true"]
                ] ]
            ],
            [
                "name": "agent_events",
                "description": "读配套 dylib 主动推上来的数据：录制步骤、它内部的事件/日志、统计快照。需要 dylib 模式。",
                "inputSchema": [ "type": "object", "properties": [
                    "limit": ["type": "integer", "description": "最多返回多少条，默认 50"]
                ] ]
            ],
            [
                "name": "agent_status",
                "description": "向 dylib 要一份状态/统计快照（录制开关、已发送事件数、命中规则数等），返回它推回来的最新一份。",
                "inputSchema": [ "type": "object", "properties": [:] as [String: Any] ]
            ],
            [
                "name": "agent_command",
                "description": "透传命令给 dylib，用于控制它：tap/swipe/text/key/record_start/record_stop，或它自己实现的数据接口（如 rules_get / rules_set / stats）。参数直接放进 arguments，cmd 为命令名。",
                "inputSchema": [ "type": "object", "properties": [
                    "cmd": ["type": "string", "description": "命令名，例如 tap / record_start / rules_get"],
                    "x": ["type": "number"], "y": ["type": "number"],
                    "text": ["type": "string"]
                ], "required": ["cmd"] as [Any] ]
            ],
            [
                "name": "input_status",
                "description": "当前目标 guest 走哪条控制通道：mode=agent（装了配套 dylib，支持录制回放/滑动）或 sidecar（没装也能 tap/text/tree/screenshot/ocr）。含 capabilities 与已连入的 agent 列表。",
                "inputSchema": [ "type": "object", "properties": [:] as [String: Any] ]
            ],
            [
                "name": "input_tap",
                "description": "点一下：优先走配套 dylib（真实 UIEvent），没有则回退 sidecar 的离散点击。参数为客态坐标。",
                "inputSchema": [ "type": "object", "properties": [
                    "x": ["type": "number"], "y": ["type": "number"]
                ], "required": ["x", "y"] as [Any] ]
            ],
            [
                "name": "input_text",
                "description": "向当前焦点输入文本；同样优先 dylib、回退 sidecar。",
                "inputSchema": [ "type": "object", "properties": [
                    "text": ["type": "string"]
                ], "required": ["text"] as [Any] ]
            ],
            [
                "name": "input_swipe",
                "description": "滑动/拖拽（仅 dylib 模式；sidecar 只有离散点击，会明确报错）。",
                "inputSchema": [ "type": "object", "properties": [
                    "from_x": ["type": "number"], "from_y": ["type": "number"],
                    "to_x": ["type": "number"], "to_y": ["type": "number"],
                    "ms": ["type": "integer", "description": "滑动时长，默认 300"]
                ], "required": ["from_x", "from_y", "to_x", "to_y"] as [Any] ]
            ],
            [
                "name": "record_start",
                "description": "开始录制用户操作（真实 UIEvent：坐标 + 命中控件标签 + 时间轴）。dylib 模式或 sidecar 模式都支持。",
                "inputSchema": [ "type": "object", "properties": [:] as [String: Any] ]
            ],
            [
                "name": "record_stop",
                "description": "停止录制并把脚本存到宿主 Documents/GnoixRemoteControl/scripts/<name>.json，返回步骤数。",
                "inputSchema": [ "type": "object", "properties": [
                    "name": ["type": "string", "description": "脚本名，省略则用时间戳"]
                ] ]
            ],
            [
                "name": "script_list",
                "description": "列出已保存的录制脚本（名称/步骤数/修改时间）。",
                "inputSchema": [ "type": "object", "properties": [:] as [String: Any] ]
            ],
            [
                "name": "script_replay",
                "description": "回放脚本：按原时间轴（可 speed 加速）逐步执行，tap/text 自动选择 agent 或 sidecar。",
                "inputSchema": [ "type": "object", "properties": [
                    "name": ["type": "string", "description": "script_list 里的文件名"],
                    "speed": ["type": "number", "description": "倍速，默认 1.0"]
                ], "required": ["name"] as [Any] ]
            ],
            [
                "name": "guest_dump",
                "description": "让 guest 立刻把日志尾部（最多 32KB）推给宿主并落盘 crashdump-<pid>-<ts>.log。适合崩溃前手动归档，也用来验证 8950 上报通道是否通畅。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "reason": ["type": "string", "description": "标记来源，默认 manual"]
                    ]
                ]
            ],
            [
                "name": "guest_wait",
                "description": "等界面出现预期结果，替代盲目 sleep：mode=text 等控件树出现文字，mode=ocr 等 OCR 出文字，mode=change 等界面发生变化。每 500ms 采一次，超时返回 ok:false。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "mode": ["type": "string", "enum": ["text", "ocr", "change"], "description": "默认 text"],
                        "text": ["type": "string", "description": "要等的文字（change 模式可省略）"],
                        "timeout": ["type": "number", "description": "秒，默认 10，最大 120"]
                    ],
                    "required": ["mode"]
                ]
            ],
            [
                "name": "guest_target",
                "description": "指定后续 guest_* 调用作用于哪个 guest：pid / bundle_id / 窗口 id 三选一。多开时必用——每个 guest sidecar 按 pid 派生端口，宿主据此定向。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "pid": ["type": "integer", "description": "客态进程 pid（windows 里能看到）"],
                        "bundle_id": ["type": "string", "description": "用 bundleId 指定"],
                        "id": ["type": "string", "description": "用 windows 返回的窗口 id 指定"]
                    ]
                ]
            ],
            [
                "name": "guest_info",
                "description": "guest应用自身信息：bundleId、pid、视口宽高，以及截图诊断（captureBlank / sceneState / webViews）。",
                "inputSchema": ["type": "object", "properties": [:]]
            ],
            [
                "name": "guest_tree",
                "description": "读取guest应用真实的控件树（class / text / frame / index / 可激活标记），index 可直接用于 guest_activate。",
                "inputSchema": ["type": "object", "properties": [:]]
            ],
            [
                "name": "guest_activate",
                "description": "激活guest里的一个元素：可用 index，或 label / identifier / text 模糊匹配，或 x+y 坐标。优先走控件自身的 sendActions / accessibilityActivate，不必猜坐标。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "index": ["type": "integer", "description": "guest_tree 返回的下标"],
                        "label": ["type": "string", "description": "控件文字/标签"],
                        "identifier": ["type": "string", "description": "accessibilityIdentifier"],
                        "text": ["type": "string", "description": "文字模糊匹配（含 OCR 兜底）"],
                        "x": ["type": "number"],
                        "y": ["type": "number"]
                    ]
                ]
            ],
            [
                "name": "guest_tap",
                "description": "在guest视口坐标点一下（点完建议配 guest_screenshot / guest_ocr 验证）。",
                "inputSchema": [
                    "type": "object",
                    "properties": ["x": ["type": "number"], "y": ["type": "number"]],
                    "required": ["x", "y"]
                ]
            ],
            [
                "name": "guest_taps",
                "description": "按顺序执行多步点击/激活，并在每步之间给出画面变化比例（changed / diff），用于无人值守验证流程。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "steps": ["type": "array", "items": ["type": "object"],
                                  "description": "每步同 guest_activate 的字段，可加 delayMs"],
                        "detect_change": ["type": "boolean", "description": "是否比对每步画面变化，默认 true"]
                    ],
                    "required": ["steps"]
                ]
            ],
            [
                "name": "guest_text",
                "description": "向guest当前焦点输入框输入文字；replace=true 时覆盖原有内容。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string"],
                        "replace": ["type": "boolean", "description": "覆盖而不是追加，默认 false"]
                    ],
                    "required": ["text"]
                ]
            ],
            [
                "name": "guest_screenshot",
                "description": "截取guest应用画面（含 WebKit 真实渲染），保存到宿主 Documents/GnoixRemoteControl/ 并返回路径与大小。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "max_width": ["type": "integer", "description": "输出像素宽度，默认 600"],
                        "quality": ["type": "integer", "description": "JPEG 质量 1-100，默认 70"]
                    ]
                ]
            ],
            [
                "name": "guest_ocr",
                "description": "对guest画面做 Vision OCR（中文+英文），返回文字、置信度与视口坐标，并按屏幕指纹缓存。",
                "inputSchema": ["type": "object", "properties": [:]]
            ],
            [
                "name": "guest_ocr_history",
                "description": "查看历史 OCR 记录（每屏一条，含 digest 与识别结果），便于回放某一页读到了什么。",
                "inputSchema": [
                    "type": "object",
                    "properties": ["limit": ["type": "integer", "description": "返回最近多少条，默认 20"]]
                ]
            ],
            [
                "name": "guest_logs",
                "description": "读guest自己的日志（stdout/stderr）：不传 name 读当前进程，list=true 列出文件，offset/limit 分页。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "name": ["type": "string", "description": "guest-<pid>.log；留空=当前进程"],
                        "offset": ["type": "integer", "description": "字节偏移，默认 0"],
                        "limit": ["type": "integer", "description": "最多读多少字节，默认 20000"],
                        "list": ["type": "boolean", "description": "只列文件不读内容"],
                        "match": ["type": "string", "description": "只保留包含该关键字的行（大小写不敏感，用来抓某个插件的输出）"],
                        "save": ["type": "boolean", "description": "true 时把这次读到的内容再存一份到宿主 Documents/GnoixRemoteControl/snapshot-<name>，guest死后仍可查（不定时、只在调用时执行）"]
                    ]
                ]
            ],
            [
                "name": "guest_inspect",
                "description": "深度查看某个元素（按 guest_tree 的 index）的视图结构，用来判断文字是控件还是画上去的。",
                "inputSchema": [
                    "type": "object",
                    "properties": ["index": ["type": "integer"]],
                    "required": ["index"]
                ]
            ],
            [
                "name": "container_isolation",
                "description": "多开隔离诊断：列出每个应用每个数据容器的 dataUUID、keychainGroupId、isolateAppGroup、spoofIdentifierForVendor 实际落盘值。",
                "inputSchema": ["type": "object", "properties": [:]]
            ],
            [
                "name": "windows",
                "description": "列出当前多任务窗口：会话 id、bundleId、pid、是否运行/最小化/最大化/画中画、缩放比、后台保活、frame。",
                "inputSchema": ["type": "object", "properties": [:]]
            ],
            [
                "name": "window_action",
                "description": "窗口/会话操作。显式版（幂等，适合脚本）：setMaximized / setMinimized / setPiP / focus / restore；toggle 版（同用户点按钮）：maximize / minimize / pip / rotate / keepalive；其余：scale / restart / url / nativeWindow / nativeAttach / savePreference / memoryWarning / statusBar / close / closeAll。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "id": ["type": "string", "description": "windows 返回的会话 id，或 bundleId / 应用名"],
                        "action": ["type": "string", "enum": [
                            "scale",
                            "setMaximized", "setMinimized", "setPiP", "focus", "restore",
                            "maximize", "minimize", "pip", "rotate", "keepalive",
                            "restart", "url", "nativeWindow", "nativeAttach",
                            "savePreference", "memoryWarning", "statusBar", "close", "closeAll"
                        ]],
                        "value": ["type": "number", "description": "scale 时的缩放比（0.3-1）"],
                        "flag": ["type": "boolean", "description": "setMaximized / setMinimized / setPiP / keepalive / statusBar 的目标状态"],
                        "text": ["type": "string", "description": "action=url 时要转给guest的完整 URL"]
                    ],
                    "required": ["id", "action"]
                ]
            ],
            [
                "name": "app_detail",
                "description": "单个应用详情：路径、dataUUID、大小、安装时间、启动模式、置顶、JIT、插件目录，以及本应用 / 公共插件清单。",
                "inputSchema": ["type": "object", "properties": ["app_id": ["type": "string"]], "required": ["app_id"]]
            ],
            [
                "name": "app_config",
                "description": "写应用配置并落盘：launch_mode（followGlobal/multitask/multitaskFullscreen/classic）、pin、jit。返回改动项与被忽略的字段。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app_id": ["type": "string"],
                        "launch_mode": ["type": "string", "enum": ["followGlobal", "multitask", "multitaskFullscreen", "classic"]],
                        "pin": ["type": "boolean"],
                        "jit": ["type": "boolean"]
                    ],
                    "required": ["app_id"]
                ]
            ],
            [
                "name": "install_ipa",
                "description": "安装 IPA：传 ipa_base64（配 file_name）或设备上的 ipa_path，走容器原生导入与签名流程。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "ipa_base64": ["type": "string"],
                        "file_name": ["type": "string"],
                        "ipa_path": ["type": "string", "description": "设备上的绝对路径（与 ipa_base64 二选一）"]
                    ]
                ]
            ],
            [
                "name": "install_from_url",
                "description": "让设备自己下载并安装 IPA，返回 job_id，用 job_status 轮询进度。",
                "inputSchema": ["type": "object", "properties": ["url": ["type": "string"]], "required": ["url"]]
            ],
            [
                "name": "job_status",
                "description": "查询 install_from_url 这类异步任务的状态（running / installing / done / failed）。",
                "inputSchema": ["type": "object", "properties": ["job_id": ["type": "string"]], "required": ["job_id"]]
            ],
            [
                "name": "uninstall_app",
                "description": "卸载应用；keep_data=true 时保留数据容器。",
                "inputSchema": [
                    "type": "object",
                    "properties": ["app_id": ["type": "string"], "keep_data": ["type": "boolean"]],
                    "required": ["app_id"]
                ]
            ],
            [
                "name": "screenshot",
                "description": "宿主侧截图：直接渲染容器窗口（含guest画面），保存到 Documents/GnoixRemoteControl/ 并返回路径。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "window_id": ["type": "string", "description": "留空则截宿主当前窗口"],
                        "max_width": ["type": "integer", "description": "输出像素宽度，默认 600"]
                    ]
                ]
            ],
            [
                "name": "ui_tree",
                "description": "宿主界面的控件树（安装对话框、容器设置页等）：class / text / identifier / frame / 是否可激活。",
                "inputSchema": ["type": "object", "properties": [:]]
            ],
            [
                "name": "ui_activate",
                "description": "激活宿主界面里的控件：index / identifier / label / text 任选其一，优先 sendActions / accessibilityActivate。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "index": ["type": "integer"],
                        "identifier": ["type": "string"],
                        "label": ["type": "string"],
                        "text": ["type": "string"]
                    ]
                ]
            ],
            [
                "name": "ui_tap",
                "description": "按坐标点击宿主界面（命中可点控件时才生效）。",
                "inputSchema": [
                    "type": "object",
                    "properties": ["x": ["type": "number"], "y": ["type": "number"]],
                    "required": ["x", "y"]
                ]
            ],
            [
                "name": "ui_text",
                "description": "向宿主界面当前焦点输入框写文字，replace=true 覆盖。",
                "inputSchema": [
                    "type": "object",
                    "properties": ["text": ["type": "string"], "replace": ["type": "boolean"]],
                    "required": ["text"]
                ]
            ],
            [
                "name": "ui_taps",
                "description": "宿主界面多步操作：按顺序执行 ui_activate / ui_tap 的字段，步间可给 delayMs，最后返回每步结果。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "steps": ["type": "array", "items": ["type": "object"],
                                  "description": "每步同 ui_activate 字段，或 x+y 坐标，可带 delayMs"]
                    ],
                    "required": ["steps"]
                ]
            ],
            [
                "name": "log_push",
                "description": "往宿主系统日志里写一行（便于把外部脚本的动作和 MCP 调用对在一条时间线上）。",
                "inputSchema": [
                    "type": "object",
                    "properties": ["message": ["type": "string"], "tag": ["type": "string"]],
                    "required": ["message"]
                ]
            ],
            [
                "name": "keepalive",
                "description": "开关某个多任务会话的后台保活（切到后台仍保持guest运行）。",
                "inputSchema": [
                    "type": "object",
                    "properties": ["id": ["type": "string"], "enabled": ["type": "boolean"]],
                    "required": ["id"]
                ]
            ],
            [
                "name": "crash_report",
                "description": "读崩溃现场：guest（宿主信号钩子写 GnoixGuestCrash.txt）、process（guest/场景侧写 GnoixLiveProcessCrash.txt）、boot（从 container_boot.log 里挖出最近一次崩溃的堆栈——存活超过 2 秒的崩溃只会落在这里）、all（全部 + 上次闪退标记）。kind 与 limit 可选。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "kind": ["type": "string", "enum": ["all", "guest", "process", "boot"]],
                        "limit": ["type": "integer", "description": "每个文件取末尾多少行，默认 200"]
                    ]
                ]
            ],
            [
                "name": "logs",
                "description": "读取宿主系统日志尾部（含guest启动黑匣子、MCP 审计），用于排查。",
                "inputSchema": ["type": "object", "properties": ["limit": ["type": "integer", "description": "末尾行数，默认 200"]]]
            ],
            [
                "name": "tweak_sign",
                "description": "对某应用的全部插件重新签名并校准权限，返回插件目录、数量与启用数。",
                "inputSchema": ["type": "object", "properties": ["app_id": ["type": "string"]], "required": ["app_id"]]
            ]
        ]
    }
    
    // MARK: - guest工具辅助

    /// 把任意 JSON 对象打成便于阅读的文本（MCP content 只能是 text）。
    private func jsonText(_ obj: Any) -> String {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return String(describing: obj)
        }
        return text
    }

    /// guest_activate 的定位方式：index / label / identifier / text / x+y 任选其一。
    private func guestSpec(from arguments: [String: Any]) -> [String: Any] {
        var spec: [String: Any] = [:]
        for key in ["index", "label", "identifier", "text", "x", "y"] {
            if let value = arguments[key] { spec[key] = value }
        }
        return spec
    }

    // MARK: - 网络底层辅助
    
    private func sendJSONRPCResult(_ connection: MCPConn, id: Any?, result: [String: Any]) {
        var resp: [String: Any] = [
            "jsonrpc": "2.0",
            "result": result
        ]
        if let id = id {
            resp["id"] = id
        } else {
            resp["id"] = NSNull()
        }
        let bodyData = (try? JSONSerialization.data(withJSONObject: resp)) ?? Data()
        sendHTTPResponse(connection, status: "200 OK", contentType: "application/json", body: bodyData)
    }
    
    private func sendJSONRPCError(_ connection: MCPConn, id: Any?, code: Int, message: String) {
        var resp: [String: Any] = [
            "jsonrpc": "2.0",
            "error": [
                "code": code,
                "message": message
            ]
        ]
        if let id = id {
            resp["id"] = id
        } else {
            resp["id"] = NSNull()
        }
        let bodyData = (try? JSONSerialization.data(withJSONObject: resp)) ?? Data()
        sendHTTPResponse(connection, status: "200 OK", contentType: "application/json", body: bodyData)
    }
    
    private func sendCORSResponse(_ connection: MCPConn) {
        let headers = [
            "HTTP/1.1 204 No Content",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Methods: GET, POST, OPTIONS",
            "Access-Control-Allow-Headers: Content-Type, Authorization, Accept",
            "Content-Length: 0",
            "\r\n"
        ].joined(separator: "\r\n")
        connection.send(headers.data(using: .utf8) ?? Data()) {
            connection.cancel()
        }
    }
    
    private func sendUnauthorizedResponse(_ connection: MCPConn) {
        let body = #"{"error":"unauthorized","message":"缺少或无效的访问令牌，请在 Gnoix 的 MCP 页面复制最新配置"}"#
        let headers = [
            "HTTP/1.1 401 Unauthorized",
            "Content-Type: application/json",
            "WWW-Authenticate: Bearer",
            "Content-Length: \(body.utf8.count)",
            "Connection: close",
            "\r\n"
        ].joined(separator: "\r\n")
        var responseData = headers.data(using: .utf8) ?? Data()
        responseData.append(contentsOf: body.utf8)
        connection.send(responseData) {
            connection.cancel()
            }
    }
    
    private func sendHTTPResponse(_ connection: MCPConn, status: String, contentType: String, body: Data) {
        let headerLines = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Methods: GET, POST, OPTIONS",
            "Access-Control-Allow-Headers: Content-Type, Authorization, Accept",
            "Connection: close",
            "\r\n"
        ]
        var responseData = headerLines.joined(separator: "\r\n").data(using: .utf8) ?? Data()
        responseData.append(body)
        
        connection.send(responseData) {
            connection.cancel()
            }
    }
    
    // MARK: - 获取本机局域网 Wi-Fi IP
    
    public static func getDeviceWiFiOrLocalIP() -> String {
        // 优先 Tailscale 等 CGNAT 100.64/10 的 utun 地址（跨网可达），其次局域网
        if let utun = NetworkInterface.ipv4Entries().first(where: {
            $0.name.hasPrefix("utun") && Self.isCGNAT100($0.address)
        }) {
            return utun.address
        }
        return NetworkInterface.primaryLANIPv4() ?? "127.0.0.1"
    }

    /// 所有可绑定的 IPv4：LAN + utun（Tailscale 等），排除回环/链路本地/蜂窝
    static func allBindableIPv4() -> [String] {
        var seen = Set<String>()
        return NetworkInterface.ipv4Entries().compactMap { entry in
            guard entry.isUsableLANAddress,
                  !entry.name.hasPrefix("pdp_ip"),
                  !seen.contains(entry.address) else { return nil }
            seen.insert(entry.address)
            return entry.address
        }
    }

    private static func isCGNAT100(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }
}
