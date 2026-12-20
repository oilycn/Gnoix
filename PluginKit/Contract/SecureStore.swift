import Foundation
import Security

#if targetEnvironment(macCatalyst)
import CryptoKit
#endif

/// 宿主私有 Keychain 存储。
///
/// 第 1 批 hotd0g 防御：
/// - 所有条目显式写入宿主私有 access group：`<AppIdentifierPrefix>cn.oily.gnoix.private`；
/// - 统一使用 `AfterFirstUnlockThisDeviceOnly`（可后台续签、不同步 iCloud、不随备份迁移）；
/// - 旧版本条目留在默认 access group，读取时懒迁移：读旧组 → 写新组 → 回读验证 → 删旧；
///   任一步失败保留旧读回退并写日志，绝不丢凭据；`errSecInteractionNotAllowed` 绝不当作不存在删除。
public enum SecureStore {
    private static let service = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"

    /// 私有 access group 后缀，与 Gnoix.entitlements 中的 $(AppIdentifierPrefix)cn.oily.gnoix.private 对齐。
    public static let privateAccessGroupSuffix = "cn.oily.gnoix.private"

    private static let groupLock = NSLock()
    private static var cachedPrivateGroup: String?
    private static var didResolvePrivateGroup = false
    /// 运行时发现当前签名未授权私有组后，本进程内直接回退默认组，避免每次读写重复失败刷日志
    private static var privateGroupUnavailable = false
    private static let missingEntitlementStatus: OSStatus = -34018

    /// 运行时解析宿主私有 Keychain access group（从 embedded.mobileprovision 读取 TeamIdentifier 作为 AppIdentifierPrefix）。
    public static var privateAccessGroup: String? {
        groupLock.lock()
        defer { groupLock.unlock() }
        if privateGroupUnavailable { return nil }
        if didResolvePrivateGroup { return cachedPrivateGroup }
        didResolvePrivateGroup = true
        cachedPrivateGroup = resolvePrivateAccessGroup()
        return cachedPrivateGroup
    }

    @discardableResult
    private static func markPrivateGroupUnavailableIfNeeded(_ status: OSStatus) -> Bool {
        guard status == missingEntitlementStatus else { return false }
        groupLock.lock()
        defer { groupLock.unlock() }
        if !privateGroupUnavailable {
            privateGroupUnavailable = true
            NSLog("[SecureStore] ⚠️ 当前签名/描述文件未授权宿主私有 Keychain 组，已回退默认组（本进程不再重复尝试私有组）")
        }
        return true
    }

    private static var isPrivateGroupUnavailable: Bool {
        groupLock.lock()
        defer { groupLock.unlock() }
        return privateGroupUnavailable
    }

    private static func resolvePrivateAccessGroup() -> String? {
        let candidateURLs: [URL?] = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Optional(Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision"))
        ]
        for case let url? in candidateURLs {
            guard FileManager.default.fileExists(atPath: url.path),
                  let data = try? Data(contentsOf: url),
                  let xmlStart = "<?xml".data(using: .utf8),
                  let xmlEnd = "</plist>".data(using: .utf8),
                  let startRange = data.range(of: xmlStart),
                  let endRange = data.range(of: xmlEnd, options: .backwards, in: startRange.lowerBound..<data.count) else {
                continue
            }
            let plistData = data.subdata(in: startRange.lowerBound..<endRange.upperBound)
            guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
                  let teamIDs = plist["TeamIdentifier"] as? [String],
                  let teamID = teamIDs.first,
                  !teamID.isEmpty else {
                continue
            }
            return "\(teamID).\(privateAccessGroupSuffix)"
        }
        return nil
    }

    private static let accessibility: CFString = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    // MARK: - 对外 API

    /// 旧版 ABI 兼容签名（返回 Void，外部已编译插件依赖该 Swift mangled symbol，禁止改变签名/返回类型）。
    public static func set(_ value: String?, for key: String) {
        _ = setVerified(value, for: key, accessGroup: privateAccessGroup)
    }

    /// 显式指定 access group 写入（旧版 ABI 兼容 Void 版本）。
    public static func set(_ value: String?, for key: String, accessGroup: String?) {
        _ = setVerified(value, for: key, accessGroup: accessGroup)
    }

