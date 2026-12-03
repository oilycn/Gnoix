import Foundation
import GnoixPluginKit
import CommonCrypto

/// 远程 Anisette V3 的本地身份与 adi.pb 存储。
///
/// 说明：本服务只负责保存设备 UUID、Apple adi.pb 以及侧载签名器共享的
/// anisette_state，不再包含任何端内 CoreADI / Unicorn 指纹生成逻辑。
/// 端内 Anisette 已从工程移除，所有 Anisette 请求统一走远程服务器。
public final class AnisetteCredentialStore {
    public static let shared = AnisetteCredentialStore()

    private let fileManager = FileManager.default
    private let stateQueue = DispatchQueue(label: "cn.oily.gnoix.anisette_credential_store", qos: .userInitiated)

    private init() {}

    // MARK: - 存储路径

    /// 兼容旧版本已经落盘的 adi.pb 路径，便于升级后直接复用，避免重新激活。
    public var provisioningDirectory: URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dir = appSupport
            .appendingPathComponent("AnisetteOnDevice", isDirectory: true)
            .appendingPathComponent("Provisioning", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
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

    // MARK: - adi.pb 共享读写

    /// 读取已激活的 adi.pb 与绑定 UUID。
    /// 优先同步侧载签名器（Rust isideload）的 anisette_state，其次读取旧版本本地目录，最后读取 Keychain。
    public func loadSharedAdiPb() -> (identifier: UUID, adiPb: Data)? {
        // 1. SideSigner / Rust isideload 的 anisette_state
        let storageDir = SigningBackendRegistry.shared.current.storageDirectory
        var stateCandidates: [URL] = [storageDir.appendingPathComponent("anisette_state")]
        if let contents = try? fileManager.contentsOfDirectory(at: storageDir, includingPropertiesForKeys: nil) {
            for sub in contents where sub.hasDirectoryPath {
                stateCandidates.append(sub.appendingPathComponent("anisette_state"))
            }
        }
        for stateURL in stateCandidates {
            if fileManager.fileExists(atPath: stateURL.path),
               let plistData = try? Data(contentsOf: stateURL),
               let dict = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
               let keyData = dict["keychain_identifier"] as? Data,
               let adiData = dict["adi_pb"] as? Data,
               !adiData.isEmpty,
               let uuid = Self.bytesToUUID(keyData) {
                return (uuid, adiData)
            }
        }

        // 2. 旧版本端内 Provisioning 目录
        let deviceID = getOrGenerateDeviceUID()
        let uuidProvDir = provisioningDirectory.appendingPathComponent(deviceID.uuidString.lowercased(), isDirectory: true)
        let adiPbFile = uuidProvDir.appendingPathComponent("adi.pb")
        if fileManager.fileExists(atPath: adiPbFile.path),
           let blob = try? Data(contentsOf: adiPbFile), !blob.isEmpty {
            return (deviceID, blob)
        }

        // 3. Keychain
        if let b64 = SecureStore.value(for: "gnoix_local_adi_pb_blob"),
           let blob = Data(base64Encoded: b64), !blob.isEmpty {
            return (deviceID, blob)
        }

        return nil
    }

    /// 持久化远程 V3 激活返回的 adi.pb，并同步给侧载签名器。
    public func saveSharedAdiPb(identifier: UUID, adiPb: Data) {
        guard !adiPb.isEmpty else { return }
        SecureStore.set(identifier.uuidString, for: "gnoix_local_device_uid_v1")
        SecureStore.set(adiPb.base64EncodedString(), for: "gnoix_local_adi_pb_blob")

        // 1. 写入旧版本 Provisioning 目录，保持升级兼容
        let uuidProvDir = provisioningDirectory.appendingPathComponent(identifier.uuidString.lowercased(), isDirectory: true)
        try? fileManager.createDirectory(at: uuidProvDir, withIntermediateDirectories: true, attributes: nil)
        try? adiPb.write(to: uuidProvDir.appendingPathComponent("adi.pb"), options: .atomic)

        // 2. 写入 SideSigner Rust 端 anisette_state，确保 Swift 与 Rust 共享同一台机器指纹
        let stateDict: [String: Any] = [
            "keychain_identifier": Data(Self.uuidToBytes(identifier)),
            "adi_pb": adiPb
        ]
        guard let plistData = try? PropertyListSerialization.data(fromPropertyList: stateDict, format: .xml, options: 0) else {
            return
        }
        let storageDir = SigningBackendRegistry.shared.current.storageDirectory
        try? fileManager.createDirectory(at: storageDir, withIntermediateDirectories: true)
        try? plistData.write(to: storageDir.appendingPathComponent("anisette_state"), options: .atomic)
        if let contents = try? fileManager.contentsOfDirectory(at: storageDir, includingPropertiesForKeys: nil) {
            for sub in contents where sub.hasDirectoryPath {
                try? plistData.write(to: sub.appendingPathComponent("anisette_state"), options: .atomic)
            }
        }
    }

    // MARK: - 重置

    /// 清空本地 adi.pb、设备 UUID 与侧载签名器的 anisette_state。
    /// 远程模式下重新登录时会重新执行 V3 Provisioning。
    public func reset() {
        stateQueue.sync {
            try? fileManager.removeItem(at: provisioningDirectory)
            SecureStore.removeValue(for: "gnoix_local_adi_pb_blob")
            SecureStore.removeValue(for: "gnoix_local_device_uid_v1")
            SecureStore.removeValue(for: "gnoix_local_machine_id_v1")

            let storageDir = SigningBackendRegistry.shared.current.storageDirectory
            try? fileManager.removeItem(at: storageDir.appendingPathComponent("anisette_state"))

            NSLog("[AnisetteCredentialStore] 🔄 本地 adi.pb 与设备身份已重置")
        }
    }
}
