import Foundation
import Security
import GnoixPluginKit

/// 配对凭证持久化（第 2 批 hotd0g 防御）。
///
/// 安全边界：
/// - Keychain 私有组（SecureStore，AFU-ThisDeviceOnly）是唯一恢复轨；
/// - 不再写 iCloud KVS，不再写 Application Support/saved_device.pairing / PairingFiles/ 明文文件；
/// - 迁移时先确认 Keychain 备份写入并回读一致，再删除旧文件轨；
/// - 旧版直写 Keychain（默认组、无私有组）条目读取后迁移到 SecureStore 并删除旧条目。
public final class PairingCloudBackupManager {
    public static let shared = PairingCloudBackupManager()

    private let backupKey = "gnoix_pairing_backup_v1"
    private let previousBackupKey = "gnoix_pairing_backup_prev_v1"
    // 旧版直写 Keychain 的 service/account（仅用于升级迁移读取，随后删除）
    private let legacyKeychainService = "cn.oily.gnoix.pairing.backup"
    private let legacyKeychainAccount = "primary_device_pairing_v1"

    private init() {}

    /// 最近一次保存失败的可读原因（不含密钥内容），用于端内配对结果提示与日志定位。
    public private(set) var lastError: String?

    /// 将当前配对文件同步备份至 Keychain（唯一恢复轨）。
    @discardableResult
    public func backupPairingFile(_ file: PairingFile) -> Bool {
        lastError = nil
        // 拒绝用无实际密钥材料的空壳配对覆盖已有恢复轨（如 PairingFileIndex 误解码）
        guard file.hasValidCredentials else {
            lastError = "配对凭证缺少有效密钥材料（公钥/私钥或证书字段不完整）"
            NSLog("[PairingBackup] ⛔ 配对凭证缺少有效密钥材料，拒绝写入并保留现有 Keychain 备份")
            return false
        }
        guard let data = try? JSONEncoder().encode(file) else {
            lastError = "配对凭证编码失败"
            return false
        }
        // 覆盖前保留上一份有效备份，供意外覆盖时回退恢复
        if let oldB64 = SecureStore.value(for: backupKey),
           let oldData = Data(base64Encoded: oldB64),
           oldData != data,
           let oldPairing = try? JSONDecoder().decode(PairingFile.self, from: oldData),
           oldPairing.hasValidCredentials {
            SecureStore.set(oldB64, for: previousBackupKey)
        }
        let b64 = data.base64EncodedString()
        let saved = SecureStore.setVerified(b64, for: backupKey)
        guard saved else {
            let detail = SecureStore.lastErrorDescription ?? "Keychain 写入失败"
            lastError = detail
            NSLog("[PairingBackup] ⚠️ 配对凭证写入 Keychain 失败: %@", detail)
            return false
        }
        guard let readBack = SecureStore.value(for: backupKey),
              let rbData = Data(base64Encoded: readBack),
              rbData == data else {
            lastError = "Keychain 回读内容与写入不一致"
            NSLog("[PairingBackup] ⚠️ 配对凭证写入 Keychain 回读校验失败")
            return false
        }
        guard let rbPairing = try? JSONDecoder().decode(PairingFile.self, from: rbData),
              rbPairing.hasValidCredentials else {
            lastError = "Keychain 回读凭证解码校验失败"
            NSLog("[PairingBackup] ⚠️ 配对凭证回读解码失败")
            return false
        }
        deleteLegacyKeychainItem()
        deleteLegacyFileTracks()
        NSLog("[PairingBackup] ✅ 已将设备 (%@) 配对凭证保存至 Keychain 唯一恢复轨", file.udid)
        return true
    }

