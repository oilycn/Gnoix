import Foundation
import GnoixPluginKit
import Security
import CryptoKit

/// 端内签名与描述文件解析引擎
public final class SigningEngine {
    public static let shared = SigningEngine()
    
    private var lastLoggedCertSummary: String = ""
    private var cachedCertKey: String = ""
    private var cachedCertInfo: AppleCertInfo?
    /// 性能缓存：以下属性会在 SwiftUI body 中高频读取，绝不能每次重新读盘/解 plist/解 Vault。
    /// - 宿主是否分发签名：安装包 embedded.mobileprovision 在进程生命周期内不会变化，首次解析后常驻；
    /// - 旧 CustomCerts 明文迁移：只需成功执行一次；
    /// - 自定义证书存在性与解析信息：save/remove 时主动失效；
    /// - 宿主内置描述文件信息：短 TTL + 续签/写包时主动失效，避免刷新/重建包后长时间显示旧数据。
    private let cacheLock = NSLock()
    private var cachedHostDistributionSigned: Bool?
    private var didCompleteLegacyCustomCertMigration = false
    private var cachedHasCustomCertificate: Bool?
    private var cachedCustomCertInfoLoaded = false
    private var cachedCustomCertInfo: AppleCertInfo?
    private var cachedHostCertInfoLoaded = false
    private var cachedHostCertInfo: AppleCertInfo?
    private var cachedHostCertInfoTimestamp: Date = .distantPast
    private var cachedHostCertRefreshInFlight = false
    private var cachedAppTeamIDLoaded = false
    private var cachedAppTeamID: String?
    
    private init() {}

    private func invalidateHostCertInfoCacheLocked() {
        cachedHostCertInfoLoaded = false
        cachedHostCertInfo = nil
        cachedHostCertInfoTimestamp = .distantPast
        cachedAppTeamIDLoaded = false
        cachedAppTeamID = nil
    }

    private func invalidateCustomCertCachesLocked() {
        cachedHasCustomCertificate = nil
        cachedCustomCertInfoLoaded = false
        cachedCustomCertInfo = nil
    }
    
    public func invalidateCertCache() {
        cacheLock.lock()
        cachedCertKey = ""
        cachedCertInfo = nil
        invalidateHostCertInfoCacheLocked()
        invalidateCustomCertCachesLocked()
        cacheLock.unlock()
    }

    /// 宿主内嵌/注入描述文件可能已更新（续签、重新打包）时调用，下一次读取重新解析。
    public func invalidateHostCertificateInfoCache() {
        cacheLock.lock()
        invalidateHostCertInfoCacheLocked()
        cacheLock.unlock()
    }
    
    // MARK: - 自定义本地证书（第 2 批 hotd0g：本体进 Vault，不再落盘 CustomCerts 明文）

    private static let customP12VaultPurpose = "custom.cert.p12"
    private static let customProvisionVaultPurpose = "custom.cert.provision"
    private static let customProxyProvisionVaultPurpose = "custom.cert.proxy_provision"

