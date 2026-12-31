import Foundation
import GnoixPluginKit

// MARK: - 签名后端抽象

/// AutoSign 的签名/账号能力抽象。
///
/// 当前默认实现仍是 SideInstaller（`SideSignerService`），行为保持不变。
/// 后续要切换到官方通道时，只需要把 `SigningBackendRegistry.shared.current`
/// 指向 `OfficialSigningBackend`，Manager/UI 不需要再改。
enum SigningBackendKind: String {
    case sideInstaller
    case official
}

struct SigningSessionHealth {
    let label: String
    let isHealthy: Bool
    let hasSharedPrivateKey: Bool
}

enum SigningBackendError: LocalizedError {
    case unavailable(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let detail): return detail
        case .unsupported(let detail): return detail
        }
    }
}

protocol SigningBackend: AnyObject {
    var backendKind: SigningBackendKind { get }
    var backendDisplayName: String { get }
    var storageDirectory: URL { get }
    var isWaitingForTwoFactor: Bool { get }

    func getSavedAppleID() -> String?
    func hasSavedSession(appleID: String) -> Bool

    func signIPA(
        ipaURL: URL,
        pairingFile: PairingFile?,
        appName: String,
        keepExtensions: Bool,
        allowedExtensionNames: Set<String>?,
        displayNameOverride: String?
    ) async throws -> (signedAppURL: URL, signedIPAURL: URL)

    func fetchRenewedProvisioningProfile(
        bundleID: String,
        appName: String,
        pairingFile: PairingFile?
    ) async throws -> Data

    func fetchRegisteredAppIDsWithQuota(
        appleID: String,
        anisetteURL: String
    ) async throws -> AppleAuthService.RegisteredAppIDsQuotaResult

    func exportCertificateConfig(appleID: String) async throws -> (certBase64: String, password: String)
    func exportP12File(appleID: String) async throws -> (p12URL: URL, password: String)
    func backendSessionHealth(appleID: String) -> SigningSessionHealth

    func logout(appleID: String)
    func resetAnisetteState()
    func provideTwoFactorCode(_ code: String)
    func cancelTwoFactor()
    func syncSessionToSecureStore(appleID: String)
    func saveDeveloperSession(token: String, dsid: String, appleID: String)
}

extension SigningBackend {
    /// 兼容不传 allowedExtensionNames 的调用点。
    func signIPA(
        ipaURL: URL,
        pairingFile: PairingFile?,
        appName: String,
        keepExtensions: Bool = false
    ) async throws -> (signedAppURL: URL, signedIPAURL: URL) {
        try await signIPA(
            ipaURL: ipaURL,
            pairingFile: pairingFile,
            appName: appName,
            keepExtensions: keepExtensions,
            allowedExtensionNames: nil,
            displayNameOverride: nil
        )
    }

    func hasSavedSession() -> Bool { hasSavedSession(appleID: "") }
    func exportCertificateConfig() async throws -> (certBase64: String, password: String) {
        try await exportCertificateConfig(appleID: "")
    }
    func exportP12File() async throws -> (p12URL: URL, password: String) {
        try await exportP12File(appleID: "")
    }
}

// MARK: - SideInstaller 适配

extension SideSignerService: SigningBackend {
    var backendKind: SigningBackendKind { .sideInstaller }
    var backendDisplayName: String { "SideInstaller (Rust FFI)" }

    func backendSessionHealth(appleID: String) -> SigningSessionHealth {
        let health = sessionHealth(appleID: appleID)
        return SigningSessionHealth(
            label: health.label,
            isHealthy: health.isHealthy,
            hasSharedPrivateKey: health.hasSharedPrivateKey
        )
    }
}

// MARK: - 官方通道（AltSign + ZSign）适配

/// 基于 AppleAuthService + ZSign 的官方签名后端。
/// 当前默认不启用；用于后续替换 SideInstaller 时平滑切换。
final class OfficialSigningBackend: SigningBackend {
    var backendKind: SigningBackendKind { .official }
    var backendDisplayName: String { "Apple 官方通道 (AltSign + ZSign)" }