    /// 尝试从 Keychain 自动恢复配对凭证；若旧版本存在本地明文归档则先迁入 Keychain 再删除文件轨。
    public func restorePairingFile() -> PairingFile? {
        // 1. 新 Keychain 私有组（唯一恢复轨）
        if let b64 = SecureStore.value(for: backupKey),
           let data = Data(base64Encoded: b64),
           let pairing = try? JSONDecoder().decode(PairingFile.self, from: data),
           pairing.hasValidCredentials {
            cleanupLegacyPlaintextAfterKeychainReady()
            return pairing
        }
        // 1b. 上一份有效备份（防止空壳覆盖后无法恢复）
        if let prevB64 = SecureStore.value(for: previousBackupKey),
           let prevData = Data(base64Encoded: prevB64),
           let pairing = try? JSONDecoder().decode(PairingFile.self, from: prevData),
           pairing.hasValidCredentials {
            NSLog("[PairingBackup] ♻️ 当前配对备份无效，已从上一份有效备份恢复: %@", pairing.udid)
            _ = backupPairingFile(pairing)
            return pairing
        }

        // 2. 旧版本直写 Keychain 条目（迁移）
        if let legacyData = loadLegacyKeychainData(),
           let pairing = try? JSONDecoder().decode(PairingFile.self, from: legacyData),
           pairing.hasValidCredentials {
            SecureStore.set(legacyData.base64EncodedString(), for: backupKey)
            if let readBack = SecureStore.value(for: backupKey),
               Data(base64Encoded: readBack) == legacyData {
                deleteLegacyKeychainItem()
                NSLog("[PairingBackup] ✅ 旧 Keychain 配对备份已迁移至私有组")
            }
            cleanupLegacyPlaintextAfterKeychainReady()
            return pairing
        }

        // 3. 旧版本 Application Support/saved_device.pairing 明文归档（迁移：先写 Keychain 再删）
        if let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("Pairing", isDirectory: true) {
            let fileURL = dir.appendingPathComponent("saved_device.pairing")
            if let data = try? Data(contentsOf: fileURL),
               let pairing = try? JSONDecoder().decode(PairingFile.self, from: data),
               pairing.hasValidCredentials {
                if backupPairingFile(pairing) {
                    NSLog("[PairingBackup] ✅ 已从旧沙盒归档迁移配对凭证至 Keychain 并清除明文文件")
                    return pairing
                }
                // 迁移失败保留旧文件，绝不丢凭据
                NSLog("[PairingBackup] ⚠️ 旧沙盒配对凭证迁移 Keychain 失败，保留原文件")
                return pairing
            }
        }

        cleanupLegacyPlaintextAfterKeychainReady()
        return nil
    }

    /// 清空全部本地配对凭据与残余文件（用户手动移除配对时调用）。
    public func removeAllBackups() {
        SecureStore.removeValue(for: backupKey)
        SecureStore.removeValue(for: previousBackupKey)
        deleteLegacyKeychainItem()
        let fm = FileManager.default
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? fm.removeItem(at: appSupport.appendingPathComponent("Pairing", isDirectory: true))
            try? fm.removeItem(at: appSupport.appendingPathComponent("PairingFiles", isDirectory: true))
        }
        if let rescueDir = appSupportDirectorySibootRescue() {
            try? fm.removeItem(at: rescueDir)
        }
        cleanupTemporaryPairingFiles()
        NSLog("[PairingBackup] 🧹 已清除本地配对备份与残留文件")
    }

    /// 仅清理明文存储文件轨（不触碰 Keychain 备份，也不清理活动中的 tmp 配对文件）。
    public func deleteLegacyFileTracks() {
        let fm = FileManager.default
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? fm.removeItem(at: appSupport.appendingPathComponent("Pairing", isDirectory: true))
            try? fm.removeItem(at: appSupport.appendingPathComponent("PairingFiles", isDirectory: true))
        }
    }

    /// 只有当 Keychain 备份已就绪时才删除旧文件轨；未就绪时保留 saved_device.pairing，
    /// 避免升级迁移在 Keychain 锁定/失败时丢失配对。
    private func cleanupLegacyPlaintextAfterKeychainReady() {
        let keychainReady = SecureStore.value(for: backupKey) != nil
        let fm = FileManager.default
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            if keychainReady || !fm.fileExists(atPath: appSupport.appendingPathComponent("Pairing/saved_device.pairing").path) {
                try? fm.removeItem(at: appSupport.appendingPathComponent("Pairing", isDirectory: true))
            }
            try? fm.removeItem(at: appSupport.appendingPathComponent("PairingFiles", isDirectory: true))
        }
        // 不在启动恢复路径清理 tmp，避免误删正在进行的签名/安装临时配对文件
    }

    public func cleanupTemporaryPairingFiles() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        try? fm.removeItem(at: tmp.appendingPathComponent("SideRemoteInstaller"))
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let isolatedDir = appSupport.appendingPathComponent("SideRemoteInstaller", isDirectory: true)
            if let items = try? fm.contentsOfDirectory(at: isolatedDir, includingPropertiesForKeys: nil) {
                for item in items where item.lastPathComponent.hasPrefix("pf_") {
                    try? fm.removeItem(at: item)
                }
            }
        }
        for name in ["signing_pairing.plist"] {
            try? fm.removeItem(at: tmp.appendingPathComponent(name))
        }
        if let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
            for item in items {
                let name = item.lastPathComponent
                if name.hasPrefix("renew_pf_") || name.hasPrefix("gnoix_remote_pairing_") {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }

    private func appSupportDirectorySibootRescue() -> URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("SibootRescue", isDirectory: true)
    }

    // MARK: - 旧版直写 Keychain 条目（仅升级迁移读取/清理）

    private func loadLegacyKeychainData() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyKeychainService,
            kSecAttrAccount as String: legacyKeychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecInteractionNotAllowed {
            NSLog("[PairingBackup] ⚠️ Keychain 锁定，跳过旧配对备份读取")
            return nil
        }
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return data
    }

    private func deleteLegacyKeychainItem() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyKeychainService,
            kSecAttrAccount as String: legacyKeychainAccount
        ]
        SecItemDelete(query as CFDictionary)
    }
}
