import Foundation
import GnoixPluginKit
import CommonCrypto

/// 远程 Anisette V3 的本地身份与 adi.pb 存储（第 0/2 批 hotd0g 防御）。
///
/// 安全边界：
/// - Keychain 私有组（SecureStore）是唯一权威存储；
/// - 删除 Application Support 下的 adi.pb 文件轨（slots/<slot>/adi.pb、全局 Provisioning 目录）与
///   侧载签名器 anisette_state 明文副本；
/// - 升级迁移：文件有而 Keychain 无时先迁入 Keychain（回读验证）再删文件；
/// - reset 时补删 slots 子目录与未登记在注册表中的孤儿槽 Keychain 条目。
public final class AnisetteCredentialStore {
    public static let shared = AnisetteCredentialStore()

    private let fileManager = FileManager.default
    private let stateQueue = DispatchQueue(label: "cn.oily.gnoix.anisette_credential_store", qos: .userInitiated)

    private init() {
        stateQueue.sync {
            _ = migrateLegacyFileTracksLocked()
        }
    }

    // MARK: - 存储路径

    /// 旧版本 Provisioning / slots 目录（仅用于迁移与清理，不再写入）
    public var provisioningDirectory: URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return appSupport
            .appendingPathComponent("AnisetteOnDevice", isDirectory: true)
            .appendingPathComponent("Provisioning", isDirectory: true)
    }

    // MARK: - UUID / LocalUserID 工具

    public static func uuidToBytes(_ uuid: UUID) -> [UInt8] {
        withUnsafeBytes(of: uuid.uuid) { Array($0) }
    }

    public static func bytesToUUID(_ bytes: Data) -> UUID? {
        guard bytes.count == 16 else { return nil }
        let u = bytes.withUnsafeBytes { ptr -> uuid_t in
            let p = ptr.bindMemory(to: UInt8.self)
            return (p[0], p[1], p[2], p[3], p[4], p[5], p[6], p[7],
                    p[8], p[9], p[10], p[11], p[12], p[13], p[14], p[15])
        }
        return UUID(uuid: u)
    }

    public static func computeLocalUserID(for identifier: UUID) -> String {
        let bytes = uuidToBytes(identifier)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256(bytes, CC_LONG(bytes.count), &digest)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 设备标识

    public func getOrGenerateDeviceUID() -> UUID {
        if let savedUID = SecureStore.value(for: "gnoix_local_device_uid_v1"),
           let uuid = UUID(uuidString: savedUID) {
            return uuid
        }
        let newUUID = UUID()
        SecureStore.set(newUUID.uuidString, for: "gnoix_local_device_uid_v1")
        return newUUID
    }

    // MARK: - 旧文件轨迁移与清理

    private static let fileMigrationKey = "gnoix_adi_file_migrated_v1"

    private func legacyAnisetteStateURLs() -> [URL] {
        let storageDir = SigningBackendRegistry.shared.current.storageDirectory
        var urls: [URL] = [storageDir.appendingPathComponent("anisette_state")]
        if let contents = try? fileManager.contentsOfDirectory(at: storageDir, includingPropertiesForKeys: nil) {
            for sub in contents where sub.hasDirectoryPath {
                urls.append(sub.appendingPathComponent("anisette_state"))
            }
        }
        return urls
    }

    private func cleanupLegacyAdiFiles() {
        let storageDir = SigningBackendRegistry.shared.current.storageDirectory
        for url in legacyAnisetteStateURLs() {
            try? fileManager.removeItem(at: url)
        }
        try? fileManager.removeItem(at: storageDir.appendingPathComponent("anisette_state"))
        try? fileManager.removeItem(at: provisioningDirectory)
        // 清理旧版全局 provisioning 目录中其他残留子目录（若存在）
        let parent = provisioningDirectory.deletingLastPathComponent()
        if fileManager.fileExists(atPath: parent.path) {
            try? fileManager.removeItem(at: parent)
        }
    }

    /// 迁移旧文件轨到 Keychain 并删除明文文件；返回是否全部迁移成功。
    @discardableResult
    private func migrateLegacyFileTracksLocked() -> Bool {
        let markerDone = GnoixVault.shared.migrationDone(Self.fileMigrationKey)
        let globalB64 = SecureStore.value(for: "gnoix_local_adi_pb_blob") ?? ""
        let globalUID = SecureStore.value(for: "gnoix_local_device_uid_v1") ?? ""
        var allMigrated = true

        // 1. anisette_state 明文副本：只有全球 Keychain 缺失时才迁移内容
        let stateURLs = legacyAnisetteStateURLs()
        if globalB64.isEmpty {
            for stateURL in stateURLs {
                guard fileManager.fileExists(atPath: stateURL.path),
                      let plistData = try? Data(contentsOf: stateURL),
                      let dict = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
                      let keyData = dict["keychain_identifier"] as? Data,
                      let adiData = dict["adi_pb"] as? Data,
                      !adiData.isEmpty,
                      let uuid = Self.bytesToUUID(keyData) else {
                    continue
                }
                SecureStore.set(uuid.uuidString, for: "gnoix_local_device_uid_v1")
                SecureStore.set(adiData.base64EncodedString(), for: "gnoix_local_adi_pb_blob")
                let rbUID = SecureStore.value(for: "gnoix_local_device_uid_v1") ?? ""
                let rbBlob = SecureStore.value(for: "gnoix_local_adi_pb_blob") ?? ""
                if rbUID == uuid.uuidString && Data(base64Encoded: rbBlob) == adiData {
                    NSLog("[AnisetteCredentialStore] ✅ 已从 anisette_state 迁入 Keychain 唯一轨")
                    break
                } else {
                    allMigrated = false
                }
            }
        }

        // 2. 旧版全局修改的 provisioningDirectory/<uuid>/adi.pb
        if (SecureStore.value(for: "gnoix_local_adi_pb_blob") ?? "").isEmpty,
           let deviceUIDString = SecureStore.value(for: "gnoix_local_device_uid_v1"),
           let deviceID = UUID(uuidString: deviceUIDString) {
            let adiPbFile = provisioningDirectory
                .appendingPathComponent(deviceID.uuidString.lowercased(), isDirectory: true)
                .appendingPathComponent("adi.pb")
            if fileManager.fileExists(atPath: adiPbFile.path),
               let blob = try? Data(contentsOf: adiPbFile), !blob.isEmpty {
                SecureStore.set(blob.base64EncodedString(), for: "gnoix_local_adi_pb_blob")
                let rb = SecureStore.value(for: "gnoix_local_adi_pb_blob") ?? ""
                if Data(base64Encoded: rb) == blob {
                    NSLog("[AnisetteCredentialStore] ✅ 已将旧版全局 adi.pb 文件迁入 Keychain")
                } else {
                    allMigrated = false
                }
            }
        }

        // 3. slots/<slot>/adi.pb 迁移
        let slotsRoot = provisioningDirectory.appendingPathComponent("slots", isDirectory: true)
        if let slotDirs = try? fileManager.contentsOfDirectory(at: slotsRoot, includingPropertiesForKeys: [.isDirectoryKey]) {
            for slotDir in slotDirs {
                let slotKey = slotDir.lastPathComponent
                let adiPbFile = slotDir.appendingPathComponent("adi.pb")
                let blobKey = slotBlobKey(slotKey)
                let uidKey = slotUIDKey(slotKey)
                if fileManager.fileExists(atPath: adiPbFile.path) {
                    let existing = SecureStore.value(for: blobKey).flatMap { Data(base64Encoded: $0) }
                    if existing == nil || existing?.isEmpty == true {
                        if let blob = try? Data(contentsOf: adiPbFile), !blob.isEmpty {
                            let fallbackUID = SecureStore.value(for: "gnoix_local_device_uid_v1") ?? getOrGenerateDeviceUID().uuidString
                            SecureStore.set(blob.base64EncodedString(), for: blobKey)
                            SecureStore.set(fallbackUID, for: uidKey)
                            registerSlotKey(slotKey)
                            let rb = SecureStore.value(for: blobKey) ?? ""
                            if Data(base64Encoded: rb) != blob {
                                allMigrated = false
                                continue
                            }
                            NSLog("[AnisetteCredentialStore] ✅ 已将槽位 %@ 的 adi.pb 文件迁入 Keychain", slotKey)
                        }
                    }
                }
            }
        }

        if allMigrated || markerDone {
            cleanupLegacyAdiFiles()
            if !markerDone {
                GnoixVault.shared.markMigrationDone(Self.fileMigrationKey)
            }
            return true
        }
        // 迁移未完成：保留仍无法迁入的文件，清理已确认迁移成功的残留（下次启动重试）
        let globalReady = !(SecureStore.value(for: "gnoix_local_adi_pb_blob") ?? "").isEmpty
        for url in stateURLs where globalReady {
            try? fileManager.removeItem(at: url)
        }
        return false
    }

    // MARK: - adi.pb 共享读写（Keychain 唯一轨）

    /// 读取已激活的 adi.pb 与绑定 UUID（Keychain 唯一轨；旧文件轨仅升级迁移时读取一次）。
    public func loadSharedAdiPb() -> (identifier: UUID, adiPb: Data)? {
        stateQueue.sync {
            loadSharedAdiPbLocked()
        }
    }

    /// 必须在 stateQueue 内调用，禁止再次 stateQueue.sync（避免同队列重入死锁）。
    private func loadSharedAdiPbLocked() -> (identifier: UUID, adiPb: Data)? {
        _ = migrateLegacyFileTracksLocked()
        let deviceID = getOrGenerateDeviceUID()
        if let b64 = SecureStore.value(for: "gnoix_local_adi_pb_blob"),
           let blob = Data(base64Encoded: b64), !blob.isEmpty {
            return (deviceID, blob)
        }
        return nil
    }

    /// 持久化 adi.pb（Keychain 唯一轨，不再写旧目录与 anisette_state 文件）。
    public func saveSharedAdiPb(identifier: UUID, adiPb: Data) {
        guard !adiPb.isEmpty else { return }
        stateQueue.sync {
            SecureStore.set(identifier.uuidString, for: "gnoix_local_device_uid_v1")
            SecureStore.set(adiPb.base64EncodedString(), for: "gnoix_local_adi_pb_blob")
            cleanupLegacyAdiFiles()
        }
    }

    // MARK: - P2-2 按节点分槽的 adi.pb（Keychain 唯一轨）

    private static let adiSlotMigrationKey = "gnoix_adi_slot_migrated_v1"
    private static let adiSlotRegistryKey = "gnoix_adi_slot_keys_v1"

    /// 由服务器 URL 派生槽位键：归一化（与 AnisetteClient.normalizeBaseURL 同口径）后取 host(+端口)，
    /// 仅保留 [a-z0-9.-]，其余字符替换为下划线。设备 UID 本身保持全局一份，不分槽。
    public static func adiSlotKey(forServer serverURLString: String) -> String {
        var trimmed = serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "default" }
        let lower = trimmed.lowercased()
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") {
            trimmed = "https://" + trimmed
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        var hostPart = trimmed
        if let url = URL(string: trimmed), let host = url.host, !host.isEmpty {
            hostPart = host.lowercased()
            if let port = url.port {
                hostPart += "_\(port)"
            }
        }
        var result = ""
        for scalar in hostPart.unicodeScalars {
            let v = scalar.value
            if (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || scalar == "." || scalar == "-" {
                result.unicodeScalars.append(scalar)
            } else if v >= 65 && v <= 90 {
                result.unicodeScalars.append(Unicode.Scalar(v + 32)!)
            } else {
                result.append("_")
            }
        }
        return result.isEmpty ? "default" : result
    }

    private func slotBlobKey(_ slotKey: String) -> String { "gnoix_local_adi_pb_blob_v2_\(slotKey)" }
    private func slotUIDKey(_ slotKey: String) -> String { "gnoix_local_adi_uid_v2_\(slotKey)" }

    private func registeredSlotKeys() -> [String] {
        UserDefaults.standard.stringArray(forKey: Self.adiSlotRegistryKey) ?? []
    }

    private func registerSlotKey(_ slotKey: String) {
        var keys = registeredSlotKeys()
        guard !keys.contains(slotKey) else { return }
        keys.append(slotKey)
        UserDefaults.standard.set(keys, forKey: Self.adiSlotRegistryKey)
    }

    private func writeSlotAdiPb(identifier: UUID, adiPb: Data, slotKey: String) {
        SecureStore.set(adiPb.base64EncodedString(), for: slotBlobKey(slotKey))
        SecureStore.set(identifier.uuidString, for: slotUIDKey(slotKey))
        registerSlotKey(slotKey)
    }

    /// 一次性迁移：把旧版本全局 adi.pb 归入「当前配置节点（或 lastGood 节点）」的槽位，不丢弃。
    private func migrateLegacyAdiIfNeeded(preferredServer: String?) {
        guard !UserDefaults.standard.bool(forKey: Self.adiSlotMigrationKey) else { return }
        defer { UserDefaults.standard.set(true, forKey: Self.adiSlotMigrationKey) }
        guard let legacy = loadSharedAdiPbLocked() else { return }
        let configured = AutoSignConfig.loadCurrent().anisetteServerURL
        let owner = [configured, AnisetteServerListManager.lastGoodServer() ?? "", preferredServer ?? ""]
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
        guard !owner.isEmpty else { return }
        writeSlotAdiPb(identifier: legacy.identifier, adiPb: legacy.adiPb, slotKey: Self.adiSlotKey(forServer: owner))
        NSLog("[AnisetteCredentialStore] 📦 已将全局 adi.pb 迁移到节点槽位: %@", owner)
    }

    /// 按节点读取 adi.pb：先跑一次性迁移，再读该节点槽位（Keychain 单轨）。
    public func loadAdiPb(forServer serverURLString: String) -> (identifier: UUID, adiPb: Data)? {
        stateQueue.sync {
            _ = migrateLegacyFileTracksLocked()
            migrateLegacyAdiIfNeeded(preferredServer: serverURLString)
            let slotKey = Self.adiSlotKey(forServer: serverURLString)
            if let b64 = SecureStore.value(for: slotBlobKey(slotKey)),
               let blob = Data(base64Encoded: b64), !blob.isEmpty {
                let identifier = SecureStore.value(for: slotUIDKey(slotKey)).flatMap { UUID(uuidString: $0) } ?? getOrGenerateDeviceUID()
                return (identifier, blob)
            }
            return nil
        }
    }

    /// 按节点保存 adi.pb 到该节点槽位，并刷新全局 Keychain 身份。
    public func saveAdiPb(identifier: UUID, adiPb: Data, forServer serverURLString: String) {
        guard !adiPb.isEmpty else { return }
        stateQueue.sync {
            _ = migrateLegacyFileTracksLocked()
            migrateLegacyAdiIfNeeded(preferredServer: serverURLString)
            writeSlotAdiPb(identifier: identifier, adiPb: adiPb, slotKey: Self.adiSlotKey(forServer: serverURLString))
            SecureStore.set(identifier.uuidString, for: "gnoix_local_device_uid_v1")
            SecureStore.set(adiPb.base64EncodedString(), for: "gnoix_local_adi_pb_blob")
            cleanupLegacyAdiFiles()
        }
    }

    // MARK: - 重置

    /// 清空本地 adi.pb、设备 UUID、全部节点槽位（含孤儿槽目录）与 anisette_state 残余。
    public func reset() {
        stateQueue.sync {
            // 先扫描 slots 目录收集所有槽位键（含未写入注册表的孤儿槽）
            var allSlotKeys = Set(registeredSlotKeys())
            let slotsRoot = provisioningDirectory.appendingPathComponent("slots", isDirectory: true)
            if let dirs = try? fileManager.contentsOfDirectory(at: slotsRoot, includingPropertiesForKeys: nil) {
                for dir in dirs {
                    allSlotKeys.insert(dir.lastPathComponent)
                }
            }
            for slotKey in allSlotKeys {
                SecureStore.removeValue(for: slotBlobKey(slotKey))
                SecureStore.removeValue(for: slotUIDKey(slotKey))
            }
            SecureStore.removeValue(for: "gnoix_local_adi_pb_blob")
            SecureStore.removeValue(for: "gnoix_local_device_uid_v1")
            SecureStore.removeValue(for: "gnoix_local_machine_id_v1")
            UserDefaults.standard.removeObject(forKey: Self.adiSlotRegistryKey)
            UserDefaults.standard.removeObject(forKey: Self.adiSlotMigrationKey)

            cleanupLegacyAdiFiles()
            // reset 后文件轨已清空，重新标记迁移完成避免下次启动无意义扫描
            GnoixVault.shared.markMigrationDone(Self.fileMigrationKey)

            NSLog("[AnisetteCredentialStore] 🔄 本地 adi.pb 与设备身份已重置（含孤儿槽与旧文件轨）")
        }
    }
}
