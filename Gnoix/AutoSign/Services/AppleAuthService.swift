import Foundation
import GnoixPluginKit
import UIKit
import CommonCrypto
import CryptoKit

/// ALTTeam 的类型分类（AltSign 解析层已按 memberships 算好 type，这里只做 Swift 侧映射，不重写判定逻辑）
public enum GnoixTeamKind {
    case free
    case paidIndividual
    case organization
    case unknown
}

extension ALTTeam {
    /// Team 类型分类：免费 / 付费个人 / 组织 / 未知（未知不猜）
    public var gnoixKind: GnoixTeamKind {
        switch type {
        case .free: return .free
        case .individual: return .paidIndividual
        case .organization: return .organization
        default: return .unknown
        }
    }
    
    /// 该类型 Team 签出的描述文件大致有效期（仅作选型提示，实际到期以描述文件为准）
    public var gnoixProfileValidityHint: String {
        switch gnoixKind {
        case .free: return "约 7 天"
        case .paidIndividual, .organization: return "约 1 年"
        case .unknown: return "以描述文件实际到期为准"
        }
    }
}

/// Apple 开发者认证与证书真实交互服务
/// 遵循 SideStore 架构：基于苹果官方 GrandSlam (SRP-6a) 协议与远程 Anisette 设备指纹
/// 独立一次性登录，长期持久化 Session Token，后续全自动无感续签
public final class AppleAuthService {
    public static let shared = AppleAuthService()

    /// 最近一次解析的签名团队是否为付费开发者账号（用于避免误对付费账号触发 3 App 免费上限突破）
    public private(set) var lastResolvedTeamIsPaidDeveloper: Bool = false
    
    private let anisetteClient = AnisetteClient.shared
    private let sessionTokenKey = "gnoix_apple_session_token"
    private let dsidKey = "gnoix_apple_dsid"
    private let appleIDKey = "gnoix_apple_id"
    private let accountIDKey = "gnoix_apple_account_id"
    private let accountNameKey = "gnoix_apple_account_name"
    private let savedSessionAnisetteKey = "gnoix_apple_session_anisette_data"
    // 长效 GrandSlam 会话票据（对齐 SideStore / SideInstaller：1100 过期时免密静默换取新 App Token，零 SRP / 零 2FA）
    private let idmsTokenKey = "gnoix_apple_idms_token"
    private let sessionKeyB64Key = "gnoix_apple_session_sk"
    private let identityCookieB64Key = "gnoix_apple_session_c"

    // MARK: - 本地沙盒长效票据持久化（免疫自签重装导致的 Keychain -34018 / access group 丢票问题，对齐 SideInstaller）
    private struct PersistedGrandSlamTicket: Codable {
        let appleID: String
        let dsid: String
        let authToken: String
        let idmsToken: String
        let sessionKeyB64: String
        let identityCookieB64: String
        let updatedAt: TimeInterval
        let boundMachineID: String?
        let boundAnisetteMode: String?
    }

    private enum SilentRefreshOutcome {
        case refreshed
        case missingTicket
        case machineIDMismatch(expectedPrefix: String, actualPrefix: String)
        case rejectedByApple(code: Int, message: String)
        case transientError(String)
    }

    private static let grandslamTicketVaultPurpose = "apple.grandslam.ticket"

