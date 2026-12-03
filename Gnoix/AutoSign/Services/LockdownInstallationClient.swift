import Foundation
import Security
import Darwin
import Network

/// 本地 Lockdown 与免电脑安装客户端
/// 通过本地 62078 端口 (支持本地回环 VPN / Wi-Fi 同步) 与系统的 lockdownd、com.apple.afc 及 com.apple.mobile.installation_proxy 服务通信，
/// 实现将已签名的 IPA 真正写入 iOS SpringBoard 桌面。
public final class LockdownInstallationClient {
    public static let shared = LockdownInstallationClient()
    
    public init() {}
    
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
    
    /// 执行应用签名后的本地安装流程
    public func installSignedApp(
        packageURL: URL,
        bundleID: String,
        pairingFile: PairingFile,
        onProgress: @escaping (InstallationState) -> Void
    ) async throws {
        onProgress(.discoveringEndpoint)
        
        // 1. 获取客户端 TLS SecIdentity
        guard let identity = pairingFile.createSecIdentity() else {
            let err = "无法从配对文件构建 TLS 认证身份 (SecIdentity)，请确保配对文件包含完整证书与私钥"
            onProgress(.failed(reason: err))
            throw NSError(domain: "LockdownInstallationClient", code: 1, userInfo: [NSLocalizedDescriptionKey: err])
        }
        
        // 2. 探测可用的 Lockdown 主机地址 (优先 127.0.0.1 回环 VPN，其次本地 Wi-Fi/VPN 接口)
        let targetHost = try await discoverActiveHost()
        onProgress(.connectingLockdown(host: targetHost))
        
        // 3. 连接 Lockdown 守护进程 (端口 62078)
        let lockdownConn = try LockdownConnection(host: targetHost, port: 62078)
        defer { lockdownConn.close() }
        
        onProgress(.authenticating)
        
        // 发送 QueryType 握手
        lockdownConn.currentStage = "发送 QueryType"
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
        
        let enableSSL = (startSessionResp["EnableSessionSSL"] as? Bool) ?? (startSessionResp["EnableServiceSSL"] as? Bool) ?? true
        if enableSSL {
            // 升级当前连接为 TLS
            lockdownConn.currentStage = "升级 TLS 双向加密"
            try lockdownConn.upgradeToTLS(identity: identity)
        }
        
        // 4. 启动 AFC 服务 (用于上传 IPA 至暂存区)
        lockdownConn.currentStage = "启动 com.apple.afc 服务"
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
        let afcConn = try LockdownConnection(host: targetHost, port: afcPort)
        if afcEnableSSL {
            try afcConn.upgradeToTLS(identity: identity)
        }
        
        let remoteStagingDir = "PublicStaging"
        let remotePackageName = "\(remoteStagingDir)/temp_install_\(Int(Date().timeIntervalSince1970)).ipa"
        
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
        lockdownConn.currentStage = "启动 com.apple.mobile.installation_proxy 服务"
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
        
        // 7. 连接 installation_proxy 并下发真实安装指令
        let installConn = try LockdownConnection(host: targetHost, port: installPort)
        defer { installConn.close() }
        if installEnableSSL {
            try installConn.upgradeToTLS(identity: identity)
        }
        
        let installCommand: [String: Any] = [
            "Command": "Install",
            "PackagePath": remotePackageName,
            "ClientOptions": [
                "CFBundleIdentifier": bundleID,
                "ReturnAttributes": ["CFBundleIdentifier", "CFBundleDisplayName"]
            ]
        ]
        
        try installConn.sendPlist(installCommand)
        
        // 持续读取安装状态与进度反馈
        var installFinished = false
        while !installFinished {
            let statusResp = try installConn.receivePlist()
            
            if let error = statusResp["Error"] as? String {
                let desc = statusResp["ErrorDescription"] as? String ?? error
                let failMsg = "系统安装服务报错: \(desc)"
                onProgress(.failed(reason: failMsg))
                throw NSError(domain: "LockdownInstallationClient", code: 6, userInfo: [NSLocalizedDescriptionKey: failMsg])
            }
            
            let status = statusResp["Status"] as? String ?? "正在写入..."
            let percent = (statusResp["PercentComplete"] as? Double) ?? (Double(statusResp["PercentComplete"] as? Int ?? 0))
            let normalizedPercent = max(0.0, min(1.0, percent / 100.0))
            
            if status == "Complete" {
                installFinished = true
                onProgress(.installing(status: "已完成写入 SpringBoard", progress: 1.0))
            } else {
                onProgress(.installing(status: status, progress: normalizedPercent))
            }
        }
        
        onProgress(.completed)
    }
    
