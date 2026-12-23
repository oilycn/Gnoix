import Foundation

/// Gnoix 自主生成低内存 sing-box 运行时配置（schema 对齐 sing-box v1.13.x）。
///
/// 订阅仅提供单节点 Outbound，所有分流、规则集、DNS 与低内存参数完全由本生成器控制。
public enum SingBoxConfigGenerator {
    public static let geositePlaceholder = "__GNOIX_GEOSITE_CN_PATH__"
    public static let geoipPlaceholder = "__GNOIX_GEOIP_CN_PATH__"
    public static let cacheDBPlaceholder = "__GNOIX_CACHE_DB_PATH__"

    public enum ConfigError: LocalizedError {
        case missingNode
        case unsupportedTransport(String)
        case missingCredential(String)
        case serializationFailed

        public var errorDescription: String? {
            switch self {
            case .missingNode: return "请先选择或导入至少一个代理节点"
            case .unsupportedTransport(let t): return "当前内核版本暂不支持传输方式：\(t)"
            case .missingCredential(let k): return "节点缺少必要参数：\(k)"
            case .serializationFailed: return "生成代理运行时配置失败"
            }
        }
    }

    /// geosite-cn 包含 google-cn 分类，部分 Google 系域名在当前网络直连会重置，必须在国内直连规则前强制走代理。
    private static let proxyFirstDomains: [String] = {
        let bases = [
            "google.com", "googleapis.com", "gstatic.com", "googleusercontent.com",
            "googlevideo.com", "google.cn", "gvt1.com", "gvt2.com", "1e100.net",
            "ggpht.com", "ytimg.com", "youtube.com", "youtu.be",
            "googlesyndication.com", "googleadservices.com", "doubleclick.net",
            "android.com", "chrome.com", "chromium.org", "gmail.com"
        ]
        var list: [String] = []
        for base in bases {
            list.append(base)
            list.append("." + base)
        }
        return list
    }()

    public static func generateConfigJSON(
        node: ProxyNode?,
        settings: ProxySettings,
        rules: [ProxyRule],
        allNodes: [ProxyNode] = [],
        clashAPISecret: String? = nil,
        geositePath: String = geositePlaceholder,
        geoipPath: String = geoipPlaceholder,
        cacheDBPath: String = cacheDBPlaceholder
    ) throws -> String {
        if settings.mode != .direct && settings.mode != .loopback && node == nil {
            throw ConfigError.missingNode
        }

        // 全局模式不需要加载 geosite-cn / geoip-cn 二进制规则集，节省 iOS 50MB 扩展内存。
        let needsRuleSets = (settings.mode == .rule && settings.domesticDirectEnabled)

        let outbounds = try buildOutbounds(node: node, allNodes: allNodes, mode: settings.mode)
        let hasProxyOutbound = outbounds.contains { ($0["tag"] as? String) == "proxy" }
        var config: [String: Any] = [
            "log": [
                "disabled": false,
                "level": settings.debugLogging ? "info" : "warn",
                "timestamp": true
            ],
            "experimental": buildExperimental(settings: settings, cacheDBPath: cacheDBPath, clashAPISecret: clashAPISecret),
            "dns": buildDNS(settings: settings, rules: rules, includeDomesticRuleSet: needsRuleSets),
            "inbounds": [buildTunInbound(settings: settings)],
            "outbounds": outbounds,
            "route": buildRoute(
                settings: settings,
                rules: rules,
                geositePath: geositePath,
                geoipPath: geoipPath,
                includeDomesticRuleSets: needsRuleSets,
                hasProxyOutbound: hasProxyOutbound
            )
        ]

        if !needsRuleSets, var route = config["route"] as? [String: Any] {
            route.removeValue(forKey: "rule_set")
            config["route"] = route
        }

        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        guard let jsonString = String(data: data, encoding: .utf8) else {
            throw ConfigError.serializationFailed
        }
        return jsonString
    }