    /// 写入并返回是否成功（新增 API，供宿主内部需要校验结果的调用方使用）。
    @discardableResult
    public static func setVerified(_ value: String?, for key: String) -> Bool {
        setVerified(value, for: key, accessGroup: privateAccessGroup)
    }

    @discardableResult
    public static func setVerified(_ value: String?, for key: String, accessGroup: String?) -> Bool {
        #if targetEnvironment(macCatalyst)
        // Mac Catalyst 版 ad-hoc 签名不一定有可用的 Keychain access group。
        // 文件分支改为 AES-GCM 加密，并使用串行队列保证读改写原子性。
        queue.sync {
            setFileValue(value, for: key)
        }
        return true
        #else
        guard let value, !value.isEmpty else {
            removeValue(for: key)
            return true
        }
        guard let data = value.data(using: .utf8) else { return false }

        if let group = accessGroup {
            let status = writeItem(data: data, for: key, accessGroup: group)
            if status == errSecSuccess {
                // 清理旧默认组副本，避免双写残留
                deleteItem(for: key, accessGroup: nil)
                return true
            }
            if status == errSecInteractionNotAllowed {
                NSLog("[SecureStore] ⚠️ Keychain 锁定（errSecInteractionNotAllowed）无法写入私有组 key=%@，保留旧数据", key)
                return false
            }
            if !markPrivateGroupUnavailableIfNeeded(status) {
                NSLog("[SecureStore] ⚠️ 私有组写入失败 key=%@ group=%@ status=%d，回退默认组", key, group, Int(status))
            }
        }

        let legacyStatus = writeItem(data: data, for: key, accessGroup: nil)
        if legacyStatus != errSecSuccess {
            NSLog("[SecureStore] ⚠️ Keychain 写入失败 key=%@ status=%d", key, Int(legacyStatus))
            return false
        }
        return true
        #endif
    }

    /// 查询读取状态（用于调用方区分「条目不存在」与「设备锁定 errSecInteractionNotAllowed」）。
    public static func readStatus(for key: String) -> OSStatus {
        #if targetEnvironment(macCatalyst)
        return fileValues()[key] != nil ? errSecSuccess : errSecItemNotFound
        #else
        if let group = privateAccessGroup {
            let (status, data) = readItem(for: key, accessGroup: group)
            if status == errSecSuccess, data != nil { return errSecSuccess }
            if status == errSecInteractionNotAllowed { return status }
            _ = markPrivateGroupUnavailableIfNeeded(status)
            let (legacyStatus, legacyData) = readItem(for: key, accessGroup: nil)
            if legacyStatus == errSecSuccess, legacyData != nil { return legacyStatus }
            if legacyStatus == errSecItemNotFound {
                return status == missingEntitlementStatus ? errSecItemNotFound : status
            }
            return legacyStatus
        }
        let (status, _) = readItem(for: key, accessGroup: nil)
        return status
        #endif
    }

    public static func value(for key: String) -> String? {
        value(for: key, accessGroup: privateAccessGroup)
    }

    public static func value(for key: String, accessGroup: String?) -> String? {
        #if targetEnvironment(macCatalyst)
        return queue.sync {
            fileValues()[key]
        }
        #else
        if let group = accessGroup {
            let (status, data) = readItem(for: key, accessGroup: group)
            if status == errSecSuccess, let data {
                return String(data: data, encoding: .utf8)
            }
            if status == errSecInteractionNotAllowed {
                NSLog("[SecureStore] ⚠️ Keychain 锁定（errSecInteractionNotAllowed），拒绝判定 key=%@ 不存在", key)
                return nil
            }
            let missingEntitlement = markPrivateGroupUnavailableIfNeeded(status)
            // 新组缺失或读取失败：回退旧默认组读取并尝试懒迁移
            let (legacyStatus, legacyData) = readItem(for: key, accessGroup: nil)
            if legacyStatus == errSecInteractionNotAllowed {
                NSLog("[SecureStore] ⚠️ 旧组 Keychain 锁定（errSecInteractionNotAllowed），暂不迁移 key=%@", key)
                return nil
            }
            guard legacyStatus == errSecSuccess, let legacyData,
                  let legacyValue = String(data: legacyData, encoding: .utf8) else {
                return nil
            }
            if missingEntitlement || isPrivateGroupUnavailable {
                return legacyValue
            }
            let migrated = migrateLegacyData(legacyData, for: key, to: group)
            if migrated {
                NSLog("[SecureStore] ✅ 已迁移旧 Keychain 条目到私有组 key=%@", key)
            } else if !isPrivateGroupUnavailable {
                NSLog("[SecureStore] ⚠️ Keychain 条目迁移失败，保留旧组回退读 key=%@", key)
            }
            return legacyValue
        }

        let (status, data) = readItem(for: key, accessGroup: nil)
        if status == errSecInteractionNotAllowed {
            NSLog("[SecureStore] ⚠️ Keychain 锁定（errSecInteractionNotAllowed），拒绝判定 key=%@ 不存在", key)
            return nil
        }
        guard status == errSecSuccess, let data else { return nil }
        return String(data: data, encoding: .utf8)
        #endif
    }

