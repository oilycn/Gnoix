import Foundation
import Security
import apple_auth

/// 端内 Anisette 设备指纹提供方（基于 apple-auth v0.1.4 C API）。
///
/// 职责：
/// - 首次使用时直连 `*.apple.com` 完成 `lookup -> midStart -> midFinish` 设备激活；
/// - 激活后把加密的设备状态快照持久化到本机 Keychain（`AfterFirstUnlockThisDeviceOnly`，支持后台续签，不同步 iCloud）；
/// - 后续取头纯本地派生 60 秒动态 OTP，零网络延迟且 `X-Apple-I-MD-M` 恒定不变；
/// - 所有对底层 `aauth_client` 的访问均通过 actor + 独立串行队列隔离，不阻塞 Swift 协作线程池。
public final class OnDeviceAnisetteProvider: @unchecked Sendable {
    public static let shared = OnDeviceAnisetteProvider()

    /// 绕过 Apple GSA 自 2026-11-20 起对 `<macOS;...>` 返回 503 的实测 legacy client-info 形态
    public static let legacyClientInfo =
        "<MacBookPro13,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    public static let legacyUserAgent =
        "akd/1.0 CFNetwork/1496.0.7 Darwin/23.5.0"

    public struct IdentityStatus: Sendable, Equatable {
        public let isProvisioned: Bool
        public let midPrefix: String?
        public let stateBytes: Int
    }

    public enum ProviderError: LocalizedError {
        case nativeFailure(code: Int32, message: String)
        case blockedHost(String)
        case invalidResponse(String)
        case keychainError(OSStatus)

        public var errorDescription: String? {
            switch self {
            case .nativeFailure(let code, let message):
                return "端内 Anisette 失败 (code=\(code)): \(message)"
            case .blockedHost(let host):
                return "端内 Anisette 已拦截非 *.apple.com 请求（host: \(host)）"
            case .invalidResponse(let message):
                return "端内 Anisette 响应异常: \(message)"
            case .keychainError(let status):
                return "端内 Anisette Keychain 操作失败 (OSStatus \(status))"
            }
        }
    }

    // MARK: - 内部状态（仅在 workQueue 串行访问）

    private let workQueue = DispatchQueue(label: "cn.oily.gnoix.ondevice-anisette", qos: .userInitiated)
    private var clientHandle: OpaquePointer?
    private var isProvisionedInMemory: Bool = false

    private init() {}

    deinit {
        if let handle = clientHandle {
            aauth_client_free(handle)
        }
    }

    // MARK: - 对外接口

