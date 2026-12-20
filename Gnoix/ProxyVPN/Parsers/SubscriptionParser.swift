import Foundation

public struct SubscriptionParseResult {
    public let nodes: [ProxyNode]
    public let skippedCount: Int
    public let formatDescription: String
    public let usedBytes: Int64?
    public let totalBytes: Int64?
    public let expireTimestamp: TimeInterval?

    public init(
        nodes: [ProxyNode],
        skippedCount: Int,
        formatDescription: String,
        usedBytes: Int64? = nil,
        totalBytes: Int64? = nil,
        expireTimestamp: TimeInterval? = nil
    ) {
        self.nodes = nodes
        self.skippedCount = skippedCount
        self.formatDescription = formatDescription
        self.usedBytes = usedBytes
        self.totalBytes = totalBytes
        self.expireTimestamp = expireTimestamp
    }
}

/// 统一订阅与批量导入解析器（兼容 sing-box JSON / Clash YAML / Base64 / 多行分享链接）。
public enum SubscriptionParser {
    public enum SubscriptionError: LocalizedError {
        case invalidURL
        case httpError(Int)
        case emptyPayload

        public var errorDescription: String? {
            switch self {
            case .invalidURL: return "无效的订阅链接"
            case .httpError(let code): return "订阅服务器返回状态码 \(code)"
            case .emptyPayload: return "订阅内容为空或未识别出有效节点"
            }
        }
    }

    public static func fetchAndParse(subscription: ProxySubscription) async throws -> SubscriptionParseResult {
        guard let url = URL(string: subscription.urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw SubscriptionError.invalidURL
        }

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("sing-box/1.13 Gnoix/1.0", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        var userInfoHeader: String? = nil
        if let http = response as? HTTPURLResponse {
            if !(200...299).contains(http.statusCode) {
                throw SubscriptionError.httpError(http.statusCode)
            }
            userInfoHeader = http.value(forHTTPHeaderField: "Subscription-Userinfo")
        }

        let (used, total, expire) = parseUserInfoHeader(userInfoHeader)
        let parsed = try parsePayload(data: data, subscriptionID: subscription.id)
        return SubscriptionParseResult(
            nodes: parsed.nodes,
            skippedCount: parsed.skippedCount,
            formatDescription: parsed.formatDescription,
            usedBytes: used,
            totalBytes: total,
            expireTimestamp: expire
        )
    }

    public static func parsePayload(data: Data, subscriptionID: String? = nil) throws -> SubscriptionParseResult {
        guard !data.isEmpty else { throw SubscriptionError.emptyPayload }

        // 1. sing-box JSON
        let jsonResult = SingBoxJSONParser.parse(data: data, subscriptionID: subscriptionID)
        if !jsonResult.nodes.isEmpty {
            return SubscriptionParseResult(
                nodes: jsonResult.nodes,
                skippedCount: jsonResult.skipped,
                formatDescription: "sing-box JSON"
            )
        }

        guard let rawText = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawText.isEmpty else {
            throw SubscriptionError.emptyPayload
        }

        // 2. Clash / mihomo YAML (`proxies:`)
        if rawText.contains("proxies:") {
            let yamlResult = ClashYAMLParser.parse(text: rawText, subscriptionID: subscriptionID)
            if !yamlResult.nodes.isEmpty {
                return SubscriptionParseResult(
                    nodes: yamlResult.nodes,
                    skippedCount: yamlResult.skipped,
                    formatDescription: "Clash YAML"
                )
            }
        }

        // 3. Base64 编码节点列表（当整体不含 "://" 时先尝试 Base64 解码）
        let shareText: String
        let formatDesc: String
        if !rawText.contains("://"),
           let decoded = ShareLinkParser.decodeBase64Flexible(rawText),
           let decodedText = String(data: decoded, encoding: .utf8),
           decodedText.contains("://") || decodedText.contains("proxies:") {
            if decodedText.contains("proxies:") {
                let yamlResult = ClashYAMLParser.parse(text: decodedText, subscriptionID: subscriptionID)
                if !yamlResult.nodes.isEmpty {
                    return SubscriptionParseResult(
                        nodes: yamlResult.nodes,
                        skippedCount: yamlResult.skipped,
                        formatDescription: "Base64 / Clash YAML"
                    )
                }
            }
            shareText = decodedText
            formatDesc = "Base64 节点列表"
        } else {
            shareText = rawText
            formatDesc = "分享链接"
        }

        let lines = shareText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }

        var nodes: [ProxyNode] = []
        var skipped = 0
        for line in lines {
            if let node = try? ShareLinkParser.parse(line, subscriptionID: subscriptionID) {
                nodes.append(node)
            } else {
                skipped += 1
            }
        }

        guard !nodes.isEmpty else {
            throw SubscriptionError.emptyPayload
        }

        return SubscriptionParseResult(
            nodes: nodes,
            skippedCount: skipped,
            formatDescription: formatDesc
        )
    }

    public static func parseUserInfoHeader(_ header: String?) -> (used: Int64?, total: Int64?, expire: TimeInterval?) {
        guard let header, !header.isEmpty else { return (nil, nil, nil) }
        var upload: Int64 = 0
        var download: Int64 = 0
        var hasTraffic = false
        var total: Int64? = nil
        var expire: TimeInterval? = nil

        for part in header.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let k = kv[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let vStr = kv[1].trimmingCharacters(in: .whitespacesAndNewlines)
            switch k {
            case "upload":
                upload = Int64(vStr) ?? 0
                hasTraffic = true
            case "download":
                download = Int64(vStr) ?? 0
                hasTraffic = true
            case "total":
                total = Int64(vStr)
            case "expire":
                expire = TimeInterval(vStr)
            default:
                break
            }
        }
        return (hasTraffic ? (upload + download) : nil, total, expire)
    }
}
