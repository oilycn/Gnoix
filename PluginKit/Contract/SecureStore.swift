import Foundation
import Security

public enum SecureStore {
    private static let service = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"

    public static func set(_ value: String?, for key: String) {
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
    }

    public static func value(for key: String) -> String? {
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
    }

    public static func removeValue(for key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
    }
}
