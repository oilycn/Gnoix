import Foundation

/// 解析单节点分享链接（重点支持 3x-ui 导出的 VLESS / Reality / VMess / Trojan / SS / Hy2 / TUIC）。
public enum ShareLinkParser {
    public enum ParseError: LocalizedError {
        case invalidFormat
        case unsupportedScheme(String)
        case missingHostOrPort
        case missingCredential(String)

        public var errorDescription: String? {
            switch self {
            case .invalidFormat: return "无效的节点链接格式"
            case .unsupportedScheme(let s): return "不支持的协议：\(s)"
            case .missingHostOrPort: return "节点缺少服务器地址或端口"
            case .missingCredential(let msg): return "节点缺少必要凭据：\(msg)"
            }
        }
    }

    public static func parse(_ rawLine: String, subscriptionID: String? = nil) throws -> ProxyNode {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, let schemeRange = line.range(of: "://") else {
            throw ParseError.invalidFormat
        }
        let scheme = line[..<schemeRange.lowerBound].lowercased()

        switch scheme {
        case "vless":
            return try parseVLESS(line, subscriptionID: subscriptionID)
        case "vmess":
            return try parseVMess(line, subscriptionID: subscriptionID)
        case "trojan":
            return try parseTrojan(line, subscriptionID: subscriptionID)
        case "ss":
            return try parseShadowsocks(line, subscriptionID: subscriptionID)
        case "hysteria2", "hy2":
            return try parseHysteria2(line, subscriptionID: subscriptionID)
        case "tuic":
            return try parseTUIC(line, subscriptionID: subscriptionID)
        case "socks", "socks5":
            return try parseBasicProxy(line, proto: .socks, subscriptionID: subscriptionID)
        case "http", "https":
            return try parseBasicProxy(line, proto: .http, subscriptionID: subscriptionID)
        default:
            throw ParseError.unsupportedScheme(scheme)
        }
    }

    // MARK: - VLESS（含 3x-ui Reality / TLS / Vision / WS / gRPC / HTTPUpgrade / xHTTP）