    /// 直接通过 Lockdown 的 com.apple.misagent 服务安装描述文件 (免电脑/秒级生效)
    public func installProvisioningProfile(
        profileData: Data,
        pairingFile: PairingFile
    ) async throws {
        guard let identity = pairingFile.createSecIdentity() else {
            let err = "无法从配对文件构建 TLS 认证身份 (SecIdentity)"
            throw NSError(domain: "LockdownInstallationClient", code: 1, userInfo: [NSLocalizedDescriptionKey: err])
        }
        
        let targetHost = try await discoverActiveHost()
        let lockdownConn = try LockdownConnection(host: targetHost, port: 62078)
        defer { lockdownConn.close() }
        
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
        
        let enableSSL = (startSessionResp["EnableSessionSSL"] as? Bool) ?? (startSessionResp["EnableServiceSSL"] as? Bool) ?? true
        if enableSSL {
            lockdownConn.currentStage = "升级 TLS 双向加密"
            try lockdownConn.upgradeToTLS(identity: identity)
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
            try misConn.upgradeToTLS(identity: identity)
        }
        
        let installResp = try misConn.sendReceivePlist([
            "MessageType": "Install",
            "Profile": profileData,
            "ProfileType": "Provisioning"
        ])
        
        if let status = installResp["Status"] as? Int, status != 0 {
            let errMsg = installResp["Error"] as? String ?? "错误状态码: \(status)"
            throw NSError(domain: "LockdownInstallationClient", code: 5, userInfo: [NSLocalizedDescriptionKey: "misagent 安装描述文件失败: \(errMsg)"])
        }
        
        NSLog("[LockdownInstallationClient] 🎉 成功通过 Lockdown misagent 安装 7 天描述文件！")
    }
    
    // MARK: - 活跃主机探测
    
    private func discoverActiveHost() async throws -> String {
        // 收集候选 IP 列表
        var candidates: [String] = []
        
        // 1. 回环 VPN 常用网关 (优先级最高，SideStore/WireGuard 典型地址)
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
        hints.ai_family = AF_INET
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
    
    // MARK: - AFC 文件上传实现
    
    private func uploadIPAViaAFC(
        connection: LockdownConnection,
        localPackageURL: URL,
        stagingDir: String,
        remotePath: String,
        onProgress: @escaping (Double) -> Void
    ) throws {
        // 创建 PublicStaging 目录 (AFC_OP_MAKE_DIR = 0x00000009)
        _ = try? afcMakeDir(connection: connection, path: stagingDir)
        
        // 打开远程写入句柄 (AFC_OP_FILE_OPEN = 0x0000000d, mode 4: AFC_FOPEN_WR)
        let handle = try afcFileOpen(connection: connection, path: remotePath, mode: 4)
        defer {
            _ = try? afcFileClose(connection: connection, handle: handle)
        }
        
        // 读取本地 IPA 数据并按 128KB 分片上传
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
            let p = min(1.0, Double(uploaded) / Double(fileSize))
            onProgress(p)
        }
    }
    
    private func afcMakeDir(connection: LockdownConnection, path: String) throws {
        var payload = path.data(using: .utf8)!
        payload.append(0) // null-terminated
        let header = makeAFCHeader(operation: 0x00000009, packetNum: connection.nextPacketNum(), payloadLength: payload.count)
        var packet = header
        packet.append(payload)
        try connection.sendRawData(packet)
        _ = try connection.receiveRawData(40) // 读取响应头部
    }
    
    private func afcFileOpen(connection: LockdownConnection, path: String, mode: UInt64) throws -> UInt64 {
        var payload = Data()
        var modeLE = mode.littleEndian
        withUnsafeBytes(of: &modeLE) { payload.append(contentsOf: $0) }
        var pathData = path.data(using: .utf8)!
        pathData.append(0) // null-terminated
        payload.append(pathData)
        
        let header = makeAFCHeader(operation: 0x0000000d, packetNum: connection.nextPacketNum(), payloadLength: payload.count)
        var packet = header
        packet.append(payload)
        try connection.sendRawData(packet)
        
        let respHeader = try connection.receiveRawData(40)
        let entireLen = respHeader.subdata(in: 8..<16).withUnsafeBytes { $0.load(as: UInt64.self) }.littleEndian
        let payloadLen = Int(entireLen) - 40
        guard payloadLen >= 8 else {
            throw NSError(domain: "AFCError", code: 1, userInfo: [NSLocalizedDescriptionKey: "打开远程文件失败: 返回长度不足"])
        }
        let respPayload = try connection.receiveRawData(payloadLen)
        let fileHandle = respPayload.subdata(in: 0..<8).withUnsafeBytes { $0.load(as: UInt64.self) }.littleEndian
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
        _ = try connection.receiveRawData(40) // 等待确认状态
    }
    