    var storageDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dir = appSupport.appendingPathComponent("GnoixAutoSign", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var isWaitingForTwoFactor: Bool { false }

    func getSavedAppleID() -> String? {
        SecureStore.value(for: "gnoix_apple_id")
    }

    func hasSavedSession(appleID: String) -> Bool {
        AppleAuthService.shared.isLoggedIn
    }

    func backendSessionHealth(appleID: String) -> SigningSessionHealth {
        let loggedIn = AppleAuthService.shared.isLoggedIn
        let hasP12 = (UserDefaults.standard.data(forKey: "LCCertificateData")?.count ?? 0) >= 500
        return SigningSessionHealth(
            label: loggedIn ? "Apple 官方会话已就绪" : "尚未登录 Apple ID",
            isHealthy: loggedIn,
            hasSharedPrivateKey: hasP12
        )
    }

    func signIPA(
        ipaURL: URL,
        pairingFile: PairingFile?,
        appName: String,
        keepExtensions: Bool,
        allowedExtensionNames: Set<String>?,
        displayNameOverride: String?
    ) async throws -> (signedAppURL: URL, signedIPAURL: URL) {
        let metadata = try IPAParserService.shared.inspectIPA(at: ipaURL)
        if let pairingFile {
            await MainActor.run {
                AutoSignManager.shared.pairingFile = pairingFile
            }
        }
        return try await AutoSignManager.shared.signIPAWithOfficialChannel(
            ipaURL: ipaURL,
            appName: appName.isEmpty ? metadata.appName : appName,
            originalBundleID: metadata.bundleID,
            keepExtensions: keepExtensions,
            allowedExtensionNames: allowedExtensionNames,
            displayNameOverride: displayNameOverride
        )
    }

    func fetchRenewedProvisioningProfile(
        bundleID: String,
        appName: String,
        pairingFile: PairingFile?
    ) async throws -> Data {
        let config = AutoSignConfig.loadCurrent()
        let (p12Data, p12Password, _) = try await AppleAuthService.shared.fetchOrCreateDevelopmentCertificateP12(
            password: GnoixContainerManager.getOrCreateRandomJITLessPassword(),
            anisetteServerURL: config.anisetteServerURL
        )
        let (_, _, sha1) = GnoixContainerManager.getP12CertificateInfo(p12Data: p12Data, password: p12Password)
        let (profileData, _) = try await AppleAuthService.shared.fetchLatestProfileWithStoredToken(
            bundleID: bundleID,
            appName: appName,
            anisetteServerURL: config.anisetteServerURL,
            targetCertificateSHA1: sha1,
            targetDeviceUDID: pairingFile?.udid,
            preserveExactBundleID: false,
            enableAppGroups: config.enableAppGroupsOnSign
        )
        return profileData
    }

    func fetchRegisteredAppIDsWithQuota(
        appleID: String,
        anisetteURL: String
    ) async throws -> AppleAuthService.RegisteredAppIDsQuotaResult {
        try await AppleAuthService.shared.fetchRegisteredAppIDsWithQuota(
            anisetteServerURL: anisetteURL,
            expectedAppleID: appleID
        )
    }

    func exportCertificateConfig(appleID: String) async throws -> (certBase64: String, password: String) {
        let trimmed = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty,
           let cached = AppleAccountStore.shared.cachedP12(forEmail: trimmed) {
            // 过期缓存直接跳过，避免导出已失效证书
            let expired = ZSignBridge.getCertExpirationDate(fromP12Data: cached.p12Data, password: cached.password)
                .map { $0 < Date() } ?? false
            if !expired {
                return (cached.p12Data.base64EncodedString(), cached.password)
            }
        }
        let expectedTeamID = trimmed.isEmpty
            ? nil
            : AppleAccountStore.shared.record(forEmail: trimmed)?.lastTeamID
        let config = AutoSignConfig.loadCurrent()
        // 指定账号时先临时切号：服务内部以当前活跃账号会话申请/复用证书，不切号会拿到错误账号的证书
        var snapshot: AutoSignManager.ScopedAppleAccountSnapshot? = nil
        if !trimmed.isEmpty {
            snapshot = await MainActor.run {
                AutoSignManager.shared.beginScopedAppleAccount(email: trimmed)
            }
            guard snapshot != nil else {
                throw SigningBackendError.unavailable("无法切换至账号 \(trimmed) 的签名会话，已中止证书导出")
            }
        }
        do {
            let (p12Data, p12Password, _) = try await AppleAuthService.shared.fetchOrCreateDevelopmentCertificateP12(
                password: GnoixContainerManager.getOrCreateRandomJITLessPassword(),
                anisetteServerURL: config.anisetteServerURL,
                expectedTeamID: expectedTeamID
            )
            if let snapshot {
                await MainActor.run { AutoSignManager.shared.restoreScopedAccountSnapshot(snapshot) }
            }
            return (p12Data.base64EncodedString(), p12Password)
        } catch {
            if let snapshot {
                await MainActor.run { AutoSignManager.shared.restoreScopedAccountSnapshot(snapshot) }
            }
            throw error
        }
    }

    func exportP12File(appleID: String) async throws -> (p12URL: URL, password: String) {
        let (certBase64, password) = try await exportCertificateConfig(appleID: appleID)
        guard let p12Data = Data(base64Encoded: certBase64) else {
            throw SigningBackendError.unavailable("Base64 证书解码失败")
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ALTCertificate.p12")
        try p12Data.write(to: url, options: .atomic)
        return (url, password)
    }

    func logout(appleID: String) {
        AppleAuthService.shared.logout()
    }

    func resetAnisetteState() {
        AnisetteCredentialStore.shared.reset()
        AppleAuthService.clearSessionCache()
    }

    func provideTwoFactorCode(_ code: String) {}
    func cancelTwoFactor() {}
    func syncSessionToSecureStore(appleID: String) {}
    func saveDeveloperSession(token: String, dsid: String, appleID: String) {}
}

// MARK: - 注册表

/// 当前生效的签名后端。
/// 默认保持 SideInstaller，确保这次抽象不改变任何行为。
final class SigningBackendRegistry {
    static let shared = SigningBackendRegistry()

    let official: any SigningBackend = OfficialSigningBackend()
    var current: any SigningBackend

    private init() {
        current = official
    }

    var isUsingOfficialBackend: Bool { current.backendKind == .official }

    func useOfficialBackend() {
        current = official
    }

    func useSideInstallerBackend() {
        current = SideSignerService.shared
    }
}
