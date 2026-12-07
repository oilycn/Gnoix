import Foundation
import Darwin
import ZIPFoundation

/// 基于 iOS 17+ 原生 RemotePairing CDTunnel + RSD 协议栈的端内直装引擎
public final class SideRemoteInstallerService {
    public static let shared = SideRemoteInstallerService()
    
    private var adapter: OpaquePointer?
    private var handshake: OpaquePointer?
    /// CoreDeviceProxy 隧道期间必须持续回答 lockdownd 的 Marco/Polo，否则系统会挂断隧道。
    private var heartbeat: LockdownHeartbeat?
    private let connectionLock = NSRecursiveLock()
    private var lastConnectFailTime: Date?
    private var lastConnectFailError: Error?
    private var lastConnectedPairingUDID: String?
    
    public static let rsdPort: UInt16 = 49152
    public static let lockdownPort: UInt16 = 62078
    
    private init() {
        RemotePairingPortDiscoverer.shared.start()
        
        // 监听应用切回前台与活跃状态：主动清理旧隧道 FFI 缓存，杜绝「先开 Gnoix 后开 VPN」导致的旧 Socket 54 ConnectionReset 错误
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppForegroundOrNetworkChange),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppForegroundOrNetworkChange),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        
        _ = SideFFI.logInit?({ _, msg in
            guard let msg = msg else { return }
            let log = String(cString: msg)
            let trimmed = log.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty ||
               trimmed.hasPrefix("DEBUG") ||
               trimmed.hasPrefix("TRACE") ||
               trimmed.contains("idevice::") ||
               trimmed.contains("hyper_util") ||
               trimmed.contains("jktcp::adapter") ||
               trimmed.contains("recv_rppairing") ||
               trimmed.contains("Read dictionary") ||
               trimmed.contains("DeviceCertificate") ||
               trimmed.contains("attemptPairVerify") ||
               trimmed.contains("Freeing provider") ||
               trimmed.contains("tunnel dial: opening") {
                return
            }
            // 仅输出关键提示与异常
            if trimmed.contains("ERROR") || trimmed.contains("failed") || trimmed.contains("panic") {
                NSLog("[SideRust] ⚠️ %s", msg)
            }
        }, nil)
    }
    
    public var isConnected: Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        return adapter != nil && handshake != nil
    }
    
    public func disconnect() {
        connectionLock.lock()
        self.lastConnectFailTime = nil
        self.lastConnectFailError = nil
        let oldHandshake = self.handshake
        let oldAdapter = self.adapter
        self.handshake = nil
        self.adapter = nil

        // 若存在活跃的常驻 TXM 调试会话，保留旧隧道句柄与 heartbeat 直到最后一个 TXM 会话结束再释放，
        // 避免无关的 AFC/安装重连把正在运行的游戏/模拟器 JIT 调试通道连带踢断。
        let keepAliveForTXM = retainTunnelIfTXMActive(adapter: oldAdapter, handshake: oldHandshake)
        if !keepAliveForTXM {
            heartbeat?.stop()
            heartbeat = nil
        }
        connectionLock.unlock()

        if !keepAliveForTXM {
            if let oldHandshake {
                SideFFI.rsdHandshakeFree(oldHandshake)
            }
            if let oldAdapter {
                SideFFI.adapterFree(oldAdapter)
            }
        }
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
        disconnect()
    }
    
    @objc @MainActor private func handleAppForegroundOrNetworkChange() {
        // 持久保活策略：绝不主动断开已建立的 adapter / handshake 隧道！
        // 通过免 Wi-Fi 断网卡点或 VPN 打通的本地通道在恢复数据流量、拉起控制中心或切出应用再返回后依然持久存活，
        // 可直接零感知复用于后续的续签、IPA 桌面安装与 JIT 挂载。
        // 仅清除失败冷却计时，确保此前未连接成功、切出开启 VPN 后返回时可立即发起新连接。
        connectionLock.lock()
        self.lastConnectFailTime = nil
        self.lastConnectFailError = nil
        connectionLock.unlock()
    }
    
    // MARK: - 错误类型包装
    public struct FFIError: LocalizedError, CustomStringConvertible {
        public let code: Int32
        public let subCode: Int32
        public let message: String
        
        public var isPairVerifyExpiredOrMismatched: Bool {
            let lower = message.lowercased()
            return lower.contains("early eof") ||
                   lower.contains("unexpectedeof") ||
                   lower.contains("pair-verify") ||
                   lower.contains("pair_verify")
        }
        
        public var isConnectionResetOrVPNInterference: Bool {
            let lower = message.lowercased()
            return lower.contains("connection reset by peer") ||
                   lower.contains("connectionreset") ||
                   lower.contains("code: 54") ||
                   lower.contains("code 54") ||
                   lower.contains("os { code: 54")
        }
        
        public var isConnectionRefused: Bool {
            let lower = message.lowercased()
            return lower.contains("connection refused") ||
                   lower.contains("connectionrefused") ||
                   lower.contains("code: 61") ||
                   lower.contains("code 61") ||
                   lower.contains("os { code: 61")
        }
        
        public var isTimeoutOrUnreachable: Bool {
            let lower = message.lowercased()
            return lower.contains("operation timed out") ||
                   lower.contains("timedout") ||
                   lower.contains("timed out") ||
                   lower.contains("no route to host") ||
                   lower.contains("code: 60") ||
                   lower.contains("code: 65")
        }
        
        public var isBundleIDConflictOrInvalid: Bool {
            let lower = message.lowercased()
            return lower.contains("0xe8008018") ||
                   lower.contains("0xe8008020") ||
                   lower.contains("0xe8008022") ||
                   lower.contains("applicationalreadyinstalled") ||
                   lower.contains("bundleidentifierconflict") ||
                   lower.contains("duplicateidentifier") ||
                   lower.contains("mismatchedapplicationidentifierentitlement")
        }
        
        public var isProvisioningProfileOrEntitlementsError: Bool {
            let lower = message.lowercased()
            return lower.contains("0xe8008015") ||
                   lower.contains("0xe8008016") ||
                   lower.contains("applicationverificationfailed") ||
                   lower.contains("validentitlements") ||
                   lower.contains("provisioning profile")
        }
        
        public var isInvalidService: Bool {
            let lower = message.lowercased()
            return lower.contains("invalidservice") || lower.contains("invalid service")
        }
        
        public var errorDescription: String? {
            if isConnectionResetOrVPNInterference {
                return "本地/局域网连接被强制重置 (Connection reset by peer)。\n🔍 常见原因与排查方案：\n1. 【VPN / 代理软件拦截】：若当前手机开启了小火箭 (Shadowrocket)、Clash、Surge、Loon、Stash 等代理软件，其虚拟网卡会拦截或篡改 127.0.0.1 / 10.7.0.1 回环流量，导致与系统安装服务握手被掐断。请在代理软件中将 127.0.0.1、10.7.0.1 设为「直连/绕过代理」，或暂时关闭 VPN 后重试；\n2. 【配对凭证在系统端失效】：若手机刚刚重启或更新，系统 RemotePairing 守护进程会直接重置连接，请在设置中重新生成并导入配对文件；\n3. 【推荐免配对直装】：亦可直接在设置中点击【本地 OTA 直装】，免 VPN、免配对文件直接安装到桌面！"
            }
            if isPairVerifyExpiredOrMismatched {
                return "RemotePairing 配对凭证被系统拒绝对接 (early eof)。\n🔍 常见原因与排查方案：\n1. 【配对失效】：手机刚刚重启、系统更新或配对时间过长，导致系统端作废了旧配对凭证；\n2. 【UDID 不匹配】：导入的配对文件非当前真机生成。\n💡 解决办法：请在「设置 - 自动签名」中重新通过无线或电脑配对生成并导入最新配对文件即可！"
            }
            if isConnectionRefused {
                return "本地安装服务端口连接被拒绝 (Connection refused)。\n🔍 常见原因与排查方案：\n1. 【无线同步未开启】：系统尚未开放 49152 调试同步服务。请确保手机已连接 Wi-Fi，且此前在电脑 iTunes/Finder 中开启过「通过 Wi-Fi 与此 iPhone 同步」；\n2. 【设备锁屏】：请保持手机解锁状态；\n3. 【备选通道】：可使用【本地 OTA 直装】免配对秒装。"
            }
            if isTimeoutOrUnreachable {
                return "连接目标端口超时或网络不可达。\n🔍 建议确认：手机已连接有效 Wi-Fi 且局域网未开启 AP 隔离；蜂窝网络下请开启 LocalDevVPN (10.7.0.1) 回环或使用【本地 OTA 直装】。"
            }
            if isBundleIDConflictOrInvalid {
                return "Bundle ID 标识符冲突或不匹配。\n🔍 常见原因与排查方案：\n1. 桌面上已存在相同 Bundle ID 但证书不同的旧应用，请先在桌面上长按删除该应用后重试；\n2. 或在签名设置中修改 Bundle ID（例如增加随机后缀）后重新签名安装。"
            }
            if isProvisioningProfileOrEntitlementsError {
                return "应用签名或描述文件校验未通过 (0xe8008015 / 0xe8008016)。\n🔍 建议排查：当前真机 UDID 是否在证书设备列表中，或应用包含了个人免费证书不支持的权限（可在设置中开启「权限自动清洗」后重试）。"
            }
            if isInvalidService {
                return "当前 iOS 系统不支持该远程隧道子服务 (InvalidService)，常见于 iOS 17.0 ~ 17.3 未开放 CoreDeviceProxy，系统将自动降级至兼容通道完成续签或安装。"
            }
            return "系统安装通信异常 (状态码: \(code), 子码: \(subCode)): \(message)。\n💡 建议排查：1. 检查是否开启了第三方 VPN 代理；2. 重新导入配对文件；3. 尝试【本地 OTA 直装】。"
        }
        public var description: String { errorDescription ?? "" }
    }
    
    private func ffiError(_ err: UnsafeMutablePointer<IdeviceFfiError>?, _ fallback: String) -> FFIError? {
        guard let err = err else { return nil }
        let rawAddr = UInt(bitPattern: err)
        // 在 64 位 iOS 上，合法堆对象内存地址位于 0x100000000 以上 (4GB 以上)
        // 任何小于 0x100000000 或者等于 0xffffffff / 0xffffffffffffffff 都是非法的标量错误码，绝不能当指针解引用
        if rawAddr < 0x100000000 || rawAddr == UInt(bitPattern: -1) || (rawAddr & 0xffffffff) == 0xffffffff {
            let intCode = Int32(truncatingIfNeeded: rawAddr)
            if intCode == 0 { return nil }
            return FFIError(code: intCode, subCode: 0, message: "\(fallback) (状态码: \(intCode))")
        }
        let code = err.pointee.code
        let sub = err.pointee.sub_code
        let msg = err.pointee.message.flatMap { String(validatingUTF8: $0) } ?? fallback
        return FFIError(code: code, subCode: sub, message: msg.isEmpty ? fallback : msg)
    }
    
    private func check(_ err: UnsafeMutablePointer<IdeviceFfiError>?, _ fallback: String) throws {
        if let error = ffiError(err, fallback) { throw error }
    }
    
    private func fail(_ message: String) -> FFIError {
        return FFIError(code: -1, subCode: 0, message: message)
    }
    
    // MARK: - 网络接口探测
    private func getTunnelHostCandidates() -> [String] {
        NetworkInterface.lanIPv4Entries().map(\.address)
    }
    
    // MARK: - 建立 iOS 17+ RemotePairing CDTunnel 隧道
    private func connectRemotePairing(deviceIP: String, pairingFilePath: String, hostname: String, port: UInt16 = SideRemoteInstallerService.rsdPort, extraHosts: [String] = []) throws {
        var pf: OpaquePointer?
        try pairingFilePath.withCString { p in
            try check(SideFFI.rpPairingFileRead(p, &pf), "无法读取 RemotePairing 凭证: \(pairingFilePath)")
        }
        guard let pairingFile = pf else { throw fail("配对文件指针为空") }
        
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard deviceIP.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            throw fail("非法的设备 IP 地址: \(deviceIP)")
        }
        
        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        var failureKind = TunnelFailureNone
        
        // 将候选本机 IP 列表 (10.7.0.1, Wi-Fi IP, 127.0.0.1 等) 传给 extra_hosts，确保 createListener 第二阶段 CDTunnel 端口在任何虚拟网卡/局域网路由下均能连通
        let cHostDuplicates: [UnsafeMutablePointer<CChar>?] = extraHosts.map { strdup($0) }
        defer {
            for ptr in cHostDuplicates {
                if let ptr { free(ptr) }
            }
        }
        let constHostPointers: [UnsafePointer<CChar>?] = cHostDuplicates.map { $0.map { UnsafePointer($0) } }
        
        let err: UnsafeMutablePointer<IdeviceFfiError>?
        if let multihostFn = SideFFI.tunnelCreateRppairingMultihost {
            err = withUnsafePointer(to: &addr) { aptr in
                aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    hostname.withCString { host in
                        constHostPointers.withUnsafeBufferPointer { extraBuf in
                            multihostFn(
                                sa, socklen_t(MemoryLayout<sockaddr_in>.stride),
                                host, pairingFile, nil, nil,
                                extraBuf.baseAddress, UInt(extraBuf.count), &failureKind,
                                &newAdapter, &newHandshake
                            )
                        }
                    }
                }
            }
        } else if let rppairingFn = SideFFI.tunnelCreateRppairing {
            err = withUnsafePointer(to: &addr) { aptr in
                aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    hostname.withCString { host in
                        rppairingFn(
                            sa, socklen_t(MemoryLayout<sockaddr_in>.stride),
                            host, pairingFile, nil, nil,
                            &newAdapter, &newHandshake
                        )
                    }
                }
            }
        } else {
            throw fail("底层 RemotePairing 隧道引擎未就绪")
        }
        
        if let raw = ffiError(err, "tunnel_create_rppairing 握手失败") {
            NSLog("[SideRemoteInstaller] CDTunnel 握手失败 (failureKind=%u): %@", failureKind.rawValue, raw.description)
            throw raw
        }
        
        guard newAdapter != nil, newHandshake != nil else {
            throw fail("创建隧道未返回有效句柄")
        }
        
        disconnect()
        self.adapter = newAdapter
        self.handshake = newHandshake
        NSLog("[SideRemoteInstaller] 🎉 iOS 17+ RemotePairing CDTunnel 隧道已成功建立 (%@:%d)！", deviceIP, port)
    }
    
    // MARK: - 本地回环/虚拟网卡动态高端口 (49152..65535) 极速并发自愈探测器
    /// 当 Bonjour 广播被 VPN 虚拟网卡或路由器 AP 隔离阻断时，直接在本机回环/LocalDevVPN 地址上毫秒级扫描开放的 RPPairing 端口
    private func scanLocalDynamicRemotePairingPorts(on host: String, excluding: Set<UInt16>, maxResults: Int = 4) -> [UInt16] {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            return []
        }
        
        var foundPorts: [UInt16] = []
        let batchSize = 96
        let startPort = 49152
        let endPort = 65535
        var current = startPort
        
        while current <= endPort && foundPorts.count < maxResults {
            let batchEnd = min(current + batchSize - 1, endPort)
            var sockets: [(fd: Int32, port: UInt16)] = []
            sockets.reserveCapacity(batchSize)
            
            for p in current...batchEnd {
                let port = UInt16(p)
                if port == Self.lockdownPort || excluding.contains(port) { continue }
                
                let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
                guard sock >= 0 else { continue }
                
                var noSigPipe: Int32 = 1
                _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                
                let flags = fcntl(sock, F_GETFL, 0)
                _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
                
                var targetAddr = addr
                targetAddr.sin_port = port.bigEndian
                
                let res = withUnsafePointer(to: &targetAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                
                if res == 0 {
                    foundPorts.append(port)
                    Darwin.close(sock)
                } else if errno == EINPROGRESS {
                    sockets.append((sock, port))
                } else {
                    Darwin.close(sock)
                }
            }
            
            if !sockets.isEmpty {
                var pfds: [pollfd] = sockets.map { pollfd(fd: $0.fd, events: Int16(POLLOUT), revents: 0) }
                // 本地 10.7.0.1 / 局域网本机回环延迟 < 1ms，5ms 足以完成内核 SYN-ACK 判定
                let pollRes = Darwin.poll(&pfds, nfds_t(pfds.count), 5)
                if pollRes > 0 {
                    for i in 0..<pfds.count {
                        let rev = pfds[i].revents
                        if (rev & Int16(POLLOUT)) != 0 && (rev & Int16(POLLERR | POLLHUP)) == 0 {
                            var err: Int32 = 0
                            var errLen = socklen_t(MemoryLayout<Int32>.size)
                            if getsockopt(sockets[i].fd, SOL_SOCKET, SO_ERROR, &err, &errLen) == 0 && err == 0 {
                                foundPorts.append(sockets[i].port)
                            }
                        }
                    }
                }
                for item in sockets {
                    Darwin.close(item.fd)
                }
            }
            
            current = batchEnd + 1
        }
        
        if !foundPorts.isEmpty {
            NSLog("[SideRemoteInstaller] ⚡️ 本地高端口自愈扫描在 %@ 上发现开放端口: %@", host, foundPorts.map { String($0) }.joined(separator: ", "))
        }
        return foundPorts
    }
    
    // MARK: - 建立 CoreDeviceProxy (Lockdown 双向证书隧道)
    private func connectCoreDeviceProxy(deviceIP: String, pairingFilePath: String, hostname: String) throws {
        var pf: OpaquePointer?
        try pairingFilePath.withCString { p in
            try check(SideFFI.idevicePairingFileRead(p, &pf), "无法读取 Lockdown 凭证: \(pairingFilePath)")
        }
        guard let pairingFile = pf else { throw fail("Lockdown 凭证句柄为空") }
        var pairingFileOwned = true
        defer { if pairingFileOwned { SideFFI.idevicePairingFileFree(pairingFile) } }
        
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        guard deviceIP.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            throw fail("非法的设备 IP: \(deviceIP)")
        }
        
        var provider: OpaquePointer?
        let providerError = withUnsafePointer(to: &addr) { aptr in
            aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                hostname.withCString { label in
                    SideFFI.ideviceTcpProviderNew(sa, pairingFile, label, &provider)
                }
            }
        }
        if providerError == nil { pairingFileOwned = false }
        try check(providerError, "idevice_tcp_provider_new 失败")
        guard let provider else { throw fail("Lockdown provider 为空") }
        defer { SideFFI.ideviceProviderFree(provider) }
        
        // iOS 只保留一个 pairing heartbeat：先停掉旧的，再用当前 provider 新建并回答 Marco/Polo。
        // 没有 heartbeat 时，CoreDeviceProxy 完成 TLS 后会在 tunnel 请求上被 lockdownd 直接挂断。
        // iOS 17.0 ~ 17.3 根本没有 CoreDeviceProxy 服务，跳过 heartbeat 等待，直接快速失败并降级。
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let supportsCoreDeviceProxy = (osVer.majorVersion > 17)
            || (osVer.majorVersion == 17 && osVer.minorVersion >= 4)
        heartbeat?.stop()
        heartbeat = nil
        let newHeartbeat = supportsCoreDeviceProxy ? startHeartbeat(provider, deviceIP: deviceIP) : nil

        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        do {
            try check(SideFFI.tunnelCreateUsb(provider, &newAdapter, &newHandshake), "CoreDeviceProxy 隧道连接失败")
            guard newAdapter != nil, newHandshake != nil else {
                throw fail("CoreDeviceProxy 未返回有效句柄")
            }
        } catch {
            newHeartbeat?.stop()
            throw error
        }

        disconnect()
        self.adapter = newAdapter
        self.handshake = newHandshake
        self.heartbeat = newHeartbeat
        NSLog("[SideRemoteInstaller] 🎉 CoreDeviceProxy Lockdown 隧道已成功建立！")
    }

    /// 启动并等待 lockdownd 的首个 Marco；失败时返回 nil，调用方仍继续尝试隧道（与 SideInstaller 行为一致）。
    private func startHeartbeat(_ provider: OpaquePointer, deviceIP: String) -> LockdownHeartbeat? {
        guard let connect = SideFFI.heartbeatConnect else {
            NSLog("[SideRemoteInstaller] ⚠️ IDevice 未导出 heartbeat_connect，CoreDeviceProxy 可能被系统挂断")
            return nil
        }
        var client: OpaquePointer?
        let errPtr = connect(provider, &client)
        if let err = ffiError(errPtr, "heartbeat_connect failed") {
            NSLog("[SideRemoteInstaller] ⚠️ lockdownd heartbeat 启动失败: %@", err.description)
            return nil
        }
        guard let client else { return nil }
        let hb = LockdownHeartbeat(client: client, deviceIP: deviceIP)
        if !hb.waitUntilAnswered(timeout: 5.0) {
            NSLog("[SideRemoteInstaller] ⚠️ lockdownd heartbeat 5 秒内未收到首个 Marco，仍继续尝试隧道")
        }
        return hb
    }
    
    // MARK: - 统一连接接口 (带 Single-Flight 并发合并互斥锁与防风暴冷却)
    public func ensureConnected(pairing: PairingFile, targetIP: String = "10.7.0.1") throws {
        var lastErr: Error? = nil
        let maxAttempts = 3
        for attempt in 1...maxAttempts {
            do {
                try ensureConnectedInternal(pairing: pairing, targetIP: targetIP)
                return
            } catch {
                lastErr = error
                if let ffi = error as? FFIError, ffi.isPairVerifyExpiredOrMismatched {
                    NSLog("[SideRemoteInstaller] 🛑 系统明确挂断 pair-verify (early eof)，配对凭证在系统端已失效，终止盲目重试")
                    throw ffi
                }
                if let ffi = error as? FFIError, ffi.isInvalidService {
                    NSLog("[SideRemoteInstaller] ⚡️ 系统返回 InvalidService（当前 iOS 版本未开放该隧道服务），立即终止盲目重试并降级至兼容通道")
                    throw ffi
                }
                if attempt < maxAttempts {
                    NSLog("[SideRemoteInstaller] ⚠️ 第 %d/%d 次连接尝试未成功 (%@)，指数退避自愈重试...", attempt, maxAttempts, error.localizedDescription)
                    let sleepNs = UInt64(attempt) * 120_000_000
                    usleep(useconds_t(sleepNs / 1000))
                }
            }
        }
        if let err = lastErr {
            throw err
        }
    }

    private func ensureConnectedInternal(pairing: PairingFile, targetIP: String = "10.7.0.1") throws {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        
        if isConnected {
            if lastConnectedPairingUDID == nil || lastConnectedPairingUDID == pairing.udid {
                return
            }
            disconnect()
        }
        
        // 防并发风暴冷却：若同一配对文件在 1.5 秒内刚刚完整扫描失败过，直接复用错误避免启动双线程重复盲扫
        if let failTime = lastConnectFailTime,
           Date().timeIntervalSince(failTime) < 1.5,
           lastConnectedPairingUDID == pairing.udid,
           let prevErr = lastConnectFailError {
            throw prevErr
        }
        
        // 准备沙盒临时配对文件
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("SideRemoteInstaller")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let pairingPath = tmpDir.appendingPathComponent("pairing_record.plist").path
        
        // 提取或重组 XML Plist
        var plistDict: [String: Any] = [:]
        if let raw = pairing.rawData,
           let parsed = (try? PropertyListSerialization.propertyList(from: raw, options: [], format: nil)) as? [String: Any] {
            plistDict = parsed
        } else {
            if let irk = pairing.altIRKData { plistDict["alt_irk"] = irk }
            if let rIdent = pairing.remoteIdentifier ?? pairing.hostID { plistDict["identifier"] = rIdent }
            if let pub = pairing.ed25519PublicKeyData { plistDict["public_key"] = pub }
            if let priv = pairing.ed25519PrivateKeyData { plistDict["private_key"] = priv }
            if let hc = pairing.hostCertificateData { plistDict["HostCertificate"] = hc }
            if let hk = pairing.hostPrivateKeyData { plistDict["HostPrivateKey"] = hk }
            if let dc = pairing.deviceCertificateData { plistDict["DeviceCertificate"] = dc }
            if let rc = pairing.rootCertificateData { plistDict["RootCertificate"] = rc }
            if let buid = pairing.systemBUID { plistDict["SystemBUID"] = buid }
            if let hid = pairing.hostID { plistDict["HostID"] = hid }
        }
        
        let data = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
        try data.write(to: URL(fileURLWithPath: pairingPath))
        
        let hasRemote = plistDict["alt_irk"] != nil || plistDict["private_key"] != nil
        let hasLockdown = plistDict["HostCertificate"] != nil && plistDict["HostPrivateKey"] != nil
        let identStr = (plistDict["identifier"] as? String) ?? "无"
        let pubKeyB64 = (plistDict["public_key"] as? Data)?.base64EncodedString() ?? "无"
        NSLog("[SideRemoteInstaller] 🔑 当前配对文件详情: identifier=%@, public_key=%@", identStr, pubKeyB64)
        
        // 收集候选连接目标 IP 地址 (全面兼容 LocalDevVPN、小火箭/Loon/Stash 代理以及软路由 10.7.0.1 回环反弹)
        var candidateIPs: [String] = []
        
        let isNoWiFi = CellularNetworkChecker.shared.isNoWiFi
        let isVPNActive = LoopbackVPNManager.shared.is10_7_LoopbackActive
        if isNoWiFi {
            NSLog("[SideRemoteInstaller] 📱 识别到当前未连接 Wi-Fi (纯蜂窝移动环境)，自动启用免 Wi-Fi 蜂窝直通通道")
        }
        
        // 1. 优先加入明确指定的目标 IP
        if !targetIP.isEmpty && !candidateIPs.contains(targetIP) {
            candidateIPs.append(targetIP)
        }
        
        let utunInfo = LoopbackVPNManager.shared.getActiveUtunInfo()
        
        // 2. 始终加入 10.7.0.1 标准回环地址 (支持 WireGuard 本地虚拟网卡与软路由 NAT 反弹；因有下方 isHostPortReachable 毫秒级非阻塞预检，绝不阻塞界面)
        // 在免 Wi-Fi 蜂窝网络或已开启标准回环 VPN 模式下将其置于首位，确保直连 TUN 网卡
        if isNoWiFi || (isVPNActive && utunInfo.ipAddress?.hasPrefix("10.7.0.") == true) {
            if !candidateIPs.contains("10.7.0.1") {
                candidateIPs.insert("10.7.0.1", at: 0)
            }
        } else {
            if !candidateIPs.contains("10.7.0.1") {
                candidateIPs.append("10.7.0.1")
            }
        }
        
        // 3. 若检测到小火箭、Loon、Stash 等代理分配的 utun 虚拟网卡 IP，加入其自身 IP 与网段网关
        // 注意：仅当 utun 是标准 10.7.0.* 回环网段时网关才是本机；其它第三方代理网段网关是远端服务器，不能置顶以防 ConnectionReset
        if let uip = utunInfo.ipAddress {
            let parts = uip.split(separator: ".")
            if parts.count == 4 {
                let gateway = "\(parts[0]).\(parts[1]).\(parts[2]).1"
                if uip.hasPrefix("10.7.0.") {
                    if !candidateIPs.contains(gateway) { candidateIPs.insert(gateway, at: 0) }
                    if !candidateIPs.contains(uip) { candidateIPs.insert(uip, at: 1) }
                } else {
                    if !candidateIPs.contains(uip) { candidateIPs.append(uip) }
                    if !candidateIPs.contains(gateway) { candidateIPs.append(gateway) }
                }
            }
        }
        
        // 4. 加入本地局域网候选 IP (仅在连接 Wi-Fi 时加入局域网 IP；纯蜂窝模式下严禁加入，避免向无效内网发起超时等待)
        if !isNoWiFi {
            for host in getTunnelHostCandidates() {
                if !candidateIPs.contains(host) {
                    candidateIPs.append(host)
                }
            }
        }
        if !candidateIPs.contains("127.0.0.1") {
            candidateIPs.append("127.0.0.1")
        }
        
        // 收集候选 RemotePairing 端口列表：
        // 智能自适应：仅在已连接 Wi-Fi 时才执行 Bonjour 阻塞等待；若未连接 Wi-Fi，跳过 Bonjour 等待直接使用缓存与自愈端口
        if !isNoWiFi && hasRemote && RemotePairingPortDiscoverer.shared.allDiscoveredPorts.isEmpty {
            RemotePairingPortDiscoverer.shared.waitForDiscoveryIfNeeded(timeout: 1.0)
        }
        
        var candidatePorts: [UInt16] = []
        
        // 🌟 关键：无论何种网络，Bonjour 动态发现的真实端口永远具备最高优先级！
        for p in RemotePairingPortDiscoverer.shared.allDiscoveredPorts where p > 0 && !candidatePorts.contains(p) {
            candidatePorts.append(p)
        }
        if let disc = RemotePairingPortDiscoverer.shared.discoveredPort, disc > 0 && !candidatePorts.contains(disc) {
            candidatePorts.append(disc)
        }
        
        // 其次加入历史保存成功的端口与标准 49152
        let savedPort = UInt16(UserDefaults.standard.integer(forKey: "DiscoveredRemotePairingPort"))
        if savedPort > 0 && !candidatePorts.contains(savedPort) {
            candidatePorts.append(savedPort)
        }
        if !candidatePorts.contains(Self.rsdPort) {
            candidatePorts.append(Self.rsdPort)
        }
        
        // 若处于 Wi-Fi 环境，补充常规候选高端口
        if !isNoWiFi {
            for fallback in [49153, 49154, 49155] {
                let p = UInt16(fallback)
                if !candidatePorts.contains(p) {
                    candidatePorts.append(p)
                }
            }
        }
        
        NSLog("[SideRemoteInstaller] 正在连接设备，候选 IP 列表: %@, 候选端口: %@, 模式: %@, 凭证模式: (Remote: %@, Lockdown: %@)",
              candidateIPs.joined(separator: ", "),
              candidatePorts.map { String($0) }.joined(separator: ", "),
              isNoWiFi ? "免Wi-Fi蜂窝直通" : "标准局域网",
              hasRemote ? "有" : "无", hasLockdown ? "有" : "无")
        
        var lastErr: Error? = nil
        let checkTimeout = isNoWiFi ? 0.15 : 0.35
        
        // 1. 优先尝试 iOS 17+ RemotePairing 隧道路由
        if hasRemote {
            var triedPorts = Set<UInt16>()
            for ip in candidateIPs {
                for port in candidatePorts {
                    triedPorts.insert(port)
                    // 毫秒级预检：若端口无响应则秒级跳过，杜绝进入 C/Rust 层触发 75 秒套接字超时导致界面卡死
                    guard LoopbackVPNManager.isHostPortReachable(host: ip, ports: [Int(port)], timeoutSeconds: checkTimeout) else {
                        continue
                    }
                    do {
                        NSLog("[SideRemoteInstaller] 尝试通过 RemotePairing 连接 IP: %@:%d (超时预检: %.2fs)", ip, port, checkTimeout)
                        try connectRemotePairing(deviceIP: ip, pairingFilePath: pairingPath, hostname: "Gnoix", port: port, extraHosts: candidateIPs)
                        RemotePairingPortDiscoverer.shared.recordDiscoveredPort(port)
                        if isNoWiFi {
                            NSLog("[SideRemoteInstaller] 🎉 免 Wi-Fi 蜂窝直连通道握手成功！(IP: %@:%d)", ip, port)
                        }
                        self.lastConnectedPairingUDID = pairing.udid
                        self.lastConnectFailTime = nil
                        self.lastConnectFailError = nil
                        return
                    } catch {
                        lastErr = error
                        NSLog("[SideRemoteInstaller] IP: %@:%d 的 RemotePairing 路由连接未成功: %@", ip, port, error.localizedDescription)
                        if let ffi = error as? FFIError, (ffi.isPairVerifyExpiredOrMismatched || ffi.isConnectionResetOrVPNInterference) {
                            // 端口可达但系统直接掐断握手，说明配对凭证在系统端失效或被 VPN 代理重置，立即中断其它无效端口探测
                            throw ffi
                        }
                    }
                }
            }
            
            // 1.5 核心自愈：仅当 Bonjour 完全未发现任何可用端口时，才尝试本地动态端口盲扫自愈；
            // 若 Bonjour 已经发现有效端口，严禁向无关随机端口发起连接，杜绝 Rust 阻塞卡死！
            if !isNoWiFi && RemotePairingPortDiscoverer.shared.allDiscoveredPorts.isEmpty {
                for ip in candidateIPs where ip != "127.0.0.1" {
                    let scannedPorts = scanLocalDynamicRemotePairingPorts(on: ip, excluding: triedPorts, maxResults: 5)
                    for port in scannedPorts {
                        triedPorts.insert(port)
                        do {
                            NSLog("[SideRemoteInstaller] ⚡️ 尝试通过自愈扫描到的动态 RemotePairing 端口连接: %@:%d", ip, port)
                            try connectRemotePairing(deviceIP: ip, pairingFilePath: pairingPath, hostname: "Gnoix", port: port, extraHosts: candidateIPs)
                            RemotePairingPortDiscoverer.shared.recordDiscoveredPort(port)
                            self.lastConnectedPairingUDID = pairing.udid
                            self.lastConnectFailTime = nil
                            self.lastConnectFailError = nil
                            return
                        } catch {
                            lastErr = error
                            NSLog("[SideRemoteInstaller] IP: %@:%d 的动态端口 RemotePairing 连接未成功: %@", ip, port, error.localizedDescription)
                        }
                    }
                }
            }
        }
        
        // 2. 备用尝试 CoreDeviceProxy (Lockdown) 路由
        if hasLockdown {
            for ip in candidateIPs {
                // 若该 IP 连不上 62078 则秒级跳过，避免长时间阻塞
                guard LoopbackVPNManager.isHostPortReachable(host: ip, ports: [62078], timeoutSeconds: 0.3) else {
                    continue
                }
                do {
                    NSLog("[SideRemoteInstaller] 尝试通过 CoreDeviceProxy 连接 IP: %@", ip)
                    try connectCoreDeviceProxy(deviceIP: ip, pairingFilePath: pairingPath, hostname: "Gnoix")
                    self.lastConnectedPairingUDID = pairing.udid
                    self.lastConnectFailTime = nil
                    self.lastConnectFailError = nil
                    return
                } catch {
                    if lastErr == nil {
                        lastErr = error
                    }
                    NSLog("[SideRemoteInstaller] IP: %@ 的 CoreDeviceProxy 路由连接未成功: %@", ip, error.localizedDescription)
                    if let ffi = error as? FFIError, ffi.isInvalidService {
                        break
                    }
                }
            }
        }
        
        let finalError = lastErr ?? fail("配对凭证缺少有效的 RemotePairing 或 Lockdown 密钥，或无法连接至设备")
        self.lastConnectedPairingUDID = pairing.udid
        self.lastConnectFailTime = Date()
        self.lastConnectFailError = finalError
        throw finalError
    }
    
    // MARK: - AFC 暂存推送 (标准生产模式：解包 IPA 并推送 <AppName>.app 目录至 /PublicStaging/<AppName>.app)
    
    private struct BundleEntry {
        let relativePath: String
        let isDirectory: Bool
        let size: Int
    }

    private func bundleEntries(_ root: String) throws -> [BundleEntry] {
        let fm = FileManager.default
        guard let walker = fm.enumerator(atPath: root) else { throw fail("无法枚举目录: \(root)") }
        var entries: [BundleEntry] = []
        for case let relative as String in walker {
            let path = (root as NSString).appendingPathComponent(relative)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            // 直接读取属性，不解析软链接，避免外部链接或损坏链接引发异常
            let size = isDir.boolValue ? 0
                : ((try? fm.attributesOfItem(atPath: path)[.size]) as? Int) ?? 0
            entries.append(BundleEntry(relativePath: relative, isDirectory: isDir.boolValue, size: size))
        }
        return entries
    }


    private func makeDirectory(_ afc: OpaquePointer, _ path: String) throws {
        NSLog("[SideRemoteInstaller] [AFC] 正在创建目录: %@", path)
        let err = path.withCString { SideFFI.makeDirectory(afc, $0) }
        if let err = err {
            if let ffiErr = ffiError(err, "创建目录失败: \(path)") {
                // AFC_E_OBJECT_EXISTS = 8，如果目录已存在，记录并安全跳过
                if ffiErr.code == 8 || ffiErr.subCode == 8 || ffiErr.message.contains("ObjectExists") || ffiErr.message.contains("exists") {
                    NSLog("[SideRemoteInstaller] [AFC] 目录已存在，跳过: %@", path)
                    return
                }
                NSLog("[SideRemoteInstaller] [AFC] ⚠️ 创建目录返回错误: %@, %@", path, ffiErr.description)
                throw ffiErr
            }
        }
        NSLog("[SideRemoteInstaller] [AFC] 目录创建成功: %@", path)
    }

    private func uploadFile(_ afc: OpaquePointer, localPath: String, remotePath: String) throws -> Int {
        let fileURL = URL(fileURLWithPath: localPath)
        let localHandle = try FileHandle(forReadingFrom: fileURL)
        defer { try? localHandle.close() }
        
        var file: OpaquePointer?
        let openErr = remotePath.withCString { SideFFI.fileOpen(afc, $0, AfcWrOnly, &file) }
        try check(openErr, "afc_file_open 失败: \(remotePath)")
        guard let file else { throw fail("AFC 文件句柄为空: \(remotePath)") }
        defer { _ = SideFFI.fileClose(file) }

        let chunkSize = 256 * 1024
        var totalWritten = 0
        while true {
            var writeError: Error?
            var bytesRead = 0
            autoreleasepool {
                let chunkData = localHandle.readData(ofLength: chunkSize)
                bytesRead = chunkData.count
                if bytesRead > 0 {
                    chunkData.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        let err = SideFFI.fileWrite(file, base, bytesRead)
                        if let ffi = ffiError(err, "afc_file_write 写入失败: \(remotePath) (偏移: \(totalWritten), 大小: \(bytesRead))") {
                            writeError = ffi
                        }
                    }
                    totalWritten += bytesRead
                }
            }
            if let err = writeError { throw err }
            if bytesRead < chunkSize { break }
        }
        return totalWritten
    }

    private func uploadBundle(
        _ afc: OpaquePointer,
        bundlePath: String,
        remoteRoot: String,
        onProgress: ((Double) -> Void)? = nil
    ) throws {


        let entries = try bundleEntries(bundlePath)
        
        // 1. 预先建立根目录与所有子目录层级 (精细打点)
        NSLog("[SideRemoteInstaller] [AFC] mkdir root: %@", remoteRoot)
        try makeDirectory(afc, remoteRoot)
        NSLog("[SideRemoteInstaller] [AFC] mkdir root finished")
        
        let dirEntries = entries.filter { $0.isDirectory }.sorted {
            $0.relativePath.components(separatedBy: "/").count < $1.relativePath.components(separatedBy: "/").count
        }
        for entry in dirEntries {
            let dirPath = "\(remoteRoot)/\(entry.relativePath)"
            try makeDirectory(afc, dirPath)
        }
        NSLog("[SideRemoteInstaller] [AFC] 所有子目录创建完成，共 %d 个", dirEntries.count)
        
        let files = entries.filter { !$0.isDirectory }
        let totalBytes = files.reduce(0) { $0 + UInt64($1.size) }
        var uploadedBytes: UInt64 = 0
        var lastLogDate = Date()
        
        NSLog("[SideRemoteInstaller] [AFC] 开始推送文件，共 %d 个文件，总计 %llu 字节", files.count, totalBytes)
        
        for file in files {
            let localPath = (bundlePath as NSString).appendingPathComponent(file.relativePath)
            let remotePath = "\(remoteRoot)/\(file.relativePath)"
            
            let bytes = try uploadFile(afc, localPath: localPath, remotePath: remotePath)
            uploadedBytes += UInt64(bytes)
            
            let frac = min(1.0, Double(uploadedBytes) / Double(max(1, totalBytes)))
            onProgress?(frac)
            
            if Date().timeIntervalSince(lastLogDate) > 0.8 || uploadedBytes >= totalBytes {
                NSLog("[SideRemoteInstaller] [AFC] 推送进度: %.1f%% (%llu/%llu 字节, %@)",
                      frac * 100, uploadedBytes, totalBytes, file.relativePath)
                lastLogDate = Date()
            }
        }
        NSLog("[SideRemoteInstaller] [AFC] 所有文件推送完成！")
    }

    private final class ProgressBox {
        let callback: (String, Double) -> Void
        var maxProgress: UInt64 = 0
        var isCompleted: Bool = false
        init(callback: @escaping (String, Double) -> Void) {
            self.callback = callback
        }
    }

    // MARK: - 端内安装入口 (标准 iOS 官方 IPA 直装通道)
    public func installIPA(
        packageURL: URL,
        bundleID: String,
        pairingFile: PairingFile,
        onProgress: @escaping (String, Double) -> Void
    ) async throws {
        onProgress("正在准备应用安装包...", 0.05)
        
        let fileManager = FileManager.default
        let finalIPAURL: URL
        var tempStagingIPA: URL? = nil
        
        if packageURL.pathExtension.lowercased() == "ipa" {
            finalIPAURL = packageURL
            NSLog("[SideRemoteInstaller] 直接使用标准 IPA 安装包: %@", finalIPAURL.path)
        } else {
            // 输入为 .app 散装目录，打包为标准规范的 Payload/*.app IPA 压缩包以保证 Unix 权限与软链接完整性
            NSLog("[SideRemoteInstaller] 检测到输入为 App 目录，正在打包为标准 IPA 安装包: %@", packageURL.path)
            onProgress("正在打包应用安装包...", 0.08)
            let tempDir = fileManager.temporaryDirectory.appendingPathComponent("gnoix_ipa_\(UUID().uuidString)")
            let payloadDir = tempDir.appendingPathComponent("Payload")
            try fileManager.createDirectory(at: payloadDir, withIntermediateDirectories: true)
            var appDirName = packageURL.lastPathComponent
            if let underscoreIdx = appDirName.firstIndex(of: "_"), appDirName.hasSuffix(".app") {
                let prefix = String(appDirName[..<underscoreIdx])
                if UUID(uuidString: prefix) != nil {
                    appDirName = String(appDirName[appDirName.index(after: underscoreIdx)...])
                }
            }
            let destApp = payloadDir.appendingPathComponent(appDirName)
            try fileManager.copyItem(at: packageURL, to: destApp)
            
            let tempIPA = fileManager.temporaryDirectory.appendingPathComponent("install_\(UUID().uuidString).ipa")
            try fileManager.zipItem(at: tempDir, to: tempIPA, shouldKeepParent: false)
            try? fileManager.removeItem(at: tempDir)
            
            finalIPAURL = tempIPA
            tempStagingIPA = tempIPA
        }
        defer {
            if let tmp = tempStagingIPA {
                try? fileManager.removeItem(at: tmp)
            }
        }
        
        AutoSignManager.log(">>> [桌面安装] 目标应用 Bundle ID: \(bundleID)")
        
        // 3. 建立或复用持久 RSD 隧道与 AFC 传输通道；
        //    iOS 16 ~ 17.3.1（无 CoreDeviceProxy / RSD）或仅含传统 Lockdown 凭证时，
        //    直接使用基于 OpenSSL.framework 的原生 Lockdown 62078 引擎完成 AFC 上传与 installation_proxy 安装
        //    （彻底绕过 IDevice Lockdown-over-TCP 的 BrokenPipe/early eof 与苹果 CFStream 的 OSStatus -9807）。
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let isPre174 = (osVer.majorVersion < 17) || (osVer.majorVersion == 17 && osVer.minorVersion < 4)
        var afcHandle: OpaquePointer? = nil
        var lockdownProvider: OpaquePointer? = nil
        var useLockdownProvider = false
        defer {
            if let afcHandle {
                SideFFI.clientFree(afcHandle)
            }
            if let lockdownProvider {
                SideFFI.ideviceProviderFree(lockdownProvider)
            }
        }

        do {
            if isPre174 && pairingFile.hasLockdownCredentials {
                throw fail("当前系统为 iOS \(osVer.majorVersion).\(osVer.minorVersion)，直接启用 OpenSSL Lockdown 62078 安装通道")
            }
            guard pairingFile.hasRemotePairingCredentials else {
                throw fail("配对文件仅包含传统 Lockdown 凭证，直接启用 OpenSSL Lockdown 62078 安装通道")
            }
            onProgress("正在连接 iOS 17 RSD 隧道 (RemotePairing)...", 0.15)
            AutoSignManager.log(">>> [桌面安装] 正在建立或复用 RemotePairing RSD 隧道...")
            afcHandle = try await connectAfcWithPersistenceAndGlitchSupport(pairing: pairingFile, onProgress: onProgress)
            guard self.adapter != nil, self.handshake != nil else {
                throw fail("设备未连接")
            }
            AutoSignManager.log(">>> [桌面安装] ✅ RSD 隧道与 AFC 传输通道已就绪")
            NSLog("[SideRemoteInstaller] RSD AFC 客户端连接成功！")
        } catch let rsdError {
            guard pairingFile.hasLockdownCredentials else {
                throw rsdError
            }
            NSLog("[SideRemoteInstaller] ⚡️ 切换至 OpenSSL 原生 Lockdown 62078 安装通道 (%@)...", rsdError.localizedDescription)
            AutoSignManager.log(">>> [桌面安装] 启用 OpenSSL 原生 Lockdown 62078 通道 (兼容 iOS 16 ~ 17.3.1)...")
            onProgress("正在连接 OpenSSL Lockdown 62078 通道...", 0.16)
            do {
                try await LockdownInstallationClient.shared.installSignedApp(
                    packageURL: finalIPAURL,
                    bundleID: bundleID,
                    pairingFile: pairingFile
                ) { state in
                    switch state {
                    case .discoveringEndpoint:
                        onProgress("正在探测本地 Lockdown 62078 通道...", 0.20)
                    case .connectingLockdown(let host):
                        onProgress("正在连接 Lockdown (\(host):62078)...", 0.24)
                    case .authenticating:
                        onProgress("正在进行 OpenSSL Lockdown 双向 TLS 认证...", 0.28)
                    case .uploadingPackage(let p):
                        onProgress("正在通过 AFC 上传安装包 (\(Int(p * 100))%)...", 0.30 + p * 0.40)
                    case .installing(let status, let p):
                        onProgress("系统安装中: \(status) (\(Int(p * 100))%)...", 0.70 + p * 0.30)
                    case .completed:
                        onProgress("安装完成", 1.0)
                    case .idle, .failed:
                        break
                    }
                }
                AutoSignManager.log(">>> [桌面安装] 🎉 已通过 OpenSSL Lockdown 62078 通道完成安装！")
                return
            } catch let lockdownError {
                NSLog("[SideRemoteInstaller] OpenSSL Lockdown 62078 安装失败: %@", lockdownError.localizedDescription)
                if isPre174 || !pairingFile.hasRemotePairingCredentials {
                    throw lockdownError
                }
                throw fail("\(rsdError.localizedDescription)\n（OpenSSL Lockdown 62078 降级亦未通过：\(lockdownError.localizedDescription)）")
            }
        }
        guard let afc = afcHandle else {
            throw fail("AFC 传输通道未就绪")
        }
        
        // 确保 PublicStaging 目录存在 (注意：AFC jail 相对路径绝无前导斜杠)
        // 使用固定文件名覆盖写入，避免多次安装/续签在 /PublicStaging 持续堆积 50MB+ 历史临时包
        let stagingDir = "PublicStaging"
        try? makeDirectory(afc, stagingDir)
        let remoteIPAFileName = "\(stagingDir)/gnoix_staging.ipa"
        
        NSLog("[SideRemoteInstaller] 🚀 开始向设备暂存区流式高速推送完整 IPA: %@", remoteIPAFileName)
        AutoSignManager.log(">>> [桌面安装] 正在向设备暂存区流式推送安装包: \(remoteIPAFileName)")
        
        let fileAttrs = try? fileManager.attributesOfItem(atPath: finalIPAURL.path)
        let totalBytes = (fileAttrs?[.size] as? Int) ?? 0
        guard totalBytes > 0 else {
            throw fail("待安装的 IPA 文件为空或不可读: \(finalIPAURL.lastPathComponent)")
        }
        let localFileHandle = try FileHandle(forReadingFrom: finalIPAURL)
        defer { try? localFileHandle.close() }
        
        var remoteFileHandle: OpaquePointer?
        let openErr = remoteIPAFileName.withCString { SideFFI.fileOpen(afc, $0, AfcWrOnly, &remoteFileHandle) }
        try check(openErr, "afc_file_open 失败: \(remoteIPAFileName)")
        guard let remoteFileHandle else { throw fail("AFC 文件句柄为空: \(remoteIPAFileName)") }
        var remoteClosed = false
        defer {
            if !remoteClosed {
                _ = SideFFI.fileClose(remoteFileHandle)
            }
        }
        
        let chunkSize = 256 * 1024
        var offset = 0
        while true {
            var writeError: Error?
            var bytesRead = 0
            autoreleasepool {
                let chunkData = localFileHandle.readData(ofLength: chunkSize)
                bytesRead = chunkData.count
                if bytesRead > 0 {
                    chunkData.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        let writeErr = SideFFI.fileWrite(remoteFileHandle, base, bytesRead)
                        if let ffi = ffiError(writeErr, "afc_file_write 写入失败: \(remoteIPAFileName)") {
                            writeError = ffi
                        }
                    }
                    offset += bytesRead
                    let frac = min(1.0, Double(offset) / Double(max(1, totalBytes)))
                    let currentP = 0.20 + frac * 0.55
                    onProgress("正在向设备写入安装包 (\(Int(frac * 100))%)...", currentP)
                }
            }
            if let err = writeError { throw err }
            if bytesRead < chunkSize { break }
        }
        
        // 显式关闭远端文件并校验写入字节数，确保传输未截断后再触发 installd
        let closeErr = SideFFI.fileClose(remoteFileHandle)
        remoteClosed = true
        try check(closeErr, "afc_file_close 失败: \(remoteIPAFileName)")
        
        guard offset == totalBytes else {
            throw fail("IPA 推送字节数校验失败：本地 \(totalBytes) 字节，实际写入 \(offset) 字节，已中止安装以防损坏")
        }
        
        let mbText = String(format: "%.1f MB", Double(offset) / (1024.0 * 1024.0))
        NSLog("[SideRemoteInstaller] IPA 包推送并校验完成 (大小: %ld 字节 / %@)，就绪于: %@", offset, mbText, remoteIPAFileName)
        AutoSignManager.log(">>> [桌面安装] ✅ IPA 安装包推送并校验完成 (\(mbText), \(offset) 字节)")
        
        // 5. 调用 installation_proxy 完成桌面安装 (按 SideStore / idevice 规范传 nil，底层自动采用标准 Developer ClientOptions)
        onProgress("正在调用系统服务完成桌面安装...", 0.80)
        AutoSignManager.log(">>> [桌面安装] 正在调用系统 installation_proxy 服务写入桌面...")
        
        let isHostApp = bundleID.caseInsensitiveCompare(Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix") == .orderedSame
        if isHostApp {
            NSLog("[SideRemoteInstaller] 💡 检测到目标为宿主应用自身 (Gnoix)，启用自刷新交接保护机制...")
            AutoSignManager.log(">>> [桌面安装] 💡 检测到目标为宿主应用自身 (Gnoix)")
            AutoSignManager.log(">>> [桌面安装] ℹ️ iOS installd 正在物理覆盖写入桌面。系统将在写入后自动退出前台应用，此为正常更新交接机制，退回桌面后重新点击图标即可生效！")
            
            UserDefaults.standard.set(true, forKey: "Gnoix_HostResignCompletedPendingRestart")
            UserDefaults.standard.synchronize()
        }
        
        // 申请系统后台执行任务，确保即使退回桌面，底层 socket 通信亦不被挂起中断
        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "SideAppInstallation") {
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
                bgTask = .invalid
            }
        }
        defer {
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
                bgTask = .invalid
            }
        }
        
        let contextBox = ProgressBox(callback: onProgress)
        let contextPtr = Unmanaged.passRetained(contextBox).toOpaque()
        defer {
            Unmanaged<ProgressBox>.fromOpaque(contextPtr).release()
        }
        
        let rsdAdapter = self.adapter
        let rsdHandshake = self.handshake
        let capturedLockdownProvider = lockdownProvider
        let capturedUseLockdown = useLockdownProvider
        let installErr: UnsafeMutablePointer<IdeviceFfiError>? = await withCheckedContinuation { continuation in
            let ipaPath = remoteIPAFileName
            DispatchQueue.global(qos: .userInitiated).async {
                NSLog("[SideRemoteInstaller] 正在专用后台线程连接 installation_proxy (Lockdown模式=%d)...", capturedUseLockdown ? 1 : 0)
                var ip: OpaquePointer?
                let connErr: UnsafeMutablePointer<IdeviceFfiError>?
                if capturedUseLockdown {
                    if let provider = capturedLockdownProvider, let connectFn = SideFFI.installationProxyConnect {
                        connErr = connectFn(provider, &ip)
                    } else {
                        continuation.resume(returning: nil)
                        return
                    }
                } else {
                    guard let adapter = rsdAdapter, let handshake = rsdHandshake else {
                        continuation.resume(returning: nil)
                        return
                    }
                    connErr = SideFFI.installationProxyConnectRsd(adapter, handshake, &ip)
                }
                if let connErr = connErr {
                    continuation.resume(returning: connErr)
                    return
                }
                guard let ip = ip else {
                    continuation.resume(returning: nil)
                    return
                }
                defer { _ = SideFFI.installationProxyClientFree(ip) }
                
                NSLog("[SideRemoteInstaller] installation_proxy 连接成功，发送安装请求: %@", ipaPath)
                
                if isHostApp {
                    // 如果是宿主自身，延时 0.5 秒退到后台释放文件锁，避免与 installd 产生前台锁死
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        UIControl().sendAction(NSSelectorFromString("suspend"), to: UIApplication.shared, for: nil)
                        UIApplication.shared.perform(NSSelectorFromString("suspend"))
                    }
                }
                
                // 关键修正：options 必须传递 nil！若传递非空外部 plist 指针将触发 Rust 底层 Tag 解引用 panic
                let err = ipaPath.withCString { p in
                    SideFFI.installationProxyInstallWithCallback(ip, p, nil, { progress, ctx in
                        NSLog("[SideRemoteInstaller] installation_proxy 回调进度: %llu%%", progress)
                        AutoSignManager.log(">>> [桌面安装] 系统安装进度: \(progress)%")
                        if let ctx = ctx {
                            let box = Unmanaged<ProgressBox>.fromOpaque(ctx).takeUnretainedValue()
                            box.maxProgress = max(box.maxProgress, progress)
                            if progress >= 100 {
                                box.isCompleted = true
                            }
                            let frac = 0.80 + (Double(progress) / 100.0) * 0.20
                            box.callback("正在安装至主屏幕 (\(progress)%)...", frac)
                        }
                    }, contextPtr)
                }
                continuation.resume(returning: err)
            }
        }
        
        // 关键防护：如果 installation_proxy 报告进度已经达到 100% (或者 >= 70% 且返回的是 EOF/通道正常关闭)，
        // 则表示 iOS 系统的 installd 守护进程已经完成了主屏幕注册与桌面写入。
        if contextBox.isCompleted || contextBox.maxProgress >= 100 {
            NSLog("[SideRemoteInstaller] 🎉 installation_proxy 回调进度已达 100%%，应用已成功安装至主屏幕！")
            AutoSignManager.log(">>> [桌面安装] 🎉 installation_proxy 回调 100%，已成功写入桌面！")
        } else if let err = installErr {
            let ffi = ffiError(err, "桌面安装写入失败")
            let errMsg = (ffi?.message ?? "").lowercased()
            if contextBox.maxProgress >= 70 && (errMsg.contains("eof") || errMsg.contains("closed") || errMsg.contains("reset") || errMsg.contains("broken pipe")) {
                NSLog("[SideRemoteInstaller] 🎉 installation_proxy 进度已达 %llu%% 且收到连接结束信号 (%@)，应用已成功安装！", contextBox.maxProgress, errMsg)
                AutoSignManager.log(">>> [桌面安装] 🎉 进度已达 \(contextBox.maxProgress)%，通道正常关闭，已成功写入桌面！")
            } else {
                AutoSignManager.log(">>> [桌面安装] ❌ installation_proxy 报错: \(ffi?.description ?? "未知错误")")
                try check(installErr, "桌面安装写入失败")
            }
        }
        
        NSLog("[SideRemoteInstaller] 🎉 installation_proxy 安装调用成功！")
        AutoSignManager.log(">>> [桌面安装] 🎉 全部安装流程完成！")
        onProgress("🎉 安装成功！已成功写入主屏幕桌面！", 1.0)
        
        if isHostApp {
            AutoSignManager.log(">>> [桌面安装] 🎉 宿主重签覆盖写入完成！即将退出旧实例，请从 iPad 桌面重新打开 Gnoix。")
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            exit(0)
        }
    }
    
    // MARK: - 通过 iOS 17+ 原生 RemotePairing RSD 隧道直接注入 7 天描述文件 (SideStore 官方方案，免重装应用/秒级生效)
    public func installProvisioningProfile(profileData: Data, pairing: PairingFile, skipWaitForNetworkRestore: Bool = false) async throws {
        var lastError: Error? = nil
        
        // 1. 常规快速尝试 (若处于 Wi-Fi，或本地 10.7.0.1 / WireGuard 隧道正处于活跃状态，毫秒级直接完成，绝不无故打扰用户)
        do {
            try performInstallProvisioningProfile(profileData: profileData, pairing: pairing)
            NSLog("[SideRemoteInstaller] 🎉 初次尝试直接注入成功！(本地通道活跃，无需断网)")
            return
        } catch {
            lastError = error
            disconnect()
            if let ffi = error as? FFIError, ffi.isInvalidService {
                NSLog("[SideRemoteInstaller] ⚡️ 检测到系统不支持该远程隧道服务 (InvalidService)，跳过 VPN 回环与断网重试，秒级降级至兼容通道")
                throw ffi
            }
            NSLog("[SideRemoteInstaller] 初次常规注入未直接通过: %@，准备切换自愈方案...", error.localizedDescription)
        }
        
        // 1.1 关键自愈：若当前检测到本地 VPN (10.7.0.1 / utun) 已处于活跃状态，
        // 初次失败通常是由于「先开 Gnoix 后开 VPN」导致的旧 Socket 重置，断开后立即使用 VPN 新通道快速重试一次！
        let isVPNActive = LoopbackVPNManager.shared.is10_7_LoopbackActive
        if isVPNActive {
            NSLog("[SideRemoteInstaller] ⚡️ 检测到本地 VPN 回环通道已激活，正在使用重置后的新通道极速重试注入...")
            try? await Task.sleep(nanoseconds: 300_000_000)
            do {
                try performInstallProvisioningProfile(profileData: profileData, pairing: pairing)
                NSLog("[SideRemoteInstaller] 🎉 VPN 回环通道重试直接注入成功！")
                return
            } catch {
                lastError = error
                NSLog("[SideRemoteInstaller] VPN 回环通道重试未通过: %@", error.localizedDescription)
                disconnect()
            }
        }
        
        // 2. 交互式感知弹窗方案：若处于未连接 Wi-Fi (纯蜂窝) 环境且常规注入未通，无条件启动断网卡点引导流程！
        if CellularNetworkChecker.shared.isNoWiFi {
            NSLog("[SideRemoteInstaller] 📱 纯蜂窝免 Wi-Fi 环境系统监听休眠，启动交互式断网感知注入流程...")
            
            await MainActor.run {
                AutoSignManager.shared.cellularGlitchStep = .waitingForTurnOff
                AutoSignManager.shared.statusMessage = "📱 请下拉控制中心轻点关闭「蜂窝网络」，App 会自动感知断网并注入..."
            }
            
            // 实时感知等待用户下拉控制中心关闭蜂窝网络 (零快捷指令跳转，100% 保持前台)
            let didTurnOff = await CellularNetworkChecker.shared.waitForCellularToTurnOff(timeoutSeconds: 40.0)
            let isGlitchActive = await MainActor.run { AutoSignManager.shared.cellularGlitchStep != .idle }
            
            if didTurnOff && isGlitchActive {
                await MainActor.run {
                    AutoSignManager.shared.cellularGlitchStep = .capturingHandshake
                    AutoSignManager.shared.statusMessage = "⚡️ 已检测到断网，正在趁系统网络切换缝隙注入描述文件..."
                }
                
                // 留出 0.8 秒让 iOS 内核调度本地虚拟网卡路由
                try? await Task.sleep(nanoseconds: 800_000_000)
                
                self.disconnect()
                do {
                    try performInstallProvisioningProfile(profileData: profileData, pairing: pairing)
                    NSLog("[SideRemoteInstaller] 🎉🎉 交互式断网卡点注入成功！")
                    
                    await MainActor.run {
                        AutoSignManager.shared.cellularGlitchStep = .waitingForTurnOn
                        AutoSignManager.shared.statusMessage = "🎉 描述文件已成功注入！请在控制中心重新打开「蜂窝网络」恢复上网。"
                    }
                    
                    if !skipWaitForNetworkRestore {
                        // 异步等待用户重新开启蜂窝网络（或超时自动完成）
                        _ = await CellularNetworkChecker.shared.waitForNetworkToRestore(timeoutSeconds: 25.0)
                    }
                    await MainActor.run {
                        AutoSignManager.shared.cellularGlitchStep = .idle
                    }
                    return
                } catch {
                    lastError = error
                    NSLog("[SideRemoteInstaller] 交互式断网注入失败: %@", error.localizedDescription)
                    await MainActor.run {
                        AutoSignManager.shared.cellularGlitchStep = .idle
                    }
                }
            } else {
                NSLog("[SideRemoteInstaller] 等待关闭蜂窝网络超时或用户已取消")
                await MainActor.run {
                    AutoSignManager.shared.cellularGlitchStep = .idle
                }
            }
        }
        
        // 3. 最终常规重试一次 (若网络刚恢复或处于 Wi-Fi)
        do {
            try performInstallProvisioningProfile(profileData: profileData, pairing: pairing)
            NSLog("[SideRemoteInstaller] 🎉 兜底注入成功！")
            return
        } catch {
            lastError = error
            disconnect()
        }
        
        if let err = lastError {
            throw err
        }
    }
    
    /// 通用 RSD 子服务连接器：优先零开销复用已建立的持久隧道（如免 Wi-Fi 卡点打通的通道），仅当旧连接真实失效时才自动重连
    private func connectSubServiceWithAutoHeal(
        pairing: PairingFile,
        serviceName: String,
        connector: (OpaquePointer, OpaquePointer, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    ) throws -> OpaquePointer {
        let hadExistingConnection = isConnected
        try ensureConnected(pairing: pairing)
        guard let adapter = self.adapter, let handshake = self.handshake else {
            throw fail("RemotePairing CDTunnel 隧道未建立")
        }
        
        var client: OpaquePointer?
        if let firstErr = ffiError(connector(adapter, handshake, &client), "无法通过 RSD 建立 \(serviceName) 会话") {
            if hadExistingConnection {
                NSLog("[SideRemoteInstaller] 🔄 复用的持久隧道在连接 %@ 时已失效 (%@)，正在自动重连新通道...", serviceName, firstErr.description)
                disconnect()
                try ensureConnected(pairing: pairing)
                guard let newAdapter = self.adapter, let newHandshake = self.handshake else {
                    throw fail("RemotePairing CDTunnel 隧道未建立")
                }
                try check(connector(newAdapter, newHandshake, &client), "无法通过 RSD 建立 \(serviceName) 会话")
            } else {
                throw firstErr
            }
        }
        guard let validClient = client else {
            throw fail("\(serviceName) 客户端句柄为空")
        }
        return validClient
    }
    
    /// 桌面安装专用 AFC 连接器：优先直接复用免 Wi-Fi 持久通道；若尚未打通且处于纯蜂窝环境，自动支持断网卡点打通并持久保活
    private func connectAfcWithPersistenceAndGlitchSupport(
        pairing: PairingFile,
        onProgress: @escaping (String, Double) -> Void
    ) async throws -> OpaquePointer {
        var lastError: Error?
        
        // 1. 优先直接复用现有持久通道或常规直连
        do {
            let afc = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "AFC") { adapter, handshake, outClient in
                SideFFI.connectRsd(adapter, handshake, outClient)
            }
            NSLog("[SideRemoteInstaller] 🎉 直接建立/复用 RSD AFC 传输通道成功！")
            return afc
        } catch {
            lastError = error
            NSLog("[SideRemoteInstaller] 初次建立 AFC 通道未通过: %@", error.localizedDescription)
            disconnect()
            if let ffi = error as? FFIError, ffi.isPairVerifyExpiredOrMismatched {
                throw ffi
            }
        }
        
        // 1.1 若检测到本地 VPN 回环通道已激活，短暂等待路由收敛后重试一次
        if LoopbackVPNManager.shared.is10_7_LoopbackActive {
            try? await Task.sleep(nanoseconds: 300_000_000)
            do {
                let afc = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "AFC") { adapter, handshake, outClient in
                    SideFFI.connectRsd(adapter, handshake, outClient)
                }
                return afc
            } catch {
                lastError = error
                disconnect()
                if let ffi = error as? FFIError, ffi.isPairVerifyExpiredOrMismatched {
                    throw ffi
                }
            }
        }
        
        // 2. 若处于纯蜂窝免 Wi-Fi 环境且尚未打通持久通道，自动启动断网卡点感知引导打通隧道
        if CellularNetworkChecker.shared.isNoWiFi {
            NSLog("[SideRemoteInstaller] 📱 纯蜂窝免 Wi-Fi 环境安装应用，启动交互式断网感知打通持久通道...")
            onProgress("📱 请下拉控制中心关闭「蜂窝网络」以打通免 Wi-Fi 安装通道...", 0.16)
            
            await MainActor.run {
                AutoSignManager.shared.cellularGlitchStep = .waitingForTurnOff
                AutoSignManager.shared.statusMessage = "📱 请下拉控制中心轻点关闭「蜂窝网络」，App 会自动打通安装通道..."
            }
            
            let didTurnOff = await CellularNetworkChecker.shared.waitForCellularToTurnOff(timeoutSeconds: 15.0)
            let isGlitchActive = await MainActor.run { AutoSignManager.shared.cellularGlitchStep != .idle }
            
            if didTurnOff && isGlitchActive {
                await MainActor.run {
                    AutoSignManager.shared.cellularGlitchStep = .capturingHandshake
                    AutoSignManager.shared.statusMessage = "⚡️ 已检测到断网，正在趁隙锁定本地安装通道..."
                }
                
                try? await Task.sleep(nanoseconds: 800_000_000)
                self.disconnect()
                
                do {
                    let afc = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "AFC") { adapter, handshake, outClient in
                        SideFFI.connectRsd(adapter, handshake, outClient)
                    }
                    NSLog("[SideRemoteInstaller] 🎉🎉 免 Wi-Fi 断网卡点成功打通 AFC 安装通道（通道已持久保活）！")
                    
                    await MainActor.run {
                        AutoSignManager.shared.cellularGlitchStep = .waitingForTurnOn
                        AutoSignManager.shared.statusMessage = "🎉 通道已锁定并开始安装！您现在可以重新打开「蜂窝网络」。"
                    }
                    
                    // 异步监听恢复上网并自动收起引导状态，不阻塞当前正在进行的本地 IPA 传输安装
                    Task {
                        _ = await CellularNetworkChecker.shared.waitForNetworkToRestore(timeoutSeconds: 25.0)
                        await MainActor.run {
                            if AutoSignManager.shared.cellularGlitchStep == .waitingForTurnOn {
                                AutoSignManager.shared.cellularGlitchStep = .idle
                            }
                        }
                    }
                    return afc
                } catch {
                    lastError = error
                    await MainActor.run {
                        AutoSignManager.shared.cellularGlitchStep = .idle
                    }
                }
            } else {
                await MainActor.run {
                    AutoSignManager.shared.cellularGlitchStep = .idle
                }
            }
        }
        
        // 3. 最终兜底重试
        do {
            return try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "AFC") { adapter, handshake, outClient in
                SideFFI.connectRsd(adapter, handshake, outClient)
            }
        } catch {
            lastError = error
            disconnect()
            throw lastError ?? error
        }
    }

    /// 建立传统 Lockdown (62078) Provider 句柄，专供 iOS 16 ~ 17.3.1 等未开放 CoreDeviceProxy 的系统直连 misagent 服务
    private func createLockdownProvider(pairing: PairingFile) throws -> OpaquePointer {
        guard pairing.hasLockdownCredentials else {
            throw fail("配对文件不含传统 Lockdown 证书")
        }
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("SideRemoteInstaller")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let pairingPath = tmpDir.appendingPathComponent("pairing_record_lockdown.plist").path

        var plistDict: [String: Any] = [:]
        if let raw = pairing.rawData,
           let parsed = (try? PropertyListSerialization.propertyList(from: raw, options: [], format: nil)) as? [String: Any] {
            plistDict = parsed
        } else {
            if let hc = pairing.hostCertificateData { plistDict["HostCertificate"] = hc }
            if let hk = pairing.hostPrivateKeyData { plistDict["HostPrivateKey"] = hk }
            if let dc = pairing.deviceCertificateData { plistDict["DeviceCertificate"] = dc }
            if let rc = pairing.rootCertificateData { plistDict["RootCertificate"] = rc }
            if let buid = pairing.systemBUID { plistDict["SystemBUID"] = buid }
            if let hid = pairing.hostID { plistDict["HostID"] = hid }
        }
        let data = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
        try data.write(to: URL(fileURLWithPath: pairingPath))

        var candidateIPs: [String] = ["10.7.0.1"]
        if let uip = LoopbackVPNManager.shared.getActiveUtunInfo().ipAddress {
            let parts = uip.split(separator: ".")
            if parts.count == 4 {
                let gw = "\(parts[0]).\(parts[1]).\(parts[2]).1"
                if !candidateIPs.contains(gw) { candidateIPs.append(gw) }
            }
            if !candidateIPs.contains(uip) { candidateIPs.append(uip) }
        }
        if !CellularNetworkChecker.shared.isNoWiFi {
            for host in getTunnelHostCandidates() where !candidateIPs.contains(host) {
                candidateIPs.append(host)
            }
        }
        if !candidateIPs.contains("127.0.0.1") {
            candidateIPs.append("127.0.0.1")
        }

        var lastError: Error?
        for ip in candidateIPs {
            guard LoopbackVPNManager.isHostPortReachable(host: ip, ports: [Int(Self.lockdownPort)], timeoutSeconds: 0.3) else {
                continue
            }
            var pf: OpaquePointer?
            let readErr = pairingPath.withCString { p in
                SideFFI.idevicePairingFileRead(p, &pf)
            }
            if let err = ffiError(readErr, "无法读取 Lockdown 凭证") {
                lastError = err
                continue
            }
            guard let pairingHandle = pf else { continue }

            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            guard ip.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
                SideFFI.idevicePairingFileFree(pairingHandle)
                continue
            }

            var provider: OpaquePointer?
            let provErr = withUnsafePointer(to: &addr) { aptr in
                aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    "Gnoix".withCString { label in
                        SideFFI.ideviceTcpProviderNew(sa, pairingHandle, label, &provider)
                    }
                }
            }
            if let err = ffiError(provErr, "idevice_tcp_provider_new 失败") {
                SideFFI.idevicePairingFileFree(pairingHandle)
                lastError = err
                continue
            }
            if let provider {
                NSLog("[SideRemoteInstaller] ✅ 已建立原生 Lockdown Provider 直连 (%@:62078)", ip)
                return provider
            }
        }
        throw lastError ?? fail("无法通过 62078 端口建立原生 Lockdown 会话")
    }

    private func installProfileUsingMisagentClient(
        _ client: OpaquePointer,
        profileData: Data,
        pairing: PairingFile,
        channelLabel: String,
        reconnectCleanClient: () -> OpaquePointer?
    ) throws {
        // 解析描述文件元数据与设备白名单
        if let plistData = SigningEngine.shared.extractPlistFromMobileProvision(profileData),
           let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] {
            let devs = plist["ProvisionedDevices"] as? [String] ?? []
            let uuid = plist["UUID"] as? String ?? "未知"
            let appID = (plist["Entitlements"] as? [String: Any])?["application-identifier"] as? String ?? "未知"
            let certs = plist["DeveloperCertificates"] as? [Data] ?? []
            NSLog("[SideRemoteInstaller] 准备注入描述文件 (%@): UUID=%@, AppID=%@, 包含证书数=%ld, 包含授权设备数=%ld", channelLabel, uuid, appID, certs.count, devs.count)
            if !devs.isEmpty && !devs.contains(where: { $0.caseInsensitiveCompare(pairing.udid) == .orderedSame }) {
                NSLog("[SideRemoteInstaller] ⚠️ 严重警告：待注入描述文件的设备白名单中不包含当前真机设备 (UDID: %@)！这会导致系统拒绝安装并报 0xe8008015", pairing.udid)
            }
        }

        var didRemoveAny = false
        // 🌟 核心防冲突：预先清理真机上属于当前 App 的旧描述文件以及所有已过期的描述文件
        if let removeFn = SideFFI.misagentRemove {
            let targetUUID: String? = {
                if let plistData = SigningEngine.shared.extractPlistFromMobileProvision(profileData),
                   let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] {
                    return plist["UUID"] as? String
                }
                return nil
            }()
            let targetAppId: String? = {
                if let plistData = SigningEngine.shared.extractPlistFromMobileProvision(profileData),
                   let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any],
                   let ent = plist["Entitlements"] as? [String: Any] {
                    return ent["application-identifier"] as? String
                }
                return nil
            }()

            var outProfiles: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>? = nil
            var outLens: UnsafeMutablePointer<Int>? = nil
            var count: Int = 0
            if SideFFI.misagentCopyAll(client, &outProfiles, &outLens, &count) == nil, count > 0, let profiles = outProfiles, let lens = outLens {
                defer { SideFFI.misagentFreeProfiles(profiles, lens, count) }
                for i in 0..<count {
                    if let p = profiles[i], lens[i] > 0 {
                        let existData = Data(bytes: p, count: lens[i])
                        if let plistData = SigningEngine.shared.extractPlistFromMobileProvision(existData),
                           let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] {
                            let existUUID = plist["UUID"] as? String ?? ""
                            let expDate = plist["ExpirationDate"] as? Date
                            let isExpired = expDate != nil && expDate! < Date()
                            let isSameUUID = (targetUUID != nil && existUUID == targetUUID!)

                            var isSameAppId = false
                            if let targetAppId = targetAppId,
                               let ent = plist["Entitlements"] as? [String: Any],
                               let existAppId = ent["application-identifier"] as? String,
                               existAppId == targetAppId {
                                isSameAppId = true
                            }

                            if !existUUID.isEmpty && (isSameUUID || isSameAppId || isExpired) {
                                NSLog("[SideRemoteInstaller] 正在清理真机冲突/过期描述文件 UUID: %@ (同UUID: %d, 同AppId: %d, 已过期: %d)",
                                      existUUID, isSameUUID ? 1 : 0, isSameAppId ? 1 : 0, isExpired ? 1 : 0)
                                if removeFn(client, existUUID.cString(using: .utf8)) == nil {
                                    didRemoveAny = true
                                }
                            }
                        }
                    }
                }
            }
        }

        // 若前面经历了 CopyAll 和 Remove 操作，重新建立纯净的会话执行安装以避免协议流污染
        var targetClient = client
        var cleanClient: OpaquePointer? = nil
        if didRemoveAny, let cc = reconnectCleanClient() {
            cleanClient = cc
            targetClient = cc
        }
        defer {
            if let cc = cleanClient {
                _ = SideFFI.misagentClientFree(cc)
            }
        }

        NSLog("[SideRemoteInstaller] %@ misagent 会话就绪，正在注入 7 天描述文件 (大小: %d 字节)...", channelLabel, profileData.count)
        guard let installFn = SideFFI.misagentInstall else {
            throw fail("底层 IDevice 框架中未找到 misagent_install 符号")
        }

        let installErr = profileData.withUnsafeBytes { rawBuf -> UnsafeMutablePointer<IdeviceFfiError>? in
            guard let baseAddress = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }
            return installFn(targetClient, baseAddress, profileData.count)
        }

        try check(installErr, "misagent 描述文件安装失败")
        NSLog("[SideRemoteInstaller] 🎉 7 天描述文件成功通过 %@ misagent 注入 iOS 系统！", channelLabel)
    }

    private func performInstallProvisioningProfile(profileData: Data, pairing: PairingFile) throws {
        var rsdError: Error?
        do {
            NSLog("[SideRemoteInstaller] 正在通过 RSD 建立 misagent 会话...")
            let client = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "misagent") { adapter, handshake, outClient in
                SideFFI.misagentConnectRsd(adapter, handshake, outClient)
            }
            guard let adapter = self.adapter, let handshake = self.handshake else {
                _ = SideFFI.misagentClientFree(client)
                throw fail("RemotePairing CDTunnel 隧道未建立")
            }
            defer { _ = SideFFI.misagentClientFree(client) }

            try installProfileUsingMisagentClient(client, profileData: profileData, pairing: pairing, channelLabel: "RSD") {
                var cc: OpaquePointer? = nil
                if SideFFI.misagentConnectRsd(adapter, handshake, &cc) == nil {
                    return cc
                }
                return nil
            }
            return
        } catch {
            rsdError = error
            // iOS 16 ~ 17.3.1 未开放 CoreDeviceProxy (InvalidService) 或仅导入传统 Lockdown 配对文件时，
            // 无缝切换至 IDevice 原生 Lockdown 62078 misagent 直连通道（同时支持 Wi-Fi 与蜂窝 10.7.0.1 回环 VPN）
            guard pairing.hasLockdownCredentials, let lockdownMisagentFn = SideFFI.misagentConnect else {
                throw error
            }
            NSLog("[SideRemoteInstaller] ⚡️ RSD misagent 未就绪 (%@)，立即切换至原生 Lockdown 62078 misagent 直连注入...", error.localizedDescription)
            let provider = try createLockdownProvider(pairing: pairing)
            defer { SideFFI.ideviceProviderFree(provider) }

            var lockdownClient: OpaquePointer?
            if let connErr = ffiError(lockdownMisagentFn(provider, &lockdownClient), "无法通过原生 Lockdown 建立 misagent 会话") {
                throw connErr
            }
            guard let validClient = lockdownClient else {
                throw rsdError ?? fail("原生 Lockdown misagent 句柄为空")
            }
            defer { _ = SideFFI.misagentClientFree(validClient) }

            try installProfileUsingMisagentClient(validClient, profileData: profileData, pairing: pairing, channelLabel: "Lockdown") {
                var cc: OpaquePointer? = nil
                if lockdownMisagentFn(provider, &cc) == nil {
                    return cc
                }
                return nil
            }
        }
    }
    
    // MARK: - 从真机设备查询所有已安装的 Provisioning Profiles (用于精准检测活跃应用槽位与外部 App)
    public func fetchInstalledProfiles(pairing: PairingFile) async throws -> [Data] {
        NSLog("[SideRemoteInstaller] 正在连接 misagent 服务读取设备描述文件列表...")
        var lockdownProvider: OpaquePointer?
        defer {
            if let p = lockdownProvider {
                SideFFI.ideviceProviderFree(p)
            }
        }
        let client: OpaquePointer
        do {
            client = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "misagent") { adapter, handshake, outClient in
                SideFFI.misagentConnectRsd(adapter, handshake, outClient)
            }
        } catch {
            guard pairing.hasLockdownCredentials, let lockdownMisagentFn = SideFFI.misagentConnect else {
                throw error
            }
            let provider = try createLockdownProvider(pairing: pairing)
            lockdownProvider = provider
            var lc: OpaquePointer?
            try check(lockdownMisagentFn(provider, &lc), "Lockdown misagent 连接失败")
            guard let valid = lc else { throw error }
            client = valid
        }
        defer { _ = SideFFI.misagentClientFree(client) }
        
        var outProfiles: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>? = nil
        var outLens: UnsafeMutablePointer<Int>? = nil
        var count: Int = 0
        
        let copyErr = SideFFI.misagentCopyAll(client, &outProfiles, &outLens, &count)
        try check(copyErr, "misagent_copy_all 获取描述文件列表失败")
        
        guard count > 0, let profiles = outProfiles, let lens = outLens else {
            NSLog("[SideRemoteInstaller] 设备未返回任何已安装的描述文件")
            return []
        }
        defer {
            SideFFI.misagentFreeProfiles(profiles, lens, count)
        }
        
        var results: [Data] = []
        for i in 0..<count {
            if let p = profiles[i] {
                let len = lens[i]
                if len > 0 {
                    let data = Data(bytes: p, count: len)
                    results.append(data)
                }
            }
        }
        NSLog("[SideRemoteInstaller] 🎉 成功从真机设备读取到 %d 个 Provisioning Profiles", results.count)
        return results
    }

    // MARK: - 从真机设备查询所有真实已安装在桌面的第三方应用程序 Bundle Identifier (SpringBoard 真实应用列表)
    public func fetchInstalledBundleIDs(pairing: PairingFile) async throws -> [String] {
        NSLog("[SideRemoteInstaller] 正在连接 installation_proxy 查询设备真实安装的应用程序...")
        let ip = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "installation_proxy") { adapter, handshake, outClient in
            SideFFI.installationProxyConnectRsd(adapter, handshake, outClient)
        }
        defer { _ = SideFFI.installationProxyClientFree(ip) }
        
        var outResult: UnsafeMutablePointer<OpaquePointer?>? = nil
        var outLen: Int = 0
        
        let err = "User".withCString { userType in
            SideFFI.installationProxyGetApps(ip, userType, nil, 0, &outResult, &outLen)
        }
        try check(err, "installation_proxy_get_apps 获取设备应用列表失败")
        
        guard outLen > 0, let plists = outResult else {
            NSLog("[SideRemoteInstaller] 设备返回的已安装应用列表为空")
            return []
        }
        
        var installedIDs: [String] = []
        for i in 0..<outLen {
            guard let plist = plists[i] else { continue }
            
            var extractedBundleID: String? = nil
            // 1. 优先使用同源 SideInstallerFFI 的 plist_dict_get_item + plist_get_string_val 直接读取
            "CFBundleIdentifier".withCString { keyPtr in
                if let itemNode = SideFFI.plistDictGetItem(plist, keyPtr) {
                    var strPtr: UnsafeMutablePointer<CChar>? = nil
                    SideFFI.plistGetStringVal(itemNode, &strPtr)
                    if let s = strPtr {
                        extractedBundleID = String(cString: s)
                        SideFFI.plistMemFree(s)
                    }
                }
            }
            
            // 2. 备用：使用同源 plist_to_bin 序列化为二进制 Plist 解析
            if extractedBundleID == nil {
                var binPtr: UnsafeMutablePointer<CChar>? = nil
                var binLen: UInt32 = 0
                if SideFFI.plistToBin(plist, &binPtr, &binLen) == 0, let ptr = binPtr, binLen > 0 {
                    let data = Data(bytes: ptr, count: Int(binLen))
                    SideFFI.plistMemFree(ptr)
                    if let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
                       let bID = dict["CFBundleIdentifier"] as? String {
                        extractedBundleID = bID
                    }
                }
            }
            
            if let bundleID = extractedBundleID, !bundleID.isEmpty {
                installedIDs.append(bundleID)
            }
            SideFFI.plistFree(UnsafeMutableRawPointer(plist))
        }
        
        NSLog("[SideRemoteInstaller] 🎉 成功从设备查询到 %d 个真实安装的 User 应用: %@", installedIDs.count, installedIDs.joined(separator: ", "))
        return installedIDs
    }

    // MARK: - 从真机设备桌面彻底卸载 App (调用 installation_proxy_uninstall + 清理残留 profile)
    public func uninstallApp(bundleID: String, pairing: PairingFile) async throws {
        NSLog("[SideRemoteInstaller] 正在连接 installation_proxy 服务准备卸载应用: %@", bundleID)
        let ip = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "installation_proxy") { adapter, handshake, outClient in
            SideFFI.installationProxyConnectRsd(adapter, handshake, outClient)
        }
        guard let adapter = self.adapter, let handshake = self.handshake else {
            _ = SideFFI.installationProxyClientFree(ip)
            throw fail("RemotePairing CDTunnel 隧道未建立")
        }
        defer { _ = SideFFI.installationProxyClientFree(ip) }
        
        guard let uninstallFn = SideFFI.installationProxyUninstall else {
            throw fail("底层 IDevice 框架中未找到 installation_proxy_uninstall 符号")
        }
        
        NSLog("[SideRemoteInstaller] 🚀 正在调用 installation_proxy_uninstall 彻底卸载应用: %@", bundleID)
        let uninstErr = bundleID.withCString { bId in
            uninstallFn(ip, bId, nil)
        }
        try check(uninstErr, "桌面卸载应用失败 (\(bundleID))")
        NSLog("[SideRemoteInstaller] 🎉 设备已成功卸载应用: %@", bundleID)
        
        // 辅助步骤：清理该应用对应的 Provisioning Profile，释放配额
        do {
            var client: OpaquePointer?
            if SideFFI.misagentConnectRsd(adapter, handshake, &client) == nil, let client = client {
                defer { _ = SideFFI.misagentClientFree(client) }
                if let removeFn = SideFFI.misagentRemove {
                    let profiles = try await fetchInstalledProfiles(pairing: pairing)
                    for pData in profiles {
                        if let plistData = SigningEngine.shared.extractPlistFromMobileProvision(pData),
                           let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] {
                            let ent = plist["Entitlements"] as? [String: Any]
                            let appID = ent?["application-identifier"] as? String ?? ""
                            let uuid = plist["UUID"] as? String ?? ""
                            if (appID.hasSuffix(".\(bundleID)") || appID == bundleID) && !uuid.isEmpty {
                                NSLog("[SideRemoteInstaller] 正在同步清理残留描述文件 UUID: %@", uuid)
                                _ = uuid.withCString { removeFn(client, $0) }
                            }
                        }
                    }
                }
            }
        } catch {
            NSLog("[SideRemoteInstaller] 清理残留 profile 警告: %@", error.localizedDescription)
        }
    }

    // MARK: - 休眠前备份 / 恢复后还原应用沙盒数据（HouseArrest + AFC，对齐 SideStore 无损休眠机制）

    /// 连接目标应用的 HouseArrest 容器并获取 AFC 句柄（优先 VendContainer 全量访问 Documents + Library，失败时回退 VendDocuments）
    private func openAppContainerAFC(bundleID: String, pairing: PairingFile) throws -> (afc: OpaquePointer, isFullContainer: Bool) {
        guard let haConnectFn = SideFFI.houseArrestConnectRsd,
              let vendContainerFn = SideFFI.houseArrestVendContainer,
              let vendDocumentsFn = SideFFI.houseArrestVendDocuments else {
            throw fail("底层 IDevice 框架缺少 house_arrest 符号")
        }

        // 1. 优先 VendContainer（所有自签开发证书应用均支持，可完整读写 Documents + Library）
        let haClient1 = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "house_arrest") { adapter, handshake, outClient in
            haConnectFn(adapter, handshake, outClient)
        }
        var afcPtr: OpaquePointer?
        let err1 = bundleID.withCString { bId in
            vendContainerFn(haClient1, bId, &afcPtr)
        }
        if err1 == nil, let afc = afcPtr {
            return (afc, true)
        }
        if let err1 {
            _ = ffiError(err1, "house_arrest_vend_container(\(bundleID))")
        }

        // 2. 回退 VendDocuments（仅访问 Documents，需新建连接因为前一次 vend 已消耗/关闭原流）
        let haClient2 = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "house_arrest") { adapter, handshake, outClient in
            haConnectFn(adapter, handshake, outClient)
        }
        var docAfcPtr: OpaquePointer?
        let err2 = bundleID.withCString { bId in
            vendDocumentsFn(haClient2, bId, &docAfcPtr)
        }
        if err2 == nil, let afc = docAfcPtr {
            return (afc, false)
        }
        try check(err2, "无法挂载应用沙盒容器 (\(bundleID))")
        throw fail("无法挂载应用沙盒容器 (\(bundleID))")
    }

    /// 休眠前：通过 HouseArrest + AFC 将目标应用的 Documents 与 Library 沙盒数据完整备份到本地目录
    public func backupAppContainerData(bundleID: String, to destinationDir: URL, pairing: PairingFile) async throws -> Int {
        guard let listFn = SideFFI.afcListDirectory,
              let statFn = SideFFI.afcGetFileInfo,
              let statFreeFn = SideFFI.afcFileInfoFree,
              let readEntireFn = SideFFI.afcFileReadEntire,
              let readFreeFn = SideFFI.afcFileReadDataFree,
              let strFreeFn = SideFFI.ideviceStringFree,
              let sliceFreeFn = SideFFI.ideviceOuterSliceFree else {
            throw fail("底层 IDevice 框架缺少 AFC 读取符号")
        }

        let (afc, isFullContainer) = try openAppContainerAFC(bundleID: bundleID, pairing: pairing)
        defer { SideFFI.clientFree(afc) }

        let fm = FileManager.default
        try? fm.removeItem(at: destinationDir)
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        let skippedPaths: Set<String> = [
            "/Library/Caches",
            "/Library/SplashBoard",
            "/Library/Snapshots",
            "/Library/Saved Application State",
            "/tmp",
            "/SystemData"
        ]

        var backedUpCount = 0

        func listDir(_ remotePath: String) -> [String] {
            var rawEntries: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
            var count: Int = 0
            let err = remotePath.withCString { p in
                listFn(afc, p, &rawEntries, &count)
            }
            if let err {
                _ = ffiError(err, "afc_list_directory(\(remotePath))")
                return []
            }
            guard let rawEntries, count > 0 else { return [] }
            defer {
                for i in 0..<count {
                    if let s = rawEntries[i] { strFreeFn(s) }
                }
                sliceFreeFn(UnsafeMutableRawPointer(rawEntries), count)
            }
            var names: [String] = []
            names.reserveCapacity(count)
            for i in 0..<count {
                if let s = rawEntries[i] {
                    let name = String(cString: s)
                    if name != "." && name != ".." {
                        names.append(name)
                    }
                }
            }
            return names
        }

        func statPath(_ remotePath: String) -> (isDir: Bool, isRegularFile: Bool, size: Int)? {
            var info = SideFFI.RawAfcFileInfo()
            let err: UnsafeMutablePointer<IdeviceFfiError>? = withUnsafeMutablePointer(to: &info) { ptr in
                remotePath.withCString { p in
                    statFn(afc, p, UnsafeMutableRawPointer(ptr))
                }
            }
            if let err {
                _ = ffiError(err, "afc_get_file_info(\(remotePath))")
                return nil
            }
            defer {
                withUnsafeMutablePointer(to: &info) { ptr in
                    statFreeFn(UnsafeMutableRawPointer(ptr))
                }
            }
            let ifmt = info.st_ifmt.map { String(cString: $0) } ?? ""
            return (ifmt == "S_IFDIR", ifmt == "S_IFREG", Int(info.size))
        }

        func downloadRecursive(remoteDir: String, localDir: URL, depth: Int) {
            guard depth <= 16 else { return }
            if skippedPaths.contains(remoteDir) { return }
            try? fm.createDirectory(at: localDir, withIntermediateDirectories: true)

            for name in listDir(remoteDir) {
                let remoteChild = remoteDir == "/" ? "/\(name)" : "\(remoteDir)/\(name)"
                if skippedPaths.contains(remoteChild) { continue }
                let localChild = localDir.appendingPathComponent(name)
                guard let st = statPath(remoteChild) else { continue }
                if st.isDir {
                    downloadRecursive(remoteDir: remoteChild, localDir: localChild, depth: depth + 1)
                } else if st.isRegularFile {
                    // 跳过超过 200MB 的超大单文件防止内存峰值过高
                    guard st.size <= 200 * 1024 * 1024 else { continue }
                    var fileHandle: OpaquePointer?
                    let openErr = remoteChild.withCString { p in
                        SideFFI.fileOpen(afc, p, AfcRdOnly, &fileHandle)
                    }
                    if let openErr {
                        _ = ffiError(openErr, "afc_file_open(\(remoteChild))")
                        continue
                    }
                    guard let fh = fileHandle else { continue }
                    defer { _ = SideFFI.fileClose(fh) }

                    var dataPtr: UnsafeMutablePointer<UInt8>?
                    var dataLen: Int = 0
                    let readErr = readEntireFn(fh, &dataPtr, &dataLen)
                    if let readErr {
                        _ = ffiError(readErr, "afc_file_read_entire(\(remoteChild))")
                        continue
                    }
                    defer {
                        if let dataPtr { readFreeFn(dataPtr, dataLen) }
                    }
                    let fileData: Data = (dataPtr != nil && dataLen > 0)
                        ? Data(bytes: dataPtr!, count: dataLen)
                        : Data()
                    do {
                        try fileData.write(to: localChild, options: .atomic)
                        backedUpCount += 1
                    } catch {
                        NSLog("[SideRemoteInstaller] 写入备份文件失败 %@: %@", localChild.path, error.localizedDescription)
                    }
                }
            }
        }

        let rootsToBackup = isFullContainer ? ["/Documents", "/Library"] : ["/Documents"]
        for root in rootsToBackup {
            if statPath(root)?.isDir == true {
                let relName = String(root.dropFirst()) // "Documents" / "Library"
                downloadRecursive(remoteDir: root, localDir: destinationDir.appendingPathComponent(relName), depth: 0)
            }
        }

        NSLog("[SideRemoteInstaller] ✅ 已备份应用《%@》沙盒数据 (%d 个文件, fullContainer=%@)", bundleID, backedUpCount, isFullContainer ? "YES" : "NO")
        return backedUpCount
    }

    /// 恢复激活后：通过 HouseArrest + AFC 将本地备份的 Documents / Library 数据无损写回应用沙盒容器
    public func restoreAppContainerData(bundleID: String, from sourceDir: URL, pairing: PairingFile) async throws -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceDir.path) else { return 0 }

        let (afc, isFullContainer) = try openAppContainerAFC(bundleID: bundleID, pairing: pairing)
        defer { SideFFI.clientFree(afc) }

        var restoredCount = 0
        let chunkSize = 512 * 1024

        func uploadRecursive(localDir: URL, remoteDir: String) {
            _ = remoteDir.withCString { SideFFI.makeDirectory(afc, $0) }
            guard let items = try? fm.contentsOfDirectory(at: localDir, includingPropertiesForKeys: [.isDirectoryKey], options: []) else {
                return
            }
            for itemURL in items {
                let name = itemURL.lastPathComponent
                let remoteChild = "\(remoteDir)/\(name)"
                let isDir = (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir {
                    uploadRecursive(localDir: itemURL, remoteDir: remoteChild)
                } else {
                    guard let data = try? Data(contentsOf: itemURL) else { continue }
                    var fileHandle: OpaquePointer?
                    let openErr = remoteChild.withCString { p in
                        SideFFI.fileOpen(afc, p, AfcWrOnly, &fileHandle)
                    }
                    if let openErr {
                        _ = ffiError(openErr, "afc_file_open_write(\(remoteChild))")
                        continue
                    }
                    guard let fh = fileHandle else { continue }
                    defer { _ = SideFFI.fileClose(fh) }

                    var offset = 0
                    var writeOK = true
                    while offset < data.count {
                        let end = min(offset + chunkSize, data.count)
                        let sub = data[offset..<end]
                        let wErr = sub.withUnsafeBytes { rawBuf -> UnsafeMutablePointer<IdeviceFfiError>? in
                            guard let base = rawBuf.baseAddress else { return nil }
                            return SideFFI.fileWrite(fh, base, sub.count)
                        }
                        if let wErr {
                            _ = ffiError(wErr, "afc_file_write(\(remoteChild))")
                            writeOK = false
                            break
                        }
                        offset = end
                    }
                    if writeOK {
                        restoredCount += 1
                    }
                }
            }
        }

        let rootsToRestore = isFullContainer ? ["Documents", "Library"] : ["Documents"]
        for rootName in rootsToRestore {
            let localRoot = sourceDir.appendingPathComponent(rootName)
            if fm.fileExists(atPath: localRoot.path) {
                uploadRecursive(localDir: localRoot, remoteDir: "/\(rootName)")
            }
        }

        NSLog("[SideRemoteInstaller] ✅ 已还原应用《%@》沙盒数据 (%d 个文件, fullContainer=%@)", bundleID, restoredCount, isFullContainer ? "YES" : "NO")
        return restoredCount
    }

    // MARK: - 端内一键挂载 JIT (通过 RemotePairing CDTunnel + debugserver 直接激活 CS_DEBUGGED)
    public func enableJIT(pid: pid_t = getpid(), pairing: PairingFile? = nil) async throws {
        // 1. 确保回环 VPN 与 CDTunnel 隧道就绪
        let pairingFile: PairingFile
        if let pairing {
            pairingFile = pairing
        } else if let saved = await MainActor.run(body: { AutoSignManager.shared.pairingFile }) {
            pairingFile = saved
        } else {
            throw fail("未找到本地配对文件 (PairingFile)，请先在证书设置中导入配对文件")
        }
        
        guard let connectFn = SideFFI.debugProxyConnectRsd,
              let freeProxyFn = SideFFI.debugProxyFree else {
            throw fail("底层 IDevice 框架中未找到 debug_proxy 调试服务符号")
        }
        
        NSLog("[SideRemoteInstaller] 🚀 正在连接 debugserver 调试代理服务...")
        let proxy = try connectSubServiceWithAutoHeal(pairing: pairingFile, serviceName: "debug_proxy") { adapter, handshake, outClient in
            connectFn(adapter, handshake, outClient)
        }
        defer { freeProxyFn(proxy) }
        
        NSLog("[SideRemoteInstaller] ✅ debugserver 代理连接成功，正在附加目标进程 (PID: %d)...", pid)

        let isSelfAttach = (pid == getpid())

        // 统一释放 Rust idevice 分配的 C 字符串（对齐 StikDebug，优先走 idevice_string_free 避免 allocator 错配）
        let freeIDeviceCString: (UnsafeMutablePointer<CChar>?) -> Void = { ptr in
            guard let ptr else { return }
            if let fn = SideFFI.ideviceStringFree {
                fn(ptr)
            } else {
                free(ptr)
            }
        }

        // 情形 A：非自身子进程（如 iOS 16–18 多任务子进程）— 走标准同步 GDB RSP 握手：
        // 先 QStartNoAckMode，再 vAttach 并等待确认（确保 CS_DEBUGGED=1 真正落位），最后优雅 Detach (D) 恢复子进程运行。
        if !isSelfAttach,
           let cmdNewFn = SideFFI.debugserverCommandNew,
           let sendCmdFn = SideFFI.debugProxySendCommand,
           let freeCmdFn = SideFFI.debugserverCommandFree {
            func sendSyncGDB(_ cmdStr: String) -> String? {
                guard let cmd = cmdStr.withCString({ cmdNewFn($0, nil, 0) }) else { return nil }
                defer { freeCmdFn(cmd) }
                var outResp: UnsafeMutablePointer<CChar>?
                let err = sendCmdFn(proxy, cmd, &outResp)
                if let err {
                    _ = self.ffiError(err, "GDB \(cmdStr) 失败")
                    freeIDeviceCString(outResp)
                    return nil
                }
                defer { freeIDeviceCString(outResp) }
                return outResp.map { String(cString: $0) } ?? ""
            }

            if let ackResp = sendSyncGDB("QStartNoAckMode"), ackResp.contains("OK") {
                SideFFI.debugProxySetAckMode?(proxy, 0)
            }
            let attachCmd = String(format: "vAttach;%x", pid)
            guard let attachResp = sendSyncGDB(attachCmd), !attachResp.hasPrefix("E") else {
                throw fail("debugserver 附加子进程失败 (PID: \(pid))")
            }
            _ = sendSyncGDB("D")
            NSLog("[SideRemoteInstaller] 🎉 子进程 JIT 同步附加并优雅分离完成 (pid=%d, CS_DEBUGGED=1)", pid)
            return
        }

        // 情形 B：自身进程（单开模式 pid == getpid()）— 非阻塞底层 Raw RSP 注入，杜绝自身 attach 死锁：
        // 先发送 QStartNoAckMode 关闭 ACK，再将 vAttach 与 D 连续打包一次性写入底层 socket 发送缓冲区，
        // debugserver 冻结自身后立即读到 D 恢复运行，0.05 秒内即可完成 attach+detach。
        let formatGdbPacket: (String) -> Data = { cmd in
            var sum: UInt8 = 0
            for byte in cmd.utf8 {
                sum = sum &+ byte
            }
            return Data(String(format: "$%@#%02x", cmd, sum).utf8)
        }

        if let sendRawFn = SideFFI.debugProxySendRaw {
            if let cmdNewFn = SideFFI.debugserverCommandNew,
               let sendCmdFn = SideFFI.debugProxySendCommand,
               let freeCmdFn = SideFFI.debugserverCommandFree {
                if let noAckCmd = "QStartNoAckMode".withCString({ cmdNewFn($0, nil, 0) }) {
                    defer { freeCmdFn(noAckCmd) }
                    var outResp: UnsafeMutablePointer<CChar>?
                    let err = sendCmdFn(proxy, noAckCmd, &outResp)
                    if err == nil, let outResp, String(cString: outResp).contains("OK") {
                        SideFFI.debugProxySetAckMode?(proxy, 0)
                    } else if let err {
                        _ = self.ffiError(err, "QStartNoAckMode")
                    }
                    freeIDeviceCString(outResp)
                }
            }

            var payload = Data()
            payload.append(formatGdbPacket(String(format: "vAttach;%x", pid)))
            // 同时兼容 NoAck 与默认 ACK 模式：NoAck 下 debugserver 会忽略 '+'，ACK 模式下 '+' 直接确认 vAttach 响应
            payload.append(Data("+".utf8))
            payload.append(formatGdbPacket("D"))

            let sendErr = payload.withUnsafeBytes { rawBuffer -> UnsafeMutablePointer<IdeviceFfiError>? in
                guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
                return sendRawFn(proxy, base, payload.count)
            }
            if let sendErr, let e = ffiError(sendErr, "debugserver Raw RSP 发送失败") {
                throw e
            }
            NSLog("[SideRemoteInstaller] ✅ 极速自附加 JIT 指令已非阻塞下发至 debugserver (pid=%d)", pid)
        } else if let cmdNewFn = SideFFI.debugserverCommandNew,
                  let sendCmdFn = SideFFI.debugProxySendCommand,
                  let freeCmdFn = SideFFI.debugserverCommandFree {
            let hexPidStr = String(format: "vAttach;%x", pid)
            if let cmd = hexPidStr.withCString({ cmdNewFn($0, nil, 0) }) {
                defer { freeCmdFn(cmd) }
                var outResponse: UnsafeMutablePointer<CChar>?
                if let err = sendCmdFn(proxy, cmd, &outResponse) {
                    freeIDeviceCString(outResponse)
                    if let e = ffiError(err, "vAttach 失败") {
                        throw e
                    }
                }
                freeIDeviceCString(outResponse)
            }
        }

        // 轮询等待内核完成 csops CS_DEBUGGED 置位（最多 400ms，成功即刻返回）
        for _ in 0..<16 {
            if LCMachOHelper.isJITEnabled() {
                NSLog("[SideRemoteInstaller] 🎉 恭喜！当前进程真 JIT 已激活 (pid=%d, CS_DEBUGGED=1)！", pid)
                return
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        NSLog("[SideRemoteInstaller] ⚠️ JIT 握手指令已下发但 CS_DEBUGGED 暂未置位 (pid=%d)", pid)
        throw fail("debugserver 握手已发送，但内核未置位 CS_DEBUGGED（请确认配对文件有效且本地 VPN/回环隧道正常）")
    }

    // MARK: - 内置 iOS 26+ TXM 协同调试器 (免 StikDebug，支持 brk #0xf00d / brk #0x69 协议)

    private final class TXMDebugSessionFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var _stopped = false
        private var _proxy: OpaquePointer?
        private var _finished = false
        private let finishedSemaphore = DispatchSemaphore(value: 0)

        var isStopped: Bool {
            lock.lock()
            defer { lock.unlock() }
            return _stopped
        }

        func attachProxy(_ proxy: OpaquePointer) {
            lock.lock()
            _proxy = proxy
            lock.unlock()
        }

        /// 发送单字节 GDB Ctrl-C (0x03) 中断字节（不修改 _stopped 状态），用于唤醒阻塞中的 `c` 以便在无挂起信号时安全 Detach
        func sendInterruptByte() {
            lock.lock()
            let activeProxy = _proxy
            lock.unlock()

            if let activeProxy, let sendRaw = SideFFI.debugProxySendRaw {
                var breakByte: UInt8 = 0x03
                _ = sendRaw(activeProxy, &breakByte, 1)
            }
        }

        /// 对齐 StikDebug：标记停止并发送 GDB Ctrl-C (0x03) 中断字节，唤醒阻塞在 sendGDB("c") 的守护线程使其干净 Detach
        func markStoppedAndInterrupt() {
            lock.lock()
            _stopped = true
            let activeProxy = _proxy
            lock.unlock()

            if let activeProxy, let sendRaw = SideFFI.debugProxySendRaw {
                var breakByte: UInt8 = 0x03
                _ = sendRaw(activeProxy, &breakByte, 1)
            }
        }

        /// 守护线程释放 proxy 前调用：清空句柄避免并发写入已释放连接，并发出完成信号
        func clearProxyAndMarkFinished() {
            lock.lock()
            _proxy = nil
            let alreadyFinished = _finished
            _finished = true
            lock.unlock()
            if !alreadyFinished {
                finishedSemaphore.signal()
            }
        }

        func waitUntilFinished(timeout: TimeInterval = 0.5) {
            lock.lock()
            let done = _finished
            lock.unlock()
            if done { return }
            _ = finishedSemaphore.wait(timeout: .now() + timeout)
        }
    }

    private let txmSessionsLock = NSLock()
    private var activeTXMSessions: [pid_t: TXMDebugSessionFlag] = [:]
    private var retiredTXMTunnels: [(adapter: OpaquePointer, handshake: OpaquePointer)] = []

    /// disconnect() 调用：若存在活跃 TXM 调试会话则暂存旧隧道句柄，延后至所有 TXM 会话结束再释放
    private func retainTunnelIfTXMActive(adapter: OpaquePointer?, handshake: OpaquePointer?) -> Bool {
        txmSessionsLock.lock()
        defer { txmSessionsLock.unlock() }
        guard !activeTXMSessions.isEmpty else { return false }
        if let adapter, let handshake {
            retiredTXMTunnels.append((adapter: adapter, handshake: handshake))
            NSLog("[TXMDebugger] 🛡️ 检测到 %d 个活跃 TXM 调试会话，暂留旧隧道句柄防踢断", activeTXMSessions.count)
        }
        return true
    }

    private func drainRetiredTXMTunnelsIfIdle() {
        var toFree: [(adapter: OpaquePointer, handshake: OpaquePointer)] = []
        txmSessionsLock.lock()
        if activeTXMSessions.isEmpty && !retiredTXMTunnels.isEmpty {
            toFree = retiredTXMTunnels
            retiredTXMTunnels.removeAll()
        }
        txmSessionsLock.unlock()

        for pair in toFree {
            SideFFI.rsdHandshakeFree(pair.handshake)
            SideFFI.adapterFree(pair.adapter)
        }
        if !toFree.isEmpty {
            NSLog("[TXMDebugger] 🧹 所有 TXM 会话已结束，已安全释放 %d 条暂留隧道", toFree.count)
        }
    }

    public func stopTXMDebuggerSession(pid: pid_t) {
        txmSessionsLock.lock()
        let flag = activeTXMSessions.removeValue(forKey: pid)
        txmSessionsLock.unlock()
        flag?.markStoppedAndInterrupt()
        drainRetiredTXMTunnelsIfIdle()
    }

    /// 启动面向 iOS 26+ TXM 多任务子进程的常驻内置调试器：
    /// 1) 连接 debug_proxy 并 attach 目标子进程 PID；
    /// 2) 当子进程触发 `brk #0xf00d` (Universal TXM 协议) 或 `brk #0x69` (StikJIT 协议) 时，
    ///    自动通过 `_M<size>,rx` 分配或通过页写入祝福 TXM 可执行内存区，写回 `x0` 并将 `pc += 4` 后继续执行；
    /// 3) 当收到 `x16 == 0` (JIT26Detach) 或子进程退出时自动清理断开。
    public func startTXMDebuggerSession(pid: pid_t, pairing: PairingFile? = nil) async throws {
        guard pid > 0, pid != getpid() else {
            throw fail("TXM 内置调试器仅支持附加独立子进程 (pid=\(pid))")
        }

        let pairingFile: PairingFile
        if let pairing {
            pairingFile = pairing
        } else if let saved = await MainActor.run(body: { AutoSignManager.shared.pairingFile }) {
            pairingFile = saved
        } else {
            throw fail("未找到本地配对文件 (PairingFile)，请先在证书设置中导入配对文件")
        }

        guard let connectFn = SideFFI.debugProxyConnectRsd,
              let freeProxyFn = SideFFI.debugProxyFree,
              let cmdNewFn = SideFFI.debugserverCommandNew,
              let cmdFreeFn = SideFFI.debugserverCommandFree,
              let sendCmdFn = SideFFI.debugProxySendCommand else {
            throw fail("底层 IDevice 框架缺少 debug_proxy 调试器完整符号")
        }

        // 停止同一 PID 的旧会话（若存在），发送 0x03 并等待其干净 Detach，避免重复 vAttach 冲突
        let previousFlag: TXMDebugSessionFlag? = txmSessionsLock.withLock {
            activeTXMSessions.removeValue(forKey: pid)
        }
        if let previousFlag {
            previousFlag.markStoppedAndInterrupt()
            previousFlag.waitUntilFinished(timeout: 0.5)
        }
        let sessionFlag = TXMDebugSessionFlag()
        txmSessionsLock.withLock { activeTXMSessions[pid] = sessionFlag }

        NSLog("[TXMDebugger] 🚀 正在为多任务子进程 (PID: %d) 启动内置 TXM 调试器...", pid)
        let proxy: OpaquePointer
        do {
            proxy = try connectSubServiceWithAutoHeal(pairing: pairingFile, serviceName: "debug_proxy") { adapter, handshake, outClient in
                connectFn(adapter, handshake, outClient)
            }
        } catch {
            sessionFlag.clearProxyAndMarkFinished()
            txmSessionsLock.withLock {
                if activeTXMSessions[pid] === sessionFlag {
                    activeTXMSessions.removeValue(forKey: pid)
                }
            }
            drainRetiredTXMTunnelsIfIdle()
            throw error
        }
        sessionFlag.attachProxy(proxy)

        @Sendable func freeIDeviceCString(_ ptr: UnsafeMutablePointer<CChar>?) {
            guard let ptr else { return }
            if let fn = SideFFI.ideviceStringFree {
                fn(ptr)
            } else {
                free(ptr)
            }
        }

        // GDB RSP 命令发送封装（返回响应字符串，使用 idevice_string_free 严格释放 Rust FFI 内存）
        @Sendable func sendGDB(_ cmdStr: String) -> String? {
            guard let cmd = cmdStr.withCString({ cmdNewFn($0, nil, 0) }) else { return nil }
            defer { cmdFreeFn(cmd) }
            var outResp: UnsafeMutablePointer<CChar>?
            let err = sendCmdFn(proxy, cmd, &outResp)
            if let err {
                _ = self.ffiError(err, "GDB command failed")
                freeIDeviceCString(outResp)
                return nil
            }
            defer { freeIDeviceCString(outResp) }
            guard let outResp else { return "" }
            return String(cString: outResp)
        }

        // 1. 关闭 ACK 模式提升交互速度
        var isNoAckMode = false
        if let ackResp = sendGDB("QStartNoAckMode"), ackResp.contains("OK") {
            SideFFI.debugProxySetAckMode?(proxy, 0)
            isNoAckMode = true
        }

        // 2. 附加目标子进程 PID（置位 CS_DEBUGGED=1 并保持调试会话）
        let attachCmd = String(format: "vAttach;%x", pid)
        guard let attachResp = sendGDB(attachCmd), !attachResp.hasPrefix("E") else {
            sessionFlag.clearProxyAndMarkFinished()
            freeProxyFn(proxy)
            txmSessionsLock.withLock {
                if activeTXMSessions[pid] === sessionFlag {
                    activeTXMSessions.removeValue(forKey: pid)
                }
            }
            drainRetiredTXMTunnelsIfIdle()
            throw fail("TXM 调试器附加子进程失败 (PID: \(pid))")
        }
        NSLog("[TXMDebugger] ✅ 已成功附加子进程 (PID: %d)，启动 TXM brk #0xf00d / #0x69 常驻守护循环...", pid)

        // 尝试开启 QPassSignals：让 SIGPIPE/SIGALRM/SIGCHLD/SIGIO/SIGVTALRM/SIGPROF/SIGWINCH/SIGINFO(0x1d)/SIGUSR1/SIGUSR2
        // 直接交由内核投递给客态（如 Unity BoehmGC 线程挂起信号），避免频繁停住全部线程经过调试器往返。
        if let passResp = sendGDB("QPassSignals:0d;0e;14;17;1a;1b;1c;1d;1e;1f"), passResp.contains("OK") {
            NSLog("[TXMDebugger] ⚡️ debugserver 已启用 QPassSignals 高频信号直通")
        }

        // 辅助：64位小端 16 进制编解码（LLDB AArch64 寄存器协议格式）
        @Sendable func decodeLE64(_ hex: String) -> UInt64? {
            let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 16 else { return nil }
            var value: UInt64 = 0
            let chars = Array(clean.prefix(16))
            for byteIdx in 0..<8 {
                let s = String(chars[byteIdx * 2 ... byteIdx * 2 + 1])
                guard let b = UInt64(s, radix: 16) else { return nil }
                value |= (b << UInt64(byteIdx * 8))
            }
            return value
        }

        @Sendable func encodeLE64(_ value: UInt64) -> String {
            var out = ""
            out.reserveCapacity(16)
            for byteIdx in 0..<8 {
                let b = UInt8((value >> UInt64(byteIdx * 8)) & 0xff)
                out += String(format: "%02x", b)
            }
            return out
        }

        @Sendable func decodeLE32(_ hex: String) -> UInt32? {
            let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 8 else { return nil }
            var value: UInt32 = 0
            let chars = Array(clean.prefix(8))
            for byteIdx in 0..<4 {
                let s = String(chars[byteIdx * 2 ... byteIdx * 2 + 1])
                guard let b = UInt32(s, radix: 16) else { return nil }
                value |= (b << UInt32(byteIdx * 8))
            }
            return value
        }

        @Sendable func extractThreadID(from stopReply: String) -> String? {
            if let range = stopReply.range(of: "thread:") {
                let rest = stopReply[range.upperBound...]
                if let semi = rest.firstIndex(of: ";") {
                    let tid = String(rest[..<semi])
                    if !tid.isEmpty { return tid }
                }
            }
            return nil
        }

        @Sendable func extractThreadSuffix(from stopReply: String) -> String {
            // 解析 Stop-Reply 中的 thread:<hex>; 用于多核线程精准读写寄存器
            if let tid = extractThreadID(from: stopReply) {
                return ";thread:\(tid);"
            }
            return ""
        }

        let noAckEnabled = isNoAckMode
        let sendRawFn = SideFFI.debugProxySendRaw
        let readRespFn = SideFFI.debugProxyReadResponse
        let readRawFn = SideFFI.debugProxyRead

        /// 流水线批量发送 `$M<pageAddr>,1:69#<cc>` 并精确回收对应数量的 GDB-RSP 回复帧：
        /// 对齐 StikDebug JSDebugSupport：优先使用 Rust 原生 `debug_proxy_read_response` 逐帧解析并校验错误，
        /// 仅在旧库缺失该符号时回退字节状态机；每页 19 字节流水线发送，兼顾亚秒级吞吐与零错帧可靠性。
        @Sendable func sendPipelinedBlessBatch(
            startAddr: UInt64,
            pageCount: Int,
            txBuf: inout [UInt8]
        ) -> Bool {
            guard let sendRawFn, (readRespFn != nil || readRawFn != nil), pageCount > 0 else { return false }
            let hexDigits: [UInt8] = [
                0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
                0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66
            ]

            txBuf.removeAll(keepingCapacity: true)
            for idx in 0..<pageCount {
                let pageAddr = startAddr &+ UInt64(idx) &* 0x4000
                let payload = String(format: "M%llx,1:69", pageAddr)
                var csum: UInt8 = 0
                txBuf.append(0x24) // '$'
                for b in payload.utf8 {
                    csum = csum &+ b
                    txBuf.append(b)
                }
                txBuf.append(0x23) // '#'
                txBuf.append(hexDigits[Int((csum >> 4) & 0x0F)])
                txBuf.append(hexDigits[Int(csum & 0x0F)])
            }

            let sendErr = txBuf.withUnsafeBufferPointer { ptr -> UnsafeMutablePointer<IdeviceFfiError>? in
                sendRawFn(proxy, ptr.baseAddress, ptr.count)
            }
            if let sendErr {
                _ = self.ffiError(sendErr, "TXM pipelined M sendRaw failed")
                return false
            }

            // 优先走 Rust idevice 原生 debug_proxy_read_response 完整拆帧（对齐 StikDebug）
            if let readRespFn {
                for _ in 0..<pageCount {
                    if sessionFlag.isStopped { return false }
                    var outResp: UnsafeMutablePointer<CChar>?
                    let readErr = readRespFn(proxy, &outResp)
                    let respText = outResp.map { String(cString: $0) }
                    freeIDeviceCString(outResp)
                    if let readErr {
                        _ = self.ffiError(readErr, "TXM pipelined M readResponse failed")
                        return false
                    }
                    if let respText, respText.hasPrefix("E") {
                        NSLog("[TXMDebugger] ⚠️ 流水线祝福收到错误帧: %@", respText)
                        return false
                    }
                }
                return true
            }

            guard let readRawFn else { return false }
            // 兜底状态机精确消费 pageCount 个 `$...#xx` 回复帧
            // state: 0=idle(等'$'), 1=body(等'#'), 2=csum1, 3=csum2
            var state = 0
            var completed = 0
            while completed < pageCount {
                if sessionFlag.isStopped { return false }
                let rem = pageCount - completed
                let minBytes: UInt
                switch state {
                case 0: minBytes = UInt(rem * 4)
                case 1: minBytes = UInt(3 + (rem - 1) * 4)
                case 2: minBytes = UInt(2 + (rem - 1) * 4)
                default: minBytes = UInt(1 + (rem - 1) * 4)
                }

                var outResp: UnsafeMutablePointer<CChar>?
                let readErr = readRawFn(proxy, max(minBytes, 1), &outResp)
                if let readErr {
                    _ = self.ffiError(readErr, "TXM pipelined M read failed")
                    freeIDeviceCString(outResp)
                    return false
                }
                guard let outResp else { return false }
                defer { freeIDeviceCString(outResp) }

                let chunk = String(cString: outResp)
                if chunk.isEmpty { return false }
                for b in chunk.utf8 {
                    switch state {
                    case 0:
                        if b == 0x24 { state = 1 } // '$'
                    case 1:
                        if b == 0x23 { state = 2 } // '#'
                    case 2:
                        state = 3
                    default:
                        state = 0
                        completed += 1
                    }
                }
            }
            return true
        }

        @Sendable func blessTXMRegion(addr: UInt64, length: UInt64) -> UInt64 {
            let pageSize: UInt64 = 0x4000
            let alignedLen = ((max(length, pageSize) + pageSize - 1) / pageSize) * pageSize
            let totalPages = Int(alignedLen / pageSize)
            let isFreshAlloc = (addr == 0)
            var targetAddr = addr
            let startTime = CFAbsoluteTimeGetCurrent()

            if isFreshAlloc {
                // 请求 debugserver 分配 TXM RX 可执行区域
                let allocCmd = String(format: "_M%llx,rx", alignedLen)
                if let resp = sendGDB(allocCmd), !resp.isEmpty, !resp.hasPrefix("E"),
                   let allocated = UInt64(resp.trimmingCharacters(in: .whitespacesAndNewlines), radix: 16),
                   allocated != 0 {
                    targetAddr = allocated
                    NSLog("[TXMDebugger] 🧩 _M 分配 TXM RX 区域成功: addr=0x%llx, len=0x%llx (%d 页)", targetAddr, alignedLen, totalPages)
                } else {
                    NSLog("[TXMDebugger] ⚠️ _M 分配 TXM RX 区域失败 (len=0x%llx)", alignedLen)
                    return 0
                }
            }

            // iOS 26/27 TXM 按 16 KiB (0x4000) 物理页逐页授权可执行权
            if isFreshAlloc || totalPages > 64 {
                var pageIdx = 0
                if noAckEnabled && sendRawFn != nil && (readRespFn != nil || readRawFn != nil) {
                    let batchSize = 256
                    var txBuf = [UInt8]()
                    txBuf.reserveCapacity(batchSize * 24)
                    var pipelineFailed = false

                    while pageIdx < totalPages {
                        if sessionFlag.isStopped {
                            NSLog("[TXMDebugger] ⏹️ 会话已停止，中止剩余 TXM 祝福 (%d/%d 页)", pageIdx, totalPages)
                            return 0
                        }
                        let count = min(batchSize, totalPages - pageIdx)
                        let batchAddr = targetAddr &+ UInt64(pageIdx) &* pageSize
                        if !sendPipelinedBlessBatch(startAddr: batchAddr, pageCount: count, txBuf: &txBuf) {
                            NSLog("[TXMDebugger] ⚠️ 流水线祝福在第 %d 页失败，切换逐页 M 兜底", pageIdx)
                            pipelineFailed = true
                            break
                        }
                        pageIdx += count
                    }

                    if !pipelineFailed {
                        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                        NSLog("[TXMDebugger] ✅ TXM 全区域流水线祝福完成 (batch=%d, %d 页, %.1f ms)", batchSize, totalPages, elapsedMs)
                        return targetAddr
                    }
                }

                // 兜底：逐 16 KiB 页发送 M<page>,1:69
                while pageIdx < totalPages {
                    if sessionFlag.isStopped { return 0 }
                    let pageAddr = targetAddr &+ UInt64(pageIdx) &* pageSize
                    _ = sendGDB(String(format: "M%llx,1:69", pageAddr))
                    pageIdx += 1
                }
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                NSLog("[TXMDebugger] ✅ TXM 全区域逐页祝福完成 (M-page, %d 页, %.1f ms)", totalPages, elapsedMs)
            } else {
                // 小规模已有区域（addr != 0 且 <= 64 页）：逐 16 KiB 页无损祝福（读取原字节 -> 写入 0x69 触发 TXM 授权 -> 还原原字节）
                for pageIdx in 0..<totalPages {
                    if sessionFlag.isStopped { return 0 }
                    let pageAddr = targetAddr &+ UInt64(pageIdx) &* pageSize
                    let origByte = sendGDB(String(format: "m%llx,1", pageAddr))?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    _ = sendGDB(String(format: "M%llx,1:69", pageAddr))
                    if let orig = origByte, orig.count == 2, !orig.hasPrefix("E"), orig.lowercased() != "69" {
                        _ = sendGDB(String(format: "M%llx,1:%@", pageAddr, orig))
                    }
                }
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                NSLog("[TXMDebugger] ✅ TXM 已有区域无损逐页祝福完成 (%d 页, %.1f ms)", totalPages, elapsedMs)
            }

            return targetAddr
        }

        // 3. 在独立后台守护线程持续运行调试事件循环（不阻塞主线程，子进程退出或主动停止即干净 Detach 并释放）
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                sessionFlag.clearProxyAndMarkFinished()
                freeProxyFn(proxy)
                if let self {
                    self.txmSessionsLock.withLock {
                        if self.activeTXMSessions[pid] === sessionFlag {
                            self.activeTXMSessions.removeValue(forKey: pid)
                        }
                    }
                    self.drainRetiredTXMTunnelsIfIdle()
                }
                NSLog("[TXMDebugger] ⏹️ 内置 TXM 调试器会话已结束 (PID: %d)", pid)
            }

            var nextResumeCmd = "c"
            var lastFaultKey = ""
            var repeatedFaultCount = 0
            var lastLargeTXMAllocTime: CFAbsoluteTime = 0
            var runtimeSignalCountAfterLargeAlloc = 0
            var pendingAutoDetach = false
            var lastAutoDetachInterruptTime: CFAbsoluteTime = 0

            while !sessionFlag.isStopped {
                // 恢复子进程运行（"c" 消费断点陷阱，"C<sig>" 将非陷阱信号原样透传给客态 QEMU/ART 信号处理器）
                guard let reply = sendGDB(nextResumeCmd), !reply.isEmpty else {
                    break
                }
                nextResumeCmd = "c"

                // 若是被 stopTXMDebuggerSession 的 0x03 中断字节唤醒，主动发 D 干净脱离后再退出
                if sessionFlag.isStopped {
                    if !reply.hasPrefix("W") && !reply.hasPrefix("X") {
                        _ = sendGDB("D")
                        NSLog("[TXMDebugger] 🔌 收到主动停止指令，已干净 Detach 子进程 (PID: %d)", pid)
                    }
                    break
                }

                // 子进程退出或终止 (Wxx / Xxx)
                if reply.hasPrefix("W") || reply.hasPrefix("X") {
                    NSLog("[TXMDebugger] 子进程已退出 (PID: %d, reply=%@)", pid, reply)
                    break
                }

                if reply.hasPrefix("E") {
                    break
                }

                // 解析 T<AA> / S<AA> 信号编号（例如 05=SIGTRAP, 0b=SIGSEGV, 0a=SIGBUS, 1e=SIGUSR1, 0e=SIGALRM）
                var sigHex = ""
                if (reply.hasPrefix("T") || reply.hasPrefix("S")), reply.count >= 3 {
                    let sIdx = reply.index(reply.startIndex, offsetBy: 1)
                    let eIdx = reply.index(reply.startIndex, offsetBy: 3)
                    sigHex = String(reply[sIdx..<eIdx]).lowercased()
                }

                // 非 SIGTRAP (05) 信号：
                // QEMU TCG 自修改代码页保护 (SIGSEGV 0b / SIGBUS 0a)、Unity BoehmGC 线程同步 (SIGINFO 1d / SIGUSR1 1e / SIGUSR2 1f)
                // 及 Android ART 空指针检查高度依赖客态自身 sigaction 处理器！
                // 关键：在多线程进程中必须使用 `vCont;C<sig>:<tid>;c` 将信号精准投递给触发线程并恢复所有其他线程；
                // 若只发裸 `C<sig>`，debugserver 会把信号投给默认线程而非触发线程，导致 Unity GC Finalizer 陷入无限信号风暴卡死（0 帧）！
                if sigHex != "05" {
                    if sigHex == "11" || sigHex == "02" || sigHex.isEmpty {
                        // SIGSTOP (11) / SIGINT (02) 为调试器自身 0x03 中断，无任何待投递的客态业务信号：
                        // 若已进入自动 Detach 流程，此刻发送 D 不会吞掉任何 BoehmGC 挂起/唤醒信号，零死锁风险。
                        if pendingAutoDetach {
                            _ = sendGDB("D")
                            NSLog("[TXMDebugger] 🚀 大型 TXM 区域已就绪且子进程进入高频运行信号期，已在安全空窗期自动干净 Detach 释放全速性能 (PID: %d)", pid)
                            break
                        }
                        nextResumeCmd = "c"
                        continue
                    }

                    let tid = extractThreadID(from: reply)
                    let resumeWithSignal = tid.map { "vCont;C\(sigHex):\($0);c" } ?? ("C" + sigHex)

                    // 除真正致命/页故障信号 (SIGILL 04 / SIGABRT 06 / SIGBUS 0a / SIGSEGV 0b) 外，
                    // 其余运行时信号（含 Unity BoehmGC 的 SIGXCPU 18 / SIGINFO 1d / SIGUSR1 1e / SIGUSR2 1f 等）
                    // 一律零额外 p20 往返、零日志刷屏快路径透传，避免拖卡游戏渲染帧率。
                    let crashOrFaultSignals: Set<String> = ["04", "06", "0a", "0b"]
                    if !crashOrFaultSignals.contains(sigHex) {
                        // 若子进程已完成大型 TXM 池预热（≥ 256 MiB，如 Husk 512 MiB 一次性池），且超过 2 秒未再发新 brk，
                        // 此刻进入高频 GC/运行时信号期：先原样透传当前信号（避免吞掉 GC 线程挂起信号导致死锁），
                        // 再延时 150ms 发送 0x03 中断在安全空窗期发 D 干净 Detach（对齐 StikDebug 不常驻策略）。
                        if lastLargeTXMAllocTime > 0,
                           (CFAbsoluteTimeGetCurrent() - lastLargeTXMAllocTime) > 2.0 {
                            runtimeSignalCountAfterLargeAlloc += 1
                            if runtimeSignalCountAfterLargeAlloc >= 4 {
                                pendingAutoDetach = true
                                let now = CFAbsoluteTimeGetCurrent()
                                if (now - lastAutoDetachInterruptTime) >= 0.25 {
                                    lastAutoDetachInterruptTime = now
                                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
                                        if !sessionFlag.isStopped {
                                            sessionFlag.sendInterruptByte()
                                        }
                                    }
                                }
                            }
                        }
                        nextResumeCmd = resumeWithSignal
                        continue
                    }

                    let threadSuffix = tid.map { ";thread:\($0);" } ?? ""
                    let faultPC = sendGDB("p20" + threadSuffix).flatMap(decodeLE64) ?? 0
                    let faultKey = "\(sigHex)@\(threadSuffix):\(String(format: "%llx", faultPC))"
                    if faultKey == lastFaultKey {
                        repeatedFaultCount += 1
                    } else {
                        lastFaultKey = faultKey
                        repeatedFaultCount = 1
                    }

                    if repeatedFaultCount == 1 || repeatedFaultCount == 16 {
                        NSLog("[TXMDebugger] 📡 透传子进程信号 %@ (PID: %d, pc=0x%llx, count=%d, reply=%@)",
                              resumeWithSignal, pid, faultPC, repeatedFaultCount, String(reply.prefix(64)))
                    }
                    if repeatedFaultCount > 24 && (sigHex == "0b" || sigHex == "0a" || sigHex == "04" || sigHex == "06") {
                        NSLog("[TXMDebugger] ❌ 子进程在 pc=0x%llx 处连续触发不可恢复致命信号 0x%@ (%d 次)，安全脱离调试会话",
                              faultPC, sigHex, repeatedFaultCount)
                        _ = sendGDB("D")
                        break
                    }

                    nextResumeCmd = resumeWithSignal
                    continue
                }

                repeatedFaultCount = 0
                lastFaultKey = ""
                pendingAutoDetach = false

                let threadSuffix = extractThreadSuffix(from: reply)
                guard let pcHex = sendGDB("p20" + threadSuffix),
                      let pc = decodeLE64(pcHex), pc > 0 else {
                    continue
                }

                // 读取当前 PC 处 4 字节 ARM64 指令，识别是否为 TXM 协同断点
                guard let insnHex = sendGDB(String(format: "m%llx,4", pc)),
                      let insn = decodeLE32(insnHex) else {
                    continue
                }

                // ARM64 brk #imm16 编码: 0xd4200000 | (imm16 << 5)
                // brk #0xf00d -> 0xd43e01a0 ; brk #0x69 -> 0xd4200d20
                if insn == 0xd43e01a0 {
                    let x16 = sendGDB("p10" + threadSuffix).flatMap(decodeLE64) ?? 0
                    if x16 == 0 {
                        // JIT26Detach: 跳过 brk 指令并干净 Detach
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        _ = sendGDB("D")
                        NSLog("[TXMDebugger] 🔌 收到子进程 JIT26Detach (x16=0)，已安全断开调试器 (PID: %d)", pid)
                        break
                    } else if x16 == 1 {
                        // JIT26PrepareRegion: x0=address, x1=length
                        let reqAddr = sendGDB("p0" + threadSuffix).flatMap(decodeLE64) ?? 0
                        let reqLen = sendGDB("p1" + threadSuffix).flatMap(decodeLE64) ?? 0
                        let resultAddr = blessTXMRegion(addr: reqAddr, length: reqLen)
                        _ = sendGDB("P0=" + encodeLE64(resultAddr) + threadSuffix)
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        if reqAddr == 0 && reqLen >= (256 * 1024 * 1024) && resultAddr != 0 {
                            lastLargeTXMAllocTime = CFAbsoluteTimeGetCurrent()
                            runtimeSignalCountAfterLargeAlloc = 0
                        }
                        NSLog("[TXMDebugger] ⚡️ 已响应 brk #0xf00d (x16=1): req=0x%llx len=0x%llx -> res=0x%llx", reqAddr, reqLen, resultAddr)
                    } else {
                        // 其他未知指令码：安全跳过 brk 避免子进程死锁
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                    }
                } else if insn == 0xd4200d20 {
                    // 兼容 StikJIT 经典 brk #0x69 探测指令：直接跳过断点即可，避免误改只读内存
                    _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                    NSLog("[TXMDebugger] ⚡️ 已响应 brk #0x69 探测断点 (pc=0x%llx -> +4)", pc)
                } else if (insn & 0xffe0001f) == 0xd4200000 {
                    // 其他未知 brk 指令：跳过 PC+4 避免死锁
                    _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                    NSLog("[TXMDebugger] ⚠️ 跳过未知 brk 指令 0x%08x (pc=0x%llx -> +4)", insn, pc)
                } else {
                    nextResumeCmd = "C05"
                }
            }
        }
    }
}

