import Foundation
import GnoixPluginKit
import Security
import Darwin

/// `SecIdentityCreate` 虽然自 iOS 11.2 起就存在于 Security.framework，
/// 但直到 iOS 26 SDK 才在 iPhoneOS 的公开头文件里声明。
/// CI 使用 Xcode 16.4 / iOS 18.5 SDK，直接调用会报 "cannot find in scope"。
/// 这里改为运行时 dlsym 获取符号：旧 SDK 能编译，新老系统都能正常调用。
private typealias SecIdentityCreateFunction =
    @convention(c) (CFAllocator?, SecCertificate, SecKey) -> Unmanaged<SecIdentity>?

private let gnoixSecIdentityCreateFunction: SecIdentityCreateFunction? = {
    guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
          let symbol = dlsym(handle, "SecIdentityCreate") else {
        return nil
    }
    return unsafeBitCast(symbol, to: SecIdentityCreateFunction.self)
}()

/// 设备配对文件模型 (.mobiledevicepairing / .plist)
public struct PairingFile: Codable, Equatable {
    /// 目标设备 UDID
    public var udid: String
    
    /// 系统 BUID
    public var systemBUID: String?
    
    /// 主机 ID (HostID / UUID)
    public var hostID: String?
    
    /// 主机公钥证书数据 (DER X.509)
    public var hostCertificateData: Data?
    
    /// 主机私钥数据 (DER RSA)
    public var hostPrivateKeyData: Data?
    
    /// 设备公钥证书数据 (DER X.509)
    public var deviceCertificateData: Data?
    
    /// 根证书数据 (DER X.509)
    public var rootCertificateData: Data?
    
    /// 原始配对文件完整二进制/XML数据 (保证向 Minimuxer 提供 100% 原始字段)
    public var rawData: Data?
    
    /// 托管数据包 (EscrowBag) - Wi-Fi 局域网同步/握手必需
    public var escrowBagData: Data?
    
    /// 设备无线网卡 MAC 地址 - Wi-Fi 局域网校验必需
    public var wifiMACAddress: String?
    
    /// 根私钥数据
    public var rootPrivateKeyData: Data?
    
    /// iOS 17+ RemotePairing 标识与密钥
    public var altIRKData: Data?
    public var remoteIdentifier: String?
    public var ed25519PublicKeyData: Data?
    public var ed25519PrivateKeyData: Data?
    public var isRemotePairing: Bool
    
    /// 凭证摘要
    public var deviceCertSummary: String?
    
    /// 导入时间
    public var importedDate: Date
    
    /// 原始文件路径 (沙盒内存储)
    public var localFilePath: String?
    
