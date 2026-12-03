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
    
    private init() {}
    
    public func invalidateCertCache() {
        cachedCertKey = ""
        cachedCertInfo = nil
    }
    
    // MARK: - 自定义本地证书存储目录
    private func getCustomCertDirectory() -> URL {
        let fileManager = FileManager.default
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = appSupport.appendingPathComponent("CustomCerts", isDirectory: true)
        if !fileManager.fileExists(atPath: dir.path) {
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        }
        return dir
    }
    
    public var customP12URL: URL {
        getCustomCertDirectory().appendingPathComponent("CustomCert.p12")
    }
    
    public var customProvisionURL: URL {
        getCustomCertDirectory().appendingPathComponent("custom.mobileprovision")
    }
    
    /// 是否为 1 年长期独立定制证书 (只有用户主动导入有效 P12 私钥和描述文件，且有效期 > 30 天)
    public var isOneYearCustomCertificate: Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: customP12URL.path) && fm.fileExists(atPath: customProvisionURL.path) {
            if let data = try? Data(contentsOf: customProvisionURL) {
                let cert = parseMobileProvision(data: data)
                return cert.daysRemaining > 30
            }
        }
        return false
    }
    
    /// 是否持有签名私钥 P12
    public func hasCustomPrivateKeyP12() -> Bool {
        return FileManager.default.fileExists(atPath: customP12URL.path)
    }

    /// 获取当前有效的用户导入证书路径 (P12 路径、描述文件路径、私钥密码)
    public func getActiveCustomSigningCredentials() -> (p12Path: String, provisionPath: String, password: String)? {
        let fm = FileManager.default
        let pass = SecureStore.value(for: "custom_p12_password") ?? ""
        if fm.fileExists(atPath: customP12URL.path) && fm.fileExists(atPath: customProvisionURL.path) {
            return (customP12URL.path, customProvisionURL.path, pass)
        }
        return nil
    }

    /// 是否具备用户主动导入的独立定制证书
    public func hasCustomCertificate() -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: customP12URL.path) && fm.fileExists(atPath: customProvisionURL.path)
    }
    
    /// 是否持有任何描述文件
    public func hasAnyCertificateProfile() -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: customProvisionURL.path) { return true }
        let embedded = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
            ?? Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
        return fm.fileExists(atPath: embedded.path)
    }
    
    /// 自动从 App Bundle 或已注入系统生效的凭据中采纳当前运行的真实 embedded.mobileprovision
    @discardableResult
    public func autoAdoptEmbeddedProvisionIfAvailable() -> AppleCertInfo? {
        let fm = FileManager.default
        // 1. 若沙盒已有用户主动导入的 custom.mobileprovision 且未过期，优先保护
        if fm.fileExists(atPath: customP12URL.path),
           fm.fileExists(atPath: customProvisionURL.path),
           let data = try? Data(contentsOf: customProvisionURL) {
            let cert = parseMobileProvision(data: data)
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
        
        // B. 已成功通过 misagent 注入 iOS 系统并生效的续签描述文件 (仅当真实注入成功后写入 AutoSignOutput)
        let outputDir = getOutputIPADirectory()
        let injectedURL = outputDir.appendingPathComponent("embedded.mobileprovision")
        if fm.fileExists(atPath: injectedURL.path), let data = try? Data(contentsOf: injectedURL) {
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
    
    /// 获取已导入的本地证书信息
    public func getCustomCertificateInfo() -> AppleCertInfo? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: customProvisionURL.path),
              fm.fileExists(atPath: customP12URL.path),
              let data = try? Data(contentsOf: customProvisionURL) else {
            return nil
        }
        var info = parseMobileProvision(data: data)
        info.certificateName = "已导入独立证书: \(info.certificateName)"
        return info
    }
    
    /// 保存并导入本地独立 P12 证书与描述文件 (全自动无感兼容现代 OpenSSL 3 AES-256-CBC 格式)
    public func saveCustomCertificate(p12Data: Data, password: String, provisionData: Data) throws -> AppleCertInfo {
        let cleanPass = password.trimmingCharacters(in: .whitespacesAndNewlines)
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
                        status = SecPKCS12Import(workingP12Data as CFData, [kSecImportExportPassphrase as String: "password"] as CFDictionary, &items)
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
        
        // 2. 写入沙盒 (保存已转换好的高兼容性 P12，使后续所有签名引擎均能 100% 秒读)
        try workingP12Data.write(to: customP12URL, options: .atomic)
        try provisionData.write(to: customProvisionURL, options: .atomic)
        SecureStore.set(password, for: "custom_p12_password")
        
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
    
    /// 移除已导入的本地独立证书
    public func removeCustomCertificate() {
        let fm = FileManager.default
        try? fm.removeItem(at: customP12URL)
        try? fm.removeItem(at: customProvisionURL)
        SecureStore.removeValue(for: "custom_p12_password")
    }

    /// 解析当前 App 的证书信息（必须严格读取软件正在生效使用的真实描述文件信息）
    public func inspectCurrentAppCertificate() -> AppleCertInfo {
        // 1. 绝对优先：用户导入的本地独立 P12 与描述文件
        if let customInfo = getCustomCertificateInfo() {
            return customInfo
        }
        
        let fm = FileManager.default
        var candidateCerts: [AppleCertInfo] = []
        
        // A. App Bundle 内置描述文件
        let possibleURLs = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
        ].compactMap { $0 }
        
        for profileURL in possibleURLs where fm.fileExists(atPath: profileURL.path) {
            if let data = try? Data(contentsOf: profileURL) {
                let info = parseMobileProvision(data: data)
                candidateCerts.append(info)
            }
        }
        
        // B. 已成功通过 misagent 注入 iOS 系统并生效的续签描述文件
        let outputDir = getOutputIPADirectory()
        let injectedURL = outputDir.appendingPathComponent("embedded.mobileprovision")
        if fm.fileExists(atPath: injectedURL.path), let data = try? Data(contentsOf: injectedURL) {
            let info = parseMobileProvision(data: data)
            if let exp = info.expirationDate, exp > Date() {
                candidateCerts.append(info)
            }
        }
        
        if let best = candidateCerts.sorted(by: { ($0.expirationDate ?? .distantPast) > ($1.expirationDate ?? .distantPast) }).first {
            var info = best
            if info.daysRemaining > 30 {
                info.certificateName = "1 年定制证书: \(info.certificateName)"
            } else {
                info.certificateName = "Apple ID 签 (\(info.daysRemaining)天): \(info.certificateName)"
            }
            return info
        }
        
        return AppleCertInfo(certificateName: "无内置描述文件(可能是模拟器或调试模式)")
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
                return firstID
            }
        }
        return nil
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
}
