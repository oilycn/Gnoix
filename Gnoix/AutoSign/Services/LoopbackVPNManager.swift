import Foundation
import UIKit
import Network
import Combine
import Darwin

/// 本地通道与网络接口检测管理器
/// 纯内存微秒级检测，零 NetworkExtension 权限依赖，彻底根除 permission denied 与卡顿
public final class LoopbackVPNManager: ObservableObject {
    public static let shared = LoopbackVPNManager()

    /// 当前回环网卡 (如外部 WireGuard 10.7.0.1) 是否处于活跃状态
    @Published public private(set) var isConnected: Bool = false

    /// 是否正在探测中
    @Published public private(set) var isConnecting: Bool = false

    /// 当前活跃的通道名称
    @Published public private(set) var activeVPNName: String = "未连接"

    /// 最近一次用户主动「回环 VPN」体检的实测握手结果（nil 表示尚未实测或网络接口刚变化需回退被动判断）
    @Published public private(set) var lastVerifiedReachable: Bool? = nil

    /// 供 UI 判断当前回环通道是否已打通：
    /// 优先采信实测握手结果（兼容软路由 10.7.0.1 与“接口在但未握手”），未实测前按 utun 网卡状态判断
    public var isLoopbackChannelReady: Bool {
        lastVerifiedReachable ?? isConnected
    }

    private let vpnQueue = DispatchQueue(label: "cn.oily.Gnoix.vpn.queue", qos: .utility)
    private let pathMonitor = NWPathMonitor()
    private var pathDebounceWorkItem: DispatchWorkItem?
    private var lastNetworkFingerprint: String = ""
    private var lastSoftRouterReachable: Bool = false
    private var lastSoftRouterProbeTime: Date = .distantPast

    private init() {
        // 初始检测一次状态
        refreshStatus(forceProbe: true)

        // 被动监听系统网络路径变化（0.25s 防抖，过滤系统日常路由微调导致的误清除）
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            guard let self = self else { return }
            self.pathDebounceWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.refreshStatus()
            }
            self.pathDebounceWorkItem = work
            self.vpnQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
        pathMonitor.start(queue: vpnQueue)

