import Foundation
import GnoixPluginKit
import UIKit
import ZIPFoundation
import CryptoKit

/// 基于 SideInstaller 核心的端内真实代码签名与开发者会话管理服务
/// 集成官方 GrandSlam SRP 握手、设备 UDID 登记、开发者证书获取、
/// 以及完整的 apple_codesign Mach-O 二进制代码签名与 CodeResources 生成能力。
public final class SideSignerService {
    public static let shared = SideSignerService()
    
    public enum SignerError: LocalizedError {
        case authFailed(String)
        case signingFailed(String)
        case noCredentials
        case cancelled
        
        public var errorDescription: String? {
            switch self {
            case .authFailed(let msg): return "Apple ID 认证失败: \(msg)"
            case .signingFailed(let msg): return "代码签名失败: \(msg)"
            case .noCredentials: return "请先填写 Apple ID 账号与密码"
            case .cancelled: return "用户取消了验证码输入"
            }
        }
    }
    
    // 2FA 交互等待上下文
    private final class TwoFactorWaiter {
        var code: String? = nil
        var isCancelled: Bool = false
        let semaphore = DispatchSemaphore(value: 0)
    }
    
    private var currentWaiter: TwoFactorWaiter? = nil
    private let waiterLock = NSLock()
    
    public var isWaitingForTwoFactor: Bool {
        waiterLock.lock()
        defer { waiterLock.unlock() }
        return currentWaiter != nil
    }
    
    public var storageDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = appSupport.appendingPathComponent("SideInstallerStorage", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    
    private var hasInitializedRustLog: Bool = false
    private let rustLogInitLock = NSLock()

    private init() {
        // 绝不在 init() 中触发 SideFFI / dlopen(SideInstallerFFI.framework)，
        // 避免启动期或轻量凭据查询时映射 Rust 动态库引发主线程阻塞或锁重入。
    }

    private func ensureRustLogInitialized() {
        rustLogInitLock.lock()
        defer { rustLogInitLock.unlock() }
        guard !hasInitializedRustLog else { return }
        hasInitializedRustLog = true
        if let logInit = SideFFI.logInit {
            let logRes = logInit({ _, msg in
                guard let msg = msg else { return }
                let logStr = String(cString: msg)
                // 屏蔽高频的 DEBUG/TRACE 探测心跳日志 (如 keep-alive, TCP 轮询, HTTP debug 等)
                if logStr.contains("DEBUG") || logStr.contains("TRACE") {
                    return
                }
                NSLog("[SideRust] %@", logStr)
            }, nil)
            NSLog("[SideSignerService] ✅ Rust 日志按需注册完成，结果: %d", logRes)
        }
    }
    
    /// 账号开发者会话健康度快照（展示登录 Token 剩余有效期与签名私钥共享状态）
    public struct SessionHealth {
        public let label: String
        public let isHealthy: Bool
        public let hasSharedPrivateKey: Bool
    }
    
    /// 读取本地 developer_session.json 与签名私钥状态，计算会话健康度
    public func sessionHealth(appleID: String = "") -> SessionHealth {
        let fm = FileManager.default
        let hasKey: Bool = {
            if let enumerator = fm.enumerator(at: storageDirectory, includingPropertiesForKeys: nil) {
                for case let url as URL in enumerator {
                    let name = url.lastPathComponent.lowercased()
                    if name.hasSuffix(".pem") || name.contains("private_key") || name.contains("key.p12") {
                        return true
                    }
                }
            }
            return false
        }()
        
        guard let sessionFile = getSessionFileURL(appleID: appleID),
              let data = try? Data(contentsOf: sessionFile),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return SessionHealth(
                label: "会话已绑定（无本地过期时间记录）",
                isHealthy: true,
                hasSharedPrivateKey: hasKey
            )
        }
        
        let now = Date().timeIntervalSince1970
        var expirySeconds: TimeInterval? = nil
        if let expNum = json["expiry"] as? NSNumber {
            let raw = expNum.doubleValue
            expirySeconds = raw > 1_000_000_000_000 ? raw / 1000.0 : raw
        } else if let savedAt = (json["saved_at"] as? NSNumber)?.doubleValue,
                  let duration = (json["duration"] as? NSNumber)?.doubleValue {
            expirySeconds = savedAt + duration
        }
        
        if let exp = expirySeconds {
            let remaining = exp - now
            if remaining <= 0 {
                return SessionHealth(
                    label: "登录会话已过期，建议重新登录",
                    isHealthy: false,
                    hasSharedPrivateKey: hasKey
                )
            }
            let days = Int(remaining / 86400)
            if days <= 7 {
                return SessionHealth(
                    label: "会话即将过期（剩 \(max(1, days)) 天）",
                    isHealthy: false,
                    hasSharedPrivateKey: hasKey
                )
            }
            return SessionHealth(
                label: "会话健康 · 免密有效约 \(days) 天",
                isHealthy: true,
                hasSharedPrivateKey: hasKey
            )
        }
        
        return SessionHealth(
            label: "会话有效 · 免密就绪",
            isHealthy: true,
            hasSharedPrivateKey: hasKey
        )
    }
    
    /// 检查本地是否已存在保存的开发者会话
    public func hasSavedSession(appleID: String = "") -> Bool {
        if getSessionFileURL(appleID: appleID) != nil {
            syncSessionToSecureStore(appleID: appleID)
            return true
        }
        return false
    }
    
    /// 从持久化的开发者会话或 SecureStore 中获取当前登录的 Apple ID
    public func getSavedAppleID() -> String? {
        if let aid = SecureStore.value(for: "gnoix_apple_id"), !aid.isEmpty {
            return aid
        }
        if let sessionFile = getSessionFileURL(appleID: "") {
            if let data = try? Data(contentsOf: sessionFile),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let aid = json["apple_id"] as? String, !aid.isEmpty {
                return aid
            }
        }
        return SecureStore.value(for: "wftv_apple_id")
    }
    
    /// 获取当前存储的 developer_session.json 真实物理路径
    public func getSessionFileURL(appleID: String = "") -> URL? {
        let fm = FileManager.default
        let rootSession = storageDirectory.appendingPathComponent("developer_session.json")
        if fm.fileExists(atPath: rootSession.path) {
            return rootSession
        }
        
        let cleanID = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanID.isEmpty {
            let hash = SHA256.hash(data: Data(cleanID.utf8))
            let hex = hash.map { String(format: "%02x", $0) }.joined()
            let targetSessionFile = storageDirectory.appendingPathComponent(hex).appendingPathComponent("developer_session.json")
            if fm.fileExists(atPath: targetSessionFile.path) {
                return targetSessionFile
            }
        }
        
        if let subdirs = try? fm.contentsOfDirectory(atPath: storageDirectory.path) {
            for sub in subdirs {
                let subPath = storageDirectory.appendingPathComponent(sub)
                let sessionInSub = subPath.appendingPathComponent("developer_session.json")
                if fm.fileExists(atPath: sessionInSub.path) {
                    return sessionInSub
                }
            }
        }
        return nil
    }
    