    /// 将配置中的路径占位符替换为扩展进程真实可写目录。
    public static func resolveRuntimePaths(in configJSON: String, workingDirectory: URL) -> String {
        let geositeURL = workingDirectory.appendingPathComponent("geosite-cn.srs")
        let geoipURL = workingDirectory.appendingPathComponent("geoip-cn.srs")
        let cacheURL = workingDirectory.appendingPathComponent("cache.db")
        return configJSON
            .replacingOccurrences(of: geositePlaceholder, with: geositeURL.path)
            .replacingOccurrences(of: geoipPlaceholder, with: geoipURL.path)
            .replacingOccurrences(of: cacheDBPlaceholder, with: cacheURL.path)
    }

    // MARK: - TUN Inbound

    private static func buildTunInbound(settings: ProxySettings) -> [String: Any] {
        // 使用 10.7.0.2/24 作为 utun 地址，配合 loopback_address=["10.7.0.1"] 让 sing-tun 在 L3 原生反射 10.7.0.1 回环，
        // 同时让 inet4NextAddress (10.7.0.3) 继续承担 TUN 内 DNS 劫持地址，无需额外开关或第二个 VPN 扩展。
        var addresses = ["10.7.0.2/24"]
        var routeExclude = [
            // 精确覆盖 10.0.0.0/8 \ 10.7.0.0/24（保留 10.7.0.1 本地回环进入 TUN）
            "10.0.0.0/14",
            "10.4.0.0/15",
            "10.6.0.0/16",
            "10.7.1.0/24",
            "10.7.2.0/23",
            "10.7.4.0/22",
            "10.7.8.0/21",
            "10.7.16.0/20",
            "10.7.32.0/19",
            "10.7.64.0/18",
            "10.7.128.0/17",
            "10.8.0.0/13",
            "10.16.0.0/12",
            "10.32.0.0/11",
            "10.64.0.0/10",
            "10.128.0.0/9",
            "100.64.0.0/10",
            "127.0.0.0/8",
            "169.254.0.0/16",
            "172.16.0.0/12",
            "192.168.0.0/16"
        ]
        if settings.ipv6Enabled {
            addresses.append("fdfe:dcba:9876::1/126")
            routeExclude.append("fc00::/7")
            routeExclude.append("fe80::/10")
        }

        var tun: [String: Any] = [
            "type": "tun",
            "tag": "tun-in",
            "address": addresses,
            "loopback_address": ["10.7.0.1"],
            "mtu": 4064,
            "stack": "system",
            "auto_route": true,
            "strict_route": false
        ]
        if settings.bypassLANAndPrivate {
            tun["route_exclude_address"] = routeExclude
        } else {
            // 始终排除本机回环网段，防止扩展内部 127.0.0.1 clash_api 通信被 TUN 劫持
            var loopbackExclude = ["127.0.0.0/8"]
            if settings.ipv6Enabled {
                loopbackExclude.append("::1/128")
            }
            tun["route_exclude_address"] = loopbackExclude
        }
        return tun
    }

    // MARK: - Outbounds

    private static func buildExperimental(settings: ProxySettings, cacheDBPath: String, clashAPISecret: String?) -> [String: Any] {
        var experimental: [String: Any] = [
            "cache_file": [
                "enabled": true,
                "path": cacheDBPath,
                "store_fakeip": settings.fakeIPEnabled
            ]
        ]
        // Clash API 仅监听本机回环并带 secret：主 App 用 /proxies/{tag}/delay 逐节点测第二延迟，
        // 不切换 selector、不打扰正在使用的连接
        if let clashAPISecret, !clashAPISecret.isEmpty {
            experimental["clash_api"] = [
                "external_controller": "127.0.0.1:\(ProxySharedConstants.clashAPIPort)",
                "secret": clashAPISecret
            ]
        }
        return experimental
    }