// MARK: - 对齐 SideStore：Bonjour 动态 RemotePairing 端口自动发现器 (强制绑定主线程 RunLoop.main)

public final class RemotePairingPortDiscoverer: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    public static let shared = RemotePairingPortDiscoverer()
    private var browser: NetServiceBrowser?
    private var remotedBrowser: NetServiceBrowser?
    private var activeServices: [NetService] = []
    private let lock = NSLock()
    private var _discoveredPorts: [UInt16] = []
    private var isStarted = false
    
    public var discoveredPort: UInt16? {
        lock.lock()
        defer { lock.unlock() }
        if let first = _discoveredPorts.first {
            return first
        }
        if let cached = UserDefaults.standard.value(forKey: "DiscoveredRemotePairingPort") as? Int, cached > 0 {
            return UInt16(cached)
        }
        return nil
    }
    
    public var allDiscoveredPorts: [UInt16] {
        lock.lock()
        defer { lock.unlock() }
        return _discoveredPorts
    }
    
    public func recordDiscoveredPort(_ port: UInt16) {
        guard port > 0 else { return }
        lock.lock()
        _discoveredPorts.removeAll { $0 == port }
        _discoveredPorts.insert(port, at: 0)
        lock.unlock()
        UserDefaults.standard.set(Int(port), forKey: "DiscoveredRemotePairingPort")
        
        // 发现有效端口后延时安全停止 Bonjour 探测，彻底避免后台 RunLoop 句柄累积导致发热与卡死
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.stopBrowsers()
        }
    }
    
    public func stopBrowsers() {
        self.browser?.stop()
        self.browser?.delegate = nil
        self.browser = nil
        self.remotedBrowser?.stop()
        self.remotedBrowser?.delegate = nil
        self.remotedBrowser = nil
        
        lock.lock()
        for s in activeServices {
            s.stop()
            s.delegate = nil
            s.remove(from: .main, forMode: .common)
        }
        activeServices.removeAll()
        isStarted = false
        lock.unlock()
    }
    
    public func start() {
        let block = { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let alreadyStarted = self.isStarted
            self.isStarted = true
            self.lock.unlock()
            guard !alreadyStarted else { return }
            self.startBrowsersOnMainRunLoop()
        }
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
    
    private func startBrowsersOnMainRunLoop() {
        self.browser?.stop()
        self.remotedBrowser?.stop()
        
        let b1 = NetServiceBrowser()
        b1.delegate = self
        b1.schedule(in: .main, forMode: .common)
        b1.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        self.browser = b1
        
        let b2 = NetServiceBrowser()
        b2.delegate = self
        b2.schedule(in: .main, forMode: .common)
        b2.searchForServices(ofType: "_remoted._tcp.", inDomain: "local.")
        self.remotedBrowser = b2
        
        NSLog("[RemotePairingDiscoverer] 🚀 已在主线程 RunLoop 启动 Bonjour 动态服务探测 (_remotepairing._tcp / _remoted._tcp)")
    }
    
    /// 当后台连接线程发现尚未拿到实时 Bonjour 端口时，主动触发主线程刷新并等待最多 timeout 秒
    public func waitForDiscoveryIfNeeded(timeout: TimeInterval = 1.0) {
        if !allDiscoveredPorts.isEmpty { return }
        DispatchQueue.main.async { [weak self] in
            self?.startBrowsersOnMainRunLoop()
        }
        guard !Thread.isMainThread else { return }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !allDiscoveredPorts.isEmpty {
                break
            }
            Thread.sleep(forTimeInterval: 0.08)
        }
    }
    
    public func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        NSLog("[RemotePairingDiscoverer] 🔍 发现 RemotePairing 服务: %@ (%@), 正在解析端口...", service.name, service.type)
        service.delegate = self
        service.schedule(in: .main, forMode: .common)
        service.resolve(withTimeout: 4.0)
        lock.lock()
        activeServices.append(service)
        lock.unlock()
    }
    
    public func netServiceDidResolveAddress(_ sender: NetService) {
        if sender.port > 0 {
            let port = UInt16(sender.port)
            recordDiscoveredPort(port)
            NSLog("[RemotePairingDiscoverer] 🎉 成功通过 Bonjour 解析到动态 RemotePairing 端口: %d (服务: %@)", port, sender.name)
        }
        cleanupService(sender)
    }
    
    public func netService(_ sender: NetService, didNotResolve errorDict: [String : NSNumber]) {
        NSLog("[RemotePairingDiscoverer] ⚠️ RemotePairing 端口解析未成功: %@", errorDict)
        cleanupService(sender)
    }
    
    private func cleanupService(_ sender: NetService) {
        sender.stop()
        sender.delegate = nil
        sender.remove(from: .main, forMode: .common)
        lock.lock()
        activeServices.removeAll { $0 === sender }
        lock.unlock()
    }
}

