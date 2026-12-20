import Foundation

/// 宿主与 `GnoixProxyTunnel.appex` 共用的常量、动态 App Group 探测与 IPC 协议模型。
public enum ProxySharedConstants {
    public static let extensionBundleSuffix = ".proxy"
    public static let extensionBundleName = "GnoixProxyTunnel.appex"
    public static let vpnDisplayName = "Gnoix VPN"
    public static let providerRole = "proxy"

    public static let activeConfigFileName = "active_config.json"
    public static let logFileName = "proxy_tunnel.log"
    public static let statusSnapshotFileName = "proxy_status.json"
    public static let maxLogBytes: Int = 512 * 1024

    /// sing-box Clash API 本机监听端口（仅 127.0.0.1 + secret，供主 App 逐 outbound 测第二延迟）
    public static let clashAPIPort = 19090
    /// 节点 outbound tag：clash_api delay 接口按 tag 寻址
    public static func nodeOutboundTag(nodeID: String) -> String { "node-" + nodeID }

    public static let providerConfigJSONKey = "configJSON"
    public static let providerConfigModeKey = "proxyMode"
    public static let providerConfigNodeNameKey = "nodeName"
    public static let providerConfigAppGroupKey = "appGroupID"

    /// 当前宿主（或扩展所属宿主）的 Bundle ID 候选，用于推导与回传扩展标识。
    public static func defaultExtensionBundleIdentifier(mainBundleIdentifier: String? = Bundle.main.bundleIdentifier) -> String {
        let hostID = mainBundleIdentifier ?? "cn.oily.gnoix"
        return hostID + extensionBundleSuffix
    }

    /// 解析嵌入式 `.mobileprovision` 中的 Entitlements 字典（无需外部依赖，兼容主 App 与 Extension）。
    public static func readProvisionEntitlements(at url: URL) -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let xmlStart = "<?xml".data(using: .utf8),
              let plistEnd = "</plist>".data(using: .utf8),
              let startRange = data.range(of: xmlStart),
              let endRange = data.range(of: plistEnd, options: .backwards, in: startRange.lowerBound..<data.count) else {
            return nil
        }
        let plistData = data.subdata(in: startRange.lowerBound..<endRange.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else {
            return nil
        }
        return entitlements
    }

