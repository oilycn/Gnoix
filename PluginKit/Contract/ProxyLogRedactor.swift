import Foundation

/// Gnoix 内置网络代理日志与错误信息脱敏器（宿主与扩展共用，零外部依赖）。
///
/// 职责：屏蔽订阅地址 Token、节点分享链接、UUID、密码、私钥、Authorization 头与 URL 用户凭据，
/// 确保运行日志与错误摘要中不出现明文敏感凭据。
public enum ProxyLogRedactor {
    private static let uriSchemeRegex = try? NSRegularExpression(
        pattern: #"(?i)\b(ss|ssr|vmess|vless|trojan|hysteria2|hy2|tuic)://[^\s\"'<>]+"#
    )
    private static let keyValueRegex = try? NSRegularExpression(
        pattern: #"(?i)(\"?(?:password|passwd|pwd|secret|token|uuid|private_key|public_key|short_id|obfs-password|obfs_password|auth|authorization)\"?\s*[:=]\s*\"?)([^\s\"',}&;]+)"#
    )
    private static let urlCredentialRegex = try? NSRegularExpression(
        pattern: #"(?i)(https?://)([^/\s:@]+:[^/\s@]+@)"#
    )
    private static let urlQueryRegex = try? NSRegularExpression(
        pattern: #"(?i)(https?://[^\s?\"'<>]+)\?([^\s\"'<>#]+)"#
    )
    private static let uuidRegex = try? NSRegularExpression(
        pattern: #"(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b"#
    )

    public static func redact(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        var text = raw

        if let regex = uriSchemeRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1://[REDACTED]")
        }

        if let regex = urlCredentialRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1[REDACTED]@")
        }

        if let regex = urlQueryRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1?[REDACTED]")
        }

        if let regex = keyValueRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1[REDACTED]")
        }

        if let regex = uuidRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "[UUID-REDACTED]")
        }

        return text
    }
}
