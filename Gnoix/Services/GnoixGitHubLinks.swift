//
//  GnoixGitHubLinks.swift
//  Gnoix
//
//  GitHub 仓库、Issue 与 Release 的统一链接生成。
//  更新下载会优先使用服务端返回的 githubDownloadURL；缺失时按版本号自动拼出 Release 资产路径。
//

import Foundation

public enum GnoixGitHubLinks {
    public static let owner = "oilycn"
    public static let repo = "Gnoix"

    public static let repositoryURL = URL(string: "https://github.com/\(owner)/\(repo)")!
    public static let issuesURL = URL(string: "https://github.com/\(owner)/\(repo)/issues")!
    public static let newIssueURL = URL(string: "https://github.com/\(owner)/\(repo)/issues/new")!

    /// GnoixPair 配套配对文件生成工具（桌面版 + 安卓版）
    public static let gnoixPairRepositoryURL = URL(string: "https://github.com/oilycn/GnoixPair")!
    public static let gnoixPairReleasesURL = URL(string: "https://github.com/oilycn/GnoixPair/releases/latest")!
    /// GnoixPair 安卓版 APK 官方下载直链（OTG 连接 iPhone，免电脑生成 Classic Lockdown 配对文件）
    public static let gnoixPairAndroidAPKURL = URL(string: "https://update.gnoix.com/tools/GnoixPair-android.apk")!

    /// 统一把 "1.3.31" / "v1.3.31" 规范成 "v1.3.31"
    public static func releaseTag(for version: String) -> String {
        let clean = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return "latest" }
        return clean.lowercased().hasPrefix("v") ? clean : "v\(clean)"
    }

    /// GitHub Release 页面：https://github.com/oilycn/Gnoix/releases/tag/v1.3.31
    public static func releasePageURL(version: String) -> URL? {
        let tag = releaseTag(for: version)
        guard tag != "latest" else { return URL(string: "https://github.com/\(owner)/\(repo)/releases") }
        return URL(string: "https://github.com/\(owner)/\(repo)/releases/tag/\(tag)")
    }

    /// GitHub Release 资产下载直链：
    /// https://github.com/oilycn/Gnoix/releases/download/v1.3.31/Gnoix_v1.3.31.ipa
    public static func releaseDownloadURL(version: String, fileName: String? = nil) -> URL? {
        let tag = releaseTag(for: version)
        guard tag != "latest" else { return nil }

        let clean = version.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
        let defaultName = "Gnoix_v\(clean).ipa"

        var assetName = defaultName
        if let candidate = fileName?.trimmingCharacters(in: .whitespacesAndNewlines),
           candidate.lowercased().hasSuffix(".ipa"),
           candidate.contains(clean) {
            assetName = candidate
        }

        return URL(string: "https://github.com/\(owner)/\(repo)/releases/download/\(tag)/\(assetName)")
    }
}
