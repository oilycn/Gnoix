import Foundation
import Security
import Darwin
import Network

/// 本地 Lockdown 与免电脑安装客户端
/// 通过本地 62078 端口 (支持本地回环 VPN / Wi-Fi 同步) 与系统的 lockdownd、com.apple.afc 及 com.apple.mobile.installation_proxy 服务通信，
/// 实现将已签名的 IPA 真正写入 iOS SpringBoard 桌面。
private final class LockdownInstallProgressBox {
    var maxPercent: Double = 0
}

public final class LockdownInstallationClient {
    public static let shared = LockdownInstallationClient()
    
    public init() {}

    /// 旧版 Lockdown 连接使用 Stream + RunLoop，必须在独立串行队列执行，
    /// 绝不能占用主线程 RunLoop，否则会和 UI/续签任务重入并导致崩溃。
    private let workQueue = DispatchQueue(label: "cn.oily.gnoix.lockdown.inject", qos: .userInitiated)
    
    /// 触发 iOS 14+ 本地网络权限请求弹窗（通过 Bonjour 与系统服务发现唤醒）
    public func triggerLocalNetworkPermissionPrompt() {
        LocalNetworkAuthorizer.shared.start()
    }
    
    public enum InstallationState: Equatable {
        case idle
        case discoveringEndpoint
        case connectingLockdown(host: String)
        case authenticating
        case uploadingPackage(progress: Double)
        case installing(status: String, progress: Double)
        case completed
        case failed(reason: String)
    }

    /// 轻量配对保活 / 体检的结果。只有设备明确返回 InvalidHostID 才判定凭证失效。
    public enum PairingSessionValidation: Equatable {
        case valid
        case invalidHostID
        case unreachable(String)
        case failed(String)
    }
    
    /// 检查配对文件与本地安装环境是否满足要求
    public func isReadyForLocalInstallation(pairingFile: PairingFile?) -> (ready: Bool, message: String) {
        guard let pairing = pairingFile else {
            return (false, "缺少设备配对文件（.mobiledevicepairing），请先在上方导入")
        }
        
        guard pairing.hasValidCredentials else {
            return (false, "配对文件缺少主机证书或私钥，请重新导入合法的配对文件")
        }
        
        return (true, "配对文件就绪 (UDID: \(String(pairing.udid.prefix(8)))...)")
    }

    /// 向 lockdownd 执行一次最小化的 QueryType → StartSession → 双向 TLS → StopSession。
    /// 成功的会话会刷新设备端配对记录的最近使用时间，避免 iOS 将超过 30 天未使用的
    /// Lockdown 配对记录回收；同时可提前发现 InvalidHostID，而不是等到安装时才失败。
    public func validatePairingSession(pairingFile: PairingFile) async -> PairingSessionValidation {
        await withCheckedContinuation { continuation in
            workQueue.async {
                continuation.resume(returning: self.validatePairingSessionSync(pairingFile))
            }
        }
    }

    private func validatePairingSessionSync(_ pairingFile: PairingFile) -> PairingSessionValidation {
        do {
            let (hostCert, hostKey) = try extractHostCredentials(from: pairingFile)
            guard let hostID = pairingFile.hostID, !hostID.isEmpty else {
                return .failed("配对文件缺少 HostID")
            }
            let targetHost = try discoverActiveHostSync()
            let conn = try LockdownConnection(host: targetHost, port: 62078)
            defer { conn.close() }

            let queryResp = try conn.sendReceivePlist([
                "Request": "QueryType",
                "Label": "GnoixPairingKeepalive"
            ], timeout: 8.0)
            guard queryResp["Type"] as? String == "com.apple.mobile.lockdown" else {
                return .unreachable("QueryType 返回了非 lockdownd 响应")
            }

            var request: [String: Any] = [
                "Request": "StartSession",
                "HostID": hostID,
                "Label": "GnoixPairingKeepalive"
            ]
            if let systemBUID = pairingFile.systemBUID, !systemBUID.isEmpty {
                request["SystemBUID"] = systemBUID
            }
            let response = try conn.sendReceivePlist(request, timeout: 10.0)
            if let error = response["Error"] as? String, !error.isEmpty {
                if Self.isInvalidHostIDMessage(error) { return .invalidHostID }
                return .failed("StartSession 被拒: \(error)")
            }

            let sessionID = response["SessionID"] as? String ?? ""
            let enableSSL = (response["EnableSessionSSL"] as? Bool)
                ?? (response["EnableServiceSSL"] as? Bool)
                ?? true
            if enableSSL {
                try conn.upgradeToTLS(hostCert: hostCert, hostKey: hostKey)
            }
            // StartSession 已成功即算一次真实使用；再读一次受保护字段确认双向 TLS 确实可用。
            let valueResp = try conn.sendReceivePlist([
                "Request": "GetValue",
                "Key": "DeviceName",
                "Label": "GnoixPairingKeepalive"
            ], timeout: 8.0)
            if let error = valueResp["Error"] as? String, !error.isEmpty {
                if Self.isInvalidHostIDMessage(error) { return .invalidHostID }
                return .failed("会话内读取失败: \(error)")
            }
            if !sessionID.isEmpty {
                _ = try? conn.sendReceivePlist([
                    "Request": "StopSession",
                    "SessionID": sessionID,
                    "Label": "GnoixPairingKeepalive"
                ], timeout: 4.0)
            }
            return .valid
        } catch {
            let message = error.localizedDescription
            if Self.isInvalidHostIDMessage(message) { return .invalidHostID }
            let ns = error as NSError
            if ns.domain == "LockdownInstallationClient" && ns.code == 7 {
                return .unreachable(message)
            }
            return .failed(message)
        }
    }

