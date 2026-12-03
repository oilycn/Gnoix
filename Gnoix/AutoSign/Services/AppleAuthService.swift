import Foundation
import GnoixPluginKit
import UIKit
import CommonCrypto
import CryptoKit

/// Apple 开发者认证与证书真实交互服务
/// 遵循 SideStore 架构：基于苹果官方 GrandSlam (SRP-6a) 协议与远程 Anisette 设备指纹
/// 独立一次性登录，长期持久化 Session Token，后续全自动无感续签
public final class AppleAuthService {
    public static let shared = AppleAuthService()
    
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
    }

    private static var ticketFileURL: URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = appSupport.appendingPathComponent("GnoixAuth", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("grandslam_ticket.json")
    }

    private func saveGrandSlamTicketToDisk(appleID: String, dsid: String, authToken: String, idmsToken: String, skB64: String, cB64: String) {
        guard let url = Self.ticketFileURL else { return }
        let ticket = PersistedGrandSlamTicket(
            appleID: appleID,
            dsid: dsid,
            authToken: authToken,
            idmsToken: idmsToken,
            sessionKeyB64: skB64,
            identityCookieB64: cB64,
            updatedAt: Date().timeIntervalSince1970
        )
        if let data = try? JSONEncoder().encode(ticket) {
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private func loadGrandSlamTicketFromDisk() -> PersistedGrandSlamTicket? {
        guard let url = Self.ticketFileURL,
              let data = try? Data(contentsOf: url),
              let ticket = try? JSONDecoder().decode(PersistedGrandSlamTicket.self, from: data) else {
            return nil
        }
        return ticket
    }

    private func removeGrandSlamTicketFromDisk() {
        if let url = Self.ticketFileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private let legacySessionTokenKey = "wftv_apple_session_token"
    private let legacyDsidKey = "wftv_apple_dsid"
    private let legacyAppleIDKey = "wftv_apple_id"
    private let legacyAccountIDKey = "wftv_apple_account_id"
    private let legacyAccountNameKey = "wftv_apple_account_name"
    private let legacySavedSessionAnisetteKey = "wftv_apple_session_anisette_data"
    
    // 2FA 流程暂存回调
    private var pendingTwoFactorCompletion: ((String?) -> Void)?
    private var pendingAuthContinuation: CheckedContinuation<Void, Error>?
    
    public init() {}
    
    /// 当前是否已完成 Apple ID 登录
    public var isLoggedIn: Bool {
        guard let token = getStoredSessionToken(), !token.isEmpty else {
            return false
        }
        return true
    }
    
    /// 获取当前存储的持久化 Session Token
    public func getStoredSessionToken() -> String? {
        if let token = SecureStore.value(for: sessionTokenKey), !token.isEmpty {
            return token
        }
        if let token = UserDefaults.standard.string(forKey: sessionTokenKey), !token.isEmpty {
            return token
        }
        SigningBackendRegistry.shared.current.syncSessionToSecureStore(appleID: "")
        return SecureStore.value(for: sessionTokenKey) ?? SecureStore.value(for: legacySessionTokenKey) ?? UserDefaults.standard.string(forKey: sessionTokenKey)
    }
    
    /// 获取当前存储的开发者 DSID
    public func getStoredDSID() -> String? {
        if let dsid = SecureStore.value(for: dsidKey), !dsid.isEmpty {
            return dsid
        }
        if let legacy = SecureStore.value(for: legacyDsidKey), !legacy.isEmpty {
            return legacy
        }
        if let userDef = UserDefaults.standard.string(forKey: dsidKey), !userDef.isEmpty {
            return userDef
        }
        if let legacyUserDef = UserDefaults.standard.string(forKey: legacyDsidKey), !legacyUserDef.isEmpty {
            return legacyUserDef
        }
        SigningBackendRegistry.shared.current.syncSessionToSecureStore(appleID: "")
        return SecureStore.value(for: dsidKey) ?? SecureStore.value(for: legacyDsidKey) ?? UserDefaults.standard.string(forKey: dsidKey)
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

    /// 优先通过持久化长效 GrandSlam 票据 (GsIdmsToken + sk + c) 免密静默刷新短效 Xcode App Token（o=apptokens）。
    /// 不走 SRP 账号密码握手、不触发 2FA、不触发登录风控（与 SideStore / SideInstaller 原理完全一致）。
    public func refreshAppTokenSilently(anisetteServerURL: String) async -> Bool {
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
            return false
        }
        do {
            let freshAni = try await fetchResolvedAnisetteData(serverURLString: anisetteServerURL)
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
            UserDefaults.standard.set(newToken, forKey: sessionTokenKey)
            let appleID = (diskTicket?.appleID.isEmpty == false ? diskTicket?.appleID : nil)
                ?? SecureStore.value(for: appleIDKey)
                ?? UserDefaults.standard.string(forKey: appleIDKey)
                ?? ""
            saveGrandSlamTicketToDisk(appleID: appleID, dsid: dsid, authToken: newToken, idmsToken: idmsToken, skB64: skB64, cB64: cB64)
            Self.sessionCacheLock.withLock {
                Self.sessionAnisetteCache = CachedSessionAnisette(data: freshAni.copy() as! ALTAnisetteData, serverURL: anisetteServerURL, timestamp: Date())
            }
            SigningBackendRegistry.shared.current.saveDeveloperSession(token: newToken, dsid: dsid, appleID: appleID)
            NSLog("[AppleAuthService] 🎫 已通过长效 GsIdmsToken 免密无感换取全新开发者 App Token（0 密码 / 0 2FA / 0 风控）！")
            return true
        } catch {
            NSLog("[AppleAuthService] ⚠️ 长效票据免密刷新未成功 (%@)，将降级检查凭据自愈", error.localizedDescription)
            return false
        }
    }

    /// 统一处理 1100 会话过期恢复：优先免密 apptokens 换票，仅在缺少长效票据或票据失效时才降级到密码重登
    private func recoverExpiredSession(anisetteServerURL: String) async throws {
        Self.clearSessionCache()
        if await refreshAppTokenSilently(anisetteServerURL: anisetteServerURL) {
            return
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
        NSLog("[AppleAuthService] 🔄 尚无可用长效票据，降级通过已保存凭据静默重登 Apple ID: %@", currentAppleID)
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
        removeGrandSlamTicketFromDisk()
        UserDefaults.standard.removeObject(forKey: savedSessionAnisetteKey)
        
        SecureStore.removeValue(for: legacySessionTokenKey)
        SecureStore.removeValue(for: legacyDsidKey)
        SecureStore.removeValue(for: legacyAppleIDKey)
        SecureStore.removeValue(for: legacyAccountIDKey)
        SecureStore.removeValue(for: legacyAccountNameKey)
        UserDefaults.standard.removeObject(forKey: legacySavedSessionAnisetteKey)
        pendingTwoFactorCompletion = nil
        pendingAuthContinuation = nil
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
            }
        }
    }
    
    // MARK: - 构建 ALTAnisetteData
    
    private func makeAnisetteData(from headers: [String: String]) -> ALTAnisetteData {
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
            
        var deviceSerial = getHeader(["X-Apple-I-SRL-NO", "deviceSerialNumber"])
            ?? UserDefaults.standard.string(forKey: "custom_mac_serial_no")
            ?? "FVFF70E1Q6LR"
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
            if let returnedSerial = getHeader(["X-Apple-I-SRL-NO", "deviceSerialNumber"]), !returnedSerial.isEmpty, returnedSerial != "0" {
                deviceSerial = returnedSerial
            } else if deviceSerial.isEmpty || deviceSerial == "0" {
                let saved = UserDefaults.standard.string(forKey: "custom_mac_serial_no")
                deviceSerial = (saved != nil && !saved!.isEmpty && saved != "0") ? saved! : "FVFF70E1Q6LR"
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
        let locale = Locale(identifier: getHeader(["X-Apple-Locale", "locale"]) ?? "en_US")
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
    
    /// 统一获取解析后的 Anisette 数据（仅远程服务器）
    public func fetchResolvedAnisetteData(
        serverURLString: String? = nil
    ) async throws -> ALTAnisetteData {
        var currentConfig = AutoSignConfig.loadCurrent()
        if let explicitURL = serverURLString, !explicitURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            currentConfig.anisetteServerURL = explicitURL
        }

        do {
            let (headers, engineName) = try await anisetteClient.resolveAnisetteHeaders(config: currentConfig)
            NSLog("[AppleAuthService] 🔑 已通过 [%@] 成功获取 Anisette 设备指纹", engineName)
            return makeAnisetteData(from: headers)
        } catch {
            // 专用服务器模式：用户明确配置了节点时忠实使用该节点，不自动污染为公共节点
            NSLog("[AppleAuthService] ❌ Anisette 服务器 (%@) 请求失败: %@", currentConfig.anisetteServerURL, error.localizedDescription)
            throw error
        }
    }
    
    // MARK: - 会话级 Anisette 凭证短效缓存 (对齐 SideStore remoteCacheDuration: 30.0s)
    private struct CachedSessionAnisette {
        let data: ALTAnisetteData
        let serverURL: String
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
        let targetServerURL = fallbackServerURL ?? AutoSignConfig.loadCurrent().anisetteServerURL
        
        // 🌟 1. 对齐 SideStore / isideload (needs_refresh < 60s)：
        // 在 50 秒有效窗口内直接复用内存缓存的 Anisette 凭证（OTP 有效期为 60 秒）
        if let cache = Self.sessionCacheLock.withLock({ Self.sessionAnisetteCache }),
           Date().timeIntervalSince(cache.timestamp) < 50.0 {
            NSLog("[AppleAuthService] ⚡️ 复用 50 秒有效窗口内的会话 Anisette 凭据 (MachineID: %@)", cache.data.machineID)
            return cache.data.copy() as! ALTAnisetteData
        }
        
        // 🌟 2. 超过 50 秒窗口后，通过持久化的同一份 adi.pb (V3 /v3/get_headers) 刷新最新 60s 动态 OTP，同时保持 MachineID 100% 不变！
        let freshAni = try await fetchResolvedAnisetteData(serverURLString: fallbackServerURL)
        
        if let data = UserDefaults.standard.data(forKey: savedSessionAnisetteKey),
           let json = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: String],
           let savedAni = ALTAnisetteData(json: json),
           savedAni.machineID == freshAni.machineID {
            freshAni.localUserID = savedAni.localUserID
            freshAni.deviceUniqueIdentifier = savedAni.deviceUniqueIdentifier
            if savedAni.deviceSerialNumber.count > 0 {
                freshAni.deviceSerialNumber = savedAni.deviceSerialNumber
            }
            if savedAni.deviceDescription.count > 0 {
                freshAni.deviceDescription = savedAni.deviceDescription
            }
        } else {
            if let encoded = try? JSONSerialization.data(withJSONObject: freshAni.json(), options: []) {
                UserDefaults.standard.set(encoded, forKey: savedSessionAnisetteKey)
            }
        }
        
        Self.sessionCacheLock.withLock {
            Self.sessionAnisetteCache = CachedSessionAnisette(data: freshAni.copy() as! ALTAnisetteData, serverURL: targetServerURL, timestamp: Date())
        }
        
        NSLog("[AppleAuthService] 🔄 已基于持久化 adi.pb 刷新 60s 动态 OTP (恒定 MachineID: %@)", freshAni.machineID)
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
        isSilentAutoRetry: Bool = false
    ) async throws {
        let cleanAppleID = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanAppleID.isEmpty else { throw AuthError.missingCredentials }
        guard !password.isEmpty else { throw AuthError.missingPassword }

        try Self.checkAndAcquireLoginGate(appleID: cleanAppleID, isSilentAutoRetry: isSilentAutoRetry)
        defer { Self.releaseLoginGate() }
        
        let currentConfig = AutoSignConfig.loadCurrent()
        let effectiveServer = anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? currentConfig.anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
            : anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if effectiveServer.isEmpty {
            throw AuthError.anisetteError("请先配置 Anisette 服务器地址")
        }
        
        // 密码即为真实账户密码，绝不擅自截断末尾字符
        let actualPassword = password
        
        // 1. 尝试首次认证
        let primaryData: ALTAnisetteData
        do {
            primaryData = try await fetchResolvedAnisetteData(serverURLString: anisetteServerURL)
        } catch {
            throw AuthError.anisetteError(error.localizedDescription)
        }
        
        do {
            try await executeGrandSlamAuth(
                cleanAppleID: cleanAppleID,
                actualPassword: actualPassword,
                anisetteData: primaryData
            )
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
        } catch let primaryError {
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
            
            NSLog("[AppleAuthService] ⚠️ 认证未通过，已禁止多节点自动轮询重试以保护账号安全: %@", primaryError.localizedDescription)
            
            // 严格防风控策略：绝不再自动重置 adi.pb 并循环撞击多个公共节点（短时间多指纹连打极易触发 -20209 锁号）。
            // 遇到明确风控/锁号错误立即熔断 60 秒并提示用户手动排查。
            let desc = primaryError.localizedDescription.lowercased()
            let isAccountLocked = desc.contains("-20209") || desc.contains("iforgot") || desc.contains("locked")
            let isRiskControl = desc.contains("-22406") || desc.contains("-22410") || desc.contains("-22421") || desc.contains("-29004") || desc.contains("-80045") || desc.contains("-80046") || desc.contains("-45061") || desc.contains("-23782") || desc.contains("this action could not be completed")
            if isAccountLocked || isRiskControl {
                Self.tripRiskCircuitBreaker(for: cleanAppleID, seconds: isAccountLocked ? 120 : 60)
            }
            if desc.contains("-22410") || desc.contains("this action could not be completed") {
                throw AuthError.apiError("苹果认证服务器临时拒绝了本次登录 (-22410)，通常因当前 Anisette 节点或网络触发风控。\n💡 建议：1. 稍等 1 分钟再试（已开启防风控冷却保护）；2. 切换网络或手动更换独享/稳定 Anisette 节点。")
            }
            
            throw primaryError
        }
    }
    
    private func executeGrandSlamAuth(
        cleanAppleID: String,
        actualPassword: String,
        anisetteData: ALTAnisetteData
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var continuationResumed = false
            
            ALTAppleAPI.shared.anisetteDataAsyncProvider = { [weak self] (callback: @escaping (ALTAnisetteData?) -> Void) in
                guard let self = self else { callback(nil); return }
                Task {
                    do {
                        let fresh = try await self.fetchResolvedAnisetteData()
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
                    
                    self.pendingTwoFactorCompletion = submitVerificationCode
                    
                    if !continuationResumed {
                        continuationResumed = true
                        continuation.resume(throwing: AuthError.requiresTwoFactor(securityCodeLength: 6))
                    } else if let secondContinuation = self.pendingAuthContinuation {
                        self.pendingAuthContinuation = nil
                        secondContinuation.resume(throwing: AuthError.requiresTwoFactor(securityCodeLength: 6))
                    }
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
                        
                        if !continuationResumed {
                            continuationResumed = true
                            continuation.resume(throwing: throwErr)
                        } else if let secondContinuation = self.pendingAuthContinuation {
                            self.pendingAuthContinuation = nil
                            secondContinuation.resume(throwing: throwErr)
                        }
                        return
                    }
                    
                    guard let session = session, !session.authToken.isEmpty else {
                        let err = AuthError.invalidCredentials("苹果服务器未返回有效的 Session Token")
                        if !continuationResumed {
                            continuationResumed = true
                            continuation.resume(throwing: err)
                        } else if let secondContinuation = self.pendingAuthContinuation {
                            self.pendingAuthContinuation = nil
                            secondContinuation.resume(throwing: err)
                        }
                        return
                    }
                    
                    let token = session.authToken
                    // 持久化保存 Xcode 开发者 Session Token、DSID 与长效 GrandSlam 票据 (idmsToken/sk/c)
                    SecureStore.set(token, for: self.sessionTokenKey)
                    SecureStore.set(session.dsid, for: self.dsidKey)
                    UserDefaults.standard.set(token, forKey: self.sessionTokenKey)
                    UserDefaults.standard.set(session.dsid, forKey: self.dsidKey)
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
                            cB64: cB64
                        )
                        NSLog("[AppleAuthService] 🎫 已双轨持久化长效 GrandSlam 票据 (Keychain + 沙盒文件)，后续 1100 过期将自动免密无感刷新")
                    }
                    if let acc = account {
                        SecureStore.set(acc.appleID, for: self.appleIDKey)
                        SecureStore.set(acc.identifier, for: self.accountIDKey)
                        SecureStore.set(acc.name, for: self.accountNameKey)
                    } else {
                        SecureStore.set(cleanAppleID, for: self.appleIDKey)
                    }
                    
                    // 🌟 持久化保存登录时绑定的硬件会话指纹，保证后续所有请求机器指纹绝对一致，避免 1100
                    let aniData = session.anisetteData
                    if let encoded = try? JSONSerialization.data(withJSONObject: aniData.json(), options: []) {
                        UserDefaults.standard.set(encoded, forKey: self.savedSessionAnisetteKey)
                        NSLog("[AppleAuthService] 💾 成功持久化保存登录时绑定的硬件会话指纹 (MachineID: %@)", aniData.machineID)
                    }
                    Self.sessionCacheLock.lock()
                    Self.sessionAnisetteCache = CachedSessionAnisette(data: aniData.copy() as! ALTAnisetteData, serverURL: "", timestamp: Date())
                    Self.sessionCacheLock.unlock()
                    
                    // 🌟 同步保存至 SideSigner 开发者会话目录，让二进制签名器无缝使用
                    SigningBackendRegistry.shared.current.saveDeveloperSession(
                        token: token,
                        dsid: session.dsid,
                        appleID: cleanAppleID
                    )
                    
                    if !continuationResumed {
                        continuationResumed = true
                        continuation.resume(returning: ())
                    } else if let secondContinuation = self.pendingAuthContinuation {
                        self.pendingAuthContinuation = nil
                        secondContinuation.resume(returning: ())
                    }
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
        
        guard let pendingCompletion = self.pendingTwoFactorCompletion else {
            throw AuthError.invalidCredentials("认证上下文已过期，请重新点击登录")
        }
        
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.pendingAuthContinuation = continuation
            
            // 提交 6 位验证码至苹果 validate 接口
            pendingCompletion(cleanCode)
            self.pendingTwoFactorCompletion = nil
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
    
    // MARK: - 使用持久化 Token 与 GrandSlam 会话向苹果真实申请 7 天描述文件
    
    public func fetchLatestProfileWithStoredToken(
        bundleID: String,
        appName: String? = nil,
        anisetteServerURL: String,
        targetCertificateSHA1: String? = nil,
        targetDeviceUDID: String? = nil,
        preserveExactBundleID: Bool = false,
        enableAppGroups: Bool = true,
        requestedAppGroups: [String] = [],
        retryOnExpired: Bool = true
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
        
        guard let team = teams.first else {
            throw AuthError.noActiveTeams
        }
        
        // 🌟 记录并同步真实的开发者 Team ID 至持久化存储与 AutoSignManager
        let realTeamID = team.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if !realTeamID.isEmpty {
            SecureStore.set(realTeamID, for: "gnoix_apple_team_id")
            SecureStore.removeValue(for: "wftv_apple_team_id")
            UserDefaults.standard.set(realTeamID, forKey: "gnoix_apple_team_id")
            Task { @MainActor in
                AutoSignManager.shared.certInfo.teamID = realTeamID
            }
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
            if let data = UserDefaults.standard.data(forKey: "gnoix_autosign_pairing_v1") ?? UserDefaults.standard.data(forKey: "wftv_autosign_pairing_v1") ?? UserDefaults.standard.data(forKey: "wftv_pairing_file"),
               let savedPairing = try? JSONDecoder().decode(PairingFile.self, from: data),
               !savedPairing.udid.isEmpty {
                return savedPairing.udid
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
            // 0. 🌟 绝对优先：当前运行宿主大小写完全一致的已注册 App ID（确保 iOS installd 100% 就地覆盖更新，不丢数据）
            if isHostApp {
                if let exactMatch = list.first(where: { $0.bundleIdentifier == hostRealBundleID }) {
                    NSLog("[AppleAuthService] 🛡️ 宿主精确命中当前运行 Bundle ID (就地覆盖): %@", exactMatch.bundleIdentifier)
                    return exactMatch
                }
                if let match = list.first(where: { item in
                    hostCandidateBundleIDs.contains { $0.caseInsensitiveCompare(item.bundleIdentifier) == .orderedSame }
                }) {
                    NSLog("[AppleAuthService] 🛡️ 宿主锁定固定/备用 App ID: %@", match.bundleIdentifier)
                    return match
                }
                if let match = list.first(where: {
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
                }) {
                    NSLog("[AppleAuthService] 🛡️ 宿主强制复用云端已有 App ID: %@", match.bundleIdentifier)
                    return match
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
                    if raw.caseInsensitiveCompare(hostRealBundleID) == .orderedSame ||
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
                        if strippedPrefix == hostRealBundleID.lowercased() ||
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
            // 🚨 注意：多任务扩展需要特定的 App Group 且必须前缀对齐，绝不能使用通用通配符
            if !isLiveProcessExtension, let wildcard = list.first(where: { $0.bundleIdentifier == "*" || $0.bundleIdentifier.hasSuffix(".*") }) {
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
                return appName ?? "App-\(String(baseBundleID.suffix(8)))"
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
                        if CharacterSet.alphanumerics.contains(scalar) || scalar == " " {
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
                
                var desiredOrdered: [String] = []
                for gid in rawDesiredGroups where !desiredOrdered.contains(where: { $0.caseInsensitiveCompare(gid) == .orderedSame }) {
                    desiredOrdered.append(gid)
                }
                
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
                if groupsToAssign.isEmpty, let reusableGroup = existingGroups.first {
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
        
        if remainingSeconds < 5 * 86400 {
            needsDeleteAndRefresh = true
            refreshReason = "描述文件剩余有效期不足 5 天 (\(String(format: "%.1f", remainingSeconds / 86400.0)) 天)"
        }
        
        if let targetSHA1 = targetCertificateSHA1?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines), !targetSHA1.isEmpty {
            if !profileCertSHA1s.contains(targetSHA1) {
                needsDeleteAndRefresh = true
                let reason = "苹果服务器返回的描述文件证书白名单未包含当前签名私钥证书 (目标SHA1: \(targetSHA1), 描述文件现有SHA1列表: \(Array(profileCertSHA1s)))"
                refreshReason = refreshReason.isEmpty ? reason : "\(refreshReason); \(reason)"
            }
        }
        
        // 🌟 核心防 0xe8008015 错误：严格校验描述文件中是否已授权当前真机设备 UDID
        if let currentUDID = resolvedUDID?.trimmingCharacters(in: .whitespacesAndNewlines), !currentUDID.isEmpty {
            let hasDevice = profile.deviceIDs.contains { $0.caseInsensitiveCompare(currentUDID) == .orderedSame }
            if !hasDevice {
                needsDeleteAndRefresh = true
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
            
            _ = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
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
            
            if let validFresh = freshProfile {
                profile = validFresh
                profileCertSHA1s = extractCertSHA1s(from: profile)
                NSLog("[AppleAuthService] 🎉 成功拉取苹果重新签发的全新描述文件！所含证书 SHA1: %@, 授权设备数: %ld", Array(profileCertSHA1s), profile.deviceIDs.count)
                if let currentUDID = resolvedUDID, !currentUDID.isEmpty {
                    let hasDevice = profile.deviceIDs.contains { $0.caseInsensitiveCompare(currentUDID) == .orderedSame }
                    if hasDevice {
                        NSLog("[AppleAuthService] ✅ 重新签发的描述文件已成功包含当前真机设备 UDID: %@", currentUDID)
                    } else {
                        NSLog("[AppleAuthService] ⚠️ 警告：重新签发的描述文件仍未包含当前设备 UDID: %@", currentUDID)
                    }
                }
                let freshMem = (profile.entitlements[.increasedMemoryLimit] as? Bool) == true
                    || (profile.entitlements[.increasedMemoryLimit] as? NSNumber)?.boolValue == true
                let freshExtVA = (profile.entitlements[.extendedVirtualAddressing] as? Bool) == true
                    || (profile.entitlements[.extendedVirtualAddressing] as? NSNumber)?.boolValue == true
                NSLog("[AppleAuthService] 🔍 重新签发的描述文件内存权限校验: increased-memory-limit=%@, extended-virtual-addressing=%@",
                      freshMem ? "true" : "false", freshExtVA ? "true" : "false")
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
                    retryOnExpired: false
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
    }

    /// 从苹果开发者平台直接拉取当前账号在当前 Team 下注册的所有 App ID 列表及真实剩余创建额度
    public func fetchRegisteredAppIDs(anisetteServerURL: String, retryOnExpired: Bool = true) async throws -> [RegisteredAppID] {
        return try await fetchRegisteredAppIDsWithQuota(anisetteServerURL: anisetteServerURL, retryOnExpired: retryOnExpired).appIDs
    }

    public func fetchRegisteredAppIDsWithQuota(anisetteServerURL: String, retryOnExpired: Bool = true) async throws -> RegisteredAppIDsQuotaResult {
        let (token, validDSID, appleID) = try await ensureValidSessionAndCredentials(anisetteServerURL: anisetteServerURL)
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
            
            guard let team = teams.first else {
                throw AuthError.noActiveTeams
            }
            
            let realTeamID = team.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if !realTeamID.isEmpty {
                SecureStore.set(realTeamID, for: "gnoix_apple_team_id")
                SecureStore.removeValue(for: "wftv_apple_team_id")
                UserDefaults.standard.set(realTeamID, forKey: "gnoix_apple_team_id")
                Task { @MainActor in
                    AutoSignManager.shared.certInfo.teamID = realTeamID
                }
            }
            
            let altAppIDs: [ALTAppID] = try await withCheckedThrowingContinuation { continuation in
                ALTAppleAPI.shared.fetchAppIDs(for: team, session: session) { appIDs, error in
                    if let error = error {
                        continuation.resume(throwing: AuthError.apiError("获取 App ID 列表失败: \(error.localizedDescription)"))
                    } else {
                        continuation.resume(returning: appIDs ?? [])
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
            let availQty = ALTAppleAPI.shared.lastAvailableAppIDQuantity?.intValue
            let maxQty = ALTAppleAPI.shared.lastMaxAppIDQuantity?.intValue
            NSLog("[AppleAuthService] 成功从苹果开发者平台获取 %d 个已注册 App ID (availableQuantity=%@, maxQuantity=%@)",
                  list.count, availQty.map(String.init) ?? "nil", maxQty.map(String.init) ?? "nil")
            return RegisteredAppIDsQuotaResult(appIDs: list, availableQuantity: availQty, maxQuantity: maxQty)
        } catch {
            if retryOnExpired && isSessionExpiredError(error) {
                NSLog("[AppleAuthService] ⚠️ App ID 查询提示过期 (1100)，尝试长效票据免密刷新后重试...")
                try await recoverExpiredSession(anisetteServerURL: anisetteServerURL)
                return try await fetchRegisteredAppIDsWithQuota(anisetteServerURL: anisetteServerURL, retryOnExpired: false)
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
        guard let team = teams.first else {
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
        guard let team = teams.first else { throw AuthError.noActiveTeams }

        let certs: [ALTCertificate] = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchCertificates(for: team, session: session) { certs, error in
                if let error = error {
                    continuation.resume(throwing: AuthError.apiError("获取证书列表失败: \(error.localizedDescription)"))
                } else {
                    continuation.resume(returning: certs ?? [])
                }
            }
        }
        guard let target = certs.first(where: {
            $0.serialNumber.caseInsensitiveCompare(serialNumber) == .orderedSame ||
            ($0.identifier ?? "").caseInsensitiveCompare(serialNumber) == .orderedSame
        }) else {
            throw AuthError.apiError("未在云端找到序列号为 \(serialNumber) 的证书")
        }

        return try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.revoke(target, for: team, session: session) { success, err in
                if success {
                    continuation.resume(returning: true)
                } else {
                    continuation.resume(throwing: AuthError.apiError(err?.localizedDescription ?? "撤销证书失败"))
                }
            }
        }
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
        
        guard let team = teams.first else {
            throw AuthError.noActiveTeams
        }
        
        let realTeamID = team.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if !realTeamID.isEmpty {
            SecureStore.set(realTeamID, for: "gnoix_apple_team_id")
            SecureStore.removeValue(for: "wftv_apple_team_id")
            UserDefaults.standard.set(realTeamID, forKey: "gnoix_apple_team_id")
            Task { @MainActor in
                AutoSignManager.shared.certInfo.teamID = realTeamID
            }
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
        
        guard let team = teams.first else {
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
                serialNumber: cert.serialNumber,
                status: rawStatus,
                expirationDate: expDate,
                sha1: sha1Hex,
                isRevoked: isRev
            ))
        }
        return list
    }
    
    // MARK: - 生成并导出免 JIT 专用 PKCS#12 开发证书与私钥 (解决自建 HTTP Anisette 无法走 Rust WebSocket 导致的问题)
    
    public func fetchOrCreateDevelopmentCertificateP12(
        password: String = "123456",
        anisetteServerURL: String,
        forceRefresh: Bool = false,
        retryOnExpired: Bool = true
    ) async throws -> (p12Data: Data, password: String, p12URL: URL) {
        // 1. 若本地沙盒已持久化有合规的免 JIT 证书，且未要求强制刷新，优先检查是否匹配宿主再复用
        if !forceRefresh,
           let cached = UserDefaults.standard.data(forKey: "LCCertificateData"),
           cached.count >= 500 && cached.first == 0x30 {
            let (hostTeamId, _, _) = GnoixContainerManager.getHostProvisioningProfileInfo()
            let (cachedTeamId, _, _) = GnoixContainerManager.getP12CertificateInfo(p12Data: cached, password: UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? password)
            
            let isTeamMatch = (hostTeamId != nil && cachedTeamId != nil && !hostTeamId!.isEmpty && !cachedTeamId!.isEmpty && hostTeamId == cachedTeamId)
            
            if isTeamMatch {
                let cachedPass = UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? password
                let tempDir = FileManager.default.temporaryDirectory
                let p12URL = tempDir.appendingPathComponent("ALTCertificate.p12")
                try? cached.write(to: p12URL, options: .atomic)
                NSLog("[AppleAuthService] 💡 检测到本地已缓存有效免 JIT 证书 (证书 Team ID: %@, 宿主 Team ID: %@)，秒级复用 (大小: %d 字节)", cachedTeamId ?? "未知", hostTeamId ?? "未知", cached.count)
                return (p12Data: cached, password: cachedPass, p12URL: p12URL)
            } else {
                NSLog("[AppleAuthService] ⚠️ 缓存的免 JIT 证书 Team ID (%@) 与当前宿主 (%@) 不匹配，自动作废旧缓存...", cachedTeamId ?? "未知", hostTeamId ?? "未知")
                UserDefaults.standard.removeObject(forKey: "LCCertificateData")
                UserDefaults.standard.removeObject(forKey: "LCCertificatePassword")
                UserDefaults.standard.synchronize()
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
            
            guard let team = teams.first else {
                throw AuthError.noActiveTeams
            }
            
            let realTeamID = team.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if !realTeamID.isEmpty {
                SecureStore.set(realTeamID, for: "gnoix_apple_team_id")
                SecureStore.removeValue(for: "wftv_apple_team_id")
                UserDefaults.standard.set(realTeamID, forKey: "gnoix_apple_team_id")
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
                NSLog("[AppleAuthService] 证书生成初次调用返回错误: code=%d, domain=%@, desc=%@", nsErr.code, nsErr.domain, error.localizedDescription)
                if nsErr.code == 3250 || nsErr.code == 7460 || desc.contains("3250") || desc.contains("7460") || desc.contains("maximum") || desc.contains("certificate") || desc.contains("current") || desc.contains("pending") {
                    NSLog("[AppleAuthService] ⚠️ 触发证书配额限制 (%@)，严禁静默撤销正在使用的云端证书", error.localizedDescription)
                    throw AuthError.apiError("Apple ID 云端已存在活跃的开发证书 (7460)。为避免当前已安装应用签名失效，系统不会自动吊销证书。请在【自动签名】页面点击【撤销云端开发证书】，或直接使用本地已有证书。")
                } else {
                    throw error
                }
            }
            
            guard let validCert = createdCert else {
                throw AuthError.apiError("生成开发证书返回空对象")
            }
            
            NSLog("[AppleAuthService] 正在为新证书 (%@) 打包 PKCS#12，证书数据大小: %d 字节...", validCert.identifier ?? "未知ID", validCert.data?.count ?? 0)
            
            guard let p12Data = validCert.encryptedP12Data(withPassword: password),
                  p12Data.count >= 500 && p12Data.first == 0x30 else {
                throw AuthError.apiError("打包 PKCS#12 证书失败或数据损坏 (证书大小: \(validCert.data?.count ?? 0) 字节)")
            }
            
            let tempDir = FileManager.default.temporaryDirectory
            let p12URL = tempDir.appendingPathComponent("ALTCertificate.p12")
            try p12Data.write(to: p12URL, options: .atomic)
            
            // 同步写入持久化存储供沙盒容器随时使用
            UserDefaults.standard.set(p12Data, forKey: "LCCertificateData")
            UserDefaults.standard.set(password, forKey: "LCCertificatePassword")
            if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let passTxtURL = docs.appendingPathComponent("pass.txt")
                try? password.data(using: .utf8)?.write(to: passTxtURL)
            }
            UserDefaults.standard.synchronize()
            
            NSLog("[AppleAuthService] 🎉 成功通过官方 REST 通道生成并持久化免 JIT 证书 (大小: %d 字节)", p12Data.count)
            return (p12Data: p12Data, password: password, p12URL: p12URL)
        } catch {
            if retryOnExpired && isSessionExpiredError(error) {
                NSLog("[AppleAuthService] ⚠️ 证书生成会话提示过期 (1100)，尝试长效票据免密刷新后重试...")
                try await recoverExpiredSession(anisetteServerURL: anisetteServerURL)
                return try await fetchOrCreateDevelopmentCertificateP12(
                    password: password,
                    anisetteServerURL: anisetteServerURL,
                    retryOnExpired: false
                )
            }
            throw error
        }
    }
}


