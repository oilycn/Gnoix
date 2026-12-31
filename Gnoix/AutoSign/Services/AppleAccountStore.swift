import Foundation
import GnoixPluginKit

/// 加密存储在 GnoixVault 中的单个 Apple ID 账号完整会话记录
public struct StoredAppleAccountRecord: Codable, Identifiable, Equatable {
    public var id: String { email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    public var email: String
    public var displayName: String?
    public var dsid: String
    public var accountID: String
    public var authToken: String
    public var idmsToken: String
    public var sessionKeyB64: String
    public var identityCookieB64: String
    public var password: String
    public var boundMachineID: String?
    public var boundAnisetteMode: String?
    public var savedSessionAnisetteJSON: Data?

    public var lastTeamID: String?
    public var lastTeamName: String?
    public var appIDUsedCount: Int?
    public var appIDMaxQuantity: Int?

    public var cachedP12DataB64: String?
    public var cachedP12Password: String?
    public var cachedP12TeamID: String?
    public var cachedP12SHA1: String?

    public var updatedAt: Date

    public var hasGrandSlamTicket: Bool {
        !dsid.isEmpty
            && !idmsToken.isEmpty
            && (Data(base64Encoded: sessionKeyB64)?.isEmpty == false)
            && (Data(base64Encoded: identityCookieB64)?.isEmpty == false)
    }

    public var hasCachedP12: Bool {
        guard let b64 = cachedP12DataB64, let data = Data(base64Encoded: b64) else { return false }
        return data.count >= 500 && data.first == 0x30
    }

    public var summary: AppleAccountSummary {
        let clampedUsed: Int? = {
            guard let used = appIDUsedCount else { return nil }
            let effMax = (appIDMaxQuantity ?? 0) > 0 ? appIDMaxQuantity! : 10
            return min(effMax, max(0, used))
        }()
        return AppleAccountSummary(
            id: id,
            email: email,
            displayName: displayName,
            teamID: lastTeamID,
            teamName: lastTeamName,
            hasGrandSlamTicket: hasGrandSlamTicket,
            hasCachedP12: hasCachedP12,
            appIDUsedCount: clampedUsed,
            appIDMaxQuantity: appIDMaxQuantity,
            updatedAt: updatedAt
        )
    }
}

/// 面向 UI 展示的安全账号摘要（不含密码、Token 或私密票据）
public struct AppleAccountSummary: Identifiable, Equatable {
    public let id: String
    public let email: String
    public let displayName: String?
    public let teamID: String?
    public let teamName: String?
    public let hasGrandSlamTicket: Bool
    public let hasCachedP12: Bool
    public let appIDUsedCount: Int?
    public let appIDMaxQuantity: Int?
    public let updatedAt: Date

    public var shortName: String {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let prefix = trimmed.split(separator: "@").first, !prefix.isEmpty else {
            return trimmed
        }
        return String(prefix)
    }

    public var initialLetter: String {
        let base = (displayName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? shortName
        return base.first.map { String($0).uppercased() } ?? "A"
    }

    public var colorIndex: Int {
        Self.stableColorIndex(for: id)
    }

    /// 基于 FNV-1a 的确定性色相索引（0...4），避免 String.hashValue 随机加盐导致冷启动变色
    public static func stableColorIndex(for email: String) -> Int {
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var hash: UInt64 = 14695981039346656037
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return Int(hash % 5)
    }
}

/// 多 Apple ID 账号加密管理仓库（底层统一走 GnoixVault，零明文入 UserDefaults）
public final class AppleAccountStore {
    public static let shared = AppleAccountStore()

    private static let vaultPurpose = "apple.accounts.vault.v1"
    private static let grandSlamTicketVaultPurpose = "apple.grandslam.ticket"

    // 与 AppleAuthService 保持一致的键名
    private static let sessionTokenKey = "gnoix_apple_session_token"
    private static let dsidKey = "gnoix_apple_dsid"
    private static let appleIDKey = "gnoix_apple_id"
    private static let accountIDKey = "gnoix_apple_account_id"
    private static let accountNameKey = "gnoix_apple_account_name"
    private static let idmsTokenKey = "gnoix_apple_idms_token"
    private static let sessionKeyB64Key = "gnoix_apple_session_sk"
    private static let identityCookieB64Key = "gnoix_apple_session_c"
    private static let passwordKey = "gnoix_apple_password"
    private static let teamIDKey = "gnoix_apple_team_id"
    private static let savedSessionAnisetteKey = "gnoix_apple_session_anisette_data"

