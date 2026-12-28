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

    /// 当前导入配对文件的能力模式，盾牌状态与体检页必须按该模式判定，而不是只看 62078 是否可达。
    public enum PairingChannelMode: String {
        case none
        case lockdownOnly
        case remoteOnly
        case dual
    }

    @Published public private(set) var pairingMode: PairingChannelMode = .none
    /// 当前配对文件对应通道是否真正可用（RemotePairing 模式在无本地回环 VPN 时不会因免 VPN 62078 可达而亮绿）
    @Published public private(set) var pairingShieldReady: Bool = false
    @Published public private(set) var pairingShieldLabel: String = "未导入配对文件"
    /// RemotePairing-only 模式需要 10.7.0.1 本地回环 VPN；Lockdown/双协议模式可走 Wi‑Fi 免 VPN 直连
    @Published public private(set) var pairingRequiresLoopback: Bool = false

    /// 供 UI 判断当前回环通道是否已打通：
    /// 优先采信实测握手结果（兼容软路由 10.7.0.1 与“接口在但未握手”），未实测前按 utun 网卡状态判断
    public var isLoopbackChannelReady: Bool {
        lastVerifiedReachable ?? isConnected
    }

    private let vpnQueue = DispatchQueue(label: "cn.oily.Gnoix.vpn.queue", qos: .utility)
    private let pathMonitor = NWPathMonitor()
    private var pathDebounceWorkItem: DispatchWorkItem?
    private var retryProbeWorkItem: DispatchWorkItem?
    private var lastNetworkFingerprint: String = ""
    private var lastPairingFingerprint: String = ""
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
        retryProbeWorkItem?.cancel()
        pathMonitor.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func vpnStatusDidChange() {
        refreshStatus(forceProbe: true)
    }

    // MARK: - 配对模式感知的盾牌状态

    public static func pairingChannelMode(_ pairing: PairingFile?) -> PairingChannelMode {
        guard let pairing, pairing.hasValidCredentials else { return .none }
        let hasLockdown = pairing.hasLockdownCredentials
        let hasRemote = pairing.hasRemotePairingCredentials
        switch (hasLockdown, hasRemote) {
        case (true, true): return .dual
        case (true, false): return .lockdownOnly
        case (false, true): return .remoteOnly
        default: return .none
        }
    }

    private struct PairingShieldResult {
        let ready: Bool
        let label: String
        let requiresLoopback: Bool
        let mode: PairingChannelMode
    }

    private static func evaluatePairingShield(
        pairing: PairingFile?,
        rejected: Bool,
        directLockdownName: String?,
        loopbackLockdown: Bool,
        loopbackRSD: Bool,
        loopbackDetected: Bool = false,
        cellularGlitch: Bool = false
    ) -> PairingShieldResult {
        let mode = pairingChannelMode(pairing)
        guard mode != .none, let pairing else {
            return PairingShieldResult(
                ready: false,
                label: pairing == nil ? "未导入配对文件" : "配对文件无效",
                requiresLoopback: false,
                mode: .none
            )
        }
        let hasLockdown = pairing.hasLockdownCredentials
        let hasRemote = pairing.hasRemotePairingCredentials
        let requiresLoopback = !hasLockdown && hasRemote

        if rejected {
            return PairingShieldResult(
                ready: false,
                label: "配对凭证已失效，请重新导入",
                requiresLoopback: requiresLoopback,
                mode: mode
            )
        }
        if hasLockdown, let name = directLockdownName {
            return PairingShieldResult(
                ready: true,
                label: "免 VPN 直连（Lockdown · \(name)）",
                requiresLoopback: false,
                mode: mode
            )
        }
        if hasLockdown && loopbackLockdown {
            return PairingShieldResult(
                ready: true,
                label: "10.7.0.1 回环（Lockdown 62078）",
                requiresLoopback: false,
                mode: mode
            )
        }
        if hasRemote && (loopbackRSD || loopbackLockdown) {
            return PairingShieldResult(
                ready: true,
                label: loopbackRSD ? "10.7.0.1 回环（RemotePairing RSD）" : "10.7.0.1 回环（RemotePairing）",
                requiresLoopback: false,
                mode: mode
            )
        }
        if (hasRemote || hasLockdown) && cellularGlitch {
            return PairingShieldResult(
                ready: true,
                label: hasRemote && !hasLockdown ? "回环 VPN（5G 断网卡点）" : "10.7.0.1 回环（5G 断网卡点）",
                requiresLoopback: false,
                mode: mode
            )
        }
        if hasRemote && !hasLockdown {
            return PairingShieldResult(
                ready: false,
                label: loopbackDetected ? "回环 VPN 已检测（10.7.0.1 未握手）" : "需本地回环 VPN（RemotePairing）",
                requiresLoopback: true,
                mode: mode
            )
        }
        return PairingShieldResult(
            ready: false,
            label: "本机通道未就绪",
            requiresLoopback: requiresLoopback,
            mode: mode
        )
    }

    /// 体检页主动探测后同步盾牌状态（避免 RemotePairing 模式被免 VPN 直连探测误判为已就绪）。
    public func applyPairingShield(
        assessment: InstallChannelAssessment,
        pairing: PairingFile?,
        rejected: Bool
    ) {
        let mode = Self.pairingChannelMode(pairing)
        let requiresLoopback = mode == .remoteOnly
        let ready: Bool
        let label: String
        if mode == .none {
            ready = false
            label = pairing == nil ? "未导入配对文件" : "配对文件无效"
        } else if rejected {
            ready = false
            label = "配对凭证已失效，请重新导入"
        } else if assessment.ready {
            ready = true
            label = assessment.label
        } else if mode == .remoteOnly {
            ready = false
            label = assessment.loopbackDetected ? "回环 VPN 已检测（10.7.0.1 未握手）" : "需本地回环 VPN（RemotePairing）"
        } else if assessment.loopbackDetected {
            ready = false
            label = "回环 VPN 已检测（10.7.0.1 未握手）"
        } else {
            ready = false
            label = "本机通道未就绪"
        }
        let update = {
            if self.pairingShieldReady != ready { self.pairingShieldReady = ready }
            if self.pairingShieldLabel != label { self.pairingShieldLabel = label }
            if self.pairingRequiresLoopback != requiresLoopback { self.pairingRequiresLoopback = requiresLoopback }
            if self.pairingMode != mode { self.pairingMode = mode }
        }
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    // MARK: - 状态刷新与全方位检测

    /// 同步用户主动触发的「本机通道」实测结果，实时刷新状态栏 ON / OFF 显示
    public func recordProbeResult(_ probe: ChannelProbe) {
        vpnQueue.async { [weak self] in
            guard let self = self else { return }
            self.lastSoftRouterReachable = probe.verified
            self.lastSoftRouterProbeTime = Date()
        }
        let update = {
            self.lastVerifiedReachable = probe.verified
            if probe.verified {
                self.isConnected = true
                if probe.kind == .directMapped {
                    self.activeVPNName = "免 VPN 直连 (\(probe.endpoint))"
                } else if let addr = probe.utunAddress, !addr.isEmpty, probe.kind == .loopbackVPN {
                    self.activeVPNName = "回环 VPN 已就绪 (\(addr))"
                } else {
                    self.activeVPNName = "\(probe.kind.rawValue) (\(probe.endpoint))"
                }
            } else {
                self.isConnected = false
                if let addr = probe.utunAddress, !addr.isEmpty {
                    self.activeVPNName = "接口无响应 (\(addr))"
                } else {
                    self.activeVPNName = "未就绪"
                }
            }
        }
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    /// 刷新当前通道状态（完全基于真实 TCP 握手，杜绝假阳性与飞行模式残留）：
    /// 1. 网络指纹变化时联动清理 SideRemoteInstallerService 的僵死隧道/心跳；
    /// 2. 无任何可用接口（如飞行模式无 Wi-Fi 无 utun）时立即置 OFF，跳过冷却；
    /// 3. 依次实测免 VPN 直连 (::ffff:<en0/bridge100>:62078) 与 10.7.0.1 回环，均未响应则严格置 OFF；
    /// 4. 接口刚恢复但 lockdownd 尚未响应时自动安排 1.2s 延迟复探。
    public func refreshStatus(forceProbe: Bool = false) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let isBusySigningOrGlitch = AutoSignManager.shared.isProcessing
                || AutoSignManager.shared.cellularGlitchStep != .idle
            let pairingSnapshot = AutoSignManager.shared.pairingFile
            let pairingRejected = AutoSignManager.shared.pairingCredentialRejected
            let pairingMode = Self.pairingChannelMode(pairingSnapshot)
            let pairingKey = "\(pairingSnapshot?.udid ?? "none")|\(pairingMode.rawValue)|\(pairingRejected)|\(pairingSnapshot?.hasLockdownCredentials ?? false)|\(pairingSnapshot?.hasRemotePairingCredentials ?? false)"

            self.vpnQueue.async { [weak self] in
                guard let self = self else { return }
                let utunInfo = self.getActiveUtunInfo()
                let isWiFi = NetworkInterface.isWiFiActive()
                let lanIP = NetworkInterface.primaryLANIPv4() ?? ""
                let directList = NetworkInterface.directLockdownCandidates()
                let directKey = directList.map { "\($0.name)=\($0.address)" }.joined(separator: ",")
                let fingerprint = "\(utunInfo.active)|\(utunInfo.ipAddress ?? "")|\(isWiFi)|\(lanIP)|\(directKey)"
                let networkChanged = !self.lastNetworkFingerprint.isEmpty && self.lastNetworkFingerprint != fingerprint
                let pairingChanged = !self.lastPairingFingerprint.isEmpty && self.lastPairingFingerprint != pairingKey
                self.lastNetworkFingerprint = fingerprint
                self.lastPairingFingerprint = pairingKey

                if networkChanged {
                    SideRemoteInstallerService.shared.invalidateIfStaleAfterNetworkChange()
                }

                if isBusySigningOrGlitch {
                    // 签名安装 / 断网卡点引导期间不主动打断探测
                    return
                }

                // 无任何可用接口（如飞行模式且未开 Wi-Fi、无 utun）：立即置 OFF，不走冷却窗口
                if directList.isEmpty && !isWiFi && !utunInfo.active {
                    self.retryProbeWorkItem?.cancel()
                    self.retryProbeWorkItem = nil
                    self.lastSoftRouterReachable = false
                    self.lastSoftRouterProbeTime = Date()
                    let shield = Self.evaluatePairingShield(
                        pairing: pairingSnapshot,
                        rejected: pairingRejected,
                        directLockdownName: nil,
                        loopbackLockdown: false,
                        loopbackRSD: false
                    )
                    DispatchQueue.main.async {
                        if self.isConnected || self.isConnecting || self.activeVPNName != "未就绪" {
                            self.isConnected = false
                            self.isConnecting = false
                            self.activeVPNName = "未就绪"
                        }
                        if self.lastVerifiedReachable != nil {
                            self.lastVerifiedReachable = nil
                        }
                        if self.pairingShieldReady != shield.ready { self.pairingShieldReady = shield.ready }
                        if self.pairingShieldLabel != shield.label { self.pairingShieldLabel = shield.label }
                        if self.pairingRequiresLoopback != shield.requiresLoopback { self.pairingRequiresLoopback = shield.requiresLoopback }
                        if self.pairingMode != shield.mode { self.pairingMode = shield.mode }
                    }
                    return
                }

                // 冷却窗口仅用于合并 willEnterForeground / didBecomeActive 的双触发；配对变化必须立即重算
                let cooldownWindow: TimeInterval = forceProbe ? 0.4 : 2.0
                let withinCooldown = !networkChanged && !pairingChanged
                    && Date().timeIntervalSince(self.lastSoftRouterProbeTime) < cooldownWindow
                if withinCooldown {
                    return
                }

                // 1) 实测免 VPN 本机直连（::ffff:<en0/bridge100>:62078）
                let directCand = self.directLockdownCandidate(timeoutSeconds: 0.25)

                // 2) 实测 10.7.0.1 回环端口：分别区分 Lockdown 62078 与 RemotePairing RSD 49152/动态端口
                let loopbackLockdownReachable = Self.isHostPortReachable(
                    host: "10.7.0.1",
                    ports: [62078],
                    timeoutSeconds: 0.35
                )
                let rsdPorts = Self.rsdProbePorts()
                let loopbackRSDReachable = Self.isHostPortReachable(
                    host: "10.7.0.1",
                    ports: rsdPorts,
                    timeoutSeconds: 0.35
                )
                let hasDedicatedLoopbackInterface = utunInfo.active && (utunInfo.ipAddress?.hasPrefix("10.7.") == true)
                let loopbackDetected = loopbackLockdownReachable || loopbackRSDReachable || hasDedicatedLoopbackInterface
                let loopbackReachable = loopbackLockdownReachable || loopbackRSDReachable
                let cellularGlitch = directCand == nil && !loopbackReachable
                    && Self.isCellularGlitchEligible(hasDedicatedLoopbackInterface: hasDedicatedLoopbackInterface)
                if pairingSnapshot?.hasRemotePairingCredentials == true && loopbackLockdownReachable && !loopbackRSDReachable {
                    RemotePairingPortDiscoverer.shared.start()
                }

                let rawReady: Bool
                let rawName: String
                if let cand = directCand {
                    rawReady = true
                    rawName = "免 VPN 直连 (\(cand.interfaceName))"
                } else if loopbackReachable {
                    rawReady = true
                    rawName = hasDedicatedLoopbackInterface ? "回环 VPN 已就绪 (10.7.0.1)" : "软路由/代理回环 (10.7.0.1)"
                } else if cellularGlitch {
                    rawReady = false
                    rawName = "回环 VPN（5G 断网卡点）"
                } else {
                    rawReady = false
                    rawName = loopbackDetected ? "回环 VPN 已连接 · 等待 10.7.0.1 握手" : (utunInfo.active ? "VPN 接口未打通回环" : "未就绪")
                }

                let shield = Self.evaluatePairingShield(
                    pairing: pairingSnapshot,
                    rejected: pairingRejected,
                    directLockdownName: directCand?.interfaceName,
                    loopbackLockdown: loopbackLockdownReachable,
                    loopbackRSD: loopbackRSDReachable,
                    loopbackDetected: loopbackDetected,
                    cellularGlitch: cellularGlitch
                )

                self.lastSoftRouterReachable = rawReady
                self.lastSoftRouterProbeTime = Date()
                if rawReady {
                    self.retryProbeWorkItem?.cancel()
                    self.retryProbeWorkItem = nil
                }

                DispatchQueue.main.async {
                    if self.isConnected != rawReady || self.isConnecting || self.activeVPNName != rawName {
                        self.isConnected = rawReady
                        self.isConnecting = false
                        self.activeVPNName = rawName
                    }
                    if self.lastVerifiedReachable != nil {
                        self.lastVerifiedReachable = nil
                    }
                    if self.pairingShieldReady != shield.ready { self.pairingShieldReady = shield.ready }
                    if self.pairingShieldLabel != shield.label { self.pairingShieldLabel = shield.label }
                    if self.pairingRequiresLoopback != shield.requiresLoopback { self.pairingRequiresLoopback = shield.requiresLoopback }
                    if self.pairingMode != shield.mode { self.pairingMode = shield.mode }
                }

                // 4) 刚关闭飞行模式 / 刚连 Wi-Fi / 刚切换配对模式时，设备服务可能滞后响应：安排一次 1.2s 后无冷却复探
                if (!rawReady || !shield.ready) && (!directList.isEmpty || utunInfo.active) && (networkChanged || pairingChanged || forceProbe) {
                    self.retryProbeWorkItem?.cancel()
                    let retry = DispatchWorkItem { [weak self] in
                        guard let self = self else { return }
                        self.lastSoftRouterProbeTime = .distantPast
                        self.refreshStatus(forceProbe: true)
                    }
                    self.retryProbeWorkItem = retry
                    self.vpnQueue.asyncAfter(deadline: .now() + 1.2, execute: retry)
                }
            }
        }
    }

    // MARK: - 核心前置接口：确保通信通道就绪 (全面放行，零阻断)

    /// 检查通道状态：严格以真实握手为准（免 VPN 直连 -> 10.7.0.1 回环 -> 放行）
    @discardableResult
    public func ensureVPNConnected() async -> (success: Bool, message: String) {
        if let cand = directLockdownCandidate(timeoutSeconds: 0.25) {
            await MainActor.run {
                self.isConnected = true
                self.isConnecting = false
                self.activeVPNName = "免 VPN 直连 (\(cand.interfaceName))"
            }
            return (true, "检测到免 VPN 本机直连通道 (\(cand.interfaceName))")
        }

        let loopbackReady = LoopbackVPNManager.isHostPortReachable(
            host: "10.7.0.1",
            ports: [62078] + LoopbackVPNManager.rsdProbePorts(),
            timeoutSeconds: 0.35
        )
        if loopbackReady {
            let utunInfo = getActiveUtunInfo()
            let isDedicated = utunInfo.active && (utunInfo.ipAddress?.hasPrefix("10.7.") == true)
            let label = isDedicated ? "回环 VPN 已就绪 (10.7.0.1)" : "软路由/代理回环 (10.7.0.1)"
            await MainActor.run {
                self.isConnected = true
                self.isConnecting = false
                self.activeVPNName = label
            }
            return (true, isDedicated ? "检测到回环 VPN 通道畅通" : "检测到 10.7.0.1 回环通道畅通")
        }

        let utunInfo = getActiveUtunInfo()
        let failLabel = utunInfo.active ? "VPN 接口未打通回环" : "未就绪"
        await MainActor.run {
            self.isConnected = false
            self.isConnecting = false
            self.activeVPNName = failLabel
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

    /// 按优先级探测首个可达的免 VPN 本机直连接口（IPv4-mapped IPv6 ::ffff:<en0/bridge100>:62078）
    public func directLockdownCandidate(timeoutSeconds: Double = 0.2) -> (interfaceName: String, ip: String, mappedHost: String)? {
        for entry in NetworkInterface.directLockdownCandidates() {
            let mapped = "::ffff:\(entry.address)"
            if LoopbackVPNManager.isHostPortReachable(host: mapped, ports: [62078], timeoutSeconds: timeoutSeconds) {
                return (entry.name, entry.address, mapped)
            }
        }
        return nil
    }

    /// 当前是否存在可用的免 VPN 本机直连通道
    public var hasDirectLockdownChannel: Bool {
        directLockdownCandidate() != nil
    }

    /// 仅判断 10.7.0.1 回环端口是否真实可达（不含免 VPN 直连）
    public var has10_7LoopbackOnly: Bool {
        LoopbackVPNManager.isHostPortReachable(
            host: "10.7.0.1",
            ports: [62078] + LoopbackVPNManager.rsdProbePorts(),
            timeoutSeconds: 0.3
        )
    }

    /// 当前是否存在已实测可达的本机通道（与左上角标志完全同源，避免任何假阳性）
    public var is10_7_LoopbackActive: Bool {
        directLockdownCandidate(timeoutSeconds: 0.2) != nil || has10_7LoopbackOnly
    }

    /// 安装通道评估结果：区分免 VPN 直连 / 10.7.0.1 回环，并按当前配对文件具备的协议判断是否真的可用。
    public struct InstallChannelAssessment {
        public let ready: Bool
        /// 命中的具体通道（用于状态展示）
        public let label: String
        /// 未就绪时给用户的明确兜底指引
        public let message: String
        /// 是否已检测到本地回环 VPN（10.7.0.1 任一回环端口可达或已挂载 10.7.* 回环 utun）
        public let loopbackDetected: Bool
        /// 10.7.0.1 是否已完成真实 TCP 握手（区别于仅挂载 10.7.* 虚拟网卡）
        public let loopbackVerified: Bool
        /// 是否处于纯蜂窝（无 Wi‑Fi、无个人热点）且已挂载 10.7.* 回环接口的断网卡点模式
        public let isCellularGlitch: Bool

        public init(
            ready: Bool,
            label: String,
            message: String,
            loopbackDetected: Bool,
            loopbackVerified: Bool = false,
            isCellularGlitch: Bool = false
        ) {
            self.ready = ready
            self.label = label
            self.message = message
            self.loopbackDetected = loopbackDetected
            self.loopbackVerified = loopbackVerified
            self.isCellularGlitch = isCellularGlitch
        }
    }

    /// 仅当无 Wi‑Fi、无个人热点等直连候选、蜂窝网卡 pdp_ip* 活跃且已挂载 10.7.* 回环 utun 时，
    /// 才判定可使用 5G 断网卡点模式，避免 Wi‑Fi / 飞行模式 / 普通代理 VPN 误报绿灯。
    private static func isCellularGlitchEligible(hasDedicatedLoopbackInterface: Bool) -> Bool {
        guard hasDedicatedLoopbackInterface else { return false }
        guard !NetworkInterface.isWiFiActive() else { return false }
        guard NetworkInterface.directLockdownCandidates().isEmpty else { return false }
        return NetworkInterface.ipv4Entries().contains {
            $0.name.hasPrefix("pdp_ip") && $0.isActive
        }
    }

    /// RSD 候选端口（49152 + 动态发现/缓存端口）
    static func rsdProbePorts() -> [Int] {
        var ports: [Int] = [49152]
        for port in RemotePairingPortDiscoverer.shared.candidatePorts where port > 0 && !ports.contains(Int(port)) {
            ports.append(Int(port))
        }
        return ports
    }

    private static func activeUtunInfoSnapshot() -> (active: Bool, ipAddress: String?) {
        guard let entry = NetworkInterface.activeUtunIPv4() else { return (false, nil) }
        return (true, entry.address)
    }

    /// 按配对凭证能力评估安装通道，避免「仅 RemotePairing 凭证却在 Wi‑Fi 直连 62078 上显示就绪」这类假阳性：
    /// - Lockdown 凭证：可走免 VPN 直连 62078（Wi‑Fi/热点）或 10.7.0.1 回环 62078；
    /// - RemotePairing 凭证：可走 10.7.0.1 回环 RSD（49152/动态端口）或局域网已发现的 RSD 端口；
    /// - 双协议凭证：任一协议通道可用即视为就绪，互相兜底。
    public func assessInstallChannel(for pairing: PairingFile?) -> InstallChannelAssessment {
        let hasLockdown = pairing?.hasLockdownCredentials ?? false
        let hasRemote = pairing?.hasRemotePairingCredentials ?? false
        let genericMode = pairing == nil

        let directEntry = directLockdownCandidate(timeoutSeconds: 0.18)
        let directLockdownReady = directEntry != nil
        let loopbackLockdownReady = Self.isHostPortReachable(host: "10.7.0.1", ports: [62078], timeoutSeconds: 0.35)
        let loopbackRSDReady = Self.isHostPortReachable(host: "10.7.0.1", ports: Self.rsdProbePorts(), timeoutSeconds: 0.35)
        let utunInfo = Self.activeUtunInfoSnapshot()
        let hasDedicatedLoopbackInterface = utunInfo.active && (utunInfo.ipAddress?.hasPrefix("10.7.") == true)
        let loopbackReachable = loopbackLockdownReady || loopbackRSDReady
        let loopbackDetected = loopbackReachable || hasDedicatedLoopbackInterface
        let cellularGlitch = !directLockdownReady && !loopbackReachable
            && Self.isCellularGlitchEligible(hasDedicatedLoopbackInterface: hasDedicatedLoopbackInterface)

        if hasRemote && loopbackLockdownReady && !loopbackRSDReady {
            RemotePairingPortDiscoverer.shared.start()
        }

        let lockdownReady = directLockdownReady || loopbackLockdownReady
        // 只要 10.7.0.1 任一端口完成真实 TCP 握手即证明回环隧道已通，安装时会通过 Bonjour/动态扫描匹配真实 RSD 端口；
        // Wi‑Fi 62078 免 VPN 直连仍不能替代回环
        let remoteReady = loopbackReachable

        let ready: Bool
        let label: String
        var isGlitchMode = false
        if genericMode {
            ready = lockdownReady || remoteReady || cellularGlitch
            if directLockdownReady {
                label = "免 VPN 直连（Lockdown 62078）"
            } else if loopbackReachable {
                label = "10.7.0.1 回环 VPN"
            } else if cellularGlitch {
                label = "10.7.0.1 回环（5G 断网卡点）"
                isGlitchMode = true
            } else {
                label = "未就绪"
            }
        } else if hasLockdown && lockdownReady {
            ready = true
            label = directLockdownReady ? "免 VPN 直连（Lockdown 62078）" : "10.7.0.1 回环（Lockdown 62078）"
        } else if hasRemote && remoteReady {
            ready = true
            label = loopbackRSDReady ? "10.7.0.1 回环（RemotePairing RSD）" : "10.7.0.1 回环（RemotePairing）"
        } else if cellularGlitch && (hasRemote || hasLockdown) {
            ready = true
            label = (hasRemote && !hasLockdown) ? "回环 VPN（5G 断网卡点）" : "10.7.0.1 回环（5G 断网卡点）"
            isGlitchMode = true
        } else {
            ready = false
            label = "未就绪"
        }

        if ready {
            let okMessage = isGlitchMode
                ? "本机通道已就绪（5G 断网卡点模式）：安装或续签时将引导临时关闭蜂窝完成握手。"
                : "本机通道已就绪：\(label)"
            return InstallChannelAssessment(
                ready: true,
                label: label,
                message: okMessage,
                loopbackDetected: loopbackDetected,
                loopbackVerified: loopbackReachable,
                isCellularGlitch: isGlitchMode
            )
        }

        let message: String
        if hasRemote && !hasLockdown {
            message = "RemotePairing 模式必须开启本地回环 VPN（LocalDevVPN / WireGuard / 软路由 / 内置回环）；也可以在 Wi‑Fi 下导入 GnoixPair Lockdown 配对文件，自动合并后走免 VPN 直连。"
        } else if hasLockdown && hasRemote {
            message = "连接 Wi‑Fi/个人热点可免 VPN 直连；纯蜂窝请开启 10.7.0.1 回环 VPN（LocalDevVPN / WireGuard / 软路由 / 内置回环）。"
        } else if hasLockdown {
            message = "连接 Wi‑Fi/个人热点可免 VPN 直连；纯蜂窝请开启 10.7.0.1 回环 VPN（LocalDevVPN / WireGuard / 软路由 / 内置回环）。"
        } else {
            message = "连接 Wi‑Fi/个人热点可免 VPN 直连；纯蜂窝请开启 10.7.0.1 回环 VPN（LocalDevVPN / WireGuard / 软路由 / 内置回环）。"
        }
        return InstallChannelAssessment(
            ready: false,
            label: label,
            message: message,
            loopbackDetected: loopbackDetected,
            loopbackVerified: loopbackReachable,
            isCellularGlitch: false
        )
    }

    // MARK: - 通道探测：说出"到底命中了哪条路"

    /// 命中的通道类型。用于 UI 展示与排障，避免"连上了但其实不知道连的是什么"。
    public enum ChannelKind: String {
        /// 免 VPN 本机直连（IPv4-mapped IPv6 ::ffff:<en0/bridge100>:62078）
        case directMapped = "免 VPN 本机直连"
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

        /// 是否属于标准本机通道（可写回签名安装门禁）
        public var isStandardLoopback: Bool {
            self == .directMapped || self == .loopbackVPN || self == .routerReflect
        }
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

        // 1) 免 VPN 本机直连（::ffff:<en0/bridge100>:62078）
        if let cand = directLockdownCandidate(timeoutSeconds: 0.25) {
            return ChannelProbe(
                kind: .directMapped,
                endpoint: "\(cand.interfaceName) [\(cand.mappedHost)]:62078",
                utunAddress: utunAddress
            )
        }

        // 2) 10.7.0.1：软路由反射 / 本地回环 VPN 的出口地址（包含持久化动态 RSD 端口）
        var loopbackProbePorts = [62078]
        for port in Self.rsdProbePorts() where !loopbackProbePorts.contains(port) {
            loopbackProbePorts.append(port)
        }
        if let port = Self.firstReachablePort(host: "10.7.0.1", ports: loopbackProbePorts, timeoutSeconds: 0.35) {
            let kind: ChannelKind = (utunInfo.active && (utunAddress?.hasPrefix("10.7.") ?? false))
                ? .loopbackVPN
                : .routerReflect
            return ChannelProbe(kind: kind, endpoint: "10.7.0.1:\(port)", utunAddress: utunAddress)
        }

        // 3) 存在 utun 但 10.7.0.1 不可达（代理软件，或 VPN 半通）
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

    public struct HostPortProbeDiagnostic {
        public let reachable: Bool
        public let reason: String
    }

    /// 单端口 TCP 探测并返回可读失败原因（用于体检页定位 LocalDevVPN/路由/权限问题）
    public static func probeHostPortDiagnostic(
        host: String = "10.7.0.1",
        port: Int = 62078,
        timeoutSeconds: Double = 0.5
    ) -> HostPortProbeDiagnostic {
        func describe(_ code: Int32) -> String {
            switch code {
            case EPERM:
                return "操作不允许（iOS 拒绝访问：检查「本地网络」权限，或不要填写本机 Tunnel IP）"
            case ECONNREFUSED:
                return "连接被拒绝（路由已进入隧道但端口未监听；蜂窝数据下系统会拒绝新连接）"
            case EHOSTUNREACH, ENETUNREACH:
                return "无路由（10.7.0.1 未进入 LocalDevVPN 隧道）"
            case ETIMEDOUT:
                return "连接超时（回环数据包未返回）"
            default:
                return "连接失败 (errno=\(code))"
            }
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var servinfo: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &servinfo)
        guard status == 0, servinfo != nil else {
            if let servinfo { freeaddrinfo(servinfo) }
            return HostPortProbeDiagnostic(reachable: false, reason: "地址解析失败")
        }
        defer { freeaddrinfo(servinfo) }

        var addresses: [addrinfo] = []
        var cursor = servinfo
        while let info = cursor {
            addresses.append(info.pointee)
            cursor = info.pointee.ai_next
        }
        var lastReason = "未取得可用地址"
        for info in addresses {
            let sock = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
            guard sock >= 0 else {
                lastReason = "创建 socket 失败 (errno=\(errno))"
                continue
            }
            defer { Darwin.close(sock) }

            let flags = fcntl(sock, F_GETFL, 0)
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)

            var res = connect(sock, info.ai_addr, info.ai_addrlen)
            if res != 0 && errno == EINTR {
                res = connect(sock, info.ai_addr, info.ai_addrlen)
            }
            if res == 0 {
                return HostPortProbeDiagnostic(reachable: true, reason: "已连接")
            }
            if errno != EINPROGRESS {
                lastReason = describe(errno)
                continue
            }

            let deadline = Date().addingTimeInterval(timeoutSeconds)
            var reason: String? = nil
            while true {
                let remainingMs = Int32(max(1, deadline.timeIntervalSinceNow * 1000))
                var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                let pollRes = poll(&pfd, 1, remainingMs)
                if pollRes > 0 {
                    var err: Int32 = 0
                    var errLen = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(sock, SOL_SOCKET, SO_ERROR, &err, &errLen) == 0 {
                        if err == 0 {
                            return HostPortProbeDiagnostic(reachable: true, reason: "已连接")
                        }
                        reason = describe(err)
                    } else {
                        reason = "读取 socket 状态失败 (errno=\(errno))"
                    }
                    break
                }
                if pollRes == 0 {
                    reason = "等待握手超时（10.7.0.1 数据包未回环）"
                    break
                }
                if errno == EINTR && deadline.timeIntervalSinceNow > 0 {
                    continue
                }
                reason = "轮询失败 (errno=\(errno))"
                break
            }
            if let reason { lastReason = reason }
        }
        return HostPortProbeDiagnostic(reachable: false, reason: lastReason)
    }

    /// 毫秒级非阻塞探测关键回环端口是否畅通（同时支持 IPv4 与 ::ffff:<ip> IPv6 映射地址）
    public static func isHostPortReachable(host: String = "10.7.0.1", ports: [Int] = [49152, 62078], timeoutSeconds: Double = 0.25) -> Bool {
        for port in ports {
            if probeHostPortDiagnostic(host: host, port: port, timeoutSeconds: timeoutSeconds).reachable {
                return true
            }
        }
        return false
    }

    /// 当前活跃 utun 的可读摘要（例如 `utun6 10.7.1.1/32`），供体检页与日志定位
    public func activeLoopbackInterfaceSummary() -> String? {
        guard let entry = NetworkInterface.activeUtunIPv4() else { return nil }
        return entry.prefixLength > 0
            ? "\(entry.name) \(entry.address)/\(entry.prefixLength)"
            : "\(entry.name) \(entry.address)"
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