    /// 获取端内派生的 Anisette 请求头（首次自动激活并加密落盘，后续纯本地派生）。
    public func fetchHeaders() async throws -> [String: String] {
        try await withCheckedThrowingContinuation { continuation in
            workQueue.async { [self] in
                do {
                    let handle = try self.ensureClientOnQueue()
                    if !self.isProvisionedInMemory {
                        NSLog("[OnDeviceAnisette] 🚀 首次端内激活（直连 *.apple.com lookup→midStart→midFinish）...")
                        let status = aauth_client_provision(handle)
                        guard status == AAUTH_OK else {
                            self.releaseClientOnQueue()
                            throw Self.makeNativeError(status)
                        }
                        self.isProvisionedInMemory = true
                        NSLog("[OnDeviceAnisette] ✅ 端内设备身份激活成功")
                    }

                    let rawHeadersData = try Self.readClientBuffer { out in
                        aauth_client_headers(handle, out)
                    }
                    guard let dict = try JSONSerialization.jsonObject(with: rawHeadersData, options: []) as? [String: String],
                          let mid = dict["X-Apple-I-MD-M"] ?? dict["X-Apple-MD-M"], !mid.isEmpty,
                          let otp = dict["X-Apple-I-MD"] ?? dict["X-Apple-MD"], !otp.isEmpty else {
                        throw ProviderError.invalidResponse("端内派生头缺少必要字段（MID/OTP）")
                    }

                    // 每次激活或任一持久化轨道缺失时同步双轨加密状态快照
                    if KeychainBridge.load(account: KeychainBridge.stateAccount) == nil
                        || KeychainBridge.load(account: KeychainBridge.keyAccount) == nil
                        || SandboxBackup.load() == nil {
                        try self.persistEncryptedStateOnQueue(handle: handle, midPrefix: String(mid.prefix(8)))
                    } else if KeychainBridge.loadMidPrefix() == nil {
                        let prefix = SandboxBackup.loadMidPrefix() ?? String(mid.prefix(8))
                        KeychainBridge.saveMidPrefix(prefix)
                    }

                    continuation.resume(returning: dict)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 读取当前端内身份持久化状态（不触发联网，Keychain 缺失时自动探测沙盒加密备份）。
    public func identityStatus() -> IdentityStatus {
        let data = KeychainBridge.load(account: KeychainBridge.stateAccount) ?? SandboxBackup.load()?.state
        let bytes = data?.count ?? 0
        let prefix = KeychainBridge.loadMidPrefix() ?? SandboxBackup.loadMidPrefix()
        return IdentityStatus(
            isProvisioned: bytes > 0,
            midPrefix: prefix,
            stateBytes: bytes
        )
    }

    /// 彻底重置端内身份（释放内存句柄 + 删除 Keychain 与沙盒加密快照），下次使用时重新激活。
    public func resetIdentity() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            workQueue.async { [self] in
                self.releaseClientOnQueue()
                KeychainBridge.delete(account: KeychainBridge.stateAccount)
                KeychainBridge.delete(account: KeychainBridge.keyAccount)
                KeychainBridge.deleteMidPrefix()
                SandboxBackup.deleteAll()
                NSLog("[OnDeviceAnisette] 🧹 已重置端内设备身份快照（Keychain + 沙盒备份）")
                continuation.resume()
            }
        }
    }

    // MARK: - 专用队列原生句柄管理

    private func releaseClientOnQueue() {
        if let handle = clientHandle {
            aauth_client_free(handle)
            clientHandle = nil
        }
        isProvisionedInMemory = false
    }

    private func ensureClientOnQueue() throws -> OpaquePointer {
        if let existing = clientHandle {
            return existing
        }

        // 1. 优先尝试从 Keychain 加密快照恢复
        if let encryptedState = KeychainBridge.load(account: KeychainBridge.stateAccount) {
            let keychainKey = KeychainBridge.load(account: KeychainBridge.keyAccount)
            let resolvedKey = (keychainKey?.count == 32) ? keychainKey : SandboxBackup.load()?.key
            do {
                let plainState = try decryptState(encryptedState, key: resolvedKey)
                let restored = try Self.createNativeClient(initialState: plainState)
                self.clientHandle = restored
                self.isProvisionedInMemory = true
                NSLog("[OnDeviceAnisette] 🔐 已从 Keychain 加密快照恢复端内身份（%d 字节）", encryptedState.count)
                // 老版本升级或沙盒缺失时自动补齐沙盒双备份
                if SandboxBackup.load() == nil, let validKey = resolvedKey {
                    try? SandboxBackup.save(
                        encryptedState: encryptedState,
                        key: validKey,
                        midPrefix: KeychainBridge.loadMidPrefix()
                    )
                }
                return restored
            } catch {
                NSLog("[OnDeviceAnisette] ⚠️ Keychain 加密快照恢复失败（%@），尝试回退沙盒加密备份...", error.localizedDescription)
                KeychainBridge.delete(account: KeychainBridge.stateAccount)
                KeychainBridge.deleteMidPrefix()
            }
        }

        // 2. 回退尝试从应用沙盒加密备份恢复（免疫自签重装 / Team 变更导致的 Keychain -34018 断层）
        if let backup = SandboxBackup.load() {
            do {
                let plainState = try decryptState(backup.state, key: backup.key)
                let restored = try Self.createNativeClient(initialState: plainState)
                self.clientHandle = restored
                self.isProvisionedInMemory = true
                let prefix = SandboxBackup.loadMidPrefix() ?? KeychainBridge.loadMidPrefix()
                do {
                    try KeychainBridge.save(backup.key, account: KeychainBridge.keyAccount)
                    try KeychainBridge.save(backup.state, account: KeychainBridge.stateAccount)
                    if let prefix, !prefix.isEmpty {
                        KeychainBridge.saveMidPrefix(prefix)
                    }
                } catch {
                    NSLog("[OnDeviceAnisette] ⚠️ 回填 Keychain 端内快照失败（%@），将继续使用沙盒加密备份", error.localizedDescription)
                }
                NSLog("[OnDeviceAnisette] 🔐 Keychain 快照不可用，已从沙盒加密备份恢复端内身份（%d 字节，MID 恒定未丢失）", backup.state.count)
                return restored
            } catch {
                NSLog("[OnDeviceAnisette] ⚠️ 沙盒加密备份恢复失败（%@），已清理坏快照并准备重建身份", error.localizedDescription)
                SandboxBackup.deleteAll()
                KeychainBridge.delete(account: KeychainBridge.stateAccount)
                KeychainBridge.delete(account: KeychainBridge.keyAccount)
                KeychainBridge.deleteMidPrefix()
            }
        }

        let fresh = try Self.createNativeClient(initialState: nil)
        self.clientHandle = fresh
        self.isProvisionedInMemory = false
        return fresh
    }

    private func persistEncryptedStateOnQueue(handle: OpaquePointer, midPrefix: String) throws {
        let plainState = try Self.readClientBuffer { out in
            aauth_client_state(handle, out)
        }
        let key = try Self.loadOrCreateEncryptionKey()
        let encrypted = try Self.encryptState(plainState, key: key)

        var keychainSaved = false
        var keychainError: Error?
        do {
            try KeychainBridge.save(key, account: KeychainBridge.keyAccount)
            try KeychainBridge.save(encrypted, account: KeychainBridge.stateAccount)
            KeychainBridge.saveMidPrefix(midPrefix)
            keychainSaved = true
        } catch {
            keychainError = error
            NSLog("[OnDeviceAnisette] ⚠️ 端内快照写入 Keychain 失败（%@），将依靠沙盒加密备份保底", error.localizedDescription)
        }

        var sandboxSaved = false
        var sandboxError: Error?
        do {
            try SandboxBackup.save(encryptedState: encrypted, key: key, midPrefix: midPrefix)
            sandboxSaved = true
        } catch {
            sandboxError = error
            NSLog("[OnDeviceAnisette] ⚠️ 端内快照写入沙盒备份失败: %@", error.localizedDescription)
        }

        guard keychainSaved || sandboxSaved else {
            throw sandboxError ?? keychainError ?? ProviderError.invalidResponse("端内状态快照持久化失败")
        }
        NSLog(
            "[OnDeviceAnisette] 💾 端内加密状态快照已双轨持久化（%d 字节，MID 前缀: %@…，Keychain=%d，沙盒=%d）",
            encrypted.count,
            midPrefix,
            keychainSaved ? 1 : 0,
            sandboxSaved ? 1 : 0
        )
    }

    private static func createNativeClient(initialState: Data?) throws -> OpaquePointer {
        let headersMap: [String: String] = [
            "X-MMe-Client-Info": legacyClientInfo,
            "User-Agent": legacyUserAgent
        ]
        let headersJSONData = try JSONSerialization.data(withJSONObject: headersMap, options: [])
        let headersJSONString = String(decoding: headersJSONData, as: UTF8.self)

        return try legacyUserAgent.withCString { uaPtr in
            try legacyClientInfo.withCString { ciPtr in
                try headersJSONString.withCString { hjPtr in
                    var options = aauth_client_options(
                        transport: gnoixAppleAuthTransportCallback,
                        observer: nil,
                        clock: gnoixAppleAuthClockCallback,
                        context: nil
                    )
                    var headerOverrides = aauth_device_headers(
                        user_agent: uaPtr,
                        client_info: ciPtr
                    )
                    var macDevice = aauth_mac_device(
                        model: nil,
                        macos_version: nil,
                        macos_build: nil
                    )
                    var config = aauth_client_config(
                        directory: nil,
                        options: nil,
                        platform: AAUTH_DEVICE_MAC,
                        mac_device: nil,
                        iphone_device: nil,
                        serial_number: nil,
                        headers: nil,
                        headers_json: hjPtr,
                        state: nil,
                        state_size: 0
                    )
                    var outHandle: OpaquePointer?
                    let status: aauth_status = withUnsafePointer(to: &options) { optPtr in
                        config.options = optPtr
                        return withUnsafePointer(to: &macDevice) { macPtr in
                            config.mac_device = macPtr
                            return withUnsafePointer(to: &headerOverrides) { hdrPtr in
                                config.headers = hdrPtr
                                if let initialState, !initialState.isEmpty {
                                    return initialState.withUnsafeBytes { rawBuf in
                                        config.state = rawBuf.bindMemory(to: UInt8.self).baseAddress
                                        config.state_size = initialState.count
                                        return aauth_client_create(&config, &outHandle)
                                    }
                                } else {
                                    return aauth_client_create(&config, &outHandle)
                                }
                            }
                        }
                    }
                    guard status == AAUTH_OK, let handle = outHandle else {
                        throw makeNativeError(status)
                    }
                    return handle
                }
            }
        }
    }

    // MARK: - 静态加密（AES-256-GCM，使用 apple_auth 原生实现）

    private static func loadOrCreateEncryptionKey() throws -> Data {
        if let existing = KeychainBridge.load(account: KeychainBridge.keyAccount), existing.count == 32 {
            return existing
        }
        if let backupKey = SandboxBackup.load()?.key, backupKey.count == 32 {
            try? KeychainBridge.save(backupKey, account: KeychainBridge.keyAccount)
            return backupKey
        }
        let key = try readClientBuffer { out in
            aauth_client_generate_session_key(out)
        }
        try? KeychainBridge.save(key, account: KeychainBridge.keyAccount)
        return key
    }

    private static func encryptState(_ plain: Data, key: Data) throws -> Data {
        try readClientBuffer { out in
            plain.withUnsafeBytes { plainBuf in
                key.withUnsafeBytes { keyBuf in
                    aauth_client_encrypt_session(
                        plainBuf.bindMemory(to: UInt8.self).baseAddress,
                        plain.count,
                        keyBuf.bindMemory(to: UInt8.self).baseAddress,
                        key.count,
                        out
                    )
                }
            }
        }
    }

    private func decryptState(_ encrypted: Data, key explicitKey: Data? = nil) throws -> Data {
        let resolvedKey: Data? = {
            if let explicitKey, explicitKey.count == 32 {
                return explicitKey
            }
            if let kcKey = KeychainBridge.load(account: KeychainBridge.keyAccount), kcKey.count == 32 {
                return kcKey
            }
            return SandboxBackup.load()?.key
        }()
        guard let key = resolvedKey, key.count == 32 else {
            throw ProviderError.invalidResponse("缺少端内快照解密密钥")
        }
        return try Self.readClientBuffer { out in
            encrypted.withUnsafeBytes { encBuf in
                key.withUnsafeBytes { keyBuf in
                    aauth_client_decrypt_session(
                        encBuf.bindMemory(to: UInt8.self).baseAddress,
                        encrypted.count,
                        keyBuf.bindMemory(to: UInt8.self).baseAddress,
                        key.count,
                        out
                    )
                }
            }
        }
    }

    // MARK: - C Buffer 与错误工具

    private static func readClientBuffer(_ body: (UnsafeMutablePointer<aauth_client_buffer>) -> aauth_status) throws -> Data {
        var buffer = aauth_client_buffer(data: nil, size: 0)
        let status = body(&buffer)
        defer { aauth_client_buffer_free(&buffer) }
        guard status == AAUTH_OK else {
            throw makeNativeError(status)
        }
        guard let ptr = buffer.data, buffer.size > 0 else {
            return Data()
        }
        return Data(bytes: ptr, count: buffer.size)
    }

    private static func makeNativeError(_ status: aauth_status) -> ProviderError {
        let message: String
        if let cStr = aauth_client_last_error(), cStr[0] != 0 {
            message = String(cString: cStr)
        } else if let cStr = aauth_last_error(), cStr[0] != 0 {
            message = String(cString: cStr)
        } else {
            message = "未知原生错误"
        }
        return .nativeFailure(code: Int32(status.rawValue), message: message)
    }
}

// MARK: - C 回调函数（受限 HTTPS Transport + 系统时钟）

private let gnoixAppleAuthClockCallback: aauth_clock_callback = { _ in
    let seconds = Date().timeIntervalSince1970
    return (seconds.isFinite && seconds >= 0 && seconds < Double(Int64.max)) ? Int64(seconds) : 0
}

private let gnoixAppleAuthTransportCallback: aauth_transport_callback = { _, input, output in
    guard let input, let output,
          let urlCStr = input.pointee.url,
          let methodCStr = input.pointee.method,
          let headersCStr = input.pointee.headers_json else {
        return -1
    }

    let urlString = String(cString: urlCStr)
    guard let url = URL(string: urlString),
          url.scheme?.lowercased() == "https",
          let host = url.host?.lowercased(),
          host == "apple.com" || host.hasSuffix(".apple.com") else {
        NSLog("[OnDeviceAnisette] ⛔️ 拦截非 *.apple.com 请求: %@", urlString)
        return -1
    }

    var request = URLRequest(url: url)
    request.httpMethod = String(cString: methodCStr)

    let headersJSONData = Data(String(cString: headersCStr).utf8)
    if let headerDict = try? JSONDecoder().decode([String: String].self, from: headersJSONData) {
        request.allHTTPHeaderFields = headerDict
    }
    if let bodyPtr = input.pointee.body, input.pointee.body_size > 0 {
        request.httpBody = Data(bytes: bodyPtr, count: input.pointee.body_size)
    }

    if let actualCI = request.value(forHTTPHeaderField: "X-MMe-Client-Info"),
       actualCI != OnDeviceAnisetteProvider.legacyClientInfo {
        NSLog("[OnDeviceAnisette] ⚠️ 出站 X-MMe-Client-Info 与期望覆盖值不一致 (host: %@)", host)
    }

    let resultBox = TransportResultBox()
    let semaphore = DispatchSemaphore(value: 0)

    Task.detached(priority: .userInitiated) {
        defer { semaphore.signal() }
        do {
            let response = try await RestrictedAppleTransport.send(request)
            resultBox.result = .success(response)
        } catch {
            resultBox.result = .failure(error)
        }
    }

    semaphore.wait()

    guard case .success(let response) = resultBox.result else {
        if case .failure(let err) = resultBox.result {
            NSLog("[OnDeviceAnisette] ❌ HTTPS 请求失败 (host: %@): %@", host, err.localizedDescription)
        }
        return -1
    }

    let maxBodyBytes = 16 * 1024 * 1024
    let maxHeaderBytes = 64 * 1024
    guard (100...599).contains(response.status),
          response.body.count <= maxBodyBytes else {
        return -1
    }

    guard let encodedHeaders = try? JSONSerialization.data(
        withJSONObject: response.headers.map { [$0.0, $0.1] },
        options: []
    ), encodedHeaders.count <= maxHeaderBytes else {
        return -1
    }

    guard aauth_client_buffer_alloc(response.body.count, &output.pointee.body) == AAUTH_OK else {
        return -1
    }
    guard aauth_client_buffer_alloc(encodedHeaders.count, &output.pointee.headers_json) == AAUTH_OK else {
        aauth_client_buffer_free(&output.pointee.body)
        return -1
    }

    if let dstBody = output.pointee.body.data, !response.body.isEmpty {
        response.body.copyBytes(to: dstBody, count: response.body.count)
    }
    if let dstHeaders = output.pointee.headers_json.data, !encodedHeaders.isEmpty {
        encodedHeaders.copyBytes(to: dstHeaders, count: encodedHeaders.count)
    }
    output.pointee.status = response.status
    return 0
}

private final class TransportResultBox: @unchecked Sendable {
    var result: Result<RestrictedAppleTransport.Response, Error>?
}

// MARK: - 受限 HTTPS Transport（每请求独立 session、拒绝重定向、拆回 Set-Cookie）

private enum RestrictedAppleTransport {
    struct Response: Sendable {
        let status: Int
        let body: Data
        let headers: [(String, String)]
    }

    private final class RedirectRefuser: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let setCookieSplitRegex = try? NSRegularExpression(pattern: #",(?=\s*[^;,=\s]+\s*=)"#)

    static func send(_ request: URLRequest) async throws -> Response {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 45

        let session = URLSession(configuration: config, delegate: RedirectRefuser(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let (data, urlResponse) = try await session.data(for: request)
        guard let http = urlResponse as? HTTPURLResponse else {
            throw OnDeviceAnisetteProvider.ProviderError.invalidResponse("非 HTTP 响应")
        }

        var headers: [(String, String)] = []
        for (rawKey, rawValue) in http.allHeaderFields {
            let name = String(describing: rawKey)
            let value = String(describing: rawValue)
            if name.lowercased() == "set-cookie" {
                for cookie in splitSetCookie(value) {
                    headers.append((name, cookie))
                }
            } else {
                headers.append((name, value))
            }
        }
        return Response(status: http.statusCode, body: data, headers: headers)
    }

    private static func splitSetCookie(_ merged: String) -> [String] {
        guard let regex = setCookieSplitRegex else { return [merged] }
        let range = NSRange(merged.startIndex..., in: merged)
        var parts: [String] = []
        var lastEnd = merged.startIndex
        for match in regex.matches(in: merged, range: range) {
            guard let matchRange = Range(match.range, in: merged) else { continue }
            parts.append(String(merged[lastEnd..<matchRange.lowerBound]))
            lastEnd = matchRange.upperBound
        }
        parts.append(String(merged[lastEnd...]))
        return parts
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

// MARK: - Keychain 原子存取（ThisDeviceOnly，不同步 iCloud）

private enum KeychainBridge {
    private static let service = "cn.oily.gnoix.anisette.ondevice"
    static let stateAccount = "device-state-v1"
    static let keyAccount = "device-state-key-v1"
    private static let midPrefixDefaultsKey = "gnoix_ondevice_anisette_mid_prefix"

    static func save(_ data: Data, account: String) throws {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw OnDeviceAnisetteProvider.ProviderError.keychainError(addStatus)
            }
            return
        }
        throw OnDeviceAnisetteProvider.ProviderError.keychainError(updateStatus)
    }

    static func load(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func saveMidPrefix(_ prefix: String) {
        UserDefaults.standard.set(prefix, forKey: midPrefixDefaultsKey)
    }

    static func loadMidPrefix() -> String? {
        UserDefaults.standard.string(forKey: midPrefixDefaultsKey)
    }

    static func deleteMidPrefix() {
        UserDefaults.standard.removeObject(forKey: midPrefixDefaultsKey)
    }
}

// MARK: - 沙盒加密备份（与 grandslam_ticket.json 同目录共生死，免疫重装/跨证书 Keychain -34018 断层）

private enum SandboxBackup {
    private static var directoryURL: URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("GnoixAuth", isDirectory: true)
            .appendingPathComponent("ondevice_anisette", isDirectory: true)
    }

    private static var stateFileURL: URL? { directoryURL?.appendingPathComponent("state.enc") }
    private static var keyFileURL: URL? { directoryURL?.appendingPathComponent("state.key") }
    private static var midPrefixFileURL: URL? { directoryURL?.appendingPathComponent("mid_prefix.txt") }

    static func save(encryptedState: Data, key: Data, midPrefix: String?) throws {
        guard let dir = directoryURL,
              let stateURL = stateFileURL,
              let keyURL = keyFileURL else {
            throw OnDeviceAnisetteProvider.ProviderError.invalidResponse("无法定位沙盒加密备份目录")
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        try key.write(to: keyURL, options: writeOptions)
        try encryptedState.write(to: stateURL, options: writeOptions)
        if let midPrefix, !midPrefix.isEmpty, let prefixURL = midPrefixFileURL {
            try Data(midPrefix.utf8).write(to: prefixURL, options: writeOptions)
        }
    }

    static func load() -> (state: Data, key: Data)? {
        guard let stateURL = stateFileURL,
              let keyURL = keyFileURL,
              let state = try? Data(contentsOf: stateURL), !state.isEmpty,
              let key = try? Data(contentsOf: keyURL), key.count == 32 else {
            return nil
        }
        return (state, key)
    }

    static func loadMidPrefix() -> String? {
        guard let prefixURL = midPrefixFileURL,
              let data = try? Data(contentsOf: prefixURL),
              let raw = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func deleteAll() {
        if let stateURL = stateFileURL { try? FileManager.default.removeItem(at: stateURL) }
        if let keyURL = keyFileURL { try? FileManager.default.removeItem(at: keyURL) }
        if let prefixURL = midPrefixFileURL { try? FileManager.default.removeItem(at: prefixURL) }
    }
}