    public init(
        udid: String,
        systemBUID: String? = nil,
        hostID: String? = nil,
        hostCertificateData: Data? = nil,
        hostPrivateKeyData: Data? = nil,
        deviceCertificateData: Data? = nil,
        rootCertificateData: Data? = nil,
        rawData: Data? = nil,
        escrowBagData: Data? = nil,
        wifiMACAddress: String? = nil,
        rootPrivateKeyData: Data? = nil,
        altIRKData: Data? = nil,
        remoteIdentifier: String? = nil,
        ed25519PublicKeyData: Data? = nil,
        ed25519PrivateKeyData: Data? = nil,
        isRemotePairing: Bool = false,
        deviceCertSummary: String? = nil,
        importedDate: Date = Date(),
        localFilePath: String? = nil
    ) {
        self.udid = udid
        self.systemBUID = systemBUID
        self.hostID = hostID
        self.hostCertificateData = hostCertificateData
        self.hostPrivateKeyData = hostPrivateKeyData
        self.deviceCertificateData = deviceCertificateData
        self.rootCertificateData = rootCertificateData
        self.rawData = rawData
        self.escrowBagData = escrowBagData
        self.wifiMACAddress = wifiMACAddress
        self.rootPrivateKeyData = rootPrivateKeyData
        self.altIRKData = altIRKData
        self.remoteIdentifier = remoteIdentifier
        self.ed25519PublicKeyData = ed25519PublicKeyData
        self.ed25519PrivateKeyData = ed25519PrivateKeyData
        self.isRemotePairing = isRemotePairing
        self.deviceCertSummary = deviceCertSummary
        self.importedDate = importedDate
        self.localFilePath = localFilePath
    }
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.udid = try container.decode(String.self, forKey: .udid)
        self.systemBUID = try container.decodeIfPresent(String.self, forKey: .systemBUID)
        self.hostID = try container.decodeIfPresent(String.self, forKey: .hostID)
        self.hostCertificateData = try container.decodeIfPresent(Data.self, forKey: .hostCertificateData)
        self.hostPrivateKeyData = try container.decodeIfPresent(Data.self, forKey: .hostPrivateKeyData)
        self.deviceCertificateData = try container.decodeIfPresent(Data.self, forKey: .deviceCertificateData)
        self.rootCertificateData = try container.decodeIfPresent(Data.self, forKey: .rootCertificateData)
        self.deviceCertSummary = try container.decodeIfPresent(String.self, forKey: .deviceCertSummary)
        self.importedDate = try container.decode(Date.self, forKey: .importedDate)
        self.localFilePath = try container.decodeIfPresent(String.self, forKey: .localFilePath)
        
        var raw = try container.decodeIfPresent(Data.self, forKey: .rawData)
        var eb = try container.decodeIfPresent(Data.self, forKey: .escrowBagData)
        var mac = try container.decodeIfPresent(String.self, forKey: .wifiMACAddress)
        var rk = try container.decodeIfPresent(Data.self, forKey: .rootPrivateKeyData)
        var irk = try container.decodeIfPresent(Data.self, forKey: .altIRKData)
        var rIdent = try container.decodeIfPresent(String.self, forKey: .remoteIdentifier)
        var pubKey = try container.decodeIfPresent(Data.self, forKey: .ed25519PublicKeyData)
        var privKey = try container.decodeIfPresent(Data.self, forKey: .ed25519PrivateKeyData)
        let isRemote = try container.decodeIfPresent(Bool.self, forKey: .isRemotePairing) ?? false
        