    private var legacyCustomCertDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return appSupport.appendingPathComponent("CustomCerts", isDirectory: true)
    }

    /// 兼容访问路径：返回仅用于即时签名 API 的临时物化路径（非持久存储，文件保护 UntilFirstUserAuthentication）。
    public var customP12URL: URL {
        materializedCustomCertDirectory().appendingPathComponent("CustomCert.p12")
    }

    public var customProvisionURL: URL {
        materializedCustomCertDirectory().appendingPathComponent("custom.mobileprovision")
    }

    /// 升级迁移：把旧版 CustomCerts/CustomCert.p12、custom.mobileprovision 与 Documents/custom.mobileprovision
    /// 迁入 Vault；写入回读验证通过后才删除旧明文文件。
    private func migrateLegacyCustomCertIfNeeded() {
        cacheLock.lock()
        if didCompleteLegacyCustomCertMigration {
            cacheLock.unlock()
            return
        }
        cacheLock.unlock()
        if performLegacyCustomCertMigration() {
            cacheLock.lock()
            didCompleteLegacyCustomCertMigration = true
            // 迁移成功可能刚把旧明文写入 Vault：清掉此前失败路径可能缓存的“不存在”结果
            invalidateCustomCertCachesLocked()
            cacheLock.unlock()
        }
    }

    /// 返回本次迁移是否已彻底完成；失败（如 Keychain 锁定）时保留旧明文并在下次调用重试。
    private func performLegacyCustomCertMigration() -> Bool {
        let fm = FileManager.default
        let legacyP12 = legacyCustomCertDirectory.appendingPathComponent("CustomCert.p12")
        let legacyProv = legacyCustomCertDirectory.appendingPathComponent("custom.mobileprovision")
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
        let docsCustomProv = docs?.appendingPathComponent("custom.mobileprovision")

        let hasVaultP12 = GnoixVault.shared.exists(purpose: Self.customP12VaultPurpose)
        let hasVaultProv = GnoixVault.shared.exists(purpose: Self.customProvisionVaultPurpose)

        var migrated = true
        if !hasVaultP12, let data = try? Data(contentsOf: legacyP12), data.count >= 500 {
            do {
                try GnoixVault.shared.store(purpose: Self.customP12VaultPurpose, data: data)
            } catch {
                migrated = false
                NSLog("[SigningEngine] ⚠️ CustomCert P12 迁移 Vault 失败: %@", error.localizedDescription)
            }
        }
        if !hasVaultProv {
            if let data = try? Data(contentsOf: legacyProv), !data.isEmpty {
                do {
                    try GnoixVault.shared.store(purpose: Self.customProvisionVaultPurpose, data: data)
                } catch {
                    migrated = false
                    NSLog("[SigningEngine] ⚠️ CustomCert 描述文件迁移 Vault 失败: %@", error.localizedDescription)
                }
            } else if let url = docsCustomProv, let data = try? Data(contentsOf: url), !data.isEmpty {
                do {
                    try GnoixVault.shared.store(purpose: Self.customProvisionVaultPurpose, data: data)
                } catch {
                    migrated = false
                    NSLog("[SigningEngine] ⚠️ Documents/custom.mobileprovision 迁移 Vault 失败: %@", error.localizedDescription)
                }
            }
        }
        let vaultP12Ready = GnoixVault.shared.exists(purpose: Self.customP12VaultPurpose)
        let vaultProvReady = GnoixVault.shared.exists(purpose: Self.customProvisionVaultPurpose)
        if vaultP12Ready {
            try? fm.removeItem(at: legacyP12)
        }
        if vaultProvReady {
            try? fm.removeItem(at: legacyProv)
            if let url = docsCustomProv { try? fm.removeItem(at: url) }
        }
        if vaultP12Ready && vaultProvReady {
            try? fm.removeItem(at: legacyCustomCertDirectory)
        } else if migrated == false {
            NSLog("[SigningEngine] ⚠️ CustomCert 旧明文暂保留等待下次迁移")
        }
        return migrated
    }

    private func materializedCustomCertDirectory() -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("GnoixCustomCertMaterialized", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 返回 CustomCert P12 + 描述文件 + 密码的内存形式（Vault 解密）。
    public func getActiveCustomSigningCredentialsData() -> (p12Data: Data, provisionData: Data, password: String)? {
        migrateLegacyCustomCertIfNeeded()
        guard let p12Data = GnoixVault.shared.read(purpose: Self.customP12VaultPurpose),
              let provisionData = GnoixVault.shared.read(purpose: Self.customProvisionVaultPurpose),
              !p12Data.isEmpty, !provisionData.isEmpty else {
            return nil
        }
        let pass = SecureStore.value(for: "custom_p12_password") ?? ""
        return (p12Data, provisionData, pass)
    }

    /// 保存或更新可选的「代理 VPN 扩展描述文件」至 Vault（支持双显式描述文件场景；单全权限描述文件可留空）。
    public func saveCustomProxyExtensionProvision(_ provisionData: Data) throws {
        try GnoixVault.shared.store(purpose: Self.customProxyProvisionVaultPurpose, data: provisionData)
    }

    public func getCustomProxyExtensionProvisionData() -> Data? {
        GnoixVault.shared.read(purpose: Self.customProxyProvisionVaultPurpose)
    }

    public func hasCustomProxyExtensionProvision() -> Bool {
        GnoixVault.shared.exists(purpose: Self.customProxyProvisionVaultPurpose)
    }

    public func removeCustomProxyExtensionProvision() {
        GnoixVault.shared.remove(purpose: Self.customProxyProvisionVaultPurpose)
    }

    /// 提取描述文件中声明的 `com.apple.security.application-groups`。
    public func extractApplicationGroups(from provisionData: Data) -> [String] {
        guard let plistData = extractPlistFromMobileProvision(provisionData),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else {
            return []
        }
        return groups.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// 是否为 1 年长期独立定制证书 (只有用户主动导入有效 P12 私钥和描述文件，且有效期 > 30 天)
    public var isOneYearCustomCertificate: Bool {
        migrateLegacyCustomCertIfNeeded()
        guard let p12Data = GnoixVault.shared.read(purpose: Self.customP12VaultPurpose), !p12Data.isEmpty,
              let provData = GnoixVault.shared.read(purpose: Self.customProvisionVaultPurpose), !provData.isEmpty else {
            return false
        }
        let cert = parseMobileProvision(data: provData)
        return cert.daysRemaining > 30
    }
    
    /// 是否持有签名私钥 P12
    public func hasCustomPrivateKeyP12() -> Bool {
        migrateLegacyCustomCertIfNeeded()
        return GnoixVault.shared.exists(purpose: Self.customP12VaultPurpose)
    }

    /// 获取当前有效的用户导入证书路径 (P12 路径、描述文件路径、私钥密码)。
    /// 仅对必须使用文件路径的签名内核接口临时物化到临时目录（非持久化），并加 UntilFirstUserAuthentication 保护。
    public func getActiveCustomSigningCredentials() -> (p12Path: String, provisionPath: String, password: String)? {
        guard let creds = getActiveCustomSigningCredentialsData() else { return nil }
        let fm = FileManager.default
        let dir = materializedCustomCertDirectory()
        let p12URL = dir.appendingPathComponent("CustomCert.p12")
        let provURL = dir.appendingPathComponent("custom.mobileprovision")
        do {
            try creds.p12Data.write(to: p12URL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try creds.provisionData.write(to: provURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: p12URL.path)
            try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: provURL.path)
        } catch {
            NSLog("[SigningEngine] ⚠️ 临时物化 CustomCert 失败: %@", error.localizedDescription)
            return nil
        }
        return (p12URL.path, provURL.path, creds.password)
    }

    /// 是否具备用户主动导入的独立定制证书
    public func hasCustomCertificate() -> Bool {
        migrateLegacyCustomCertIfNeeded()
        cacheLock.lock()
        if let cached = cachedHasCustomCertificate {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        let value = GnoixVault.shared.exists(purpose: Self.customP12VaultPurpose)
            && GnoixVault.shared.exists(purpose: Self.customProvisionVaultPurpose)
        cacheLock.lock()
        cachedHasCustomCertificate = value
        cacheLock.unlock()
        return value
    }
    
    /// 是否持有任何描述文件
    public func hasAnyCertificateProfile() -> Bool {
        migrateLegacyCustomCertIfNeeded()
        if GnoixVault.shared.exists(purpose: Self.customProvisionVaultPurpose) { return true }
        let embedded = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
            ?? Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
        return FileManager.default.fileExists(atPath: embedded.path)
    }
    
    /// 自动从 App Bundle 或已注入系统生效的凭据中采纳当前运行的真实 embedded.mobileprovision
    @discardableResult
    public func autoAdoptEmbeddedProvisionIfAvailable() -> AppleCertInfo? {
        migrateLegacyCustomCertIfNeeded()
        invalidateHostCertificateInfoCache()
        let fm = FileManager.default
        // 1. 若 Vault 已有用户主动导入的 custom 描述文件且未过期，优先保护
        if let provData = GnoixVault.shared.read(purpose: Self.customProvisionVaultPurpose),
           GnoixVault.shared.exists(purpose: Self.customP12VaultPurpose) {
            let cert = parseMobileProvision(data: provData)
            if let exp = cert.expirationDate, exp > Date() {
                return cert
            }
        }
        
        // 2. 检查主程序包内置与已成功通过 misagent 注入系统生效的描述文件，取当前系统真正生效的最晚到期者
        var candidateCerts: [AppleCertInfo] = []
        
        // A. App Bundle 内置描述文件 (出厂/安装时写入)
        let possibleURLs = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
        ].compactMap { $0 }
        
        for url in possibleURLs where fm.fileExists(atPath: url.path) {
            if let data = try? Data(contentsOf: url) {
                let cert = parseMobileProvision(data: data)
                candidateCerts.append(cert)
            }
        }
        
        // B. 已成功通过 misagent 注入 iOS 系统并生效的续签描述文件 (仅当与运行宿主签名通道及 Team 一致时采纳)
        let hostBundleCert = candidateCerts.first
        let hostIsDistribution = isHostDistributionSigned
        let outputDir = getOutputIPADirectory()
        let injectedURL = outputDir.appendingPathComponent("embedded.mobileprovision")
        if fm.fileExists(atPath: injectedURL.path),
           let data = try? Data(contentsOf: injectedURL),
           isInjectedProfileCompatibleWithHost(injectedData: data, hostBundleCert: hostBundleCert, hostIsDistribution: hostIsDistribution) {
            let cert = parseMobileProvision(data: data)
            if let exp = cert.expirationDate, exp > Date() {
                candidateCerts.append(cert)
            }
        }
        
        // 按实际到期时间从晚到早排序，获取系统当前真正有效的最新描述文件
        if let best = candidateCerts.sorted(by: { ($0.expirationDate ?? .distantPast) > ($1.expirationDate ?? .distantPast) }).first {
            var cert = best
            if cert.daysRemaining > 30 {
                cert.certificateName = "1 年定制证书: \(cert.certificateName)"
            } else {
                cert.certificateName = "Apple ID 签 (\(cert.daysRemaining)天): \(cert.certificateName)"
            }
            if cert.certificateName != lastLoggedCertSummary {
                lastLoggedCertSummary = cert.certificateName
                NSLog("[SigningEngine] 成功自动读取软件正在使用的真实生效描述文件: %@", cert.certificateName)
            }
            return cert
        }
        
        return nil
    }
    
    /// 从描述文件中提取必须对齐的合规 Bundle ID
    /// 若为特定单一 App ID (如 2B49YLK9T8.app.ziziphus223.pearl5075)，则提取出真实 Bundle ID: app.ziziphus223.pearl5075
    /// 若为通配符 * 则返回 nil 表示无需强制改写
    public func extractRequiredBundleID(from provisionData: Data) -> String? {
        guard let plistData = extractPlistFromMobileProvision(provisionData),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let appID = entitlements["application-identifier"] as? String else {
            return nil
        }
        
        let teamID = (plist["TeamIdentifier"] as? [String])?.first ?? ""
        var rawID = appID
        if !teamID.isEmpty && rawID.hasPrefix("\(teamID).") {
            rawID = String(rawID.dropFirst(teamID.count + 1))
        }
        
        if rawID.contains("*") {
            return nil
        }
        return rawID.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    /// 当前宿主 App 是否使用分发证书（Ad-Hoc / Enterprise）安装（描述文件存在且 `get-task-allow` 不为 `true`）。
    /// 分发签名的宿主不依赖 7 天续签与本地沙盒调试权限，支持独立 P12 证书与内置 VPN 回环（若宿主含 VPN 权限）。
    public var isHostDistributionSigned: Bool {
        cacheLock.lock()
        if let cached = cachedHostDistributionSigned {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        var result = false
        let possibleURLs = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
        ].compactMap { $0 }
        for url in possibleURLs where FileManager.default.fileExists(atPath: url.path) {
            if let data = try? Data(contentsOf: url),
               let plistData = extractPlistFromMobileProvision(data),
               let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
               let entitlements = plist["Entitlements"] as? [String: Any] {
                let getTaskAllow = (entitlements["get-task-allow"] as? Bool) ?? false
                result = !getTaskAllow
                break
            }
        }
        cacheLock.lock()
        cachedHostDistributionSigned = result
        cacheLock.unlock()
        return result
    }

    /// 读取已导入独立证书描述文件中的完整 Entitlements 字典（用于检测分发证书是否含 VPN / Network Extension 权限）。
    public func getCustomCertificateProvisionEntitlements() -> [String: Any]? {
        migrateLegacyCustomCertIfNeeded()
        guard let provData = GnoixVault.shared.read(purpose: Self.customProvisionVaultPurpose),
              let plistData = extractPlistFromMobileProvision(provData),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else {
            return nil
        }
        return entitlements
    }

    /// 获取已导入的本地证书信息
    public func getCustomCertificateInfo() -> AppleCertInfo? {
        guard hasCustomCertificate() else { return nil }
        cacheLock.lock()
        if cachedCustomCertInfoLoaded {
            let cached = cachedCustomCertInfo
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        guard let data = GnoixVault.shared.read(purpose: Self.customProvisionVaultPurpose) else {
            return nil
        }
        var info = parseMobileProvision(data: data)
        info.certificateName = "已导入独立证书: \(info.certificateName)"
        cacheLock.lock()
        cachedCustomCertInfoLoaded = true
        cachedCustomCertInfo = info
        cacheLock.unlock()
        return info
    }
    
    /// 保存并导入本地独立 P12 证书与描述文件 (全自动无感兼容现代 OpenSSL 3 AES-256-CBC 格式)
    public func saveCustomCertificate(p12Data: Data, password: String, provisionData: Data) throws -> AppleCertInfo {
        let cleanPass = password.trimmingCharacters(in: .whitespacesAndNewlines)
        var verifiedPass = cleanPass
        var workingP12Data = p12Data
        
        // 1. 尝试导入验证 P12 数据与密码
        var items: CFArray?
        var status: OSStatus = -1
        
        if cleanPass.isEmpty {
            // 尝试空密码导入策略：先无参数，再空字符串
            status = SecPKCS12Import(workingP12Data as CFData, [:] as CFDictionary, &items)
            if status != errSecSuccess {
                let emptyOptions = [kSecImportExportPassphrase as String: ""]
                status = SecPKCS12Import(workingP12Data as CFData, emptyOptions as CFDictionary, &items)
            }
        } else {
            let options = [kSecImportExportPassphrase as String: cleanPass]
            status = SecPKCS12Import(workingP12Data as CFData, options as CFDictionary, &items)
        }
        
        // 🌟 核心兼容：如果 iOS 系统底层返回非 0 (例如 -26275 errSecDecode 或 iOS 17.4+ 返回 -25293 errSecAuthFailed，表明为现代 OpenSSL 3 AES-256-CBC + SHA256 MAC 格式)，
        // 自动调用端内 OpenSSL 引擎将其动态无损转换为 iOS 原生 3DES + SHA1-MAC 兼容格式，用户完全无感知！
        if status != errSecSuccess {
            NSLog("[SigningEngine] 💡 SecPKCS12Import 初次返回 %d，正在尝试通过端内 OpenSSL 自动无损转换为 iOS 原生 3DES+SHA1 兼容格式...", status)
            do {
                let convertedData = try ZSignBridge.convertToLegacyP12Data(workingP12Data, password: cleanPass)
                workingP12Data = convertedData
                // 再次使用系统 SecPKCS12Import 验证转换后的数据
                items = nil
                if cleanPass.isEmpty {
                    status = SecPKCS12Import(workingP12Data as CFData, [:] as CFDictionary, &items)
                    if status != errSecSuccess {
                        status = SecPKCS12Import(workingP12Data as CFData, [kSecImportExportPassphrase as String: ""] as CFDictionary, &items)
                    }
                    if status != errSecSuccess {
                        // 仅用于兼容存量遗留密码证书的解析验证（迁移/重签读取路径），不作为新证书默认密码
                        status = SecPKCS12Import(workingP12Data as CFData, [kSecImportExportPassphrase as String: "password"] as CFDictionary, &items)
                        if status == errSecSuccess {
                            verifiedPass = "password"
                        }
                    }
                } else {
                    status = SecPKCS12Import(workingP12Data as CFData, [kSecImportExportPassphrase as String: cleanPass] as CFDictionary, &items)
                }
                if status == errSecSuccess {
                    NSLog("[SigningEngine] 🎉 现代 OpenSSL 3 证书已成功自动转换为 iOS 原生标准格式！SecPKCS12Import 校验成功！")
                }
            } catch {
                NSLog("[SigningEngine] ⚠️ 端内自动转换 P12 格式抛出异常: %@", error.localizedDescription)
            }
        }
        
        guard status == errSecSuccess else {
            var detail = "P12 导入失败 (错误代码: \(status))"
            if status == errSecDecode || status == -26275 || status == 26275 {
                detail = "证书解码失败 (代码: -26275)。无法识别该证书编码格式，请确认该文件是否为有效的 .p12 证书。"
            } else if status == errSecAuthFailed || status == -25264 || status == 25264 {
                detail = "证书密码错误或鉴权失败 (代码: -25264)。请仔细核对密码，注意去除前后空格。"
            }
            throw NSError(domain: "SigningEngine", code: Int(status), userInfo: [NSLocalizedDescriptionKey: detail])
        }
        
        // 2. 第 2 批 hotd0g：CustomCert P12 与描述文件写入 Vault（AES-GCM + 回读哈希验证），不落盘明文文件
        migrateLegacyCustomCertIfNeeded()
        do {
            try GnoixVault.shared.store(purpose: Self.customP12VaultPurpose, data: workingP12Data)
            try GnoixVault.shared.store(purpose: Self.customProvisionVaultPurpose, data: provisionData)
        } catch {
            NSLog("[SigningEngine] ⚠️ CustomCert 写入 Vault 失败: %@", error.localizedDescription)
            throw error
        }
        SecureStore.set(verifiedPass, for: "custom_p12_password")
        cacheLock.lock()
        didCompleteLegacyCustomCertMigration = true
        invalidateCustomCertCachesLocked()
        cachedHasCustomCertificate = true
        invalidateHostCertInfoCacheLocked()
        cacheLock.unlock()
        // 清理旧版明文文件与临时物化缓存
        let fm = FileManager.default
        try? fm.removeItem(at: legacyCustomCertDirectory)
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? fm.removeItem(at: docs.appendingPathComponent("custom.mobileprovision"))
        }
        let materializedDir = materializedCustomCertDirectory()
        try? fm.removeItem(at: materializedDir.appendingPathComponent("CustomCert.p12"))
        try? fm.removeItem(at: materializedDir.appendingPathComponent("custom.mobileprovision"))
        
        // 3. 同时更新备用安装包目录中的 embedded.mobileprovision，并触发已安装宿主插件同步重签
        _ = try? prepareSignedPackage(newProvisionData: provisionData)
        Task { @MainActor in
            ModulePluginLoader.shared.resignAllInstalledPluginsIfNeeded()
        }
        
        // 4. 解析并返回
        var certInfo = parseMobileProvision(data: provisionData)
        certInfo.certificateName = "本地独立证书: \(certInfo.certificateName)"
        return certInfo
    }
    
    /// 移除已导入的本地独立证书（清理 Vault、密码、旧版明文目录与临时物化文件）
    public func removeCustomCertificate() {
        let fm = FileManager.default
        GnoixVault.shared.remove(purpose: Self.customP12VaultPurpose)
        GnoixVault.shared.remove(purpose: Self.customProvisionVaultPurpose)
        GnoixVault.shared.remove(purpose: Self.customProxyProvisionVaultPurpose)
        SecureStore.removeValue(for: "custom_p12_password")
        cacheLock.lock()
        didCompleteLegacyCustomCertMigration = true
        invalidateCustomCertCachesLocked()
        cachedHasCustomCertificate = false
        invalidateHostCertInfoCacheLocked()
        cacheLock.unlock()
        try? fm.removeItem(at: legacyCustomCertDirectory)
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? fm.removeItem(at: docs.appendingPathComponent("custom.mobileprovision"))
        }
        try? fm.removeItem(at: materializedCustomCertDirectory())
    }

    /// 解析当前 App 的证书信息（优先显示用户导入的独立 P12 证书，其次读取宿主当前生效描述文件）
    public func inspectCurrentAppCertificate() -> AppleCertInfo {
        if let customInfo = getCustomCertificateInfo() {
            return customInfo
        }
        if let hostInfo = inspectHostEmbeddedCertificate() {
            return hostInfo
        }
        return AppleCertInfo(certificateName: "无内置描述文件(可能是模拟器或调试模式)")
    }

    /// 仅读取宿主自身内置或已通过 misagent 续签生效的描述文件信息（忽略用户额外导入的第三方 P12 证书）
    public func inspectHostEmbeddedCertificate() -> AppleCertInfo? {
        cacheLock.lock()
        let now = Date()
        if cachedHostCertInfoLoaded {
            let cached = cachedHostCertInfo
            let isFresh = now.timeIntervalSince(cachedHostCertInfoTimestamp) < 60.0
            if isFresh {
                cacheLock.unlock()
                return cached
            }
            // 主线程命中过期缓存时立即返回旧值并在后台异步刷新，避免切换设置页签时同步读盘解析 CMS
            if Thread.isMainThread {
                let shouldSchedule = !cachedHostCertRefreshInFlight
                if shouldSchedule { cachedHostCertRefreshInFlight = true }
                cacheLock.unlock()
                if shouldSchedule {
                    DispatchQueue.global(qos: .utility).async { [weak self] in
                        guard let self else { return }
                        let refreshed = self.loadHostEmbeddedCertificateInfo()
                        self.cacheLock.lock()
                        self.cachedHostCertInfoLoaded = true
                        self.cachedHostCertInfo = refreshed
                        self.cachedHostCertInfoTimestamp = Date()
                        self.cachedHostCertRefreshInFlight = false
                        self.cacheLock.unlock()
                    }
                }
                return cached
            }
        }
        cacheLock.unlock()
        let result = loadHostEmbeddedCertificateInfo()
        cacheLock.lock()
        cachedHostCertInfoLoaded = true
        cachedHostCertInfo = result
        cachedHostCertInfoTimestamp = Date()
        cachedHostCertRefreshInFlight = false
        cacheLock.unlock()
        return result
    }

    private func loadHostEmbeddedCertificateInfo() -> AppleCertInfo? {
        let fm = FileManager.default
        var candidateCerts: [AppleCertInfo] = []

        // A. App Bundle 内置描述文件
        let possibleURLs = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
        ].compactMap { $0 }

        for profileURL in possibleURLs where fm.fileExists(atPath: profileURL.path) {
            if let data = try? Data(contentsOf: profileURL) {
                candidateCerts.append(parseMobileProvision(data: data))
            }
        }

        // B. 已成功通过 misagent 注入 iOS 系统并生效的续签描述文件（必须与当前运行宿主的签名类型及 Team 一致，防止历史 P12 残留冒充 ID 签宿主）
        let hostBundleCert = candidateCerts.first
        let hostIsDistribution = isHostDistributionSigned
        let outputDir = getOutputIPADirectory()
        let injectedURL = outputDir.appendingPathComponent("embedded.mobileprovision")
        if fm.fileExists(atPath: injectedURL.path),
           let data = try? Data(contentsOf: injectedURL),
           isInjectedProfileCompatibleWithHost(injectedData: data, hostBundleCert: hostBundleCert, hostIsDistribution: hostIsDistribution) {
            let info = parseMobileProvision(data: data)
            if let exp = info.expirationDate, exp > Date() {
                candidateCerts.append(info)
            }
        }

        guard let best = candidateCerts.sorted(by: { ($0.expirationDate ?? .distantPast) > ($1.expirationDate ?? .distantPast) }).first else {
            return nil
        }
        var info = best
        if info.daysRemaining > 30 {
            info.certificateName = "1 年定制证书: \(info.certificateName)"
        } else {
            info.certificateName = "Apple ID 签 (\(info.daysRemaining)天): \(info.certificateName)"
        }
        return info
    }

    private func isInjectedProfileCompatibleWithHost(
        injectedData: Data,
        hostBundleCert: AppleCertInfo?,
        hostIsDistribution: Bool
    ) -> Bool {
        guard let plistData = extractPlistFromMobileProvision(injectedData),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else {
            return false
        }
        let getTaskAllow = (entitlements["get-task-allow"] as? Bool) ?? false
        let injectedIsDistribution = !getTaskAllow
        if injectedIsDistribution != hostIsDistribution {
            return false
        }
        let injectedTeamID = ((plist["TeamIdentifier"] as? [String])?.first ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let hostTeam = hostBundleCert?.teamID.trimmingCharacters(in: .whitespacesAndNewlines),
           !hostTeam.isEmpty,
           !injectedTeamID.isEmpty,
           hostTeam.caseInsensitiveCompare(injectedTeamID) != .orderedSame {
            return false
        }
        if let appID = entitlements["application-identifier"] as? String {
            var rawID = appID
            if !injectedTeamID.isEmpty && rawID.hasPrefix("\(injectedTeamID).") {
                rawID = String(rawID.dropFirst(injectedTeamID.count + 1))
            }
            let hostBundleID = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
            if rawID != "*" && rawID.caseInsensitiveCompare(hostBundleID) != .orderedSame {
                if rawID.hasSuffix("*") {
                    let prefix = String(rawID.dropLast())
                    if !hostBundleID.lowercased().hasPrefix(prefix.lowercased()) {
                        return false
                    }
                } else {
                    return false
                }
            }
        }
        return true
    }
    
    /// 检查沙盒中是否存在已成功续签的新描述文件 (严格匹配宿主 App Bundle ID，杜绝其它应用串扰)
    public func getLatestRenewedCertificate() -> AppleCertInfo? {
        let fm = FileManager.default
        let hostBundleID = (Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix").lowercased()
        
        func isMatchingHost(plist: [String: Any]) -> Bool {
            guard let entitlements = plist["Entitlements"] as? [String: Any],
                  let appID = entitlements["application-identifier"] as? String else {
                return false
            }
            let teamID = (plist["TeamIdentifier"] as? [String])?.first ?? ""
            var cleanID = appID
            if !teamID.isEmpty && cleanID.hasPrefix("\(teamID).") {
                cleanID = String(cleanID.dropFirst(teamID.count + 1))
            }
            let low = cleanID.lowercased()
            return low == hostBundleID || hostBundleID.contains(low) || low.contains(hostBundleID)
        }
        
        // 1. 优先检查 ProvisioningProfiles/ 目录下最新导出的 Gnoix 官方描述文件
        if let docsDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let possibleFiles = [
                docsDir.appendingPathComponent("ProvisioningProfiles/Gnoix_latest.mobileprovision"),
                docsDir.appendingPathComponent("ProvisioningProfiles/Gnoix.mobileprovision")
            ]
            for fileURL in possibleFiles where fm.fileExists(atPath: fileURL.path) {
                if let data = try? Data(contentsOf: fileURL),
                   let plistData = extractPlistFromMobileProvision(data),
                   let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any],
                   isMatchingHost(plist: plist) {
                    let cert = parseMobileProvision(data: data)
                    if let exp = cert.expirationDate, exp > Date() {
                        return cert
                    }
                }
            }
        }
        
        // 2. 检查 outputDir/embedded.mobileprovision (必须严格匹配宿主)
        let outputDir = getOutputIPADirectory()
        let provisionURL = outputDir.appendingPathComponent("embedded.mobileprovision")
        if fm.fileExists(atPath: provisionURL.path),
           let data = try? Data(contentsOf: provisionURL),
           let plistData = extractPlistFromMobileProvision(data),
           let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any],
           isMatchingHost(plist: plist) {
            return parseMobileProvision(data: data)
        }
        
        return nil
    }
    
    /// 从当前 App 的 mobileprovision 中提取注册的设备硬件 UDID 列表
    public func getProvisionedDeviceUDIDs() -> [String] {
        let possibleURLs = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
        ].compactMap { $0 }
        
        for url in possibleURLs {
            if FileManager.default.fileExists(atPath: url.path),
               let data = try? Data(contentsOf: url),
               let plistData = extractPlistFromMobileProvision(data),
               let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any],
               let devices = plist["ProvisionedDevices"] as? [String],
               !devices.isEmpty {
                return devices.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            }
        }
        return []
    }
    
    /// 从当前 App 的 mobileprovision 中获取当前运行设备最可能的硬件 UDID
    public func getCurrentDeviceUDIDFromProvision() -> String? {
        return getProvisionedDeviceUDIDs().first
    }
    
    /// 从当前宿主 App 的 mobileprovision 中直接提取真实的 Apple 开发者 Team ID (如 VX8N6X9T3K)
    public func getCurrentAppTeamIdentifier() -> String? {
        cacheLock.lock()
        if cachedAppTeamIDLoaded {
            let cached = cachedAppTeamID
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        var resolved: String? = nil
        let possibleURLs = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
        ].compactMap { $0 }
        
        for url in possibleURLs {
            if FileManager.default.fileExists(atPath: url.path),
               let data = try? Data(contentsOf: url),
               let plistData = extractPlistFromMobileProvision(data),
               let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any],
               let teamIDs = plist["TeamIdentifier"] as? [String],
               let firstID = teamIDs.first, !firstID.isEmpty {
                resolved = firstID
                break
            }
        }
        cacheLock.lock()
        cachedAppTeamIDLoaded = true
        cachedAppTeamID = resolved
        cacheLock.unlock()
        return resolved
    }
    
    /// 从 .mobileprovision 二进制数据中解码 plist 并提取证书与团队信息
    public func parseMobileProvision(data: Data) -> AppleCertInfo {
        // .mobileprovision 是经过 ASN.1 / CMS 签名的容器，实际 plist 嵌入在其中
        guard let plistData = extractPlistFromMobileProvision(data) else {
            return AppleCertInfo(certificateName: "无法提取描述文件内容")
        }
        
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else {
            return AppleCertInfo(certificateName: "无法解析描述文件属性列表")
        }
        
        let profileName = plist["Name"] as? String ?? "未命名 Profile"
        let teamID = (plist["TeamIdentifier"] as? [String])?.first ?? "未知"
        let teamName = plist["TeamName"] as? String
        let uuid = plist["UUID"] as? String
        let creationDate = plist["CreationDate"] as? Date
        let expirationDate = plist["ExpirationDate"] as? Date
        let deviceCount = (plist["ProvisionedDevices"] as? [String])?.count ?? 0
        
        var certSHA1: String? = nil
        if let certDatas = plist["DeveloperCertificates"] as? [Data], let firstCert = certDatas.first {
            let digest = Insecure.SHA1.hash(data: firstCert)
            certSHA1 = digest.map { String(format: "%02X", $0) }.joined()
        }
        
        return AppleCertInfo(
            certificateName: profileName,
            teamID: teamID,
            teamName: teamName,
            profileUUID: uuid,
            expirationDate: expirationDate,
            creationDate: creationDate,
            provisionedDeviceCount: deviceCount,
            fingerprint: certSHA1
        )
    }
    
    /// 从签名容器中提取明文 plist 数据
    public func extractPlistFromMobileProvision(_ data: Data) -> Data? {
        // 寻找 <?xml 开头与 </plist> 结尾
        guard let xmlStart = "<?xml".data(using: .utf8),
              let plistEnd = "</plist>".data(using: .utf8) else {
            return nil
        }
        
        guard let startRange = data.range(of: xmlStart),
              let endRange = data.range(of: plistEnd, options: .backwards, in: startRange.lowerBound..<data.count) else {
            return nil
        }
        
        let length = endRange.upperBound - startRange.lowerBound
        return data.subdata(in: startRange.lowerBound..<(startRange.lowerBound + length))
    }
    
    /// 获取当前沙盒中备用的新签名安装包目录 (持久化保存至 Application Support，防止系统自动清理缓存)
    public func getOutputIPADirectory() -> URL {
        let fileManager = FileManager.default
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let signDir = appSupport.appendingPathComponent("AutoSignOutput", isDirectory: true)
        if !fileManager.fileExists(atPath: signDir.path) {
            try? fileManager.createDirectory(at: signDir, withIntermediateDirectories: true, attributes: nil)
        }
        return signDir
    }
    
    /// 准备重签包并注入最新描述文件
    public func prepareSignedPackage(newProvisionData: Data) throws -> URL {
        let outputDir = getOutputIPADirectory()
        let targetProvisionURL = outputDir.appendingPathComponent("embedded.mobileprovision")
        try newProvisionData.write(to: targetProvisionURL)
        invalidateHostCertificateInfoCache()
        return targetProvisionURL
    }
    
    /// 获取当前宿主 App 内置或沙盒中已有的有效 embedded.mobileprovision 原始二进制
    public func loadHostEmbeddedProvisionData() -> Data? {
        let fm = FileManager.default
        let possibleURLs = [
            getOutputIPADirectory().appendingPathComponent("embedded.mobileprovision"),
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
        ].compactMap { $0 }
        
        for url in possibleURLs where fm.fileExists(atPath: url.path) {
            if let data = try? Data(contentsOf: url), !data.isEmpty {
                return data
            }
        }
        return nil
    }

    // MARK: - 通用描述文件元数据解析（不依赖 ProvisionedDevices，兼容开发/分发/企业描述文件）

    public struct ProvisionProfileMetadata {
        public let teamID: String
        public let expirationDate: Date?
        public let bundleIDPattern: String
        public let isWildcard: Bool
        public let hasVPN: Bool
        public let appDisplayName: String
        public let certSHA1s: [String]
    }

    nonisolated public static func parseProvisionMetadata(from data: Data) -> ProvisionProfileMetadata? {
        guard let xmlStart = "<?xml".data(using: .utf8),
              let plistEnd = "</plist>".data(using: .utf8),
              let startRange = data.range(of: xmlStart),
              let endRange = data.range(of: plistEnd, options: .backwards, in: startRange.lowerBound..<data.count) else {
            return nil
        }
        let plistData = data.subdata(in: startRange.lowerBound..<endRange.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let appID = entitlements["application-identifier"] as? String,
              let dotIndex = appID.firstIndex(of: ".") else {
            return nil
        }
        let bundleIDPattern = String(appID[appID.index(after: dotIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        let teamID = ((plist["TeamIdentifier"] as? [String])?.first ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let expirationDate = plist["ExpirationDate"] as? Date
        var rawAppName = (plist["AppIDName"] as? String) ?? (plist["Name"] as? String) ?? ""
        rawAppName = rawAppName.replacingOccurrences(of: "iOS Team Provisioning Profile: ", with: "")
        if rawAppName.hasPrefix("XC ") {
            rawAppName = String(rawAppName.dropFirst(3))
        }
        rawAppName = rawAppName.trimmingCharacters(in: .whitespacesAndNewlines)
        let certSHA1s: [String] = (plist["DeveloperCertificates"] as? [Data] ?? []).map { certData in
            Insecure.SHA1.hash(data: certData).map { String(format: "%02x", $0) }.joined().lowercased()
        }
        return ProvisionProfileMetadata(
            teamID: teamID,
            expirationDate: expirationDate,
            bundleIDPattern: bundleIDPattern,
            isWildcard: bundleIDPattern.contains("*"),
            hasVPN: entitlementsHaveVPNPermission(entitlements),
            appDisplayName: rawAppName.isEmpty ? bundleIDPattern : rawAppName,
            certSHA1s: certSHA1s
        )
    }

    nonisolated public static func provisionAppID(_ profilePattern: String, matches bundleID: String) -> Bool {
        let pattern = profilePattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if pattern == "*" { return true }
        if pattern.hasSuffix("*") {
            let prefix = String(pattern.dropLast())
            return bundleID.lowercased().hasPrefix(prefix.lowercased())
        }
        return pattern.caseInsensitiveCompare(bundleID) == .orderedSame
    }

    nonisolated private static func entitlementsHaveVPNPermission(_ entitlements: [String: Any]) -> Bool {
        if let providers = entitlements["com.apple.developer.networking.networkextension"] as? [String] {
            if providers.contains(where: {
                let lower = $0.lowercased()
                return lower == "packet-tunnel-provider" || lower == "packet-tunnel-provider-systemextension"
            }) {
                return true
            }
        }
        return false
    }
}
