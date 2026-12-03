//
//  PairingCloudBackupManager.swift
//  Gnoix
//
//  配对凭证自动加密存储与多层恢复引擎：
//  1. 系统 Keychain (跨重新安装持久保留，卸载重装亦不丢失)
//  2. iCloud Ubiquitous Key-Value Store (跨设备/换机云同步)
//  3. Application Support 持久化沙盒归档
//

import Foundation
import Security

public final class PairingCloudBackupManager {
    public static let shared = PairingCloudBackupManager()

    private let keychainService = "cn.oily.gnoix.pairing.backup"
    private let keychainAccount = "primary_device_pairing_v1"
    private let iCloudKey = "gnoix_ubiquitous_pairing_payload_v1"

    /// 探测当前运行签名是否具备合法 iCloud KVS 权限（个人免费证书无此权限，避免触发系统底层 BUG IN CLIENT OF KVS 警告）
    private lazy var isKVSAvailable: Bool = {
        guard let profileURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: profileURL),
              let plistData = SigningEngine.shared.extractPlistFromMobileProvision(data),
              let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else {
            return false
        }
        return entitlements["com.apple.developer.ubiquity-kvstore-identifier"] != nil
    }()

    private init() {}

    /// 将当前配对文件同步备份至 Keychain、iCloud 与本地持久沙盒
    public func backupPairingFile(_ file: PairingFile) {
        guard let data = try? JSONEncoder().encode(file) else { return }

        // 1. 写入 Keychain (利用 kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly，重装 App 依然留存)
        saveToKeychain(data: data)

        // 2. 写入 iCloud KVS (仅在具备权限的付费证书/企业证书下激活，免费个人证书由 Keychain 兜底)
        if isKVSAvailable {
            if NSUbiquitousKeyValueStore.default.object(forKey: iCloudKey) as? Data != data {
                NSUbiquitousKeyValueStore.default.set(data, forKey: iCloudKey)
                NSUbiquitousKeyValueStore.default.synchronize()
            }
        }

        // 3. 写入 Application Support 沙盒持久备份
        if let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("Pairing", isDirectory: true) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: dir.appendingPathComponent("saved_device.pairing"))
        }

        NSLog("[PairingBackup] ✅ 已将设备 (%@) 配对凭证同步固化至 Keychain 与本地持久沙盒%@", file.udid, isKVSAvailable ? " (含 iCloud 同步)" : "")
    }

    /// 尝试从 Keychain、iCloud 或本地沙盒归档中自动恢复配对凭证
    public func restorePairingFile() -> PairingFile? {
        // 策略 1: Keychain (最优先，重装当前 App 本地即刻无损提取)
        if let kcData = loadFromKeychain(),
           let pairing = try? JSONDecoder().decode(PairingFile.self, from: kcData),
           pairing.hasValidCredentials {
            NSLog("[PairingBackup] 🎉 成功从系统 Keychain 自动恢复配对凭证: %@", pairing.udid)
            return pairing
        }

        // 策略 2: Application Support 沙盒文件
        if let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("Pairing", isDirectory: true) {
            let fileURL = dir.appendingPathComponent("saved_device.pairing")
            if let data = try? Data(contentsOf: fileURL),
               let pairing = try? JSONDecoder().decode(PairingFile.self, from: data),
               pairing.hasValidCredentials {
                NSLog("[PairingBackup] 🎉 成功从本地持久沙盒恢复配对凭证: %@", pairing.udid)
                // 反哺写入 Keychain
                saveToKeychain(data: data)
                return pairing
            }
        }

        // 策略 3: iCloud KVS 云端漫游凭据 (仅限具备权限时)
        if isKVSAvailable {
            NSUbiquitousKeyValueStore.default.synchronize()
            if let cloudData = NSUbiquitousKeyValueStore.default.data(forKey: iCloudKey),
               let pairing = try? JSONDecoder().decode(PairingFile.self, from: cloudData),
               pairing.hasValidCredentials {
                NSLog("[PairingBackup] 🎉 成功从 iCloud 云端漫游恢复配对凭证: %@", pairing.udid)
                saveToKeychain(data: cloudData)
                return pairing
            }
        }

        return nil
    }

    /// 清空全部备份凭据（用户手动移除配对时调用）
    public func removeAllBackups() {
        deleteFromKeychain()
        if isKVSAvailable {
            NSUbiquitousKeyValueStore.default.removeObject(forKey: iCloudKey)
            NSUbiquitousKeyValueStore.default.synchronize()
        }

        if let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("Pairing", isDirectory: true) {
            let fileURL = dir.appendingPathComponent("saved_device.pairing")
            try? FileManager.default.removeItem(at: fileURL)
        }
        NSLog("[PairingBackup] 🧹 已清除所有本地与云端配对备份")
    }

    // MARK: - Keychain 低级读写

    private func saveToKeychain(data: Data) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        SecItemDelete(query as CFDictionary)

        var newAttributes = query
        newAttributes[kSecValueData as String] = data
        newAttributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let status = SecItemAdd(newAttributes as CFDictionary, nil)
        if status != errSecSuccess {
            NSLog("[PairingBackup] ⚠️ 写入 Keychain 状态: %d", status)
        }
    }

    private func loadFromKeychain() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data {
            return data
        }
        return nil
    }

    private func deleteFromKeychain() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        SecItemDelete(query as CFDictionary)
    }
}
