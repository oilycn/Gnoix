import Foundation
import Security
import CommonCrypto
import GnoixPluginKit
import apple_auth

/// 端内 Anisette 设备指纹提供方（基于 apple-auth v0.1.6 C API）。
///
/// 职责：
/// - 首次使用时直连 `*.apple.com` 完成 `lookup -> midStart -> midFinish` 设备激活；
/// - 激活后把加密的设备状态快照持久化到本机 Keychain（`AfterFirstUnlockThisDeviceOnly`，支持后台续签，不同步 iCloud）；
/// - 后续取头纯本地派生 60 秒动态 OTP，零网络延迟且 `X-Apple-I-MD-M` 恒定不变；
/// - 所有对底层 `aauth_client` 的访问均通过 actor + 独立串行队列隔离，不阻塞 Swift 协作线程池。
public final class OnDeviceAnisetteProvider: @unchecked Sendable {
    public static let shared = OnDeviceAnisetteProvider()

    /// 绕过 Apple GSA 自 2026-11-20 起对 `<macOS;...>` 返回 503 的实测 legacy client-info 形态，
    /// 并对齐当前验证通过的 OS X 26.6 + AuthKit/1 组合。
    public static let legacyClientInfo =
        "<MacBookPro18,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    public static let legacyUserAgent =
        "AuthKit/1 (Macintosh; OS X 26.6) (com.apple.akd/1.0)"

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

    private struct ScopedClient {
        var handle: OpaquePointer
        var isProvisioned: Bool
    }

    private let workQueue = DispatchQueue(label: "cn.oily.gnoix.ondevice-anisette", qos: .userInitiated)
    private var scopedClients: [String: ScopedClient] = [:]
    /// 记录本进程内对指定账号槽已被 Apple 拒绝的 MID 前缀，防止重置后又从全局旧轨或其他槽把同一失效身份拷贝回来
    private var rejectedMidPrefixesByScope: [String: Set<String>] = [:]

    private init() {}

    deinit {
        for client in scopedClients.values {
            aauth_client_free(client.handle)
        }
    }

    // MARK: - 对外接口