    /// 将 SideInstaller 持久化的开发者会话凭证同步至 AppleAuthService / SecureStore
    public func syncSessionToSecureStore(appleID: String) {
        guard let sessionFile = getSessionFileURL(appleID: appleID) else { return }
        guard let data = try? Data(contentsOf: sessionFile),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }
        
        if let token = json["token"] as? String, !token.isEmpty {
            let old = SecureStore.value(for: "gnoix_apple_session_token") ?? SecureStore.value(for: "wftv_apple_session_token")
            if old != token {
                SecureStore.set(token, for: "gnoix_apple_session_token")
                SecureStore.removeValue(for: "wftv_apple_session_token")
            }
            // 第 2 批 hotd0g：session token 不再写 UD 明文（Keychain 单轨）
        }
        
        // 多字段容错提取 DSID (支持 adsid, dsid, ds_id, prs_id, personId 等多种可能命名)
        let adsidStr: String? = {
            let candidateKeys = ["adsid", "dsid", "ds_id", "prs_id", "prsId", "personId", "person_id", "account_id"]
            for key in candidateKeys {
                if let str = json[key] as? String, !str.isEmpty { return str }
                if let num = json[key] as? NSNumber { return num.stringValue }
            }
            return nil
        }()
        
        if let adsid = adsidStr, !adsid.isEmpty {
            let old = SecureStore.value(for: "gnoix_apple_dsid") ?? SecureStore.value(for: "wftv_apple_dsid")
            if old != adsid {
                SecureStore.set(adsid, for: "gnoix_apple_dsid")
                SecureStore.removeValue(for: "wftv_apple_dsid")
            }
            NSLog("[SideSignerService] 🔄 成功将开发者 DSID (%@) 同步至 SecureStore（Keychain 单轨）", adsid)
        }
        