    public static func removeValue(for key: String) {
        #if targetEnvironment(macCatalyst)
        queue.sync {
            setFileValue(nil, for: key)
        }
        #else
        if let group = privateAccessGroup {
            deleteItem(for: key, accessGroup: group)
        }
        deleteItem(for: key, accessGroup: nil)
        #endif
    }

    // MARK: - Keychain 底层

    private static func baseQuery(for key: String, accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private static func readItem(for key: String, accessGroup: String?) -> (OSStatus, Data?) {
        var query = baseQuery(for: key, accessGroup: accessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return (status, nil) }
        return (status, item as? Data)
    }

    private static func writeItem(data: Data, for key: String, accessGroup: String?) -> OSStatus {
        let query = baseQuery(for: key, accessGroup: accessGroup)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessibility
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return errSecSuccess
        }
        if updateStatus != errSecItemNotFound && updateStatus != errSecInteractionNotAllowed {
            // 其他错误也尝试 Add（例如历史条目属性差异导致 Update 失败）
        }
        var insertQuery = query
        insertQuery[kSecValueData as String] = data
        insertQuery[kSecAttrAccessible as String] = accessibility
        let addStatus = SecItemAdd(insertQuery as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            SecItemDelete(query as CFDictionary)
            return SecItemAdd(insertQuery as CFDictionary, nil)
        }
        return addStatus
    }

    private static func deleteItem(for key: String, accessGroup: String?) {
        let query = baseQuery(for: key, accessGroup: accessGroup)
        let status = SecItemDelete(query as CFDictionary)
        if status == missingEntitlementStatus {
            _ = markPrivateGroupUnavailableIfNeeded(status)
            return
        }
        if status != errSecSuccess && status != errSecItemNotFound && status != errSecInteractionNotAllowed {
            NSLog("[SecureStore] ⚠️ Keychain 删除失败 key=%@ status=%d", key, Int(status))
        }
    }

    /// 读旧组 → 写新组 → 回读验证 → 删旧。任何一步失败都不删旧条目。
    private static func migrateLegacyData(_ data: Data, for key: String, to group: String) -> Bool {
        let writeStatus = writeItem(data: data, for: key, accessGroup: group)
        if writeStatus == missingEntitlementStatus {
            _ = markPrivateGroupUnavailableIfNeeded(writeStatus)
        }
        guard writeStatus == errSecSuccess else { return false }
        let (readStatus, readBack) = readItem(for: key, accessGroup: group)
        guard readStatus == errSecSuccess, readBack == data else { return false }
        deleteItem(for: key, accessGroup: nil)
        return true
    }

    #if targetEnvironment(macCatalyst)
    // MARK: - Catalyst 加密文件存储

    private struct Envelope: Codable {
        let version: Int
        let nonce: Data
        let ciphertext: Data
        let tag: Data
    }

    private static let queue = DispatchQueue(label: "cn.oily.gnoix.securestore", qos: .utility)
    private static var cache: [String: String]?
    private static var cachedKey: SymmetricKey?
    private static let keychainService = service + ".secure-store-master"
    private static let keychainAccount = "master"

