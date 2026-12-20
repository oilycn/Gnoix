import Foundation

// MARK: - 代理运行模式

public enum ProxyMode: String, Codable, CaseIterable, Identifiable {
    case rule = "rule"
    case global = "global"
    case direct = "direct"
    case loopback = "loopback"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .rule: return "规则"
        case .global: return "全局"
        case .direct: return "直连"
        case .loopback: return "仅回环"
        }
    }

    public var subtitle: String {
        switch self {
        case .rule: return "国内域名/IP 及局域网直连（含 10.7.0.1 本地回环），其余流量走代理"
        case .global: return "除私有网段外全部流量走代理（含 10.7.0.1 本地回环）"
        case .direct: return "全部流量直连（含 10.7.0.1 本地回环），仅保留自定义规则"
        case .loopback: return "仅开启 10.7.0.1 本地回环（自签/多开/JIT），不接管外部网络流量"
        }
    }
}

// MARK: - 节点协议与传输模型

public enum ProxyProtocol: String, Codable, CaseIterable, Identifiable {
    case vless
    case vmess
    case trojan
    case shadowsocks
    case hysteria2
    case tuic
    case socks
    case http

    public var id: String { rawValue }

    public var badgeTitle: String {
        switch self {
        case .vless: return "VLESS"
        case .vmess: return "VMess"
        case .trojan: return "Trojan"
        case .shadowsocks: return "SS"
        case .hysteria2: return "Hysteria2"
        case .tuic: return "TUIC"
        case .socks: return "SOCKS"
        case .http: return "HTTP"
        }
    }
}

public struct ProxyTLSConfig: Codable, Equatable {
    public var enabled: Bool
    public var serverName: String?
    public var allowInsecure: Bool
    public var alpn: [String]
    public var fingerprint: String?       // uTLS fingerprint (chrome, firefox, safari, ios, random...)
    public var realityPublicKey: String?  // 3x-ui Reality pbk
    public var realityShortID: String?    // 3x-ui Reality sid

    public init(
        enabled: Bool = false,
        serverName: String? = nil,
        allowInsecure: Bool = false,
        alpn: [String] = [],
        fingerprint: String? = nil,
        realityPublicKey: String? = nil,
        realityShortID: String? = nil
    ) {
        self.enabled = enabled
        self.serverName = serverName
        self.allowInsecure = allowInsecure
        self.alpn = alpn
        self.fingerprint = fingerprint
        self.realityPublicKey = realityPublicKey
        self.realityShortID = realityShortID
    }

    public var isReality: Bool {
        guard let pbk = realityPublicKey, !pbk.isEmpty else { return false }
        return enabled
    }
}

public struct ProxyTransportConfig: Codable, Equatable {
    public var type: String               // tcp / ws / grpc / http / httpupgrade
    public var host: String?
    public var path: String?
    public var serviceName: String?       // gRPC

    public init(type: String = "tcp", host: String? = nil, path: String? = nil, serviceName: String? = nil) {
        self.type = type
        self.host = host
        self.path = path
        self.serviceName = serviceName
    }
}

public struct ProxyNode: Identifiable, Codable, Equatable {
    public var id: String
    public var name: String
    public var protocolType: ProxyProtocol
    public var server: String
    public var port: Int
    public var subscriptionID: String?

    // 鉴权凭据
    public var uuid: String?
    public var password: String?
    public var username: String?
    public var method: String?            // Shadowsocks method / VMess security
    public var alterID: Int?              // VMess alterId
    public var flow: String?              // VLESS xtls-rprx-vision
    public var packetEncoding: String?

    // Hysteria2 / TUIC 参数
    public var obfsType: String?
    public var obfsPassword: String?
    public var upMbps: Int?
    public var downMbps: Int?
    public var congestionControl: String?
    public var udpRelayMode: String?
    public var zeroRTTHandshake: Bool?

    public var tls: ProxyTLSConfig
    public var transport: ProxyTransportConfig

    // 运行时测速（可选）
    public var lastLatencyMs: Int?
    /// 上次测速是否超时/失败（与未测速区分，UI 显示「超时」而非空白）
    public var lastLatencyFailed: Bool?
    /// 第二延迟（QX 式）：经节点请求测试网址的总时间，VPN 未连接时测不出为 nil
    public var lastURLTestLatencyMs: Int?
    public var lastURLTestFailed: Bool?
    public var lastTestedAt: Date?

    public init(
        id: String = UUID().uuidString,
        name: String,
        protocolType: ProxyProtocol,
        server: String,
        port: Int,
        subscriptionID: String? = nil,
        uuid: String? = nil,
        password: String? = nil,
        username: String? = nil,
        method: String? = nil,
        alterID: Int? = nil,
        flow: String? = nil,
        packetEncoding: String? = nil,
        obfsType: String? = nil,
        obfsPassword: String? = nil,
        upMbps: Int? = nil,
        downMbps: Int? = nil,
        congestionControl: String? = nil,
        udpRelayMode: String? = nil,
        zeroRTTHandshake: Bool? = nil,
        tls: ProxyTLSConfig = ProxyTLSConfig(),
        transport: ProxyTransportConfig = ProxyTransportConfig(),
        lastLatencyMs: Int? = nil,
        lastLatencyFailed: Bool? = nil,
        lastURLTestLatencyMs: Int? = nil,
        lastURLTestFailed: Bool? = nil,
        lastTestedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.protocolType = protocolType
        self.server = server
        self.port = port
        self.subscriptionID = subscriptionID
        self.uuid = uuid
        self.password = password
        self.username = username
        self.method = method
        self.alterID = alterID
        self.flow = flow
        self.packetEncoding = packetEncoding
        self.obfsType = obfsType
        self.obfsPassword = obfsPassword
        self.upMbps = upMbps
        self.downMbps = downMbps
        self.congestionControl = congestionControl
        self.udpRelayMode = udpRelayMode
        self.zeroRTTHandshake = zeroRTTHandshake
        self.tls = tls
        self.transport = transport
        self.lastLatencyMs = lastLatencyMs
        self.lastLatencyFailed = lastLatencyFailed
        self.lastURLTestLatencyMs = lastURLTestLatencyMs
        self.lastURLTestFailed = lastURLTestFailed
        self.lastTestedAt = lastTestedAt
    }