/// 回答 lockdownd 的 `Marco` 并回 `Polo`。
///
/// loopback VPN 过来的连接会被 lockdownd 当作网络 host；没有 heartbeat 时，
/// CoreDeviceProxy 完成 TLS 后会在 tunnel 请求上被挂断（SideInstaller / StikDebug /
/// Feather / minimuxer 都保持同样的 heartbeat）。iOS 每个 pairing 只保留一个 heartbeat，
/// 因此新连接建立前必须先停掉旧的。
final class LockdownHeartbeat {
    private let client: OpaquePointer
    private let deviceIP: String
    private let lock = NSLock()
    private var stopped = false
    private var answered = false
    private var thread: Thread?

    /// idevice 的 `IdeviceError::Heartbeat` 错误码；subCode 1 表示设备即将休眠，2 表示 Marco 迟到。
    private static let heartbeatErrorCode: Int32 = 100

    init(client: OpaquePointer, deviceIP: String) {
        self.client = client
        self.deviceIP = deviceIP
        // 强引用 self：线程必须在退出前执行 run() 的 defer，把 heartbeat client 释放掉。
        let t = Thread { [self] in run() }
        t.name = "gnoix.lockdown.heartbeat"
        t.qualityOfService = .userInitiated
        self.thread = t
        t.start()
    }