    private static func isInvalidHostIDMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("invalidhostid") || lower.contains("invalid host id")
    }
    
    /// 执行应用签名后的本地安装流程
    public func installSignedApp(
        packageURL: URL,
        bundleID: String,
        pairingFile: PairingFile,
        onProgress: @escaping (InstallationState) -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { continuation in
            workQueue.async { [self] in
                do {
                    try installSignedAppSync(
                        packageURL: packageURL,
                        bundleID: bundleID,
                        pairingFile: pairingFile,
                        onProgress: onProgress
                    )
                    continuation.resume()
                } catch {
                    NSLog("[LockdownClient] installSignedApp 失败: %@", error.localizedDescription)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 从 PairingFile 提取原始 HostCertificate / HostPrivateKey（PEM 或 DER 均可，供 OpenSSL 直接加载）
    private func extractHostCredentials(from pairingFile: PairingFile) throws -> (cert: Data, key: Data) {
        if let cert = pairingFile.hostCertificateData, !cert.isEmpty,
           let key = pairingFile.hostPrivateKeyData, !key.isEmpty {
            return (cert, key)
        }
        if let raw = pairingFile.rawData,
           let plist = (try? PropertyListSerialization.propertyList(from: raw, options: [], format: nil)) as? [String: Any],
           let cert = plist["HostCertificate"] as? Data, !cert.isEmpty,
           let key = plist["HostPrivateKey"] as? Data, !key.isEmpty {
            return (cert, key)
        }
        throw NSError(
            domain: "LockdownInstallationClient",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "配对文件缺少 HostCertificate 或 HostPrivateKey，请重新导出并导入完整配对文件"]
        )
    }

    private func installSignedAppSync(
        packageURL: URL,
        bundleID: String,
        pairingFile: PairingFile,
        onProgress: @escaping (InstallationState) -> Void
    ) throws {
        onProgress(.discoveringEndpoint)
        
        // 1. 提取原始 HostCertificate / HostPrivateKey（直接交给 OpenSSL，不依赖 Keychain / CFStream）
        let (hostCert, hostKey) = try extractHostCredentials(from: pairingFile)
        
        // 2. 探测可用的 Lockdown 主机地址 (优先 10.7.0.1 回环 VPN，其次本地 Wi-Fi/VPN 接口)
        let targetHost = try discoverActiveHostSync()
        onProgress(.connectingLockdown(host: targetHost))
        
        let isHostApp = bundleID.caseInsensitiveCompare(Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix") == .orderedSame
        if isHostApp {
            UserDefaults.standard.set(true, forKey: "Gnoix_HostResignCompletedPendingRestart")
            UserDefaults.standard.synchronize()
        }
        
        // 3. 连接 Lockdown 守护进程 (端口 62078)
        let lockdownConn = try LockdownConnection(host: targetHost, port: 62078)
        var currentStage = "初始化"
        var activeSessionID: String? = nil
        defer {
            if let sid = activeSessionID {
                _ = try? lockdownConn.sendReceivePlist([
                    "Request": "StopSession",
                    "SessionID": sid,
                    "Label": "Gnoix"
                ])
            }
            lockdownConn.close()
        }

        do {
            onProgress(.authenticating)

            // 发送 QueryType 握手
            currentStage = "发送 QueryType"
            lockdownConn.currentStage = currentStage
            let queryTypeResp = try lockdownConn.sendReceivePlist([
                "Request": "QueryType",
                "Label": "Gnoix"
            ])
            guard queryTypeResp["Type"] as? String == "com.apple.mobile.lockdown" else {
                let err = "设备 Lockdown 响应异常: \(queryTypeResp)"
                onProgress(.failed(reason: err))
                throw NSError(domain: "LockdownInstallationClient", code: 2, userInfo: [NSLocalizedDescriptionKey: err])
            }

            // 发送 StartSession 请求
            currentStage = "发送 StartSession 握手"
            lockdownConn.currentStage = currentStage
            let hostID = pairingFile.hostID ?? UUID().uuidString
            let systemBUID = pairingFile.systemBUID ?? ""
            var startSessionReq: [String: Any] = [
                "Request": "StartSession",
                "HostID": hostID,
                "Label": "Gnoix"
            ]
            if !systemBUID.isEmpty {
                startSessionReq["SystemBUID"] = systemBUID
            }

            let startSessionResp = try lockdownConn.sendReceivePlist(startSessionReq)
            if let errMsg = startSessionResp["Error"] as? String {
                let userDesc = "配对授权失败 (\(errMsg))。请确认配对文件与当前设备匹配且未在系统中解除信任。"
                onProgress(.failed(reason: userDesc))
                throw NSError(domain: "LockdownInstallationClient", code: 3, userInfo: [NSLocalizedDescriptionKey: userDesc])
            }
            let sessionID = startSessionResp["SessionID"] as? String ?? ""
            let sessionResult = startSessionResp["Result"] as? String
            if sessionID.isEmpty && sessionResult != "Success" {
                let userDesc = "配对授权失败 (设备未返回 SessionID: \(startSessionResp))。请确认配对文件与当前设备匹配且未在系统中解除信任。"
                onProgress(.failed(reason: userDesc))
                throw NSError(domain: "LockdownInstallationClient", code: 3, userInfo: [NSLocalizedDescriptionKey: userDesc])
            }
            if !sessionID.isEmpty {
                activeSessionID = sessionID
            }

            let enableSSL = (startSessionResp["EnableSessionSSL"] as? Bool) ?? (startSessionResp["EnableServiceSSL"] as? Bool) ?? true
            if enableSSL {
                currentStage = "升级 OpenSSL TLS 双向加密"
                lockdownConn.currentStage = currentStage
                try lockdownConn.upgradeToTLS(hostCert: hostCert, hostKey: hostKey)
            }

            // 4. 启动 AFC 服务 (用于上传 IPA 至暂存区)
            currentStage = "启动 com.apple.afc 服务"
            lockdownConn.currentStage = currentStage
            let afcServiceResp = try lockdownConn.sendReceivePlist([
                "Request": "StartService",
                "Service": "com.apple.afc",
                "Label": "Gnoix"
            ])
            guard let afcPort = afcServiceResp["Port"] as? Int else {
                let err = "无法启动 com.apple.afc 服务: \(afcServiceResp)"
                onProgress(.failed(reason: err))
                throw NSError(domain: "LockdownInstallationClient", code: 4, userInfo: [NSLocalizedDescriptionKey: err])
            }
            let afcEnableSSL = afcServiceResp["EnableServiceSSL"] as? Bool ?? false

            // 5. 连接 AFC 并将 IPA 上传至 PublicStaging
            currentStage = "连接 AFC 服务"
            let afcConn = try LockdownConnection(host: targetHost, port: afcPort)
            defer { afcConn.close() }
            if afcEnableSSL {
                currentStage = "AFC 升级 OpenSSL TLS"
                afcConn.currentStage = currentStage
                try afcConn.upgradeToTLS(hostCert: hostCert, hostKey: hostKey)
            }

            let remoteStagingDir = "PublicStaging"
            let remotePackageName = "\(remoteStagingDir)/gnoix_staging.ipa"

            currentStage = "AFC 上传 IPA"
            try uploadIPAViaAFC(
                connection: afcConn,
                localPackageURL: packageURL,
                stagingDir: remoteStagingDir,
                remotePath: remotePackageName
            ) { progress in
                onProgress(.uploadingPackage(progress: progress))
            }
            afcConn.close()

            // 6. 启动 com.apple.mobile.installation_proxy 服务
            currentStage = "启动 com.apple.mobile.installation_proxy 服务"
            lockdownConn.currentStage = currentStage
            let installServiceResp = try lockdownConn.sendReceivePlist([
                "Request": "StartService",
                "Service": "com.apple.mobile.installation_proxy",
                "Label": "Gnoix"
            ])
            guard let installPort = installServiceResp["Port"] as? Int else {
                let err = "无法启动 com.apple.mobile.installation_proxy: \(installServiceResp)"
                onProgress(.failed(reason: err))
                throw NSError(domain: "LockdownInstallationClient", code: 5, userInfo: [NSLocalizedDescriptionKey: err])
            }
            let installEnableSSL = installServiceResp["EnableServiceSSL"] as? Bool ?? false

            // 7. 连接 installation_proxy 并下发标准 Developer 安装指令
            currentStage = "连接 installation_proxy 服务"
            let installConn = try LockdownConnection(host: targetHost, port: installPort)
            defer { installConn.close() }
            if installEnableSSL {
                currentStage = "installation_proxy 升级 OpenSSL TLS"
                installConn.currentStage = currentStage
                try installConn.upgradeToTLS(hostCert: hostCert, hostKey: hostKey)
            }

            let installCommand: [String: Any] = [
                "Command": "Install",
                "PackagePath": remotePackageName,
                "ClientOptions": [
                    "PackageType": "Developer"
                ]
            ]

            currentStage = "发送 installation_proxy Install 指令"
            installConn.currentStage = currentStage
            try installConn.sendPlist(installCommand, attachLabel: false)

            // 宿主自身覆盖安装自动退后台；非宿主若进度长时间无回调也由看门狗兜底（此处以 maxPercent 是否推进判断）
            let percentBox = LockdownInstallProgressBox()
            GnoixInstallBackgroundHelper.scheduleAutoBackground(
                isHostApp: isHostApp,
                monitorStall: true,
                progressProvider: { percentBox.maxPercent > 0 ? 1 : 0 }
            )

            // 持续读取安装状态与进度反馈
            currentStage = "读取 installation_proxy 安装进度"
            var installFinished = false
            var maxPercent: Double = 0
            while !installFinished {
                let statusResp: [String: Any]
                do {
                    statusResp = try installConn.receivePlist(timeout: 120.0)
                } catch {
                    if maxPercent >= 70.0 {
                        NSLog("[LockdownInstallationClient] 🎉 安装进度已达 %.0f%% 且通道结束，判定安装完成", maxPercent)
                        installFinished = true
                        onProgress(.installing(status: "已完成写入 SpringBoard", progress: 1.0))
                        break
                    }
                    throw error
                }

                if let error = statusResp["Error"] as? String {
                    let desc = statusResp["ErrorDescription"] as? String ?? error
                    let failMsg = "系统安装服务报错: \(desc)"
                    onProgress(.failed(reason: failMsg))
                    throw NSError(domain: "LockdownInstallationClient", code: 6, userInfo: [NSLocalizedDescriptionKey: failMsg])
                }

                let status = statusResp["Status"] as? String ?? "正在写入..."
                let percent = (statusResp["PercentComplete"] as? Double) ?? (Double(statusResp["PercentComplete"] as? Int ?? 0))
                maxPercent = max(maxPercent, percent)
                let normalizedPercent = max(0.0, min(1.0, percent / 100.0))
                percentBox.maxPercent = maxPercent

                if status == "Complete" {
                    installFinished = true
                    onProgress(.installing(status: "已完成写入 SpringBoard", progress: 1.0))
                } else {
                    onProgress(.installing(status: status, progress: normalizedPercent))
                }
            }
        } catch {
            NSLog("[LockdownClient] 阶段 [%@] 失败 (host=%@): %@", currentStage, targetHost, error.localizedDescription)
            throw error
        }

        onProgress(.completed)
    }
    
    /// 直接通过 Lockdown 的 com.apple.misagent 服务安装描述文件 (免电脑/秒级生效)
    public func installProvisioningProfile(
        profileData: Data,
        pairingFile: PairingFile
    ) async throws {
        try await withCheckedThrowingContinuation { continuation in
            workQueue.async { [self] in
                do {
                    try installProvisioningProfileSync(profileData: profileData, pairingFile: pairingFile)
                    continuation.resume()
                } catch {
                    NSLog("[LockdownClient] installProvisioningProfile 失败: %@", error.localizedDescription)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func installProvisioningProfileSync(
        profileData: Data,
        pairingFile: PairingFile
    ) throws {
        let (hostCert, hostKey) = try extractHostCredentials(from: pairingFile)
        let targetHost = try discoverActiveHostSync()
        let lockdownConn = try LockdownConnection(host: targetHost, port: 62078)
        var activeSessionID: String? = nil
        defer {
            if let sid = activeSessionID {
                _ = try? lockdownConn.sendReceivePlist([
                    "Request": "StopSession",
                    "SessionID": sid,
                    "Label": "Gnoix"
                ])
            }
            lockdownConn.close()
        }
        
        lockdownConn.currentStage = "发送 QueryType"
        let queryTypeResp = try lockdownConn.sendReceivePlist([
            "Request": "QueryType",
            "Label": "Gnoix"
        ])
        guard queryTypeResp["Type"] as? String == "com.apple.mobile.lockdown" else {
            throw NSError(domain: "LockdownInstallationClient", code: 2, userInfo: [NSLocalizedDescriptionKey: "设备 Lockdown 响应异常"])
        }
        
        lockdownConn.currentStage = "发送 StartSession 握手"
        let hostID = pairingFile.hostID ?? UUID().uuidString
        let systemBUID = pairingFile.systemBUID ?? ""
        var startSessionReq: [String: Any] = [
            "Request": "StartSession",
            "HostID": hostID,
            "Label": "Gnoix"
        ]
        if !systemBUID.isEmpty {
            startSessionReq["SystemBUID"] = systemBUID
        }
        
        let startSessionResp = try lockdownConn.sendReceivePlist(startSessionReq)
        if let errMsg = startSessionResp["Error"] as? String {
            throw NSError(domain: "LockdownInstallationClient", code: 3, userInfo: [NSLocalizedDescriptionKey: "配对授权失败: \(errMsg)"])
        }
        let sessionID = startSessionResp["SessionID"] as? String ?? ""
        let sessionResult = startSessionResp["Result"] as? String
        if sessionID.isEmpty && sessionResult != "Success" {
            throw NSError(domain: "LockdownInstallationClient", code: 3, userInfo: [NSLocalizedDescriptionKey: "配对授权失败: 设备未返回 SessionID (\(startSessionResp))"])
        }
        if !sessionID.isEmpty {
            activeSessionID = sessionID
        }
        
        let enableSSL = (startSessionResp["EnableSessionSSL"] as? Bool) ?? (startSessionResp["EnableServiceSSL"] as? Bool) ?? true
        if enableSSL {
            lockdownConn.currentStage = "升级 OpenSSL TLS 双向加密"
            try lockdownConn.upgradeToTLS(hostCert: hostCert, hostKey: hostKey)
        }
        
        // 启动 com.apple.misagent 服务
        lockdownConn.currentStage = "启动 com.apple.misagent 服务"
        let misServiceResp = try lockdownConn.sendReceivePlist([
            "Request": "StartService",
            "Service": "com.apple.misagent",
            "Label": "Gnoix"
        ])
        guard let misPort = misServiceResp["Port"] as? Int else {
            let err = "无法启动 com.apple.misagent 服务: \(misServiceResp)"
            throw NSError(domain: "LockdownInstallationClient", code: 4, userInfo: [NSLocalizedDescriptionKey: err])
        }
        let misEnableSSL = misServiceResp["EnableServiceSSL"] as? Bool ?? false
        
        let misConn = try LockdownConnection(host: targetHost, port: misPort)
        defer { misConn.close() }
        if misEnableSSL {
            misConn.currentStage = "misagent 升级 OpenSSL TLS"
            try misConn.upgradeToTLS(hostCert: hostCert, hostKey: hostKey)
        }
        
        misConn.currentStage = "misagent 注入描述文件"
        try misConn.sendPlist([
            "MessageType": "Install",
            "Profile": profileData,
            "ProfileType": "Provisioning"
        ], attachLabel: false)
        let installResp = try misConn.receivePlist(timeout: 30.0)
        
        if let status = installResp["Status"] as? Int, status != 0 {
            let errMsg = installResp["Error"] as? String ?? "错误状态码: \(status)"
            throw NSError(domain: "LockdownInstallationClient", code: 5, userInfo: [NSLocalizedDescriptionKey: "misagent 安装描述文件失败: \(errMsg)"])
        }
        
        NSLog("[LockdownInstallationClient] 🎉 成功通过 OpenSSL Lockdown misagent 注入 7 天描述文件！")
    }
    
    // MARK: - 活跃主机探测
    
    private func discoverActiveHostSync() throws -> String {
        // 收集候选 IP 列表
        var candidates: [String] = []

        // 0. 免 VPN 本机直连（IPv4-mapped IPv6 ::ffff:<en0/bridge100>）优先级最高
        for entry in NetworkInterface.directLockdownCandidates() {
            candidates.append("::ffff:\(entry.address)")
        }

        // 1. 回环 VPN 常用网关 (SideStore/WireGuard 典型地址)
        candidates.append("10.7.0.1")
        candidates.append("10.8.0.1")
        
        // 2. 收集所有本机接口 IP (包括 VPN utun* 与 Wi-Fi en*)
        let (localIPs, utunIPs) = getLocalNetworkDetails()
        
        // 为每个 utun 地址推导可能的回环网关 (如 10.7.0.2 -> 10.7.0.1)
        for uip in utunIPs {
            let parts = uip.split(separator: ".")
            if parts.count == 4 {
                let gateway = "\(parts[0]).\(parts[1]).\(parts[2]).1"
                candidates.append(gateway)
            }
            candidates.append(uip)
        }
        
        candidates.append(contentsOf: localIPs)
        candidates.append("127.0.0.1")
        
        // 去重
        var seen = Set<String>()
        let uniqueHosts = candidates.filter { seen.insert($0).inserted }
        
        var probeLogs: [String] = []
        for host in uniqueHosts {
            let (canConnect, reason) = canConnectPOSIX(host: host, port: 62078, timeoutSeconds: 0.8)
            if !canConnect {
                probeLogs.append("\(host)(\(reason))")
                continue
            }
            
            // 端口连通后，做实际的 QueryType 校验，确保真正是苹果 lockdownd 守护进程而非假回环端口
            do {
                let testConn = try LockdownConnection(host: host, port: 62078)
                testConn.currentStage = "服务探测握手"
                let resp = try testConn.sendReceivePlist([
                    "Request": "QueryType",
                    "Label": "Gnoix"
                ])
                testConn.close()
                if resp["Type"] as? String == "com.apple.mobile.lockdown" {
                    NSLog("[LockdownClient] 成功命中并验证活跃 Lockdown 服务: %@", host)
                    return host
                } else {
                    probeLogs.append("\(host)(非Lockdown服务)")
                }
            } catch {
                NSLog("[LockdownClient] 候选地址 %@ 端口开放但握手被断开: %@", host, error.localizedDescription)
                probeLogs.append("\(host)(握手断开)")
            }
        }
        
        let detail = probeLogs.joined(separator: ", ")
        NSLog("[LockdownClient] 所有候选接口均无法完成 Lockdown 握手: %@", detail)
        
        let msg: String
        if detail.contains("10.7.0.1(握手断开)") {
            msg = """
            回环 VPN 通道连接被设备系统重置 (Connection reset by peer)。
            
            这是 iOS 系统守护进程的网络保护机制，请按以下步骤排查：
            1. 请确保手机当前正连接着 Wi-Fi 网络；
            2. 此前在电脑 Finder/iTunes 中必须为本设备开启过「通过 Wi-Fi 与此 iPhone 同步」；
            3. 尝试重启一次手机（清除系统 lockdownd 僵死状态）。
            """
        } else {
            msg = """
            无法与设备的系统安装服务建立连接。
            
            [探测状态: \(detail)]
            请确保手机已连接 Wi-Fi 并开启回环 VPN。
            """
        }
        
        throw NSError(
            domain: "LockdownInstallationClient",
            code: 7,
            userInfo: [NSLocalizedDescriptionKey: msg]
        )
    }
    
    /// 供外部健康体检快速检测指定的 TCP 端口是否畅通
    public func canConnectTest(host: String = "10.7.0.1", port: Int = 62078) -> (Bool, String) {
        canConnectPOSIX(host: host, port: port, timeoutSeconds: 1.2)
    }
    
    private func canConnectPOSIX(host: String, port: Int, timeoutSeconds: Double) -> (Bool, String) {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        
        var servinfo: UnsafeMutablePointer<addrinfo>?
        let portStr = String(port)
        let status = getaddrinfo(host, portStr, &hints, &servinfo)
        guard status == 0, let info = servinfo else {
            return (false, "DNS解析失败")
        }
        defer { freeaddrinfo(servinfo) }
        
        let sock = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
        if sock < 0 {
            return (false, "创建Socket失败(errno=\(errno))")
        }
        defer { Darwin.close(sock) }
        
        // 设置非阻塞
        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        
        let res = connect(sock, info.pointee.ai_addr, info.pointee.ai_addrlen)
        if res == 0 {
            return (true, "已连接")
        }
        
        if errno == EINPROGRESS {
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            let timeoutMs = Int32(timeoutSeconds * 1000)
            let pollRes = poll(&pfd, 1, timeoutMs)
            if pollRes > 0 && (pfd.revents & Int16(POLLOUT)) != 0 {
                var err: Int32 = 0
                var errLen = socklen_t(MemoryLayout<Int32>.size)
                if getsockopt(sock, SOL_SOCKET, SO_ERROR, &err, &errLen) == 0 {
                    if err == 0 {
                        return (true, "已连接")
                    } else {
                        return (false, "端口拒绝(code=\(err))")
                    }
                }
            } else if pollRes == 0 {
                return (false, "超时")
            } else {
                return (false, "Poll失败(errno=\(errno))")
            }
        } else if errno == EPERM {
            return (false, "沙盒限制直连本机(EPERM)")
        } else {
            return (false, "失败(errno=\(errno))")
        }
        
        return (false, "未响应")
    }
    
    private func getLocalNetworkDetails() -> (all: [String], utun: [String]) {
        var allAddresses: [String] = []
        var utunAddresses: [String] = []
        for entry in NetworkInterface.ipv4Entries() where entry.isUp || entry.isRunning {
            if entry.name.hasPrefix("utun") {
                utunAddresses.append(entry.address)
                allAddresses.append(entry.address)
            } else if entry.name.hasPrefix("en") {
                allAddresses.append(entry.address)
            }
        }
        return (allAddresses, utunAddresses)
    }
    
    // MARK: - AFC 文件上传实现（严格对齐 libimobiledevice/src/afc.c 帧格式）
    
    private func uploadIPAViaAFC(
        connection: LockdownConnection,
        localPackageURL: URL,
        stagingDir: String,
        remotePath: String,
        onProgress: @escaping (Double) -> Void
    ) throws {
        // 1. 创建 PublicStaging 目录 (AFC_OP_MAKE_DIR = 0x00000009)，已存在时忽略错误
        _ = try? afcMakeDir(connection: connection, path: stagingDir)
        
        // 2. 打开远程写入句柄 (AFC_OP_FILE_OPEN = 0x0000000d, mode 3: AFC_FOPEN_WRONLY = O_WRONLY | O_CREAT | O_TRUNC)
        let handle = try afcFileOpen(connection: connection, path: remotePath, mode: 3)
        var closed = false
        defer {
            if !closed {
                _ = try? afcFileClose(connection: connection, handle: handle)
            }
        }
        
        // 3. 读取本地 IPA 数据并按 128KB 分片上传
        let fileHandle = try FileHandle(forReadingFrom: localPackageURL)
        defer { try? fileHandle.close() }
        
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: localPackageURL.path)[.size] as? UInt64) ?? 1
        var uploaded: UInt64 = 0
        let chunkSize = 131072 // 128 KB
        
        while true {
            let chunk = fileHandle.readData(ofLength: chunkSize)
            if chunk.isEmpty { break }
            try afcFileWrite(connection: connection, handle: handle, data: chunk)
            uploaded += UInt64(chunk.count)
            let p = min(1.0, Double(uploaded) / Double(max(1, fileSize)))
            onProgress(p)
        }
        
        try afcFileClose(connection: connection, handle: handle)
        closed = true
    }

    private func readAFCPacket(connection: LockdownConnection) throws -> (operation: UInt64, payload: Data) {
        let header = try connection.receiveRawData(40)
        let magic = header.subdata(in: 0..<8)
        let expectedMagic = Data([0x43, 0x46, 0x41, 0x36, 0x4c, 0x50, 0x41, 0x41]) // "CFA6LPAA"
        guard magic == expectedMagic else {
            throw NSError(domain: "AFCError", code: 10, userInfo: [NSLocalizedDescriptionKey: "AFC 协议包头魔数校验失败"])
        }
        let entireLen = header.subdata(in: 8..<16).withUnsafeBytes { $0.load(as: UInt64.self) }.littleEndian
        let operation = header.subdata(in: 32..<40).withUnsafeBytes { $0.load(as: UInt64.self) }.littleEndian
        guard entireLen >= 40, entireLen < 64 * 1024 * 1024 else {
            throw NSError(domain: "AFCError", code: 11, userInfo: [NSLocalizedDescriptionKey: "AFC 响应包长度异常: \(entireLen)"])
        }
        let payloadLen = Int(entireLen - 40)
        let payload = payloadLen > 0 ? try connection.receiveRawData(payloadLen) : Data()
        return (operation, payload)
    }

    private func checkAFCStatus(_ resp: (operation: UInt64, payload: Data), action: String) throws {
        if resp.operation == 0x00000001, resp.payload.count >= 8 {
            let status = resp.payload.subdata(in: 0..<8).withUnsafeBytes { $0.load(as: UInt64.self) }.littleEndian
            if status != 0 {
                throw NSError(domain: "AFCError", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "AFC \(action) 返回错误码: \(status)"])
            }
        }
    }
    
    private func afcMakeDir(connection: LockdownConnection, path: String) throws {
        var payload = path.data(using: .utf8)!
        payload.append(0) // null-terminated
        let totalLen = 40 + payload.count
        let header = makeAFCHeader(operation: 0x00000009, packetNum: connection.nextPacketNum(), payloadLength: payload.count, thisLength: totalLen)
        var packet = header
        packet.append(payload)
        try connection.sendRawData(packet)
        _ = try readAFCPacket(connection: connection)
    }
    
    private func afcFileOpen(connection: LockdownConnection, path: String, mode: UInt64) throws -> UInt64 {
        var payload = Data()
        var modeLE = mode.littleEndian
        withUnsafeBytes(of: &modeLE) { payload.append(contentsOf: $0) }
        var pathData = path.data(using: .utf8)!
        pathData.append(0) // null-terminated
        payload.append(pathData)
        
        let totalLen = 40 + payload.count
        let header = makeAFCHeader(operation: 0x0000000d, packetNum: connection.nextPacketNum(), payloadLength: payload.count, thisLength: totalLen)
        var packet = header
        packet.append(payload)
        try connection.sendRawData(packet)
        
        let resp = try readAFCPacket(connection: connection)
        if resp.operation == 0x00000001 {
            try checkAFCStatus(resp, action: "打开远程文件(\(path))")
        }
        guard resp.payload.count >= 8 else {
            throw NSError(domain: "AFCError", code: 1, userInfo: [NSLocalizedDescriptionKey: "打开远程文件失败: 返回句柄长度不足"])
        }
        let fileHandle = resp.payload.subdata(in: 0..<8).withUnsafeBytes { $0.load(as: UInt64.self) }.littleEndian
        return fileHandle
    }
    
    private func afcFileWrite(connection: LockdownConnection, handle: UInt64, data: Data) throws {
        var payload = Data()
        var handleLE = handle.littleEndian
        withUnsafeBytes(of: &handleLE) { payload.append(contentsOf: $0) }
        payload.append(data)
        
        let header = makeAFCHeader(operation: 0x00000010, packetNum: connection.nextPacketNum(), payloadLength: payload.count, thisLength: 48)
        var packet = header
        packet.append(payload)
        try connection.sendRawData(packet)
        let resp = try readAFCPacket(connection: connection)
        try checkAFCStatus(resp, action: "写入远程文件")
    }
    
    private func afcFileClose(connection: LockdownConnection, handle: UInt64) throws {
        var payload = Data()
        var handleLE = handle.littleEndian
        withUnsafeBytes(of: &handleLE) { payload.append(contentsOf: $0) }
        
        let header = makeAFCHeader(operation: 0x00000014, packetNum: connection.nextPacketNum(), payloadLength: payload.count, thisLength: 48)
        var packet = header
        packet.append(payload)
        try connection.sendRawData(packet)
        let resp = try readAFCPacket(connection: connection)
        try checkAFCStatus(resp, action: "关闭远程文件")
    }
    
    private func makeAFCHeader(operation: UInt64, packetNum: UInt64, payloadLength: Int, thisLength: Int) -> Data {
        var data = Data()
        let magic: [UInt8] = [0x43, 0x46, 0x41, 0x36, 0x4c, 0x50, 0x41, 0x41] // "CFA6LPAA"
        data.append(contentsOf: magic)
        
        var entireLen = UInt64(40 + payloadLength).littleEndian
        var thisLen = UInt64(thisLength).littleEndian
        var pktNum = packetNum.littleEndian
        var op = operation.littleEndian
        
        withUnsafeBytes(of: &entireLen) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &thisLen) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &pktNum) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &op) { data.append(contentsOf: $0) }
        
        return data
    }
}

// MARK: - 基础 Lockdown 流式网络连接类（基于 GnoixOpenSSLConnection，零 CFStream / 零 -9807）

final class LockdownConnection {
    private let conn: GnoixOpenSSLConnection
    private var packetCounter: UInt64 = 0
    public var currentStage: String = "未初始化"
    
    init(host: String, port: Int) throws {
        self.conn = try GnoixOpenSSLConnection(host: host, port: UInt16(port), timeout: 6.0)
    }
    
    func close() {
        conn.close()
    }
    
    func nextPacketNum() -> UInt64 {
        packetCounter += 1
        return packetCounter
    }
    
    func upgradeToTLS(hostCert: Data, hostKey: Data) throws {
        try conn.upgradeToTLS(withHostCertificate: hostCert, hostPrivateKey: hostKey)
    }
    
    func sendReceivePlist(_ dict: [String: Any], attachLabel: Bool = true, timeout: TimeInterval = 45.0) throws -> [String: Any] {
        try sendPlist(dict, attachLabel: attachLabel)
        return try receivePlist(timeout: timeout)
    }
    
    func sendPlist(_ dict: [String: Any], attachLabel: Bool = true) throws {
        var enriched = dict
        if attachLabel && enriched["Label"] == nil {
            enriched["Label"] = "Gnoix"
        }
        let plistData = try PropertyListSerialization.data(fromPropertyList: enriched, format: .xml, options: 0)
        var length = UInt32(plistData.count).bigEndian
        var packet = Data()
        withUnsafeBytes(of: &length) { packet.append(contentsOf: $0) }
        packet.append(plistData)
        try sendRawData(packet)
    }
    
    func receivePlist(timeout: TimeInterval = 45.0) throws -> [String: Any] {
        let lengthData = try receiveRawData(4, timeout: timeout)
        let length = lengthData.withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
        guard length > 0 && length < 10_000_000 else {
            throw NSError(domain: "LockdownConnection", code: 3, userInfo: [NSLocalizedDescriptionKey: "无效的 Plist 数据长度: \(length)"])
        }
        let payloadData = try receiveRawData(Int(length), timeout: timeout)
        guard let plist = try PropertyListSerialization.propertyList(from: payloadData, options: [], format: nil) as? [String: Any] else {
            throw NSError(domain: "LockdownConnection", code: 4, userInfo: [NSLocalizedDescriptionKey: "无法解析返回的 PropertyList"])
        }
        return plist
    }
    
    func sendRawData(_ data: Data) throws {
        try conn.send(data)
    }
    
    func receiveRawData(_ count: Int, timeout: TimeInterval = 45.0) throws -> Data {
        return try conn.receiveExactLength(UInt(count), timeout: timeout)
    }
}

// MARK: - 本地网络权限唤醒器 (保证强引用，使用 NetService 与 NWBrowser 双重探测激活系统隐私弹窗)

final class LocalNetworkAuthorizer: NSObject, NetServiceBrowserDelegate {
    static let shared = LocalNetworkAuthorizer()
    private var netBrowser: NetServiceBrowser?
    private var nwBrowser: NWBrowser?
    private var isStarted = false
    
    func start() {
        guard !isStarted else { return }
        isStarted = true
        
        // 1. Foundation NetServiceBrowser 搜索 (传统可靠触发机制)
        let nb = NetServiceBrowser()
        nb.delegate = self
        nb.searchForServices(ofType: "_apple-mobdev2._tcp.", inDomain: "local.")
        self.netBrowser = nb
        
        // 2. Network.framework NWBrowser 搜索
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let nwb = NWBrowser(for: .bonjour(type: "_apple-mobdev2._tcp", domain: "local."), using: params)
        nwb.stateUpdateHandler = { state in
            NSLog("[LocalNetworkAuthorizer] Bonjour 状态变迁: \(state)")
        }
        nwb.start(queue: .main)
        self.nwBrowser = nwb
    }
}