    /// 协议标签只显示标准协议名（VLESS/VMess/Trojan 等），不带面板/来源/传输后缀
    public var protocolSummaryTag: String {
        protocolType.badgeTitle
    }

    public var redactedEndpointSummary: String {
        "\(server):\(port)"
    }
}

// MARK: - 订阅模型

public struct ProxySubscription: Identifiable, Codable, Equatable {
    public var id: String
    public var name: String
    public var urlString: String
    public var lastUpdatedAt: Date?
    public var nodeCount: Int
    public var usedBytes: Int64?
    public var totalBytes: Int64?
    public var expireTimestamp: TimeInterval?
    public var lastError: String?

    public init(
        id: String = UUID().uuidString,
        name: String,
        urlString: String,
        lastUpdatedAt: Date? = nil,
        nodeCount: Int = 0,
        usedBytes: Int64? = nil,
        totalBytes: Int64? = nil,
        expireTimestamp: TimeInterval? = nil,
        lastError: String? = nil
    ) {
        self.id = id
        self.name = name
        self.urlString = urlString
        self.lastUpdatedAt = lastUpdatedAt
        self.nodeCount = nodeCount
        self.usedBytes = usedBytes
        self.totalBytes = totalBytes
        self.expireTimestamp = expireTimestamp
        self.lastError = lastError
    }
}

// MARK: - 自定义分流规则

public enum ProxyRuleMatchType: String, Codable, CaseIterable, Identifiable {
    case domainSuffix = "domain_suffix"
    case domainExact = "domain"
    case domainKeyword = "domain_keyword"
    case ipCIDR = "ip_cidr"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .domainSuffix: return "域名后缀"
        case .domainExact: return "完整域名"
        case .domainKeyword: return "域名关键词"
        case .ipCIDR: return "IP / 网段"
        }
    }

    public var placeholder: String {
        switch self {
        case .domainSuffix: return "如 example.com"
        case .domainExact: return "如 api.example.com"
        case .domainKeyword: return "如 google"
        case .ipCIDR: return "如 1.1.1.1 或 10.0.0.0/8"
        }
    }
}

public enum ProxyRuleAction: String, Codable, CaseIterable, Identifiable {
    case direct = "direct"
    case proxy = "proxy"
    case reject = "reject"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .direct: return "直连"
        case .proxy: return "代理"
        case .reject: return "拦截"
        }
    }
}

public struct ProxyRule: Identifiable, Codable, Equatable {
    public var id: String
    public var matchType: ProxyRuleMatchType
    public var value: String
    public var action: ProxyRuleAction
    public var isEnabled: Bool
    public var note: String?

    public init(
        id: String = UUID().uuidString,
        matchType: ProxyRuleMatchType,
        value: String,
        action: ProxyRuleAction,
        isEnabled: Bool = true,
        note: String? = nil
    ) {
        self.id = id
        self.matchType = matchType
        self.value = value
        self.action = action
        self.isEnabled = isEnabled
        self.note = note
    }
}

// MARK: - 代理通用偏好设置

public struct ProxySettings: Codable, Equatable {
    public var mode: ProxyMode
    public var selectedNodeID: String?
    public var fakeIPEnabled: Bool
    public var ipv6Enabled: Bool
    public var bypassLANAndPrivate: Bool
    public var domesticDirectEnabled: Bool
    public var localDNS: String
    public var remoteDNS: String
    public var clearConfigOnDisconnect: Bool
    public var debugLogging: Bool

    public init(
        mode: ProxyMode = .rule,
        selectedNodeID: String? = nil,
        fakeIPEnabled: Bool = true,
        ipv6Enabled: Bool = false,
        bypassLANAndPrivate: Bool = true,
        domesticDirectEnabled: Bool = true,
        localDNS: String = "https://223.5.5.5/dns-query",
        remoteDNS: String = "https://1.1.1.1/dns-query",
        clearConfigOnDisconnect: Bool = true,
        debugLogging: Bool = false
    ) {
        self.mode = mode
        self.selectedNodeID = selectedNodeID
        self.fakeIPEnabled = fakeIPEnabled
        self.ipv6Enabled = ipv6Enabled
        self.bypassLANAndPrivate = bypassLANAndPrivate
        self.domesticDirectEnabled = domesticDirectEnabled
        self.localDNS = localDNS
        self.remoteDNS = remoteDNS
        self.clearConfigOnDisconnect = clearConfigOnDisconnect
        self.debugLogging = debugLogging
    }
}