        if let aid = json["apple_id"] as? String, !aid.isEmpty {
            SecureStore.set(aid, for: "gnoix_apple_id")
            SecureStore.removeValue(for: "wftv_apple_id")
            UserDefaults.standard.set(aid, forKey: "gnoix_apple_id")
            Task { @MainActor in
                if AutoSignManager.shared.config.appleID.isEmpty {
                    AutoSignManager.shared.config.appleID = aid
                    AutoSignManager.shared.saveConfig()
                }
            }
        } else if !appleID.isEmpty {
            SecureStore.set(appleID, for: "gnoix_apple_id")
            SecureStore.removeValue(for: "wftv_apple_id")
            UserDefaults.standard.set(appleID, forKey: "gnoix_apple_id")
        }
    }
    
    /// 保存并持久化开发者会话，供 Rust 签名器以及后台自动续签使用 (严格对齐 SideInstaller SavedSession 6 元素模型)
    public func saveDeveloperSession(token: String, dsid: String, appleID: String) {
        let cleanID = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let rootSession = storageDirectory.appendingPathComponent("developer_session.json")
        let now = Int(Date().timeIntervalSince1970)
        let oneYearSeconds = 365 * 86400
        let expiryMs = Int64(now + oneYearSeconds) * 1000
        
        let dict: [String: Any] = [
            "apple_id": cleanID,
            "adsid": dsid,
            "token": token,
            "duration": oneYearSeconds,
            "expiry": expiryMs,
            "saved_at": now
        ]
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted]) {
            try? data.write(to: rootSession)
            if !cleanID.isEmpty {
                let lowerID = cleanID.lowercased()
                let hash = SHA256.hash(data: Data(lowerID.utf8))
                let hex = hash.map { String(format: "%02x", $0) }.joined()
                let targetDir = storageDirectory.appendingPathComponent(hex)
                try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                let targetSession = targetDir.appendingPathComponent("developer_session.json")
                try? data.write(to: targetSession)
            }
            // 第 0/2 批 hotd0g：不再自动同步 SibootRescue，也不再向 UD 双写 session token / DSID 明文
            UserDefaults.standard.removeObject(forKey: "gnoix_apple_session_token")
            UserDefaults.standard.removeObject(forKey: "gnoix_apple_dsid")
            UserDefaults.standard.set(cleanID, forKey: "gnoix_apple_id")
        }
        syncSessionToSecureStore(appleID: cleanID)
    }
    
    /// 响应用户在界面提交的 2FA 验证码
    public func provideTwoFactorCode(_ code: String) {
        waiterLock.lock()
        defer { waiterLock.unlock() }
        guard let waiter = currentWaiter else { return }
        waiter.code = code
        waiter.semaphore.signal()
    }
    
    /// 用户在界面取消 2FA 输入
    public func cancelTwoFactor() {
        waiterLock.lock()
        defer { waiterLock.unlock() }
        guard let waiter = currentWaiter else { return }
        waiter.isCancelled = true
        waiter.semaphore.signal()
    }
    
    /// 执行 Apple ID 登录认证并建立持久化开发者签名会话
    public func login(appleID: String, password: String, anisetteURL: String) async throws {
        guard SideFFI.isSideInstallerFFIAvailable else {
            throw SignerError.authFailed("当前系统版本 (iOS < 18) 已自动切换为原生 Swift 签名引擎，不支持调用 Rust 备用通道")
        }
        let cleanAppleID = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanAppleID.isEmpty else { throw SignerError.noCredentials }
        guard !password.isEmpty else { throw SignerError.noCredentials }
        
        let cleanAnisette = anisetteURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let machineName = "Gnoix"
        let storagePath = storageDirectory.path
        
        print("\n==================== 🚀 [Gnoix 登录认证开始] ====================")
        print("👤 [Apple ID]: \(cleanAppleID)")
        print("🌐 [Anisette URL]: \(cleanAnisette)")
        print("📁 [Storage Path]: \(storagePath)")
        
        // 1. 前置健康度预检：直接检测 Anisette 服务器是否存活以及是否返回 200
        if let url = URL(string: cleanAnisette) {
            print("🔍 [Anisette 探测] 正在连接服务器: \(url)...")
            do {
                var req = URLRequest(url: url)
                req.timeoutInterval = 8.0
                let (data, response) = try await URLSession.shared.data(for: req)
                if let http = response as? HTTPURLResponse {
                    print("📡 [Anisette 响应] HTTP 状态码: \(http.statusCode), 返回大小: \(data.count) 字节")
                    if http.statusCode != 200 {
                        let bodyStr = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        print("❌ [Anisette 错误] 服务器返回异常 HTTP \(http.statusCode): \(bodyStr)")
                        let preview = bodyStr.isEmpty ? "" : " (\(bodyStr.prefix(80)))"
                        throw SignerError.authFailed("Anisette 服务器异常 (HTTP \(http.statusCode))\(preview)\n请在【服务器设置】中切换为 SideStore 官方或备用可用节点。")
                    } else if let jsonStr = String(data: data, encoding: .utf8) {
                        print("✅ [Anisette 正常] 设备指纹数据片段: \(jsonStr.prefix(150))...")
                    }
                }
            } catch let err as SignerError {
                throw err
            } catch {
                print("❌ [Anisette 异常] 连通失败: \(error)")
                throw SignerError.authFailed("无法连通 Anisette 服务器 (\(cleanAnisette))\n原因: \(error.localizedDescription)\n请更换其他服务器节点。")
            }
        }
        
        try await Task.detached {
            self.ensureRustLogInitialized()
            print("🧹 [会话清理] 正在清理旧残留会话...")
            // 在进行全新的主动登录之前，先清理旧的残留会话，防止脏状态干扰
            _ = cleanAppleID.withCString { cAppleID in
                storagePath.withCString { sDir in
                    SideFFI.forgetAppleSession(sDir, cAppleID)
                }
            }
            
            // 保留有效的本地 anisette_state，避免自建简易服务器缺少 WebSocket /provision 端点时握手失败 (HTTP 200 错误)
            let anisetteStateFile = self.storageDirectory.appendingPathComponent("anisette_state")
            if FileManager.default.fileExists(atPath: anisetteStateFile.path),
               let attr = try? FileManager.default.attributesOfItem(atPath: anisetteStateFile.path),
               (attr[.size] as? Int64 ?? 0) == 0 {
                try? FileManager.default.removeItem(at: anisetteStateFile)
                print("🧹 [缓存清理] 已删除长度为 0 的异常 anisette_state 缓存文件")
            }
            
            let waiter = TwoFactorWaiter()
            self.waiterLock.withLock { self.currentWaiter = waiter }

            defer {
                self.waiterLock.withLock { self.currentWaiter = nil }
            }
            
            var outSession: OpaquePointer? = nil
            var outSummary: UnsafeMutablePointer<CChar>? = nil
            var outError: UnsafeMutablePointer<CChar>? = nil
            
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            
            print("🔐 [GrandSlam 握手] 正在调用 Rust 底层 SideFFI.appleSignin 发起苹果身份认证...")
            let res = SideFFI.appleSignin(
                cleanAppleID,
                password,
                cleanAnisette,
                machineName,
                storagePath,
                1, // remember_session = 1
                { ctx, reqJson, outBuf, bufLen in
                    guard let ctx = ctx, let outBuf = outBuf else { return 0 }
                    let service = Unmanaged<SideSignerService>.fromOpaque(ctx).takeUnretainedValue()
                    let reqStr = reqJson.flatMap { String(cString: $0) } ?? ""
                    return service.handleTwoFactorCallback(requestJSON: reqStr, outBuf: outBuf, bufLen: bufLen)
                },
                selfPtr,
                &outSession,
                &outSummary,
                &outError
            )
            
            print("🏁 [GrandSlam 握手结束] SideFFI.appleSignin 返回代码: \(res)")
            
            if res != 0 {
                let errText = outError.flatMap { String(cString: $0) } ?? "认证返回错误码: \(res)"
                print("\n❌❌❌ [认证失败 - 苹果底层报错] ❌❌❌")
                print("🚨 状态代码: \(res)")
                print("🚨 详细错误信息:\n\(errText)")
                print("========================================================\n")
                if let outError { SideFFI.stringFree(outError) }
                if let outSummary { SideFFI.stringFree(outSummary) }
                if let outSession { SideFFI.signSessionFree(outSession) }
                throw SignerError.authFailed(errText)
            }
            
            if let outSummary {
                let summaryStr = String(cString: outSummary)
                print("\n🎉🎉🎉 [认证成功 - 开发者会话已建立] 🎉🎉🎉")
                print("📄 开发者信息摘要:\n\(summaryStr)")
                print("========================================================\n")
                SideFFI.stringFree(outSummary)
            }
            if let outSession {
                SideFFI.signSessionFree(outSession)
            }
            
            self.syncSessionToSecureStore(appleID: cleanAppleID)
        }.value
    }
    
    /// 退出登录并清除本地存储的开发者会话
    public func logout(appleID: String) {
        if SideFFI.isSideInstallerFFIAvailable {
            ensureRustLogInitialized()
            let cleanID = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = cleanID.withCString { cAppleID in
                storageDirectory.path.withCString { sDir in
                    SideFFI.forgetAppleSession(sDir, cAppleID)
                }
            }
        }
        
        let fm = FileManager.default
        let rootSession = storageDirectory.appendingPathComponent("developer_session.json")
        try? fm.removeItem(at: rootSession)
        
        if let subdirs = try? fm.contentsOfDirectory(atPath: storageDirectory.path) {
            for sub in subdirs {
                let subPath = storageDirectory.appendingPathComponent(sub)
                let sessionInSub = subPath.appendingPathComponent("developer_session.json")
                if fm.fileExists(atPath: sessionInSub.path) {
                    try? fm.removeItem(at: sessionInSub)
                }
            }
        }
        
        SecureStore.removeValue(for: "gnoix_apple_id")
        SecureStore.removeValue(for: "gnoix_apple_password")
        SecureStore.removeValue(for: "gnoix_apple_session_token")
        SecureStore.removeValue(for: "gnoix_apple_dsid")
        SecureStore.removeValue(for: "wftv_apple_id")
        SecureStore.removeValue(for: "wftv_apple_password")
        SecureStore.removeValue(for: "wftv_apple_session_token")
        SecureStore.removeValue(for: "wftv_apple_dsid")
    }
    
    /// 核心：使用 Apple ID 凭证与 apple_codesign 执行 IPA 真正 Mach-O 二进制代码签名
    public func signIPA(
        ipaURL: URL,
        pairingFile: PairingFile?,
        appName: String,
        keepExtensions: Bool = false,
        allowedExtensionNames: Set<String>? = nil,
        displayNameOverride: String? = nil
    ) async throws -> (signedAppURL: URL, signedIPAURL: URL) {
        guard SideFFI.isSideInstallerFFIAvailable else {
            throw SignerError.signingFailed("当前系统版本 (iOS < 18) 已自动使用原生 AppleAuthService + ZSign 签名通道")
        }
        var appleID = await MainActor.run { AutoSignManager.shared.config.appleID.trimmingCharacters(in: .whitespacesAndNewlines) }
        if appleID.isEmpty {
            appleID = getSavedAppleID() ?? ""
        }
        let password = (await MainActor.run { SecureStore.value(for: "gnoix_apple_password") ?? SecureStore.value(for: "wftv_apple_password") ?? AutoSignManager.shared.applePassword })
        let anisetteURL = await MainActor.run { AutoSignManager.shared.config.anisetteServerURL }
        
        guard !appleID.isEmpty else {
            throw SignerError.noCredentials
        }
        
        let cleanAnisette = anisetteURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let machineName = "Gnoix"
        let storagePath = storageDirectory.path
        let udid = pairingFile?.udid ?? ""
        
        // 准备配对文件供签名内部绑定（第 0 批 hotd0g：用后即删，离开作用域 defer 清理）
        var pairingFilePath: String = ""
        var tempPairingURL: URL? = nil
        if let pf = pairingFile, let raw = pf.rawData {
            let tempPfURL = FileManager.default.temporaryDirectory.appendingPathComponent("signing_pairing_\(UUID().uuidString).plist")
            try? raw.write(to: tempPfURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            tempPairingURL = tempPfURL
            pairingFilePath = tempPfURL.path
        }
        defer {
            if let url = tempPairingURL {
                try? FileManager.default.removeItem(at: url)
            }
        }
        
        // 1. 预处理与净化待签 IPA：按 SideStore 官方标准规避 9401 冲突并优先复用已有配额 (<BundleID>.<TeamID>)
        NSLog("[SideSigner] 正在对 IPA 进行预处理与防冲突 Bundle ID 规范化: %@", ipaURL.lastPathComponent)
        let currentTeamID = await MainActor.run { AutoSignManager.shared.currentEffectiveTeamID ?? AutoSignManager.shared.certInfo.teamID }
        let existingIDs = await MainActor.run { AutoSignManager.shared.registeredAppIDs.map { $0.bundleIdentifier } }
        let (sanitizedIPAURL, cleanBundleID, actualAppName) = try IPAParserService.shared.prepareIPAForSigning(
            ipaURL: ipaURL,
            teamID: currentTeamID,
            existingAppIDs: existingIDs,
            keepExtensions: keepExtensions,
            allowedExtensionNames: allowedExtensionNames,
            displayNameOverride: displayNameOverride
        )
        NSLog("[SideSigner] 预处理完成，规范化基础根 Bundle ID 为: %@ (供 isideload 自动追加单一 .%@)", cleanBundleID, currentTeamID)
        
        return try await Task.detached {
            self.ensureRustLogInitialized()
            defer {
                try? FileManager.default.removeItem(at: sanitizedIPAURL)
            }
            
            let waiter = TwoFactorWaiter()
            self.waiterLock.withLock { self.currentWaiter = waiter }

            defer {
                self.waiterLock.withLock { self.currentWaiter = nil }
            }
            
            NSLog("[SideSigner] 正在建立开发者会话 (Apple ID: %@)...", appleID)
            var session: OpaquePointer? = nil
            var outSummary: UnsafeMutablePointer<CChar>? = nil
            var outError: UnsafeMutablePointer<CChar>? = nil
            
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            
            let signinRes = SideFFI.appleSignin(
                appleID,
                password,
                cleanAnisette,
                machineName,
                storagePath,
                1, // remember_session
                { ctx, reqJson, outBuf, bufLen in
                    guard let ctx = ctx, let outBuf = outBuf else { return 0 }
                    let service = Unmanaged<SideSignerService>.fromOpaque(ctx).takeUnretainedValue()
                    let reqStr = reqJson.flatMap { String(cString: $0) } ?? ""
                    return service.handleTwoFactorCallback(requestJSON: reqStr, outBuf: outBuf, bufLen: bufLen)
                },
                selfPtr,
                &session,
                &outSummary,
                &outError
            )
            
            if signinRes != 0 || session == nil {
                let errText = outError.flatMap { String(cString: $0) } ?? "登录认证失败 (代码: \(signinRes))"
                if let outError { SideFFI.stringFree(outError) }
                if let outSummary { SideFFI.stringFree(outSummary) }
                throw SignerError.authFailed(errText)
            }
            if let outSummary { SideFFI.stringFree(outSummary) }
            if let outError { SideFFI.stringFree(outError) }
            
            guard let validSession = session else {
                throw SignerError.authFailed("开发者会话指针为空")
            }
            defer {
                SideFFI.signSessionFree(validSession)
            }
            
            NSLog("[SideSigner] 开发者会话就绪，启动 apple_codesign 执行 IPA 真实代码签名...")
            NSLog("[SideSigner] 待签文件: %@, 设备 UDID: %@", sanitizedIPAURL.path, udid)
            
            var outSignedPath: UnsafeMutablePointer<CChar>? = nil
            var outSignErr: UnsafeMutablePointer<CChar>? = nil
            
            let signRes = SideFFI.signIpa(
                validSession,
                sanitizedIPAURL.path,
                udid.isEmpty ? nil : udid,
                "iPhone",
                pairingFilePath.isEmpty ? nil : pairingFilePath,
                &outSignedPath,
                &outSignErr
            )
            
            if signRes != 0 || outSignedPath == nil {
                let errText = outSignErr.flatMap { String(cString: $0) } ?? "代码签名失败 (代码: \(signRes))"
                if let outSignErr { SideFFI.stringFree(outSignErr) }
                if let outSignedPath { SideFFI.stringFree(outSignedPath) }
                NSLog("[SideSigner] ❌ 签名失败: %@", errText)
                throw SignerError.signingFailed(errText)
            }
            if let outSignErr { SideFFI.stringFree(outSignErr) }
            
            guard let signedPathPtr = outSignedPath else {
                throw SignerError.signingFailed("未返回签名后的应用目录")
            }
            let signedAppPath = String(cString: signedPathPtr)
            SideFFI.stringFree(signedPathPtr)
            
            let signedAppURL = URL(fileURLWithPath: signedAppPath)
            NSLog("[SideSigner] 🎉 apple_codesign 签名成功完成！输出 App 路径: %@", signedAppPath)
            
            // 将签名后的 App 打包为可在沙盒管理的 .ipa 文件
            let signedIPAURL = try self.repackageAppToIPA(appURL: signedAppURL, appName: actualAppName)
            NSLog("[SideSigner] 签名包已打包存盘: %@", signedIPAURL.path)
            
            return (signedAppURL, signedIPAURL)
        }.value
    }
    
    // MARK: - 内部辅助
    
    private func handleTwoFactorCallback(requestJSON: String, outBuf: UnsafeMutablePointer<CChar>, bufLen: Int) -> Int32 {
        print("\n📱 ==================== [Apple 2FA 双重认证请求] ====================")
        NSLog("[SideSigner] 收到 Apple 2FA 双重认证请求（已隐藏敏感内容）")
        
        Task { @MainActor in
            AutoSignManager.shared.showingTwoFactorInput = true
            AutoSignManager.shared.statusMessage = "Apple ID 已向您的设备发送 6 位验证码，请输入以完成授权"
        }
        
        guard let waiter = currentWaiter else {
            print("⚠️ 无等待中的 2FA 监听器，取消验证")
            return 0
        }
        waiter.semaphore.wait()
        
        if waiter.isCancelled || waiter.code == nil {
            print("🛑 用户在界面取消了 2FA 输入")
            NSLog("[SideSigner] 2FA 输入已取消")
            return 0
        }
        
        let code = waiter.code!.trimmingCharacters(in: .whitespacesAndNewlines)
        NSLog("[SideSigner] 正在向 Apple 提交 6 位双重认证验证码")
        // 直接在字节数组里构造应答并在写回 C 缓冲区后清零，避免在 Swift 字符串中残留可读验证码。
        var answerBytes = Array("{\"action\": \"code\", \"code\": \"".utf8) + Array(code.utf8) + Array("\"}".utf8)
        answerBytes.append(0)
        let copyLen = min(answerBytes.count, bufLen)
        guard copyLen > 0 else { return 0 }
        answerBytes.withUnsafeBufferPointer { pointer in
            if let base = pointer.baseAddress {
                memcpy(outBuf, base, copyLen)
            }
        }
        outBuf[copyLen - 1] = 0
        for idx in answerBytes.indices { answerBytes[idx] = 0 }
        waiter.code = nil
        return 1
    }
    
    /// 为任意指定 Bundle ID 请求最新官方 7 天描述文件（SideStore 模式：使用轻量级 30KB 骨架直连 Apple 平台，秒级完成，零应用磁盘占用，不触发 Mach-O 重签与重装）
    public func fetchRenewedProvisioningProfile(
        bundleID: String,
        appName: String,
        pairingFile: PairingFile?
    ) async throws -> Data {
        guard SideFFI.isSideInstallerFFIAvailable else {
            throw SignerError.signingFailed("当前系统版本 (iOS < 18) 请使用原生 AppleAuthService 刷新描述文件")
        }
        var appleID = await MainActor.run { AutoSignManager.shared.config.appleID.trimmingCharacters(in: .whitespacesAndNewlines) }
        if appleID.isEmpty {
            appleID = getSavedAppleID() ?? ""
        }
        let password = (await MainActor.run { SecureStore.value(for: "gnoix_apple_password") ?? SecureStore.value(for: "wftv_apple_password") ?? AutoSignManager.shared.applePassword })
        let anisetteURL = await MainActor.run { AutoSignManager.shared.config.anisetteServerURL }
        
        guard !appleID.isEmpty else {
            throw SignerError.noCredentials
        }
        
        let cleanAnisette = anisetteURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let machineName = "Gnoix"
        let storagePath = storageDirectory.path
        let udid = pairingFile?.udid ?? ""
        
        let fileManager = FileManager.default
        let tempDir = fileManager.temporaryDirectory.appendingPathComponent("fetch_profile_\(UUID().uuidString)")
        let payloadDir = tempDir.appendingPathComponent("Payload")
        let appDir = payloadDir.appendingPathComponent("RenewApp.app")
        try fileManager.createDirectory(at: appDir, withIntermediateDirectories: true)
        
        // 1. 创建极简 Info.plist (约 1KB)
        let rawID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentTeamID = await MainActor.run { AutoSignManager.shared.currentEffectiveTeamID ?? AutoSignManager.shared.certInfo.teamID }
        
        // 关键防护：调用 stripAllTeamIDSuffixes 将末尾多余的 Team ID 全部清洗剥离干净，只保留原生基础 Bundle ID
        // 底层 isideload 会且仅会自动追加单一的 .<currentTeamID>。
        // 彻底杜绝任何历史冗余条目 (.TEAMID.TEAMID) 再次生成，并强制转为小写以符合苹果开发者 RFC 规范
        let sanitizedID = IPAParserService.stripAllTeamIDSuffixes(from: rawID, specificTeamID: currentTeamID).lowercased()
        // issue #10 同步清洗：isideload 在 Rust 内部用骨架 IPA 的名称组装 App ID 注册名，原始名含中文/特殊字符
        // 会被苹果以 InvalidAppIDName 拒绝，故写入 plist 前先按与官方链相同的规则清洗（骨架包仅用于取描述文件，改名无副作用）
        let plistAppName = AppleAuthService.sanitizedAppIDName(appName, bundleID: sanitizedID)
        let infoPlist: [String: Any] = [
            "CFBundleIdentifier": sanitizedID,
            "CFBundleExecutable": "RenewApp",
            "CFBundleName": plistAppName,
            "CFBundleDisplayName": plistAppName,
            "CFBundleVersion": "1.0",
            "CFBundleShortVersionString": "1.0",
            "CFBundlePackageType": "APPL"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: infoPlist, format: .xml, options: 0)
        try plistData.write(to: appDir.appendingPathComponent("Info.plist"))
        
        // 2. 拷贝微型 arm64 可执行骨架 (32KB 预编译二进制，秒级复制)
        let dummyExec = Bundle.main.bundleURL.appendingPathComponent("DummyExecutable")
        if fileManager.fileExists(atPath: dummyExec.path) {
            try fileManager.copyItem(at: dummyExec, to: appDir.appendingPathComponent("RenewApp"))
        } else if let mainExec = Bundle.main.executableURL, fileManager.fileExists(atPath: mainExec.path) {
            try fileManager.copyItem(at: mainExec, to: appDir.appendingPathComponent("RenewApp"))
        } else {
            try Data().write(to: appDir.appendingPathComponent("RenewApp"))
        }
        
        // 3. 压缩为极简 30KB 临时 ipa
        let dummyIPA = tempDir.appendingPathComponent("renew.ipa")
        try fileManager.zipItem(at: payloadDir, to: dummyIPA, shouldKeepParent: true)
        
        // 准备配对文件供签名通道校验
        var pairingFilePath: String = ""
        var tempPfURL: URL? = nil
        if let pf = pairingFile, let raw = pf.rawData {
            let pfURL = fileManager.temporaryDirectory.appendingPathComponent("renew_pf_\(UUID().uuidString).plist")
            try? raw.write(to: pfURL)
            tempPfURL = pfURL
            pairingFilePath = pfURL.path
        }
        
        return try await Task.detached {
            self.ensureRustLogInitialized()
            defer {
                try? fileManager.removeItem(at: tempDir)
                if let tempPfURL = tempPfURL {
                    try? fileManager.removeItem(at: tempPfURL)
                }
            }
            
            let waiter = TwoFactorWaiter()
            self.waiterLock.withLock { self.currentWaiter = waiter }

            defer {
                self.waiterLock.withLock { self.currentWaiter = nil }
            }
            
            NSLog("[SideSigner] 正在建立开发者会话 (Apple ID: %@)...", appleID)
            var session: OpaquePointer? = nil
            var outSummary: UnsafeMutablePointer<CChar>? = nil
            var outError: UnsafeMutablePointer<CChar>? = nil
            
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            
            let signinRes = SideFFI.appleSignin(
                appleID,
                password,
                cleanAnisette,
                machineName,
                storagePath,
                1, // remember_session = 1，直接复用持久化登录会话
                { ctx, reqJson, outBuf, bufLen in
                    guard let ctx = ctx, let outBuf = outBuf else { return 0 }
                    let service = Unmanaged<SideSignerService>.fromOpaque(ctx).takeUnretainedValue()
                    let reqStr = reqJson.flatMap { String(cString: $0) } ?? ""
                    return service.handleTwoFactorCallback(requestJSON: reqStr, outBuf: outBuf, bufLen: bufLen)
                },
                selfPtr,
                &session,
                &outSummary,
                &outError
            )
            
            if signinRes != 0 || session == nil {
                let errText = outError.flatMap { String(cString: $0) } ?? "建立开发者会话失败 (代码: \(signinRes))"
                if let outError { SideFFI.stringFree(outError) }
                if let outSummary { SideFFI.stringFree(outSummary) }
                throw SignerError.authFailed(errText)
            }
            if let outSummary { SideFFI.stringFree(outSummary) }
            if let outError { SideFFI.stringFree(outError) }
            
            guard let validSession = session else {
                throw SignerError.authFailed("开发者会话指针为空")
            }
            defer {
                SideFFI.signSessionFree(validSession)
            }
            
            NSLog("[SideSigner] 正在向 Apple 开发者平台请求《%@》最新 7 天描述文件 (Bundle ID: %@)...", appName, bundleID)
            
            var outSignedPath: UnsafeMutablePointer<CChar>? = nil
            var outSignErr: UnsafeMutablePointer<CChar>? = nil
            
            let signRes = SideFFI.signIpa(
                validSession,
                dummyIPA.path,
                udid.isEmpty ? nil : udid,
                "iPhone",
                pairingFilePath.isEmpty ? nil : pairingFilePath,
                &outSignedPath,
                &outSignErr
            )
            
            if signRes != 0 || outSignedPath == nil {
                let errText = outSignErr.flatMap { String(cString: $0) } ?? "向苹果请求描述文件失败 (代码: \(signRes))"
                if let outSignErr { SideFFI.stringFree(outSignErr) }
                if let outSignedPath { SideFFI.stringFree(outSignedPath) }
                NSLog("[SideSigner] ❌ 请求 7 天描述文件失败: %@", errText)
                
                // 🌟 核心防御 9401：底层 isideload 试图无脑 addAppId 时被苹果以 9401 (App ID 已存在或不可用) 拒绝
                let is9401 = errText.contains("9401") || errText.contains("is not available")
                if is9401 {
                    NSLog("[SideSigner] 🛡️ 检测到 Apple 9401 错误 (标识符已在苹果后台登记存在)。启动智能自愈保障...")
                    // 宿主应用优先安全复用沙盒内经官方签名的有效描述文件
                    let isHost = appName.caseInsensitiveCompare("Gnoix") == .orderedSame || sanitizedID.contains("gnoix")
                    if isHost {
                        let docsDir = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
                        let backupProfile = docsDir.appendingPathComponent("ProvisioningProfiles/Gnoix_latest.mobileprovision")
                        if fileManager.fileExists(atPath: backupProfile.path),
                           let bData = try? Data(contentsOf: backupProfile), !bData.isEmpty {
                            let parsed = SigningEngine.shared.parseMobileProvision(data: bData)
                            if parsed.daysRemaining > 0 {
                                NSLog("[SideSigner] 🎉 宿主 9401 成功自愈：直接锁定沙盒有效描述文件 (剩余 %d 天)", parsed.daysRemaining)
                                return bData
                            }
                        }
                        if let embeddedURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
                           let eData = try? Data(contentsOf: embeddedURL), !eData.isEmpty {
                            let parsed = SigningEngine.shared.parseMobileProvision(data: eData)
                            if parsed.daysRemaining > 0 {
                                NSLog("[SideSigner] 🎉 宿主 9401 成功自愈：直接锁定 Bundle 内置有效描述文件 (剩余 %d 天)", parsed.daysRemaining)
                                return eData
                            }
                        }
                    }
                }
                
                throw SignerError.signingFailed(errText)
            }
            if let outSignErr { SideFFI.stringFree(outSignErr) }
            
            guard let signedPathPtr = outSignedPath else {
                throw SignerError.signingFailed("未返回签名结果")
            }
            let signedAppPath = String(cString: signedPathPtr)
            SideFFI.stringFree(signedPathPtr)
            
            let signedAppURL = URL(fileURLWithPath: signedAppPath)
            defer { try? fileManager.removeItem(at: signedAppURL) }
            
            let provisionURL = signedAppURL.appendingPathComponent("embedded.mobileprovision")
            guard fileManager.fileExists(atPath: provisionURL.path),
                  let profileData = try? Data(contentsOf: provisionURL), !profileData.isEmpty else {
                throw SignerError.signingFailed("未能在生成的程序包中找到 embedded.mobileprovision 7 天描述文件")
            }
            
            NSLog("[SideSigner] 🎉 成功从 Apple 开发者平台获取《%@》最新 7 天官方描述文件 (大小: %d 字节)", appName, profileData.count)
            return profileData
        }.value
    }
    
    /// 为宿主应用自身（Gnoix）重新签名并更新 7 天描述文件
    public func renewHostApp(pairingFile: PairingFile?) async throws -> (signedAppURL: URL, provisionData: Data) {
        let fileManager = FileManager.default
        let tempZipDir = fileManager.temporaryDirectory.appendingPathComponent("host_renew_\(UUID().uuidString)")
        try fileManager.createDirectory(at: tempZipDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempZipDir) }
        
        let payloadDir = tempZipDir.appendingPathComponent("Payload")
        try fileManager.createDirectory(at: payloadDir, withIntermediateDirectories: true)
        
        let bundleURL = Bundle.main.bundleURL
        let appDestination = payloadDir.appendingPathComponent(bundleURL.lastPathComponent)
        try fileManager.copyItem(at: bundleURL, to: appDestination)
        
        let hostIPA = fileManager.temporaryDirectory.appendingPathComponent("Gnoix_host_\(UUID().uuidString).ipa")
        defer { try? fileManager.removeItem(at: hostIPA) }
        
        try fileManager.zipItem(at: tempZipDir, to: hostIPA, shouldKeepParent: false)
        
        let (signedAppURL, _) = try await signIPA(
            ipaURL: hostIPA,
            pairingFile: pairingFile,
            appName: "Gnoix"
        )
        
        let provisionURL = signedAppURL.appendingPathComponent("embedded.mobileprovision")
        guard fileManager.fileExists(atPath: provisionURL.path),
              let provisionData = try? Data(contentsOf: provisionURL) else {
            throw SignerError.signingFailed("未能在已签名的程序包中找到 embedded.mobileprovision")
        }
        
        return (signedAppURL, provisionData)
    }
    
    /// 将已签名的 .app 目录打包为标准的 .ipa 格式文件
    private func repackageAppToIPA(appURL: URL, appName: String) throws -> URL {
        let fileManager = FileManager.default
        let outputDir = SigningEngine.shared.getOutputIPADirectory()
        let cleanName = appName.replacingOccurrences(of: " ", with: "_")
        let finalIPAURL = outputDir.appendingPathComponent("\(cleanName)_signed.ipa")
        
        let tempZipDir = fileManager.temporaryDirectory.appendingPathComponent("repack_\(UUID().uuidString)")
        try fileManager.createDirectory(at: tempZipDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempZipDir) }
        
        let payloadDir = tempZipDir.appendingPathComponent("Payload")
        try fileManager.createDirectory(at: payloadDir, withIntermediateDirectories: true)
        
        let destinationAppURL = payloadDir.appendingPathComponent(appURL.lastPathComponent)
        try fileManager.copyItem(at: appURL, to: destinationAppURL)
        
        if fileManager.fileExists(atPath: finalIPAURL.path) {
            try? fileManager.removeItem(at: finalIPAURL)
            unlink(finalIPAURL.path)
        }
        
        do {
            try fileManager.zipItem(at: tempZipDir, to: finalIPAURL, shouldKeepParent: false)
        } catch {
            if fileManager.fileExists(atPath: finalIPAURL.path) {
                try? fileManager.removeItem(at: finalIPAURL)
                unlink(finalIPAURL.path)
            }
            try fileManager.zipItem(at: tempZipDir, to: finalIPAURL, shouldKeepParent: false)
        }
        return finalIPAURL
    }
    
    // MARK: - 从 Apple 官方开发者平台查询真实已登记 App ID 列表与配额 (周配额)
    public func fetchRegisteredAppIDs(appleID: String, anisetteURL: String) async throws -> [RegisteredAppID] {
        return try await fetchRegisteredAppIDsWithQuota(appleID: appleID, anisetteURL: anisetteURL).appIDs
    }
    
    /// 通过 Rust 通道同步会话并拉取 App ID 列表；若可复用已同步会话，则同时补齐苹果真实 expirationDate、availableQuantity 与 maxQuantity
    public func fetchRegisteredAppIDsWithQuota(appleID: String, anisetteURL: String) async throws -> AppleAuthService.RegisteredAppIDsQuotaResult {
        let cleanAppleID = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanAppleID.isEmpty else { throw SignerError.noCredentials }
        let password = SecureStore.value(for: "gnoix_apple_password") ?? SecureStore.value(for: "wftv_apple_password") ?? ""
        let cleanAnisette = anisetteURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let machineName = "Gnoix"
        let storagePath = storageDirectory.path
        
        // 先尝试同步已持久化的 Rust 会话至 SecureStore，尽量免重复 certSignin 直接拿到完整 expirationDate 与真实剩余配额
        syncSessionToSecureStore(appleID: cleanAppleID)
        if AppleAuthService.shared.getStoredSessionToken() != nil,
           let directResult = try? await AppleAuthService.shared.fetchRegisteredAppIDsWithQuota(
               anisetteServerURL: cleanAnisette,
               retryOnExpired: false,
               expectedAppleID: cleanAppleID
           ) {
            return directResult
        }
        guard SideFFI.isSideInstallerFFIAvailable else {
            throw SignerError.authFailed("当前系统版本 (iOS < 18) 请先使用原生 Apple ID 通道登录以拉取 App ID 列表")
        }
        
        let rustItems: [RegisteredAppID] = try await Task.detached {
            self.ensureRustLogInitialized()
            var outSession: OpaquePointer? = nil
            var outSummary: UnsafeMutablePointer<CChar>? = nil
            var outError: UnsafeMutablePointer<CChar>? = nil
            
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            
            let signRes = SideFFI.certSignin(
                cleanAppleID,
                password,
                cleanAnisette,
                machineName,
                storagePath,
                { ctx, reqJson, outBuf, bufLen in
                    guard let ctx = ctx, let outBuf = outBuf else { return 0 }
                    let service = Unmanaged<SideSignerService>.fromOpaque(ctx).takeUnretainedValue()
                    let reqStr = reqJson.flatMap { String(cString: $0) } ?? ""
                    return service.handleTwoFactorCallback(requestJSON: reqStr, outBuf: outBuf, bufLen: bufLen)
                },
                selfPtr,
                &outSession,
                &outSummary,
                &outError
            )
            
            if let sumPtr = outSummary {
                let summary = String(cString: sumPtr)
                SideFFI.stringFree(sumPtr)
                NSLog("[SideSigner] certSignin 成功: %@", summary)
            }
            
            if signRes != 0 {
                let err = outError.flatMap { String(cString: $0) } ?? "未知错误"
                if let errPtr = outError { SideFFI.stringFree(errPtr) }
                throw SignerError.authFailed(err)
            }
            
            guard let session = outSession else {
                throw SignerError.authFailed("开发者证书会话为空")
            }
            defer { SideFFI.certSessionFree(session) }
            
            // Rust certSignin 可能会刷新 developer_session.json，立即同步到 SecureStore 供后续补齐配额
            self.syncSessionToSecureStore(appleID: cleanAppleID)
            
            var outJson: UnsafeMutablePointer<CChar>? = nil
            var outListErr: UnsafeMutablePointer<CChar>? = nil
            let listRes = SideFFI.appIdList(session, &outJson, &outListErr)
            
            if listRes != 0 {
                let err = outListErr.flatMap { String(cString: $0) } ?? "获取 App ID 列表失败"
                if let errPtr = outListErr { SideFFI.stringFree(errPtr) }
                throw SignerError.authFailed(err)
            }
            
            guard let jsonPtr = outJson, let jsonStr = String(validatingUTF8: jsonPtr) else {
                if let ptr = outJson { SideFFI.stringFree(ptr) }
                return []
            }
            defer { SideFFI.stringFree(jsonPtr) }
            
            guard let jsonData = jsonStr.data(using: .utf8),
                  let items = try? JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]] else {
                return []
            }
            
            var result: [RegisteredAppID] = []
            for item in items {
                let name = item["name"] as? String ?? "App"
                let id = item["identifier"] as? String ?? ""
                let appIdId = item["app_id_id"] as? String ?? id
                result.append(RegisteredAppID(
                    name: name,
                    identifier: appIdId,
                    bundleIdentifier: id,
                    expirationDate: nil
                ))
            }
            NSLog("[SideSigner] 🎉 Rust si_appid_list 拉取到 %d 个 App ID，正在尝试补齐 expirationDate 与真实剩余配额...", result.count)
            return result
        }.value
        
        // 用 freshly synced 会话请求 ios/listAppIds.action，补齐每条 expirationDate 以及 availableQuantity / maxQuantity
        if let enrichedResult = try? await AppleAuthService.shared.fetchRegisteredAppIDsWithQuota(
            anisetteServerURL: cleanAnisette,
            retryOnExpired: false,
            expectedAppleID: cleanAppleID
        ) {
            var appleByID: [String: RegisteredAppID] = [:]
            for item in enrichedResult.appIDs {
                appleByID[item.identifier] = item
                appleByID[item.bundleIdentifier.lowercased()] = item
            }
            var merged: [RegisteredAppID] = []
            var seenIDs = Set<String>()
            for rustItem in rustItems {
                if let exact = appleByID[rustItem.identifier] ?? appleByID[rustItem.bundleIdentifier.lowercased()] {
                    merged.append(exact)
                    seenIDs.insert(exact.identifier)
                } else {
                    merged.append(rustItem)
                    seenIDs.insert(rustItem.identifier)
                }
            }
            for item in enrichedResult.appIDs where !seenIDs.contains(item.identifier) {
                merged.append(item)
            }
            NSLog("[SideSigner] ✅ 已成功通过服务端元数据补齐 %d 个 App ID 的 expirationDate 与真实配额 (available=%@, max=%@)",
                  merged.count,
                  enrichedResult.availableQuantity.map(String.init) ?? "nil",
                  enrichedResult.maxQuantity.map(String.init) ?? "nil")
            return AppleAuthService.RegisteredAppIDsQuotaResult(
                appIDs: merged,
                availableQuantity: enrichedResult.availableQuantity,
                maxQuantity: enrichedResult.maxQuantity,
                appleID: cleanAppleID,
                teamID: enrichedResult.teamID
            )
        }
        
        return AppleAuthService.RegisteredAppIDsQuotaResult(
            appIDs: rustItems,
            availableQuantity: nil,
            maxQuantity: nil,
            appleID: cleanAppleID,
            teamID: nil
        )
    }
    
    /// 导出当前 Apple ID 签署的签名证书与私钥配置（PKCS#12 数据 Base64 及密码）
    /// 专供 LiveContainer 免 JIT 模式授权同步，或导出为 ALTCertificate.p12 文件
    public func exportCertificateConfig(appleID: String = "") async throws -> (certBase64: String, password: String) {
        guard SideFFI.isSideInstallerFFIAvailable else {
            throw SignerError.signingFailed("当前系统版本 (iOS < 18) 请使用原生 AppleAuthService 导出证书")
        }
        var cleanAppleID = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanAppleID.isEmpty {
            if let saved = getSavedAppleID(), !saved.isEmpty {
                cleanAppleID = saved
            } else {
                cleanAppleID = await MainActor.run { AutoSignManager.shared.config.appleID.trimmingCharacters(in: .whitespacesAndNewlines) }
            }
        }
        guard !cleanAppleID.isEmpty else {
            throw SignerError.noCredentials
        }
        
        let password = (await MainActor.run { SecureStore.value(for: "gnoix_apple_password") ?? SecureStore.value(for: "wftv_apple_password") ?? AutoSignManager.shared.applePassword })
        let anisetteURL = await MainActor.run { AutoSignManager.shared.config.anisetteServerURL }
        let cleanAnisette = anisetteURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let machineName = "Gnoix"
        let storagePath = storageDirectory.path
        
        return try await Task.detached {
            self.ensureRustLogInitialized()
            NSLog("[SideSigner] 正在拉取 Apple ID (%@) 的签名证书配置...", cleanAppleID)
            var session: OpaquePointer? = nil
            var outSummary: UnsafeMutablePointer<CChar>? = nil
            var outError: UnsafeMutablePointer<CChar>? = nil
            
            let signinRes = SideFFI.appleSignin(
                cleanAppleID,
                password,
                cleanAnisette,
                machineName,
                storagePath,
                1, // remember_session = 1, 直接复用本地持久化 session
                nil, nil,
                &session,
                &outSummary,
                &outError
            )
            
            if signinRes != 0 || session == nil {
                let errText = outError.flatMap { String(cString: $0) } ?? "登录认证失败 (代码: \(signinRes))"
                if let outError { SideFFI.stringFree(outError) }
                if let outSummary { SideFFI.stringFree(outSummary) }
                throw SignerError.authFailed(errText)
            }
            if let outSummary { SideFFI.stringFree(outSummary) }
            if let outError { SideFFI.stringFree(outError) }
            
            guard let validSession = session else {
                throw SignerError.authFailed("开发者会话指针为空")
            }
            defer {
                SideFFI.signSessionFree(validSession)
            }
            
            var outJson: UnsafeMutablePointer<CChar>? = nil
            var outConfigErr: UnsafeMutablePointer<CChar>? = nil
            
            let configRes = SideFFI.accountConfig(validSession, &outJson, &outConfigErr)
            if configRes != 0 || outJson == nil {
                let errText = outConfigErr.flatMap { String(cString: $0) } ?? "证书配置导出失败 (代码: \(configRes))"
                if let outConfigErr { SideFFI.stringFree(outConfigErr) }
                throw SignerError.signingFailed(errText)
            }
            if let outConfigErr { SideFFI.stringFree(outConfigErr) }
            
            guard let jsonPtr = outJson, let jsonStr = String(validatingUTF8: jsonPtr) else {
                if let ptr = outJson { SideFFI.stringFree(ptr) }
                throw SignerError.signingFailed("返回的证书配置数据无效")
            }
            defer { SideFFI.stringFree(jsonPtr) }
            
            guard let data = jsonStr.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw SignerError.signingFailed("解析证书配置 JSON 失败")
            }
            
            // SideStore account config 标准字段: certificateData 与 certificatePassword
            guard let certDataStr = obj["certificateData"] as? String, !certDataStr.isEmpty else {
                throw SignerError.signingFailed("未在该账号下找到有效的开发证书与私钥数据")
            }
            let certPassword = obj["certificatePassword"] as? String ?? ""
            
            NSLog("[SideSigner] 🎉 成功导出开发者签名证书及密码 (证书数据长度: %d 字节)", certDataStr.count)
            return (certBase64: certDataStr, password: certPassword)
        }.value
    }
    
    /// 将导出的证书写入临时 .p12 文件，供 LiveContainer 手动导入或隔空投送分享
    public func exportP12File(appleID: String = "") async throws -> (p12URL: URL, password: String) {
        let (certBase64, password) = try await exportCertificateConfig(appleID: appleID)
        guard let p12Data = Data(base64Encoded: certBase64) else {
            throw SignerError.signingFailed("Base64 证书解码失败")
        }
        let tempDir = FileManager.default.temporaryDirectory
        let p12URL = tempDir.appendingPathComponent("ALTCertificate.p12")
        try p12Data.write(to: p12URL, options: .atomic)
        
        return (p12URL: p12URL, password: password)
    }
    
    /// 彻底清理本地 Anisette 硬件指纹与 Session 缓存
    public func resetAnisetteState() {
        let anisetteStateFile = self.storageDirectory.appendingPathComponent("anisette_state")
        try? FileManager.default.removeItem(at: anisetteStateFile)
        
        let anisetteDir = self.storageDirectory.appendingPathComponent("anisette", isDirectory: true)
        try? FileManager.default.removeItem(at: anisetteDir)
        
        // 清理 Caches/anisette*
        if let cachesURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            if let files = try? FileManager.default.contentsOfDirectory(at: cachesURL, includingPropertiesForKeys: nil) {
                for file in files where file.lastPathComponent.contains("anisette") || file.lastPathComponent.contains("adi") {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
        
        // 清理内存与持久化旧指纹覆盖项
        UserDefaults.standard.removeObject(forKey: "custom_mac_unique_id")
        UserDefaults.standard.removeObject(forKey: "custom_mac_serial_no")
        print("🧹 [Anisette 重置] 已成功重置所有本地硬件指纹与会话状态缓存")
    }
}