    private func afcFileClose(connection: LockdownConnection, handle: UInt64) throws {
        var payload = Data()
        var handleLE = handle.littleEndian
        withUnsafeBytes(of: &handleLE) { payload.append(contentsOf: $0) }
        
        let header = makeAFCHeader(operation: 0x00000014, packetNum: connection.nextPacketNum(), payloadLength: payload.count, thisLength: 48)
        var packet = header
        packet.append(payload)
        try connection.sendRawData(packet)
        _ = try connection.receiveRawData(40)
    }
    
    private func makeAFCHeader(operation: UInt64, packetNum: UInt64, payloadLength: Int, thisLength: Int = 40) -> Data {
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

// MARK: - 基础 Lockdown 流式网络连接类

final class LockdownConnection: NSObject, StreamDelegate {
    private var inputStream: InputStream?
    private var outputStream: OutputStream?
    private var packetCounter: UInt64 = 0
    private var inputOpened = false
    private var outputOpened = false
    private var connectionError: Error?
    public var currentStage: String = "未初始化"
    
    init(host: String, port: Int) throws {
        super.init()
        var rs: InputStream?
        var ws: OutputStream?
        Stream.getStreamsToHost(withName: host, port: port, inputStream: &rs, outputStream: &ws)
        
        guard let input = rs, let output = ws else {
            throw NSError(domain: "LockdownConnection", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建 Socket 流"])
        }
        
        self.inputStream = input
        self.outputStream = output
        
        input.delegate = self
        output.delegate = self
        
        if Thread.isMainThread {
            input.schedule(in: .main, forMode: .common)
            output.schedule(in: .main, forMode: .common)
        } else {
            DispatchQueue.main.sync {
                input.schedule(in: .main, forMode: .common)
                output.schedule(in: .main, forMode: .common)
            }
        }
        
        input.open()
        output.open()
        
        // 等待底层 TCP 三次握手真正完成
        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if Thread.isMainThread {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            } else {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if let err = connectionError {
                close()
                throw err
            }
            if outputOpened && (output.hasSpaceAvailable || inputOpened) {
                break
            }
        }
        
        if !outputOpened {
            close()
            throw NSError(domain: "LockdownConnection", code: 2, userInfo: [NSLocalizedDescriptionKey: "连接 \(host):\(port) 超时"])
        }
    }
    
    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        if eventCode.contains(.openCompleted) {
            if aStream === inputStream { inputOpened = true }
            if aStream === outputStream { outputOpened = true }
        }
        if eventCode.contains(.errorOccurred) {
            connectionError = aStream.streamError
        }
    }
    
    func close() {
        if let input = inputStream {
            if Thread.isMainThread {
                input.remove(from: .main, forMode: .common)
            } else {
                DispatchQueue.main.async { input.remove(from: .main, forMode: .common) }
            }
            input.close()
        }
        if let output = outputStream {
            if Thread.isMainThread {
                output.remove(from: .main, forMode: .common)
            } else {
                DispatchQueue.main.async { output.remove(from: .main, forMode: .common) }
            }
            output.close()
        }
        inputStream = nil
        outputStream = nil
    }
    
    func nextPacketNum() -> UInt64 {
        packetCounter += 1
        return packetCounter
    }
    
    func upgradeToTLS(identity: SecIdentity) throws {
        guard let input = inputStream, let output = outputStream else { return }
        
        connectionError = nil
        
        let sslSettings: [CFString: Any] = [
            kCFStreamSSLValidatesCertificateChain: kCFBooleanFalse as Any,
            kCFStreamSSLPeerName: kCFNull as Any,
            kCFStreamSSLIsServer: kCFBooleanFalse as Any,
            kCFStreamSSLCertificates: [identity] as CFArray
        ]
        
        CFReadStreamSetProperty(input, CFStreamPropertyKey(rawValue: kCFStreamPropertySSLSettings), sslSettings as CFTypeRef)
        CFWriteStreamSetProperty(output, CFStreamPropertyKey(rawValue: kCFStreamPropertySSLSettings), sslSettings as CFTypeRef)
        
        CFReadStreamSetProperty(input, CFStreamPropertyKey(rawValue: kCFStreamPropertySocketSecurityLevel), StreamSocketSecurityLevel.negotiatedSSL.rawValue as CFTypeRef)
        CFWriteStreamSetProperty(output, CFStreamPropertyKey(rawValue: kCFStreamPropertySocketSecurityLevel), StreamSocketSecurityLevel.negotiatedSSL.rawValue as CFTypeRef)
        
        // 等待 TLS 握手协商完成
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if Thread.isMainThread {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            } else {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if let err = connectionError {
                throw err
            }
            if output.hasSpaceAvailable {
                break
            }
        }
    }
    
    func sendReceivePlist(_ dict: [String: Any]) throws -> [String: Any] {
        try sendPlist(dict)
        return try receivePlist()
    }
    
    func sendPlist(_ dict: [String: Any]) throws {
        var enriched = dict
        if enriched["Label"] == nil {
            enriched["Label"] = "Gnoix"
        }
        let plistData = try PropertyListSerialization.data(fromPropertyList: enriched, format: .xml, options: 0)
        var length = UInt32(plistData.count).bigEndian
        var packet = Data()
        withUnsafeBytes(of: &length) { packet.append(contentsOf: $0) }
        packet.append(plistData)
        try sendRawData(packet)
    }
    
    func receivePlist() throws -> [String: Any] {
        let lengthData = try receiveRawData(4)
        let length = lengthData.withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
        guard length > 0 && length < 10_000_000 else {
            throw NSError(domain: "LockdownConnection", code: 3, userInfo: [NSLocalizedDescriptionKey: "无效的 Plist 数据长度: \(length)"])
        }
        let payloadData = try receiveRawData(Int(length))
        guard let plist = try PropertyListSerialization.propertyList(from: payloadData, options: [], format: nil) as? [String: Any] else {
            throw NSError(domain: "LockdownConnection", code: 4, userInfo: [NSLocalizedDescriptionKey: "无法解析返回的 PropertyList"])
        }
        return plist
    }
    
    func sendRawData(_ data: Data) throws {
        var totalWritten = 0
        let count = data.count
        let deadline = Date().addingTimeInterval(45.0)
        
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            while totalWritten < count {
                if Date() > deadline {
                    throw NSError(domain: "LockdownConnection", code: 5, userInfo: [NSLocalizedDescriptionKey: "写入数据超时"])
                }
                guard let output = outputStream else {
                    throw NSError(domain: "LockdownConnection", code: 6, userInfo: [NSLocalizedDescriptionKey: "Socket 已关闭"])
                }
                if output.hasSpaceAvailable {
                    let written = output.write(base + totalWritten, maxLength: count - totalWritten)
                    if written < 0 {
                        throw output.streamError ?? NSError(domain: "LockdownConnection", code: 7, userInfo: [NSLocalizedDescriptionKey: "Socket 写入错误"])
                    }
                    totalWritten += written
                } else {
                    if Thread.isMainThread {
                        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                    } else {
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                }
            }
        }
    }
    
    func receiveRawData(_ count: Int) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        var totalRead = 0
        let deadline = Date().addingTimeInterval(45.0)
        
        while totalRead < count {
            if Date() > deadline {
                throw NSError(domain: "LockdownConnection", code: 8, userInfo: [NSLocalizedDescriptionKey: "读取数据超时"])
            }
            guard let input = inputStream else {
                throw NSError(domain: "LockdownConnection", code: 9, userInfo: [NSLocalizedDescriptionKey: "Socket 已关闭"])
            }
            if input.hasBytesAvailable {
                let bytesRead = input.read(&buffer[totalRead], maxLength: count - totalRead)
                if bytesRead < 0 {
                    throw input.streamError ?? NSError(domain: "LockdownConnection", code: 10, userInfo: [NSLocalizedDescriptionKey: "Socket 读取错误"])
                } else if bytesRead == 0 {
                    if input.streamStatus == .atEnd {
                        throw NSError(domain: "LockdownConnection", code: 11, userInfo: [NSLocalizedDescriptionKey: "对端关闭连接 (阶段: \(currentStage))"])
                    } else {
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                } else {
                    totalRead += bytesRead
                }
            } else {
                if Thread.isMainThread {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                } else {
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
        }
        return Data(buffer)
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