    private static var legacyTicketFileURL: URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("GnoixAuth", isDirectory: true)
            .appendingPathComponent("grandslam_ticket.json")
    }

    /// 第 2 批 hotd0g：grandslam_ticket.json 明文轨迁移进 Vault（AES-GCM + 回读哈希 + Keychain commit），
    /// commit 后只清理残留文件，不回退读明文。
    private func migrateLegacyGrandSlamTicketIfNeeded() {
        let fm = FileManager.default
        let marker = Self.ticketMigrationMarker
        let legacyURL = Self.legacyTicketFileURL
        if GnoixVault.shared.migrationDone(marker) {
            if let url = legacyURL, fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
                NSLog("[AppleAuthService] 🧹 已清理 commit 后残留的 grandslam_ticket.json")
            }
            return
        }
        if GnoixVault.shared.exists(purpose: Self.grandslamTicketVaultPurpose) {
            if let url = legacyURL { try? fm.removeItem(at: url) }
            GnoixVault.shared.markMigrationDone(marker)
            return
        }
        guard let url = legacyURL, let data = try? Data(contentsOf: url) else {
            GnoixVault.shared.markMigrationDone(marker)
            return
        }
        guard (try? JSONDecoder().decode(PersistedGrandSlamTicket.self, from: data)) != nil else {
            NSLog("[AppleAuthService] ⚠️ 旧 grandslam_ticket.json 格式异常，已丢弃")
            try? fm.removeItem(at: url)
            GnoixVault.shared.markMigrationDone(marker)
            return
        }
        do {
            try GnoixVault.shared.store(purpose: Self.grandslamTicketVaultPurpose, data: data)
            if GnoixVault.shared.read(purpose: Self.grandslamTicketVaultPurpose) == data {
                try? fm.removeItem(at: url)
                GnoixVault.shared.markMigrationDone(marker)
                NSLog("[AppleAuthService] ✅ grandslam_ticket.json 已迁入 Vault 并删除明文文件")
            }
        } catch {
            NSLog("[AppleAuthService] ⚠️ grandslam_ticket.json 迁移 Vault 失败，保留旧文件: %@", error.localizedDescription)
        }
    }

    private func saveGrandSlamTicketToDisk(
        appleID: String,
        dsid: String,
        authToken: String,
        idmsToken: String,
        skB64: String,
        cB64: String,
        boundMachineID: String? = nil,
        boundAnisetteMode: String? = nil
    ) {
        let ticket = PersistedGrandSlamTicket(
            appleID: appleID,
            dsid: dsid,
            authToken: authToken,
            idmsToken: idmsToken,
            sessionKeyB64: skB64,
            identityCookieB64: cB64,
            updatedAt: Date().timeIntervalSince1970,
            boundMachineID: boundMachineID,
            boundAnisetteMode: boundAnisetteMode
        )
        if let data = try? JSONEncoder().encode(ticket) {
            do {
                try GnoixVault.shared.store(purpose: Self.grandslamTicketVaultPurpose, data: data)
                GnoixVault.shared.markMigrationDone(Self.ticketMigrationMarker)
                if let url = Self.legacyTicketFileURL { try? FileManager.default.removeItem(at: url) }
            } catch {
                NSLog("[AppleAuthService] ⚠️ GrandSlam 票据写入 Vault 失败: %@", error.localizedDescription)
            }
        }
    }

    private func loadGrandSlamTicketFromDisk() -> PersistedGrandSlamTicket? {
        if GnoixVault.shared.migrationDone(Self.ticketMigrationMarker) || GnoixVault.shared.exists(purpose: Self.grandslamTicketVaultPurpose) {
            guard let data = GnoixVault.shared.read(purpose: Self.grandslamTicketVaultPurpose),
                  let ticket = try? JSONDecoder().decode(PersistedGrandSlamTicket.self, from: data) else {
                return nil
            }
            return ticket
        }
        // 尚未完成迁移时尝试迁移一次
        migrateLegacyGrandSlamTicketIfNeeded()
        guard let data = GnoixVault.shared.read(purpose: Self.grandslamTicketVaultPurpose),
              let ticket = try? JSONDecoder().decode(PersistedGrandSlamTicket.self, from: data) else {
            return nil
        }
        return ticket
    }

    private func removeGrandSlamTicketFromDisk() {
        GnoixVault.shared.remove(purpose: Self.grandslamTicketVaultPurpose)
        if let url = Self.legacyTicketFileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private let legacySessionTokenKey = "wftv_apple_session_token"
    private let legacyDsidKey = "wftv_apple_dsid"
    private let legacyAppleIDKey = "wftv_apple_id"
    private let legacyAccountIDKey = "wftv_apple_account_id"
    private let legacyAccountNameKey = "wftv_apple_account_name"
    private let legacySavedSessionAnisetteKey = "wftv_apple_session_anisette_data"
    
    // 2FA 流程暂存回调（使用锁保护多线程并发读写，防止 continuation 泄漏或重复 resume）
    private let twoFactorStateLock = NSLock()
    private var pendingTwoFactorCompletion: ((String?) -> Void)?
    private var pendingAuthContinuation: CheckedContinuation<Void, Error>?

    public func cancelTwoFactor() {
        twoFactorStateLock.lock()
        let completion = pendingTwoFactorCompletion
        let continuation = pendingAuthContinuation
        pendingTwoFactorCompletion = nil
        pendingAuthContinuation = nil
        twoFactorStateLock.unlock()

        completion?(nil)
        continuation?.resume(throwing: CancellationError())
    }
    
    public init() {
        migrateLegacyCredentialsIfNeeded()
        migrateLegacyGrandSlamTicketIfNeeded()
    }

    // MARK: - 第 1/2 批 hotd0g：UD 明文凭据迁移与清理

    private static let sessionMigrationMarker = "gnoix_session_ud_migrated_v1"
    private static let ticketMigrationMarker = "gnoix_grandslam_file_migrated_v1"

    /// sessionToken / DSID：升级时 UD 有而 Keychain 无则先迁入 Keychain（回读验证）再删 UD；
    /// commit 后残留的 UD 值只清理、绝不回退读。
    private func migrateLegacyCredentialsIfNeeded() {
        let ud = UserDefaults.standard
        let done = GnoixVault.shared.migrationDone(Self.sessionMigrationMarker)
        if done {
            for key in [sessionTokenKey, dsidKey, legacySessionTokenKey, legacyDsidKey] {
                if ud.object(forKey: key) != nil {
                    ud.removeObject(forKey: key)
                    NSLog("[AppleAuthService] 🧹 已清理 commit 后残留的 UD 明文会话字段 %@", key)
                }
            }
            return
        }
        let pairs: [(String, String)] = [
            (sessionTokenKey, legacySessionTokenKey),
            (dsidKey, legacyDsidKey)
        ]
        for (key, legacyKey) in pairs {
            let kcValue = SecureStore.value(for: key) ?? SecureStore.value(for: legacyKey) ?? ""
            let udValue = (ud.string(forKey: key) ?? ud.string(forKey: legacyKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if kcValue.isEmpty && !udValue.isEmpty {
                SecureStore.set(udValue, for: key)
                let readBack = SecureStore.value(for: key) ?? ""
                if readBack == udValue {
                    ud.removeObject(forKey: key)
                    ud.removeObject(forKey: legacyKey)
                    NSLog("[AppleAuthService] ✅ 已将 UD 明文凭据 %@ 迁入 Keychain 并删除 UD 副本", key)
                } else {
                    NSLog("[AppleAuthService] ⚠️ 凭据 %@ 迁入 Keychain 回读失败，暂保留 UD 等待下次重试", key)
                    continue
                }
            } else if !kcValue.isEmpty {
                // Keychain 已有值：直接清理残留 UD
                ud.removeObject(forKey: key)
                ud.removeObject(forKey: legacyKey)
            }
        }
        let allMigrated = pairs.allSatisfy { key, _ in
            let kc = SecureStore.value(for: key) ?? ""
            let udLeft = (ud.string(forKey: key) ?? "").isEmpty
            return udLeft || !kc.isEmpty
        }
        if allMigrated {
            GnoixVault.shared.markMigrationDone(Self.sessionMigrationMarker)
        }
    }
    
    /// 当前是否已完成 Apple ID 登录
    public var isLoggedIn: Bool {
        guard let token = getStoredSessionToken(), !token.isEmpty else {
            return false
        }
        return true
    }
    
    /// 获取当前存储的持久化 Session Token（第 2 批 hotd0g：Keychain 单轨，不再读 UD 明文）
    public func getStoredSessionToken() -> String? {
        if let token = SecureStore.value(for: sessionTokenKey), !token.isEmpty {
            return token
        }
        if let token = SecureStore.value(for: legacySessionTokenKey), !token.isEmpty {
            return token
        }
        SigningBackendRegistry.shared.current.syncSessionToSecureStore(appleID: "")
        return SecureStore.value(for: sessionTokenKey) ?? SecureStore.value(for: legacySessionTokenKey)
    }
    
    /// 获取当前存储的开发者 DSID（Keychain 单轨）
    public func getStoredDSID() -> String? {
        if let dsid = SecureStore.value(for: dsidKey), !dsid.isEmpty {
            return dsid
        }
        if let legacy = SecureStore.value(for: legacyDsidKey), !legacy.isEmpty {
            return legacy
        }
        SigningBackendRegistry.shared.current.syncSessionToSecureStore(appleID: "")
        return SecureStore.value(for: dsidKey) ?? SecureStore.value(for: legacyDsidKey)
    }
    
    /// 确保当前拥有有效可用的 Session Token 与 DSID，若缺失自动跨通道恢复或静默重新认证自愈
    public func ensureValidSessionAndCredentials(anisetteServerURL: String = "") async throws -> (token: String, dsid: String, appleID: String) {
        var token = getStoredSessionToken()
        var dsid = getStoredDSID()
        var appleID = SecureStore.value(for: appleIDKey) ?? UserDefaults.standard.string(forKey: appleIDKey) ?? SigningBackendRegistry.shared.current.getSavedAppleID() ?? ""
        if appleID.isEmpty {
            appleID = await MainActor.run { AutoSignManager.shared.config.appleID.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        
        if (token == nil || token!.isEmpty || dsid == nil || dsid!.isEmpty) {
            SigningBackendRegistry.shared.current.syncSessionToSecureStore(appleID: appleID)
            token = getStoredSessionToken()
            dsid = getStoredDSID()
        }
        
        // 若仍缺少 DSID 或 Token，检查是否有保存的密码，尝试自动静默重新登录自愈
        if (token == nil || token!.isEmpty || dsid == nil || dsid!.isEmpty) {
            var password = SecureStore.value(for: "gnoix_apple_password") ?? SecureStore.value(for: "wftv_apple_password") ?? ""
            if password.isEmpty {
                password = await MainActor.run { AutoSignManager.shared.applePassword }
            }
            if !appleID.isEmpty && !password.isEmpty {
                NSLog("[AppleAuthService] 🔄 检测到开发者会话凭证不全，正在通过保存密码静默自愈重新登录...")
                do {
                    try await startLogin(appleID: appleID, password: password, anisetteServerURL: anisetteServerURL)
                    token = getStoredSessionToken()
                    dsid = getStoredDSID()
                    NSLog("[AppleAuthService] 🎉 静默登录自愈成功！Session Token 与 DSID 已全面恢复")
                } catch {
                    NSLog("[AppleAuthService] ⚠️ 静默自愈登录提示: %@", error.localizedDescription)
                }
            }
        }
        
        guard let validToken = token, !validToken.isEmpty else {
            throw AuthError.notLoggedIn
        }
        
        // 终极保护：若 DSID 确实为空但 Token 存在，使用账号标识符或备用兜底，绝不在此抛出缺少 DSID 拦截阻断
        let validDSID: String
        if let existing = dsid, !existing.isEmpty {
            validDSID = existing
        } else {
            let fallbackID = SecureStore.value(for: accountIDKey) ?? UserDefaults.standard.string(forKey: accountIDKey) ?? appleID
            NSLog("[AppleAuthService] 💡 使用账号标识符 (%@) 替代缺失的 DSID 注入 API Session", fallbackID)
            validDSID = fallbackID
        }
        
        return (validToken, validDSID, appleID)
    }
    
    /// 检查本地（沙盒持久文件或 Keychain）是否已保存完整的长效 GrandSlam 票据 (dsid + GsIdmsToken + sk + c)
    public var hasPersistedGrandSlamTicket: Bool {
        let diskTicket = loadGrandSlamTicketFromDisk()
        let dsid = (diskTicket?.dsid.isEmpty == false ? diskTicket?.dsid : nil) ?? getStoredDSID() ?? ""
        let idmsToken = (diskTicket?.idmsToken.isEmpty == false ? diskTicket?.idmsToken : nil) ?? SecureStore.value(for: idmsTokenKey) ?? ""
        let skB64 = (diskTicket?.sessionKeyB64.isEmpty == false ? diskTicket?.sessionKeyB64 : nil) ?? SecureStore.value(for: sessionKeyB64Key) ?? ""
        let cB64 = (diskTicket?.identityCookieB64.isEmpty == false ? diskTicket?.identityCookieB64 : nil) ?? SecureStore.value(for: identityCookieB64Key) ?? ""
        return !dsid.isEmpty
            && !idmsToken.isEmpty
            && (Data(base64Encoded: skB64)?.isEmpty == false)
            && (Data(base64Encoded: cB64)?.isEmpty == false)
    }

    /// 仅清理已失效或与当前设备指纹不匹配的 GrandSlam 长效票据与短效指纹缓存（保留已保存 Apple ID 邮箱）
    public func invalidateGrandSlamTicket() {
        let targetEmail = (loadGrandSlamTicketFromDisk()?.appleID).flatMap { $0.isEmpty ? nil : $0 }
            ?? SecureStore.value(for: appleIDKey)
            ?? UserDefaults.standard.string(forKey: appleIDKey)
            ?? ""
        SecureStore.removeValue(for: idmsTokenKey)
        SecureStore.removeValue(for: sessionKeyB64Key)
        SecureStore.removeValue(for: identityCookieB64Key)
        UserDefaults.standard.removeObject(forKey: idmsTokenKey)
        UserDefaults.standard.removeObject(forKey: sessionKeyB64Key)
        UserDefaults.standard.removeObject(forKey: identityCookieB64Key)
        removeGrandSlamTicketFromDisk()
        if !targetEmail.isEmpty {
            AppleAccountStore.shared.clearGrandSlamTicket(forEmail: targetEmail)
        }
        Self.clearSessionCache()
    }

    /// 优先通过持久化长效 GrandSlam 票据 (GsIdmsToken + sk + c) 免密静默刷新短效 Xcode App Token（o=apptokens）。
    /// 不走 SRP 账号密码握手、不触发 2FA、不触发登录风控（与 SideStore / SideInstaller 原理完全一致）。
    public func refreshAppTokenSilently(anisetteServerURL: String) async -> Bool {
        if case .refreshed = await refreshAppTokenSilentlyDetailed(anisetteServerURL: anisetteServerURL) {
            return true
        }
        return false
    }

    private func refreshAppTokenSilentlyDetailed(anisetteServerURL: String) async -> SilentRefreshOutcome {
        // 优先从本地沙盒持久化票据读取（免疫 Keychain 重签断层），其次回退 Keychain
        let diskTicket = loadGrandSlamTicketFromDisk()
        let dsid = (diskTicket?.dsid.isEmpty == false ? diskTicket?.dsid : nil) ?? getStoredDSID() ?? ""
        let idmsToken = (diskTicket?.idmsToken.isEmpty == false ? diskTicket?.idmsToken : nil) ?? SecureStore.value(for: idmsTokenKey) ?? ""
        let skB64 = (diskTicket?.sessionKeyB64.isEmpty == false ? diskTicket?.sessionKeyB64 : nil) ?? SecureStore.value(for: sessionKeyB64Key) ?? ""
        let cB64 = (diskTicket?.identityCookieB64.isEmpty == false ? diskTicket?.identityCookieB64 : nil) ?? SecureStore.value(for: identityCookieB64Key) ?? ""

        guard !dsid.isEmpty,
              !idmsToken.isEmpty,
              let sk = Data(base64Encoded: skB64), !sk.isEmpty,
              let c = Data(base64Encoded: cB64), !c.isEmpty else {
            NSLog("[AppleAuthService] ℹ️ 长效票据状态检查: dsid=%d idms=%d sk=%d c=%d (disk=%d)",
                  dsid.isEmpty ? 0 : 1, idmsToken.isEmpty ? 0 : 1, skB64.isEmpty ? 0 : 1, cB64.isEmpty ? 0 : 1, diskTicket != nil ? 1 : 0)
            return .missingTicket
        }
        let targetScope = ((diskTicket?.appleID.isEmpty == false ? diskTicket?.appleID : nil)
            ?? SecureStore.value(for: appleIDKey)
            ?? UserDefaults.standard.string(forKey: appleIDKey)
            ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        do {
            let freshAni = try await fetchResolvedAnisetteData(
                serverURLString: anisetteServerURL,
                accountScope: targetScope.isEmpty ? nil : targetScope
            )
            if let expectedMID = diskTicket?.boundMachineID,
               !expectedMID.isEmpty,
               !freshAni.machineID.isEmpty,
               expectedMID != freshAni.machineID {
                let expectedPrefix = String(expectedMID.prefix(8))
                let actualPrefix = String(freshAni.machineID.prefix(8))
                NSLog("[AppleAuthService] ⚠️ 长效票据绑定的 MachineID (%@…) 与当前设备指纹 (%@…) 不一致，已清理失效票据以防反复 -22411", expectedPrefix, actualPrefix)
                invalidateGrandSlamTicket()
                return .machineIDMismatch(expectedPrefix: expectedPrefix, actualPrefix: actualPrefix)
            }
            let newToken: String = try await withCheckedThrowingContinuation { continuation in
                ALTAppleAPI.shared.refreshAuthToken(
                    dsid: dsid,
                    idmsToken: idmsToken,
                    sessionKey: sk,
                    identityCookie: c,
                    anisetteData: freshAni
                ) { token, error in
                    if let token, !token.isEmpty {
                        continuation.resume(returning: token)
                    } else {
                        continuation.resume(throwing: error ?? AuthError.apiError("apptokens 静默刷新未返回新 Token"))
                    }
                }
            }
            SecureStore.set(newToken, for: sessionTokenKey)
            let appleID = (diskTicket?.appleID.isEmpty == false ? diskTicket?.appleID : nil)
                ?? SecureStore.value(for: appleIDKey)
                ?? UserDefaults.standard.string(forKey: appleIDKey)
                ?? ""
            let currentMode = AutoSignConfig.loadCurrent().anisetteMode
            saveGrandSlamTicketToDisk(
                appleID: appleID,
                dsid: dsid,
                authToken: newToken,
                idmsToken: idmsToken,
                skB64: skB64,
                cB64: cB64,
                boundMachineID: freshAni.machineID,
                boundAnisetteMode: currentMode.rawValue
            )
            Self.sessionCacheLock.withLock {
                Self.sessionAnisetteCache = CachedSessionAnisette(
                    data: freshAni.copy() as! ALTAnisetteData,
                    mode: currentMode,
                    serverURL: anisetteServerURL,
                    accountScope: appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                    timestamp: Date()
                )
            }
            SigningBackendRegistry.shared.current.saveDeveloperSession(token: newToken, dsid: dsid, appleID: appleID)
            AppleAccountStore.shared.upsertFromActiveSession(email: appleID)
            NSLog("[AppleAuthService] 🎫 已通过长效 GsIdmsToken 免密无感换取全新开发者 App Token（0 密码 / 0 2FA / 0 风控）！")
            return .refreshed
        } catch {
            let msg = error.localizedDescription
            if msg.contains("-22411") {
                NSLog("[AppleAuthService] ⚠️ 长效票据被苹果拒绝 (-22411，通常因设备指纹变更或票据失效)，已清理失效票据止损: %@", msg)
                invalidateGrandSlamTicket()
                return .rejectedByApple(code: -22411, message: msg)
            }
            NSLog("[AppleAuthService] ⚠️ 长效票据免密刷新遇到临时异常 (%@)，保留票据以便稍后重试", msg)
            return .transientError(msg)
        }
    }

    /// 统一处理 1100 会话过期恢复：优先免密 apptokens 换票；若 MID 失配或 -22411 拒收则立即止损提示重登；仅在本地缺票且允许时才降级密码重登
    private func recoverExpiredSession(anisetteServerURL: String, allowSilentPasswordRelogin: Bool = true) async throws {
        Self.clearSessionCache()
        switch await refreshAppTokenSilentlyDetailed(anisetteServerURL: anisetteServerURL) {
        case .refreshed:
            return
        case .machineIDMismatch, .rejectedByApple:
            throw AuthError.apiError("长效续签票据已失效或与当前 Anisette 设备指纹不匹配（-22411），请在「签名与证书」中重新登录一次 Apple ID 以绑定当前设备指纹（无需重置端内身份）。")
        case .transientError(let msg):
            throw AuthError.apiError("长效票据临时刷新失败，请稍后重试：\(msg)")
        case .missingTicket:
            if !allowSilentPasswordRelogin {
                throw AuthError.apiError("当前账号登录会话已过期且缺少长效票据，请在「签名与证书」中重新登录一次。")
            }
            break
        }
        var password = SecureStore.value(for: "gnoix_apple_password") ?? SecureStore.value(for: "wftv_apple_password") ?? ""
        if password.isEmpty {
            password = await MainActor.run { AutoSignManager.shared.applePassword }
        }
        var currentAppleID = SecureStore.value(for: appleIDKey) ?? UserDefaults.standard.string(forKey: appleIDKey) ?? ""
        if currentAppleID.isEmpty {
            currentAppleID = await MainActor.run { AutoSignManager.shared.config.appleID }
        }
        guard !currentAppleID.isEmpty && !password.isEmpty else {
            throw AuthError.notLoggedIn
        }
        NSLog("[AppleAuthService] 🔄 尚无本地长效票据，降级通过已保存凭据静默重登 Apple ID: %@", currentAppleID)
        do {
            try await startLogin(appleID: currentAppleID, password: password, anisetteServerURL: anisetteServerURL, isSilentAutoRetry: true)
        } catch {
            NSLog("[AppleAuthService] ⚠️ 静默自愈登录中止并上抛: %@", error.localizedDescription)
            throw error
        }
    }

    /// 退出登录，清空本地持久化凭证
    public func logout() {
        SecureStore.removeValue(for: sessionTokenKey)
        SecureStore.removeValue(for: dsidKey)
        SecureStore.removeValue(for: appleIDKey)
        SecureStore.removeValue(for: accountIDKey)
        SecureStore.removeValue(for: accountNameKey)
        SecureStore.removeValue(for: idmsTokenKey)
        SecureStore.removeValue(for: sessionKeyB64Key)
        SecureStore.removeValue(for: identityCookieB64Key)
        // 退出登录须同时清 UserDefaults 副本，否则 getStoredSessionToken/getStoredDSID 的回退读取会让会话复活
        UserDefaults.standard.removeObject(forKey: sessionTokenKey)
        UserDefaults.standard.removeObject(forKey: dsidKey)
        UserDefaults.standard.removeObject(forKey: appleIDKey)
        UserDefaults.standard.removeObject(forKey: accountIDKey)
        UserDefaults.standard.removeObject(forKey: accountNameKey)
        UserDefaults.standard.removeObject(forKey: idmsTokenKey)
        UserDefaults.standard.removeObject(forKey: sessionKeyB64Key)
        UserDefaults.standard.removeObject(forKey: identityCookieB64Key)
        removeGrandSlamTicketFromDisk()
        UserDefaults.standard.removeObject(forKey: savedSessionAnisetteKey)
        
        SecureStore.removeValue(for: legacySessionTokenKey)
        SecureStore.removeValue(for: legacyDsidKey)
        SecureStore.removeValue(for: legacyAppleIDKey)
        SecureStore.removeValue(for: legacyAccountIDKey)
        SecureStore.removeValue(for: legacyAccountNameKey)
        // legacy 副本同理：Keychain 与 UserDefaults 两处都要清干净
        UserDefaults.standard.removeObject(forKey: legacySessionTokenKey)
        UserDefaults.standard.removeObject(forKey: legacyDsidKey)
        UserDefaults.standard.removeObject(forKey: legacyAppleIDKey)
        UserDefaults.standard.removeObject(forKey: legacyAccountIDKey)
        UserDefaults.standard.removeObject(forKey: legacyAccountNameKey)
        UserDefaults.standard.removeObject(forKey: legacySavedSessionAnisetteKey)
        cancelTwoFactor()
    }
    
    /// 认证错误类型
    public enum AuthError: LocalizedError {
        case missingCredentials
        case missingPassword
        case notLoggedIn
        case requiresTwoFactor(securityCodeLength: Int)
        case invalidCredentials(String)
        case anisetteError(String)
        case networkError(String)
        case noActiveTeams
        case apiError(String)
        /// Apple 返回 7460：云端开发证书名额已满，且本机没有可复用的证书私钥。
        /// 参考 BariStore：绝不自动批量吊销，让用户选择撤销一张指定证书，或导入同账号另一台设备的证书备份。
        case cloudCertificatesExistNoLocalKey(count: Int, nearestExpiration: String?)
        
        public var errorDescription: String? {
            switch self {
            case .missingCredentials:
                return "请先填写 Apple ID 账号邮箱"
            case .missingPassword:
                return "未填写 Apple ID 密码，无法向苹果服务器请求证书"
            case .notLoggedIn:
                return "尚未登录 Apple ID，请先在下方点击「登录 Apple ID」完成首次授权"
            case .requiresTwoFactor:
                return "Apple 已向你的受信任设备发送 6 位验证码，请输入以完成登录"
            case .invalidCredentials(let reason):
                return "\(reason)"
            case .anisetteError(let reason):
                return "Anisette 指纹生成失败: \(reason)"
            case .networkError(let reason):
                return "连接 Apple 服务器失败: \(reason)"
            case .noActiveTeams:
                return "该 Apple ID 下未找到有效的开发者 Team"
            case .apiError(let reason):
                return "Apple Developer API 错误: \(reason)"
            case .cloudCertificatesExistNoLocalKey(let count, let nearestExpiration):
                var message = "云端开发证书名额已满 (7460)：当前 Apple ID 已有 \(count) 张活跃证书，但本机没有可匹配的私钥（可能来自其它设备或签名工具）。"
                if let nearestExpiration = nearestExpiration {
                    message += "最近到期日：\(nearestExpiration)。"
                }
                message += "请选择一张不再使用的证书撤销，或导入同账号导出的证书备份 .p12 后重试；不会自动批量撤销其它证书。"
                return message
            }
        }
    }
    
    // MARK: - 合成 Mac 序列号辅助（对齐 apple-auth v0.1.6 规则）

    private static let syntheticSerialAlphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    private static let legacyHardcodedSerials: Set<String> = ["FVFF70E1Q6LR", "C02Z1234MD6R"]

    public static func generateSyntheticMacSerial() -> String {
        var rng = SystemRandomNumberGenerator()
        return String((0..<10).map { _ in
            syntheticSerialAlphabet[Int.random(in: 0..<syntheticSerialAlphabet.count, using: &rng)]
        })
    }

    private static func isValidMacSerial(_ value: String?) -> Bool {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed != "0",
              !legacyHardcodedSerials.contains(trimmed) else {
            return false
        }
        return true
    }

    private static func resolveOrGenerateMacSerial(accountScope: String?) -> String {
        let normalizedScope = accountScope?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        let defaultsKey = normalizedScope.isEmpty
            ? "custom_mac_serial_no"
            : "custom_mac_serial_no.\(normalizedScope)"
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: defaultsKey), isValidMacSerial(saved) {
            return saved
        }
        let generated = generateSyntheticMacSerial()
        defaults.set(generated, forKey: defaultsKey)
        return generated
    }

    // MARK: - 构建 ALTAnisetteData
    
    private func makeAnisetteData(from headers: [String: String], accountScope: String? = nil) -> ALTAnisetteData {
        func getHeader(_ keys: [String]) -> String? {
            for key in keys {
                if let val = headers[key] { return val }
                if let val = headers.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame })?.value {
                    return val
                }
            }
            return nil
        }
        
        let machineID = getHeader(["X-Apple-I-MD-M", "machineID"]) ?? ""
        let oneTimePassword = getHeader(["X-Apple-I-MD", "oneTimePassword"]) ?? ""
        var localUserID = getHeader(["X-Apple-I-MD-LU", "localUserID"]) ?? ""
        let routingInfoStr = getHeader(["X-Apple-I-MD-RINFO", "X-Apple-I-MD-R", "routingInfo"]) ?? "0"
        let routingInfo = UInt64(routingInfoStr) ?? 0
        let deviceUID = getHeader(["X-Mme-Device-Id", "deviceUniqueIdentifier"]) 
            ?? UserDefaults.standard.string(forKey: "custom_mac_unique_id") 
            ?? UUID().uuidString
            
        var deviceSerial = getHeader(["X-Apple-I-SRL-NO", "deviceSerialNumber"]) ?? "0"
        let currentConfig = AutoSignConfig.loadCurrent()
        var finalClientInfo = currentConfig.clientInfo
        var finalUserAgent = currentConfig.userAgent
        
        // 智能对齐：优先读取返回的真实特征，否则根据当前模式采用最佳预设 (默认统一对齐 AltKeeper 现代 Mac 协议)
        if let serverClientInfo = getHeader(["X-Mme-Client-Info", "X-MMe-Client-Info", "deviceDescription"]), !serverClientInfo.isEmpty {
            finalClientInfo = serverClientInfo
        } else if finalClientInfo.isEmpty {
            finalClientInfo = AutoSignConfig.defaultMacClientInfo
        }
        
        // 核心修复：苹果 GrandSlam 认证服务器严格通过正则表达式 /<Mac OS X;.../ 提取系统版本。
        // 1) 若特征写为 <macOS;... 会导致苹果无法解析版本号（判定为 nil / 0）；
        // 2) SideStore / anisette-v3-server 默认返回 <Mac OS X;10.12.6;16G29>（低于 10.13），
        //    对开启高阶安全保护/新版风控的 Apple ID 会直接触发 -23782:
        //    "A Mac with macOS version 10.13 or later is required to sign in with this Apple Account."
        if finalClientInfo.contains("<macOS;") {
            finalClientInfo = finalClientInfo.replacingOccurrences(of: "<macOS;", with: "<Mac OS X;")
        }
        if finalClientInfo.contains("27.0") {
            finalClientInfo = finalClientInfo.replacingOccurrences(of: "27.0;26A5378j", with: "15.3.1;24D70")
        }
        if let macOSVerRange = finalClientInfo.range(of: #"<Mac OS X;10\.([0-9]|1[0-2])(\.[0-9]+)?;[^<>]+>"#, options: .regularExpression) {
            finalClientInfo.replaceSubrange(macOSVerRange, with: "<Mac OS X;15.3.1;24D70>")
        }
        
        if let serverUA = getHeader(["User-Agent", "userAgent"]), !serverUA.isEmpty {
            finalUserAgent = serverUA
        } else if finalUserAgent.isEmpty {
            finalUserAgent = AutoSignConfig.defaultMacUserAgent
        }
        if finalUserAgent.contains("26.5.2") || finalUserAgent.contains("Darwin/16.") {
            finalUserAgent = AutoSignConfig.defaultMacUserAgent
        }
        
        // 核心对齐：区分 Mac 与 Android/PC 特征的 localUserID 与 deviceSerial
        if finalClientInfo.contains("Mac") {
            // Mac 特征：需要 64 字符 SHA256 与有效序列号
            if localUserID.isEmpty || localUserID.hasPrefix("0000000000") {
                let seed = deviceUID.isEmpty ? "cn.oily.gnoix.mac.user" : deviceUID
                if let data = seed.data(using: .utf8) {
                    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
                    data.withUnsafeBytes { ptr in
                        _ = CC_SHA256(ptr.baseAddress, CC_LONG(data.count), &digest)
                    }
                    localUserID = digest.map { String(format: "%02X", $0) }.joined()
                } else {
                    localUserID = "2050460D19BCE48ED80858A84CAAD0D3AA6ADD1D50AD5AF26C32B119F76DAA29"
                }
            }
            if let returnedSerial = getHeader(["X-Apple-I-SRL-NO", "deviceSerialNumber"]), Self.isValidMacSerial(returnedSerial) {
                deviceSerial = returnedSerial
            } else if !Self.isValidMacSerial(deviceSerial) {
                deviceSerial = Self.resolveOrGenerateMacSerial(accountScope: accountScope)
            }
        } else {
            // Android / Windows PC 原生特征：标准 localUserID 与 0 序列号，严禁伪造 Mac 格式导致 -80045/-80046
            localUserID = "0000000000000000000000000000000000000000000000000000000000000001"
            deviceSerial = "0"
        }
        
        // 同步注入到 ALTAppleAPI 单例中，供底层 GrandSlam 与 Developer API 使用
        ALTAppleAPI.shared.customClientInfo = finalClientInfo
        ALTAppleAPI.shared.customUserAgent = finalUserAgent
        
        let deviceDesc = finalClientInfo
        
        var anisetteDate = Date()
        if let timeStr = getHeader(["X-Apple-I-Client-Time", "clientTime"]) {
            let formatter = ISO8601DateFormatter()
            if let parsed = formatter.date(from: timeStr) {
                anisetteDate = parsed
            }
        }
        let locale = Locale(identifier: getHeader(["X-Apple-Locale", "X-Apple-I-Locale", "locale"]) ?? "en_US")
        let timeZone = TimeZone(abbreviation: getHeader(["X-Apple-I-TimeZone", "timeZone"]) ?? "CST") ?? .current
        
        return ALTAnisetteData(
            machineID: machineID,
            oneTimePassword: oneTimePassword,
            localUserID: localUserID,
            routingInfo: routingInfo,
            deviceUniqueIdentifier: deviceUID,
            deviceSerialNumber: deviceSerial,
            deviceDescription: deviceDesc,
            date: anisetteDate,
            locale: locale,
            timeZone: timeZone
        )
    }
    
    /// 统一获取解析后的 Anisette 数据（支持端内优先+远程兜底双轨）
    public func fetchResolvedAnisetteData(
        serverURLString: String? = nil,
        accountScope: String? = nil
    ) async throws -> ALTAnisetteData {
        var currentConfig = AutoSignConfig.loadCurrent()
        if let explicitURL = serverURLString, !explicitURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            currentConfig.anisetteServerURL = explicitURL
        }

        let attemptStart = Date()
        do {
            let (headers, engineName, source) = try await anisetteClient.resolveAnisetteHeaders(
                config: currentConfig,
                accountScope: accountScope
            )
            // 仅在实际走了远程轨道时记录远程节点健康度，避免端内成功/延迟污染远程节点统计
            if case .remote(let usedURL) = source {
                AnisetteServerListManager.recordAnisetteSuccess(
                    serverURL: usedURL,
                    latencyMs: Int(Date().timeIntervalSince(attemptStart) * 1000)
                )
            }
            NSLog("[AppleAuthService] 🔑 已通过 [%@] 成功获取 Anisette 设备指纹", engineName)
            return makeAnisetteData(from: headers, accountScope: accountScope)
        } catch {
            // 仅在远程轨道实际参与失败（remoteOnly 或 smartHybrid 回退远程也失败）时记录远程节点失败并附带切换建议
            let remoteParticipated = (currentConfig.anisetteMode != .onDevice)
                && !currentConfig.anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if remoteParticipated {
                AnisetteServerListManager.recordAnisetteFailure(serverURL: currentConfig.anisetteServerURL)
                NSLog("[AppleAuthService] ❌ Anisette (%@ / %@) 获取失败: %@", currentConfig.anisetteMode.rawValue, currentConfig.anisetteServerURL, error.localizedDescription)
                if !(error is AuthError), let advisory = Self.anisetteFailureAdvisory(for: currentConfig.anisetteServerURL) {
                    let nsError = error as NSError
                    var userInfo = nsError.userInfo
                    let baseDescription = userInfo[NSLocalizedDescriptionKey] as? String ?? nsError.localizedDescription
                    if !baseDescription.contains("建议切换") {
                        userInfo[NSLocalizedDescriptionKey] = baseDescription + advisory
                        throw NSError(domain: nsError.domain, code: nsError.code, userInfo: userInfo)
                    }
                }
            } else {
                NSLog("[AppleAuthService] ❌ 端内 Anisette 获取失败: %@", error.localizedDescription)
            }
            throw error
        }
    }
    
    /// P2-3: 配置节点连续失败 ≥3 次且存在健康节点时，生成错误文案后缀（含当前节点与建议节点）。无建议返回 nil。
    private static func anisetteFailureAdvisory(for serverURL: String) -> String? {
        guard let health = AnisetteServerListManager.healthRecord(forServerURL: serverURL),
              health.consecutiveFailures >= 3 else { return nil }
        var candidates = AnisetteServerListManager.cachedServerAddresses()
        candidates.append(contentsOf: AnisetteServerListManager.fallbackServers.map { $0.address })
        if let lastGood = AnisetteServerListManager.lastGoodServer(), !lastGood.isEmpty {
            candidates.append(lastGood)
        }
        guard let suggestion = AnisetteServerListManager.suggestedHealthyServer(excluding: serverURL, candidates: candidates) else { return nil }
        let currentHost = URL(string: AnisetteServerListManager.normalizedServerKey(serverURL))?.host ?? serverURL
        let suggestedHost = URL(string: AnisetteServerListManager.normalizedServerKey(suggestion))?.host ?? suggestion
        return "（当前 Anisette 节点 \(currentHost) 已连续失败 \(health.consecutiveFailures) 次，建议切换到 \(suggestedHost)，可在 Anisette 服务器设置中一键切换）"
    }
    
    // MARK: - 会话级 Anisette 凭证短效缓存 (对齐 SideStore remoteCacheDuration: 30.0s)
    private struct CachedSessionAnisette {
        let data: ALTAnisetteData
        let mode: AnisetteMode
        let serverURL: String
        let accountScope: String
        let timestamp: Date
    }
    private static var sessionAnisetteCache: CachedSessionAnisette?
    private static let sessionCacheLock = NSLock()
    
    /// 清除会话指纹短效缓存
    public static func clearSessionCache() {
        sessionCacheLock.lock()
        sessionAnisetteCache = nil
        sessionCacheLock.unlock()
    }
    
    /// 获取与当前持久化 Token 绑定的开发者会话 Anisette 数据 (保证 MachineID 永久恒定，且每 50s 动态刷新最新 OTP)
    public func getSessionAnisetteData(fallbackServerURL: String? = nil) async throws -> ALTAnisetteData {
        let currentConfig = AutoSignConfig.loadCurrent()
        let targetMode = currentConfig.anisetteMode
        let targetServerURL = fallbackServerURL ?? currentConfig.anisetteServerURL
        let activeScope = (SecureStore.value(for: self.appleIDKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let effectiveScope: String? = activeScope.isEmpty ? nil : activeScope
        
        // 🌟 1. 对齐 SideStore / isideload (needs_refresh < 60s)：
        // 在 50 秒有效窗口内且模式/节点/账号未变更时，直接复用内存缓存的 Anisette 凭证
        if let cache = Self.sessionCacheLock.withLock({ Self.sessionAnisetteCache }),
           cache.mode == targetMode,
           cache.serverURL == targetServerURL,
           cache.accountScope == activeScope,
           Date().timeIntervalSince(cache.timestamp) < 50.0 {
            NSLog("[AppleAuthService] ⚡️ 复用 50 秒有效窗口内的会话 Anisette 凭据 (MachineID: %@)", cache.data.machineID)
            return cache.data.copy() as! ALTAnisetteData
        }
        
        // 🌟 2. 超过 50 秒窗口后刷新最新 60s 动态 OTP（端内模式纯本地零延迟派生，远程模式走持久化 adi.pb）
        let freshAni = try await fetchResolvedAnisetteData(serverURLString: fallbackServerURL, accountScope: effectiveScope)
        
        if let data = UserDefaults.standard.data(forKey: savedSessionAnisetteKey),
           let json = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: String],
           let savedAni = ALTAnisetteData(json: json) {
            if savedAni.machineID == freshAni.machineID {
                freshAni.localUserID = savedAni.localUserID
                freshAni.deviceUniqueIdentifier = savedAni.deviceUniqueIdentifier
                if savedAni.deviceSerialNumber.count > 0 {
                    freshAni.deviceSerialNumber = savedAni.deviceSerialNumber
                }
                if savedAni.deviceDescription.count > 0 {
                    freshAni.deviceDescription = savedAni.deviceDescription
                }
            }
        } else if let encoded = try? JSONSerialization.data(withJSONObject: freshAni.json(), options: []) {
            UserDefaults.standard.set(encoded, forKey: savedSessionAnisetteKey)
        }
        
        Self.sessionCacheLock.withLock {
            Self.sessionAnisetteCache = CachedSessionAnisette(
                data: freshAni.copy() as! ALTAnisetteData,
                mode: targetMode,
                serverURL: targetServerURL,
                accountScope: activeScope,
                timestamp: Date()
            )
        }
        
        NSLog("[AppleAuthService] 🔄 已刷新 60s 动态 OTP (模式: %@, 恒定 MachineID: %@)", targetMode.rawValue, freshAni.machineID)
        return freshAni
    }
    
    // MARK: - 防风控保护：登录并发互斥 + 风控熔断冷却
    private static let loginGuardLock = NSLock()
    private static var isLoginInProgress = false
    private static var riskCooldownUntil: Date?
    private static var riskCooldownAppleID: String?

    private static func checkAndAcquireLoginGate(appleID: String, isSilentAutoRetry: Bool) throws {
        loginGuardLock.lock()
        defer { loginGuardLock.unlock() }

        if isLoginInProgress {
            throw AuthError.apiError("Apple ID 正在认证中，请勿重复触发登录")
        }

        if let until = riskCooldownUntil,
           let lockedID = riskCooldownAppleID,
           lockedID.caseInsensitiveCompare(appleID) == .orderedSame {
            let remaining = Int(ceil(until.timeIntervalSinceNow))
            if remaining > 0 {
                if isSilentAutoRetry {
                    throw AuthError.apiError("账号处于风控冷却保护期（剩余 \(remaining) 秒），已暂停自动重登以防锁号")
                } else {
                    throw AuthError.apiError("刚刚触发过苹果安全风控，为防止账号被锁定请等待 \(remaining) 秒后再试")
                }
            } else {
                riskCooldownUntil = nil
                riskCooldownAppleID = nil
            }
        }

        isLoginInProgress = true
    }

    private static func releaseLoginGate() {
        loginGuardLock.lock()
        isLoginInProgress = false
        loginGuardLock.unlock()
    }

    private static func tripRiskCircuitBreaker(for appleID: String, seconds: TimeInterval = 60) {
        loginGuardLock.lock()
        riskCooldownAppleID = appleID
        riskCooldownUntil = Date().addingTimeInterval(seconds)
        loginGuardLock.unlock()
        NSLog("[AppleAuthService] 🛡️ 已触发账号风控熔断保护 (%@)，%.0f 秒内禁止重复认证以防锁号", appleID, seconds)
    }

    private static func clearRiskCircuitBreaker() {
        loginGuardLock.lock()
        riskCooldownAppleID = nil
        riskCooldownUntil = nil
        loginGuardLock.unlock()
    }

    // MARK: - 独立登录流程 (第一步: 账号密码验证并触发真实官方设备 2FA 弹窗)
    
    public func startLogin(
        appleID: String,
        password: String,
        anisetteServerURL: String,
        isSilentAutoRetry: Bool = false,
        onStatusUpdate: (@Sendable (String, Double?) -> Void)? = nil
    ) async throws {
        let cleanAppleID = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanAppleID.isEmpty else { throw AuthError.missingCredentials }
        guard !password.isEmpty else { throw AuthError.missingPassword }

        try Self.checkAndAcquireLoginGate(appleID: cleanAppleID, isSilentAutoRetry: isSilentAutoRetry)
        defer { Self.releaseLoginGate() }

        // 切换或新增账号登录前清空短期会话缓存与 Cookie（切勿重置 Anisette 身份，以免破坏已有账号票据）
        Self.clearSessionCache()
        ALTAppleAPI.shared.clearAuthenticationCookies()
        
        let currentConfig = AutoSignConfig.loadCurrent()
        let effectiveServer = anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? currentConfig.anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
            : anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if currentConfig.anisetteMode == .remoteOnly && effectiveServer.isEmpty {
            throw AuthError.anisetteError("请先配置 Anisette 服务器地址")
        }
        
        // 密码即为真实账户密码，绝不擅自截断末尾字符
        let actualPassword = password
        
        // 1. 尝试认证（真机实测 -29004 往往需 10~18 次激活尝试才成功，交互登录给足 25 次）
        let maxMismatchRetries = isSilentAutoRetry ? 5 : 25
        let maxIdentityRefusedRetries = isSilentAutoRetry ? 1 : 2
        let maxTransientProvisionRetries = 3
        var mismatchRetry = 0
        var identityRefusedRetry = 0
        var transientProvisionRetries = 0
        var forceRemoteAnisetteFallback = false

        while true {
            try Task.checkCancellation()
            if mismatchRetry == 0 && identityRefusedRetry == 0 && transientProvisionRetries == 0 {
                onStatusUpdate?("正在准备设备验证身份…", 0.18)
            }
            let primaryData: ALTAnisetteData
            do {
                if forceRemoteAnisetteFallback && !effectiveServer.isEmpty {
                    let remoteHeaders = try await AnisetteClient.shared.fetchAnisetteHeaders(serverURLString: effectiveServer)
                    primaryData = makeAnisetteData(from: remoteHeaders, accountScope: cleanAppleID)
                    NSLog("[AppleAuthService] 🌐 已临时切换至远程 Anisette 兜底节点 (%@) 完成身份获取", effectiveServer)
                } else {
                    primaryData = try await fetchResolvedAnisetteData(
                        serverURLString: anisetteServerURL,
                        accountScope: cleanAppleID
                    )
                }
                try Task.checkCancellation()
                // 单轮激活成功即清零连续瞬断计数
                transientProvisionRetries = 0
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                let errDesc = error.localizedDescription.lowercased()
                let isTransientTransport = errDesc.contains("code=4")
                    || errDesc.contains("http transport callback failed")
                    || errDesc.contains("网络连接已中断")
                    || errDesc.contains("timed out")
                    || errDesc.contains("超时")
                    || errDesc.contains("network connection")
                if isTransientTransport && transientProvisionRetries < maxTransientProvisionRetries && !Task.isCancelled {
                    transientProvisionRetries += 1
                    onStatusUpdate?("网络连接波动，正在自动重连 (\(transientProvisionRetries)/\(maxTransientProvisionRetries))…", nil)
                    NSLog("[AppleAuthService] ⚠️ Anisette 激活瞬断，0.8 秒后继续重试 (%d/%d): %@",
                          transientProvisionRetries, maxTransientProvisionRetries, error.localizedDescription)
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    Self.clearSessionCache()
                    continue
                }
                throw AuthError.anisetteError(error.localizedDescription)
            }
            
            if mismatchRetry == 0 {
                onStatusUpdate?("正在验证 Apple ID…", 0.45)
            } else {
                let pct = min(0.88, 0.25 + Double(mismatchRetry) / Double(maxMismatchRetries) * 0.60)
                onStatusUpdate?("正在匹配可用设备身份 (\(mismatchRetry)/\(maxMismatchRetries))…", pct)
            }
            
            do {
                try await executeGrandSlamAuth(
                    cleanAppleID: cleanAppleID,
                    actualPassword: actualPassword,
                    anisetteData: primaryData
                )
                onStatusUpdate?("验证通过，正在保存开发者会话…", 0.95)
                // 记录本次成功的远程节点，保持会话亲和
                let savedServer = anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? currentConfig.anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    : anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
                if !savedServer.isEmpty {
                    UserDefaults.standard.set(savedServer, forKey: "last_successful_auth_server")
                    AnisetteServerListManager.recordLastGoodServer(savedServer)
                }
                Self.clearRiskCircuitBreaker()
                NSLog("[AppleAuthService] 🎉 成功完成 Apple ID 认证与会话绑定！")
                return
            } catch let primaryError {
                if Task.isCancelled || primaryError is CancellationError {
                    throw CancellationError()
                }
                // 如果是 2FA 正常验证码挑战，绝不拦截，直接向上抛给 UI 弹窗
                if case .requiresTwoFactor = primaryError as? AuthError ?? .apiError("") {
                    let activeRemote = anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? currentConfig.anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
                        : anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !activeRemote.isEmpty {
                        AnisetteServerListManager.recordLastGoodServer(activeRemote)
                    }
                    throw primaryError
                }
                
                let desc = primaryError.localizedDescription.lowercased()
                if desc.contains("-29004") {
                    if Task.isCancelled { throw CancellationError() }
                    if mismatchRetry >= 18 && currentConfig.anisetteMode == .smartHybrid && !effectiveServer.isEmpty && !forceRemoteAnisetteFallback {
                        forceRemoteAnisetteFallback = true
                        mismatchRetry += 1
                        onStatusUpdate?("端内身份被拒，切换远程节点重试…", 0.78)
                        NSLog("[AppleAuthService] ⚠️ 端内连续返回 -29004，自动切换远程 Anisette 兜底节点重试: %@", effectiveServer)
                        Self.clearSessionCache()
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        continue
                    }
                    if mismatchRetry < maxMismatchRetries && !Task.isCancelled {
                        mismatchRetry += 1
                        let pct = min(0.85, 0.22 + Double(mismatchRetry) / Double(maxMismatchRetries) * 0.60)
                        onStatusUpdate?("正在重新生成设备身份 (\(mismatchRetry)/\(maxMismatchRetries))…", pct)
                        NSLog("[AppleAuthService] ⚠️ Apple 返回 -29004（新身份被拒），正在重置并重签独立 Anisette 身份 (%@ %d/%d)...", cleanAppleID, mismatchRetry, maxMismatchRetries)
                        if forceRemoteAnisetteFallback || currentConfig.anisetteMode != .onDevice {
                            AnisetteCredentialStore.shared.reset()
                        }
                        if !forceRemoteAnisetteFallback {
                            await OnDeviceAnisetteProvider.shared.resetIdentity(accountScope: cleanAppleID)
                        }
                        Self.clearSessionCache()
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        continue
                    }
                    throw AuthError.apiError("Apple 连续拒绝了新生成的设备身份 (-29004)，请稍等片刻重试，或在自签设置中切换远程 Anisette 节点（如 https://ani.oily.cn:7443）。")
                }

                // -22410 常因旧 client_info 激活的 Anisette 身份与当前 client_info 不匹配；
                // 按账号独立重建端内身份槽重试（不影响已登录的其他账号）。
                if (desc.contains("-22410") || desc.contains("this action could not be completed"))
                    && identityRefusedRetry < maxIdentityRefusedRetries
                    && !Task.isCancelled {
                    identityRefusedRetry += 1
                    onStatusUpdate?("设备身份特征不匹配，正在重新签发 (\(identityRefusedRetry)/\(maxIdentityRefusedRetries))…", 0.3)
                    NSLog("[AppleAuthService] ⚠️ Apple 返回 -22410（设备特征与旧身份不匹配），正在为 %@ 重建独立 Anisette 身份 (%d/%d)...", cleanAppleID, identityRefusedRetry, maxIdentityRefusedRetries)
                    await OnDeviceAnisetteProvider.shared.resetIdentity(accountScope: cleanAppleID)
                    if currentConfig.anisetteMode != .onDevice {
                        AnisetteCredentialStore.shared.reset()
                    }
                    Self.clearSessionCache()
                    ALTAppleAPI.shared.clearAuthenticationCookies()
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    continue
                }

                let isTransientAuthTransport = desc.contains("网络连接已中断")
                    || desc.contains("network connection was lost")
                    || desc.contains("-1005")
                    || desc.contains("timed out")
                    || desc.contains("请求超时")
                if isTransientAuthTransport && transientProvisionRetries < maxTransientProvisionRetries && !Task.isCancelled {
                    transientProvisionRetries += 1
                    onStatusUpdate?("网络连接波动，正在自动重连 (\(transientProvisionRetries)/\(maxTransientProvisionRetries))…", nil)
                    NSLog("[AppleAuthService] ⚠️ GrandSlam 认证网络瞬断，0.6 秒后重试 (%d/%d): %@",
                          transientProvisionRetries, maxTransientProvisionRetries, primaryError.localizedDescription)
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    continue
                }
                
                NSLog("[AppleAuthService] ⚠️ 认证未通过，已禁止多节点自动轮询重试以保护账号安全: %@", primaryError.localizedDescription)
                
                // 严格防风控策略：遇到明确风控/锁号/限流错误立即熔断 60 秒并提示用户手动排查。
                // -29004 发生在账号/密码校验之前，不会锁号，不触发熔断冷却。
                let isAccountLocked = desc.contains("-20209") || desc.contains("iforgot") || desc.contains("locked")
                let isRiskControl = desc.contains("-20970") || desc.contains("-22406") || desc.contains("-22410") || desc.contains("-22421") || desc.contains("-332000") || desc.contains("-80045") || desc.contains("-80046") || desc.contains("-45061") || desc.contains("-23782") || desc.contains("this action could not be completed")
                if isAccountLocked || isRiskControl {
                    Self.tripRiskCircuitBreaker(for: cleanAppleID, seconds: isAccountLocked ? 120 : 60)
                }
                if desc.contains("-332000") {
                    throw AuthError.apiError("Apple 认证服务临时限流 (-332000)，请等待 1~2 分钟后再试，或在「Anisette 引擎」切换远程节点（如 https://ani.oily.cn:7443）。")
                }
                if desc.contains("-22410") || desc.contains("this action could not be completed") {
                    throw AuthError.apiError("苹果认证服务器临时拒绝了本次登录 (-22410)，通常因当前 Anisette 节点或网络触发风控。\n💡 建议：1. 稍等 1 分钟再试（已开启防风控冷却保护）；2. 切换网络或手动更换独享/稳定 Anisette 节点。")
                }
                
                throw primaryError
            }
        }
    }
    
    private func executeGrandSlamAuth(
        cleanAppleID: String,
        actualPassword: String,
        anisetteData: ALTAnisetteData
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var continuationResumed = false
            let resumeAuth: (Result<Void, Error>) -> Void = { [weak self] result in
                guard let self else { return }
                self.twoFactorStateLock.lock()
                let initialContinuation: CheckedContinuation<Void, Error>?
                let secondContinuation: CheckedContinuation<Void, Error>?
                if !continuationResumed {
                    continuationResumed = true
                    initialContinuation = continuation
                    secondContinuation = nil
                } else {
                    initialContinuation = nil
                    secondContinuation = self.pendingAuthContinuation
                    self.pendingAuthContinuation = nil
                }
                self.twoFactorStateLock.unlock()

                if let target = initialContinuation ?? secondContinuation {
                    switch result {
                    case .success:
                        target.resume(returning: ())
                    case .failure(let err):
                        target.resume(throwing: err)
                    }
                }
            }
            
            ALTAppleAPI.shared.anisetteDataAsyncProvider = { [weak self] (callback: @escaping (ALTAnisetteData?) -> Void) in
                guard let self = self else { callback(nil); return }
                Task {
                    do {
                        let fresh = try await self.fetchResolvedAnisetteData(accountScope: cleanAppleID)
                        callback(fresh)
                    } catch {
                        NSLog("[AppleAuthService] ⚠️ 2FA 二次握手刷新指纹失败: %@", error.localizedDescription)
                        callback(nil)
                    }
                }
            }
            
            ALTAppleAPI.shared.authenticate(
                appleID: cleanAppleID,
                password: actualPassword,
                anisetteData: anisetteData,
                verificationHandler: { [weak self] (submitVerificationCode: (@escaping (String?) -> Void)) in
                    guard let self = self else { return }
                    
                    self.twoFactorStateLock.lock()
                    self.pendingTwoFactorCompletion = submitVerificationCode
                    self.twoFactorStateLock.unlock()
                    
                    resumeAuth(.failure(AuthError.requiresTwoFactor(securityCodeLength: 6)))
                },
                completionHandler: { [weak self] (account: ALTAccount?, session: ALTAppleAPISession?, error: Error?) in
                    guard let self = self else { return }
                    
                    if let error = error {
                        // 🌟 核心防误杀：认证失败切勿随意重置本地指纹与 adi.pb 缓存，避免设备频繁重注册触发 -80046 账号风控
                        let desc = error.localizedDescription.lowercased()
                        
                        let nsErr = error as NSError
                        let is2FA = nsErr.code == 1004 ||
                                    desc.contains("two-factor") ||
                                    desc.contains("secondaryauth") ||
                                    desc.contains("验证码") ||
                                    (nsErr.domain == "ALTAppleAPIErrorDomain" && nsErr.code == 1004) ||
                                    (nsErr.domain == "ALTAppleAPIErrorDomain" && nsErr.code == 18)
                        // 验证码错误（-21669）也必须留在输入页重试，但绝不能误报成“已发送新验证码”
                        let isIncorrectCode = desc.contains("验证码不正确") ||
                                    (nsErr.domain == "ALTAppleAPIErrorDomain" && nsErr.code == 19)
                        
                        let throwErr: Error
                        if isIncorrectCode {
                            throwErr = AuthError.invalidCredentials("验证码不正确，请输入受信任设备上显示的最新 6 位数字")
                        } else if is2FA {
                            throwErr = AuthError.requiresTwoFactor(securityCodeLength: 6)
                        } else {
                            throwErr = AuthError.invalidCredentials(error.localizedDescription)
                        }
                        
                        resumeAuth(.failure(throwErr))
                        return
                    }
                    
                    guard let session = session, !session.authToken.isEmpty else {
                        let err = AuthError.invalidCredentials("苹果服务器未返回有效的 Session Token")
                        resumeAuth(.failure(err))
                        return
                    }
                    
                    let token = session.authToken
                    // 持久化保存 Xcode 开发者 Session Token、DSID 与长效 GrandSlam 票据 (idmsToken/sk/c)
                    SecureStore.set(token, for: self.sessionTokenKey)
                    SecureStore.set(session.dsid, for: self.dsidKey)
                    let currentCfg = AutoSignConfig.loadCurrent()
                    let aniData = session.anisetteData
                    if let idms = session.idmsToken, !idms.isEmpty,
                       let sk = session.sessionKey, !sk.isEmpty,
                       let c = session.identityCookie, !c.isEmpty {
                        let skB64 = sk.base64EncodedString()
                        let cB64 = c.base64EncodedString()
                        SecureStore.set(idms, for: self.idmsTokenKey)
                        SecureStore.set(skB64, for: self.sessionKeyB64Key)
                        SecureStore.set(cB64, for: self.identityCookieB64Key)
                        self.saveGrandSlamTicketToDisk(
                            appleID: account?.appleID ?? cleanAppleID,
                            dsid: session.dsid,
                            authToken: token,
                            idmsToken: idms,
                            skB64: skB64,
                            cB64: cB64,
                            boundMachineID: aniData.machineID,
                            boundAnisetteMode: currentCfg.anisetteMode.rawValue
                        )
                        NSLog("[AppleAuthService] 🎫 已双轨持久化长效 GrandSlam 票据 (Keychain + 沙盒文件，绑定 MID: %@…)，后续 1100 过期将自动免密无感刷新", String(aniData.machineID.prefix(8)))
                    }
                    if let acc = account {
                        SecureStore.set(acc.appleID, for: self.appleIDKey)
                        SecureStore.set(acc.identifier, for: self.accountIDKey)
                        SecureStore.set(acc.name, for: self.accountNameKey)
                    } else {
                        SecureStore.set(cleanAppleID, for: self.appleIDKey)
                    }
                    
                    // 🌟 持久化保存登录时绑定的硬件会话指纹，保证后续所有请求机器指纹绝对一致，避免 1100
                    if let encoded = try? JSONSerialization.data(withJSONObject: aniData.json(), options: []) {
                        UserDefaults.standard.set(encoded, forKey: self.savedSessionAnisetteKey)
                        NSLog("[AppleAuthService] 💾 成功持久化保存登录时绑定的硬件会话指纹 (MachineID: %@)", aniData.machineID)
                    }
                    Self.sessionCacheLock.lock()
                    Self.sessionAnisetteCache = CachedSessionAnisette(
                        data: aniData.copy() as! ALTAnisetteData,
                        mode: currentCfg.anisetteMode,
                        serverURL: currentCfg.anisetteServerURL,
                        accountScope: (account?.appleID ?? cleanAppleID).trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                        timestamp: Date()
                    )
                    Self.sessionCacheLock.unlock()
                    
                    // 🌟 同步保存至 SideSigner 开发者会话目录，让二进制签名器无缝使用
                    SigningBackendRegistry.shared.current.saveDeveloperSession(
                        token: token,
                        dsid: session.dsid,
                        appleID: cleanAppleID
                    )
                    AppleAccountStore.shared.upsertFromActiveSession(email: account?.appleID ?? cleanAppleID)
                    
                    resumeAuth(.success(()))
                }
            )
        }
    }
    
    // MARK: - 独立登录流程 (第二步: 提交 6 位验证码，永久换取 Token)
    
    public func completeLoginWithTwoFactor(code: String) async throws {
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCode.isEmpty else {
            throw AuthError.requiresTwoFactor(securityCodeLength: 6)
        }
        
        NSLog("[AppleAuthService] 正在向 Apple GrandSlam 提交 6 位验证码...")
        print("[AppleAuthService] 正在向 Apple GrandSlam 提交 6 位验证码...")
        
        twoFactorStateLock.lock()
        let pendingCompletion = self.pendingTwoFactorCompletion
        self.pendingTwoFactorCompletion = nil
        twoFactorStateLock.unlock()

        guard let pendingCompletion else {
            throw AuthError.invalidCredentials("认证上下文已过期，请重新点击登录")
        }
        
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            twoFactorStateLock.lock()
            let previousContinuation = self.pendingAuthContinuation
            self.pendingAuthContinuation = continuation
            twoFactorStateLock.unlock()
            previousContinuation?.resume(throwing: CancellationError())
            
            // 提交 6 位验证码至苹果 validate 接口
            pendingCompletion(cleanCode)
        }
    }
    
    // MARK: - 确保真机设备在 Apple 开发者中心注册 (深度对齐 SideStore DeviceRegistrationFlow)
    
    public func ensureDeviceRegistered(
        udid: String,
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws {
        let cleanUDID = udid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUDID.isEmpty else { return }
        
        let devices: [ALTDevice] = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchDevices(for: team, session: session) { devices, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: devices ?? [])
                }
            }
        }
        
        let isRegistered = devices.contains { dev in
            dev.identifier.caseInsensitiveCompare(cleanUDID) == .orderedSame
        }
        
        if isRegistered {
            NSLog("[AppleAuthService] ✅ 当前真机设备已在苹果开发者中心处于注册状态 (UDID: %@)", cleanUDID)
            return
        }
        
        let deviceName = await MainActor.run { UIDevice.current.name }
        NSLog("[AppleAuthService] 正在向苹果开发者中心注册当前真机设备: %@ (UDID: %@)...", deviceName, cleanUDID)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ALTAppleAPI.shared.registerDevice(name: deviceName, identifier: cleanUDID, team: team, session: session) { dev, error in
                if let error = error {
                    let desc = error.localizedDescription.lowercased()
                    if desc.contains("already") || desc.contains("registered") {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: error)
                    }
                } else {
                    continuation.resume()
                }
            }
        }
        NSLog("[AppleAuthService] 🎉 成功向苹果开发者中心注册真机设备: %@ (UDID: %@)！", deviceName, cleanUDID)
    }
    
    // MARK: - Team 选择收敛（TeamResolver）
    
    /// 当前登录 Apple ID 的记忆分键（小写）；读取顺序沿用本服务既有存取：Keychain → UserDefaults → 配置
    private func teamMemoryAccountKey() -> String {
        let raw = SecureStore.value(for: appleIDKey)
            ?? UserDefaults.standard.string(forKey: appleIDKey)
            ?? AutoSignConfig.loadCurrent().appleID
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    
    /// 读取当前账号记忆的签名 Team ID（AutoSignConfig.selectedTeamIDByAppleID）；从未选过返回 nil
    private func rememberedTeamID() -> String? {
        let key = teamMemoryAccountKey()
        guard !key.isEmpty else { return nil }
        let saved = AutoSignConfig.loadCurrent().selectedTeamIDByAppleID[key]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (saved?.isEmpty == false) ? saved : nil
    }
    
    /// 写入/清除当前账号的签名 Team 记忆。持久化统一走 AutoSignManager.saveConfig() 单一入口
    /// （避免服务层直写 UserDefaults 与管理器内存副本互相覆盖），写法与本文件既有的 certInfo 同步一致；
    /// 值未变化时不落盘。
    private func updateRememberedTeamID(_ teamID: String?) {
        let key = teamMemoryAccountKey()
        guard !key.isEmpty else { return }
        let normalized = teamID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let newValue = (normalized?.isEmpty == false) ? normalized : nil
        Task { @MainActor in
            if AutoSignManager.shared.config.selectedTeamIDByAppleID[key] == newValue { return }
            if let newValue = newValue {
                AutoSignManager.shared.config.selectedTeamIDByAppleID[key] = newValue
            } else {
                AutoSignManager.shared.config.selectedTeamIDByAppleID.removeValue(forKey: key)
            }
            AutoSignManager.shared.saveConfig()
        }
    }
    
    /// 读取上次实际使用的 Team ID 槽（gnoix_apple_team_id）；顺序沿用本文件既有读法：Keychain → UserDefaults
    private func lastUsedTeamID() -> String? {
        let saved = SecureStore.value(for: "gnoix_apple_team_id")
            ?? UserDefaults.standard.string(forKey: "gnoix_apple_team_id")
        let trimmed = saved?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }
    
    /// 把解析出的 Team ID 统一写回槽并同步 certInfo（取代各调用点原先散装的覆写写法）
    private func persistResolvedTeamID(_ realTeamID: String) {
        guard !realTeamID.isEmpty else { return }
        SecureStore.set(realTeamID, for: "gnoix_apple_team_id")
        SecureStore.removeValue(for: "wftv_apple_team_id")
        UserDefaults.standard.set(realTeamID, forKey: "gnoix_apple_team_id")
        Task { @MainActor in
            AutoSignManager.shared.certInfo.teamID = realTeamID
        }
    }
    
    /// Team 选择的统一决策点：从 fetchTeams 的结果中选出本次操作应使用的 Team。
    /// 顺序：显式指定 preferredTeamID（多 Team 精准续签）→ 单 Team 直达（并记入记忆）→ 用户记忆 → 上次实际使用的 Team（槽，命中且无有效记忆时追认为正式记忆）→ 兜底首个（打 warn 日志）。
    /// 解析成功后统一写回槽。前台询问由 Manager 层 pre-flight 负责；后台收紧由 renewAllManagedAppsInBackground 的前置检查负责，本函数只做选择。
    private func resolveTeam(from teams: [ALTTeam], preferredTeamID: String? = nil) -> ALTTeam? {
        guard let first = teams.first else { return nil }
        
        let resolved: ALTTeam
        if let preferred = preferredTeamID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preferred.isEmpty,
           let matched = teams.first(where: { $0.identifier.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(preferred) == .orderedSame }) {
            resolved = matched
        } else if teams.count == 1 {
            resolved = first
            // 单 Team 时把选择记入记忆：将来该账号新增 Team 时已有明确选择，不必重新决策
            updateRememberedTeamID(first.identifier)
        } else {
            let remembered = rememberedTeamID()
            if let remembered = remembered,
               let matched = teams.first(where: { $0.identifier.trimmingCharacters(in: .whitespacesAndNewlines) == remembered }) {
                resolved = matched
            } else {
                if remembered != nil {
                    // 记忆指向的 Team 已不在列表（被移出/已解散），清除失效记忆后继续走槽/兜底
                    updateRememberedTeamID(nil)
                }
                if let lastUsed = lastUsedTeamID(),
                   let matched = teams.first(where: { $0.identifier.trimmingCharacters(in: .whitespacesAndNewlines) == lastUsed }) {
                    resolved = matched
                    // 追认：走到此分支说明当前无有效记忆（从未选过，或旧记忆已失效并在上方清除），
                    // 而槽里是该账号过去实际签出成功所用的 Team——把它落盘为正式记忆，
                    // 存量用户自此走「记忆」分支，后台续签的前置检查也不再依赖槽兜底。
                    // updateRememberedTeamID 内部对未变化的值不重复落盘。
                    updateRememberedTeamID(matched.identifier)
                } else {
                    NSLog("[AppleAuthService] ⚠️ 当前账号有 %d 个开发者 Team 且无已保存选择，暂用列表首个 (%@)；后续版本将引导用户选择签名 Team", teams.count, first.identifier)
                    resolved = first
                }
            }
        }
        
        lastResolvedTeamIsPaidDeveloper = (resolved.type == .individual || resolved.type == .organization)
        persistResolvedTeamID(resolved.identifier.trimmingCharacters(in: .whitespacesAndNewlines))
        return resolved
    }
    
    /// 仅供 UI 展示与用户选择：拉取当前账号的全部开发者 Team 列表。
    /// 只取列表——不做任何选择、不写槽（gnoix_apple_team_id）、不改记忆；选择权留给用户与 resolveTeam。
    /// 会话取法与 revokeSingleDevelopmentCertificate 等站点一致：直读已存 Session Token，不新开会话路径。
    public func fetchAvailableTeams(completion: @escaping (Result<[ALTTeam], Error>) -> Void) {
        Task {
            do {
                completion(.success(try await loadAvailableTeams()))
            } catch {
                completion(.failure(error))
            }
        }
    }
    
    private func loadAvailableTeams() async throws -> [ALTTeam] {
        guard let token = getStoredSessionToken(), !token.isEmpty else {
            throw AuthError.notLoggedIn
        }
        let dsid = SecureStore.value(for: dsidKey) ?? ""
        let appleID = SecureStore.value(for: appleIDKey) ?? SigningBackendRegistry.shared.current.getSavedAppleID() ?? ""
        let accountID = SecureStore.value(for: accountIDKey) ?? ""
        let anisetteData = try await getSessionAnisetteData(fallbackServerURL: AutoSignConfig.loadCurrent().anisetteServerURL)
        let session = ALTAppleAPISession(dsid: dsid, authToken: token, anisetteData: anisetteData)
        let account = ALTAccount()
        account.appleID = appleID
        account.identifier = accountID
        
        return try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchTeams(for: account, session: session) { teams, error in
                if let error = error {
                    continuation.resume(throwing: AuthError.apiError("获取开发者 Team 失败: \(error.localizedDescription)"))
                } else if let teams = teams, !teams.isEmpty {
                    continuation.resume(returning: teams)
                } else {
                    continuation.resume(throwing: AuthError.noActiveTeams)
                }
            }
        }
    }
    
    /// 清洗提交给苹果的 App ID 注册名（GitHub issue #10）：苹果 addAppId 只接受 ASCII 字母/数字/空格/连字符/句点。
    /// ObjC 层 AltSign 自带的清洗用 alphanumericCharacterSet，会放行中文等 Unicode 字母，仍被苹果以
    /// ALTAppleAPIErrorInvalidAppIDName 拒绝，故在 Swift 层按 ASCII 白名单再清洗一遍。
    /// 台账按 Bundle ID 匹配（与名称无关），清洗注册名不会导致重复注册；合规名称清洗后原样不变。
    static func sanitizedAppIDName(_ rawName: String?, bundleID: String) -> String {
        func clean(_ s: String) -> String {
            var out = ""
            var lastWasSpace = false
            for scalar in s.unicodeScalars {
                let v = scalar.value
                let isAllowed = (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 45 || v == 46
                if isAllowed {
                    out.unicodeScalars.append(scalar)
                    lastWasSpace = false
                } else if v == 32, !lastWasSpace, !out.isEmpty {
                    out.append(" ")
                    lastWasSpace = true
                }
            }
            while out.hasSuffix(" ") { out.removeLast() }
            if out.count > 50 {
                out = String(out.prefix(50))
                while out.hasSuffix(" ") { out.removeLast() }
            }
            return out
        }
        let cleaned = clean(rawName ?? "")
        if !cleaned.isEmpty { return cleaned }
        let lastComponent = bundleID.split(separator: ".").last.map(String.init) ?? ""
        let cleanedComponent = clean(lastComponent)
        if !cleanedComponent.isEmpty {
            let candidate = "Gnoix " + cleanedComponent
            return candidate.count > 50 ? String(candidate.prefix(50)) : candidate
        }
        return "Gnoix App"
    }
    
    // MARK: - 使用持久化 Token 与 GrandSlam 会话向苹果真实申请 7 天描述文件

    /// 尝试直接复用当前宿主 App 内嵌的有效描述文件，跳过 Apple 开发者接口的 Team/AppID/AppGroup/Profile 往返。
    /// 仅在 Bundle ID、Team、签名证书、真机 UDID、有效期（>48 小时）及关键权限全部严格匹配时复用；
    /// 任一条件不满足返回 nil，调用方继续走原有云端完整签发流程。
    public func tryReuseHostEmbeddedProfile(
        expectedBundleID: String,
        expectedTeamID: String?,
        targetCertificateSHA1: String?,
        targetDeviceUDID: String?,
        enableAppGroups: Bool,
        requestedAppGroups: [String],
        originalEntitlements: [String: Any]?
    ) -> (profileData: Data, actualBundleID: String)? {
        let fm = FileManager.default
        let candidates: [URL] = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
        ].compactMap { $0 }
        guard let profileURL = candidates.first(where: { fm.fileExists(atPath: $0.path) }),
              let profileData = try? Data(contentsOf: profileURL), !profileData.isEmpty,
              let profile = ALTProvisioningProfile(data: profileData) else {
            return nil
        }

        func boolTrue(_ value: Any?) -> Bool {
            if let b = value as? Bool { return b }
            if let n = value as? NSNumber { return n.boolValue }
            return false
        }

        // 1. 有效期必须仍有充足余量，避免把临近过期的旧描述文件继续签进新包
        guard profile.expirationDate.timeIntervalSinceNow > 48 * 3600 else { return nil }

        // 2. Bundle ID 必须与本次签名目标完全一致（不能是通配符）
        let expectedID = expectedBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expectedID.isEmpty,
              !profile.bundleIdentifier.contains("*"),
              profile.bundleIdentifier == expectedID else {
            return nil
        }

        // 3. Team ID 必须与当前 Apple ID 生效 Team 一致
        if let expectedTeamID = expectedTeamID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expectedTeamID.isEmpty,
           profile.teamIdentifier.caseInsensitiveCompare(expectedTeamID) != .orderedSame {
            return nil
        }

        // 4. 描述文件必须包含本次即将使用的签名证书
        guard let targetSHA1 = targetCertificateSHA1?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !targetSHA1.isEmpty else {
            return nil
        }
        let profileCertSHA1s = Set(profile.certificates.compactMap { cert -> String? in
            guard let certData = cert.data else { return nil }
            return Insecure.SHA1.hash(data: certData).map { String(format: "%02x", $0) }.joined().lowercased()
        })
        guard profileCertSHA1s.contains(targetSHA1) else { return nil }

        // 5. 必须已授权当前真机 UDID
        if let udid = targetDeviceUDID?.trimmingCharacters(in: .whitespacesAndNewlines), !udid.isEmpty {
            guard profile.deviceIDs.contains(where: { $0.caseInsensitiveCompare(udid) == .orderedSame }) else {
                return nil
            }
        }

        // 6. 必须为开发描述文件（get-task-allow），与 Apple ID 7 天签名通道一致
        guard boolTrue(profile.entitlements[.getTaskAllow]) else { return nil }

        // 7. App Group 权限必须覆盖本次应用声明的全部组
        if enableAppGroups {
            var expectedGroups: [String] = requestedAppGroups
            if let originalGroups = originalEntitlements?["com.apple.security.application-groups"] as? [String] {
                expectedGroups.append(contentsOf: originalGroups)
            }
            let profileGroupSet = Set(((profile.entitlements[.appGroups] as? [String]) ?? []).map { $0.lowercased() })
            for group in expectedGroups where !group.isEmpty {
                if !profileGroupSet.contains(group.lowercased()) {
                    return nil
                }
            }
        }

        // 8. 应用声明的核心扩展权限必须已包含在描述文件中
        if let originalEntitlements = originalEntitlements {
            if boolTrue(originalEntitlements["com.apple.developer.kernel.increased-memory-limit"]),
               !boolTrue(profile.entitlements[.increasedMemoryLimit]) {
                return nil
            }
            if boolTrue(originalEntitlements["com.apple.developer.kernel.extended-virtual-addressing"]),
               !boolTrue(profile.entitlements[.extendedVirtualAddressing]) {
                return nil
            }
        }

        return (profileData, profile.bundleIdentifier)
    }

    public func fetchLatestProfileWithStoredToken(
        bundleID: String,
        appName: String? = nil,
        anisetteServerURL: String,
        targetCertificateSHA1: String? = nil,
        targetDeviceUDID: String? = nil,
        preserveExactBundleID: Bool = false,
        enableAppGroups: Bool = true,
        requestedAppGroups: [String] = [],
        originalEntitlements: [String: Any]? = nil,
        retryOnExpired: Bool = true,
        forceCanonicalHostID: Bool = false,
        expectedTeamID: String? = nil,
        rejectCrossTeamBundleID: Bool = false
    ) async throws -> (profileData: Data, actualBundleID: String) {
        let (token, validDSID, appleID) = try await ensureValidSessionAndCredentials(anisetteServerURL: anisetteServerURL)
        let accountID = SecureStore.value(for: accountIDKey) ?? UserDefaults.standard.string(forKey: accountIDKey) ?? ""
        
        do {
            // 1. 获取会话一致性的 Anisette 硬件指纹 (复用登录时的设备特征，杜绝 1100)
            let anisetteData = try await getSessionAnisetteData(fallbackServerURL: anisetteServerURL)
            
            let session = ALTAppleAPISession(dsid: validDSID, authToken: token, anisetteData: anisetteData)
            let account = ALTAccount()
            account.appleID = appleID
            account.identifier = accountID
        
        // 2. 从苹果服务器查询 Team 列表
        let teams: [ALTTeam] = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchTeams(for: account, session: session) { teams, error in
                if let error = error {
                    continuation.resume(throwing: AuthError.apiError("获取开发者 Team 失败: \(error.localizedDescription)"))
                } else if let teams = teams, !teams.isEmpty {
                    continuation.resume(returning: teams)
                } else {
                    continuation.resume(throwing: AuthError.noActiveTeams)
                }
            }
        }
        
        guard let team = resolveTeam(from: teams, preferredTeamID: expectedTeamID) else {
            throw AuthError.noActiveTeams
        }
        
        // Team 的选择与 gnoix_apple_team_id 槽位同步已收敛到 resolveTeam，此处只取规范化后的 Team ID 供后续链路使用
        let realTeamID = team.identifier.trimmingCharacters(in: .whitespacesAndNewlines)

        // 实时回写当前账号的真实 Team ID，确保多账号库与防跨账号拦截始终准确
        AppleAccountStore.shared.updateQuotaSnapshot(
            forEmail: appleID,
            used: nil,
            max: nil,
            teamID: realTeamID,
            teamName: team.name
        )

        // 🛑 终极防误占配额拦截：在注册设备/拉取 App ID/新建 App ID 之前，强校验目标应用的归属 Team 与当前账号 Team 一致
        if let expected = expectedTeamID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expected.isEmpty,
           expected.caseInsensitiveCompare(realTeamID) != .orderedSame {
            NSLog("[AppleAuthService] 🛑 跨账号防误占拦截: 目标应用归属 Team=%@, 当前账号(%@) Team=%@", expected, appleID, realTeamID)
            throw AuthError.apiError("跨账号保护拦截：该应用属于 Team \(expected)，与当前账号（\(appleID) / \(realTeamID)）不一致，已中止续签以防浪费 App ID 配额。")
        }
        if rejectCrossTeamBundleID && !preserveExactBundleID,
           !IPAParserService.isHostApplication(bundleID: bundleID, appName: appName, specificTeamID: realTeamID),
           let embeddedTeam = IPAParserService.extractEmbeddedTeamID(from: bundleID),
           embeddedTeam.caseInsensitiveCompare(realTeamID) != .orderedSame {
            NSLog("[AppleAuthService] 🛑 BundleID 内嵌 Team 防误占拦截: bundleID=%@, embeddedTeam=%@, 当前账号(%@) Team=%@", bundleID, embeddedTeam, appleID, realTeamID)
            throw AuthError.apiError("跨账号保护拦截：目标 Bundle ID（\(bundleID)）属于 Team \(embeddedTeam)，与当前账号（\(appleID) / \(realTeamID)）不一致，已中止续签以防浪费 App ID 配额。")
        }
        
        // 🌟 核心对齐 SideStore DeviceRegistrationFlow：自动检测并向开发者中心注册当前真机设备
        let memoryUDID = await MainActor.run { AutoSignManager.shared.pairingFile?.udid }
        let resolvedUDID: String? = {
            if let targetDeviceUDID = targetDeviceUDID, !targetDeviceUDID.isEmpty {
                return targetDeviceUDID
            }
            if let memoryUDID = memoryUDID, !memoryUDID.isEmpty {
                return memoryUDID
            }
            if let data = UserDefaults.standard.data(forKey: "gnoix_autosign_pairing_v1") ?? UserDefaults.standard.data(forKey: "wftv_autosign_pairing_v1") ?? UserDefaults.standard.data(forKey: "wftv_pairing_file") {
                if let index = try? JSONDecoder().decode(PairingFileIndex.self, from: data), !index.udid.isEmpty {
                    return index.udid
                }
                if let savedPairing = try? JSONDecoder().decode(PairingFile.self, from: data), !savedPairing.udid.isEmpty {
                    return savedPairing.udid
                }
            }
            return nil
        }()
        
        if let currentUDID = resolvedUDID, !currentUDID.isEmpty {
            do {
                try await ensureDeviceRegistered(udid: currentUDID, team: team, session: session)
            } catch {
                NSLog("[AppleAuthService] ⚠️ 自动注册真机设备至开发者中心返回提示: %@", error.localizedDescription)
            }
        }
        
        // 3. 从苹果服务器查询当前 Team 下已注册的 App ID 列表
        let appIDs: [ALTAppID] = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchAppIDs(for: team, session: session) { appIDs, error in
                if let error = error {
                    continuation.resume(throwing: AuthError.apiError("获取 App ID 列表失败: \(error.localizedDescription)"))
                } else {
                    continuation.resume(returning: appIDs ?? [])
                }
            }
        }
        
        // 🌟 统一且唯一的固定命名规则（2026-11 收敛）：
        // 宿主：直接使用「当前真实安装的宿主 Bundle ID」，不再虚构 cn.oily.Gnoix.<teamID>。
        //       描述文件必须与最终写进 IPA 的 CFBundleIdentifier 完全一致，任何额外的
        //       "同义" App ID 都会白占每周 10 个免费配额，且换来一份签不上的描述文件。
        // 插件：固定 = 宿主 Bundle ID + .gnoixprocess
        // ── 宿主固定 ID 规范（对齐苹果原始大写 Team ID，无缝兼容 siboot / SideStore / 历史小写 ID）──
        // 主 ID   : cn.oily.gnoix.<TEAMID>（默认大写 Team ID；查找云端已有条目时大小写不敏感，老用户小写 ID 自动复用）
        // 备用 ID : cn.oily.gnoix.<TEAMID>.bk1 / .bk2 / .bk3（主 ID 被其它 Team 占用时逐级回退）
        // 插件 ID : <宿主实际ID>.gnoixprocess（前缀严格跟随宿主真实大小写，满足 iOS installd 校验）
        // 这样无论用户用 siboot/SideStore/全能签/爱思还是 Xcode 安装，只要登录的是同一个 Apple ID，
        // 拿到的永远是同一个 App ID，绝不会因为宿主 bundle id 变化而反复新建、吃掉每周配额。
        let teamSuffix = realTeamID.uppercased()
        let teamSuffixLower = realTeamID.lowercased()
        let canonicalHostBundleID = "cn.oily.gnoix.\(teamSuffix)"
        let hostFallbackBundleIDs: [String] = (1...3).map { "\(canonicalHostBundleID).bk\($0)" }
        let hostCandidateBundleIDs: [String] = [canonicalHostBundleID] + hostFallbackBundleIDs
        // 当前进程真实运行的 ID（可能是 siboot 大写、历史小写或全能签装上去的自定义 ID）
        let currentHostBundleID = Bundle.main.bundleIdentifier ?? canonicalHostBundleID

        let hostFixedBundleID = canonicalHostBundleID
        let resolvedHostIDForExt: String = {
            // 强制规范化迁移时，绝不沿用非规范的 currentHostBundleID 作为前缀
            if forceCanonicalHostID {
                if let existingHost = appIDs.first(where: { item in
                    hostCandidateBundleIDs.contains { $0.caseInsensitiveCompare(item.bundleIdentifier) == .orderedSame }
                }) {
                    return existingHost.bundleIdentifier
                }
                if hostCandidateBundleIDs.contains(where: { $0.caseInsensitiveCompare(currentHostBundleID) == .orderedSame }),
                   let exactCurrent = appIDs.first(where: { $0.bundleIdentifier == currentHostBundleID }) {
                    return exactCurrent.bundleIdentifier
                }
                return hostFixedBundleID
            }
            // 优先精确匹配当前正在运行的宿主 Bundle ID（iOS installd 严格区分大小写，如 cn.oily.Gnoix.<TEAM> vs cn.oily.gnoix.<TEAM>）
            if let exactCurrent = appIDs.first(where: { $0.bundleIdentifier == currentHostBundleID }) {
                return exactCurrent.bundleIdentifier
            }
            if let existingHost = appIDs.first(where: { item in
                hostCandidateBundleIDs.contains { $0.caseInsensitiveCompare(item.bundleIdentifier) == .orderedSame }
            }) {
                return existingHost.bundleIdentifier
            }
            if hostCandidateBundleIDs.contains(where: { $0.caseInsensitiveCompare(currentHostBundleID) == .orderedSame }) {
                return currentHostBundleID
            }
            return hostFixedBundleID
        }()
        let extFixedBundleID = "\(resolvedHostIDForExt).gnoixprocess"
        
        let hostRealBundleID = currentHostBundleID
        let cleanHostBaseID = IPAParserService.stripAllTeamIDSuffixes(from: hostRealBundleID, specificTeamID: realTeamID).lowercased()
        
        // 智能判定是否为宿主应用或宿主的 .gnoixprocess / .liveprocess 多任务进程扩展
        let trimmedInputBundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLiveProcessExtension = IPAParserService.isMultitaskProcessExtension(trimmedInputBundleID, specificTeamID: realTeamID)
        // 关键隔离：只有属于 Gnoix 宿主的子进程扩展（cn.oily.gnoix.*）才锁定复用宿主 extFixedBundleID；
        // 第三方多任务宿主（如 LiveContainer: com.kdt.livecontainer.*）的扩展必须严格使用其自身父级前缀，
        // 绝不能错配成 Gnoix 的扩展描述文件，否则 iOS 会因扩展 BundleID 与描述文件不匹配直接报「不再可用」！
        let lowerInputID = trimmedInputBundleID.lowercased()
        let isGnoixHostExtension = isLiveProcessExtension && (
            lowerInputID.hasPrefix("\(cleanHostBaseID).")
            || lowerInputID.hasPrefix("cn.oily.gnoix.")
        )
        let expectedParentPrefix: String? = {
            guard isLiveProcessExtension else { return nil }
            let parts = trimmedInputBundleID.components(separatedBy: ".")
            if parts.count >= 2 {
                return parts.dropLast().joined(separator: ".")
            }
            if isGnoixHostExtension {
                return resolvedHostIDForExt
            }
            return nil
        }()
        let isHostApp = !preserveExactBundleID && !isLiveProcessExtension && IPAParserService.isHostApplication(bundleID: trimmedInputBundleID, appName: appName, specificTeamID: realTeamID)
        let effectiveBundleID = isHostApp ? hostFixedBundleID : (isGnoixHostExtension ? extFixedBundleID : trimmedInputBundleID)
        
        // 彻底清洗并剥离传入 Bundle ID 的全部 Team ID 前后缀，提取干净的基础根标识符
        let baseBundleID = IPAParserService.stripAllTeamIDSuffixes(from: effectiveBundleID, specificTeamID: realTeamID).lowercased()
        let canonicalWithTeam: String = {
            if isHostApp {
                return hostFixedBundleID
            }
            if isGnoixHostExtension {
                return extFixedBundleID
            }
            if isLiveProcessExtension || preserveExactBundleID {
                // 扩展（如 GnoixShareExtension / LiveProcess）保持父级 BundleID.<extSuffix> 完整结构，绝不改动父级前缀或追加重复 TeamID
                return trimmedInputBundleID
            }
            if baseBundleID.hasSuffix(".\(teamSuffixLower)") || effectiveBundleID.lowercased().hasSuffix(".\(teamSuffixLower)") {
                return baseBundleID
            }
            return "\(baseBundleID).\(teamSuffix)"
        }()
        
        // 与 SideStore 保持一致：免费账号删除 App ID 并不会退还本周 7 天新建配额，反而会让条目从 listAppIds 消失，因此严禁自动删除任何已有 App ID。
        
        // 打印云端已注册 App ID 列表，便于排查诊断
        let appIDSummary = appIDs.map { "\($0.name)[\($0.identifier)]: \($0.bundleIdentifier)" }.joined(separator: ", ")
        NSLog("[AppleAuthService] 🔍 苹果开发者中心当前 Team (%@) 已注册 App ID 列表 (%d 个): %@", realTeamID, appIDs.count, appIDSummary)
        
        // 🌟 用户明确指定多任务插件三段式识别规则：
        // 1. bundle ID 分成三部分：应用ID，team ID，liveprocess / gnoixprocess
        // 2. 关于怎么识别应用ID：用当前 team ID（大小写都行），识别 bundle ID 中 team ID 之前的就是应用ID
        // 3. 只要包含这三个字符串就直接复用！
        let detectedAppID: String = {
            let lowerB = trimmedInputBundleID.lowercased()
            let lowerT = realTeamID.lowercased()
            if !lowerT.isEmpty, let range = lowerB.range(of: lowerT) {
                var prefix = String(trimmedInputBundleID[..<range.lowerBound])
                if prefix.hasSuffix(".") { prefix.removeLast() }
                if !prefix.isEmpty { return prefix }
            }
            var clean = trimmedInputBundleID
            for s in [".gnoixprocess", ".liveprocess", "gnoixprocess", "liveprocess"] {
                if clean.lowercased().hasSuffix(s) {
                    clean = String(clean.dropLast(s.count))
                    if clean.hasSuffix(".") { clean.removeLast() }
                    break
                }
            }
            let stripped = IPAParserService.stripAllTeamIDSuffixes(from: clean, specificTeamID: realTeamID)
            return stripped.isEmpty ? clean : stripped
        }()
        
        var appBaseCandidates: [String] = [detectedAppID]
        if isGnoixHostExtension {
            appBaseCandidates.append("cn.oily.gnoix")
            if !cleanHostBaseID.isEmpty && cleanHostBaseID != "cn.oily.gnoix" {
                appBaseCandidates.append(cleanHostBaseID)
            }
        }
        let uniqueAppBases = Array(Set(appBaseCandidates.map { $0.lowercased() }.filter { !$0.isEmpty }))
        
        // 辅助匹配闭包：按多种可能形态全维度智能命中已有 App ID
        func findMatchingAppID(in list: [ALTAppID]) -> ALTAppID? {
            // 0. 🌟 绝对优先：普通续签/覆盖安装优先匹配当前运行宿主；
            //    强制规范化迁移（forceCanonicalHostID）时绝不命中非规范的旧宿主 ID（如 com.zhosix.sidekite.<TEAM>）。
            if isHostApp {
                if !forceCanonicalHostID, let exactMatch = list.first(where: { $0.bundleIdentifier == hostRealBundleID }) {
                    NSLog("[AppleAuthService] 🛡️ 宿主精确命中当前运行 Bundle ID (就地覆盖): %@", exactMatch.bundleIdentifier)
                    return exactMatch
                }
                if let match = list.first(where: { item in
                    hostCandidateBundleIDs.contains { $0.caseInsensitiveCompare(item.bundleIdentifier) == .orderedSame }
                }) {
                    NSLog("[AppleAuthService] 🛡️ 宿主锁定固定/备用 App ID: %@", match.bundleIdentifier)
                    return match
                }
                if !forceCanonicalHostID, let match = list.first(where: {
                    $0.bundleIdentifier.caseInsensitiveCompare(hostRealBundleID) == .orderedSame
                }) {
                    NSLog("[AppleAuthService] 🛡️ 宿主回落锁定当前 Bundle ID: %@", match.bundleIdentifier)
                    return match
                }
                if let match = list.first(where: { item in
                    let b = item.bundleIdentifier.lowercased()
                    return b.contains("cn.oily.gnoix")
                        && !b.contains("gnoixprocess")
                        && !b.contains("liveprocess")
                        && !b.hasSuffix(".share")
                        && !b.contains("shareextension")
                        && !b.hasSuffix(".widget")
                }) {
                    NSLog("[AppleAuthService] 🛡️ 宿主强制复用云端已有 App ID: %@", match.bundleIdentifier)
                    return match
                }
                if forceCanonicalHostID {
                    NSLog("[AppleAuthService] 🧭 规范化迁移：云端暂无 cn.oily.gnoix 宿主 App ID，跳过旧宿主 %@ 并准备新建 %@", hostRealBundleID, canonicalHostBundleID)
                    return nil
                }
            } else if isLiveProcessExtension {
                // 🌟 多任务插件优先复用规则（用户明确指定）：
                // bundle ID 分成三部分：应用ID，team ID，liveprocess / gnoixprocess
                // 其中 team ID 大小写都行，只要包含这三个字符串就直接复用！等释放了再注册规范的。
                let teamIDLower = realTeamID.lowercased()
                let requestedExt = trimmedInputBundleID.lowercased().contains("gnoixprocess") ? "gnoixprocess" : "liveprocess"
                let alternateExt = requestedExt == "gnoixprocess" ? "liveprocess" : "gnoixprocess"
                
                // 筛选云端所有同时包含这三个字符串的条目：
                // ① 包含应用 ID（team ID 之前的部分，如 cn.oily.gnoix）
                // ② 包含当前 team ID（忽略大小写）
                // ③ 包含 liveprocess 或 gnoixprocess
                let matches3Parts = list.filter { item in
                    let bLower = item.bundleIdentifier.lowercased()
                    let hasAppID = uniqueAppBases.contains { bLower.contains($0) }
                    let hasTeamID = teamIDLower.isEmpty || bLower.contains(teamIDLower)
                    let hasProcess = bLower.contains("liveprocess") || bLower.contains("gnoixprocess")
                    return hasAppID && hasTeamID && hasProcess
                }
                
                if !matches3Parts.isEmpty {
                    // 1. 优先完全一致匹配
                    if let exact = matches3Parts.first(where: {
                        $0.bundleIdentifier.caseInsensitiveCompare(trimmedInputBundleID) == .orderedSame ||
                        (isGnoixHostExtension && $0.bundleIdentifier.caseInsensitiveCompare(extFixedBundleID) == .orderedSame)
                    }) {
                        NSLog("[AppleAuthService] 🛡️ 多任务插件三段式精确锁定已有 App ID: %@", exact.bundleIdentifier)
                        return exact
                    }
                    
                    // 2. 优先匹配当前请求的扩展名 (例如 gnoixprocess)
                    if let matchReq = matches3Parts.first(where: { $0.bundleIdentifier.lowercased().contains(requestedExt) }) {
                        NSLog("[AppleAuthService] 🛡️ 多任务插件三段式包含复用 (应用ID: %@, TeamID: %@, %@): %@", detectedAppID, realTeamID, requestedExt, matchReq.bundleIdentifier)
                        return matchReq
                    }
                    
                    // 3. 匹配备用扩展名 (例如 liveprocess)
                    if let matchAlt = matches3Parts.first(where: { $0.bundleIdentifier.lowercased().contains(alternateExt) }) {
                        NSLog("[AppleAuthService] 🛡️ 多任务插件三段式包含复用 (应用ID: %@, TeamID: %@, %@): %@", detectedAppID, realTeamID, alternateExt, matchAlt.bundleIdentifier)
                        return matchAlt
                    }
                    
                    // 4. 返回满足三段式的任意条目直接复用
                    let matched = matches3Parts[0]
                    NSLog("[AppleAuthService] 🛡️ 多任务插件三段式命中已有条目直接复用: %@", matched.bundleIdentifier)
                    return matched
                }
                
                NSLog("[AppleAuthService] ℹ️ 多任务插件：云端暂无满足三段式复用规则的 App ID，等释放后发起注册规范 App ID: %@", canonicalWithTeam)
                return nil
            }

            // 1. 精确匹配
            if let match = list.first(where: { item in
                let raw = item.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
                let rawLower = raw.lowercased()
                
                // 🛡️ 核心防覆盖保护：严格按宿主与第三方区分匹配
                if isHostApp {
                    if forceCanonicalHostID {
                        if hostCandidateBundleIDs.contains(where: { $0.caseInsensitiveCompare(raw) == .orderedSame }) ||
                           rawLower == canonicalHostBundleID.lowercased() {
                            return true
                        }
                    } else if raw.caseInsensitiveCompare(hostRealBundleID) == .orderedSame ||
                       rawLower == "\(cleanHostBaseID).\(teamSuffixLower)" ||
                       rawLower == cleanHostBaseID {
                        return true
                    }
                } else {
                    // 第三方应用绝不匹配宿主 ID
                    if raw.caseInsensitiveCompare(hostRealBundleID) == .orderedSame ||
                       rawLower == "\(cleanHostBaseID).\(teamSuffixLower)" ||
                       rawLower == cleanHostBaseID {
                        return false
                    }
                    if isLiveProcessExtension, let parent = expectedParentPrefix {
                        guard rawLower.hasPrefix(parent.lowercased() + ".") else { return false }
                    }
                    if raw.caseInsensitiveCompare(trimmedInputBundleID) == .orderedSame ||
                       rawLower == canonicalWithTeam.lowercased() ||
                       (!isLiveProcessExtension && rawLower == baseBundleID) {
                        return true
                    }
                }
                
                // 兼容带 Team ID 前缀 (如 836WW7U6VX.cn.oily.Gnoix.836WW7U6VX)
                let prefixWithDot = "\(teamSuffixLower)."
                if rawLower.hasPrefix(prefixWithDot) {
                    let strippedPrefix = String(rawLower.dropFirst(prefixWithDot.count))
                    if isHostApp {
                        if forceCanonicalHostID {
                            if hostCandidateBundleIDs.contains(where: { $0.caseInsensitiveCompare(strippedPrefix) == .orderedSame }) ||
                               strippedPrefix == canonicalHostBundleID.lowercased() {
                                return true
                            }
                        } else if strippedPrefix == hostRealBundleID.lowercased() ||
                           strippedPrefix == "\(cleanHostBaseID).\(teamSuffixLower)" ||
                           strippedPrefix == cleanHostBaseID {
                            return true
                        }
                    } else {
                        if strippedPrefix == hostRealBundleID.lowercased() ||
                           strippedPrefix == "\(cleanHostBaseID).\(teamSuffixLower)" ||
                           strippedPrefix == cleanHostBaseID {
                            return false
                        }
                        if isLiveProcessExtension, let parent = expectedParentPrefix {
                            guard strippedPrefix.hasPrefix(parent.lowercased() + ".") else { return false }
                        }
                        if strippedPrefix == canonicalWithTeam.lowercased() ||
                           (!isLiveProcessExtension && strippedPrefix == baseBundleID) ||
                           strippedPrefix == trimmedInputBundleID.lowercased() {
                            return true
                        }
                    }
                }
                return false
            }) {
                return match
            }
            
            // 2. 规范化比对 (统一剥离 Team ID 前缀后缀后比对根标识符，排除随机后缀)
            // 🚨 关键保护：多任务扩展必须严格满足父级应用 Bundle ID 前缀，严禁跨前缀误匹配历史遗留 App ID！
            if isLiveProcessExtension, let parent = expectedParentPrefix {
                let normTarget = IPAParserService.normalizeBundleIdentifier(baseBundleID, specificTeamID: realTeamID)
                if let match = list.first(where: { item in
                    guard item.bundleIdentifier.lowercased().hasPrefix(parent.lowercased() + ".") else {
                        return false
                    }
                    let normExist = IPAParserService.normalizeBundleIdentifier(item.bundleIdentifier, specificTeamID: realTeamID)
                    if normExist.isEmpty { return false }
                    return normExist == normTarget
                }) {
                    return match
                }
            } else {
                let normTarget = IPAParserService.normalizeBundleIdentifier(baseBundleID, specificTeamID: realTeamID)
                if let match = list.first(where: { item in
                    let normExist = IPAParserService.normalizeBundleIdentifier(item.bundleIdentifier, specificTeamID: realTeamID)
                    if normExist.isEmpty { return false }
                    if !isHostApp && normExist == cleanHostBaseID {
                        return false
                    }
                    return normExist == normTarget
                }) {
                    return match
                }
            }
            
            // 3. 通配符 App ID 兜底复用 (例如 * 或 836WW7U6VX.*)
            // 🚨 注意：多任务扩展需要特定的 App Group 且必须前缀对齐，强制规范化迁移也禁止误命中通配符导致回落旧 ID
            if !isLiveProcessExtension && !forceCanonicalHostID, let wildcard = list.first(where: { $0.bundleIdentifier == "*" || $0.bundleIdentifier.hasSuffix(".*") }) {
                NSLog("[AppleAuthService] 💡 发现通配符 App ID: %@，可直接复用签发描述文件", wildcard.bundleIdentifier)
                return wildcard
            }
            
            // 4. 🌟 仅针对 Gnoix 宿主子进程扩展保底复用（第三方应用如 LiveContainer 严禁跨宿主复用，否则描述文件不匹配导致「不再可用」）
            if isGnoixHostExtension {
                let isGnoixExt = trimmedInputBundleID.lowercased().contains("gnoixprocess")
                let keySuffix = isGnoixExt ? "gnoixprocess" : "liveprocess"
                if let extMatch = list.first(where: { item in
                    let rawLower = item.bundleIdentifier.lowercased()
                    return (rawLower.hasPrefix("\(cleanHostBaseID).") || rawLower.hasPrefix("cn.oily.gnoix."))
                        && rawLower.contains(keySuffix)
                }) {
                    NSLog("[AppleAuthService] 🛡️ 发现已有宿主多任务子进程 App ID: %@，强制直接复用以绝不消耗周配额！", extMatch.bundleIdentifier)
                    return extMatch
                }
            }
            
            return nil
        }
        
        var targetAppID = findMatchingAppID(in: appIDs)
        var actualBundleID = targetAppID?.bundleIdentifier ?? (isHostApp ? canonicalHostBundleID : canonicalWithTeam)
        // 宿主优先采用云端已注册匹配项的真实大小写（确保 Team ID 大小写均能覆盖安装）；
        // 若云端未找到匹配项则使用规范宿主 ID (cn.oily.gnoix.<teamID>)，绝不回落为无 Team ID 的裸 cn.oily.gnoix。
        if isHostApp {
            actualBundleID = targetAppID?.bundleIdentifier ?? canonicalHostBundleID
        } else if isLiveProcessExtension, let matchedExt = targetAppID {
            actualBundleID = matchedExt.bundleIdentifier
        } else if actualBundleID.caseInsensitiveCompare(hostRealBundleID) == .orderedSame {
            actualBundleID = canonicalWithTeam
        }
        
        // 如果苹果开发者中心尚未注册该 App ID，才发起注册
        var didRegisterNewAppID = false
        if targetAppID == nil {
            // 🚨 终极拦截：多任务扩展三段式兜底复用 (包含 应用ID + team ID + liveprocess/gnoixprocess) 保护周配额
            if isLiveProcessExtension {
                let teamIDLower = realTeamID.lowercased()
                if let fallbackExt = appIDs.first(where: { item in
                    let bLower = item.bundleIdentifier.lowercased()
                    let hasAppID = uniqueAppBases.contains { bLower.contains($0) }
                    let hasTeamID = teamIDLower.isEmpty || bLower.contains(teamIDLower)
                    let hasProcess = bLower.contains("liveprocess") || bLower.contains("gnoixprocess")
                    return hasAppID && hasTeamID && hasProcess
                }) {
                    NSLog("[AppleAuthService] 🛡️ 发现满足三段式的进程扩展 %@，直接强制复用！", fallbackExt.bundleIdentifier)
                    targetAppID = fallbackExt
                    actualBundleID = fallbackExt.bundleIdentifier
                }
            }
        }
        
        if targetAppID == nil {
            // 向苹果注册的 Bundle ID：宿主与严格前缀对齐的多任务扩展 (.liveprocess / .gnoixprocess) 保持规范结构
            // 宿主：优先注册固定主 ID；若该 ID 已存在于云端则前面已复用，
            // 这里再挑一个「云端还没有的」候选（主 ID -> bk1..bk3）去注册，
            // 保证被其它 Team 占用时也不会立刻失败。
            let hostRegisterTarget: String = {
                guard isHostApp else { return canonicalWithTeam }
                let taken = Set(appIDs.map { $0.bundleIdentifier.lowercased() })
                return hostCandidateBundleIDs.first { !taken.contains($0.lowercased()) } ?? canonicalHostBundleID
            }()
            let targetToRegister = isHostApp ? hostRegisterTarget : canonicalWithTeam
            let safeName: String = {
                if isHostApp { return "Gnoix" }
                if isLiveProcessExtension { return isGnoixHostExtension ? "Gnoix Process" : "LiveProcess" }
                let sanitized = Self.sanitizedAppIDName(appName, bundleID: baseBundleID)
                if let raw = appName, sanitized != raw {
                    NSLog("[AppleAuthService] App ID 注册名含苹果不支持的字符，已清洗: %@ -> %@", raw, sanitized)
                }
                return sanitized
            }()
            
            do {
                NSLog("[AppleAuthService] 正在向 Apple 开发者中心注册新 App ID: %@ (Name: %@)...", targetToRegister, safeName)
                targetAppID = try await withCheckedThrowingContinuation { continuation in
                    ALTAppleAPI.shared.addAppID(withName: safeName, bundleIdentifier: targetToRegister, team: team, session: session) { newAppID, error in
                        if let error = error {
                            continuation.resume(throwing: error)
                        } else if let newAppID = newAppID {
                            continuation.resume(returning: newAppID)
                        } else {
                            continuation.resume(throwing: AuthError.apiError("注册 App ID 返回空对象"))
                        }
                    }
                }
                actualBundleID = targetToRegister
                didRegisterNewAppID = true
            } catch {
                let nsErr = error as NSError
                NSLog("[AppleAuthService] ⚠️ 注册 App ID (%@) 返回提示: code=%ld, %@", targetToRegister, nsErr.code, error.localizedDescription)
                
                // 核心自愈：若提示已注册 (already been registered / 9401)，证明该 Bundle ID 已存在于 Apple 数据库中
                if nsErr.code == 9401 || error.localizedDescription.contains("already been registered") || error.localizedDescription.contains("is not available") {
                    // 等待 1 秒让 Apple 服务端集群同步状态
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    let refreshedAppIDs = (try? await withCheckedThrowingContinuation { (c: CheckedContinuation<[ALTAppID], Error>) in
                        ALTAppleAPI.shared.fetchAppIDs(for: team, session: session) { list, e in
                            c.resume(returning: list ?? [])
                        }
                    }) ?? []
                    
                    targetAppID = findMatchingAppID(in: refreshedAppIDs)
                    if let found = targetAppID {
                        NSLog("[AppleAuthService] 🎉 重新刷新列表后成功锁定已有 App ID: %@ (appIdId: %@)", found.bundleIdentifier, found.identifier)
                        actualBundleID = found.bundleIdentifier
                    }
                }
                
                // 🚨 废弃随机4位后缀：严禁在续签或注册时擅自添加随机4位后缀重命名应用，保持原始 Bundle ID 绝不篡改
                if targetAppID == nil {
                    if isHostApp {
                        throw AuthError.apiError("宿主应用 App ID (\(targetToRegister)) 在开发者中心被历史条目锁定 (code 11)。已触发本地有效描述文件自动保底。")
                    } else if isLiveProcessExtension {
                        throw error
                    } else if nsErr.code == 9120 {
                        throw AuthError.apiError("Apple ID 免费开发者配额已达上限（每周最多创建 10 个 App ID）。请在配额释放后再试。")
                    } else {
                        throw AuthError.apiError("注册应用 App ID 失败 (\(targetToRegister)): \(error.localizedDescription)")
                    }
                }
            }
        }
        
        guard var finalAppID = targetAppID else {
            throw AuthError.apiError("无法定位或注册 App ID: \(baseBundleID)")
        }
        
        if didRegisterNewAppID {
            let now = Date()
            let createdRecord = RegisteredAppID(
                name: finalAppID.name,
                identifier: finalAppID.identifier,
                bundleIdentifier: finalAppID.bundleIdentifier,
                expirationDate: finalAppID.expirationDate ?? now.addingTimeInterval(7 * 86400),
                isAlignedWithProfile: false,
                registeredAt: now
            )
            await MainActor.run {
                AutoSignManager.shared.recordCreatedAppID(createdRecord, appleID: appleID)
            }
        }
        
        // 3.5. 🌟 完整 App Group 注册与绑定流程（对齐 SideStore / AltStore，兼容 GestaltX / WQFiles 等系统文件漏洞应用）
        // 关键保护：对已有第三方 App ID 做快捷续签（未显式传入 requestedAppGroups）时，绝不可覆盖抹除其在苹果开发者中心已绑定的 App Groups
        // （例如 LiveContainer 依赖 group.com.sidestore.* / group.com.rileytestut.altstore.*，一旦被覆写为单一默认组，
        // 新描述文件与已安装二进制的 entitlements 不匹配，iOS 会直接报「不再可用」！）
        let shouldMutateAppGroups = enableAppGroups && (!requestedAppGroups.isEmpty || didRegisterNewAppID || isHostApp || isGnoixHostExtension)
        var assignedGroupIdentifiers: [String] = []
        var didEnableIncreasedMemoryLimit = false
        var didEnableExtendedVirtualAddressing = false

        // 1) 若需要开启 App Groups 且当前 App ID 尚未开启 APG3427HIY 特性，先调用 updateAppId 开启（避免后续覆盖 v1 PATCH 的内存扩展权限）
        if shouldMutateAppGroups {
            do {
                let hasAppGroupFeature = (finalAppID.features[.appGroups] as? Bool) == true
                    || (finalAppID.features[.appGroups] as? NSNumber)?.boolValue == true

                if !hasAppGroupFeature {
                    let mutableAppID = (finalAppID.copy() as? ALTAppID) ?? finalAppID
                    var updatedFeatures = mutableAppID.features
                    updatedFeatures[.appGroups] = true
                    mutableAppID.features = updatedFeatures
                    NSLog("[AppleAuthService] 🔧 正在为 App ID (%@) 开启 App Groups (APG3427HIY) 特性...", finalAppID.bundleIdentifier)
                    finalAppID = try await withCheckedThrowingContinuation { continuation in
                        ALTAppleAPI.shared.update(mutableAppID, team: team, session: session) { updated, err in
                            if let err = err {
                                continuation.resume(throwing: err)
                            } else if let updated = updated {
                                continuation.resume(returning: updated)
                            } else {
                                continuation.resume(returning: mutableAppID)
                            }
                        }
                    }
                    NSLog("[AppleAuthService] ✅ 已为 App ID (%@) 开启 App Groups 特性", finalAppID.bundleIdentifier)
                }
            } catch {
                NSLog("[AppleAuthService] ⚠️ 开启 App Groups 特性未通过 (%@)，将继续后续流程", error.localizedDescription)
            }
        }

        // 2) 🌟 GetMoreRam / StosSign 同款：通过 Apple Portal v1 JSON:API (PATCH services/v1/bundleIds/<appIdId>)
        // 为所有通过 Gnoix 安装/重签的自签软件、宿主应用及多任务扩展无条件开启 INCREASED_MEMORY_LIMIT 大内存扩展权限
        do {
            NSLog("[AppleAuthService] 🚀 正在通过 PATCH v1/bundleIds/%@ 为 App ID (%@) 开启内存扩展权限 (INCREASED_MEMORY_LIMIT)...", finalAppID.identifier, finalAppID.bundleIdentifier)
            let ok: Bool = try await withCheckedThrowingContinuation { continuation in
                ALTAppleAPI.shared.enableCapability("INCREASED_MEMORY_LIMIT", for: finalAppID, team: team, session: session) { success, err in
                    if let err = err {
                        continuation.resume(throwing: err)
                    } else {
                        continuation.resume(returning: success)
                    }
                }
            }
            if ok {
                didEnableIncreasedMemoryLimit = true
                NSLog("[AppleAuthService] ✅ 已通过 v1 API 为 App ID (%@) 成功开启内存扩展权限 (INCREASED_MEMORY_LIMIT)", finalAppID.bundleIdentifier)
            }
        } catch {
            NSLog("[AppleAuthService] ⚠️ 为 App ID (%@) 开启内存扩展权限未通过（降级跳过，不影响正常签名）: %@", finalAppID.bundleIdentifier, error.localizedDescription)
        }

        // 同时尝试通过 PATCH v1/bundleIds/<id> 开启 EXTENDED_VIRTUAL_ADDRESSING（扩展 64GiB 虚拟地址空间，若免费账号不支持则静默跳过，不影响上面已生效的 INCREASED_MEMORY_LIMIT）
        do {
            NSLog("[AppleAuthService] 🚀 正在通过 PATCH v1/bundleIds/%@ 为 App ID (%@) 尝试开启扩展地址空间 (EXTENDED_VIRTUAL_ADDRESSING)...", finalAppID.identifier, finalAppID.bundleIdentifier)
            let ok: Bool = try await withCheckedThrowingContinuation { continuation in
                ALTAppleAPI.shared.enableCapability("EXTENDED_VIRTUAL_ADDRESSING", for: finalAppID, team: team, session: session) { success, err in
                    if let err = err {
                        continuation.resume(throwing: err)
                    } else {
                        continuation.resume(returning: success)
                    }
                }
            }
            if ok {
                didEnableExtendedVirtualAddressing = true
                NSLog("[AppleAuthService] ✅ 已通过 v1 API 为 App ID (%@) 成功开启扩展地址空间 (EXTENDED_VIRTUAL_ADDRESSING)", finalAppID.bundleIdentifier)
            }
        } catch {
            NSLog("[AppleAuthService] ℹ️ 账号暂不支持 EXTENDED_VIRTUAL_ADDRESSING（静默跳过，保留 INCREASED_MEMORY_LIMIT）: %@", error.localizedDescription)
        }
        
        // 2.5) P1-B 能力补注册（fail-soft）：原应用声明了 AltSign 已有能力建模的推送/关联域名时，
        // 在签发 profile 前合并开启。v1 PATCH 是整表替换语义，必须把本次已成功开启的能力（IML/EVA）
        // 与新增能力一次写入（逗号分隔，见 ALTAppleAPI.enableCapability），逐个 PATCH 会互相覆盖。
        // 失败只记录并跳过：该能力会自然出现在 P1-A 的签发后差异清单里，绝不拖垮整个签名。
        if let originalEntitlements = originalEntitlements {
            var extraCapabilityIDs: [String] = []
            if originalEntitlements["aps-environment"] != nil {
                extraCapabilityIDs.append("PUSH_NOTIFICATIONS")
            }
            if originalEntitlements["com.apple.developer.associated-domains"] != nil {
                extraCapabilityIDs.append("ASSOCIATED_DOMAINS")
            }
            if !extraCapabilityIDs.isEmpty {
                var combinedCapabilityIDs: [String] = []
                if didEnableIncreasedMemoryLimit { combinedCapabilityIDs.append("INCREASED_MEMORY_LIMIT") }
                if didEnableExtendedVirtualAddressing { combinedCapabilityIDs.append("EXTENDED_VIRTUAL_ADDRESSING") }
                combinedCapabilityIDs.append(contentsOf: extraCapabilityIDs)
                do {
                    let combinedType = combinedCapabilityIDs.joined(separator: ",")
                    let ok: Bool = try await withCheckedThrowingContinuation { continuation in
                        ALTAppleAPI.shared.enableCapability(combinedType, for: finalAppID, team: team, session: session) { success, err in
                            if let err = err {
                                continuation.resume(throwing: err)
                            } else {
                                continuation.resume(returning: success)
                            }
                        }
                    }
                    if ok {
                        NSLog("[AppleAuthService] ✅ 已为 App ID (%@) 合并补注册能力: %@", finalAppID.bundleIdentifier, extraCapabilityIDs.joined(separator: ", "))
                    } else {
                        NSLog("[AppleAuthService] ℹ️ 能力补注册未成功（%@），将由签发后差异校验明示", extraCapabilityIDs.joined(separator: ", "))
                    }
                } catch {
                    NSLog("[AppleAuthService] ℹ️ 能力补注册失败（fail-soft 跳过）%@: %@", extraCapabilityIDs.joined(separator: ", "), error.localizedDescription)
                }
            }
        }

        // 3) 绑定具体 App Group 容器到 App ID
        if shouldMutateAppGroups {
            do {
                
                var existingGroups: [ALTAppGroup] = try await withCheckedThrowingContinuation { continuation in
                    ALTAppleAPI.shared.fetchAppGroups(for: team, session: session) { groups, err in
                        if let err = err {
                            continuation.resume(throwing: err)
                        } else {
                            continuation.resume(returning: groups ?? [])
                        }
                    }
                }
                NSLog("[AppleAuthService] 🔍 当前 Team (%@) 已有 App Group 列表 (%d 个): %@", realTeamID, existingGroups.count, existingGroups.map { $0.groupIdentifier }.joined(separator: ", "))
                
                func sanitizedPortalGroupName(from groupID: String) -> String {
                    let scalars = groupID.unicodeScalars.map { scalar -> Character in
                        // 与 sanitizedAppIDName 同一口径：仅 ASCII 字母数字通过。
                        // CharacterSet.alphanumerics 会放行中文等 Unicode 字母，组名含此类字符仍会被苹果拒绝，故不用它。
                        let v = scalar.value
                        if (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || scalar == " " {
                            return Character(scalar)
                        }
                        return " "
                    }
                    let collapsed = String(scalars)
                        .components(separatedBy: .whitespacesAndNewlines)
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                    let trimmed = String(collapsed.prefix(64)).trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? "Gnoix App Group" : trimmed
                }
                
                let rawDesiredGroups: [String] = {
                    if !requestedAppGroups.isEmpty {
                        return requestedAppGroups.prefix(3).map { raw -> String in
                            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                            let prefixed = clean.lowercased().hasPrefix("group.") ? clean : "group.\(clean)"
                            if existingGroups.contains(where: { $0.groupIdentifier.caseInsensitiveCompare(prefixed) == .orderedSame }) {
                                return prefixed
                            }
                            let baseGroup = IPAParserService.stripAllTeamIDSuffixes(from: prefixed, specificTeamID: realTeamID).lowercased()
                            let candidate = "\(baseGroup).\(teamSuffix)"
                            if let match = existingGroups.first(where: { $0.groupIdentifier.caseInsensitiveCompare(candidate) == .orderedSame }) {
                                return match.groupIdentifier
                            }
                            return candidate
                        }
                    } else if isGnoixHostExtension {
                        // Gnoix 宿主多任务进程扩展与 Gnoix 宿主共享同一 App Group，不额外占用团队 App Group 额度
                        let hostBaseGroup = "group.\(cleanHostBaseID).\(teamSuffix)"
                        if let matched = existingGroups.first(where: {
                            $0.groupIdentifier.caseInsensitiveCompare(hostBaseGroup) == .orderedSame ||
                            $0.groupIdentifier.caseInsensitiveCompare("group.\(cleanHostBaseID)") == .orderedSame ||
                            $0.groupIdentifier.lowercased().hasPrefix("group.\(cleanHostBaseID).")
                        }) {
                            return [matched.groupIdentifier]
                        }
                        return [hostBaseGroup]
                    } else if isLiveProcessExtension {
                        // 第三方多任务扩展（如 LiveContainer.liveprocess）必须与自身父级主应用共享同一个 App Group！
                        let parentBase = IPAParserService.parentBaseID(forExtensionBundleID: actualBundleID, specificTeamID: realTeamID)
                        let parentBaseGroup = "group.\(parentBase).\(teamSuffix)"
                        // 优先复用团队中已存在的父应用 App Group（例如 group.com.kdt.livecontainer.XXXXXXXXXX 或 group.com.kdt.livecontainer）
                        if let matched = existingGroups.first(where: {
                            $0.groupIdentifier.caseInsensitiveCompare(parentBaseGroup) == .orderedSame ||
                            $0.groupIdentifier.caseInsensitiveCompare("group.\(parentBase)") == .orderedSame ||
                            $0.groupIdentifier.lowercased().hasPrefix("group.\(parentBase).")
                        }) {
                            return [matched.groupIdentifier]
                        }
                        return [parentBaseGroup]
                    } else {
                        let cleanBase = IPAParserService.stripAllTeamIDSuffixes(from: actualBundleID, specificTeamID: realTeamID).lowercased()
                        let baseAppGroup = "group.\(cleanBase).\(teamSuffix)"
                        if let matched = existingGroups.first(where: {
                            $0.groupIdentifier.caseInsensitiveCompare(baseAppGroup) == .orderedSame ||
                            $0.groupIdentifier.caseInsensitiveCompare("group.\(cleanBase)") == .orderedSame ||
                            $0.groupIdentifier.lowercased().hasPrefix("group.\(cleanBase).")
                        }) {
                            return [matched.groupIdentifier]
                        }
                        return [baseAppGroup]
                    }
                }()
                
                let selfBaseBundleID: String = {
                    if isGnoixHostExtension {
                        return cleanHostBaseID.lowercased()
                    } else if isLiveProcessExtension {
                        return IPAParserService.parentBaseID(forExtensionBundleID: actualBundleID, specificTeamID: realTeamID).lowercased()
                    } else {
                        return IPAParserService.stripAllTeamIDSuffixes(from: actualBundleID, specificTeamID: realTeamID).lowercased()
                    }
                }()

                let appGroupPriority: (String) -> Int = { gid in
                    let lower = gid.lowercased()
                    let ownPrefix = "group.\(selfBaseBundleID)"
                    if lower == ownPrefix || lower.hasPrefix("\(ownPrefix).") {
                        return 0
                    }
                    if lower.hasPrefix("group.com.sidestore") || lower.hasPrefix("group.com.rileytestut.altstore") {
                        return 2
                    }
                    return 1
                }

                var desiredOrdered: [String] = []
                for gid in rawDesiredGroups where !desiredOrdered.contains(where: { $0.caseInsensitiveCompare(gid) == .orderedSame }) {
                    desiredOrdered.append(gid)
                }
                // 稳定排序：始终将匹配当前应用自身 Bundle ID 的 App Group 排在首位，
                // 避免第三方跨应用协作组（如 group.com.sidestore.*）占在第 0 位导致 SecTask 默认选中非自身组
                desiredOrdered = desiredOrdered.enumerated()
                    .sorted { lhs, rhs in
                        let lp = appGroupPriority(lhs.element)
                        let rp = appGroupPriority(rhs.element)
                        return lp != rp ? lp < rp : lhs.offset < rhs.offset
                    }
                    .map(\.element)
                
                var groupsToAssign: [ALTAppGroup] = []
                for desiredGroupID in desiredOrdered {
                    if let matched = existingGroups.first(where: { $0.groupIdentifier.caseInsensitiveCompare(desiredGroupID) == .orderedSame }) {
                        groupsToAssign.append(matched)
                        continue
                    }
                    
                    // 注意：不能用「existingGroups.count < 3」这种猜测式上限。
                    // 团队里往往已经存在多个历史遗留 App Group（例如早期版本用大写 G 创建的
                    // group.cn.oily.Gnoix），一旦数量超过 3 就永远不再创建新组，
                    // 于是每个 App ID 都只能借用别人的组（实际借到过 SideStore 的 AltWidget 组）。
                    // 而 worse_query 这类应用需要的是「group.<自身 Bundle ID>」这种同构组。
                    // 正确做法：目标组不存在就尝试创建；创建失败（真达平台上限或标识符冲突）才复用。
                    do {
                        let groupName = sanitizedPortalGroupName(from: desiredGroupID)
                        NSLog("[AppleAuthService] ➕ 正在创建 App Group: %@ (Name: %@)...", desiredGroupID, groupName)
                        let createdGroup: ALTAppGroup = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ALTAppGroup, Error>) in
                            ALTAppleAPI.shared.addAppGroup(withName: groupName, groupIdentifier: desiredGroupID, team: team, session: session) { group, err in
                                if let err = err {
                                    continuation.resume(throwing: err)
                                } else if let group = group {
                                    continuation.resume(returning: group)
                                } else {
                                    continuation.resume(throwing: AuthError.apiError("创建 App Group 返回空对象"))
                                }
                            }
                        }
                        existingGroups.append(createdGroup)
                        groupsToAssign.append(createdGroup)
                        NSLog("[AppleAuthService] ✅ 成功创建 App Group: %@", createdGroup.groupIdentifier)
                    } catch {
                        NSLog("[AppleAuthService] ⚠️ 创建 App Group (%@) 失败: %@，将复用团队已有应用组...", desiredGroupID, error.localizedDescription)
                    }
                }
                
                // 关键兜底：若目标组未能创建（如团队已达到 3 个 App Group 上限或标识符全球冲突），自动复用团队已有的 App Group，
                // 确保签发出的描述文件依然拥有合法的 com.apple.security.application-groups 权限与系统共享目录！
                if groupsToAssign.isEmpty,
                   let reusableGroup = existingGroups.min(by: { appGroupPriority($0.groupIdentifier) < appGroupPriority($1.groupIdentifier) }) {
                    groupsToAssign.append(reusableGroup)
                    NSLog("[AppleAuthService] 💡 团队已有 App Group 已满或冲突，自动复用现有应用组: %@", reusableGroup.groupIdentifier)
                }
                
                if !groupsToAssign.isEmpty {
                    let assignSuccess: Bool = try await withCheckedThrowingContinuation { continuation in
                        ALTAppleAPI.shared.assign(finalAppID, to: groupsToAssign, team: team, session: session) { success, err in
                            if let err = err {
                                continuation.resume(throwing: err)
                            } else {
                                continuation.resume(returning: success)
                            }
                        }
                    }
                    if assignSuccess {
                        assignedGroupIdentifiers = groupsToAssign.map { $0.groupIdentifier }
                        NSLog("[AppleAuthService] 🎉 成功将 App Group [%@] 绑定到 App ID: %@", assignedGroupIdentifiers.joined(separator: ", "), finalAppID.bundleIdentifier)
                    }
                }
            } catch {
                NSLog("[AppleAuthService] ⚠️ App Group 自动注册/绑定未完整完成 (%@)，将继续生成描述文件以免阻断安装", error.localizedDescription)
            }
        } else {
            NSLog("[AppleAuthService] ℹ️ 用户未开启 App Group 自动注入，跳过应用组绑定")
        }
        
        // 4. 从苹果官方拉取 Provisioning Profile
        var profile: ALTProvisioningProfile = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchProvisioningProfile(for: finalAppID, team: team, session: session) { profile, error in
                if let error = error {
                    continuation.resume(throwing: AuthError.apiError("从苹果拉取描述文件失败: \(error.localizedDescription)"))
                } else if let profile = profile {
                    continuation.resume(returning: profile)
                } else {
                    continuation.resume(throwing: AuthError.apiError("获取到的描述文件为空"))
                }
            }
        }
        
        // 5. 核心：校验描述文件有效期、同源签名证书指纹与真机设备 UDID 白名单 (深度对齐 SideStore 机制)
        // 提取 Profile 内 DeveloperCertificates 证书数组中全部有效证书的 SHA1 指纹
        func extractCertSHA1s(from p: ALTProvisioningProfile) -> Set<String> {
            var set = Set<String>()
            for cert in p.certificates {
                if let cData = cert.data {
                    let sha1 = Insecure.SHA1.hash(data: cData).map { String(format: "%02x", $0) }.joined().lowercased()
                    set.insert(sha1)
                }
            }
            return set
        }
        
        var profileCertSHA1s = extractCertSHA1s(from: profile)
        let remainingSeconds = profile.expirationDate.timeIntervalSinceNow
        
        var needsDeleteAndRefresh = false
        var refreshReason = ""
        var missingRequiredCert = false
        var missingRequiredUDID = false
        let normalizedTargetSHA1 = targetCertificateSHA1?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCurrentUDID = resolvedUDID?.trimmingCharacters(in: .whitespacesAndNewlines)
        
        if remainingSeconds < 5 * 86400 {
            needsDeleteAndRefresh = true
            refreshReason = "描述文件剩余有效期不足 5 天 (\(String(format: "%.1f", remainingSeconds / 86400.0)) 天)"
        }
        
        if let targetSHA1 = normalizedTargetSHA1, !targetSHA1.isEmpty {
            if !profileCertSHA1s.contains(targetSHA1) {
                needsDeleteAndRefresh = true
                missingRequiredCert = true
                let reason = "苹果服务器返回的描述文件证书白名单未包含当前签名私钥证书 (目标SHA1: \(targetSHA1), 描述文件现有SHA1列表: \(Array(profileCertSHA1s)))"
                refreshReason = refreshReason.isEmpty ? reason : "\(refreshReason); \(reason)"
            }
        }
        
        // 🌟 核心防 0xe8008015 错误：严格校验描述文件中是否已授权当前真机设备 UDID
        if let currentUDID = normalizedCurrentUDID, !currentUDID.isEmpty {
            let hasDevice = profile.deviceIDs.contains { $0.caseInsensitiveCompare(currentUDID) == .orderedSame }
            if !hasDevice {
                needsDeleteAndRefresh = true
                missingRequiredUDID = true
                let reason = "描述文件设备白名单未包含当前真机设备 (当前真机UDID: \(currentUDID), 描述文件已含设备数: \(profile.deviceIDs.count))"
                refreshReason = refreshReason.isEmpty ? reason : "\(refreshReason); \(reason)"
            } else {
                NSLog("[AppleAuthService] ✅ 描述文件设备白名单校验通过 (已授权当前真机 UDID: %@)", currentUDID)
            }
        }
        
        // 🌟 校验描述文件是否已包含刚绑定的 App Group 权限，若苹果返回的是旧缓存 Profile 则删除后强制重签发
        if enableAppGroups && !assignedGroupIdentifiers.isEmpty {
            let profileGroups = (profile.entitlements[.appGroups] as? [String]) ?? []
            let profileGroupSet = Set(profileGroups.map { $0.lowercased() })
            let expectedSet = Set(assignedGroupIdentifiers.map { $0.lowercased() })
            if profileGroups.isEmpty || !expectedSet.isSubset(of: profileGroupSet) || profileGroupSet != expectedSet {
                needsDeleteAndRefresh = true
                let reason = "描述文件尚不包含新绑定的 App Group 权限或存在旧组冲突 (现有: \(profileGroups), 期望: \(assignedGroupIdentifiers))"
                refreshReason = refreshReason.isEmpty ? reason : "\(refreshReason); \(reason)"
            } else {
                NSLog("[AppleAuthService] ✅ 描述文件 App Group 权限校验通过: %@", profileGroups.joined(separator: ", "))
            }
        }
        
        // 🌟 校验描述文件是否已包含内存扩展权限 (INCREASED_MEMORY_LIMIT)，若苹果返回的是旧缓存 Profile 则注销后强制重签发
        if didEnableIncreasedMemoryLimit {
            let hasMemEntitlement = (profile.entitlements[.increasedMemoryLimit] as? Bool) == true
                || (profile.entitlements[.increasedMemoryLimit] as? NSNumber)?.boolValue == true
            if !hasMemEntitlement {
                needsDeleteAndRefresh = true
                let reason = "描述文件尚不包含新开启的内存扩展权限 (com.apple.developer.kernel.increased-memory-limit)"
                refreshReason = refreshReason.isEmpty ? reason : "\(refreshReason); \(reason)"
            } else {
                NSLog("[AppleAuthService] ✅ 描述文件内存扩展权限校验通过 (increased-memory-limit = true)")
            }
        }

        // 🌟 校验描述文件是否已包含扩展虚拟地址空间权限 (EXTENDED_VIRTUAL_ADDRESSING，多任务子进程运行大型 Unity/Husk 必备)
        if didEnableExtendedVirtualAddressing {
            let hasExtVAEntitlement = (profile.entitlements[.extendedVirtualAddressing] as? Bool) == true
                || (profile.entitlements[.extendedVirtualAddressing] as? NSNumber)?.boolValue == true
            if !hasExtVAEntitlement {
                needsDeleteAndRefresh = true
                let reason = "描述文件尚不包含新开启的扩展地址空间权限 (com.apple.developer.kernel.extended-virtual-addressing)"
                refreshReason = refreshReason.isEmpty ? reason : "\(refreshReason); \(reason)"
            } else {
                NSLog("[AppleAuthService] ✅ 描述文件扩展地址空间权限校验通过 (extended-virtual-addressing = true)")
            }
        }

        if needsDeleteAndRefresh {
            NSLog("[AppleAuthService] ⚠️ 触发描述文件云端强制刷新机制: %@。正在向苹果服务器注销旧 Profile: identifier=%@, name=%@", refreshReason, profile.identifier ?? "nil", profile.name)
            
            let deletedOldProfile = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                ALTAppleAPI.shared.delete(profile, for: team, session: session) { success, delErr in
                    if let delErr = delErr {
                        NSLog("[AppleAuthService] 注销旧描述文件返回提示: %@", delErr.localizedDescription)
                    } else {
                        NSLog("[AppleAuthService] ✅ 成功从苹果服务器注销旧 Profile")
                    }
                    continuation.resume(returning: success)
                }
            }
            
            // 等待 1.5 秒让苹果分布式证书集群同步删除状态
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            
            // 重新向苹果请求拉取 Profile：苹果检测到该 AppID 无 Profile 时，会自动以当前 Team 下所有有效证书和已注册设备重新签发 Profile
            let freshProfile = await withCheckedContinuation { (continuation: CheckedContinuation<ALTProvisioningProfile?, Never>) in
                ALTAppleAPI.shared.fetchProvisioningProfile(for: finalAppID, team: team, session: session) { newP, err in
                    if let err = err {
                        NSLog("[AppleAuthService] 重新获取新描述文件失败: %@", err.localizedDescription)
                    }
                    continuation.resume(returning: newP)
                }
            }
            
            guard let validFresh = freshProfile else {
                if deletedOldProfile || missingRequiredCert || missingRequiredUDID || (enableAppGroups && !assignedGroupIdentifiers.isEmpty) {
                    throw AuthError.apiError("云端描述文件刷新后重新获取失败，请检查网络后重试")
                }
                throw AuthError.apiError("云端描述文件刷新失败，未能获取有效描述文件，请重试")
            }

            profile = validFresh
            profileCertSHA1s = extractCertSHA1s(from: profile)
            NSLog("[AppleAuthService] 🎉 成功拉取苹果重新签发的全新描述文件！所含证书 SHA1: %@, 授权设备数: %ld", Array(profileCertSHA1s), profile.deviceIDs.count)

            if missingRequiredCert, let targetSHA1 = normalizedTargetSHA1, !targetSHA1.isEmpty, !profileCertSHA1s.contains(targetSHA1) {
                throw AuthError.apiError("重新签发的描述文件仍未包含当前签名证书（SHA1: \(targetSHA1)），请检查云端证书状态后重试")
            }
            if let currentUDID = normalizedCurrentUDID, !currentUDID.isEmpty {
                let hasDevice = profile.deviceIDs.contains { $0.caseInsensitiveCompare(currentUDID) == .orderedSame }
                if hasDevice {
                    NSLog("[AppleAuthService] ✅ 重新签发的描述文件已成功包含当前真机设备 UDID: %@", currentUDID)
                } else {
                    NSLog("[AppleAuthService] ⚠️ 警告：重新签发的描述文件仍未包含当前设备 UDID: %@", currentUDID)
                    if missingRequiredUDID {
                        throw AuthError.apiError("重新签发的描述文件仍未授权当前设备 UDID（\(currentUDID)），请确认设备已成功注册后重试")
                    }
                }
            }
            let freshMem = (profile.entitlements[.increasedMemoryLimit] as? Bool) == true
                || (profile.entitlements[.increasedMemoryLimit] as? NSNumber)?.boolValue == true
            let freshExtVA = (profile.entitlements[.extendedVirtualAddressing] as? Bool) == true
                || (profile.entitlements[.extendedVirtualAddressing] as? NSNumber)?.boolValue == true
            NSLog("[AppleAuthService] 🔍 重新签发的描述文件内存权限校验: increased-memory-limit=%@, extended-virtual-addressing=%@",
                  freshMem ? "true" : "false", freshExtVA ? "true" : "false")
        }
        
        // P1-A 签发后 entitlements 差异校验：原应用声明/持有、最终 profile 未包含的能力，
        // 记入旁路记录供签名入口在结果文案中明示（只提示，不阻断签名）。
        if let originalEntitlements = originalEntitlements {
            let losses = Self.entitlementLossDescriptions(original: originalEntitlements, profileEntitlements: profile.entitlements)
            lastEntitlementLossReport = (bundleID: actualBundleID, losses: losses, recordedAt: Date())
            if !losses.isEmpty {
                NSLog("[AppleAuthService] ⚠️ [P1-A] %@ 最终 profile 缺失原应用能力 %d 项: %@", actualBundleID, losses.count, losses.joined(separator: "；"))
            }
        }
        
        let profileData = profile.data
        guard !profileData.isEmpty else {
            throw AuthError.apiError("描述文件数据为空")
        }
        
        // 缓存到沙盒临时目录
        let cacheURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(actualBundleID).mobileprovision")
        try? profileData.write(to: cacheURL)
        
        return (profileData, actualBundleID)
        } catch {
            if retryOnExpired && isSessionExpiredError(error) {
                NSLog("[AppleAuthService] ⚠️ 描述文件会话提示过期 (1100)，优先尝试长效票据免密换票...")
                try await recoverExpiredSession(anisetteServerURL: anisetteServerURL)
                return try await fetchLatestProfileWithStoredToken(
                    bundleID: bundleID,
                    appName: appName,
                    anisetteServerURL: anisetteServerURL,
                    targetCertificateSHA1: targetCertificateSHA1,
                    targetDeviceUDID: targetDeviceUDID,
                    preserveExactBundleID: preserveExactBundleID,
                    enableAppGroups: enableAppGroups,
                    requestedAppGroups: requestedAppGroups,
                    originalEntitlements: originalEntitlements,
                    retryOnExpired: false,
                    forceCanonicalHostID: forceCanonicalHostID,
                    expectedTeamID: expectedTeamID,
                    rejectCrossTeamBundleID: rejectCrossTeamBundleID
                )
            }
            throw error
        }
    }
    
    private func isSessionExpiredError(_ error: Error) -> Bool {
        let desc = error.localizedDescription.lowercased()
        return desc.contains("1100") || desc.contains("expired") || desc.contains("session") || desc.contains("log in")
    }
    
    public struct RegisteredAppIDsQuotaResult {
        public let appIDs: [RegisteredAppID]
        public let availableQuantity: Int?
        public let maxQuantity: Int?
        public let appleID: String
        public let teamID: String?

        public init(
            appIDs: [RegisteredAppID],
            availableQuantity: Int?,
            maxQuantity: Int?,
            appleID: String = "",
            teamID: String? = nil
        ) {
            self.appIDs = appIDs
            self.availableQuantity = availableQuantity
            self.maxQuantity = maxQuantity
            self.appleID = appleID
            self.teamID = teamID
        }
    }

    /// 从苹果开发者平台直接拉取当前账号在当前 Team 下注册的所有 App ID 列表及真实剩余创建额度
    public func fetchRegisteredAppIDs(anisetteServerURL: String, retryOnExpired: Bool = true) async throws -> [RegisteredAppID] {
        return try await fetchRegisteredAppIDsWithQuota(anisetteServerURL: anisetteServerURL, retryOnExpired: retryOnExpired).appIDs
    }

    public func fetchRegisteredAppIDsWithQuota(
        anisetteServerURL: String,
        retryOnExpired: Bool = true,
        expectedAppleID: String? = nil
    ) async throws -> RegisteredAppIDsQuotaResult {
        let (token, validDSID, appleID) = try await ensureValidSessionAndCredentials(anisetteServerURL: anisetteServerURL)
        let trimmedExpected = expectedAppleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedExpected.isEmpty && appleID.caseInsensitiveCompare(trimmedExpected) != .orderedSame {
            throw AuthError.apiError("当前底层会话账号 (\(appleID)) 与请求账号 (\(trimmedExpected)) 不一致，已中止配额同步")
        }
        let accountID = SecureStore.value(for: accountIDKey) ?? UserDefaults.standard.string(forKey: accountIDKey) ?? ""
        
        let anisetteData = try await getSessionAnisetteData(fallbackServerURL: anisetteServerURL)
        
        let session = ALTAppleAPISession(dsid: validDSID, authToken: token, anisetteData: anisetteData)
        let account = ALTAccount()
        account.appleID = appleID
        account.identifier = accountID
        
        do {
            let teams: [ALTTeam] = try await withCheckedThrowingContinuation { continuation in
                ALTAppleAPI.shared.fetchTeams(for: account, session: session) { teams, error in
                    if let error = error {
                        continuation.resume(throwing: AuthError.apiError("获取开发者 Team 失败: \(error.localizedDescription)"))
                    } else if let teams = teams, !teams.isEmpty {
                        continuation.resume(returning: teams)
                    } else {
                        continuation.resume(throwing: AuthError.noActiveTeams)
                    }
                }
            }
            
            guard let team = resolveTeam(from: teams) else {
                throw AuthError.noActiveTeams
            }
            
            // 在发起前清空全局配额槽位，并在 completion 内同步捕获配额值，避免并发查询串写
            ALTAppleAPI.shared.lastAvailableAppIDQuantity = nil
            ALTAppleAPI.shared.lastMaxAppIDQuantity = nil
            let (altAppIDs, availQty, maxQty): ([ALTAppID], Int?, Int?) = try await withCheckedThrowingContinuation { continuation in
                ALTAppleAPI.shared.fetchAppIDs(for: team, session: session) { appIDs, error in
                    if let error = error {
                        continuation.resume(throwing: AuthError.apiError("获取 App ID 列表失败: \(error.localizedDescription)"))
                    } else {
                        let avail = ALTAppleAPI.shared.lastAvailableAppIDQuantity?.intValue
                        let maxQ = ALTAppleAPI.shared.lastMaxAppIDQuantity?.intValue
                        continuation.resume(returning: (appIDs ?? [], avail, maxQ))
                    }
                }
            }
            
            let list = altAppIDs.map { item in
                RegisteredAppID(
                    name: item.name,
                    identifier: item.identifier,
                    bundleIdentifier: item.bundleIdentifier,
                    expirationDate: item.expirationDate
                )
            }
            NSLog("[AppleAuthService] 成功从苹果开发者平台获取 %d 个已注册 App ID (appleID=%@, team=%@, availableQuantity=%@, maxQuantity=%@)",
                  list.count, appleID, team.identifier, availQty.map(String.init) ?? "nil", maxQty.map(String.init) ?? "nil")
            return RegisteredAppIDsQuotaResult(
                appIDs: list,
                availableQuantity: availQty,
                maxQuantity: maxQty,
                appleID: appleID,
                teamID: team.identifier
            )
        } catch {
            if retryOnExpired && isSessionExpiredError(error) {
                NSLog("[AppleAuthService] ⚠️ App ID 查询提示过期 (1100)，尝试长效票据免密刷新后重试...")
                try await recoverExpiredSession(anisetteServerURL: anisetteServerURL, allowSilentPasswordRelogin: false)
                return try await fetchRegisteredAppIDsWithQuota(
                    anisetteServerURL: anisetteServerURL,
                    retryOnExpired: false,
                    expectedAppleID: trimmedExpected.isEmpty ? nil : trimmedExpected
                )
            }
            throw error
        }
    }

    /// 内置 GetMoreRam 能力：为任意已注册的自签软件 App ID 一键开启 INCREASED_MEMORY_LIMIT 内存扩展权限，并刷新其云端描述文件
    public func enableIncreasedMemoryLimit(for appIDItem: RegisteredAppID, anisetteServerURL: String) async throws {
        let (token, validDSID, appleID) = try await ensureValidSessionAndCredentials(anisetteServerURL: anisetteServerURL)
        let accountID = SecureStore.value(for: accountIDKey) ?? UserDefaults.standard.string(forKey: accountIDKey) ?? ""
        let anisetteData = try await getSessionAnisetteData(fallbackServerURL: anisetteServerURL)

        let session = ALTAppleAPISession(dsid: validDSID, authToken: token, anisetteData: anisetteData)
        let account = ALTAccount()
        account.appleID = appleID
        account.identifier = accountID

        let teams: [ALTTeam] = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchTeams(for: account, session: session) { teams, error in
                if let error = error {
                    continuation.resume(throwing: AuthError.apiError("获取开发者 Team 失败: \(error.localizedDescription)"))
                } else if let teams = teams, !teams.isEmpty {
                    continuation.resume(returning: teams)
                } else {
                    continuation.resume(throwing: AuthError.noActiveTeams)
                }
            }
        }
        guard let team = resolveTeam(from: teams) else {
            throw AuthError.noActiveTeams
        }

        let altAppID = ALTAppID(
            name: appIDItem.name.isEmpty ? "App" : appIDItem.name,
            identifier: appIDItem.identifier,
            bundleIdentifier: appIDItem.bundleIdentifier,
            expirationDate: appIDItem.expirationDate,
            features: [:]
        )

        let ok: Bool = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.enableCapability("INCREASED_MEMORY_LIMIT", for: altAppID, team: team, session: session) { success, err in
                if let err = err {
                    continuation.resume(throwing: err)
                } else {
                    continuation.resume(returning: success)
                }
            }
        }
        guard ok else {
            throw AuthError.apiError("开启内存扩展权限返回失败")
        }

        // 同时尝试开启 64GiB 扩展虚拟地址空间 (EXTENDED_VIRTUAL_ADDRESSING)，若账号不支持则静默保留已生效的 INCREASED_MEMORY_LIMIT
        _ = try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
            ALTAppleAPI.shared.enableCapability("EXTENDED_VIRTUAL_ADDRESSING", for: altAppID, team: team, session: session) { success, err in
                if let err = err {
                    continuation.resume(throwing: err)
                } else {
                    continuation.resume(returning: success)
                }
            }
        }

        // 若云端已有旧缓存描述文件且未包含 increased-memory-limit，顺带注销旧 Profile 以便下次签名/续期直接拉取含权限的新描述文件
        if let existingProfile: ALTProvisioningProfile = try? await withCheckedThrowingContinuation({ continuation in
            ALTAppleAPI.shared.fetchProvisioningProfile(for: altAppID, team: team, session: session) { prof, err in
                if let err = err {
                    continuation.resume(throwing: err)
                } else if let prof = prof {
                    continuation.resume(returning: prof)
                } else {
                    continuation.resume(throwing: AuthError.apiError("empty profile"))
                }
            }
        }) {
            let hasMem = (existingProfile.entitlements[.increasedMemoryLimit] as? Bool) == true
                || (existingProfile.entitlements[.increasedMemoryLimit] as? NSNumber)?.boolValue == true
            if !hasMem {
                _ = try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
                    ALTAppleAPI.shared.delete(existingProfile, for: team, session: session) { deleted, err in
                        if let err = err {
                            continuation.resume(throwing: err)
                        } else {
                            continuation.resume(returning: deleted)
                        }
                    }
                }
                NSLog("[AppleAuthService] 🔄 已注销 App ID (%@) 的旧云端描述文件，确保后续重签自动生效大内存权限", appIDItem.bundleIdentifier)
            }
        }
        NSLog("[AppleAuthService] 🎉 已成功为自签应用 App ID (%@) 开启大内存扩展权限 (INCREASED_MEMORY_LIMIT)", appIDItem.bundleIdentifier)
    }
    
    // MARK: - 按序列号单选撤销指定云端开发证书 (避免误撤其他自签工具的证书)

    @discardableResult
    public func revokeSingleDevelopmentCertificate(serialNumber: String, anisetteServerURL: String) async throws -> Bool {
        guard let token = getStoredSessionToken(), !token.isEmpty else {
            throw AuthError.notLoggedIn
        }
        let dsid = SecureStore.value(for: dsidKey) ?? ""
        let appleID = SecureStore.value(for: appleIDKey) ?? SigningBackendRegistry.shared.current.getSavedAppleID() ?? ""
        let accountID = SecureStore.value(for: accountIDKey) ?? ""
        let anisetteData = try await getSessionAnisetteData(fallbackServerURL: anisetteServerURL)
        let session = ALTAppleAPISession(dsid: dsid, authToken: token, anisetteData: anisetteData)
        let account = ALTAccount()
        account.appleID = appleID
        account.identifier = accountID

        let teams: [ALTTeam] = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchTeams(for: account, session: session) { teams, error in
                if let error = error {
                    continuation.resume(throwing: AuthError.apiError("获取开发者 Team 失败: \(error.localizedDescription)"))
                } else if let teams = teams, !teams.isEmpty {
                    continuation.resume(returning: teams)
                } else {
                    continuation.resume(throwing: AuthError.noActiveTeams)
                }
            }
        }
        guard let team = resolveTeam(from: teams) else { throw AuthError.noActiveTeams }

        let certs: [ALTCertificate] = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchCertificates(for: team, session: session) { certs, error in
                if let error = error {
                    continuation.resume(throwing: AuthError.apiError("获取证书列表失败: \(error.localizedDescription)"))
                } else {
                    continuation.resume(returning: certs ?? [])
                }
            }
        }
        func normalizeSerial(_ raw: String) -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard !trimmed.isEmpty else { return "" }
            var chars = Array(trimmed)
            while chars.count > 1 && chars.first == "0" {
                chars.removeFirst()
            }
            return String(chars)
        }

        let targetNorm = normalizeSerial(serialNumber)
        guard let target = certs.first(where: {
            $0.serialNumber.caseInsensitiveCompare(serialNumber) == .orderedSame ||
            (!targetNorm.isEmpty && normalizeSerial($0.serialNumber) == targetNorm) ||
            ($0.identifier ?? "").caseInsensitiveCompare(serialNumber) == .orderedSame
        }) else {
            throw AuthError.apiError("未在云端找到序列号为 \(serialNumber) 的证书")
        }

        let rawSerial = target.serialNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSerial = normalizeSerial(rawSerial)
        let v1ID = target.identifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetSHA1 = target.data.map { Insecure.SHA1.hash(data: $0).map { String(format: "%02x", $0) }.joined().lowercased() }

        func fetchCertsNow() async -> [ALTCertificate]? {
            try? await withCheckedThrowingContinuation { continuation in
                ALTAppleAPI.shared.fetchCertificates(for: team, session: session) { list, error in
                    if let error = error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: list ?? [])
                    }
                }
            }
        }

        func isStillActive(in list: [ALTCertificate]) -> Bool {
            list.contains { cert in
                let isRevoked = (cert.status ?? "").caseInsensitiveCompare("REVOKED") == .orderedSame
                guard !isRevoked else { return false }
                if let targetSHA1, let data = cert.data {
                    let sha = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined().lowercased()
                    if sha == targetSHA1 { return true }
                }
                if !trimmedSerial.isEmpty && normalizeSerial(cert.serialNumber) == trimmedSerial {
                    return true
                }
                if let v1ID, !v1ID.isEmpty, (cert.identifier ?? "").caseInsensitiveCompare(v1ID) == .orderedSame {
                    return true
                }
                return false
            }
        }

        var attemptLogs: [String] = []

        func verifyRevokedAfter(strategy label: String) async -> Bool {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let refreshed = await fetchCertsNow() else {
                // 二次查询失败时保守视为未知，继续记日志不误判成功
                attemptLogs.append("\(label): 接口返回成功但二次核验拉取失败")
                return false
            }
            if !isStillActive(in: refreshed) {
                NSLog("[AppleAuthService] ✅ 云端证书已核验撤销成功 (%@: serial=%@, v1ID=%@)", label, rawSerial, v1ID ?? "-")
                return true
            }
            attemptLogs.append("\(label): 返回成功但云端仍为活跃状态")
            return false
        }

        // 策略 1：传统门户 ios/revokeDevelopmentCert.action（原始序列号）
        if !rawSerial.isEmpty {
            let res: Result<Bool, Error> = await withCheckedContinuation { continuation in
                ALTAppleAPI.shared.revokeCertificate(serialNumber: rawSerial, for: team, session: session) { success, err in
                    if success {
                        continuation.resume(returning: .success(true))
                    } else {
                        continuation.resume(returning: .failure(err ?? AuthError.apiError("未知错误")))
                    }
                }
            }
            switch res {
            case .success:
                if await verifyRevokedAfter(strategy: "portal(raw)") { return true }
            case .failure(let err):
                attemptLogs.append("portal(raw): \(err.localizedDescription)")
            }
        }

        // 策略 2：传统门户（去前导 0 序列号）
        if !trimmedSerial.isEmpty && trimmedSerial != rawSerial {
            let res: Result<Bool, Error> = await withCheckedContinuation { continuation in
                ALTAppleAPI.shared.revokeCertificate(serialNumber: trimmedSerial, for: team, session: session) { success, err in
                    if success {
                        continuation.resume(returning: .success(true))
                    } else {
                        continuation.resume(returning: .failure(err ?? AuthError.apiError("未知错误")))
                    }
                }
            }
            switch res {
            case .success:
                if await verifyRevokedAfter(strategy: "portal(trimmed)") { return true }
            case .failure(let err):
                attemptLogs.append("portal(trimmed): \(err.localizedDescription)")
            }
        }

        // 策略 3：Apple Portal v1 DELETE services/v1/certificates/<id>
        if let v1ID, !v1ID.isEmpty {
            let res: Result<Bool, Error> = await withCheckedContinuation { continuation in
                ALTAppleAPI.shared.revokeCertificate(v1Identifier: v1ID, for: team, session: session) { success, err in
                    if success {
                        continuation.resume(returning: .success(true))
                    } else {
                        continuation.resume(returning: .failure(err ?? AuthError.apiError("未知错误")))
                    }
                }
            }
            switch res {
            case .success:
                if await verifyRevokedAfter(strategy: "v1-DELETE(\(v1ID))") { return true }
            case .failure(let err):
                attemptLogs.append("v1-DELETE(\(v1ID)): \(err.localizedDescription)")
            }
        }

        throw AuthError.apiError("云端证书撤销未生效（Apple 仍返回该证书处于活跃状态）。详情：\(attemptLogs.joined(separator: "；"))")
    }

    // MARK: - 撤销云端所有现有开发证书 (解决 7460: Maximum number of certificates reached)
    
    @discardableResult
    public func revokeAllDevelopmentCertificates(anisetteServerURL: String) async throws -> Int {
        guard let token = getStoredSessionToken(), !token.isEmpty else {
            throw AuthError.notLoggedIn
        }
        
        let dsid = SecureStore.value(for: dsidKey) ?? ""
        let appleID = SecureStore.value(for: appleIDKey) ?? SigningBackendRegistry.shared.current.getSavedAppleID() ?? ""
        let accountID = SecureStore.value(for: accountIDKey) ?? ""
        
        let anisetteData = try await getSessionAnisetteData(fallbackServerURL: anisetteServerURL)
        
        let session = ALTAppleAPISession(dsid: dsid, authToken: token, anisetteData: anisetteData)
        let account = ALTAccount()
        account.appleID = appleID
        account.identifier = accountID
        
        let teams: [ALTTeam] = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchTeams(for: account, session: session) { teams, error in
                if let error = error {
                    continuation.resume(throwing: AuthError.apiError("获取开发者 Team 失败: \(error.localizedDescription)"))
                } else if let teams = teams, !teams.isEmpty {
                    continuation.resume(returning: teams)
                } else {
                    continuation.resume(throwing: AuthError.noActiveTeams)
                }
            }
        }
        
        guard let team = resolveTeam(from: teams) else {
            throw AuthError.noActiveTeams
        }
        
        let certs: [ALTCertificate] = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchCertificates(for: team, session: session) { certs, error in
                if let error = error {
                    continuation.resume(throwing: AuthError.apiError("获取证书列表失败: \(error.localizedDescription)"))
                } else {
                    continuation.resume(returning: certs ?? [])
                }
            }
        }
        
        print("[AppleAuthService] 正在查询云端开发证书，共查到 \(certs.count) 个证书")
        var revokedCount = 0
        for cert in certs {
            let success: Bool = await withCheckedContinuation { continuation in
                ALTAppleAPI.shared.revoke(cert, for: team, session: session) { success, err in
                    if success {
                        print("[AppleAuthService] ✅ 成功撤销云端旧证书: \(cert.name ?? "未命名") (\(cert.identifier ?? "-"))")
                    } else {
                        print("[AppleAuthService] ⚠️ 撤销证书 \(cert.identifier ?? "-") 失败: \(err?.localizedDescription ?? "未知")")
                    }
                    continuation.resume(returning: success)
                }
            }
            if success {
                revokedCount += 1
            }
        }
        
        return revokedCount
    }
    
    // MARK: - 查询苹果官方云端全部证书列表 (包含 Active 与 Revoked 状态)
    
    public func fetchCloudCertificates(anisetteServerURL: String) async throws -> [CloudCertItem] {
        let (token, validDSID, appleID) = try await ensureValidSessionAndCredentials(anisetteServerURL: anisetteServerURL)
        let accountID = SecureStore.value(for: accountIDKey) ?? UserDefaults.standard.string(forKey: accountIDKey) ?? ""
        
        let anisetteData = try await getSessionAnisetteData(fallbackServerURL: anisetteServerURL)
        let session = ALTAppleAPISession(dsid: validDSID, authToken: token, anisetteData: anisetteData)
        let account = ALTAccount()
        account.appleID = appleID
        account.identifier = accountID
        
        let teams: [ALTTeam] = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchTeams(for: account, session: session) { teams, error in
                if let error = error {
                    continuation.resume(throwing: AuthError.apiError("获取开发者 Team 失败: \(error.localizedDescription)"))
                } else if let teams = teams, !teams.isEmpty {
                    continuation.resume(returning: teams)
                } else {
                    continuation.resume(throwing: AuthError.noActiveTeams)
                }
            }
        }
        
        guard let team = resolveTeam(from: teams) else {
            throw AuthError.noActiveTeams
        }
        
        let certs: [ALTCertificate] = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchCertificates(for: team, session: session) { certs, error in
                if let error = error {
                    continuation.resume(throwing: AuthError.apiError("获取证书列表失败: \(error.localizedDescription)"))
                } else {
                    continuation.resume(returning: certs ?? [])
                }
            }
        }
        
        var list: [CloudCertItem] = []
        for cert in certs {
            var sha1Hex: String? = nil
            var expDate: Date? = nil
            if let cData = cert.data {
                sha1Hex = Insecure.SHA1.hash(data: cData).map { String(format: "%02x", $0) }.joined().lowercased()
                expDate = ZSignBridge.getCertExpirationDate(fromDERData: cData)
            }
            let rawStatus = cert.status ?? "ACTIVE"
            let isRev = rawStatus.caseInsensitiveCompare("REVOKED") == .orderedSame
            list.append(CloudCertItem(
                id: cert.identifier ?? cert.serialNumber,
                name: cert.name,
                machineName: cert.machineName,
                serialNumber: cert.serialNumber,
                status: rawStatus,
                expirationDate: expDate,
                sha1: sha1Hex,
                isRevoked: isRev
            ))
        }
        return list
    }
    
    /// 最近一次云端证书名额已满 (7460) 的旁路记录：申请新证书收到 7460 时同步记下，
    /// 供前台交互入口弹出“选择一张证书撤销或导入备份”的 BariStore 式决策页。
    /// 预检错误在签名链路的多层 catch 中会被转成失败文案、类型信息丢失，前台交互入口无法从文案可靠识别；
    /// 故入口在操作结束后按 recordedAt 时间窗查此记录，判定「本次失败源于预检拦截」并转入决策弹窗。
    public private(set) var lastCloudCertReuseBlock: (count: Int, nearestExpiration: String?, recordedAt: Date)?
    
    /// P1-A 旁路记录：最近一次 profile 签发中「原应用有、最终 profile 无」的能力丢失清单。
    /// fetchLatestProfileWithStoredToken 本身没有用户可见的警告通道，签名入口在操作结束后
    /// 按 recordedAt 时间窗查此记录，把清单写进签名控制台结果文案（只提示，不阻断签名）。
    public private(set) var lastEntitlementLossReport: (bundleID: String, losses: [String], recordedAt: Date)?
    
    /// P1-A: 计算「原应用声明/持有、最终 profile 未包含」的能力清单（人类可读文案）。
    /// 只做存在性比对（key 在 profile 中出现即视为保留）；application-identifier、team-identifier、
    /// get-task-allow、keychain-access-groups 等重签必然改写的键不参与比对，避免噪声。
    private static func entitlementLossDescriptions(original: [String: Any], profileEntitlements: [ALTEntitlement: Any]) -> [String] {
        var profileKeys = Set<String>()
        for (key, _) in profileEntitlements {
            profileKeys.insert(key.rawValue)
        }
        
        // 已知能力键 → 展示名（顺序即展示顺序）
        let knownCapabilities: [(key: String, label: String)] = [
            ("aps-environment", "推送通知"),
            ("com.apple.developer.associated-domains", "关联域名（通用链接）"),
            ("com.apple.developer.icloud-container-identifiers", "iCloud 容器"),
            ("com.apple.developer.icloud-services", "iCloud 服务"),
            ("com.apple.developer.ubiquity-kvstore-identifier", "iCloud 键值存储"),
            ("com.apple.developer.healthkit", "HealthKit 健康数据"),
            ("com.apple.developer.applesignin", "Sign in with Apple"),
            ("com.apple.developer.networking.networkextension", "网络扩展（VPN 等）"),
            ("com.apple.developer.networking.wifi-info", "WiFi 信息"),
            ("com.apple.developer.homekit", "HomeKit"),
            ("com.apple.developer.siri", "Siri"),
            ("com.apple.developer.nfc.readersession.formats", "NFC 标签读取"),
            ("com.apple.developer.group-session", "Group Activities"),
            ("com.apple.developer.in-app-payments", "Apple Pay"),
            ("inter-app-audio", "Inter-App Audio")
        ]
        let knownKeySet = Set(knownCapabilities.map { $0.key })
        
        var losses: [String] = []
        for capability in knownCapabilities where original[capability.key] != nil && !profileKeys.contains(capability.key) {
            losses.append("\(capability.label) (\(capability.key))")
        }
        
        // App Groups 特殊处理：组标识在重签时会被改写为带 Team 后缀的新组，逐组比对无意义；
        // 仅当原应用声明了组、最终 profile 一个组都没有时才提示（组级正确性由既有专门校验覆盖）。
        if let originalGroups = original["com.apple.security.application-groups"] as? [String], !originalGroups.isEmpty {
            let profileGroups = profileEntitlements[.appGroups] as? [String] ?? []
            if profileGroups.isEmpty {
                losses.append("App Groups（最终 profile 未包含任何应用组）")
            }
        }
        
        // 兜底扫描：其余 com.apple.developer.* 键原应用有、profile 无的，一并明示（排除门户托管键）。
        let sweepExclusions: Set<String> = [
            "com.apple.developer.team-identifier",
            "com.apple.developer.icloud-container-environment"
        ]
        for key in original.keys.sorted() where key.hasPrefix("com.apple.developer.")
            && !knownKeySet.contains(key)
            && !sweepExclusions.contains(key)
            && !profileKeys.contains(key) {
            losses.append(key)
        }
        
        return losses
    }

    // MARK: - 申请新证书前的云端预检（证书专题第 1 步）
    
    /// 在 addCertificate 之前拦截：先看本地 P12 副本与选定 Team 的云端证书能否按证书 SHA1 对上。
    /// - 命中（任一副本的 SHA1 存在于云端列表且未吊销）：把该副本按与新证成功写回相同的口径写回主存储，
    ///   并返回与缓存命中相同形态的结果，调用方直接返回，全程不新申请。
    ///   注：主存储副本若刚被判与预期 Team 不符，它属于另一个 Team，不可能命中「选定 Team 的云端列表」
    ///   （SHA1 是按 Team 分别查的），逻辑天然自洽，无需特判。
    /// - 未命中（不论云端是否已有其它证书）：返回 nil，继续向 Apple 申请新证书；若名额已满（7460）
    ///   再由申请入口抛出 cloudCertificatesExistNoLocalKey，参考 BariStore 让用户选择撤销一张证书。
    /// - 拉取云端列表失败：记 warn 日志并返回 nil 跳过预检，不制造新的失败模式。
    private func precheckCloudCertificateReuse(defaultPassword: String, anisetteServerURL: String) async throws -> (p12Data: Data, password: String, p12URL: URL)? {
        // 1. 收集本地候选 P12 副本并算 SHA1（密码口径与 GnoixContainerManager 同步流一致）
        var candidates: [(source: String, p12Data: Data, password: String, sha1: String)] = []
        let activeEmail = (SecureStore.value(for: appleIDKey) ?? UserDefaults.standard.string(forKey: appleIDKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !activeEmail.isEmpty,
           let acctP12 = AppleAccountStore.shared.cachedP12(forEmail: activeEmail),
           let sha1 = GnoixContainerManager.getP12CertificateInfo(p12Data: acctP12.p12Data, password: acctP12.password).certSHA1, !sha1.isEmpty {
            candidates.append((source: "当前账号 Vault 缓存", p12Data: acctP12.p12Data, password: acctP12.password, sha1: sha1.lowercased()))
        }
        for other in AppleAccountStore.shared.allCachedP12Candidates() {
            if !candidates.contains(where: { $0.sha1 == other.sha1 }) {
                candidates.append((source: "多账号 Vault (\(other.email))", p12Data: other.p12Data, password: other.password, sha1: other.sha1))
            }
        }
        if let mainStored = UserDefaults.standard.data(forKey: "LCCertificateData"),
           mainStored.count >= 500 && mainStored.first == 0x30 {
            let kcPass = GnoixContainerManager.loadJITLessCertificatePassword()
            let mainPass = kcPass.isEmpty ? (UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? defaultPassword) : kcPass
            if let sha1 = GnoixContainerManager.getP12CertificateInfo(p12Data: mainStored, password: mainPass).certSHA1, !sha1.isEmpty {
                candidates.append((source: "主存储", p12Data: mainStored, password: mainPass, sha1: sha1.lowercased()))
            }
        }
        // 第三批 hotd0g：Documents/cert.p12 + pass.txt 明文双文件轨已停写并删除存量，不再作为候选读取。
        // 第二个候选：.prev 备份槽已加密迁入 Vault
        if let prev = GnoixContainerManager.loadPreviousCertificate(),
           prev.p12Data.count >= 500 && prev.p12Data.first == 0x30 {
            if let sha1 = GnoixContainerManager.getP12CertificateInfo(p12Data: prev.p12Data, password: prev.password).certSHA1, !sha1.isEmpty {
                candidates.append((source: "备份槽 (.prev)", p12Data: prev.p12Data, password: prev.password, sha1: sha1.lowercased()))
            }
        }
        // 第四个候选：Rust (SideInstaller/isideload) 后端持有的 P12（证书专题第 3 步，证书层收敛）。
        // Swift 与 Rust 两后端各持一把私钥、同以 machineName "Gnoix" 申请，门户上会并存两张同名证双倍占用额度；
        // 把 Rust 那张也纳入预检候选，SHA1 命中选定 Team 云端列表时直接复用并回写主存储，门户上从此尽量只留一张。
        // 【防环】必须直调 SideSignerService.shared，绝不能走 SigningBackendRegistry.shared.current：
        // 注册表默认指向 OfficialSigningBackend，其 exportCertificateConfig 会反过来调用
        // fetchOrCreateDevelopmentCertificateP12 → 再次进入本预检 → 无限递归。SideSignerService 的导出只走
        // Rust FFI（复用其持久化会话调 accountConfig），不回调本服务的取证流程，无成环风险。
        // 【守卫】本地不存在 Rust 的 developer_session.json 时直接跳过（没用 Rust 后端签过就没有证可导），
        // 避免为纯 Swift 用户平白触发一次 FFI 登录尝试；守卫只是文件存在性检查，无副作用。
        // 【失败语义】桥接的任何失败（iOS<18 FFI 不可用、Rust 会话失效、账号下无证书、Base64 解码失败、
        // 密码解不出 SHA1）一律静默跳过，绝不阻断取证主流程；命中与否仍由下方 SHA1 ↔ 选定 Team 云端列表
        // 且未吊销的既有校验决定，不为此候选开任何校验后门（属于其它 Team 或已被吊销的 Rust 证书不会被误复用）。
        if SideSignerService.shared.getSessionFileURL() != nil {
            do {
                let rustExport = try await SideSignerService.shared.exportCertificateConfig()
                if let rustData = Data(base64Encoded: rustExport.certBase64),
                   rustData.count >= 500 && rustData.first == 0x30,
                   let sha1 = GnoixContainerManager.getP12CertificateInfo(p12Data: rustData, password: rustExport.password).certSHA1, !sha1.isEmpty {
                    candidates.append((source: "Rust 后端桥接", p12Data: rustData, password: rustExport.password, sha1: sha1.lowercased()))
                }
            } catch {
                NSLog("[AppleAuthService] ℹ️ 云端预检：Rust 后端证书桥接不可用 (%@)，已跳过该候选", error.localizedDescription)
            }
        }
        
        // 2. 拉选定 Team 的云端证书列表（fetchCloudCertificates 内部已走 resolveTeam 按选定 Team 查询）
        let cloudCerts: [CloudCertItem]
        do {
            cloudCerts = try await fetchCloudCertificates(anisetteServerURL: anisetteServerURL)
        } catch {
            NSLog("[AppleAuthService] ⚠️ 云端预检拉取证书列表失败 (%@)，跳过预检、照原流程继续", error.localizedDescription)
            return nil
        }
        let now = Date()
        let activeCerts = cloudCerts.filter { !$0.isRevoked && ($0.expirationDate ?? .distantFuture) > now }
        
        // 3. 命中：复用本地副本（写回口径与新证申请成功后的持久化完全一致）
        if let matched = candidates.first(where: { candidate in activeCerts.contains(where: { $0.sha1?.lowercased() == candidate.sha1 }) }) {
            let tempDir = FileManager.default.temporaryDirectory
            let p12URL = tempDir.appendingPathComponent("ALTCertificate.p12")
            try matched.p12Data.write(to: p12URL, options: .atomic)
            let matchedInfo = GnoixContainerManager.getP12CertificateInfo(p12Data: matched.p12Data, password: matched.password)
            let activeEmailForSave = (SecureStore.value(for: appleIDKey) ?? UserDefaults.standard.string(forKey: appleIDKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !activeEmailForSave.isEmpty {
                AppleAccountStore.shared.updateCachedP12(
                    forEmail: activeEmailForSave,
                    p12Data: matched.p12Data,
                    password: matched.password,
                    teamID: matchedInfo.teamId,
                    sha1: matchedInfo.certSHA1 ?? matched.sha1
                )
            }
            // 仅当证书 Team 与宿主描述文件 Team 一致（或主槽为空）时才更新宿主免 JIT 主槽，避免多账号切小号破坏宿主免 JIT
            let hostTeamID = GnoixContainerManager.getHostProvisioningProfileDetails().teamId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let mainSlotEmpty = (UserDefaults.standard.data(forKey: "LCCertificateData")?.count ?? 0) < 500
            let matchesHostTeam = (hostTeamID?.isEmpty == false && matchedInfo.teamId?.isEmpty == false)
                ? (hostTeamID!.caseInsensitiveCompare(matchedInfo.teamId!) == .orderedSame)
                : false
            if mainSlotEmpty || matchesHostTeam {
                // 覆写主存储前先把旧证书转存 .prev 备份槽（证书专题第 2 步安全网）
                GnoixContainerManager.backupCurrentCertificateToPrevSlot()
                UserDefaults.standard.set(matched.p12Data, forKey: "LCCertificateData")
                // 密码仅存 Keychain 私有组，成功后立即清理 UserDefaults 残留明文键
                GnoixContainerManager.syncJITLessCertificatePasswordToKeychain(matched.password)
                GnoixContainerManager.updateJITLessCertificateKeychainMirror(p12Data: matched.p12Data)
                UserDefaults.standard.synchronize()
            } else {
                NSLog("[AppleAuthService] 🛡️ 复用证书属于非宿主 Team (%@ != %@)，仅写入账号 Vault，保留宿主免 JIT 主槽", matchedInfo.teamId ?? "未知", hostTeamID ?? "未知")
            }
            NSLog("[AppleAuthService] ♻️ 云端预检命中已有证书 (SHA1: %@，来源: %@)，复用本地副本，未新申请", matched.sha1, matched.source)
            return (p12Data: matched.p12Data, password: matched.password, p12URL: p12URL)
        }
        
        // 4. 未命中：参考 BariStore，不当成错误直接阻断；继续向 Apple 申请新证书。
        //    若云端仍有名额，Apple 会正常签发新证书；只有返回 7460 时才让用户选择撤销一张指定证书。
        if !activeCerts.isEmpty {
            NSLog("[AppleAuthService] ℹ️ 云端已有 %d 张活跃证书但本机无匹配私钥，继续向 Apple 申请新证书（命中 7460 时再让用户选择撤销一张）", activeCerts.count)
        }
        return nil
    }
    
    // MARK: - 生成并导出免 JIT 专用 PKCS#12 开发证书与私钥 (解决自建 HTTP Anisette 无法走 Rust WebSocket 导致的问题)
    
    public func fetchOrCreateDevelopmentCertificateP12(
        password: String? = nil,
        anisetteServerURL: String,
        forceRefresh: Bool = false,
        retryOnExpired: Bool = true,
        expectedTeamID: String? = nil
    ) async throws -> (p12Data: Data, password: String, p12URL: URL) {
        // 第 3 批 hotd0g：证书密码强制随机高熵生成，不再使用硬编码 "123456"/"password"。
        let requestPassword: String = {
            if let password, !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return password
            }
            return GnoixContainerManager.getOrCreateRandomJITLessPassword()
        }()
        // 0. 取证前先自愈主存储（证书专题第 4 步）：UD 被清但 Keychain 镜像还在时先恢复当前证，
        // 避免下方缓存段误判未命中、白白走预检 / 新申请。UD 权威方向见 CM 的 ensureMainCertificateStoreHealed。
        GnoixContainerManager.ensureMainCertificateStoreHealed()

        // 0.5 多账号快路径：优先检查当前活跃账号专属 Vault 缓存，避免切换小号时烧证书 / 触发 7460
        let activeEmailForCache = (SecureStore.value(for: appleIDKey) ?? UserDefaults.standard.string(forKey: appleIDKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !forceRefresh,
           !activeEmailForCache.isEmpty,
           let acctCached = AppleAccountStore.shared.cachedP12(forEmail: activeEmailForCache) {
            let (acctTeamId, _, _) = GnoixContainerManager.getP12CertificateInfo(p12Data: acctCached.p12Data, password: acctCached.password)
            let expectedTeamId = rememberedTeamID() ?? lastUsedTeamID()
            let isTeamMatch = (expectedTeamId == nil || expectedTeamId!.isEmpty || expectedTeamId == acctTeamId)
            if acctTeamId != nil && isTeamMatch {
                if let expDate = ZSignBridge.getCertExpirationDate(fromP12Data: acctCached.p12Data, password: acctCached.password), expDate < Date() {
                    NSLog("[AppleAuthService] ⚠️ 当前账号 (%@) 缓存证书已过期，继续走云端预检流程", activeEmailForCache)
                } else {
                    let tempDir = FileManager.default.temporaryDirectory
                    let p12URL = tempDir.appendingPathComponent("ALTCertificate.p12")
                    try? acctCached.p12Data.write(to: p12URL, options: .atomic)
                    NSLog("[AppleAuthService] 💡 命中账号专属 Vault 缓存证书 (账号: %@, Team: %@)，秒级复用", activeEmailForCache, acctTeamId ?? "未知")
                    return (p12Data: acctCached.p12Data, password: acctCached.password, p12URL: p12URL)
                }
            }
        }
        
        // 1. 若本地沙盒已持久化有合规的免 JIT 证书，且未要求强制刷新，优先校验后秒级复用。
        // 校验判据（证书专题第 1 步）：与「预期 Team」比对——预期 = 当前账号记忆的签名 Team，
        // 取不到记忆时用上次实际使用的 Team 槽；两者都取不到视为无预期、接受缓存（存量快路径不变）。
        // 不再与宿主 Team 比对：宿主由哪个 Team 签名与本证书归属是两回事，误判会平白烧掉一张证书。
        if !forceRefresh,
           let cached = UserDefaults.standard.data(forKey: "LCCertificateData"),
           cached.count >= 500 && cached.first == 0x30 {
            let kcPass = GnoixContainerManager.loadJITLessCertificatePassword()
            let cachedPass = kcPass.isEmpty ? (UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? requestPassword) : kcPass
            let (cachedTeamId, _, _) = GnoixContainerManager.getP12CertificateInfo(p12Data: cached, password: cachedPass)
            
            if cachedTeamId == nil {
                // 解包/解析失败（多半是密码口径不一致或数据损坏）与 Team 不匹配必须分流：
                // 这是本地数据问题，只记日志并继续走下方预检流程，绝不因此删证或判 mismatch。
                NSLog("[AppleAuthService] ⚠️ 缓存免 JIT 证书无法解析出 Team ID（密码口径或数据问题），保留缓存并继续走云端预检流程")
            } else {
                let expectedTeamId = rememberedTeamID() ?? lastUsedTeamID()
                let isTeamMatch = (expectedTeamId == nil || expectedTeamId!.isEmpty || expectedTeamId == cachedTeamId)
                
                if !isTeamMatch {
                    // 与预期 Team 不符只视为未命中：缓存可能属于用户另一个 Team 的钥匙，原样保留，
                    // 待新证申请成功后由写回自然覆盖；绝不在申请前先删（申请失败旧证就回不来了）。
                    NSLog("[AppleAuthService] ⚠️ 缓存免 JIT 证书 Team ID (%@) 与预期签名 Team (%@) 不符，保留缓存并继续走云端预检流程", cachedTeamId ?? "未知", expectedTeamId ?? "未知")
                } else if let expDate = ZSignBridge.getCertExpirationDate(fromP12Data: cached, password: cachedPass), expDate < Date() {
                    // 已过期同样只视为未命中：保留缓存往下走，由预检/新申请流程处理。
                    NSLog("[AppleAuthService] ⚠️ 缓存免 JIT 证书已过期（%@），保留缓存并继续走云端预检流程", expDate.description)
                } else {
                    let tempDir = FileManager.default.temporaryDirectory
                    let p12URL = tempDir.appendingPathComponent("ALTCertificate.p12")
                    try? cached.write(to: p12URL, options: .atomic)
                    NSLog("[AppleAuthService] 💡 检测到本地已缓存有效免 JIT 证书 (证书 Team ID: %@)，秒级复用 (大小: %d 字节)", cachedTeamId ?? "未知", cached.count)
                    return (p12Data: cached, password: cachedPass, p12URL: p12URL)
                }
            }
        }
        
        let (token, validDSID, appleID) = try await ensureValidSessionAndCredentials(anisetteServerURL: anisetteServerURL)
        let accountID = SecureStore.value(for: accountIDKey) ?? UserDefaults.standard.string(forKey: accountIDKey) ?? ""
        
        do {
            let anisetteData = try await getSessionAnisetteData(fallbackServerURL: anisetteServerURL)
            
            let session = ALTAppleAPISession(dsid: validDSID, authToken: token, anisetteData: anisetteData)
            let account = ALTAccount()
            account.appleID = appleID
            account.identifier = accountID
            
            let teams: [ALTTeam] = try await withCheckedThrowingContinuation { continuation in
                ALTAppleAPI.shared.fetchTeams(for: account, session: session) { teams, error in
                    if let error = error {
                        continuation.resume(throwing: AuthError.apiError("获取开发者 Team 失败: \(error.localizedDescription)"))
                    } else if let teams = teams, !teams.isEmpty {
                        continuation.resume(returning: teams)
                    } else {
                        continuation.resume(throwing: AuthError.noActiveTeams)
                    }
                }
            }
            
            guard let team = resolveTeam(from: teams, preferredTeamID: expectedTeamID) else {
                throw AuthError.noActiveTeams
            }
            if let expected = expectedTeamID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !expected.isEmpty,
               expected.caseInsensitiveCompare(team.identifier.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame {
                throw AuthError.apiError("跨账号保护拦截：期望 Team \(expected)，与当前账号（\(appleID) / \(team.identifier)）不一致，已中止证书操作。")
            }
            
            // 申请前云端预检：本地任一 P12 副本若能与选定 Team 的云端证书按 SHA1 对上，直接复用、绝不新申请；
            // 云端已有活跃证书而本地无钥匙时，预检会抛专用错误停下来让用户决策（详见函数注释）。
            if let reused = try await precheckCloudCertificateReuse(defaultPassword: requestPassword, anisetteServerURL: anisetteServerURL) {
                return reused
            }
            
            // 向苹果官方请求签署全新开发证书
            var createdCert: ALTCertificate?
            do {
                createdCert = try await withCheckedThrowingContinuation { continuation in
                    ALTAppleAPI.shared.addCertificate(machineName: "Gnoix", to: team, session: session) { cert, error in
                        if let error = error {
                            continuation.resume(throwing: error)
                        } else if let cert = cert {
                            continuation.resume(returning: cert)
                        } else {
                            continuation.resume(throwing: AuthError.apiError("生成开发证书返回空对象"))
                        }
                    }
                }
            } catch {
                let nsErr = error as NSError
                let desc = error.localizedDescription.lowercased()
                let descWithoutSpace = desc.replacingOccurrences(of: " ", with: "")
                NSLog("[AppleAuthService] 证书生成初次调用返回错误: code=%d, domain=%@, desc=%@", nsErr.code, nsErr.domain, error.localizedDescription)
                // 仅把真正的开发证书配额错误（7460/3250/Maximum number of certificates）视为名额已满；
                // 不再因错误文案里普通出现 "certificate" 就误判为 7460。
                let isQuotaFull = nsErr.code == 7460 || nsErr.code == 3250
                    || desc.contains("7460") || desc.contains("3250")
                    || desc.contains("maximum number of certificates")
                    || descWithoutSpace.contains("maximumcertificates")
                if isQuotaFull {
                    NSLog("[AppleAuthService] ⚠️ 证书名额已满 (%@)，参考 BariStore 不自动撤销，转交用户选择单张证书", error.localizedDescription)
                    var activeCount = 0
                    var nearestText: String? = nil
                    if let cloudCerts = try? await fetchCloudCertificates(anisetteServerURL: anisetteServerURL) {
                        let now = Date()
                        let active = cloudCerts.filter { !$0.isRevoked && ($0.expirationDate ?? .distantFuture) > now }
                        activeCount = active.count
                        let nearest = active.compactMap { $0.expirationDate }.filter { $0 > now }.min() ?? active.compactMap { $0.expirationDate }.max()
                        nearestText = nearest.map { exp -> String in
                            let f = DateFormatter()
                            f.locale = Locale(identifier: "zh_CN")
                            f.dateFormat = "yyyy-MM-dd"
                            return f.string(from: exp)
                        }
                    }
                    let count = max(activeCount, 1)
                    lastCloudCertReuseBlock = (count: count, nearestExpiration: nearestText, recordedAt: Date())
                    throw AuthError.cloudCertificatesExistNoLocalKey(count: count, nearestExpiration: nearestText)
                } else {
                    throw error
                }
            }
            
            guard let validCert = createdCert else {
                throw AuthError.apiError("生成开发证书返回空对象")
            }
            
            NSLog("[AppleAuthService] 正在为新证书 (%@) 打包 PKCS#12，证书数据大小: %d 字节...", validCert.identifier ?? "未知ID", validCert.data?.count ?? 0)
            
            guard let p12Data = validCert.encryptedP12Data(withPassword: requestPassword),
                  p12Data.count >= 500 && p12Data.first == 0x30 else {
                throw AuthError.apiError("打包 PKCS#12 证书失败或数据损坏 (证书大小: \(validCert.data?.count ?? 0) 字节)")
            }
            
            let tempDir = FileManager.default.temporaryDirectory
            let p12URL = tempDir.appendingPathComponent("ALTCertificate.p12")
            try p12Data.write(to: p12URL, options: .atomic)
            
            let newCertInfo = GnoixContainerManager.getP12CertificateInfo(p12Data: p12Data, password: requestPassword)
            if !appleID.isEmpty {
                AppleAccountStore.shared.updateCachedP12(
                    forEmail: appleID,
                    p12Data: p12Data,
                    password: requestPassword,
                    teamID: newCertInfo.teamId,
                    sha1: newCertInfo.certSHA1
                )
            }
            // 仅当新证书 Team 与宿主描述文件 Team 一致（或主槽为空）时才更新宿主免 JIT 主槽，避免切小号破坏宿主免 JIT
            let hostTeamID = GnoixContainerManager.getHostProvisioningProfileDetails().teamId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let mainSlotEmpty = (UserDefaults.standard.data(forKey: "LCCertificateData")?.count ?? 0) < 500
            let matchesHostTeam = (hostTeamID?.isEmpty == false && newCertInfo.teamId?.isEmpty == false)
                ? (hostTeamID!.caseInsensitiveCompare(newCertInfo.teamId!) == .orderedSame)
                : false
            if mainSlotEmpty || matchesHostTeam {
                // 同步写入持久化存储供沙盒容器随时使用（覆写前先把旧证书转存 .prev 备份槽，证书专题第 2 步安全网）
                GnoixContainerManager.backupCurrentCertificateToPrevSlot()
                UserDefaults.standard.set(p12Data, forKey: "LCCertificateData")
                // 第 3 批 hotd0g 修复：密码仅存 Keychain 私有组并清理 UserDefaults 残留明文键
                GnoixContainerManager.syncJITLessCertificatePasswordToKeychain(requestPassword)
                GnoixContainerManager.updateJITLessCertificateKeychainMirror(p12Data: p12Data)
                UserDefaults.standard.synchronize()
            } else {
                NSLog("[AppleAuthService] 🛡️ 新签发证书属于非宿主 Team (%@ != %@)，仅写入账号 Vault，保留宿主免 JIT 主槽", newCertInfo.teamId ?? "未知", hostTeamID ?? "未知")
            }
            
            NSLog("[AppleAuthService] 🎉 成功通过官方 REST 通道生成并持久化免 JIT 证书 (大小: %d 字节)", p12Data.count)
            return (p12Data: p12Data, password: requestPassword, p12URL: p12URL)
        } catch {
            if retryOnExpired && isSessionExpiredError(error) {
                NSLog("[AppleAuthService] ⚠️ 证书生成会话提示过期 (1100)，尝试长效票据免密刷新后重试...")
                try await recoverExpiredSession(anisetteServerURL: anisetteServerURL)
                return try await fetchOrCreateDevelopmentCertificateP12(
                    password: requestPassword,
                    anisetteServerURL: anisetteServerURL,
                    forceRefresh: forceRefresh,
                    retryOnExpired: false,
                    expectedTeamID: expectedTeamID
                )
            }
            throw error
        }
    }
}


