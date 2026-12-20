import Foundation
import CryptoKit
import Security
import Darwin
import GnoixPluginKit

/// Gnoix 本地加密保险库（第 2 批 hotd0g 防御）。
///
/// - KEK：随机 32 字节，存 Keychain 私有组（SecureStore，AFU-ThisDeviceOnly），回读验证；
/// - 每条记录独立随机 nonce 的 AES-256-GCM（CryptoKit），AAD 绑定用途字符串；
/// - 密文文件位于 Application Support/GnoixVault/records，文件保护 UntilFirstUserAuthentication；
/// - 写入状态机：生成/校验 KEK → 临时文件写入 → 原子 rename → 回读解密比对 SHA256 →
///   Keychain 写 commit 标记与 generation → 调用方删明文 → 回查清理。
/// - commit 标记保存在 Keychain，避免降级/投毒回退到明文轨。
public final class GnoixVault {
    public static let shared = GnoixVault()

    public enum VaultError: LocalizedError {
        case keyUnavailable
        case sealFailed
        case writeFailed
        case verifyFailed

        public var errorDescription: String? {
            switch self {
            case .keyUnavailable: return "Vault KEK 不可用"
            case .sealFailed: return "Vault 加密失败"
            case .writeFailed: return "Vault 写入失败"
            case .verifyFailed: return "Vault 回读校验失败"
            }
        }
    }

    private struct Envelope: Codable {
        let version: Int
        let nonce: Data
        let ciphertext: Data
        let tag: Data
    }

    private let kekKey = "gnoix_vault_kek_v1"
    private let commitMarkerKey = "gnoix_vault_commit_marker_v1"
    private let lock = NSLock()
    private var cachedKey: SymmetricKey?

    private init() {}

    // MARK: - 路径