    /// 提取 Entitlements 中声明的 `com.apple.security.application-groups`。
    public static func extractAppGroups(from entitlements: [String: Any]?) -> [String] {
        guard let groups = entitlements?["com.apple.security.application-groups"] as? [String] else {
            return []
        }
        return groups.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// 检查 Entitlements 是否包含 `packet-tunnel-provider` 网络扩展权限。
    public static func entitlementsHavePacketTunnel(_ entitlements: [String: Any]?) -> Bool {
        guard let entitlements else { return false }
        if let providers = entitlements["com.apple.developer.networking.networkextension"] as? [String] {
            if providers.contains(where: {
                let lower = $0.lowercased()
                return lower == "packet-tunnel-provider" || lower == "packet-tunnel-provider-systemextension"
            }) {
                return true
            }
        }
        if let vpnBool = entitlements["com.apple.developer.networking.vpn"] as? Bool, vpnBool {
            return true
        }
        if let vpnNum = entitlements["com.apple.developer.networking.vpn"] as? NSNumber, vpnNum.boolValue {
            return true
        }
        return false
    }

    /// 探测当前进程可真实读写的共享 App Group（要求在候选列表中首个能拿到真实目录的 Group ID）。
    /// 当运行在单描述文件无 App Group 证书模式下时，返回 nil，由宿主与扩展自动切换为 `providerConfiguration` + IPC + 扩展私有目录模式。
    public static func resolveAccessibleAppGroup(candidates: [String]) -> (groupID: String, containerURL: URL)? {
        let fm = FileManager.default
        for groupID in candidates where !groupID.isEmpty {
            if let url = fm.containerURL(forSecurityApplicationGroupIdentifier: groupID) {
                return (groupID, url)
            }
        }
        return nil
    }

    /// 解析扩展（或宿主）本地私有工作目录，保证任何签名形态下均有可写沙盒根目录。
    public static func localPrivateWorkingDirectory(appGroupID: String? = nil) -> URL {
        let fm = FileManager.default
        if let groupID = appGroupID, !groupID.isEmpty,
           let container = fm.containerURL(forSecurityApplicationGroupIdentifier: groupID) {
            let dir = container.appendingPathComponent("GnoixProxy", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("GnoixProxy", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 对持久化敏感文件施加加密保护并排除 iCloud 备份。
    public static func applySensitiveFileProtection(at url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(values)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
    }
}

// MARK: - 主 App ↔ PacketTunnelProvider IPC 协议

public struct ProxyIPCRequest: Codable {
    public enum Action: String, Codable {
        case status
        case logs
        case clearLogs
        case reload
        /// 节点原子切换：通过扩展进程内 clash_api PUT /proxies/proxy 直接切换 selector，
        /// 无需重启 sing-box / TUN，毫秒级生效；失败时回退为 reload
        case selectNode
        /// 第二延迟代测：主 App 直连 appex 的 127.0.0.1 clash_api 真机不通，
        /// 改经 IPC 让 appex 在进程内调 clash_api 逐节点测，结果随响应返回
        case urlTest
    }

    public let action: Action
    public let configJSON: String?
    public let nodeName: String?
    public let modeRaw: String?
    /// selectNode：目标节点 id（appex 按 node-<id> tag 切换 selector）
    public let selectNodeID: String?
    /// urlTest：目标节点 id（appex 按 node-<id> tag 寻址 outbound）
    public let urlTestNodeID: String?
    /// urlTest / selectNode：clash_api secret（与运行配置一致）
    public let clashSecret: String?

    public init(action: Action, configJSON: String? = nil, nodeName: String? = nil, modeRaw: String? = nil, selectNodeID: String? = nil, urlTestNodeID: String? = nil, clashSecret: String? = nil) {
        self.action = action
        self.configJSON = configJSON
        self.nodeName = nodeName
        self.modeRaw = modeRaw
        self.selectNodeID = selectNodeID
        self.urlTestNodeID = urlTestNodeID
        self.clashSecret = clashSecret
    }
}

public struct ProxyIPCStatusSnapshot: Codable, Equatable {
    public let isRunning: Bool
    public let startedAt: Date?
    public let activeNodeName: String
    public let modeRaw: String
    public let memoryMB: Double
    public let lastError: String?
    public let usingAppGroup: Bool

    public init(
        isRunning: Bool,
        startedAt: Date?,
        activeNodeName: String,
        modeRaw: String,
        memoryMB: Double,
        lastError: String?,
        usingAppGroup: Bool
    ) {
        self.isRunning = isRunning
        self.startedAt = startedAt
        self.activeNodeName = activeNodeName
        self.modeRaw = modeRaw
        self.memoryMB = memoryMB
        self.lastError = lastError
        self.usingAppGroup = usingAppGroup
    }
}

public struct ProxyIPCResponse: Codable {
    public let ok: Bool
    public let snapshot: ProxyIPCStatusSnapshot?
    public let logs: [String]?
    public let message: String?
    /// urlTest 结果：success 时为经节点请求测试网址的总毫秒
    public let urlTestDelayMs: Int?
    /// urlTest 结果类别：success / timeout / unavailable（节点未进运行配置或内核未运行）
    public let urlTestOutcome: String?

    public init(ok: Bool, snapshot: ProxyIPCStatusSnapshot? = nil, logs: [String]? = nil, message: String? = nil, urlTestDelayMs: Int? = nil, urlTestOutcome: String? = nil) {
        self.ok = ok
        self.snapshot = snapshot
        self.logs = logs
        self.message = message
        self.urlTestDelayMs = urlTestDelayMs
        self.urlTestOutcome = urlTestOutcome
    }
}
