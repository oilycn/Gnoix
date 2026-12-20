import Foundation

/// 极简 Clash / mihomo YAML `proxies:` 节点提取器（纯 Swift 零外部依赖）。
///
/// 仅提取 `proxies:` 段落中的单节点，支持行内 JSON/flow 写法（`- {name: ..., type: vless, ...}`）
/// 与标准多行缩进块写法（`- name: ...`），彻底忽略 `proxy-groups` / `rules` / `rule-providers`。
public enum ClashYAMLParser {
    public static func parse(text: String, subscriptionID: String? = nil) -> (nodes: [ProxyNode], skipped: Int) {
        let dicts = extractProxyDicts(from: text)
        guard !dicts.isEmpty else { return ([], 0) }

        var nodes: [ProxyNode] = []
        var skipped = 0
        for dict in dicts {
            if let node = convertProxyDict(dict, subscriptionID: subscriptionID) {
                nodes.append(node)
            } else {
                skipped += 1
            }
        }
        return (nodes, skipped)
    }

    // MARK: - 极简 `proxies:` 切片抽取

    private static func extractProxyDicts(from rawText: String) -> [[String: Any]] {
        let lines = rawText.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var inProxies = false
        var proxiesIndent = 0
        var items: [[String: Any]] = []
        var currentBlockLines: [String] = []

        func flushBlock() {
            guard !currentBlockLines.isEmpty else { return }
            if let dict = parseBlockItem(currentBlockLines) {
                items.append(dict)
            }
            currentBlockLines.removeAll(keepingCapacity: true)
        }

        for line in lines {
            let trimmed = stripCommentIfNotQuoted(line).trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let indent = leadingSpaces(of: line)

            if !inProxies {
                if trimmed == "proxies:" || trimmed.hasPrefix("proxies: ") {
                    inProxies = true
                    proxiesIndent = indent
                }
                continue
            }

            // 遇到同级或更外层的非列表键（如 proxy-groups: / rules:），结束 proxies 块
            if indent <= proxiesIndent && !trimmed.hasPrefix("-") {
                flushBlock()
                break
            }

            if trimmed.hasPrefix("- {") || trimmed == "-{" || trimmed.hasPrefix("-{") {
                flushBlock()
                if let braceStart = trimmed.firstIndex(of: "{"),
                   let inlineDict = parseInlineFlowMap(String(trimmed[braceStart...])) {
                    items.append(inlineDict)
                }
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed == "-" {
                if indent <= proxiesIndent + 2 {
                    flushBlock()
                }
                currentBlockLines.append(line)
            } else {
                currentBlockLines.append(line)
            }
        }
        flushBlock()
        return items
    }

    private static func parseInlineFlowMap(_ raw: String) -> [String: Any]? {
        var str = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard str.hasPrefix("{"), str.hasSuffix("}") else { return nil }
        str = String(str.dropFirst().dropLast())
        let pairs = splitTopLevelComma(str)
        var dict: [String: Any] = [:]
        for pair in pairs {
            guard let colon = findUnquotedColon(in: pair) else { continue }
            let k = unquote(String(pair[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines))
            let vRaw = String(pair[pair.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !k.isEmpty else { continue }
            dict[k] = parseScalarOrInlineValue(vRaw)
        }
        return dict.isEmpty ? nil : dict
    }

    private static func parseBlockItem(_ lines: [String]) -> [String: Any]? {
        // 把块条目整理为（缩进, 文本）序列：首行去掉 YAML 列表前缀 "- "，
        // 后续行保留原始缩进与 "-" 前缀（供嵌套数组使用）。
        var prepared: [(indent: Int, text: String)] = []
        for (idx, rawLine) in lines.enumerated() {
            let clean = stripCommentIfNotQuoted(rawLine)
            let trimmed = clean.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let rawIndent = leadingSpaces(of: clean)
            var work = trimmed
            var effectiveIndent = rawIndent
            if idx == 0, work.hasPrefix("-") {
                work = String(work.dropFirst()).trimmingCharacters(in: .whitespaces)
                effectiveIndent = rawIndent + 2
            }
            prepared.append((effectiveIndent, work))
        }
        guard !prepared.isEmpty else { return nil }

        var cursor = 0

        func parseDict(atIndent targetIndent: Int) -> [String: Any] {
            var dict: [String: Any] = [:]
            while cursor < prepared.count {
                let item = prepared[cursor]
                if item.indent < targetIndent { break }
                if item.indent > targetIndent {
                    cursor += 1
                    continue
                }
                guard let colon = findUnquotedColon(in: item.text) else {
                    cursor += 1
                    continue
                }
                let key = unquote(String(item.text[..<colon]).trimmingCharacters(in: .whitespaces))
                let valRaw = String(item.text[item.text.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                cursor += 1
                guard !key.isEmpty else { continue }

                if valRaw.isEmpty {
                    if cursor < prepared.count, prepared[cursor].indent > targetIndent {
                        let childIndent = prepared[cursor].indent
                        if prepared[cursor].text.hasPrefix("-") {
                            dict[key] = parseArray(atIndent: childIndent)
                        } else {
                            dict[key] = parseDict(atIndent: childIndent)
                        }
                    }
                } else {
                    dict[key] = parseScalarOrInlineValue(valRaw)
                }
            }
            return dict
        }

        func parseArray(atIndent listIndent: Int) -> [Any] {
            var arr: [Any] = []
            while cursor < prepared.count {
                let item = prepared[cursor]
                guard item.indent == listIndent, item.text.hasPrefix("-") else { break }
                let content = String(item.text.dropFirst()).trimmingCharacters(in: .whitespaces)
                cursor += 1
                // 仅处理标量/行内值数组（如 alpn、host）；数组内嵌套映射不是当前代理字段所需
                if !content.isEmpty {
                    arr.append(parseScalarOrInlineValue(content))
                }
            }
            return arr
        }

        let baseIndent = prepared[0].indent
        let dict = parseDict(atIndent: baseIndent)
        return dict.isEmpty ? nil : dict
    }

    private static func parseScalarOrInlineValue(_ raw: String) -> Any {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("{"), s.hasSuffix("}"), let nested = parseInlineFlowMap(s) {
            return nested
        }
        if s.hasPrefix("["), s.hasSuffix("]") {
            let inner = String(s.dropFirst().dropLast())
            return splitTopLevelComma(inner).map { unquote($0.trimmingCharacters(in: .whitespaces)) }.filter { !$0.isEmpty }
        }
        let unq = unquote(s)
        if s == unq {
            if unq.caseInsensitiveCompare("true") == .orderedSame { return true }
            if unq.caseInsensitiveCompare("false") == .orderedSame { return false }
            if let intVal = Int(unq) { return intVal }
        }
        return unq
    }

    // MARK: - 映射为 Gnoix ProxyNode

    private static func convertProxyDict(_ d: [String: Any], subscriptionID: String?) -> ProxyNode? {
        guard let typeRaw = strVal(d["type"])?.lowercased(),
              let server = strVal(d["server"]), !server.isEmpty,
              let port = intVal(d["port"]), port > 0 else {
            return nil
        }
        let name = strVal(d["name"]) ?? "\(server):\(port)"
        let proto: ProxyProtocol
        switch typeRaw {
        case "vless": proto = .vless
        case "vmess": proto = .vmess
        case "trojan": proto = .trojan
        case "ss", "shadowsocks": proto = .shadowsocks
        case "hysteria2", "hy2": proto = .hysteria2
        case "tuic": proto = .tuic
        case "socks5": proto = .socks
        case "http": proto = .http
        default: return nil
        }

        let realityOpts = d["reality-opts"] as? [String: Any]
        let hasReality = realityOpts != nil && strVal(realityOpts?["public-key"]) != nil
        let tlsEnabled = boolVal(d["tls"]) ?? (hasReality || proto == .trojan || proto == .hysteria2 || proto == .tuic)
        let sni = strVal(d["servername"]) ?? strVal(d["sni"]) ?? (tlsEnabled ? server : nil)

        let alpnValues: [String] = {
            if let arr = d["alpn"] as? [String] { return arr }
            if let arr = d["alpn"] as? [Any] { return arr.compactMap { strVal($0) } }
            if let raw = strVal(d["alpn"]) {
                return raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            }
            return []
        }()
        let tls = ProxyTLSConfig(
            enabled: tlsEnabled,
            serverName: sni,
            allowInsecure: boolVal(d["skip-cert-verify"]) ?? false,
            alpn: alpnValues,
            fingerprint: strVal(d["client-fingerprint"]) ?? strVal(d["fingerprint"]) ?? (hasReality ? "chrome" : nil),
            realityPublicKey: strVal(realityOpts?["public-key"]),
            realityShortID: strVal(realityOpts?["short-id"])
        )

        let net = (strVal(d["network"]) ?? "tcp").lowercased()
        let wsOpts = d["ws-opts"] as? [String: Any]
        let wsHeaders = wsOpts?["headers"] as? [String: Any]
        let grpcOpts = d["grpc-opts"] as? [String: Any]
        let h2Opts = d["h2-opts"] as? [String: Any]
        let httpOpts = d["http-opts"] as? [String: Any]
        let httpHeaders = httpOpts?["headers"] as? [String: Any]

        func firstString(_ any: Any?) -> String? {
            if let s = strVal(any) { return s }
            if let arr = any as? [Any] { return arr.compactMap { strVal($0) }.first }
            return nil
        }
        let wsHost = strVal(wsHeaders?["Host"]) ?? strVal(wsHeaders?["host"])
        let h2Host = firstString(h2Opts?["host"])
        let httpHost = firstString(httpHeaders?["Host"]) ?? firstString(httpHeaders?["host"]) ?? firstString(httpOpts?["host"])
        let transportHost = wsHost ?? h2Host ?? httpHost
        let transportPath = strVal(wsOpts?["path"])
            ?? strVal(h2Opts?["path"])
            ?? firstString(httpOpts?["path"])
        let transport = ProxyTransportConfig(
            type: net == "h2" ? "http" : net,
            host: transportHost,
            path: transportPath,
            serviceName: strVal(grpcOpts?["grpc-service-name"])
        )

        return ProxyNode(
            name: name,
            protocolType: proto,
            server: server,
            port: port,
            subscriptionID: subscriptionID,
            uuid: strVal(d["uuid"]),
            password: strVal(d["password"]),
            username: strVal(d["username"]),
            method: strVal(d["cipher"]) ?? strVal(d["method"]),
            alterID: intVal(d["alterId"]) ?? intVal(d["alter-id"]) ?? intVal(d["alterid"]),
            flow: strVal(d["flow"]),
            packetEncoding: strVal(d["packet-encoding"]) ?? (boolVal(d["xudp"]) == true ? "xudp" : nil),
            obfsType: strVal(d["obfs"]),
            obfsPassword: strVal(d["obfs-password"]),
            upMbps: bandwidthMbps(d["up"]) ?? bandwidthMbps(d["up-mbps"]),
            downMbps: bandwidthMbps(d["down"]) ?? bandwidthMbps(d["down-mbps"]),
            congestionControl: strVal(d["congestion-controller"]) ?? strVal(d["congestion-controller"]),
            udpRelayMode: strVal(d["udp-relay-mode"]),
            zeroRTTHandshake: boolVal(d["reduce-rtt"]) ?? boolVal(d["zero-rtt-handshake"]),
            tls: tls,
            transport: transport
        )
    }

    // MARK: - 字符串辅助

    private static func leadingSpaces(of s: String) -> Int {
        s.prefix(while: { $0 == " " || $0 == "\t" }).count
    }

    private static func stripCommentIfNotQuoted(_ s: String) -> String {
        var inSingle = false
        var inDouble = false
        for idx in s.indices {
            let ch = s[idx]
            if ch == "'" && !inDouble { inSingle.toggle() }
            else if ch == "\"" && !inSingle { inDouble.toggle() }
            else if ch == "#" && !inSingle && !inDouble {
                let prevIsSpace = idx == s.startIndex || s[s.index(before: idx)].isWhitespace
                if prevIsSpace {
                    return String(s[..<idx])
                }
            }
        }
        return s
    }

    private static func splitTopLevelComma(_ s: String) -> [String] {
        var result: [String] = []
        var cur = ""
        var depth = 0
        var inSingle = false
        var inDouble = false
        for ch in s {
            if ch == "'" && !inDouble { inSingle.toggle() }
            else if ch == "\"" && !inSingle { inDouble.toggle() }
            else if !inSingle && !inDouble {
                if ch == "{" || ch == "[" { depth += 1 }
                else if ch == "}" || ch == "]" { depth = max(0, depth - 1) }
                else if ch == "," && depth == 0 {
                    result.append(cur)
                    cur = ""
                    continue
                }
            }
            cur.append(ch)
        }
        if !cur.isEmpty { result.append(cur) }
        return result
    }

    private static func findUnquotedColon(in s: String) -> String.Index? {
        var inSingle = false
        var inDouble = false
        for idx in s.indices {
            let ch = s[idx]
            if ch == "'" && !inDouble { inSingle.toggle() }
            else if ch == "\"" && !inSingle { inDouble.toggle() }
            else if ch == ":" && !inSingle && !inDouble {
                let next = s.index(after: idx)
                if next == s.endIndex || s[next].isWhitespace || s[next] == "{" || s[next] == "[" || s[next] == "\"" || s[next] == "'" {
                    return idx
                }
                return idx
            }
        }
        return nil
    }

    private static func unquote(_ s: String) -> String {
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")), s.count >= 2 {
            return String(s.dropFirst().dropLast())
        }
        return s
    }

    private static func strVal(_ any: Any?) -> String? {
        if let s = any as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        if let n = any as? NSNumber { return n.stringValue }
        return nil
    }

    private static func intVal(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let s = any as? String { return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func bandwidthMbps(_ any: Any?) -> Int? {
        if let i = intVal(any), i > 0 { return i }
        if let s = strVal(any) {
            let digits = s.prefix(while: { $0.isNumber })
            if let v = Int(digits), v > 0 { return v }
        }
        return nil
    }

    private static func boolVal(_ any: Any?) -> Bool? {
        if let b = any as? Bool { return b }
        if let n = any as? NSNumber { return n.boolValue }
        if let s = any as? String {
            if s.caseInsensitiveCompare("true") == .orderedSame || s == "1" { return true }
            if s.caseInsensitiveCompare("false") == .orderedSame || s == "0" { return false }
        }
        return nil
    }
}