    private static func parseVLESS(_ raw: String, subscriptionID: String?) throws -> ProxyNode {
        // VLESS 存在两种常见分享格式：
        // 1) 标准 URI：vless://uuid@host:port?security=tls&type=ws&sni=...&path=...
        // 2) 小火箭 / 部分机场的旧式导出：vless://<base64(uuid@host:port)>?remarks=...&obfs=websocket&obfsParam={"Host":"..."}&tls=1&peer=...&fingerprint=...
        //    其中解码后的 authority 可能是 ":uuid@host:port" 或 "uuid@host:port"。
        let body = String(raw.dropFirst("vless://".count))
        let hashParts = body.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let beforeHash = String(hashParts[0])
        let fragmentRaw = hashParts.count > 1 ? String(hashParts[1]) : nil
        let queryParts = beforeHash.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let authorityRaw = String(queryParts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
        let queryRaw = queryParts.count > 1 ? String(queryParts[1]) : ""
        let query = parseQueryDictionary(queryRaw)

        let parsed = parseVLESSAuthority(authorityRaw)
        guard !parsed.host.isEmpty, parsed.port > 0 else {
            throw ParseError.missingHostOrPort
        }
        let host = parsed.host
        let port = parsed.port
        let uuid = !parsed.uuid.isEmpty ? parsed.uuid : (nonEmpty(query["uuid"]) ?? "")
        guard !uuid.isEmpty else {
            throw ParseError.missingCredential("VLESS UUID")
        }

        let security = (nonEmpty(query["security"]) ?? "").lowercased()
        let legacyTLS = isTruthy(query["tls"])
        let pbk = nonEmpty(query["pbk"])
        let isReality = security == "reality" || (security.isEmpty && pbk != nil)
        let tlsEnabled = legacyTLS || security == "tls" || security == "reality" || security == "xtls" || isReality

        let rawTransport = nonEmpty(query["type"]) ?? nonEmpty(query["net"]) ?? nonEmpty(query["obfs"]) ?? "tcp"
        var transportType = normalizeTransportType(rawTransport.lowercased())
        if transportType == "none" || transportType.isEmpty {
            transportType = "tcp"
        }

        let obfsParamRaw = nonEmpty(query["obfsparam"]) ?? nonEmpty(query["host"])
        let obfsComponents = parseObfsParam(obfsParamRaw)
        let transportHost = nonEmpty(obfsComponents.host) ?? nonEmpty(query["host"])
        let transportPath = nonEmpty(query["path"])
            ?? nonEmpty(obfsComponents.path)
            ?? ((transportType == "ws" || transportType == "httpupgrade") ? "/" : nil)
        let serviceName = nonEmpty(query["servicename"]) ?? nonEmpty(query["service"])
        let transport = ProxyTransportConfig(
            type: transportType,
            host: transportHost,
            path: transportPath,
            serviceName: serviceName
        )

        let alpn = parseCommaSeparated(query["alpn"])
        let fingerprint = nonEmpty(query["fingerprint"]) ?? nonEmpty(query["fp"]) ?? (isReality ? "chrome" : nil)
        let allowInsecure = isTruthy(query["allowinsecure"])
            || isTruthy(query["allow_insecure"])
            || isTruthy(query["insecure"])
            || isTruthy(query["skip-cert-verify"])
        let serverName = nonEmpty(query["peer"])
            ?? nonEmpty(query["sni"])
            ?? nonEmpty(query["servername"])
            ?? transportHost
            ?? host

        var tls = ProxyTLSConfig()
        if tlsEnabled {
            tls.enabled = true
            tls.serverName = serverName
            tls.allowInsecure = allowInsecure
            tls.alpn = alpn
            tls.fingerprint = fingerprint
        }
        if isReality {
            guard let pbk, !pbk.isEmpty else {
                throw ParseError.missingCredential("Reality 公钥 (pbk)")
            }
            tls.enabled = true
            tls.realityPublicKey = pbk
            tls.realityShortID = nonEmpty(query["sid"]) ?? ""
            if tls.fingerprint?.isEmpty != false {
                tls.fingerprint = "chrome"
            }
        }

        let name = decodedFragment(fragmentRaw)
            ?? nonEmpty(query["remarks"])
            ?? nonEmpty(query["remark"])
            ?? "\(host):\(port)"

        return ProxyNode(
            name: name,
            protocolType: .vless,
            server: host,
            port: port,
            subscriptionID: subscriptionID,
            uuid: uuid,
            flow: nonEmpty(query["flow"]),
            packetEncoding: nonEmpty(query["packetencoding"]) ?? "xudp",
            tls: tls,
            transport: transport
        )
    }

    // MARK: - VMess（V2RayN Base64 JSON 及标准 URI 兼容）

    private static func parseVMess(_ raw: String, subscriptionID: String?) throws -> ProxyNode {
        let body = String(raw.dropFirst("vmess://".count))
        let payloadNoFragment = body.components(separatedBy: "#").first ?? body
        if let jsonData = decodeBase64Flexible(payloadNoFragment),
           let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
            let host = stringValue(obj["add"]) ?? ""
            let port = intValue(obj["port"]) ?? 0
            let uuid = stringValue(obj["id"]) ?? ""
            guard !host.isEmpty, port > 0 else { throw ParseError.missingHostOrPort }
            guard !uuid.isEmpty else { throw ParseError.missingCredential("VMess UUID") }

            let name = nonEmpty(stringValue(obj["ps"])) ?? "\(host):\(port)"
            let net = normalizeTransportType((stringValue(obj["net"]) ?? "tcp").lowercased())
            let tlsFlag = (stringValue(obj["tls"]) ?? "").lowercased()
            let isTLS = (tlsFlag == "tls" || tlsFlag == "1" || tlsFlag == "true")

            let tls = ProxyTLSConfig(
                enabled: isTLS,
                serverName: isTLS ? (nonEmpty(stringValue(obj["sni"])) ?? nonEmpty(stringValue(obj["host"])) ?? host) : nil,
                allowInsecure: isTruthy(stringValue(obj["allowInsecure"])) || isTruthy(stringValue(obj["skip-cert-verify"])),
                alpn: nonEmpty(stringValue(obj["alpn"]))?.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) } ?? [],
                fingerprint: nonEmpty(stringValue(obj["fp"]))
            )
            let pathVal = nonEmpty(stringValue(obj["path"]))
            let transport = ProxyTransportConfig(
                type: net,
                host: nonEmpty(stringValue(obj["host"])),
                path: pathVal,
                serviceName: net == "grpc" ? pathVal : nil
            )

