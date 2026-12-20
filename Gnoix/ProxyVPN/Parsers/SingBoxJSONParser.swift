import Foundation

/// 从 sing-box JSON（提取 outbounds 中支持的协议节点，彻底忽略 route / dns / inbounds / 策略组）
public enum SingBoxJSONParser {
    public static func parse(data: Data, subscriptionID: String? = nil) -> (nodes: [ProxyNode], skipped: Int) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let outbounds = root["outbounds"] as? [[String: Any]] else {
            return ([], 0)
        }

        var nodes: [ProxyNode] = []
        var skipped = 0

        for ob in outbounds {
            guard let typeRaw = (ob["type"] as? String)?.lowercased() else { continue }
            if ["direct", "block", "dns", "selector", "urltest"].contains(typeRaw) {
                continue
            }
            guard let proto = mapProtocol(typeRaw),
                  let server = ob["server"] as? String, !server.isEmpty,
                  let port = intVal(ob["server_port"]), port > 0 else {
                skipped += 1
                continue
            }

            let tag = (ob["tag"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (tag?.isEmpty == false) ? tag! : "\(server):\(port)"
            let tls = parseTLS(ob["tls"] as? [String: Any])
            let transport = parseTransport(ob["transport"] as? [String: Any])

            let node = ProxyNode(
                name: name,
                protocolType: proto,
                server: server,
                port: port,
                subscriptionID: subscriptionID,
                uuid: ob["uuid"] as? String,
                password: ob["password"] as? String,
                username: ob["username"] as? String,
                method: (ob["method"] as? String) ?? (ob["security"] as? String),
                alterID: intVal(ob["alter_id"]),
                flow: ob["flow"] as? String,
                packetEncoding: ob["packet_encoding"] as? String,
                obfsType: (ob["obfs"] as? [String: Any])?["type"] as? String,
                obfsPassword: (ob["obfs"] as? [String: Any])?["password"] as? String,
                upMbps: intVal(ob["up_mbps"]),
                downMbps: intVal(ob["down_mbps"]),
                congestionControl: ob["congestion_control"] as? String,
                udpRelayMode: ob["udp_relay_mode"] as? String,
                zeroRTTHandshake: ob["zero_rtt_handshake"] as? Bool,
                tls: tls,
                transport: transport
            )
            nodes.append(node)
        }

        return (nodes, skipped)
    }

    private static func mapProtocol(_ raw: String) -> ProxyProtocol? {
        switch raw {
        case "vless": return .vless
        case "vmess": return .vmess
        case "trojan": return .trojan
        case "shadowsocks": return .shadowsocks
        case "hysteria2": return .hysteria2
        case "tuic": return .tuic
        case "socks": return .socks
        case "http": return .http
        default: return nil
        }
    }

    private static func parseTLS(_ dict: [String: Any]?) -> ProxyTLSConfig {
        guard let dict else { return ProxyTLSConfig() }
        let enabled = (dict["enabled"] as? Bool) ?? false
        let utls = dict["utls"] as? [String: Any]
        let reality = dict["reality"] as? [String: Any]
        let realityEnabled = (reality?["enabled"] as? Bool) ?? ((reality?["public_key"] as? String)?.isEmpty == false)
        return ProxyTLSConfig(
            enabled: enabled,
            serverName: dict["server_name"] as? String,
            allowInsecure: (dict["insecure"] as? Bool) ?? false,
            alpn: (dict["alpn"] as? [String]) ?? [],
            fingerprint: utls?["fingerprint"] as? String,
            realityPublicKey: realityEnabled ? (reality?["public_key"] as? String) : nil,
            realityShortID: realityEnabled ? (reality?["short_id"] as? String) : nil
        )
    }

    private static func parseTransport(_ dict: [String: Any]?) -> ProxyTransportConfig {
        guard let dict, let type = dict["type"] as? String, !type.isEmpty else {
            return ProxyTransportConfig()
        }
        let headers = dict["headers"] as? [String: Any]
        let host = (dict["host"] as? [String])?.first
            ?? (dict["host"] as? String)
            ?? (headers?["Host"] as? String)
            ?? (headers?["host"] as? String)
        return ProxyTransportConfig(
            type: type.lowercased(),
            host: host,
            path: dict["path"] as? String,
            serviceName: dict["service_name"] as? String
        )
    }

    private static func intVal(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let s = any as? String { return Int(s) }
        if let n = any as? NSNumber { return n.intValue }
        return nil
    }
}