    /// 全部节点作为独立 outbound + selector「proxy」：路由/DNS 仍指向 proxy，
    /// clash_api 可对每个成员 outbound 单独测延迟（QX 第二延迟），无需切换当前节点。
    /// 节点数上限 128 控制 appex 内存；构建失败的非选中节点跳过，选中节点失败仍抛错。
    private static func buildOutbounds(node: ProxyNode?, allNodes: [ProxyNode], mode: ProxyMode) throws -> [[String: Any]] {
        var outbounds: [[String: Any]] = []
        var seen = Set<String>()
        var memberTags: [String] = []
        /// 节点数上限 64 控制 iOS 50MB appex 内存；构建失败的非选中节点跳过，选中节点失败仍抛错。
        var candidates: [ProxyNode] = []
        if let node { candidates.append(node) }
        candidates.append(contentsOf: allNodes.prefix(64))
        for candidate in candidates where seen.insert(candidate.id).inserted {
            let isSelected = candidate.id == node?.id
            do {
                var outbound = try buildProxyOutbound(candidate)
                let tag = ProxySharedConstants.nodeOutboundTag(nodeID: candidate.id)
                outbound["tag"] = tag
                outbounds.append(outbound)
                memberTags.append(tag)
            } catch {
                if isSelected && mode != .direct { throw error }
            }
        }
        if !memberTags.isEmpty {
            let defaultTag = node.map { ProxySharedConstants.nodeOutboundTag(nodeID: $0.id) }
            outbounds.append([
                "type": "selector",
                "tag": "proxy",
                "outbounds": memberTags,
                "default": (defaultTag.flatMap { memberTags.contains($0) ? $0 : nil }) ?? memberTags[0]
            ])
        }
        outbounds.append([
            "type": "direct",
            "tag": "direct"
        ])
        return outbounds
    }