    private static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("GnoixMac", isDirectory: true)
            .appendingPathComponent("secure-store.json")
    }

    private static var keyFileURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("secure-store.key")
    }

    private static func fileValues() -> [String: String] {
        if let cache {
            return cache
        }
        let values = loadValuesFromDisk()
        cache = values
        return values
    }

    private static func loadValuesFromDisk() -> [String: String] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return [:]
        }
        do {
            let data = try Data(contentsOf: fileURL)

            if let envelope = try? JSONDecoder().decode(Envelope.self, from: data) {
                return try decrypt(envelope)
            }

            // 兼容上一版明文 JSON：读取成功后立即重写为加密格式。
            if let legacy = try? JSONDecoder().decode([String: String].self, from: data) {
                persist(legacy)
                return legacy
            }

            throw NSError(
                domain: "SecureStore",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "secure-store.json 格式无法识别"]
            )
        } catch {
            NSLog("[SecureStore] ⚠️ 读取加密存储失败：%@", error.localizedDescription)
            backupCorruptFile()
            return [:]
        }
    }

    private static func setFileValue(_ value: String?, for key: String) {
        var values = fileValues()
        if let value, !value.isEmpty {
            values[key] = value
        } else {
            values.removeValue(forKey: key)
        }
        cache = values
        persist(values)
    }

    private static func persist(_ values: [String: String]) {
        guard let key = masterKey() else {
            NSLog("[SecureStore] ⚠️ 无法取得加密主密钥，本次写入已放弃")
            return
        }
        do {
            let plaintext = try JSONEncoder().encode(values)
            let sealed = try AES.GCM.seal(plaintext, using: key)
            let nonceData = sealed.nonce.withUnsafeBytes { Data($0) }
            let envelope = Envelope(
                version: 1,
                nonce: nonceData,
                ciphertext: sealed.ciphertext,
                tag: sealed.tag
            )
            let encoded = try JSONEncoder().encode(envelope)

            guard ensureDirectory() else { return }
            try encoded.write(to: fileURL, options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
        } catch {
            NSLog("[SecureStore] ⚠️ 写入加密存储失败：%@", error.localizedDescription)
        }
    }

    private static func decrypt(_ envelope: Envelope) throws -> [String: String] {
        guard envelope.version == 1 else {
            throw NSError(
                domain: "SecureStore",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "不支持的存储版本 \(envelope.version)"]
            )
        }
        guard let key = masterKey() else {
            throw NSError(
                domain: "SecureStore",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "无法取得解密主密钥"]
            )
        }
        let nonce = try AES.GCM.Nonce(data: envelope.nonce)
        let box = try AES.GCM.SealedBox(
            nonce: nonce,
            ciphertext: envelope.ciphertext,
            tag: envelope.tag
        )
        let plaintext = try AES.GCM.open(box, using: key)
        return try JSONDecoder().decode([String: String].self, from: plaintext)
    }

    private static func masterKey() -> SymmetricKey? {
        if let cachedKey {
            return cachedKey
        }

        // 先读本地 key 文件：兼容已经使用文件分支的旧版本，避免升级后旧数据无法解密。
        if let data = readKeyFile(), data.count == 32 {
            let key = SymmetricKey(data: data)
            cachedKey = key
            return key
        }
        if let data = readKeychainKey(), data.count == 32 {
            let key = SymmetricKey(data: data)
            cachedKey = key
            return key
        }

        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        if writeKeychainKey(data) || writeKeyFile(data) {
            cachedKey = key
            return key
        }

        NSLog("[SecureStore] ⚠️ Keychain 与本地 key 文件均不可用，无法创建加密主密钥")
        return nil
    }

    private static func readKeyFile() -> Data? {
        guard let data = try? Data(contentsOf: keyFileURL), data.count == 32 else {
            return nil
        }
        return data
    }

    private static func writeKeyFile(_ data: Data) -> Bool {
        guard ensureDirectory() else { return false }
        do {
            try data.write(to: keyFileURL, options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: keyFileURL.path
            )
            return true
        } catch {
            NSLog("[SecureStore] ⚠️ 写入本地 key 文件失败：%@", error.localizedDescription)
            return false
        }
    }

    private static func readKeychainKey() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return data
    }

    private static func writeKeychainKey(_ data: Data) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        if SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecSuccess {
            return true
        }

        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
    }

    private static func ensureDirectory() -> Bool {
        let dir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: dir.path
            )
            return true
        } catch {
            NSLog("[SecureStore] ⚠️ 创建存储目录失败：%@", error.localizedDescription)
            return false
        }
    }

    private static func backupCorruptFile() {
        let backup = fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("secure-store.corrupt-\(Int(Date().timeIntervalSince1970)).json")
        try? FileManager.default.moveItem(at: fileURL, to: backup)
    }
    #endif
}
