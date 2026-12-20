import Foundation

/// OSS 构建的 Minimuxer 占位实现。
/// 178MB 的 minimuxer 预编译二进制不进入开源仓库；需要 iOS 17.0–17.3
/// 的 Lockdown 安装时，请使用官方完整发布包，或自备 RemotePairing 配对文件。
public final class MinimuxerService {
    public static let shared = MinimuxerService()

    private init() {}

    /// 开源构建不包含 Minimuxer 动态插件运行时，因此始终视为不可用。
    public var isAvailable: Bool { false }

    public func resetState() {}

    public func installApp(
        packageURL: URL,
        bundleID: String,
        pairingFile: PairingFile,
        onProgress: @escaping (String, Double) -> Void
    ) async throws {
        throw NSError(
            domain: "MinimuxerService",
            code: -100,
            userInfo: [NSLocalizedDescriptionKey: "开源构建未包含 Minimuxer 二进制；请使用官方完整发布包，或使用 RemotePairing 配对文件。"]
        )
    }

    public func installProvisioningProfile(profileData: Data, pairing: PairingFile) throws {
        throw NSError(
            domain: "MinimuxerService",
            code: -100,
            userInfo: [NSLocalizedDescriptionKey: "开源构建未包含 Minimuxer 二进制；请使用官方完整发布包，或使用 RemotePairing 配对文件。"]
        )
    }

    public func readRecentMinimuxerLog() -> String {
        "开源构建未包含 Minimuxer 二进制。"
    }
}