    private static func buildProxyOutbound(_ node: ProxyNode) throws -> [String: Any] {
        let trimmedServer = node.server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedServer.isEmpty, (1...65535).contains(node.port) else {
            throw ConfigError.missingCredential("服务器地址或端口")
        }
        var dict: [String: Any] = [
            "server": trimmedServer,
            "server_port": node.port
        ]

        switch node.protocolType {
        case .vless:
            guard let uuid = node.uuid, !uuid.isEmpty else {
                throw ConfigError.missingCredential("VLESS UUID")
            }
            dict["type"] = "vless"
            dict["uuid"] = uuid
            if let flow = node.flow, !flow.isEmpty {
                dict["flow"] = flow
            }
            if let pe = node.packetEncoding, !pe.isEmpty {
                dict["packet_encoding"] = pe
            }

        case .vmess:
            guard let uuid = node.uuid, !uuid.isEmpty else {
                throw ConfigError.missingCredential("VMess UUID")
            }
            dict["type"] = "vmess"
            dict["uuid"] = uuid
            dict["security"] = (node.method?.isEmpty == false) ? node.method! : "auto"
            if let aid = node.alterID, aid > 0 {
                dict["alter_id"] = aid
            }

        case .trojan:
            guard let password = node.password, !password.isEmpty else {
                throw ConfigError.missingCredential("Trojan 密码")
            }
            dict["type"] = "trojan"
            dict["password"] = password

        case .shadowsocks:
            guard let method = node.method, !method.isEmpty,
                  let password = node.password, !password.isEmpty else {
                throw ConfigError.missingCredential("Shadowsocks 加密方式或密码")
            }
            dict["type"] = "shadowsocks"
            dict["method"] = method
            dict["password"] = password

        case .hysteria2:
            guard let password = node.password, !password.isEmpty else {
                throw ConfigError.missingCredential("Hysteria2 密码")
            }
            dict["type"] = "hysteria2"
            dict["password"] = password
            if let up = node.upMbps, up > 0 { dict["up_mbps"] = up }
            if let down = node.downMbps, down > 0 { dict["down_mbps"] = down }
            if let obfs = node.obfsType, !obfs.isEmpty {
                var obfsDict: [String: Any] = ["type": obfs]
                if let obfsPass = node.obfsPassword, !obfsPass.isEmpty {
                    obfsDict["password"] = obfsPass
                }
                dict["obfs"] = obfsDict
            }

        case .tuic:
            guard let uuid = node.uuid, !uuid.isEmpty else {
                throw ConfigError.missingCredential("TUIC UUID")
            }
            guard let password = node.password, !password.isEmpty else {
                throw ConfigError.missingCredential("TUIC 密码")
            }
            dict["type"] = "tuic"
            dict["uuid"] = uuid
            dict["password"] = password
            if let cc = node.congestionControl, !cc.isEmpty {
                dict["congestion_control"] = cc
            }
            if let udp = node.udpRelayMode, !udp.isEmpty {
                dict["udp_relay_mode"] = udp
            }
            if node.zeroRTTHandshake == true {
                dict["zero_rtt_handshake"] = true
            }

        case .socks:
            dict["type"] = "socks"
            if let u = node.username, !u.isEmpty { dict["username"] = u }
            if let p = node.password, !p.isEmpty { dict["password"] = p }

        case .http:
            dict["type"] = "http"
            if let u = node.username, !u.isEmpty { dict["username"] = u }
            if let p = node.password, !p.isEmpty { dict["password"] = p }
        }

        // TLS / uTLS / Reality（SS/SOCKS 一般不用；Trojan/Hy2/TUIC 强制 TLS，VLESS/VMess 按配置注入）
        let hasRealityKey = (node.tls.realityPublicKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        let tlsSupported = node.protocolType != .shadowsocks && node.protocolType != .socks
        let tlsRequired = node.protocolType == .trojan || node.protocolType == .hysteria2 || node.protocolType == .tuic
        if tlsSupported && (node.tls.enabled || hasRealityKey || tlsRequired) {
            var tlsDict: [String: Any] = [
                "enabled": true
            ]
            if let sni = node.tls.serverName, !sni.isEmpty {
                tlsDict["server_name"] = sni
            } else {
                tlsDict["server_name"] = node.server
            }
            if node.tls.allowInsecure {
                tlsDict["insecure"] = true
            }
            if !node.tls.alpn.isEmpty {
                tlsDict["alpn"] = node.tls.alpn
            }
            let effectiveFingerprint: String? = {
                if let fp = node.tls.fingerprint?.trimmingCharacters(in: .whitespacesAndNewlines), !fp.isEmpty {
                    return fp
                }
                // Reality 必须搭配 uTLS 指纹，缺失时按 sing-box 推荐默认 chrome
                if node.tls.isReality { return "chrome" }
                return nil
            }()
            if let fp = effectiveFingerprint {
                tlsDict["utls"] = [
                    "enabled": true,
                    "fingerprint": fp
                ]
            }
            if let pbk = node.tls.realityPublicKey, !pbk.isEmpty {
                tlsDict["reality"] = [
                    "enabled": true,
                    "public_key": pbk,
                    "short_id": node.tls.realityShortID ?? ""
                ]
            }
            dict["tls"] = tlsDict
        }

        // V2Ray 传输层（tcp 默认省略；兼容不同来源的传输类型别名）
        let rawTransport = node.transport.type.lowercased()
        let t: String
        switch rawTransport {
        case "websocket": t = "ws"
        case "http2": t = "http"
        case "raw", "none", "tcp": t = "tcp"
        default: t = rawTransport
        }
        if !t.isEmpty && t != "tcp" {
            var transportDict: [String: Any] = ["type": t]
            switch t {
            case "ws":
                if let path = node.transport.path, !path.isEmpty {
                    transportDict["path"] = path
                }
                if let host = node.transport.host, !host.isEmpty {
                    transportDict["headers"] = ["Host": host]
                }
            case "grpc":
                if let svc = node.transport.serviceName, !svc.isEmpty {
                    transportDict["service_name"] = svc
                }
            case "http":
                if let host = node.transport.host, !host.isEmpty {
                    transportDict["host"] = [host]
                }
                if let path = node.transport.path, !path.isEmpty {
                    transportDict["path"] = path
                }
            case "httpupgrade":
                if let host = node.transport.host, !host.isEmpty {
                    transportDict["host"] = host
                }
                if let path = node.transport.path, !path.isEmpty {
                    transportDict["path"] = path
                }
            case "quic":
                break
            default:
                throw ConfigError.unsupportedTransport(t)
            }
            dict["transport"] = transportDict
        }

        return dict
    }

    // MARK: - DNS（双通道防污染 + 可选 FakeIP）

    private static func buildDNS(settings: ProxySettings, rules: [ProxyRule], includeDomesticRuleSet: Bool) -> [String: Any] {
        var localServer = parseDNSServer(settings.localDNS, tag: "local-dns", detour: nil)
        let localServerHost = (localServer["server"] as? String) ?? ""
        let localNeedsBootstrap = !localServerHost.isEmpty && !isIPAddress(localServerHost) && (localServer["type"] as? String) != "local"
        if localNeedsBootstrap {
            localServer["domain_resolver"] = "bootstrap-dns"
        }

        var servers: [[String: Any]] = [localServer]
        if localNeedsBootstrap {
            servers.append([
                "type": "local",
                "tag": "bootstrap-dns"
            ])
        }
        if settings.mode != .direct {
            var remoteServer = parseDNSServer(settings.remoteDNS, tag: "remote-dns", detour: "proxy")
            remoteServer["domain_resolver"] = "local-dns"
            servers.append(remoteServer)
        }
        if settings.fakeIPEnabled && settings.mode != .direct {
            var fakeip: [String: Any] = [
                "type": "fakeip",
                "tag": "fakeip-dns",
                "inet4_range": "198.18.0.0/15"
            ]
            if settings.ipv6Enabled {
                fakeip["inet6_range"] = "fc00::/18"
            }
            servers.append(fakeip)
        }

        var dnsRules: [[String: Any]] = [
            ["domain_suffix": [".local", ".lan"], "server": "local-dns"]
        ]
        // 自定义直连域名同步走本地 DNS，避免被 FakeIP 分配 198.18.x.x 假地址。
        for rule in rules where rule.isEnabled && rule.action == .direct {
            let trimmedVal = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedVal.isEmpty else { continue }
            switch rule.matchType {
            case .domainExact, .domainSuffix, .domainKeyword:
                dnsRules.append([rule.matchType.rawValue: [trimmedVal], "server": "local-dns"])
            case .ipCIDR:
                break
            }
        }
        if settings.mode == .rule && settings.domesticDirectEnabled && includeDomesticRuleSet {
            dnsRules.append([
                "domain_suffix": proxyFirstDomains,
                "server": settings.fakeIPEnabled ? "fakeip-dns" : "remote-dns"
            ])
            dnsRules.append(["rule_set": ["geosite-cn"], "server": "local-dns"])
        }
        if settings.fakeIPEnabled && settings.mode != .direct {
            dnsRules.append([
                "query_type": ["A", "AAAA"],
                "server": "fakeip-dns"
            ])
        }

        let finalDNS: String = {
            if settings.mode == .direct { return "local-dns" }
            return "remote-dns"
        }()

        return [
            "servers": servers,
            "rules": dnsRules,
            "final": finalDNS,
            "strategy": settings.ipv6Enabled ? "prefer_ipv4" : "ipv4_only",
            "independent_cache": true
        ]
    }

    private static func parseDNSServer(_ raw: String, tag: String, detour: String?) -> [String: Any] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var dict: [String: Any] = ["tag": tag]
        if let detour {
            dict["detour"] = detour
        }

        if trimmed == "local" {
            dict["type"] = "local"
            return dict
        }

        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty {
            switch scheme {
            case "https":
                dict["type"] = "https"
                dict["server"] = host
                if let port = url.port, port != 443 { dict["server_port"] = port }
                if !url.path.isEmpty && url.path != "/dns-query" { dict["path"] = url.path }
                return dict
            case "tls":
                dict["type"] = "tls"
                dict["server"] = host
                if let port = url.port, port != 853 { dict["server_port"] = port }
                return dict
            case "udp":
                dict["type"] = "udp"
                dict["server"] = host
                if let port = url.port, port != 53 { dict["server_port"] = port }
                return dict
            default:
                break
            }
        }

        dict["type"] = "udp"
        dict["server"] = trimmed.isEmpty ? "223.5.5.5" : trimmed
        return dict
    }

