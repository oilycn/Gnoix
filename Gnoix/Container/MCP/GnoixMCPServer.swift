import Foundation
import GnoixPluginKit
import UIKit
import Network
import Combine
import Security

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
    /// 供 UI 展示的访问令牌（实际鉴权读取加锁副本 authToken）
    @Published public private(set) var accessToken: String = ""
    @Published public private(set) var auditLogs: [GnoixMCPAuditLog] = []
    @Published public var errorMessage: String? = nil
    
    private var listener: NWListener?
    private let serverQueue = DispatchQueue(label: "cn.oily.gnoix.mcp.queue", qos: .userInitiated)
    
    /// 鉴权用令牌副本：跨队列读写需加锁，避免 String 缓冲区的并发访问
    private let tokenLock = NSLock()
    private var authToken: String = ""
    
    /// SSE 长连接会话集合 —— 只允许在 serverQueue 上读写，避免 Dictionary 并发访问崩溃
    private var sseConnections: [ObjectIdentifier: NWConnection] = [:]
    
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
        
        do {
            let tcpParams = NWParameters.tcp
            tcpParams.allowLocalEndpointReuse = true
            
            guard let nwPort = NWEndpoint.Port(rawValue: self.port) else {
                errorMessage = "无效端口号: \(self.port)"
                return
            }
            
            let nwListener = try NWListener(using: tcpParams, on: nwPort)
            nwListener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.localIP = Self.getDeviceWiFiOrLocalIP()
                        self.recordLog(clientIP: "Local", method: "SYSTEM", toolName: nil, summary: "MCP 服务已在端口 \(self.port) 成功启动", isError: false)
                        NSLog("[GnoixMCP] 🚀 MCP 服务已启动于端口 %d", self.port)
                    case .failed(let err):
                        self.isRunning = false
                        self.errorMessage = "启动失败: \(err.localizedDescription)"
                        self.recordLog(clientIP: "Local", method: "ERROR", toolName: nil, summary: "服务异常: \(err.localizedDescription)", isError: true)
                        NSLog("[GnoixMCP] ❌ MCP 服务错误: %@", err.localizedDescription)
                    case .cancelled:
                        self.isRunning = false
                        NSLog("[GnoixMCP] 🛑 MCP 服务已停止")
                    default:
                        break
                    }
                }
            }
            
            nwListener.newConnectionHandler = { [weak self] connection in
                self?.handleNewConnection(connection)
            }
            
            nwListener.start(queue: serverQueue)
            self.listener = nwListener
            DispatchQueue.main.async {
                UserDefaults.standard.set(true, forKey: Self.mcpEnabledKey)
            }
        } catch {
            DispatchQueue.main.async {
                self.errorMessage = "创建监听失败: \(error.localizedDescription)"
            }
            NSLog("[GnoixMCP] ❌ 创建 NWListener 失败: %@", error.localizedDescription)
        }
    }
    
    public func stop() {
        guard isRunning || listener != nil else { return }
        listener?.cancel()
        listener = nil
        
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
    
    private func handleNewConnection(_ connection: NWConnection) {
        connection.start(queue: serverQueue)
        readHTTPRequest(from: connection)
    }
    
    /// 累积读取直到补齐 HTTP 头与 Content-Length 声明的请求体，避免分片请求被截断
    private func readHTTPRequest(from connection: NWConnection, accumulated: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            
            var buffer = accumulated
            if let data = data, !data.isEmpty {
                buffer.append(data)
            }
            
            if buffer.count > Self.maxRequestBytes {
                self.sendHTTPResponse(connection, status: "413 Payload Too Large", contentType: "text/plain", body: "Request too large".data(using: .utf8) ?? Data())
                return
            }
            
            if let terminator = Self.headerTerminatorRange(in: buffer) {
                let headerData = buffer.subdata(in: 0..<terminator.lowerBound)
                let bodyStart = terminator.upperBound
                let contentLength = Self.contentLength(in: headerData)
                let available = buffer.count - bodyStart
                
                if available >= contentLength {
                    let bodyData = buffer.subdata(in: bodyStart..<(bodyStart + contentLength))
                    let headerText = String(data: headerData, encoding: .utf8)
                        ?? String(decoding: headerData, as: UTF8.self)
                    self.processRequest(headerText: headerText, bodyData: bodyData, connection: connection)
                    return
                }
            }
            
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            
            self.readHTTPRequest(from: connection, accumulated: buffer)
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
    
    private func processRequest(headerText: String, bodyData: Data, connection: NWConnection) {
        let clientIP: String
        if case .hostPort(let host, _) = connection.endpoint {
            clientIP = "\(host)"
        } else {
            clientIP = "Unknown"
        }
        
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
    
    private func handleStatusRequest(_ connection: NWConnection, clientIP: String) {
        Task { @MainActor in
            let apps = GnoixContainerManager.shared.installedApps
            let sharedTweaks = GnoixContainerManager.shared.getSharedTweaks()
            let status: [String: Any] = [
                "status": "online",
                "version": "1.0.0",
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
    
    private func handleConfigExport(_ connection: NWConnection, clientIP: String) {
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
    
    private func handleSSERequest(_ connection: NWConnection, clientIP: String) {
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
        
        connection.send(content: headers.data(using: .utf8), completion: .contentProcessed { _ in })
        
        // 发送 endpoint 引导事件告知客户端向 /message 发送 JSON-RPC POST
        let endpointMsg = "event: endpoint\r\ndata: /message\r\n\r\n"
        connection.send(content: endpointMsg.data(using: .utf8), completion: .contentProcessed { _ in })
        
        // 监听对端断开，及时把死连接从集合中移除，避免长期运行后连接表只增不减
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, isComplete, error in
            guard let self = self, isComplete || error != nil else { return }
            self.serverQueue.async {
                self.sseConnections.removeValue(forKey: connId)
            }
        }
        
        recordLog(clientIP: clientIP, method: "SSE", toolName: nil, summary: "客户端建立 SSE 长连接", isError: false)
    }
    
    // MARK: - JSON-RPC 2.0 处理引擎
    
    private func handleJSONRPCRequest(bodyData: Data, connection: NWConnection, clientIP: String) {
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
                        "version": "1.0.0"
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
    private func executeToolCall(connection: NWConnection, id: Any?, toolName: String, arguments: [String: Any], clientIP: String) async {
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
                        await GnoixContainerService.shared.launchAppWithExternalJIT(app, type: "stikjit")
                    }
                    output = "已触发应用「\(app.name)」JIT 模式启动"
                } else if mode == "multitask" {
                    GnoixContainerService.shared.launchAppInMultitask(app)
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
                output = "已关闭全部多任务客态进程"
                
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
                "description": "读取沙盒容器黑匣子启动与加载日志 (container_boot.log)，分析客态进程与动态库注入过程。",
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
                "description": "终止当前正在运行的多任务沙盒客态进程，释放内存与窗口。",
                "inputSchema": [
                    "type": "object",
                    "properties": [:]
                ]
            ]
        ]
    }
    
    // MARK: - 网络底层辅助
    
    private func sendJSONRPCResult(_ connection: NWConnection, id: Any?, result: [String: Any]) {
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
    
    private func sendJSONRPCError(_ connection: NWConnection, id: Any?, code: Int, message: String) {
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
    
    private func sendCORSResponse(_ connection: NWConnection) {
        let headers = [
            "HTTP/1.1 204 No Content",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Methods: GET, POST, OPTIONS",
            "Access-Control-Allow-Headers: Content-Type, Authorization, Accept",
            "Content-Length: 0",
            "\r\n"
        ].joined(separator: "\r\n")
        connection.send(content: headers.data(using: .utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
    
    private func sendUnauthorizedResponse(_ connection: NWConnection) {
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
        connection.send(content: responseData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
    
    private func sendHTTPResponse(_ connection: NWConnection, status: String, contentType: String, body: Data) {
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
        
        connection.send(content: responseData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
    
    // MARK: - 获取本机局域网 Wi-Fi IP
    
    public static func getDeviceWiFiOrLocalIP() -> String {
        NetworkInterface.primaryLANIPv4() ?? "127.0.0.1"
    }
}
