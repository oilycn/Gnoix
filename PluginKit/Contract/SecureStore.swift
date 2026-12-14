import Foundation
import Security

#if targetEnvironment(macCatalyst)
import CryptoKit
#endif

public enum SecureStore {
    private static let service = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"

    public static func set(_ value: String?, for key: String) {
        #if targetEnvironment(macCatalyst)
        // Mac Catalyst 版 ad-hoc 签名不一定有可用的 Keychain access group。
        // 文件分支改为 AES-GCM 加密，并使用串行队列保证读改写原子性。
        queue.sync {
            setFileValue(value, for: key)
        }
        #else
        guard let value, !value.isEmpty else {
            removeValue(for: key)
            return
        }

        guard let data = value.data(using: .utf8) else { return }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        var insertQuery = query
        insertQuery[kSecValueData as String] = data
        insertQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(insertQuery as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            SecItemDelete(query as CFDictionary)
            let retryStatus = SecItemAdd(insertQuery as CFDictionary, nil)
            if retryStatus != errSecSuccess {
                NSLog("[SecureStore] ⚠️ Keychain 重写失败 key=%@ status=%d", key, Int(retryStatus))
            }
        } else if addStatus != errSecSuccess {
            NSLog("[SecureStore] ⚠️ Keychain 写入失败 key=%@ updateStatus=%d addStatus=%d", key, Int(updateStatus), Int(addStatus))
        }
        #endif
    }

    public static func value(for key: String) -> String? {
        #if targetEnvironment(macCatalyst)
        return queue.sync {
            fileValues()[key]
        }
        #else
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return nil
        }
        return value
        #endif
    }

    public static func removeValue(for key: String) {
        #if targetEnvironment(macCatalyst)
        queue.sync {
            setFileValue(nil, for: key)
        }
        #else
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
        #endif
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
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        if SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecSuccess {
            return true
        }

        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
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