        // 当用户在系统「设置」中开启/关闭外部 VPN 或切回前台时，立即重新评估通道（含软路由 10.7.0.1）
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(vpnStatusDidChange),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(vpnStatusDidChange),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }

    deinit {
        pathDebounceWorkItem?.cancel()
        pathMonitor.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func vpnStatusDidChange() {
        refreshStatus(forceProbe: true)
    }

    // MARK: - 状态刷新与全方位检测

    /// 同步用户主动触发的「回环 VPN」实测结果，实时刷新状态栏 ON / OFF 显示
    public func recordProbeResult(_ probe: ChannelProbe) {
        vpnQueue.async { [weak self] in
            guard let self = self else { return }
            if probe.utunAddress == nil || probe.kind == .routerReflect {
                self.lastSoftRouterReachable = probe.verified
                self.lastSoftRouterProbeTime = Date()
            }
        }
        let update = {
            if self.lastVerifiedReachable != probe.verified {
                self.lastVerifiedReachable = probe.verified
            }
            if let addr = probe.utunAddress, !addr.isEmpty, !self.isConnected {
                self.isConnected = true
                self.activeVPNName = "回环网卡已连接 (\(addr))"
            } else if probe.verified && !self.isConnected {
                self.isConnected = true
                self.activeVPNName = "\(probe.kind.rawValue) (\(probe.endpoint))"
            }
        }
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    /// 刷新当前通道状态：
    /// 1. 优先零开销读取 utun 虚拟网卡；
    /// 2. 在 Wi-Fi 环境下（且未处于签名安装或断网卡点窗口期）轻量探测软路由 10.7.0.1 回环；
    /// 3. 通过网络指纹防抖，避免 NWPathMonitor 路由抖动把已打通状态误重置为 OFF。
    public func refreshStatus(forceProbe: Bool = false) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let isBusySigningOrGlitch = AutoSignManager.shared.isProcessing
                || AutoSignManager.shared.cellularGlitchStep != .idle

            self.vpnQueue.async { [weak self] in
                guard let self = self else { return }
                let utunInfo = self.getActiveUtunInfo()
                let isWiFi = NetworkInterface.isWiFiActive()
                let lanIP = NetworkInterface.primaryLANIPv4() ?? ""
                let fingerprint = "\(utunInfo.active)|\(utunInfo.ipAddress ?? "")|\(isWiFi)|\(lanIP)"
                let networkChanged = !self.lastNetworkFingerprint.isEmpty && self.lastNetworkFingerprint != fingerprint
                self.lastNetworkFingerprint = fingerprint

                if utunInfo.active {
                    // 分支 A：utun 虚拟网卡在线（LocalDevVPN / 内置 VPN / WireGuard）
                    let newName = "回环网卡已连接 (\(utunInfo.ipAddress ?? "utun"))"
                    DispatchQueue.main.async {
                        if !self.isConnected || self.isConnecting || self.activeVPNName != newName {
                            self.isConnected = true
                            self.isConnecting = false
                            self.activeVPNName = newName
                        }
                        if networkChanged && self.lastVerifiedReachable != nil {
                            self.lastVerifiedReachable = nil
                        }
                    }
                    return
                }

                if isBusySigningOrGlitch {
                    // 分支 B：签名安装 / 断网卡点引导期间严格禁止任何 TCP 探测，且保持现有状态不动
                    return
                }

                if isWiFi {
                    // 分支 C：Wi-Fi 下无 utun，检查是否命中软路由 10.7.0.1 回流
                    // 进入前台时 didBecomeActive / willEnterForeground 会连续触发两次 forceProbe：
                    // 1 秒内的强制探测合并一次，避免短时间内重复发起最多 2×0.6s 的 Socket poll。
                    let cooldownWindow: TimeInterval = forceProbe ? 1.0 : 3.0
                    let withinCooldown = !networkChanged
                        && Date().timeIntervalSince(self.lastSoftRouterProbeTime) < cooldownWindow
                    let didFreshProbe = !withinCooldown
                    let softRouterReady: Bool
                    if withinCooldown {
                        softRouterReady = self.lastSoftRouterReachable
                    } else {
                        softRouterReady = LoopbackVPNManager.isHostPortReachable(
                            host: "10.7.0.1",
                            ports: [62078, 49152],
                            timeoutSeconds: 0.3
                        )
                        self.lastSoftRouterReachable = softRouterReady
                        self.lastSoftRouterProbeTime = Date()
                    }
                    let newName = softRouterReady ? "软路由回环已就绪 (10.7.0.1)" : "局域网直连模式"
                    DispatchQueue.main.async {
                        if self.isConnected != softRouterReady || self.isConnecting || self.activeVPNName != newName {
                            self.isConnected = softRouterReady
                            self.isConnecting = false
                            self.activeVPNName = newName
                        }
                        if (networkChanged || forceProbe || didFreshProbe) && self.lastVerifiedReachable != nil {
                            self.lastVerifiedReachable = nil
                        }
                    }
                } else {
                    // 分支 D：纯蜂窝且无 VPN 虚拟网卡，不发起 Socket 探测
                    self.lastSoftRouterReachable = false
                    let newName = "局域网直连模式"
                    DispatchQueue.main.async {
                        if self.isConnected || self.isConnecting || self.activeVPNName != newName {
                            self.isConnected = false
                            self.isConnecting = false
                            self.activeVPNName = newName
                        }
                        if self.lastVerifiedReachable != nil {
                            self.lastVerifiedReachable = nil
                        }
                    }
                }
            }
        }
    }

    // MARK: - 核心前置接口：确保通信通道就绪 (全面放行，零阻断)

    /// 检查通道状态：兼容 10.7.0.1 回环、小火箭/Loon 代理、软路由 NAT 回环及局域网直连
    @discardableResult
    public func ensureVPNConnected() async -> (success: Bool, message: String) {
        let utunInfo = getActiveUtunInfo()
        if utunInfo.active {
            let label = utunInfo.ipAddress?.hasPrefix("10.7.") == true ? "回环已就绪 (10.7.0.1)" : "VPN代理已就绪 (\(utunInfo.ipAddress ?? "utun"))"
            await MainActor.run {
                self.isConnected = true
                self.isConnecting = false
                self.activeVPNName = label
            }
            return (true, "检测到外部回环/VPN接口畅通")
        }

        let isSoftRouterReady = LoopbackVPNManager.isHostPortReachable(host: "10.7.0.1", ports: [49152, 62078], timeoutSeconds: 0.25)
        if isSoftRouterReady {
            await MainActor.run {
                self.isConnected = true
                self.isConnecting = false
                self.activeVPNName = "软路由回环已就绪 (10.7.0.1)"
            }
            return (true, "检测到软路由 10.7.0.1 回环通道畅通")
        }

        await MainActor.run {
            self.isConnected = false
            self.isConnecting = false
            self.activeVPNName = "局域网/直连模式"
        }
        // 全面放行：ID 签走局域网配对直连，一年证书走本地 OTA 直装，绝不硬性阻断流程
        return (true, "局域网直连与本地 OTA 通道就绪")
    }

    // MARK: - 兼容接口

    public func startVPN() async throws {
        refreshStatus()
    }

    public func stopVPN() {
        refreshStatus()
    }

    // MARK: - 底层硬件级网络接口探测 (getifaddrs + Socket 毫秒探测)

    /// 检查当前设备是否挂载了活跃的 utun* 虚拟网络接口
    public func isUtunInterfaceActive() -> Bool {
        return getActiveUtunInfo().active
    }

    /// 当前是否处于有效的回环状态 (支持 10.7 专用回环、外部 VPN 代理或软路由回环)
    /// 注意：保持"实时、不缓存"的原始语义 —— 断网卡点通道依赖瞬时状态，
    /// 任何缓存都会让门禁在网络变化后给出过期的 true，把流程带向死路。
    public var is10_7_LoopbackActive: Bool {
        let utun = getActiveUtunInfo()
        if utun.active { return true }
        // 若没有本地 utun 虚拟网卡，尝试快速非阻塞探测 10.7.0.1 (软路由 NAT 转发模式)
        if LoopbackVPNManager.isHostPortReachable(host: "10.7.0.1", ports: [49152, 62078], timeoutSeconds: 0.25) {
            return true
        }
        return false
    }

    // MARK: - 通道探测：说出"到底命中了哪条路"

    /// 命中的通道类型。用于 UI 展示与排障，避免"连上了但其实不知道连的是什么"。
    public enum ChannelKind: String {
        /// utun 虚拟网卡（LocalDevVPN / WireGuard / 小火箭等）
        case loopbackVPN = "回环 VPN"
        /// 无 utun，但 10.7.0.1 可达：软路由 nft 地址交换 / 路由器回流
        case routerReflect = "软路由回流"
        /// 本机 Wi-Fi 网卡 IP 自连（非标准，但 iOS 上可能可用）
        case selfLAN = "本机局域网自连"
        /// 127.0.0.1 自连（非标准）
        case selfLoopback = "本机回环自连"
        /// 全部不可达
        case none = "未就绪"

        /// 是否属于标准回环通道（可写回签名安装门禁）
        public var isStandardLoopback: Bool { self == .loopbackVPN || self == .routerReflect }
    }

    public struct ChannelProbe {
        public let kind: ChannelKind
        /// 命中的 host:port，未命中时为空
        public let endpoint: String
        /// 当时探测到的 utun 地址（若有）
        public let utunAddress: String?
        /// 是否完成过真实 TCP 握手（仅"网卡存在"时为 false）
        public let verified: Bool

        public init(kind: ChannelKind, endpoint: String, utunAddress: String?, verified: Bool = true) {
            self.kind = kind
            self.endpoint = endpoint
            self.utunAddress = utunAddress
            self.verified = verified
        }

        public var isReady: Bool { kind != .none }

        /// 是否属于标准回环通道（可写回签名安装门禁）
        public var isStandardLoopback: Bool { kind.isStandardLoopback }
    }

    /// 探测中标记：安装/续签进行中时，任何通道探测都必须让路
    private let probeLock = NSLock()
    private var _isProbing = false

    /// 是否正在探测（安装流程可据此避让）
    public var isProbingChannel: Bool {
        probeLock.lock(); defer { probeLock.unlock() }
        return _isProbing
    }

    /// 按优先级实测并返回命中的通道。
    /// **仅供「通道体检」这类用户主动触发的场景调用**（内部最多 4 次 0.25s 探测，会产生真实 TCP 连接）。
    /// ⚠️ 绝不可在 App 前台/安装流程中自动调用：断网卡点通道 (Glitch Protocol) 依赖独占的瞬时窗口。
    /// - Parameter includeSelfCandidates: 是否追加"本机 IP 自连"探测（仅体检时需要，会显著延长耗时）
    @discardableResult
    public func probeChannel(includeSelfCandidates: Bool = true) -> ChannelProbe {
        probeLock.lock()
        if _isProbing {
            probeLock.unlock()
            return ChannelProbe(kind: .none, endpoint: "", utunAddress: nil, verified: false)
        }
        _isProbing = true
        probeLock.unlock()
        defer {
            probeLock.lock(); _isProbing = false; probeLock.unlock()
        }

        let utunInfo = getActiveUtunInfo()
        let utunAddress = utunInfo.ipAddress

        // 1) 10.7.0.1：软路由反射 / 本地回环 VPN 的出口地址
        if let port = Self.firstReachablePort(host: "10.7.0.1", ports: [62078, 49152]) {
            let kind: ChannelKind = (utunInfo.active && (utunAddress?.hasPrefix("10.7.") ?? false))
                ? .loopbackVPN
                : .routerReflect
            return ChannelProbe(kind: kind, endpoint: "10.7.0.1:\(port)", utunAddress: utunAddress)
        }

        // 2) 存在 utun 但 10.7.0.1 不可达（代理软件，或 VPN 半通）
        if utunInfo.active {
            return ChannelProbe(kind: .loopbackVPN,
                                endpoint: utunAddress ?? "utun",
                                utunAddress: utunAddress,
                                verified: false)
        }

        guard includeSelfCandidates else {
            return ChannelProbe(kind: .none, endpoint: "", utunAddress: utunAddress, verified: false)
        }

        // 3) 本机局域网自连（依赖 iOS 是否允许 App 连接自己的 en0 地址）
        for entry in NetworkInterface.lanIPv4Entries() {
            if let port = Self.firstReachablePort(host: entry.address, ports: [62078, 49152]) {
                return ChannelProbe(kind: .selfLAN, endpoint: "\(entry.address):\(port)", utunAddress: nil)
            }
        }

        // 4) 纯回环自连
        if let port = Self.firstReachablePort(host: "127.0.0.1", ports: [62078, 49152]) {
            return ChannelProbe(kind: .selfLoopback, endpoint: "127.0.0.1:\(port)", utunAddress: nil)
        }

        return ChannelProbe(kind: .none, endpoint: "", utunAddress: utunAddress, verified: false)
    }

    /// 返回第一个可握手的端口；全失败返回 nil。
    private static func firstReachablePort(host: String, ports: [Int], timeoutSeconds: Double = 0.25) -> Int? {
        for port in ports {
            if isHostPortReachable(host: host, ports: [port], timeoutSeconds: timeoutSeconds) {
                return port
            }
        }
        return nil
    }

    /// 毫秒级非阻塞探测关键回环端口是否畅通
    public static func isHostPortReachable(host: String = "10.7.0.1", ports: [Int] = [49152, 62078], timeoutSeconds: Double = 0.25) -> Bool {
        for port in ports {
            var hints = addrinfo()
            hints.ai_family = AF_INET
            hints.ai_socktype = SOCK_STREAM

            var servinfo: UnsafeMutablePointer<addrinfo>?
            let portStr = String(port)
            let status = getaddrinfo(host, portStr, &hints, &servinfo)
            guard status == 0, let info = servinfo else { continue }
            defer { freeaddrinfo(servinfo) }

            let sock = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard sock >= 0 else { continue }
            defer { Darwin.close(sock) }

            // 设置非阻塞
            let flags = fcntl(sock, F_GETFL, 0)
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)

            let res = connect(sock, info.pointee.ai_addr, info.pointee.ai_addrlen)
            if res == 0 {
                return true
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
                            return true
                        }
                    }
                }
            }
        }
        return false
    }

    /// 获取当前活跃的 utun 虚拟网卡信息 (微秒级纯内存 getifaddrs 检测，彻底杜绝未开启 VPN 时的 Socket poll 超时卡顿)
    /// 兼容 WireGuard(10.7.*)、小火箭、Loon、Stash 等各类虚拟网卡
    public func getActiveUtunInfo() -> (active: Bool, interfaceName: String?, ipAddress: String?) {
        guard let entry = NetworkInterface.activeUtunIPv4() else { return (false, nil, nil) }
        return (true, entry.name, entry.address)
    }

    /// 一键跳转系统 VPN 设置页面
    public func openSystemVPNSettings() {
        if let url = URL(string: "App-prefs:root=General&path=VPN"), UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url)
        } else if let settingsUrl = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(settingsUrl)
        }
    }

    // MARK: - WireGuard 回环配置文件生成与导出

    /// 标准本地回环 WireGuard 配置文件内容
    public static var defaultWireGuardConfigText: String {
        """
        [Interface]
        PrivateKey = aG5vaXhsb29wYmFja3ByaXZhdGVrZXlmYXN0c2lnbjA=
        Address = 10.7.0.1/32
        DNS = 1.1.1.1

        [Peer]
        PublicKey = aG5vaXhsb29wYmFja3B1YmxpY2tleWZhc3RzaWduMTI=
        Endpoint = 127.0.0.1:0
        AllowedIPs = 10.7.0.0/24
        """
    }

    /// 导出本地回环 WireGuard 配置文件 (Gnoix-Loopback.conf) 到临时目录供导入或分享
    public static func exportWireGuardConfigFile() -> URL? {
        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent("Gnoix-Loopback.conf")
        do {
            try defaultWireGuardConfigText.write(to: fileURL, atomically: true, encoding: .utf8)
            return fileURL
        } catch {
            print("[LoopbackVPN] 写入临时配置文件失败: \(error)")
            return nil
        }
    }
}