    private var baseDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("GnoixVault", isDirectory: true)
    }

    private var recordsDirectory: URL {
        baseDirectory.appendingPathComponent("records", isDirectory: true)
    }

    private func recordURL(purpose: String) -> URL {
        let digest = SHA256.hash(data: Data(purpose.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return recordsDirectory.appendingPathComponent("\(name).vault")
    }

    // MARK: - KEK

    private func loadOrCreateKeyLocked() throws -> SymmetricKey {
        if let cachedKey { return cachedKey }
        let status = SecureStore.readStatus(for: kekKey)
        if status == errSecInteractionNotAllowed {
            NSLog("[GnoixVault] ⚠️ Keychain 锁定（errSecInteractionNotAllowed），拒绝判定 KEK 不存在或重新生成")
            throw VaultError.keyUnavailable
        }
        let existing = SecureStore.value(for: kekKey)
        if let b64 = existing {
            if let data = Data(base64Encoded: b64), data.count == 32 {
                let key = SymmetricKey(data: data)
                cachedKey = key
                return key
            }
            // 条目已存在但格式异常：绝不覆盖旧 KEK（覆盖会导致全部密文不可解）
            NSLog("[GnoixVault] ⚠️ 已存在 KEK 条目但格式非法，拒绝覆盖重新生成")
            throw VaultError.keyUnavailable
        }
        if status == errSecSuccess {
            NSLog("[GnoixVault] ⚠️ Keychain 报告 KEK 存在但读取失败，拒绝覆盖重新生成")
            throw VaultError.keyUnavailable
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw VaultError.keyUnavailable
        }
        let data = Data(bytes)
        let b64 = data.base64EncodedString()
        let saved = SecureStore.setVerified(b64, for: kekKey)
        guard saved,
              let readBack = SecureStore.value(for: kekKey),
              Data(base64Encoded: readBack) == data else {
            NSLog("[GnoixVault] ⚠️ KEK 写入 Keychain 回读验证失败")
            throw VaultError.keyUnavailable
        }
        let key = SymmetricKey(data: data)
        cachedKey = key
        NSLog("[GnoixVault] 🔐 已生成并验证新的 Vault KEK")
        return key
    }

    // MARK: - 读写

    public func exists(purpose: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return FileManager.default.fileExists(atPath: recordURL(purpose: purpose).path)
    }

    /// 读取并解密记录；不存在或验签/解密失败返回 nil（失败写日志）。
    public func read(purpose: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return readLocked(purpose: purpose)
    }

    private func readLocked(purpose: String) -> Data? {
        let url = recordURL(purpose: purpose)
        guard let raw = try? Data(contentsOf: url) else { return nil }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: raw), envelope.version == 1 else {
            NSLog("[GnoixVault] ⚠️ 记录 %@ 格式损坏", purpose)
            return nil
        }
        do {
            let key = try loadOrCreateKeyLocked()
            let nonce = try AES.GCM.Nonce(data: envelope.nonce)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: envelope.ciphertext, tag: envelope.tag)
            let plain = try AES.GCM.open(box, using: key, authenticating: Data(purpose.utf8))
            return plain
        } catch {
            NSLog("[GnoixVault] ⚠️ 记录 %@ 解密/验签失败：%@", purpose, error.localizedDescription)
            return nil
        }
    }

    /// 写入记录并完成状态机校验（KEK → 临时文件原子 rename → 回读解密比对哈希 → Keychain commit 标记 + generation）。
    public func store(purpose: String, data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        _ = try storeLocked(purpose: purpose, data: data)
    }

    @discardableResult
    private func storeLocked(purpose: String, data: Data) throws -> Int {
        let key = try loadOrCreateKeyLocked()
        let sealed: AES.GCM.SealedBox
        do {
            sealed = try AES.GCM.seal(data, using: key, authenticating: Data(purpose.utf8))
        } catch {
            throw VaultError.sealFailed
        }
        let nonceData = sealed.nonce.withUnsafeBytes { Data($0) }
        let envelope = Envelope(version: 1, nonce: nonceData, ciphertext: sealed.ciphertext, tag: sealed.tag)
        guard let encoded = try? JSONEncoder().encode(envelope) else {
            throw VaultError.sealFailed
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: recordsDirectory, withIntermediateDirectories: true)
            try? fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: baseDirectory.path
            )
            try? fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: recordsDirectory.path
            )
        } catch {
            // 模拟器/无文件保护环境忽略属性设置错误
        }
        let destination = recordURL(purpose: purpose)
        let tempURL = recordsDirectory.appendingPathComponent(".\(UUID().uuidString).tmp")
        do {
            try encoded.write(to: tempURL, options: [.atomic])
            try? fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: tempURL.path
            )
            // POSIX 原子 rename，覆盖旧记录
            let result = tempURL.path.withCString { src in
                destination.path.withCString { dst in
                    rename(src, dst)
                }
            }
            if result != 0 {
                try? fm.removeItem(at: tempURL)
                throw VaultError.writeFailed
            }
        } catch let error as VaultError {
            throw error
        } catch {
            try? fm.removeItem(at: tempURL)
            throw VaultError.writeFailed
        }
        // 回读解密并比对哈希
        guard let readBack = readLocked(purpose: purpose),
              SHA256.hash(data: readBack) == SHA256.hash(data: data) else {
            throw VaultError.verifyFailed
        }
        let generation = try bumpCommitMarkerLocked(purpose: purpose)
        return generation
    }

    public func remove(purpose: String) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: recordURL(purpose: purpose))
    }

    /// 删除整个 Vault 记录目录（仅在显式清理/调试时使用；正常业务删除用 remove(purpose:)）。
    public func removeAllRecords() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: recordsDirectory)
    }

    // MARK: - Keychain commit 标记与 generation

    public var isCommitted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return commitStateLocked() != nil
    }

    public var currentGeneration: Int {
        lock.lock()
        defer { lock.unlock() }
        return commitStateLocked()?.generation ?? 0
    }

    private func commitStateLocked() -> (generation: Int, purpose: String)? {
        guard let raw = SecureStore.value(for: commitMarkerKey),
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let gen = obj["generation"] as? Int else {
            return nil
        }
        return (gen, (obj["purpose"] as? String) ?? "")
    }

    @discardableResult
    private func bumpCommitMarkerLocked(purpose: String) throws -> Int {
        let next = (commitStateLocked()?.generation ?? 0) + 1
        let obj: [String: Any] = [
            "generation": next,
            "purpose": purpose,
            "updatedAt": Date().timeIntervalSince1970
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8) else {
            throw VaultError.verifyFailed
        }
        let saved = SecureStore.setVerified(json, for: commitMarkerKey)
        guard saved,
              let readBack = SecureStore.value(for: commitMarkerKey),
              let rbData = readBack.data(using: .utf8),
              let rbObj = try? JSONSerialization.jsonObject(with: rbData) as? [String: Any],
              (rbObj["generation"] as? Int) == next else {
            NSLog("[GnoixVault] ⚠️ commit 标记写入/回读校验失败 purpose=%@，拒绝提交", purpose)
            throw VaultError.verifyFailed
        }
        return next
    }

    /// 兼容迁移标记：保存到 Keychain（SecureStore），防止沙盒清空后重复迁移或降级。
    public func migrationDone(_ name: String) -> Bool {
        SecureStore.value(for: "gnoix_migration_\(name)") == "1"
    }

    public func markMigrationDone(_ name: String) {
        SecureStore.set("1", for: "gnoix_migration_\(name)")
    }
}
