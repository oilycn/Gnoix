import Foundation
import CryptoKit
import Security

/// 配置完整性存储（第 4 批 hotd0g 防御）。
///
/// 将 anisette 节点 / 商店源 / 加速节点等配置从 UserDefaults 明文 JSON 迁移为
/// Application Support 下带 HMAC-SHA256 的文件：
/// - HMAC 密钥为 32 字节随机值，存 Keychain 私有组（SecureStore，AFU-ThisDeviceOnly）；
/// - 文件保护等级 `.completeUntilFirstUserAuthentication`；
/// - 验签失败 / 文件被截断 → 记录日志、丢弃并回退默认配置；
/// - 旧 UserDefaults 配置仅在文件不存在时迁移：解码校验通过后写入签名文件并删除旧字段。
public enum SignedConfigStore {
    private static let hmacKeyName = "gnoix_signed_config_hmac_v1"
    private static let lock = NSLock()

    private struct Envelope: Codable {
        let version: Int
        let payload: String
        let mac: String
    }

    private static var directoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("GnoixConfig", isDirectory: true)
    }

    private static func fileURL(for name: String) -> URL {
        directoryURL.appendingPathComponent("\(name).signed.json")
    }

    public static func hasFile(name: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return FileManager.default.fileExists(atPath: fileURL(for: name).path)
    }

    /// 读取并验签；文件不存在或验签失败返回 nil（失败会记录日志）。
    public static func read(name: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return readLocked(name: name)
    }

    private static func readLocked(name: String) -> Data? {
        let url = fileURL(for: name)
        guard let raw = try? Data(contentsOf: url) else { return nil }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: raw) else {
            NSLog("[SignedConfig] ⚠️ 配置 %@ 格式损坏，已丢弃并回退默认配置", name)
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        guard envelope.version == 1,
              let payloadData = Data(base64Encoded: envelope.payload),
              let key = hmacKey() else {
            NSLog("[SignedConfig] ⚠️ 配置 %@ 版本/密钥异常，已丢弃并回退默认配置", name)
            return nil
        }
        let expected = hmacHex(name: name, payloadBase64: envelope.payload, key: key)
        guard constantTimeEquals(expected, envelope.mac) else {
            NSLog("[SignedConfig] ⚠️ 配置 %@ HMAC 验签失败，已丢弃并回退默认配置", name)
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return payloadData
    }

    /// 写入签名配置：目录/文件设置 UntilFirstUserAuthentication，写后回读验签。
    @discardableResult
    public static func write(name: String, data: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return writeLocked(name: name, data: data)
    }

    private static func writeLocked(name: String, data: Data) -> Bool {
        guard let key = hmacKey() else {
            NSLog("[SignedConfig] ⚠️ 无法取得 HMAC 密钥，配置 %@ 未写入", name)
            return false
        }
        let payloadB64 = data.base64EncodedString()
        let mac = hmacHex(name: name, payloadBase64: payloadB64, key: key)
        let envelope = Envelope(version: 1, payload: payloadB64, mac: mac)
        guard let encoded = try? JSONEncoder().encode(envelope) else { return false }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try? fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: directoryURL.path
            )
        } catch {
            // 模拟器 / 无保护环境不阻断写入
        }
        let url = fileURL(for: name)
        do {
            try encoded.write(to: url, options: [.atomic])
            try? fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        } catch {
            NSLog("[SignedConfig] ⚠️ 写入配置 %@ 失败：%@", name, error.localizedDescription)
            return false
        }
        guard let readBack = readLocked(name: name), readBack == data else {
            NSLog("[SignedConfig] ⚠️ 配置 %@ 回读校验失败", name)
            return false
        }
        return true
    }

    public static func remove(name: String) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: fileURL(for: name))
    }

    /// 读取配置；若新格式文件不存在，则从旧 UserDefaults 数据迁移（由调用方传入已解码校验的 Data 或原始 Data）。
    /// `validate` 返回 true 才写入签名文件并删除旧 UD 字段，迁移后不再回读旧字段。
    public static func loadMigratingLegacy(
        name: String,
        legacyUserDefaultsKey: String,
        validate: (Data) -> Bool
    ) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let url = fileURL(for: name)
        let exists = FileManager.default.fileExists(atPath: url.path)
        let legacyUD = UserDefaults.standard
        if exists {
            // commit 后残留的旧 UD 明文只清理，绝不回退读
            if legacyUD.object(forKey: legacyUserDefaultsKey) != nil {
                legacyUD.removeObject(forKey: legacyUserDefaultsKey)
            }
            return readLocked(name: name)
        }
        guard let legacyData = legacyUD.data(forKey: legacyUserDefaultsKey) else {
            return nil
        }
        guard validate(legacyData) else {
            NSLog("[SignedConfig] ⚠️ 旧配置 %@ 校验失败，丢弃回退默认配置", legacyUserDefaultsKey)
            legacyUD.removeObject(forKey: legacyUserDefaultsKey)
            return nil
        }
        if writeLocked(name: name, data: legacyData) {
            legacyUD.removeObject(forKey: legacyUserDefaultsKey)
            NSLog("[SignedConfig] ✅ 已将旧配置 %@ 迁移为 HMAC 签名文件 %@", legacyUserDefaultsKey, name)
            return legacyData
        }
        return nil
    }

    // MARK: - HMAC

    private static func hmacKey() -> SymmetricKey? {
        let status = SecureStore.readStatus(for: hmacKeyName)
        if status == errSecInteractionNotAllowed {
            NSLog("[SignedConfig] ⚠️ Keychain 锁定（errSecInteractionNotAllowed），拒绝判定 HMAC 密钥不存在或重新生成")
            return nil
        }
        let existing = SecureStore.value(for: hmacKeyName)
        if let b64 = existing {
            if let data = Data(base64Encoded: b64), data.count == 32 {
                return SymmetricKey(data: data)
            }
            NSLog("[SignedConfig] ⚠️ 已存在 HMAC 密钥但格式非法，拒绝覆盖重新生成")
            return nil
        }
        if status == errSecSuccess {
            NSLog("[SignedConfig] ⚠️ Keychain 报告 HMAC 密钥存在但读取失败，拒绝覆盖重新生成")
            return nil
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        }
        let data = Data(bytes)
        let b64 = data.base64EncodedString()
        let saved = SecureStore.setVerified(b64, for: hmacKeyName)
        guard saved,
              let readBack = SecureStore.value(for: hmacKeyName),
              Data(base64Encoded: readBack) == data else {
            NSLog("[SignedConfig] ⚠️ HMAC 密钥写入 Keychain 回读失败")
            return nil
        }
        return SymmetricKey(data: data)
    }

    private static func hmacHex(name: String, payloadBase64: String, key: SymmetricKey) -> String {
        let message = Data("v1|\(name)|\(payloadBase64)".utf8)
        let code = HMAC<SHA256>.authenticationCode(for: message, using: key)
        return code.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count, !a.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in a.indices { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}