            return ProxyNode(
                name: name,
                protocolType: .vmess,
                server: host,
                port: port,
                subscriptionID: subscriptionID,
                uuid: uuid,
                method: nonEmpty(stringValue(obj["scy"])) ?? "auto",
                alterID: intValue(obj["aid"]) ?? 0,
                tls: tls,
                transport: transport
            )
        }

        // 标准 vmess://uuid@host:port?... 兜底
        let (comps, query) = try splitURL(raw)
        guard let host = comps.host, !host.isEmpty, let port = comps.port, port > 0 else {
            throw ParseError.missingHostOrPort
        }
        let uuid = (comps.user ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uuid.isEmpty else { throw ParseError.missingCredential("VMess UUID") }
        let sec = (query["security"] ?? query["tls"] ?? "").lowercased()
        let isTLS = sec == "tls" || sec == "1"
        return ProxyNode(
            name: decodedFragment(comps.fragment) ?? "\(host):\(port)",
            protocolType: .vmess,
            server: host,
            port: port,
            subscriptionID: subscriptionID,
            uuid: uuid,
            method: nonEmpty(query["encryption"]) ?? "auto",
            alterID: Int(query["alterId"] ?? "0") ?? 0,
            tls: ProxyTLSConfig(
                enabled: isTLS,
                serverName: isTLS ? (nonEmpty(query["sni"]) ?? nonEmpty(query["peer"]) ?? nonEmpty(query["serverName"]) ?? host) : nil,
                allowInsecure: isTruthy(query["allowInsecure"]) || isTruthy(query["insecure"]) || isTruthy(query["skip-cert-verify"]),
                alpn: nonEmpty(query["alpn"])?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? [],
                fingerprint: nonEmpty(query["fp"]) ?? nonEmpty(query["fingerprint"])
            ),
            transport: ProxyTransportConfig(
                type: normalizeTransportType((query["type"] ?? "tcp").lowercased()),
                host: nonEmpty(query["host"]),
                path: nonEmpty(query["path"]),
                serviceName: nonEmpty(query["serviceName"]) ?? nonEmpty(query["service_name"]) ?? nonEmpty(query["servicename"])
            )
        )
    }

    // MARK: - Trojan

    private static func parseTrojan(_ raw: String, subscriptionID: String?) throws -> ProxyNode {
        let (comps, query) = try splitURL(raw)
        guard let host = comps.host, !host.isEmpty, let port = comps.port, port > 0 else {
            throw ParseError.missingHostOrPort
        }
        let password = (comps.user ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !password.isEmpty else { throw ParseError.missingCredential("Trojan password") }

        let transportType = normalizeTransportType((query["type"] ?? "tcp").lowercased())
        let security = (query["security"] ?? "tls").lowercased()
        let tls = ProxyTLSConfig(
            enabled: security != "none",
            serverName: nonEmpty(query["sni"]) ?? nonEmpty(query["peer"]) ?? host,
            allowInsecure: isTruthy(query["allowInsecure"]) || isTruthy(query["insecure"]),
            alpn: nonEmpty(query["alpn"])?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? [],
            fingerprint: nonEmpty(query["fp"])
        )
        return ProxyNode(
            name: decodedFragment(comps.fragment) ?? "\(host):\(port)",
            protocolType: .trojan,
            server: host,
            port: port,
            subscriptionID: subscriptionID,
            password: password,
            tls: tls,
            transport: ProxyTransportConfig(
                type: transportType,
                host: nonEmpty(query["host"]),
                path: nonEmpty(query["path"]),
                serviceName: nonEmpty(query["serviceName"]) ?? nonEmpty(query["service_name"]) ?? nonEmpty(query["servicename"])
            )
        )
    }

    // MARK: - Shadowsocks（SIP002 & Legacy Base64）

    private static func parseShadowsocks(_ raw: String, subscriptionID: String?) throws -> ProxyNode {
        let withoutScheme = String(raw.dropFirst("ss://".count))
        let hashParts = withoutScheme.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let mainAndQuery = String(hashParts[0])
        let fragment = hashParts.count > 1 ? String(hashParts[1]) : nil
        let name = decodedFragment(fragment)

        let qParts = mainAndQuery.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let authority = String(qParts[0])

        var method = ""
        var password = ""
        var host = ""
        var port = 0

        if let atIdx = authority.lastIndex(of: "@") {
            let userInfoRaw = String(authority[..<atIdx]).removingPercentEncoding ?? String(authority[..<atIdx])
            let hostPort = String(authority[authority.index(after: atIdx)...])
            let (h, p) = splitHostPort(hostPort)
            host = h
            port = p

            let decodedUserInfo: String = {
                if userInfoRaw.contains(":") { return userInfoRaw }
                if let d = decodeBase64Flexible(userInfoRaw), let s = String(data: d, encoding: .utf8) {
                    return s
                }
                return userInfoRaw
            }()
            if let colon = decodedUserInfo.firstIndex(of: ":") {
                method = String(decodedUserInfo[..<colon])
                password = String(decodedUserInfo[decodedUserInfo.index(after: colon)...])
            }
        } else if let decoded = decodeBase64Flexible(authority), let str = String(data: decoded, encoding: .utf8),
                  let atIdx = str.lastIndex(of: "@") {
            let cred = String(str[..<atIdx])
            let hp = String(str[str.index(after: atIdx)...])
            let (h, p) = splitHostPort(hp)
            host = h
            port = p
            if let colon = cred.firstIndex(of: ":") {
                method = String(cred[..<colon])
                password = String(cred[cred.index(after: colon)...])
            }
        } else {
            throw ParseError.invalidFormat
        }

        guard !host.isEmpty, port > 0 else { throw ParseError.missingHostOrPort }
        guard !method.isEmpty, !password.isEmpty else { throw ParseError.missingCredential("SS method/password") }

        return ProxyNode(
            name: name ?? "\(host):\(port)",
            protocolType: .shadowsocks,
            server: host,
            port: port,
            subscriptionID: subscriptionID,
            password: password,
            method: method
        )
    }

    // MARK: - Hysteria2 / hy2

    private static func parseHysteria2(_ raw: String, subscriptionID: String?) throws -> ProxyNode {
        let (comps, query) = try splitURL(raw)
        guard let host = comps.host, !host.isEmpty else {
            throw ParseError.missingHostOrPort
        }
        let port = comps.port ?? 443
        let password: String = {
            if let u = comps.user, let p = comps.password {
                return "\(u):\(p)"
            }
            return comps.user ?? query["auth"] ?? ""
        }()
        guard !password.isEmpty else { throw ParseError.missingCredential("Hysteria2 password") }

        let tls = ProxyTLSConfig(
            enabled: true,
            serverName: nonEmpty(query["sni"]) ?? host,
            allowInsecure: isTruthy(query["insecure"]) || isTruthy(query["allowInsecure"]),
            alpn: nonEmpty(query["alpn"])?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
        )
        return ProxyNode(
            name: decodedFragment(comps.fragment) ?? "\(host):\(port)",
            protocolType: .hysteria2,
            server: host,
            port: port,
            subscriptionID: subscriptionID,
            password: password,
            obfsType: nonEmpty(query["obfs"]),
            obfsPassword: nonEmpty(query["obfs-password"]),
            upMbps: parseBandwidthMbps(query["upmbps"] ?? query["up"]),
            downMbps: parseBandwidthMbps(query["downmbps"] ?? query["down"]),
            tls: tls
        )
    }

    // MARK: - TUIC

    private static func parseTUIC(_ raw: String, subscriptionID: String?) throws -> ProxyNode {
        let (comps, query) = try splitURL(raw)
        guard let host = comps.host, !host.isEmpty, let port = comps.port, port > 0 else {
            throw ParseError.missingHostOrPort
        }
        let uuid = (comps.user ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uuid.isEmpty else { throw ParseError.missingCredential("TUIC UUID") }
        let tuicPassword = nonEmpty(comps.password) ?? nonEmpty(query["password"]) ?? ""
        guard !tuicPassword.isEmpty else { throw ParseError.missingCredential("TUIC 密码") }

        let tls = ProxyTLSConfig(
            enabled: true,
            serverName: nonEmpty(query["sni"]) ?? host,
            allowInsecure: isTruthy(query["allow_insecure"]) || isTruthy(query["allowInsecure"]) || isTruthy(query["insecure"]),
            alpn: nonEmpty(query["alpn"])?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? ["h3"]
        )
        return ProxyNode(
            name: decodedFragment(comps.fragment) ?? "\(host):\(port)",
            protocolType: .tuic,
            server: host,
            port: port,
            subscriptionID: subscriptionID,
            uuid: uuid,
            password: tuicPassword,
            congestionControl: nonEmpty(query["congestion_control"]) ?? "cubic",
            udpRelayMode: nonEmpty(query["udp_relay_mode"]) ?? "native",
            zeroRTTHandshake: isTruthy(query["reduce_rtt"]),
            tls: tls
        )
    }

    // MARK: - SOCKS / HTTP 基础代理

    private static func parseBasicProxy(_ raw: String, proto: ProxyProtocol, subscriptionID: String?) throws -> ProxyNode {
        let (comps, _) = try splitURL(raw)
        guard let host = comps.host, !host.isEmpty, let port = comps.port, port > 0 else {
            throw ParseError.missingHostOrPort
        }
        return ProxyNode(
            name: decodedFragment(comps.fragment) ?? "\(host):\(port)",
            protocolType: proto,
            server: host,
            port: port,
            subscriptionID: subscriptionID,
            password: nonEmpty(comps.password),
            username: nonEmpty(comps.user),
            tls: ProxyTLSConfig(enabled: raw.lowercased().hasPrefix("https://"), serverName: host)
        )
    }

    // MARK: - VLESS / 小火箭旧式参数辅助

    private static func parseVLESSAuthority(_ rawAuthority: String) -> (uuid: String, host: String, port: Int) {
        let decodedAuthority = (rawAuthority.removingPercentEncoding ?? rawAuthority)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 直接包含 @ 的标准/半标准 authority：uuid@host:port 或 :uuid@host:port
        if let at = decodedAuthority.lastIndex(of: "@") {
            let userRaw = String(decodedAuthority[..<at])
            let hostPort = String(decodedAuthority[decodedAuthority.index(after: at)...])
            let (host, port) = splitHostPort(hostPort)
            if !host.isEmpty, port > 0 {
                return (normalizeVLESSUser(userRaw), host, port)
            }
        }

        // 小火箭/部分订阅的 Base64 authority：base64(":uuid@host:port")
        if let data = decodeBase64Flexible(decodedAuthority),
           let decoded = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !decoded.isEmpty {
            if let at = decoded.lastIndex(of: "@") {
                let userRaw = String(decoded[..<at])
                var hostPort = String(decoded[decoded.index(after: at)...])
                if hostPort.hasSuffix("/") { hostPort.removeLast() }
                let (host, port) = splitHostPort(hostPort)
                if !host.isEmpty, port > 0 {
                    return (normalizeVLESSUser(userRaw), host, port)
                }
            }
            // 兼容 base64("uuid:host:port")
            if let colon = decoded.firstIndex(of: ":") {
                let uuid = normalizeVLESSUser(String(decoded[..<colon]))
                let hostPort = String(decoded[decoded.index(after: colon)...])
                let (host, port) = splitHostPort(hostPort)
                if !uuid.isEmpty, !host.isEmpty, port > 0 {
                    return (uuid, host, port)
                }
            }
        }

        // 兜底：authority 本身是 host:port（UUID 可放在 query 中）
        let (host, port) = splitHostPort(decodedAuthority)
        return ("", host, port)
    }

    private static func normalizeVLESSUser(_ raw: String) -> String {
        var user = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while user.hasPrefix(":") { user.removeFirst() }
        if let colon = user.firstIndex(of: ":") {
            let before = String(user[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !before.isEmpty { user = before }
        }
        return user.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseQueryDictionary(_ rawQuery: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in rawQuery.split(separator: "&", omittingEmptySubsequences: true) {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let keyPart = kv.first else { continue }
            let key = (String(keyPart).removingPercentEncoding ?? String(keyPart)).lowercased()
            let value = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
            if !key.isEmpty, result[key] == nil {
                result[key] = value
            }
        }
        return result
    }

    private static func parseObfsParam(_ raw: String?) -> (host: String?, path: String?) {
        guard let raw = nonEmpty(raw) else { return (nil, nil) }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // obfsParam 常见为 JSON：{"Host":"xui.example.com"} 或 {"Host":"...","path":"/ws"}
        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let host = nonEmpty((obj["Host"] as? String)
                ?? (obj["host"] as? String)
                ?? (obj["HOST"] as? String)
                ?? (obj["sni"] as? String))
            let path = nonEmpty((obj["path"] as? String) ?? (obj["Path"] as? String))
            return (host, path)
        }

        // 兼容 host=xxx&path=yyy 形式
        if trimmed.contains("="), !trimmed.contains("{") {
            let parsed = parseQueryDictionary(trimmed)
            let host = nonEmpty(parsed["host"]) ?? nonEmpty(parsed["obfsparam"])
            let path = nonEmpty(parsed["path"])
            if host != nil || path != nil { return (host, path) }
        }

        let cleaned = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        return (cleaned.isEmpty ? nil : cleaned, nil)
    }

    private static func parseCommaSeparated(_ raw: String?) -> [String] {
        guard let raw = nonEmpty(raw) else { return [] }
        return raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    // MARK: - 通用辅助

    private static func splitURL(_ raw: String) throws -> (URLComponents, [String: String]) {
        guard let comps = URLComponents(string: raw) else {
            throw ParseError.invalidFormat
        }
        var query: [String: String] = [:]
        for item in comps.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }
        return (comps, query)
    }

    private static func decodedFragment(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let decoded = raw.removingPercentEncoding ?? raw
        let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func normalizeTransportType(_ raw: String) -> String {
        switch raw {
        case "websocket", "ws": return "ws"
        case "h2", "http2": return "http"
        case "none", "raw", "": return "tcp"
        default: return raw
        }
    }

    private static func parseBandwidthMbps(_ raw: String?) -> Int? {
        guard let v = nonEmpty(raw)?.lowercased() else { return nil }
        // 支持 "100" / "100 Mbps" / "100mbps" / "100M" 等写法
        let digits = v.prefix(while: { $0.isNumber })
        guard let n = Int(digits), n > 0 else { return nil }
        return n
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
        return v
    }

    private static func isTruthy(_ value: String?) -> Bool {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return v == "1" || v == "true" || v == "yes"
    }

    private static func splitHostPort(_ hostPort: String) -> (String, Int) {
        if hostPort.hasPrefix("["), let close = hostPort.firstIndex(of: "]") {
            let host = String(hostPort[hostPort.index(after: hostPort.startIndex)..<close])
            let rest = hostPort[hostPort.index(after: close)...]
            let port = rest.hasPrefix(":") ? (Int(rest.dropFirst()) ?? 0) : 0
            return (host, port)
        }
        guard let colon = hostPort.lastIndex(of: ":") else { return (hostPort, 0) }
        let host = String(hostPort[..<colon])
        let port = Int(hostPort[hostPort.index(after: colon)...]) ?? 0
        return (host, port)
    }

    public static func decodeBase64Flexible(_ raw: String) -> Data? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = cleaned.count % 4
        if rem > 0 {
            cleaned += String(repeating: "=", count: 4 - rem)
        }
        return Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters)
    }

    private static func stringValue(_ any: Any?) -> String? {
        if let s = any as? String { return s }
        if let n = any as? NSNumber { return n.stringValue }
        return nil
    }

    private static func intValue(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let s = any as? String { return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        if let n = any as? NSNumber { return n.intValue }
        return nil
    }
}