    /// 与 AppleAuthService.PersistedGrandSlamTicket 字段完全一致，供免密静默换票无缝读取
    private struct GrandSlamTicketEnvelope: Codable {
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

    private let lock = NSLock()
    private var cachedRecords: [StoredAppleAccountRecord]? = nil

    private init() {}

    private func normalizedKey(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func loadRecordsLocked() -> [StoredAppleAccountRecord] {
        if let cached = cachedRecords {
            return cached
        }
        guard let data = GnoixVault.shared.read(purpose: Self.vaultPurpose) else {
            // 仅当 Vault 中确实不存在该记录时才缓存空数组，避免锁屏读失败把空数组永久缓存
            if !GnoixVault.shared.exists(purpose: Self.vaultPurpose) {
                cachedRecords = []
            }
            return []
        }
        guard var records = try? JSONDecoder().decode([StoredAppleAccountRecord].self, from: data) else {
            return []
        }
        // 自动自愈历史串号污染的配额快照（如 16/10）：重置为 nil 等待重新拉取，避免显示假的满额红条
        var didHeal = false
        for idx in records.indices {
            if let used = records[idx].appIDUsedCount,
               let maxQ = records[idx].appIDMaxQuantity,
               maxQ > 0,
               used > maxQ {
                records[idx].appIDUsedCount = nil
                didHeal = true
            }
        }
        if didHeal {
            saveRecordsLocked(records)
            NSLog("[AppleAccountStore] 🧹 已自动清理异常超上限的配额快照，待刷新真实配额")
        } else {
            cachedRecords = records
        }
        return records
    }

    private func saveRecordsLocked(_ records: [StoredAppleAccountRecord]) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        do {
            try GnoixVault.shared.store(purpose: Self.vaultPurpose, data: data)
            cachedRecords = records
        } catch {
            NSLog("[AppleAccountStore] ⚠️ 多账号加密存储写入失败: %@", error.localizedDescription)
        }
    }

    // MARK: - 查询

    public func allSummaries() -> [AppleAccountSummary] {
        lock.lock()
        let records = loadRecordsLocked()
        lock.unlock()
        // 使用稳定字典序，避免切号、后台续签或更新配额后列表顺序来回跳动
        return records
            .sorted { $0.id < $1.id }
            .map { $0.summary }
    }

    public func record(forEmail email: String) -> StoredAppleAccountRecord? {
        let key = normalizedKey(email)
        guard !key.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return loadRecordsLocked().first { $0.id == key }
    }

    public func record(forTeamID teamID: String) -> StoredAppleAccountRecord? {
        let trimmed = teamID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let sorted = loadRecordsLocked().sorted { $0.updatedAt > $1.updatedAt }
        return sorted.first {
            ($0.lastTeamID?.caseInsensitiveCompare(trimmed) == .orderedSame)
                || ($0.cachedP12TeamID?.caseInsensitiveCompare(trimmed) == .orderedSame)
        }
    }

    public func cachedP12(forEmail email: String) -> (p12Data: Data, password: String, teamID: String?, sha1: String?)? {
        guard let rec = record(forEmail: email),
              let b64 = rec.cachedP12DataB64,
              let data = Data(base64Encoded: b64),
              data.count >= 500 && data.first == 0x30,
              let pass = rec.cachedP12Password, !pass.isEmpty else {
            return nil
        }
        return (data, pass, rec.cachedP12TeamID, rec.cachedP12SHA1)
    }

    public func allCachedP12Candidates() -> [(email: String, p12Data: Data, password: String, teamID: String?, sha1: String)] {
        lock.lock()
        let records = loadRecordsLocked().sorted { $0.updatedAt > $1.updatedAt }
        lock.unlock()
        var results: [(email: String, p12Data: Data, password: String, teamID: String?, sha1: String)] = []
        for rec in records {
            guard let b64 = rec.cachedP12DataB64,
                  let data = Data(base64Encoded: b64),
                  data.count >= 500 && data.first == 0x30,
                  let pass = rec.cachedP12Password, !pass.isEmpty,
                  let sha1 = rec.cachedP12SHA1, !sha1.isEmpty else {
                continue
            }
            results.append((email: rec.email, p12Data: data, password: pass, teamID: rec.cachedP12TeamID, sha1: sha1.lowercased()))
        }
        return results
    }

    // MARK: - 写入与同步