    private static func isIPAddress(_ host: String) -> Bool {
        var addr4 = in_addr()
        var addr6 = in6_addr()
        return host.withCString { cstr in
            inet_pton(AF_INET, cstr, &addr4) == 1 || inet_pton(AF_INET6, cstr, &addr6) == 1
        }
    }

    // MARK: - Route（规则 / 全局 / 直连）

    private static func buildRoute(
        settings: ProxySettings,
        rules: [ProxyRule],
        geositePath: String,
        geoipPath: String,
        includeDomesticRuleSets: Bool,
        hasProxyOutbound: Bool
    ) -> [String: Any] {
        var routeRules: [[String: Any]] = [
            ["action": "sniff"],
            ["protocol": "dns", "action": "hijack-dns"]
        ]

        if settings.bypassLANAndPrivate {
            routeRules.append([
                "ip_is_private": true,
                "outbound": "direct"
            ])
            routeRules.append([
                "ip_cidr": ["10.7.0.1/32"],
                "outbound": "direct"
            ])
        }

        // 用户自定义规则（按用户顺序优先执行）
        for rule in rules where rule.isEnabled {
            let trimmedVal = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedVal.isEmpty else { continue }
            let ruleValue: String
            if rule.matchType == .ipCIDR {
                guard let normalized = normalizeIPCIDR(trimmedVal) else { continue }
                ruleValue = normalized
            } else {
                ruleValue = trimmedVal
            }
            var r: [String: Any] = [rule.matchType.rawValue: [ruleValue]]
            switch rule.action {
            case .direct:
                r["outbound"] = "direct"
            case .proxy:
                r["outbound"] = hasProxyOutbound ? "proxy" : "direct"
            case .reject:
                r["action"] = "reject"
            }
            routeRules.append(r)
        }

        if settings.mode == .rule && settings.domesticDirectEnabled {
            if hasProxyOutbound {
                routeRules.append([
                    "domain_suffix": proxyFirstDomains,
                    "outbound": "proxy"
                ])
            }
            routeRules.append([
                "rule_set": ["geosite-cn", "geoip-cn"],
                "outbound": "direct"
            ])
        }

        var ruleSets: [[String: Any]] = []
        if includeDomesticRuleSets {
            ruleSets = [
                [
                    "tag": "geosite-cn",
                    "type": "local",
                    "format": "binary",
                    "path": geositePath
                ],
                [
                    "tag": "geoip-cn",
                    "type": "local",
                    "format": "binary",
                    "path": geoipPath
                ]
            ]
        }

        let finalOutbound = (settings.mode == .direct) ? "direct" : "proxy"
        var route: [String: Any] = [
            "rules": routeRules,
            "final": finalOutbound,
            "auto_detect_interface": true,
            "default_domain_resolver": "local-dns"
        ]
        if !ruleSets.isEmpty {
            route["rule_set"] = ruleSets
        }
        return route
    }

    /// 归一化用户输入的 IP / CIDR：裸 IPv4 补 `/32`，裸 IPv6 补 `/128`，非法格式返回 nil。
    private static func normalizeIPCIDR(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("/") {
            let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let prefix = Int(parts[1]) else { return nil }
            let ipStr = String(parts[0])
            var addr4 = in_addr()
            var addr6 = in6_addr()
            if ipStr.withCString({ inet_pton(AF_INET, $0, &addr4) == 1 }) {
                return (0...32).contains(prefix) ? "\(ipStr)/\(prefix)" : nil
            }
            if ipStr.withCString({ inet_pton(AF_INET6, $0, &addr6) == 1 }) {
                return (0...128).contains(prefix) ? "\(ipStr)/\(prefix)" : nil
            }
            return nil
        }
        var addr4 = in_addr()
        var addr6 = in6_addr()
        if trimmed.withCString({ inet_pton(AF_INET, $0, &addr4) == 1 }) {
            return "\(trimmed)/32"
        }
        if trimmed.withCString({ inet_pton(AF_INET6, $0, &addr6) == 1 }) {
            return "\(trimmed)/128"
        }
        return nil
    }
}