    func waitUntilAnswered(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let ok = answered
            let isStopped = stopped
            lock.unlock()
            if ok { return true }
            if isStopped { return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
        lock.lock()
        let ok = answered
        lock.unlock()
        return ok
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    private func run() {
        defer { SideFFI.heartbeatClientFree?(client) }
        var wait: UInt64 = 15
        while !isStopped {
            var interval: UInt64 = 0
            if let err = SideFFI.heartbeatGetMarco?(client, wait, &interval) {
                let code = err.pointee.code
                let subCode = err.pointee.sub_code
                if isStopped { return }
                if code == Self.heartbeatErrorCode {
                    // 设备休眠或 Marco 迟到：继续等待，不结束 heartbeat。
                    continue
                }
                NSLog("[SideRemoteInstaller] lockdownd heartbeat 结束 (%@, code=%d, sub=%d)", deviceIP, code, subCode)
                return
            }
            if isStopped { return }
            if let err = SideFFI.heartbeatSendPolo?(client) {
                let code = err.pointee.code
                NSLog("[SideRemoteInstaller] lockdownd heartbeat Polo 发送失败 (code=%d)", code)
                return
            }
            wait = interval + 5
            lock.lock()
            let firstAnswer = !answered
            answered = true
            lock.unlock()
            if firstAnswer {
                NSLog("[SideRemoteInstaller] lockdownd heartbeat 已应答 (%@，间隔 %llu 秒)", deviceIP, interval)
            }
        }
    }
}