    /// 将当前活跃会话快照写入多账号 Vault（保留已有 P12/Team/配额快照，非空新值覆盖）
    public func upsertFromActiveSession(
        email: String,
        password: String? = nil,
        teamID: String? = nil,
        teamName: String? = nil,
        appIDUsed: Int? = nil,
        appIDMax: Int? = nil
    ) {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = normalizedKey(trimmedEmail)
        guard !key.isEmpty else { return }

        let activeEmail = (SecureStore.value(for: Self.appleIDKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let activeKey = normalizedKey(activeEmail)
        let keychainMatchesTarget = activeKey.isEmpty || activeKey == key
        if !keychainMatchesTarget {
            NSLog("[AppleAccountStore] 🛡️ upsertFromActiveSession 检测到 Keychain 活跃账号 (%@) 与目标账号 (%@) 不一致，仅合并显式参数以防跨账号污染", activeEmail, trimmedEmail)
        }

        let diskTicket: GrandSlamTicketEnvelope? = {
            guard keychainMatchesTarget,
                  let data = GnoixVault.shared.read(purpose: Self.grandSlamTicketVaultPurpose),
                  let env = try? JSONDecoder().decode(GrandSlamTicketEnvelope.self, from: data) else {
                return nil
            }
            return env
        }()
        let ticketMatches = diskTicket.map { normalizedKey($0.appleID) == key || activeEmail.isEmpty } ?? false
        let matchedTicket = ticketMatches ? diskTicket : nil

        let activeToken = keychainMatchesTarget ? (SecureStore.value(for: Self.sessionTokenKey) ?? "") : ""
        let activeDSID = keychainMatchesTarget ? (SecureStore.value(for: Self.dsidKey) ?? "") : ""
        let activeAccountID = keychainMatchesTarget ? (SecureStore.value(for: Self.accountIDKey) ?? "") : ""
        let activeName = keychainMatchesTarget ? SecureStore.value(for: Self.accountNameKey) : nil
        let activeIdms = keychainMatchesTarget ? (SecureStore.value(for: Self.idmsTokenKey) ?? "") : ""
        let activeSK = keychainMatchesTarget ? (SecureStore.value(for: Self.sessionKeyB64Key) ?? "") : ""
        let activeC = keychainMatchesTarget ? (SecureStore.value(for: Self.identityCookieB64Key) ?? "") : ""
        let activePwd = password ?? (keychainMatchesTarget ? (SecureStore.value(for: Self.passwordKey) ?? "") : "")
        let activeAniJSON = keychainMatchesTarget ? UserDefaults.standard.data(forKey: Self.savedSessionAnisetteKey) : nil
        let activeTeamID = keychainMatchesTarget
            ? (SecureStore.value(for: Self.teamIDKey) ?? UserDefaults.standard.string(forKey: Self.teamIDKey))
            : nil

        lock.lock()
        defer { lock.unlock() }
        var records = loadRecordsLocked()
        let existingIdx = records.firstIndex { $0.id == key }
        let existing = existingIdx.map { records[$0] }

        let finalDSID = nonEmpty(matchedTicket?.dsid) ?? nonEmpty(activeDSID) ?? existing?.dsid ?? ""
        let finalToken = nonEmpty(activeToken) ?? nonEmpty(matchedTicket?.authToken) ?? existing?.authToken ?? ""
        let finalIdms = nonEmpty(matchedTicket?.idmsToken) ?? nonEmpty(activeIdms) ?? existing?.idmsToken ?? ""
        let finalSK = nonEmpty(matchedTicket?.sessionKeyB64) ?? nonEmpty(activeSK) ?? existing?.sessionKeyB64 ?? ""
        let finalC = nonEmpty(matchedTicket?.identityCookieB64) ?? nonEmpty(activeC) ?? existing?.identityCookieB64 ?? ""
        let finalPassword = nonEmpty(activePwd) ?? existing?.password ?? ""
        let finalAccountID = nonEmpty(activeAccountID) ?? existing?.accountID ?? ""
        let finalDisplayName = nonEmpty(activeName) ?? existing?.displayName

        let mergedMax = (appIDMax.flatMap { $0 > 0 ? $0 : nil }) ?? existing?.appIDMaxQuantity
        let mergedUsed: Int? = {
            guard let rawUsed = appIDUsed ?? existing?.appIDUsedCount else { return nil }
            if let maxQ = mergedMax, maxQ > 0 {
                return min(maxQ, max(0, rawUsed))
            }
            return max(0, rawUsed)
        }()

        let updated = StoredAppleAccountRecord(
            email: trimmedEmail,
            displayName: finalDisplayName,
            dsid: finalDSID,
            accountID: finalAccountID,
            authToken: finalToken,
            idmsToken: finalIdms,
            sessionKeyB64: finalSK,
            identityCookieB64: finalC,
            password: finalPassword,
            boundMachineID: nonEmpty(matchedTicket?.boundMachineID) ?? existing?.boundMachineID,
            boundAnisetteMode: nonEmpty(matchedTicket?.boundAnisetteMode) ?? existing?.boundAnisetteMode,
            savedSessionAnisetteJSON: activeAniJSON ?? existing?.savedSessionAnisetteJSON,
            lastTeamID: nonEmpty(teamID) ?? nonEmpty(activeTeamID) ?? existing?.lastTeamID,
            lastTeamName: nonEmpty(teamName) ?? existing?.lastTeamName,
            appIDUsedCount: mergedUsed,
            appIDMaxQuantity: mergedMax,
            cachedP12DataB64: existing?.cachedP12DataB64,
            cachedP12Password: existing?.cachedP12Password,
            cachedP12TeamID: existing?.cachedP12TeamID,
            cachedP12SHA1: existing?.cachedP12SHA1,
            updatedAt: Date()
        )

        if let idx = existingIdx {
            records[idx] = updated
        } else {
            records.append(updated)
        }
        saveRecordsLocked(records)
    }

    public func updateCachedP12(
        forEmail email: String,
        p12Data: Data,
        password: String,
        teamID: String?,
        sha1: String?
    ) {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = normalizedKey(trimmedEmail)
        guard !key.isEmpty, p12Data.count >= 500, p12Data.first == 0x30 else { return }

        lock.lock()
        defer { lock.unlock() }
        var records = loadRecordsLocked()
        guard let idx = records.firstIndex(where: { $0.id == key }) else { return }
        records[idx].cachedP12DataB64 = p12Data.base64EncodedString()
        records[idx].cachedP12Password = password
        if let teamID = nonEmpty(teamID) {
            records[idx].cachedP12TeamID = teamID
            if records[idx].lastTeamID == nil || records[idx].lastTeamID?.isEmpty == true {
                records[idx].lastTeamID = teamID
            }
        }
        if let sha1 = nonEmpty(sha1) {
            records[idx].cachedP12SHA1 = sha1.lowercased()
        }
        records[idx].updatedAt = Date()
        saveRecordsLocked(records)
    }

    public func updateQuotaSnapshot(
        forEmail email: String,
        used: Int?,
        max: Int?,
        teamID: String?,
        teamName: String?
    ) {
        let key = normalizedKey(email)
        guard !key.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        var records = loadRecordsLocked()
        guard let idx = records.firstIndex(where: { $0.id == key }) else { return }
        if let max, max > 0 { records[idx].appIDMaxQuantity = max }
        if let used {
            if let maxQ = records[idx].appIDMaxQuantity, maxQ > 0 {
                records[idx].appIDUsedCount = Swift.min(maxQ, Swift.max(0, used))
            } else {
                records[idx].appIDUsedCount = Swift.max(0, used)
            }
        }
        if let teamID = nonEmpty(teamID) { records[idx].lastTeamID = teamID }
        if let teamName = nonEmpty(teamName) { records[idx].lastTeamName = teamName }
        records[idx].updatedAt = Date()
        saveRecordsLocked(records)
    }

    // MARK: - 激活与切换

    /// 将指定账号会话切换为当前活跃会话（不覆写 LCCertificateData，保护宿主免 JIT 证书）
    @discardableResult
    public func activateAccount(email: String) -> StoredAppleAccountRecord? {
        guard let rec = record(forEmail: email) else { return nil }

        // 1. 切换 Keychain 活跃会话
        setOrRemoveSecure(rec.authToken, key: Self.sessionTokenKey)
        setOrRemoveSecure(rec.dsid, key: Self.dsidKey)
        SecureStore.set(rec.email, for: Self.appleIDKey)
        setOrRemoveSecure(rec.accountID, key: Self.accountIDKey)
        setOrRemoveSecure(rec.displayName ?? "", key: Self.accountNameKey)
        setOrRemoveSecure(rec.idmsToken, key: Self.idmsTokenKey)
        setOrRemoveSecure(rec.sessionKeyB64, key: Self.sessionKeyB64Key)
        setOrRemoveSecure(rec.identityCookieB64, key: Self.identityCookieB64Key)
        setOrRemoveSecure(rec.password, key: Self.passwordKey)

        // 同步 Team ID 槽，避免串用上一账号的 lastUsedTeamID
        if let team = nonEmpty(rec.lastTeamID) {
            SecureStore.set(team, for: Self.teamIDKey)
            UserDefaults.standard.set(team, forKey: Self.teamIDKey)
        } else {
            SecureStore.removeValue(for: Self.teamIDKey)
            UserDefaults.standard.removeObject(forKey: Self.teamIDKey)
        }

        // 2. 切换 Vault 中的活跃长效票据
        if rec.hasGrandSlamTicket {
            let env = GrandSlamTicketEnvelope(
                appleID: rec.email,
                dsid: rec.dsid,
                authToken: rec.authToken,
                idmsToken: rec.idmsToken,
                sessionKeyB64: rec.sessionKeyB64,
                identityCookieB64: rec.identityCookieB64,
                updatedAt: rec.updatedAt.timeIntervalSince1970,
                boundMachineID: rec.boundMachineID,
                boundAnisetteMode: rec.boundAnisetteMode
            )
            if let data = try? JSONEncoder().encode(env) {
                try? GnoixVault.shared.store(purpose: Self.grandSlamTicketVaultPurpose, data: data)
            }
        } else {
            GnoixVault.shared.remove(purpose: Self.grandSlamTicketVaultPurpose)
        }

        // 3. 切换绑定会话 Anisette 指纹
        if let aniData = rec.savedSessionAnisetteJSON, !aniData.isEmpty {
            UserDefaults.standard.set(aniData, forKey: Self.savedSessionAnisetteKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.savedSessionAnisetteKey)
        }

        // 4. 清理旧账号内存指纹缓存与认证 Cookie，并同步签名后端
        AppleAuthService.clearSessionCache()
        ALTAppleAPI.shared.clearAuthenticationCookies()
        if !rec.authToken.isEmpty && !rec.dsid.isEmpty {
            SigningBackendRegistry.shared.current.saveDeveloperSession(
                token: rec.authToken,
                dsid: rec.dsid,
                appleID: rec.email
            )
        }

        NSLog("[AppleAccountStore] 🔄 已切换活跃 Apple ID 账号: %@ (Team: %@)", rec.email, rec.lastTeamID ?? "未知")
        return rec
    }

    public func removeAccount(email: String) {
        let key = normalizedKey(email)
        guard !key.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var records = loadRecordsLocked()
        records.removeAll { $0.id == key }
        saveRecordsLocked(records)
        Task {
            await OnDeviceAnisetteProvider.shared.resetIdentity(accountScope: email)
        }
    }

    /// 清除指定账号在 Vault 中保存的失效 GrandSlam 长效票据，避免切换账号后复活死票据反复报 -22411
    public func clearGrandSlamTicket(forEmail email: String) {
        let key = normalizedKey(email)
        guard !key.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var records = loadRecordsLocked()
        guard let idx = records.firstIndex(where: { $0.id == key }) else { return }
        records[idx].idmsToken = ""
        records[idx].sessionKeyB64 = ""
        records[idx].identityCookieB64 = ""
        records[idx].boundMachineID = nil
        records[idx].boundAnisetteMode = nil
        records[idx].updatedAt = Date()
        saveRecordsLocked(records)
    }

    /// 老单账号用户无感迁移至多账号库
    public func migrateActiveAccountIfNeeded(
        email: String,
        teamID: String?,
        teamName: String?,
        appIDUsed: Int?,
        appIDMax: Int?
    ) {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if record(forEmail: trimmed) == nil {
            upsertFromActiveSession(
                email: trimmed,
                teamID: teamID,
                teamName: teamName,
                appIDUsed: appIDUsed,
                appIDMax: appIDMax
            )
            // 仅在首次迁移时尝试把主存储 P12 关联到该单账号（Team 一致或宿主无冲突）
            if let mainP12 = UserDefaults.standard.data(forKey: "LCCertificateData"),
               mainP12.count >= 500 && mainP12.first == 0x30 {
                let kcPass = GnoixContainerManager.loadJITLessCertificatePassword()
                let pass = kcPass.isEmpty ? (UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? "") : kcPass
                if !pass.isEmpty {
                    let info = GnoixContainerManager.getP12CertificateInfo(p12Data: mainP12, password: pass)
                    updateCachedP12(forEmail: trimmed, p12Data: mainP12, password: pass, teamID: info.teamId, sha1: info.certSHA1)
                }
            }
            NSLog("[AppleAccountStore] ✅ 已将现有单账号无感迁入多账号 Vault: %@", trimmed)
        }
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func setOrRemoveSecure(_ value: String, key: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            SecureStore.removeValue(for: key)
        } else {
            SecureStore.set(trimmed, for: key)
        }
    }
}