        // 自动恢复：若 rawData 缺失，尝试从沙盒 Application Support 重新装载原始文件
        if raw == nil {
            if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                let fileURL = appSupport.appendingPathComponent("PairingFiles/\(udid).mobiledevicepairing")
                if let diskData = try? Data(contentsOf: fileURL) {
                    raw = diskData
                    if let plist = try? PropertyListSerialization.propertyList(from: diskData, options: [], format: nil) as? [String: Any] {
                        if eb == nil { eb = plist["EscrowBag"] as? Data }
                        if mac == nil { mac = plist["WiFiMACAddress"] as? String }
                        if rk == nil { rk = plist["RootPrivateKey"] as? Data }
                        if irk == nil { irk = plist["alt_irk"] as? Data }
                        if rIdent == nil { rIdent = plist["identifier"] as? String }
                        if pubKey == nil { pubKey = plist["public_key"] as? Data }
                        if privKey == nil { privKey = plist["private_key"] as? Data }
                    }
                }
            }
        }
        
        self.rawData = raw
        self.escrowBagData = eb
        self.wifiMACAddress = mac
        self.rootPrivateKeyData = rk
        self.altIRKData = irk
        self.remoteIdentifier = rIdent
        self.ed25519PublicKeyData = pubKey
        self.ed25519PrivateKeyData = privKey
        self.isRemotePairing = isRemote || (irk != nil || pubKey != nil || privKey != nil)
    }
    
    /// 是否具备免电脑安装所需的完整 TLS / RemotePairing 凭证
    public var hasValidCredentials: Bool {
        return hasRemotePairingCredentials || hasLockdownCredentials
    }
    
    /// 是否包含传统 Lockdown / Minimuxer 所需的双向 TLS 证书凭证 (HostCertificate + HostPrivateKey)
    public var hasLockdownCredentials: Bool {
        if hostCertificateData != nil && hostPrivateKeyData != nil {
            return true
        }
        if let raw = rawData,
           let plist = (try? PropertyListSerialization.propertyList(from: raw, options: [], format: nil)) as? [String: Any] {
            return plist["HostCertificate"] != nil && plist["HostPrivateKey"] != nil
        }
        return false
    }
    
    /// 是否包含 iOS 17+ RemotePairing (CDTunnel / RSD) 无线配对凭证
    public var hasRemotePairingCredentials: Bool {
        if isRemotePairing || ed25519PrivateKeyData != nil || altIRKData != nil {
            return true
        }
        if let raw = rawData,
           let plist = (try? PropertyListSerialization.propertyList(from: raw, options: [], format: nil)) as? [String: Any] {
            return plist["private_key"] != nil || plist["alt_irk"] != nil
        }
        return false
    }
    
    /// 将 PEM 字符串（如 idevicepair 导出的 -----BEGIN CERTIFICATE-----）自动转换为纯 DER 二进制数据
    public static func normalizeToDER(data: Data) -> Data {
        guard let string = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) else {
            return data
        }
        
        if string.contains("-----BEGIN") {
            let lines = string.components(separatedBy: .newlines)
            let base64Lines = lines.filter { line in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmed.isEmpty && !trimmed.hasPrefix("-----")
            }
            let cleanBase64 = base64Lines.joined()
            if let derData = Data(base64Encoded: cleanBase64) {
                return derData
            }
        }
        
        return data
    }
    
    /// 从 PKCS#8 PrivateKeyInfo 结构中精准提取 iOS SecKey 所需的 PKCS#1 RSAPrivateKey
    public static func extractPKCS1FromPKCS8(data: Data) -> Data {
        // RSA Encryption OID: 1.2.840.113549.1.1.1 (0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01)
        let rsaOID = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01])
        guard let oidRange = data.range(of: rsaOID) else {
            return data
        }
        
        // 在 OID 之后寻找 OCTET STRING tag (0x04)
        guard let octetIndex = data[oidRange.upperBound...].firstIndex(of: 0x04) else {
            return data
        }
        
        let lengthStartIndex = octetIndex + 1
        guard lengthStartIndex < data.count else { return data }
        
        let firstLenByte = data[lengthStartIndex]
        var start = lengthStartIndex + 1
        if (firstLenByte & 0x80) != 0 {
            let numLenBytes = Int(firstLenByte & 0x7F)
            start += numLenBytes
        }
        
        guard start < data.count else { return data }
        let innerData = data[start...]
        
        // 校验内部结构是否以 SEQUENCE (0x30) 开头
        if innerData.first == 0x30 {
            return Data(innerData)
        }
        
        return data
    }
    
    /// 从文件数据与文件名解析配对文件
    public static func parse(from data: Data, fileName: String? = nil, customUDID: String? = nil) throws -> PairingFile {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            throw NSError(domain: "PairingFileError", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法解析配对文件：不是合法的 PropertyList 格式"])
        }
        
        // 1. 判定是否为 iOS 17+ RemotePairing 格式
        let hasRemoteKeys = plist["alt_irk"] != nil || plist["public_key"] != nil || plist["private_key"] != nil
        
        // 2. 多种可能的 UDID 字段匹配 (按优先级由高到低，无任何硬编码)
        var resolvedUDID: String? = nil
        
        // 优先级 1: 用户显式传入指定的 UDID
        if let custom = customUDID?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            resolvedUDID = custom
        }
        
        // 优先级 2: 如果文件名是合法的 UDID 格式（例如 00008103-0004495C26F1001E.plist），使用文件名作为真实 UDID
        if resolvedUDID == nil, let fileName = fileName {
            let baseName = (fileName as NSString).deletingPathExtension
            if isValidUDIDFormat(baseName) {
                resolvedUDID = baseName
            }
        }
        
        // 优先级 3: 从 plist 属性字典内提取标准硬件 UDID
        if resolvedUDID == nil {
            let possibleUDIDKeys = ["UDID", "UniqueDeviceID", "DeviceUDID", "DeviceID", "SerialNumber"]
            for key in possibleUDIDKeys {
                if let val = plist[key] as? String, !val.isEmpty, isValidUDIDFormat(val) {
                    resolvedUDID = val
                    break
                }
            }
        }
        
        // 优先级 4: 若配对文件为精简远程密钥对（如仅含 public_key/private_key），自动从爱思/自签安装的当前 App 描述文件中提取该设备的真实硬件 UDID
        if resolvedUDID == nil {
            if let currentUDID = SigningEngine.shared.getCurrentDeviceUDIDFromProvision() {
                resolvedUDID = currentUDID
                NSLog("[PairingFile] 从当前安装环境描述文件中自动匹配硬件 UDID: %@", currentUDID)
            }
        }
        
        // 优先级 5: 若上述均无，回退至会话 identifier，绝不硬编码任何具体设备
        let finalUDID = resolvedUDID ?? (plist["identifier"] as? String) ?? "未绑定设备UDID"
        
        // 3. 检查沙盒历史配对记录并进行字段合并
        var mergedDict = plist
        
        // 3.2 检查沙盒是否已有历史配对记录并进行自动合并
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let fileURL = appSupport.appendingPathComponent("PairingFiles/\(finalUDID).mobiledevicepairing")
            if let existingData = try? Data(contentsOf: fileURL),
               let existingPlist = (try? PropertyListSerialization.propertyList(from: existingData, options: [], format: nil)) as? [String: Any] {
                for (k, v) in existingPlist {
                    if mergedDict[k] == nil {
                        mergedDict[k] = v
                    }
                }
                NSLog("[PairingFile] 已将历史配对字段与新导入字段合并，总键数: %d", mergedDict.count)
            }
        }
        
        // 确保 UDID 正确写入字典
        if mergedDict["UDID"] == nil {
            mergedDict["UDID"] = finalUDID
        }
        
        // 4. 提取系统与主机标识
        let systemBUID = mergedDict["SystemBUID"] as? String
        let hostID = (mergedDict["HostID"] as? String) ?? (mergedDict["HostId"] as? String) ?? UUID().uuidString
        let remoteIdent = mergedDict["identifier"] as? String
        
        // 5. 提取证书与密钥数据并自动做 PEM/String -> DER 二进制规范化处理 (Lockdown)
        func extractCertData(from val: Any?) -> Data? {
            if let d = val as? Data { return normalizeToDER(data: d) }
            if let s = val as? String, let d = s.data(using: .utf8) { return normalizeToDER(data: d) }
            return nil
        }
        let hostCert = extractCertData(from: mergedDict["HostCertificate"])
        let hostKey = extractCertData(from: mergedDict["HostPrivateKey"])
        let deviceCert = extractCertData(from: mergedDict["DeviceCertificate"])
        let rootCert = extractCertData(from: mergedDict["RootCertificate"])
        let escrowBag = mergedDict["EscrowBag"] as? Data ?? (mergedDict["EscrowBag"] as? String)?.data(using: .utf8)
        let wifiMAC = mergedDict["WiFiMACAddress"] as? String
        let rootKey = extractCertData(from: mergedDict["RootPrivateKey"])
        
        // 6. 提取 iOS 17+ RemotePairing 密钥
        let altIRK = mergedDict["alt_irk"] as? Data
        let pubKey = mergedDict["public_key"] as? Data
        let privKey = mergedDict["private_key"] as? Data
        let isRemote = hasRemoteKeys || (altIRK != nil || pubKey != nil || privKey != nil)
        
        var certSummary: String? = nil
        if isRemote && hostCert != nil && hostKey != nil {
            certSummary = "双协议完全配对就绪 (Lockdown 双向证书 + iOS 17 RemotePairing CDTunnel 隧道)"
        } else if isRemote {
            certSummary = "iOS 17+ 远程配对凭证 (RemotePairing / CDTunnel 就绪)"
        } else if let hc = hostCert, let hk = hostKey {
            let wifiNote = wifiMAC != nil ? " + Wi-Fi(\(wifiMAC!))" : ""
            certSummary = "双向 TLS 认证就绪 (证书 \(hc.count)B, 密钥 \(hk.count)B\(wifiNote))"
        } else if let dc = deviceCert {
            certSummary = "设备证书 (\(dc.count) 字节)"
        } else {
            certSummary = "基础配对记录"
        }
        
        // 7. 将完整的合并配对文件持久化保存到沙盒 Application Support 目录
        let finalData: Data = (try? PropertyListSerialization.data(fromPropertyList: mergedDict, format: .xml, options: 0)) ?? data
        var savedPath: String? = nil
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let dir = appSupport.appendingPathComponent("PairingFiles", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
            let fileURL = dir.appendingPathComponent("\(finalUDID).mobiledevicepairing")
            try? finalData.write(to: fileURL)
            savedPath = fileURL.path
        }
        
        return PairingFile(
            udid: finalUDID,
            systemBUID: systemBUID,
            hostID: hostID,
            hostCertificateData: hostCert,
            hostPrivateKeyData: hostKey,
            deviceCertificateData: deviceCert,
            rootCertificateData: rootCert,
            rawData: finalData,
            escrowBagData: escrowBag,
            wifiMACAddress: wifiMAC,
            rootPrivateKeyData: rootKey,
            altIRKData: altIRK,
            remoteIdentifier: remoteIdent,
            ed25519PublicKeyData: pubKey,
            ed25519PrivateKeyData: privKey,
            isRemotePairing: isRemote,
            deviceCertSummary: certSummary,
            importedDate: Date(),
            localFilePath: savedPath
        )
    }
    
    /// 从当前配对文件的主机证书与私钥构建用于 TLS 客户端双向认证的 SecIdentityRef
    public func createSecIdentity() -> SecIdentity? {
        guard let rawCert = hostCertificateData, let rawKey = hostPrivateKeyData else {
            return nil
        }
        
        // 1. 规范化 DER 数据 (剥离 PEM 标头)
        let hostCertDER = PairingFile.normalizeToDER(data: rawCert)
        let hostKeyDER = PairingFile.normalizeToDER(data: rawKey)
        
        // 2. 从 PKCS#8 包装提取底层 PKCS#1 RSAPrivateKey
        let pkcs1KeyDER = PairingFile.extractPKCS1FromPKCS8(data: hostKeyDER)
        
        // 3. 构建 SecCertificateRef
        guard let cert = SecCertificateCreateWithData(nil, hostCertDER as CFData) else {
            return nil
        }
        
        // 4. 构建 SecKeyRef (指定 RSA 私钥类型)
        var keyError: Unmanaged<CFError>?
        let secKeyAttrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate
        ]
        
        guard let secKey = SecKeyCreateWithData(pkcs1KeyDER as CFData, secKeyAttrs as CFDictionary, &keyError) else {
            return nil
        }
        
        // 5. 优先使用 iOS 11.2+ 原生 SecIdentityCreate 直接生成内存 SecIdentity
        if let createIdentity = gnoixSecIdentityCreateFunction,
           let identity = createIdentity(kCFAllocatorDefault, cert, secKey)?.takeRetainedValue() {
            return identity
        }
        
        // 6. 兜底方案：注册至 Keychain 并查询 SecIdentity
        let keyTag = "cn.oily.Gnoix.lockdown.key.\(udid)".data(using: .utf8)!
        let delKeyQuery: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keyTag
        ]
        SecItemDelete(delKeyQuery as CFDictionary)
        
        let addKeyRefQuery: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecValueRef as String: secKey,
            kSecAttrApplicationTag as String: keyTag,
            kSecAttrIsPermanent as String: true
        ]
        SecItemAdd(addKeyRefQuery as CFDictionary, nil)
        
        let delCertQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: cert
        ]
        SecItemDelete(delCertQuery as CFDictionary)
        
        let certAttrs: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: cert
        ]
        SecItemAdd(certAttrs as CFDictionary, nil)
        
        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecReturnRef as String: true,
            kSecMatchItemList as String: [cert]
        ]
        var newItem: CFTypeRef?
        if SecItemCopyMatching(matchQuery as CFDictionary, &newItem) == errSecSuccess,
           let newId = newItem {
            return (newId as! SecIdentity)
        }
        
        return nil
    }
    
    /// 校验是否符合 iOS UDID 格式 (如 25 位短横线或 40 位十六进制)
    public static func isValidUDIDFormat(_ str: String) -> Bool {
        let clean = str.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.count == 25 && clean.contains("-") {
            return true
        }
        if clean.count == 40 {
            return true
        }
        return false
    }
    
    /// 更新当前配对文件所绑定的设备 UDID 并返回新副本
    public func updatingUDID(_ newUDID: String) -> PairingFile {
        var merged = (try? PropertyListSerialization.propertyList(from: rawData ?? Data(), options: [], format: nil) as? [String: Any]) ?? [:]
        merged["UDID"] = newUDID
        let updatedData = (try? PropertyListSerialization.data(fromPropertyList: merged, format: .xml, options: 0)) ?? rawData
        
        return PairingFile(
            udid: newUDID,
            systemBUID: self.systemBUID,
            hostID: self.hostID,
            hostCertificateData: self.hostCertificateData,
            hostPrivateKeyData: self.hostPrivateKeyData,
            deviceCertificateData: self.deviceCertificateData,
            rootCertificateData: self.rootCertificateData,
            rawData: updatedData,
            escrowBagData: self.escrowBagData,
            wifiMACAddress: self.wifiMACAddress,
            rootPrivateKeyData: self.rootPrivateKeyData,
            altIRKData: self.altIRKData,
            remoteIdentifier: self.remoteIdentifier,
            ed25519PublicKeyData: self.ed25519PublicKeyData,
            ed25519PrivateKeyData: self.ed25519PrivateKeyData,
            isRemotePairing: self.isRemotePairing,
            deviceCertSummary: self.deviceCertSummary,
            importedDate: self.importedDate,
            localFilePath: self.localFilePath
        )
    }
    
    /// 生成标准 xml 格式的配对文件数据，供导出为 <UDID>.plist
    public func generateExportData() throws -> Data {
        if let raw = rawData {
            if var dict = try? PropertyListSerialization.propertyList(from: raw, options: .mutableContainersAndLeaves, format: nil) as? [String: Any] {
                dict["UDID"] = self.udid
                if let updated = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) {
                    return updated
                }
            }
            return raw
        }
        
        var dict: [String: Any] = [:]
        dict["UDID"] = self.udid
        if let b = systemBUID { dict["SystemBUID"] = b }
        if let h = hostID { dict["HostID"] = h }
        if let c = hostCertificateData { dict["HostCertificate"] = c }
        if let k = hostPrivateKeyData { dict["HostPrivateKey"] = k }
        if let d = deviceCertificateData { dict["DeviceCertificate"] = d }
        if let r = rootCertificateData { dict["RootCertificate"] = r }
        if let e = escrowBagData { dict["EscrowBag"] = e }
        if let w = wifiMACAddress { dict["WiFiMACAddress"] = w }
        if let rk = rootPrivateKeyData { dict["RootPrivateKey"] = rk }
        if let alt = altIRKData { dict["alt_irk"] = alt }
        if let rem = remoteIdentifier { dict["remote_identifier"] = rem }
        if let pub = ed25519PublicKeyData { dict["public_key"] = pub }
        if let priv = ed25519PrivateKeyData { dict["private_key"] = priv }
        
        return try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }
}