    /// 获取端内派生的 Anisette 请求头（按 Apple ID 隔离独立设备槽，首次自动激活并加密落盘，后续纯本地派生）。
    public func fetchHeaders(accountScope: String? = nil) async throws -> [String: String] {
        let normalizedEmail = Self.normalizedEmail(accountScope)
        let scopeTag = KeychainBridge.scopeTag(for: normalizedEmail)
        let cacheKey = scopeTag ?? ""
        let scopeDesc = normalizedEmail != nil ? "账号槽(\(scopeTag ?? ""))" : "全局槽"

        return try await withCheckedThrowingContinuation { continuation in
            workQueue.async { [self] in
                do {
                    var client = try self.ensureClientOnQueue(
                        normalizedEmail: normalizedEmail,
                        scopeTag: scopeTag,
                        cacheKey: cacheKey
                    )
                    if !client.isProvisioned {
                        NSLog("[OnDeviceAnisette] 🚀 首次端内激活 [%@]（直连 *.apple.com lookup→midStart→midFinish）...", scopeDesc)
                        let status = aauth_client_provision(client.handle)
                        guard status == AAUTH_OK else {
                            self.releaseClientOnQueue(cacheKey: cacheKey)
                            throw Self.makeNativeError(status)
                        }
                        client.isProvisioned = true
                        self.scopedClients[cacheKey] = client
                        NSLog("[OnDeviceAnisette] ✅ 端内设备身份激活成功 [%@]", scopeDesc)
                    }

                    let rawHeadersData = try Self.readClientBuffer { out in
                        aauth_client_headers(client.handle, out)
                    }
                    guard let dict = try JSONSerialization.jsonObject(with: rawHeadersData, options: []) as? [String: String],
                          let mid = dict["X-Apple-I-MD-M"] ?? dict["X-Apple-MD-M"], !mid.isEmpty,
                          let otp = dict["X-Apple-I-MD"] ?? dict["X-Apple-MD"], !otp.isEmpty else {
                        throw ProviderError.invalidResponse("端内派生头缺少必要字段（MID/OTP）")
                    }

                    let stateAccount = KeychainBridge.stateAccount(for: scopeTag)
                    let keyAccount = KeychainBridge.keyAccount(for: scopeTag)
                    let stateStoreKey = KeychainBridge.storeKey(for: stateAccount)
                    let keyStoreKey = KeychainBridge.storeKey(for: keyAccount)

                    // Keychain 单轨；若设备处于锁定状态（errSecInteractionNotAllowed）绝不当作缺失重建
                    if SecureStore.readStatus(for: stateStoreKey) == errSecInteractionNotAllowed
                        || SecureStore.readStatus(for: keyStoreKey) == errSecInteractionNotAllowed {
                        throw ProviderError.keychainError(errSecInteractionNotAllowed)
                    }
                    let allowLegacy = (scopeTag == nil)
                    if KeychainBridge.load(account: stateAccount, allowLegacyFallback: allowLegacy) == nil
                        || KeychainBridge.load(account: keyAccount, allowLegacyFallback: allowLegacy) == nil {
                        try self.persistEncryptedStateOnQueue(
                            handle: client.handle,
                            midPrefix: String(mid.prefix(8)),
                            scopeTag: scopeTag
                        )
                    } else if KeychainBridge.loadMidPrefix(scopeTag: scopeTag) == nil {
                        KeychainBridge.saveMidPrefix(String(mid.prefix(8)), scopeTag: scopeTag)
                    }

                    continuation.resume(returning: dict)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 读取当前端内身份持久化状态（Keychain 只读查询；不触发懒迁移写副作用与联网）。
    public func identityStatus(accountScope: String? = nil) -> IdentityStatus {
        let scopeTag = KeychainBridge.scopeTag(for: Self.normalizedEmail(accountScope))
        let allowLegacy = (scopeTag == nil)
        let data = KeychainBridge.loadReadOnly(account: KeychainBridge.stateAccount(for: scopeTag), allowLegacyFallback: allowLegacy)
        let bytes = data?.count ?? 0
        let prefix = KeychainBridge.loadMidPrefixReadOnly(scopeTag: scopeTag)
        return IdentityStatus(
            isProvisioned: bytes > 0,
            midPrefix: prefix,
            stateBytes: bytes
        )
    }

    /// 重置端内身份：传 `accountScope` 时仅重置该账号独立槽，不影响其他账号与全局槽；传 `nil` 时清理全局槽与当前活跃账号槽。
    public func resetIdentity(accountScope: String? = nil) async {
        let normalizedEmail = Self.normalizedEmail(accountScope)
        let scopeTag = KeychainBridge.scopeTag(for: normalizedEmail)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            workQueue.async { [self] in
                if let scopeTag {
                    self.releaseClientOnQueue(cacheKey: scopeTag)
                    if let oldPrefix = KeychainBridge.loadMidPrefixReadOnly(scopeTag: scopeTag), !oldPrefix.isEmpty {
                        self.rejectedMidPrefixesByScope[scopeTag, default: []].insert(oldPrefix)
                    }
                    KeychainBridge.delete(account: KeychainBridge.stateAccount(for: scopeTag), includeLegacy: false)
                    KeychainBridge.delete(account: KeychainBridge.keyAccount(for: scopeTag), includeLegacy: false)
                    KeychainBridge.deleteMidPrefix(scopeTag: scopeTag)
                    // 关键防护：若该老账号原本绑定了全局旧轨快照，重置时必须同步清理全局旧轨并拉黑其前缀，
                    // 否则下一轮 ensureClientOnQueue 会把失效的旧快照又平滑复制回该账号槽导致死循环 -22410。
                    if let normalizedEmail, self.shouldInheritGlobalLegacyIdentity(forEmail: normalizedEmail) {
                        if let legacyPrefix = KeychainBridge.loadMidPrefixReadOnly(scopeTag: nil), !legacyPrefix.isEmpty {
                            self.rejectedMidPrefixesByScope[scopeTag, default: []].insert(legacyPrefix)
                        }
                        KeychainBridge.delete(account: KeychainBridge.stateAccount, includeLegacy: true)
                        KeychainBridge.delete(account: KeychainBridge.keyAccount, includeLegacy: true)
                        KeychainBridge.deleteMidPrefix(scopeTag: nil)
                        SandboxBackup.deleteAll()
                        NSLog("[OnDeviceAnisette] 🧹 已同步清理老账号关联的全局旧轨快照，防止 -22410 死循环")
                    }
                    NSLog("[OnDeviceAnisette] 🧹 已重置端内设备身份快照 [账号槽(%@)]", scopeTag)
                } else {
                    for key in Array(self.scopedClients.keys) {
                        self.releaseClientOnQueue(cacheKey: key)
                    }
                    KeychainBridge.delete(account: KeychainBridge.stateAccount, includeLegacy: true)
                    KeychainBridge.delete(account: KeychainBridge.keyAccount, includeLegacy: true)
                    KeychainBridge.deleteMidPrefix(scopeTag: nil)
                    if let activeEmail = Self.normalizedEmail(SecureStore.value(for: "gnoix_apple_id")),
                       let activeTag = KeychainBridge.scopeTag(for: activeEmail) {
                        KeychainBridge.delete(account: KeychainBridge.stateAccount(for: activeTag), includeLegacy: false)
                        KeychainBridge.delete(account: KeychainBridge.keyAccount(for: activeTag), includeLegacy: false)
                        KeychainBridge.deleteMidPrefix(scopeTag: activeTag)
                    }
                    SandboxBackup.deleteAll()
                    NSLog("[OnDeviceAnisette] 🧹 已重置端内设备身份快照（全局槽 + 当前活跃账号槽）")
                }
                continuation.resume()
            }
        }
    }

    // MARK: - 专用队列原生句柄管理

    private static func normalizedEmail(_ email: String?) -> String? {
        guard let trimmed = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func releaseClientOnQueue(cacheKey: String) {
        if let existing = scopedClients.removeValue(forKey: cacheKey) {
            aauth_client_free(existing.handle)
        }
    }

    /// 仅当老单账号的 boundMachineID 与全局旧轨一致（或全局仅此 1 个且尚未绑定 MID）时才继承全局旧轨，
    /// 新添加的第二个账号绝不继承旧 client_info 快照，避免触发 -22410。
    private func shouldInheritGlobalLegacyIdentity(forEmail normalizedEmail: String) -> Bool {
        let record = AppleAccountStore.shared.record(forEmail: normalizedEmail)
        let boundMID = record?.boundMachineID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !boundMID.isEmpty,
           let legacyPrefix = KeychainBridge.loadMidPrefixReadOnly(scopeTag: nil),
           !legacyPrefix.isEmpty,
           boundMID.hasPrefix(legacyPrefix) {
            return true
        }
        let summaries = AppleAccountStore.shared.allSummaries()
        if boundMID.isEmpty && summaries.count == 1 && summaries[0].id == normalizedEmail {
            return true
        }
        return false
    }

    private func ensureClientOnQueue(
        normalizedEmail: String?,
        scopeTag: String?,
        cacheKey: String
    ) throws -> ScopedClient {
        if let existing = scopedClients[cacheKey] {
            return existing
        }

        let stateAccount = KeychainBridge.stateAccount(for: scopeTag)
        let keyAccount = KeychainBridge.keyAccount(for: scopeTag)
        let stateStoreKey = KeychainBridge.storeKey(for: stateAccount)
        let keyStoreKey = KeychainBridge.storeKey(for: keyAccount)

        let allowLegacy = (scopeTag == nil)
        let stateStatus = SecureStore.readStatus(for: stateStoreKey)
        let keyStatus = SecureStore.readStatus(for: keyStoreKey)
        if stateStatus == errSecInteractionNotAllowed || keyStatus == errSecInteractionNotAllowed {
            throw ProviderError.keychainError(errSecInteractionNotAllowed)
        }
        if allowLegacy {
            let legacyStateStatus = KeychainBridge.legacyReadStatus(account: KeychainBridge.stateAccount)
            let legacyKeyStatus = KeychainBridge.legacyReadStatus(account: KeychainBridge.keyAccount)
            if legacyStateStatus == errSecInteractionNotAllowed || legacyKeyStatus == errSecInteractionNotAllowed {
                throw ProviderError.keychainError(errSecInteractionNotAllowed)
            }
        }

        // 1. 优先从本作用域 Keychain 加密快照恢复
        if let encryptedState = KeychainBridge.load(account: stateAccount, allowLegacyFallback: allowLegacy) {
            let keychainKey = KeychainBridge.load(account: keyAccount, allowLegacyFallback: allowLegacy)
            if keychainKey == nil {
                let currentKeyStatus = SecureStore.readStatus(for: keyStoreKey)
                if currentKeyStatus != errSecItemNotFound && currentKeyStatus != errSecSuccess {
                    throw ProviderError.keychainError(currentKeyStatus)
                }
                if allowLegacy {
                    let currentLegacyKeyStatus = KeychainBridge.legacyReadStatus(account: KeychainBridge.keyAccount)
                    if currentLegacyKeyStatus != errSecItemNotFound && currentLegacyKeyStatus != errSecSuccess {
                        throw ProviderError.keychainError(currentLegacyKeyStatus)
                    }
                }
            }
            do {
                let plainState = try decryptState(encryptedState, key: keychainKey, scopeTag: scopeTag)
                let restored = try Self.createNativeClient(initialState: plainState)
                let client = ScopedClient(handle: restored, isProvisioned: true)
                self.scopedClients[cacheKey] = client
                let scopeDesc = scopeTag != nil ? "账号槽(\(scopeTag!))" : "全局槽"
                NSLog("[OnDeviceAnisette] 🔐 已从 Keychain 加密快照恢复端内身份 [%@]（%d 字节）", scopeDesc, encryptedState.count)
                return client
            } catch let providerError as ProviderError {
                if case .keychainError = providerError {
                    throw providerError
                }
                NSLog("[OnDeviceAnisette] ⚠️ Keychain 加密快照恢复失败（%@），清理损坏快照并重建身份", providerError.localizedDescription)
                KeychainBridge.delete(account: stateAccount, includeLegacy: allowLegacy)
                KeychainBridge.delete(account: keyAccount, includeLegacy: allowLegacy)
                KeychainBridge.deleteMidPrefix(scopeTag: scopeTag)
            } catch {
                NSLog("[OnDeviceAnisette] ⚠️ Keychain 加密快照恢复失败（%@），清理损坏快照并重建身份", error.localizedDescription)
                KeychainBridge.delete(account: stateAccount, includeLegacy: allowLegacy)
                KeychainBridge.delete(account: keyAccount, includeLegacy: allowLegacy)
                KeychainBridge.deleteMidPrefix(scopeTag: scopeTag)
            }
        }

        // 2. 老单账号平滑迁移：仅当确认该账号绑定了全局旧轨 MID（或全局仅此 1 个账号且未绑定）且未被本进程拒绝时，复制到独立槽
        let rejectedPrefixes = scopeTag.flatMap { self.rejectedMidPrefixesByScope[$0] } ?? []
        if let scopeTag, let normalizedEmail, shouldInheritGlobalLegacyIdentity(forEmail: normalizedEmail) {
            let legacyPrefix = KeychainBridge.loadMidPrefixReadOnly(scopeTag: nil)
            if legacyPrefix.map({ !rejectedPrefixes.contains($0) }) ?? true,
               let legacyEnc = KeychainBridge.loadReadOnly(account: KeychainBridge.stateAccount, allowLegacyFallback: true),
               let legacyKey = KeychainBridge.loadReadOnly(account: KeychainBridge.keyAccount, allowLegacyFallback: true),
               legacyKey.count == 32 {
                do {
                    let plainState = try decryptState(legacyEnc, key: legacyKey, scopeTag: nil)
                    let restored = try Self.createNativeClient(initialState: plainState)
                    try KeychainBridge.save(legacyKey, account: keyAccount, includeLegacyDelete: false)
                    try KeychainBridge.save(legacyEnc, account: stateAccount, includeLegacyDelete: false)
                    if let legacyPrefix {
                        KeychainBridge.saveMidPrefix(legacyPrefix, scopeTag: scopeTag)
                    }
                    let client = ScopedClient(handle: restored, isProvisioned: true)
                    self.scopedClients[cacheKey] = client
                    NSLog("[OnDeviceAnisette] 🔄 已将老账号匹配的全局旧轨快照平滑复制至独立槽(%@)", scopeTag)
                    return client
                } catch {
                    NSLog("[OnDeviceAnisette] ⚠️ 继承全局旧轨快照失败（%@），将直接激活新身份", error.localizedDescription)
                }
            }
        }

        // 2.5 同机已验证可用身份复用：如真实 Mac 允许多 Apple ID 共用同一受信任设备硬件身份，
        //     避免为老账号从零激活新身份撞上 Apple -29004 / -332000 限流；复制到独立槽后互不干扰销毁。
        if let scopeTag, let normalizedEmail {
            let peerCandidates = AppleAccountStore.shared.allSummaries().filter {
                $0.id != normalizedEmail && $0.hasGrandSlamTicket
            }
            for peer in peerCandidates {
                guard let peerTag = KeychainBridge.scopeTag(for: peer.id) else { continue }
                let peerPrefix = KeychainBridge.loadMidPrefixReadOnly(scopeTag: peerTag)
                if let peerPrefix, rejectedPrefixes.contains(peerPrefix) { continue }
                guard let peerEnc = KeychainBridge.loadReadOnly(account: KeychainBridge.stateAccount(for: peerTag), allowLegacyFallback: false),
                      let peerKey = KeychainBridge.loadReadOnly(account: KeychainBridge.keyAccount(for: peerTag), allowLegacyFallback: false),
                      peerKey.count == 32 else {
                    continue
                }
                do {
                    let plainState = try decryptState(peerEnc, key: peerKey, scopeTag: peerTag)
                    let restored = try Self.createNativeClient(initialState: plainState)
                    try KeychainBridge.save(peerKey, account: keyAccount, includeLegacyDelete: false)
                    try KeychainBridge.save(peerEnc, account: stateAccount, includeLegacyDelete: false)
                    if let peerPrefix, !peerPrefix.isEmpty {
                        KeychainBridge.saveMidPrefix(peerPrefix, scopeTag: scopeTag)
                    }
                    let client = ScopedClient(handle: restored, isProvisioned: true)
                    self.scopedClients[cacheKey] = client
                    NSLog("[OnDeviceAnisette] 🤝 复用同机已验证可用的端内设备身份 [来源: %@ -> 账号槽(%@), MID 前缀: %@…]", peer.email, scopeTag, peerPrefix ?? "未知")
                    return client
                } catch {
                    NSLog("[OnDeviceAnisette] ⚠️ 复用同机身份(%@)失败（%@），继续尝试下一个候选", peer.email, error.localizedDescription)
                }
            }
        }

        let fresh = try Self.createNativeClient(initialState: nil)
        let client = ScopedClient(handle: fresh, isProvisioned: false)
        self.scopedClients[cacheKey] = client
        return client
    }

    private func persistEncryptedStateOnQueue(handle: OpaquePointer, midPrefix: String, scopeTag: String?) throws {
        let plainState = try Self.readClientBuffer { out in
            aauth_client_state(handle, out)
        }
        let key = try Self.loadOrCreateEncryptionKey(scopeTag: scopeTag)
        let encrypted = try Self.encryptState(plainState, key: key)

        let includeLegacy = (scopeTag == nil)
        try KeychainBridge.save(key, account: KeychainBridge.keyAccount(for: scopeTag), includeLegacyDelete: includeLegacy)
        try KeychainBridge.save(encrypted, account: KeychainBridge.stateAccount(for: scopeTag), includeLegacyDelete: includeLegacy)
        KeychainBridge.saveMidPrefix(midPrefix, scopeTag: scopeTag)
        if includeLegacy {
            SandboxBackup.deleteAll()
        }
        let scopeDesc = scopeTag != nil ? "账号槽(\(scopeTag!))" : "全局槽"
        NSLog("[OnDeviceAnisette] 💾 端内加密状态快照已写入 Keychain [%@]（%d 字节，MID 前缀: %@…）", scopeDesc, encrypted.count, midPrefix)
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

    private static func loadOrCreateEncryptionKey(scopeTag: String? = nil) throws -> Data {
        let keyAccount = KeychainBridge.keyAccount(for: scopeTag)
        let keyStoreKey = KeychainBridge.storeKey(for: keyAccount)
        let allowLegacy = (scopeTag == nil)
        if SecureStore.readStatus(for: keyStoreKey) == errSecInteractionNotAllowed ||
            (allowLegacy && KeychainBridge.legacyReadStatus(account: KeychainBridge.keyAccount) == errSecInteractionNotAllowed) {
            throw ProviderError.keychainError(errSecInteractionNotAllowed)
        }
        if let existing = KeychainBridge.load(account: keyAccount, allowLegacyFallback: allowLegacy), existing.count == 32 {
            return existing
        }
        let key = try readClientBuffer { out in
            aauth_client_generate_session_key(out)
        }
        try KeychainBridge.save(key, account: keyAccount, includeLegacyDelete: allowLegacy)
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

    private func decryptState(_ encrypted: Data, key explicitKey: Data? = nil, scopeTag: String? = nil) throws -> Data {
        let resolvedKey: Data? = {
            if let explicitKey, explicitKey.count == 32 {
                return explicitKey
            }
            let allowLegacy = (scopeTag == nil)
            if let kcKey = KeychainBridge.load(account: KeychainBridge.keyAccount(for: scopeTag), allowLegacyFallback: allowLegacy), kcKey.count == 32 {
                return kcKey
            }
            return nil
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
    if !headersJSONData.isEmpty {
        if let headerDict = try? JSONDecoder().decode([String: String].self, from: headersJSONData) {
            request.allHTTPHeaderFields = headerDict
        } else if let pairs = try? JSONSerialization.jsonObject(with: headersJSONData) as? [[String]] {
            for pair in pairs where pair.count == 2 {
                request.addValue(pair[1], forHTTPHeaderField: pair[0])
            }
        } else {
            NSLog("[OnDeviceAnisette] ❌ headers_json 解码失败 (host: %@)", host)
            return -1
        }
    }
    if let bodyPtr = input.pointee.body, input.pointee.body_size > 0 {
        request.httpBody = Data(bytes: bodyPtr, count: input.pointee.body_size)
    }
    // 显式关闭连接复用，减少 gsa.apple.com 主动断开 keep-alive 导致的 URLError -1005
    request.setValue("close", forHTTPHeaderField: "Connection")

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
        // 按 client_c_api.h 契约：返回错误时库侧会回收已分配的 output buffer，调用方不得重复释放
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
    private static let lookupCacheLock = NSLock()
    private static var cachedLookupBag: (url: String, expiresAt: Date, response: Response)?
    private static let lookupCacheTTL: TimeInterval = 300

    private static func isCacheableLookup(_ request: URLRequest) -> Bool {
        guard (request.httpMethod ?? "GET").uppercased() == "GET",
              let url = request.url,
              url.host?.lowercased() == "gsa.apple.com",
              url.path == "/grandslam/GsService2/lookup" else {
            return false
        }
        return true
    }

    static func send(_ request: URLRequest) async throws -> Response {
        let cacheableLookup = isCacheableLookup(request)
        if cacheableLookup, let key = request.url?.absoluteString {
            lookupCacheLock.lock()
            let hit = cachedLookupBag
            lookupCacheLock.unlock()
            if let hit, hit.url == key, hit.expiresAt > Date() {
                return hit.response
            }
        }

        let retryableCodes: Set<URLError.Code> = [
            .networkConnectionLost,
            .timedOut,
            .cannotConnectToHost,
            .dnsLookupFailed,
            .secureConnectionFailed
        ]
        let retryDelaysNs: [UInt64] = [250_000_000, 600_000_000, 1_200_000_000]
        var lastError: Error?

        for attempt in 0...retryDelaysNs.count {
            try Task.checkCancellation()
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.httpMaximumConnectionsPerHost = 1
            config.httpShouldSetCookies = false
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 25

            let session = URLSession(configuration: config, delegate: RedirectRefuser(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            do {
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
                let response = Response(status: http.statusCode, body: data, headers: headers)
                if cacheableLookup, http.statusCode == 200, !data.isEmpty, let key = request.url?.absoluteString {
                    lookupCacheLock.lock()
                    cachedLookupBag = (url: key, expiresAt: Date().addingTimeInterval(lookupCacheTTL), response: response)
                    lookupCacheLock.unlock()
                }
                return response
            } catch let urlErr as URLError where retryableCodes.contains(urlErr.code) && attempt < retryDelaysNs.count {
                lastError = urlErr
                NSLog("[OnDeviceAnisette] ⚠️ HTTPS 瞬断 (code=%ld, attempt=%d/%d)，退避重试...",
                      urlErr.code.rawValue, attempt + 1, retryDelaysNs.count + 1)
                try await Task.sleep(nanoseconds: retryDelaysNs[attempt])
                continue
            } catch {
                throw error
            }
        }
        throw lastError ?? OnDeviceAnisetteProvider.ProviderError.invalidResponse("HTTPS 请求重试耗尽")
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

// MARK: - Keychain 单轨存取（第 0/1 批 hotd0g：统一走 SecureStore 私有组，AFU-ThisDeviceOnly）

private enum KeychainBridge {
    static let stateAccount = "device-state-v1"
    static let keyAccount = "device-state-key-v1"
    static let stateStoreKey = "gnoix_ondevice_anisette_state_v1"
    static let keyStoreKey = "gnoix_ondevice_anisette_key_v1"
    private static let midPrefixStoreKey = "gnoix_ondevice_mid_prefix_v1"
    private static let midPrefixDefaultsKey = "gnoix_ondevice_anisette_mid_prefix"

    // 旧版直写 Keychain（默认组、固定 service）仅用于升级迁移读取，迁移后删除
    private static let legacyService = "cn.oily.gnoix.anisette.ondevice"

    static func scopeTag(for email: String?) -> String? {
        guard let normalized = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty,
              let data = normalized.data(using: .utf8) else {
            return nil
        }
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_SHA256(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func stateAccount(for scopeTag: String?) -> String {
        guard let scopeTag, !scopeTag.isEmpty else { return stateAccount }
        return "\(stateAccount)-\(scopeTag)"
    }

    static func keyAccount(for scopeTag: String?) -> String {
        guard let scopeTag, !scopeTag.isEmpty else { return keyAccount }
        return "\(keyAccount)-\(scopeTag)"
    }

    static func midPrefixKey(for scopeTag: String?) -> String {
        guard let scopeTag, !scopeTag.isEmpty else { return midPrefixStoreKey }
        return "\(midPrefixStoreKey)_\(scopeTag)"
    }

    static func storeKey(for account: String) -> String {
        if account == stateAccount { return stateStoreKey }
        if account == keyAccount { return keyStoreKey }
        return "gnoix_ondevice_\(account)"
    }

    static func save(_ data: Data, account: String, includeLegacyDelete: Bool = true) throws {
        let key = storeKey(for: account)
        let b64 = data.base64EncodedString()
        let ok = SecureStore.setVerified(b64, for: key)
        guard ok, let readBack = SecureStore.value(for: key), readBack == b64 else {
            // 若设备锁定，保留旧值并上抛 interactionNotAllowed
            let status = SecureStore.readStatus(for: key)
            throw OnDeviceAnisetteProvider.ProviderError.keychainError(status == errSecSuccess ? errSecNotAvailable : status)
        }
        if includeLegacyDelete {
            deleteLegacy(account: account)
        }
    }

    static func loadReadOnly(account: String, allowLegacyFallback: Bool = true) -> Data? {
        let key = storeKey(for: account)
        if let b64 = SecureStore.value(for: key), let data = Data(base64Encoded: b64) {
            return data
        }
        return allowLegacyFallback ? loadLegacy(account: account) : nil
    }

    static func load(account: String, allowLegacyFallback: Bool = true) -> Data? {
        let key = storeKey(for: account)
        if let b64 = SecureStore.value(for: key), let data = Data(base64Encoded: b64) {
            return data
        }
        guard allowLegacyFallback else { return nil }
        // 升级迁移：读取旧版直写 Keychain 条目，写入私有组并回读验证后删旧
        if let legacy = loadLegacy(account: account) {
            let b64 = legacy.base64EncodedString()
            let ok = SecureStore.setVerified(b64, for: key)
            if ok, let rb = SecureStore.value(for: key), rb == b64 {
                deleteLegacy(account: account)
                NSLog("[OnDeviceAnisette] ✅ 旧端内快照已迁移至 Keychain 私有组")
                return legacy
            }
            // 迁移失败保留旧读回退，绝不丢凭据
            NSLog("[OnDeviceAnisette] ⚠️ 旧端内快照迁移私有组失败，保留旧条目回退读")
            return legacy
        }
        return nil
    }

    static func delete(account: String, includeLegacy: Bool = true) {
        SecureStore.removeValue(for: storeKey(for: account))
        if includeLegacy {
            deleteLegacy(account: account)
        }
    }

    static func saveMidPrefix(_ prefix: String, scopeTag: String? = nil) {
        SecureStore.set(prefix, for: midPrefixKey(for: scopeTag))
        if scopeTag == nil {
            UserDefaults.standard.removeObject(forKey: midPrefixDefaultsKey)
        }
    }

    static func loadMidPrefixReadOnly(scopeTag: String? = nil) -> String? {
        if let v = SecureStore.value(for: midPrefixKey(for: scopeTag)), !v.isEmpty {
            return v
        }
        if scopeTag == nil, let legacy = UserDefaults.standard.string(forKey: midPrefixDefaultsKey), !legacy.isEmpty {
            return legacy
        }
        return nil
    }

    static func loadMidPrefix(scopeTag: String? = nil) -> String? {
        let key = midPrefixKey(for: scopeTag)
        if let v = SecureStore.value(for: key), !v.isEmpty {
            if scopeTag == nil, UserDefaults.standard.object(forKey: midPrefixDefaultsKey) != nil {
                UserDefaults.standard.removeObject(forKey: midPrefixDefaultsKey)
            }
            return v
        }
        if scopeTag == nil, let legacy = UserDefaults.standard.string(forKey: midPrefixDefaultsKey), !legacy.isEmpty {
            if SecureStore.setVerified(legacy, for: key) {
                UserDefaults.standard.removeObject(forKey: midPrefixDefaultsKey)
            }
            return legacy
        }
        return nil
    }

    static func deleteMidPrefix(scopeTag: String? = nil) {
        SecureStore.removeValue(for: midPrefixKey(for: scopeTag))
        if scopeTag == nil {
            UserDefaults.standard.removeObject(forKey: midPrefixDefaultsKey)
        }
    }

    static func legacyReadStatus(account: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecReturnAttributes as String: false,
            kSecReturnData as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        return SecItemCopyMatching(query as CFDictionary, nil)
    }

    private static func loadLegacy(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecInteractionNotAllowed {
            NSLog("[OnDeviceAnisette] ⚠️ Keychain 锁定，跳过旧端内快照迁移读取")
            return nil
        }
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    private static func deleteLegacy(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - 旧版沙盒备份清理（第 0 批 hotd0g：删除 state.enc/state.key 轨，不再读写）

private enum SandboxBackup {
    private static var directoryURL: URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("GnoixAuth", isDirectory: true)
            .appendingPathComponent("ondevice_anisette", isDirectory: true)
    }

    static func deleteAll() {
        guard let dir = directoryURL else { return }
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.path) {
            try? fm.removeItem(at: dir)
        }
        for name in ["state.enc", "state.key", "mid_prefix.txt"] {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }
}
