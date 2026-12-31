//
//  MarketAppInstallHelper.swift
//  Gnoix
//
//  商店应用本地安装与更新状态检测辅助器
//

import Foundation
import UIKit
import GnoixPluginKit

public enum MarketAppInstallStatus: Equatable {
    case notInstalled
    case installed(version: String, destination: MarketInstallDestination)
    case updateAvailable(installedVersion: String, latestVersion: String, destination: MarketInstallDestination)
    
    public var isInstalled: Bool {
        switch self {
        case .installed, .updateAvailable:
            return true
        case .notInstalled:
            return false
        }
    }
    
    public var hasUpdate: Bool {
        if case .updateAvailable = self { return true }
        return false
    }
}

@MainActor
public enum MarketAppInstallHelper {

    // MARK: - GitHub 来源应用匹配辅助

    /// 优先使用已学习到的 IPA 真实 Bundle ID，其次回退商店自带的 Bundle ID
    private static func effectiveBundleID(for app: IPAMarketApp) -> String {
        if let learned = GitHubRepoSubscriptionManager.shared.resolvedBundleID(for: app),
           !learned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return learned.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        return app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }

    /// 是否为 GitHub 来源应用（订阅仓库应用或 HiWiki 的 org.github.* 占位 Bundle ID）
    private static func isGitHubStyleApp(_ app: IPAMarketApp) -> Bool {
        if app.isGitHubSearchResult { return true }
        if let bid = app.bundleID?.lowercased(), bid.hasPrefix("org.github.") { return true }
        return false
    }

    private static func normalizedMatchName(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return String(lower.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// 名称兜底匹配：GitHub 来源缺少真实 Bundle ID 时使用严格规范化等值，避免前缀误命中其他应用
    private static func titleMatches(marketTitle: String, localName: String, strict: Bool) -> Bool {
        let t = marketTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let l = localName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !t.isEmpty, !l.isEmpty else { return false }
        if strict {
            let nt = normalizedMatchName(t)
            let nl = normalizedMatchName(l)
            return !nt.isEmpty && nt == nl
        }
        return l == t || l.hasPrefix(t) || t.hasPrefix(l)
    }
    
    /// 从 Tag / 文件名中提取真实语义化版本号（如 ios-v1.3.5 → 1.3.5、RelocPlugin-1.3.35.gnoixplugin → 1.3.35、1.2.0-beta.2 → 1.2.0-beta.2）
    nonisolated public static func extractVersionString(from raw: String?) -> String? {
        guard var trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let lowerTrimmed = trimmed.lowercased()
        for ext in [".gnoixplugin", ".ipa", ".zip"] {
            if lowerTrimmed.hasSuffix(ext) {
                trimmed = String(trimmed.dropLast(ext.count))
                break
            }
        }
        let dottedPattern = #"(?i)(?:^|[^a-z0-9])v?(\d+(?:\.\d+)+(?:[-.](?:alpha|beta|rc|pre|dev)[a-z0-9.]*)?)"#
        if let regex = try? NSRegularExpression(pattern: dottedPattern),
           let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let range = Range(match.range(at: 1), in: trimmed) {
            return String(trimmed[range])
        }
        let singlePattern = #"(?i)^v?(\d{1,5}(?:[-.](?:alpha|beta|rc|pre|dev)[a-z0-9.]*)?)$"#
        if let regex = try? NSRegularExpression(pattern: singlePattern),
           let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let range = Range(match.range(at: 1), in: trimmed) {
            return String(trimmed[range])
        }
        return nil
    }

    /// 识别滚动发布 Tag（如 latest / nightly / canary / continuous / dev / beta / rolling / main）
    nonisolated public static func isRollingReleaseTag(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return false
        }
        if extractVersionString(from: trimmed) != nil {
            return false
        }
        let rollingNames: Set<String> = [
            "latest", "nightly", "canary", "continuous", "dev", "beta", "rolling", "main", "master", "edge", "tip", "head"
        ]
        if rollingNames.contains(trimmed) {
            return true
        }
        return rollingNames.contains { trimmed.hasPrefix("\($0)-") || trimmed.hasSuffix("-\($0)") }
    }

    /// 滚动 Tag 更新判定：若远端发布时间比本地安装/学习时间晚超过 5 分钟，视为有新构建可更新
    private static func isRollingReleaseNewer(
        app: IPAMarketApp,
        installedDate: Date?,
        learnedMeta: LearnedGitHubRepoMetadata?
    ) -> Bool {
        let candidateTag = app.githubReleaseTag ?? app.version
        guard isRollingReleaseTag(candidateTag),
              let rawTS = app.updatedAt, rawTS > 0 else {
            return false
        }
        let remoteInterval: TimeInterval = rawTS > 10_000_000_000 ? TimeInterval(rawTS / 1000) : TimeInterval(rawTS)
        let remoteDate = Date(timeIntervalSince1970: remoteInterval)
        guard let localDate = learnedMeta?.updatedAt ?? installedDate else {
            return false
        }
        return remoteDate.timeIntervalSince(localDate) > 300
    }

    /// 解析完整版本段与预发布优先级（支持全段数字对比、带前缀 Tag、formal > rc > beta > alpha > dev）
    nonisolated private static func parseSemanticVersion(_ v: String) -> (nums: [Int], preRank: Int, preNums: [Int])? {
        guard let extracted = extractVersionString(from: v) else { return nil }
        let pattern = #"(?i)^(\d+(?:\.\d+)*)(?:[-.](alpha|beta|rc|pre|dev)([a-z0-9.]*))?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: extracted, range: NSRange(extracted.startIndex..., in: extracted)),
              let coreRange = Range(match.range(at: 1), in: extracted) else {
            return nil
        }
        let core = String(extracted[coreRange])
        let nums = core.split(separator: ".").map { Int($0) ?? 0 }
        guard !nums.isEmpty else { return nil }

        let preLabel: String? = Range(match.range(at: 2), in: extracted).map { String(extracted[$0]).lowercased() }
        let preSuffix: String = Range(match.range(at: 3), in: extracted).map { String(extracted[$0]) } ?? ""
        let preRank: Int
        switch preLabel {
        case nil: preRank = 4
        case "rc", "pre": preRank = 3
        case "beta": preRank = 2
        case "alpha": preRank = 1
        case "dev": preRank = 0
        default: preRank = 4
        }
        let preNums = preSuffix.split { !$0.isNumber }.compactMap { Int($0) }
        return (nums, preRank, preNums)
    }

    /// 对比版本高低：支持带前缀 Tag、全段数字比较与预发布优先级（无法解析为数字版本时返回 false，由滚动 Tag 逻辑兜底）
    nonisolated public static func isNewerVersion(market: String, local: String) -> Bool {
        let cleanM = market.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanL = local.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanM.isEmpty && !cleanL.isEmpty else { return false }
        guard let m = parseSemanticVersion(cleanM), let l = parseSemanticVersion(cleanL) else {
            return false
        }
        let maxCount = max(m.nums.count, l.nums.count)
        for i in 0..<maxCount {
            let mv = i < m.nums.count ? m.nums[i] : 0
            let lv = i < l.nums.count ? l.nums[i] : 0
            if mv != lv {
                return mv > lv
            }
        }
        if m.preRank != l.preRank {
            return m.preRank > l.preRank
        }
        let preCount = max(m.preNums.count, l.preNums.count)
        for i in 0..<preCount {
            let mv = i < m.preNums.count ? m.preNums[i] : 0
            let lv = i < l.preNums.count ? l.preNums[i] : 0
            if mv != lv {
                return mv > lv
            }
        }
        return false
    }
    
    public struct MarketSideloadedOwnerResolution {
        public let app: SideloadedApp
        public let route: SigningRoute
        public let appleID: String?
        public let expectedTeamID: String?
        public let bundleIDOverride: String?
        public let blockReason: String?
    }

    /// 收集全部匹配的桌面自签应用（兼容多账号同一应用并存、原始 Bundle ID、去团队后缀 ID、借壳记录及名称兜底），按活跃 → 需更新 → 当前账号 稳定排序
    public static func matchSideloadedApps(
        bundleID: String?,
        title: String,
        marketVersion: String? = nil,
        sideloadedApps: [SideloadedApp]? = nil,
        exactBundleIDOnly: Bool = false,
        strictTitleMatch: Bool = false
    ) -> [SideloadedApp] {
        let sApps = sideloadedApps ?? AutoSignManager.shared.sideloadedApps
        let cleanBundleId = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let normMarketBundleId = cleanBundleId.isEmpty ? "" : IPAParserService.stripAllTeamIDSuffixes(from: cleanBundleId).lowercased()
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanMarketVer = marketVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let activeEmailLower = AutoSignManager.shared.displayedActiveAppleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // 1. 优先精确匹配 bundleID / originalBundleID（借壳前的原始 ID）/ 去团队后缀 ID
        var matches: [SideloadedApp] = []
        if !cleanBundleId.isEmpty {
            matches = sApps.filter { item in
                let itemID = item.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if itemID == cleanBundleId { return true }
                if let orig = item.originalBundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   !orig.isEmpty,
                   (orig == cleanBundleId || IPAParserService.stripAllTeamIDSuffixes(from: orig).lowercased() == normMarketBundleId) {
                    return true
                }
                if !normMarketBundleId.isEmpty && IPAParserService.stripAllTeamIDSuffixes(from: itemID).lowercased() == normMarketBundleId {
                    return true
                }
                return false
            }
        }

        // 2. 兜底按应用名匹配（兼容旧版本借壳安装、尚未写入 originalBundleID 的应用）
        // exactBundleIDOnly 用于签名归属绑定等高风险场景，禁止名称前缀匹配跨应用误配（如 "Music" 误中 "Music-X"）
        if !exactBundleIDOnly && matches.isEmpty && !cleanTitle.isEmpty {
            matches = sApps.filter { item in
                let itemName = item.appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return titleMatches(marketTitle: cleanTitle, localName: itemName, strict: strictTitleMatch)
            }
        }

        guard matches.count > 1 else { return matches }

        // 预取归属账号匹配结果，避免排序比较器内反复解析续签归属（O(n log n) 次 Keychain/Vault 读取）
        var ownedByActiveByIndex: [Int: Bool] = [:]
        if !activeEmailLower.isEmpty {
            for (idx, item) in matches.enumerated() {
                let ownerEmail = AutoSignManager.shared.resolveRenewalOwner(for: item).email?
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                ownedByActiveByIndex[idx] = (ownerEmail == activeEmailLower)
            }
        }

        return matches.enumerated().sorted { lhs, rhs in
            let l = lhs.element
            let r = rhs.element
            if l.isInactive != r.isInactive {
                return !l.isInactive
            }
            if !cleanMarketVer.isEmpty {
                let lOutdated = isNewerVersion(market: cleanMarketVer, local: l.version)
                let rOutdated = isNewerVersion(market: cleanMarketVer, local: r.version)
                if lOutdated != rOutdated {
                    return lOutdated
                }
            }
            if !activeEmailLower.isEmpty {
                let lOwnedByActive = ownedByActiveByIndex[lhs.offset] ?? false
                let rOwnedByActive = ownedByActiveByIndex[rhs.offset] ?? false
                if lOwnedByActive != rOwnedByActive {
                    return lOwnedByActive
                }
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    public static func matchSideloadedApps(
        for app: IPAMarketApp,
        sideloadedApps: [SideloadedApp]? = nil
    ) -> [SideloadedApp] {
        matchSideloadedApps(
            bundleID: effectiveBundleID(for: app),
            title: app.title,
            marketVersion: app.version,
            sideloadedApps: sideloadedApps,
            strictTitleMatch: isGitHubStyleApp(app)
        )
    }

    public static func matchSideloadedApp(
        bundleID: String?,
        title: String,
        sideloadedApps: [SideloadedApp]? = nil
    ) -> SideloadedApp? {
        matchSideloadedApps(bundleID: bundleID, title: title, sideloadedApps: sideloadedApps).first
    }

    /// 在已安装的桌面自签列表中匹配对应的商店应用（兼容原始 Bundle ID、去团队后缀 ID、借壳记录的 originalBundleID 以及名称匹配）
    public static func matchSideloadedApp(
        for app: IPAMarketApp,
        sideloadedApps: [SideloadedApp]? = nil
    ) -> SideloadedApp? {
        matchSideloadedApps(for: app, sideloadedApps: sideloadedApps).first
    }

    /// 提取指定已安装桌面自签应用若为借壳安装时应透传的覆盖 Bundle ID
    public static func matchedSideloadedBundleID(
        for matched: SideloadedApp,
        marketBundleID: String?
    ) -> String? {
        guard !matched.isHostApp else { return nil }
        let installedID = matched.bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !installedID.isEmpty else { return nil }
        // 仅当存在借壳记录或实际已装 Bundle ID 与商店原始 ID 不一致时才透传覆盖 ID，避免影响常规安装
        let cleanMarketID = marketBundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let orig = matched.originalBundleID, !orig.isEmpty,
           orig.caseInsensitiveCompare(installedID) != .orderedSame {
            return installedID
        }
        if !cleanMarketID.isEmpty {
            let normInstalled = IPAParserService.stripAllTeamIDSuffixes(from: installedID).lowercased()
            let normMarket = IPAParserService.stripAllTeamIDSuffixes(from: cleanMarketID).lowercased()
            if normInstalled != normMarket {
                return installedID
            }
        }
        return nil
    }

    /// 返回商店应用在桌面自签中实际生效的 Bundle ID（若为借壳安装，返回借用的壳 Bundle ID，供商店一键更新原位覆盖）
    public static func matchedSideloadedBundleID(
        for app: IPAMarketApp,
        sideloadedApps: [SideloadedApp]? = nil,
        exactBundleIDOnly: Bool = false
    ) -> String? {
        let matched: SideloadedApp? = exactBundleIDOnly
            ? matchSideloadedApps(
                bundleID: effectiveBundleID(for: app),
                title: app.title,
                marketVersion: app.version,
                sideloadedApps: sideloadedApps,
                exactBundleIDOnly: true
            ).first
            : matchSideloadedApp(for: app, sideloadedApps: sideloadedApps)
        guard let matched else { return nil }
        return matchedSideloadedBundleID(for: matched, marketBundleID: app.bundleID)
    }

    /// 解析商店应用对应的已安装桌面自签实例的归属签名通道、Apple ID 与 Team ID（供一键更新原号原位覆盖）
    public static func matchedSideloadedInstallOwner(
        for app: IPAMarketApp,
        sideloadedApps: [SideloadedApp]? = nil,
        exactBundleIDOnly: Bool = false
    ) -> MarketSideloadedOwnerResolution? {
        let matched: SideloadedApp? = exactBundleIDOnly
            ? matchSideloadedApps(
                bundleID: effectiveBundleID(for: app),
                title: app.title,
                marketVersion: app.version,
                sideloadedApps: sideloadedApps,
                exactBundleIDOnly: true
            ).first
            : matchSideloadedApp(for: app, sideloadedApps: sideloadedApps)
        guard let matched else { return nil }
        let route = AutoSignManager.shared.signingRoute(for: matched)
        let bundleIDOverride = matchedSideloadedBundleID(for: matched, marketBundleID: app.bundleID)
        if route == .appleID {
            let owner = AutoSignManager.shared.resolveRenewalOwner(for: matched)
            return MarketSideloadedOwnerResolution(
                app: matched,
                route: .appleID,
                appleID: owner.email,
                expectedTeamID: owner.expectedTeamID,
                bundleIDOverride: bundleIDOverride,
                blockReason: owner.blockReason
            )
        }
        return MarketSideloadedOwnerResolution(
            app: matched,
            route: route,
            appleID: nil,
            expectedTeamID: nil,
            bundleIDOverride: bundleIDOverride,
            blockReason: nil
        )
    }

    /// 从 GitHub 相关 URL（含 api.github.com/repos、github.com、raw.githubusercontent.com 及反代前缀包装）提取小写 owner/repo
    nonisolated public static func extractGitHubRepoFullName(from rawURL: String?) -> String? {
        guard let trimmed = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        // 支持加速/反代前缀包装的 URL（如 https://proxy.example/https://api.github.com/repos/...）
        if let url = URL(string: trimmed), let host = url.host?.lowercased() {
            let comps = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
            if host == "api.github.com" {
                if comps.count >= 3 && comps[0].lowercased() == "repos" {
                    let owner = comps[1].lowercased()
                    var repo = comps[2].lowercased()
                    if repo.hasSuffix(".git") { repo = String(repo.dropLast(4)) }
                    return (!owner.isEmpty && !repo.isEmpty) ? "\(owner)/\(repo)" : nil
                }
                return nil
            }
            if host == "github.com"
                || host == "www.github.com"
                || host == "raw.githubusercontent.com"
                || host == "codeload.github.com"
                || host == "objects.githubusercontent.com" {
                guard comps.count >= 2 else { return nil }
                let owner = comps[0].lowercased()
                var repo = comps[1].lowercased()
                if repo.hasSuffix(".git") { repo = String(repo.dropLast(4)) }
                return (!owner.isEmpty && !repo.isEmpty) ? "\(owner)/\(repo)" : nil
            }
        }
        let lower = trimmed.lowercased()
        let markers = [
            "https://api.github.com/repos/",
            "http://api.github.com/repos/",
            "https://github.com/",
            "http://github.com/",
            "https://www.github.com/",
            "http://www.github.com/",
            "https://raw.githubusercontent.com/"
        ]
        for marker in markers {
            if let range = lower.range(of: marker), range.lowerBound > lower.startIndex {
                let embedded = String(trimmed[range.lowerBound...])
                return extractGitHubRepoFullName(from: embedded)
            }
        }
        return nil
    }

    private static func pluginNormalizedToken(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return String(lower.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// 剥离 .gnoixplugin 扩展名及常见尾部版本号/架构后缀，生成精确候选 token 集合
    private static func pluginBaseStemTokens(from raw: String) -> Set<String> {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasSuffix(".gnoixplugin") {
            name = String(name.dropLast(".gnoixplugin".count))
        }
        // 剥离常见架构后缀与版本号后缀（如 -v1.2.3 / _1.2.3 / -1.2.3-arm64 / -universal / -ios）
        name = name.replacingOccurrences(
            of: #"[-_ ](?:arm64e?|x86_64|universal|ios\d*)$"#,
            with: "",
            options: .regularExpression
        )
        name = name.replacingOccurrences(
            of: #"[-_ ]v?\d+(?:\.\d+)*(?:[-_][a-z0-9]+)*$"#,
            with: "",
            options: .regularExpression
        )
        name = name.replacingOccurrences(
            of: #"[-_ ](?:arm64e?|x86_64|universal|ios\d*)$"#,
            with: "",
            options: .regularExpression
        )
        let norm = pluginNormalizedToken(name)
        var tokens = Set<String>()
        func addVariants(_ value: String) {
            guard !value.isEmpty else { return }
            tokens.insert(value)
            if value.hasSuffix("plugin") && value.count > "plugin".count {
                tokens.insert(String(value.dropLast("plugin".count)))
            }
            if value.hasPrefix("gnoix") && value.count > "gnoix".count {
                let withoutPrefix = String(value.dropFirst("gnoix".count))
                tokens.insert(withoutPrefix)
                if withoutPrefix.hasSuffix("plugin") && withoutPrefix.count > "plugin".count {
                    tokens.insert(String(withoutPrefix.dropLast("plugin".count)))
                }
            }
        }
        addVariants(norm)
        return tokens
    }

    private static func pluginRecordMatchesTokens(_ rec: GnoixPluginRecord, candidates: Set<String>) -> Bool {
        guard !candidates.isEmpty else { return false }
        let recID = pluginNormalizedToken(rec.id)
        let recName = pluginNormalizedToken(rec.name)
        let dirToken = pluginNormalizedToken(rec.directory.lastPathComponent)
        let dirStemTokens = pluginBaseStemTokens(from: rec.directory.lastPathComponent)
        let entryToken = pluginNormalizedToken(rec.entryClass)
        let entryStripped = entryToken.hasPrefix("gnoix") ? String(entryToken.dropFirst("gnoix".count)) : entryToken
        let entryCore = entryStripped.hasSuffix("plugin") ? String(entryStripped.dropLast("plugin".count)) : entryStripped
        return candidates.contains(recID)
            || candidates.contains(recName)
            || candidates.contains(dirToken)
            || !dirStemTokens.isDisjoint(with: candidates)
            || (!entryCore.isEmpty && candidates.contains(entryCore))
    }

    /// 在已安装的 Gnoix 插件中按可信来源与身份匹配商店中的 .gnoixplugin 资产（严禁跨已知仓库盲猜同名插件）
    public static func matchedInstalledPlugin(
        for app: IPAMarketApp,
        pluginRecords: [GnoixPluginRecord]? = nil
    ) -> GnoixPluginRecord? {
        guard app.isGnoixPluginAsset else { return nil }
        let records = pluginRecords ?? ModulePluginLoader.shared.records
        guard !records.isEmpty else { return nil }

        // 1. 强身份：已从该 (owner/repo + assetName) 实际安装并学习到的 gnoix.plugin.<id>
        let eff = effectiveBundleID(for: app)
        if eff.hasPrefix("gnoix.plugin.") {
            let learnedID = String(eff.dropFirst("gnoix.plugin.".count))
            if let hit = records.first(where: { $0.id.lowercased() == learnedID }) {
                return hit
            }
        }

        // 确定目标 GitHub 仓库（优先字段，其次从下载直链解析）
        let targetRepoLower: String? = {
            if let rawRepo = app.githubRepoFullName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawRepo.isEmpty {
                return rawRepo.lowercased()
            }
            return extractGitHubRepoFullName(from: app.rawDownloadURLString)
        }()

        let assetTokens = app.pluginAssetStem.map { pluginBaseStemTokens(from: $0) } ?? Set<String>()

        // 2. 非 GitHub 源：按显式 bundleID（非 org.github.* 占位符）或同域名 updateURL 精确匹配
        guard let repoLower = targetRepoLower else {
            if let rawBundleID = app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !rawBundleID.isEmpty,
               !rawBundleID.hasPrefix("org.github.") {
                let candidateID = rawBundleID.hasPrefix("gnoix.plugin.")
                    ? String(rawBundleID.dropFirst("gnoix.plugin.".count))
                    : rawBundleID
                if let hit = records.first(where: { $0.id.lowercased() == candidateID }) {
                    return hit
                }
            }
            if let rawURL = app.rawDownloadURLString,
               let host = URL(string: rawURL)?.host?.lowercased(),
               !host.isEmpty {
                let sameHostPlugins = records.filter { rec in
                    guard let uRaw = rec.updateURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                          let uHost = URL(string: uRaw)?.host?.lowercased() else {
                        return false
                    }
                    return uHost == host
                }
                if !sameHostPlugins.isEmpty {
                    let tokens = !assetTokens.isEmpty ? assetTokens : pluginBaseStemTokens(from: app.title)
                    if let hit = sameHostPlugins.first(where: { pluginRecordMatchesTokens($0, candidates: tokens) }) {
                        return hit
                    }
                }
            }
            return nil
        }

        let repoParts = repoLower.split(separator: "/", maxSplits: 1).map(String.init)
        let repoOwner = repoParts.count == 2 ? repoParts[0] : ""
        let repoName = repoParts.count == 2 ? repoParts[1] : ""
        let repoNameTokens = repoName.isEmpty ? Set<String>() : pluginBaseStemTokens(from: repoName)

        // 3. 强来源：本地已安装插件自身声明的 updateURL 明确指向同一 GitHub 仓库（含 api.github.com/repos 格式）
        let sameRepoPlugins = records.filter { extractGitHubRepoFullName(from: $0.updateURL) == repoLower }
        if !sameRepoPlugins.isEmpty {
            if !assetTokens.isEmpty,
               let hit = sameRepoPlugins.first(where: { pluginRecordMatchesTokens($0, candidates: assetTokens) }) {
                return hit
            }
            // 单插件仓库安全兜底：仅当同仓库仅装 1 个插件，且仓库名匹配该插件或当前 Release 标题等于仓库名（单资产发布）时命中
            if sameRepoPlugins.count == 1 {
                let candidate = sameRepoPlugins[0]
                let repoMatchesRecord = !repoNameTokens.isEmpty && pluginRecordMatchesTokens(candidate, candidates: repoNameTokens)
                let isSingleAssetReleaseTitle = !repoName.isEmpty
                    && app.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == repoName
                if repoMatchesRecord || isSingleAssetReleaseTitle {
                    return candidate
                }
            }
        }

        // 4. 同作者 / 归属 ID 兜底：严禁匹配 updateURL 明确指向其它 GitHub 仓库的插件
        let ownerNorm = pluginNormalizedToken(repoOwner)
        let fallbackTokens = !assetTokens.isEmpty ? assetTokens : repoNameTokens
        guard !ownerNorm.isEmpty, !fallbackTokens.isEmpty else { return nil }
        return records.first { rec in
            if let existingRepo = extractGitHubRepoFullName(from: rec.updateURL), existingRepo != repoLower {
                return false
            }
            let authorNorm = rec.author.map { pluginNormalizedToken($0) } ?? ""
            let idSegments = rec.id.lowercased().split(separator: ".").map(String.init)
            let ownerMatches = (!authorNorm.isEmpty && authorNorm == ownerNorm)
                || (repoOwner.count >= 3 && idSegments.contains(repoOwner))
            guard ownerMatches else { return false }
            return pluginRecordMatchesTokens(rec, candidates: fallbackTokens)
                || (!repoNameTokens.isEmpty && pluginRecordMatchesTokens(rec, candidates: repoNameTokens))
        }
    }

    /// 检测商店应用的本地安装与更新状态
    public static func checkInstallStatus(
        for app: IPAMarketApp,
        containerApps: [ContainerAppItem]? = nil,
        sideloadedApps: [SideloadedApp]? = nil,
        installedPlugins: [GnoixPluginRecord]? = nil
    ) -> MarketAppInstallStatus {
        let marketVersion = app.version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let learnedMeta = GitHubRepoSubscriptionManager.shared.resolvedLearnedMetadata(for: app)

        // 0. Gnoix 插件资产优先按插件注册表匹配
        if app.isGnoixPluginAsset {
            guard let record = matchedInstalledPlugin(for: app, pluginRecords: installedPlugins) else {
                return .notInstalled
            }
            let hasSemverUpdate = !marketVersion.isEmpty && PluginUpdateService.isVersionNewer(marketVersion, than: record.version)
            let hasRollingUpdate = !hasSemverUpdate && isRollingReleaseNewer(app: app, installedDate: nil, learnedMeta: learnedMeta)
            if hasSemverUpdate || hasRollingUpdate {
                let displayLatest = marketVersion.isEmpty ? (app.githubReleaseTag ?? "新版") : marketVersion
                return .updateAvailable(installedVersion: record.version, latestVersion: displayLatest, destination: .plugin)
            }
            return .installed(version: record.version, destination: .plugin)
        }

        let cApps = containerApps ?? GnoixContainerManager.shared.installedApps
        let sApps = sideloadedApps ?? AutoSignManager.shared.sideloadedApps
        
        let cleanBundleId = effectiveBundleID(for: app)
        let cleanTitle = app.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let strictTitle = isGitHubStyleApp(app)
        
        // 1. 优先在沙盒容器中匹配
        if let containerApp = cApps.first(where: { item in
            if !cleanBundleId.isEmpty, item.bundleId.lowercased() == cleanBundleId {
                return true
            }
            let itemName = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return titleMatches(marketTitle: cleanTitle, localName: itemName, strict: strictTitle)
        }) {
            let localVer = containerApp.version
            let hasSemverUpdate = !marketVersion.isEmpty && isNewerVersion(market: marketVersion, local: localVer)
            let hasRollingUpdate = !hasSemverUpdate && isRollingReleaseNewer(app: app, installedDate: containerApp.installedDate, learnedMeta: learnedMeta)
            if hasSemverUpdate || hasRollingUpdate {
                let displayLatest = marketVersion.isEmpty ? (app.githubReleaseTag ?? "新版") : marketVersion
                return .updateAvailable(installedVersion: localVer, latestVersion: displayLatest, destination: .sandbox)
            } else {
                return .installed(version: localVer, destination: .sandbox)
            }
        }
        
        // 2. 其次在桌面自签应用中匹配（含借壳安装）
        if let sideloadedApp = matchSideloadedApp(for: app, sideloadedApps: sApps) {
            let localVer = sideloadedApp.version
            let hasSemverUpdate = !marketVersion.isEmpty && isNewerVersion(market: marketVersion, local: localVer)
            let hasRollingUpdate = !hasSemverUpdate && isRollingReleaseNewer(app: app, installedDate: sideloadedApp.installedDate, learnedMeta: learnedMeta)
            if hasSemverUpdate || hasRollingUpdate {
                let displayLatest = marketVersion.isEmpty ? (app.githubReleaseTag ?? "新版") : marketVersion
                return .updateAvailable(installedVersion: localVer, latestVersion: displayLatest, destination: .springboard)
            } else {
                return .installed(version: localVer, destination: .springboard)
            }
        }
        
        return .notInstalled
    }

    /// 批量构建商店应用安装状态映射与可更新应用列表（O(N+M) 哈希索引，避免在 SwiftUI body 中对每行做 O(N×M) 线性扫描）
    public static func computeInstallStatusSnapshot(
        for apps: [IPAMarketApp],
        containerApps: [ContainerAppItem],
        sideloadedApps: [SideloadedApp],
        installedPlugins: [GnoixPluginRecord]? = nil
    ) -> (statusByAppID: [Int: MarketAppInstallStatus], updatableApps: [IPAMarketApp]) {
        guard !apps.isEmpty else { return ([:], []) }
        let pluginRecords = installedPlugins ?? ModulePluginLoader.shared.records

        // 1. 预建沙盒容器查找表
        var containerByBundleID: [String: ContainerAppItem] = [:]
        containerByBundleID.reserveCapacity(containerApps.count)
        var containerNameList: [(lowerName: String, item: ContainerAppItem)] = []
        containerNameList.reserveCapacity(containerApps.count)
        for item in containerApps {
            let lowerBID = item.bundleId.lowercased()
            if containerByBundleID[lowerBID] == nil {
                containerByBundleID[lowerBID] = item
            }
            let lowerName = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !lowerName.isEmpty {
                containerNameList.append((lowerName, item))
            }
        }

        // 2. 预建桌面自签查找表（一次性计算规范化 Bundle ID，避免重复调用 stripAllTeamIDSuffixes）
        var sideloadByExactID: [String: [Int]] = [:]
        var sideloadByNormID: [String: [Int]] = [:]
        var sideloadNames: [(lowerName: String, index: Int)] = []
        sideloadNames.reserveCapacity(sideloadedApps.count)
        for (idx, item) in sideloadedApps.enumerated() {
            let lowerID = item.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !lowerID.isEmpty {
                sideloadByExactID[lowerID, default: []].append(idx)
                let normID = IPAParserService.stripAllTeamIDSuffixes(from: lowerID).lowercased()
                if !normID.isEmpty {
                    sideloadByNormID[normID, default: []].append(idx)
                }
            }
            if let orig = item.originalBundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !orig.isEmpty {
                if orig != lowerID {
                    sideloadByExactID[orig, default: []].append(idx)
                }
                let normOrig = IPAParserService.stripAllTeamIDSuffixes(from: orig).lowercased()
                if !normOrig.isEmpty, !(sideloadByNormID[normOrig]?.contains(idx) ?? false) {
                    sideloadByNormID[normOrig, default: []].append(idx)
                }
            }
            let lowerName = item.appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !lowerName.isEmpty {
                sideloadNames.append((lowerName, idx))
            }
        }

        let activeEmailLower = AutoSignManager.shared.displayedActiveAppleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var statusByAppID: [Int: MarketAppInstallStatus] = [:]
        statusByAppID.reserveCapacity(apps.count)
        var updatableApps: [IPAMarketApp] = []
        var updatableIndexByTargetKey: [String: Int] = [:]

        func recordUpdatable(targetKey: String, candidate: IPAMarketApp) {
            if let existingIdx = updatableIndexByTargetKey[targetKey] {
                updatableApps[existingIdx] = MarketAppDeduplicator.mergePair(
                    existing: updatableApps[existingIdx],
                    candidate: candidate
                )
            } else {
                updatableIndexByTargetKey[targetKey] = updatableApps.count
                updatableApps.append(candidate)
            }
        }

        for app in apps {
            let cleanBundleId = effectiveBundleID(for: app)
            let cleanTitle = app.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let strictTitle = isGitHubStyleApp(app)
            let marketVersion = app.version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let learnedMeta = GitHubRepoSubscriptionManager.shared.resolvedLearnedMetadata(for: app)

            // 0. Gnoix 插件资产匹配本地插件列表
            if app.isGnoixPluginAsset {
                if let record = matchedInstalledPlugin(for: app, pluginRecords: pluginRecords) {
                    let hasSemverUpdate = !marketVersion.isEmpty && PluginUpdateService.isVersionNewer(marketVersion, than: record.version)
                    let hasRollingUpdate = !hasSemverUpdate && isRollingReleaseNewer(app: app, installedDate: nil, learnedMeta: learnedMeta)
                    if hasSemverUpdate || hasRollingUpdate {
                        let displayLatest = marketVersion.isEmpty ? (app.githubReleaseTag ?? "新版") : marketVersion
                        statusByAppID[app.id] = .updateAvailable(installedVersion: record.version, latestVersion: displayLatest, destination: .plugin)
                        recordUpdatable(targetKey: "plugin:\(record.id.lowercased())", candidate: app)
                    } else {
                        statusByAppID[app.id] = .installed(version: record.version, destination: .plugin)
                    }
                } else {
                    statusByAppID[app.id] = .notInstalled
                }
                continue
            }

            // 优先匹配沙盒容器
            var matchedContainer: ContainerAppItem? = nil
            if !cleanBundleId.isEmpty {
                matchedContainer = containerByBundleID[cleanBundleId]
            }
            if matchedContainer == nil && !cleanTitle.isEmpty {
                matchedContainer = containerNameList.first(where: {
                    titleMatches(marketTitle: cleanTitle, localName: $0.lowerName, strict: strictTitle)
                })?.item
            }
            if let containerApp = matchedContainer {
                let localVer = containerApp.version
                let hasSemverUpdate = !marketVersion.isEmpty && isNewerVersion(market: marketVersion, local: localVer)
                let hasRollingUpdate = !hasSemverUpdate && isRollingReleaseNewer(app: app, installedDate: containerApp.installedDate, learnedMeta: learnedMeta)
                if hasSemverUpdate || hasRollingUpdate {
                    let displayLatest = marketVersion.isEmpty ? (app.githubReleaseTag ?? "新版") : marketVersion
                    statusByAppID[app.id] = .updateAvailable(installedVersion: localVer, latestVersion: displayLatest, destination: .sandbox)
                    recordUpdatable(targetKey: "sandbox:\(containerApp.id)", candidate: app)
                } else {
                    statusByAppID[app.id] = .installed(version: localVer, destination: .sandbox)
                }
                continue
            }

            // 其次匹配桌面自签应用
            var candidateIndices: [Int] = []
            if !cleanBundleId.isEmpty {
                var seen = Set<Int>()
                if let exact = sideloadByExactID[cleanBundleId] {
                    for i in exact where seen.insert(i).inserted { candidateIndices.append(i) }
                }
                let normMarketID = IPAParserService.stripAllTeamIDSuffixes(from: cleanBundleId).lowercased()
                if let norm = sideloadByNormID[normMarketID] {
                    for i in norm where seen.insert(i).inserted { candidateIndices.append(i) }
                }
            }
            if candidateIndices.isEmpty && !cleanTitle.isEmpty {
                for entry in sideloadNames where titleMatches(marketTitle: cleanTitle, localName: entry.lowerName, strict: strictTitle) {
                    candidateIndices.append(entry.index)
                }
            }

            let matchedSideload: SideloadedApp?
            if candidateIndices.isEmpty {
                matchedSideload = nil
            } else if candidateIndices.count == 1 {
                matchedSideload = sideloadedApps[candidateIndices[0]]
            } else {
                var ownedByActiveByIndex: [Int: Bool] = [:]
                if !activeEmailLower.isEmpty {
                    for i in candidateIndices {
                        let ownerEmail = AutoSignManager.shared.resolveRenewalOwner(for: sideloadedApps[i]).email?
                            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        ownedByActiveByIndex[i] = (ownerEmail == activeEmailLower)
                    }
                }
                let sorted = candidateIndices.sorted { lhsIdx, rhsIdx in
                    let l = sideloadedApps[lhsIdx]
                    let r = sideloadedApps[rhsIdx]
                    if l.isInactive != r.isInactive {
                        return !l.isInactive
                    }
                    if !marketVersion.isEmpty {
                        let lOutdated = isNewerVersion(market: marketVersion, local: l.version)
                        let rOutdated = isNewerVersion(market: marketVersion, local: r.version)
                        if lOutdated != rOutdated {
                            return lOutdated
                        }
                    }
                    if !activeEmailLower.isEmpty {
                        let lOwned = ownedByActiveByIndex[lhsIdx] ?? false
                        let rOwned = ownedByActiveByIndex[rhsIdx] ?? false
                        if lOwned != rOwned {
                            return lOwned
                        }
                    }
                    return lhsIdx < rhsIdx
                }
                matchedSideload = sideloadedApps[sorted[0]]
            }

            if let sideloadedApp = matchedSideload {
                let localVer = sideloadedApp.version
                let hasSemverUpdate = !marketVersion.isEmpty && isNewerVersion(market: marketVersion, local: localVer)
                let hasRollingUpdate = !hasSemverUpdate && isRollingReleaseNewer(app: app, installedDate: sideloadedApp.installedDate, learnedMeta: learnedMeta)
                if hasSemverUpdate || hasRollingUpdate {
                    let displayLatest = marketVersion.isEmpty ? (app.githubReleaseTag ?? "新版") : marketVersion
                    statusByAppID[app.id] = .updateAvailable(installedVersion: localVer, latestVersion: displayLatest, destination: .springboard)
                    recordUpdatable(targetKey: "springboard:\(sideloadedApp.bundleID.lowercased())", candidate: app)
                } else {
                    statusByAppID[app.id] = .installed(version: localVer, destination: .springboard)
                }
            } else {
                statusByAppID[app.id] = .notInstalled
            }
        }

        return (statusByAppID, updatableApps)
    }
    
    /// 筛选出当前商店应用列表中有本地更新的应用
    public static func filterAppsWithUpdate(
        from apps: [IPAMarketApp],
        containerApps: [ContainerAppItem]? = nil,
        sideloadedApps: [SideloadedApp]? = nil
    ) -> [IPAMarketApp] {
        let cApps = containerApps ?? GnoixContainerManager.shared.installedApps
        let sApps = sideloadedApps ?? AutoSignManager.shared.sideloadedApps
        return apps.filter { app in
            let status = checkInstallStatus(for: app, containerApps: cApps, sideloadedApps: sApps)
            return status.hasUpdate
        }
    }

    /// 一次性计算当前本地已安装应用中“有商店新版可更新”的容器 ID 集合与桌面自签 Bundle ID 集合
    public static func updatableAppIDs(
        from apps: [IPAMarketApp],
        containerApps: [ContainerAppItem]? = nil,
        sideloadedApps: [SideloadedApp]? = nil
    ) -> (containerIDs: Set<String>, sideloadedBundleIDs: Set<String>) {
        let cApps = containerApps ?? GnoixContainerManager.shared.installedApps
        let sApps = sideloadedApps ?? AutoSignManager.shared.sideloadedApps
        var containerIDs = Set<String>()
        var sideloadedBundleIDs = Set<String>()

        for app in apps {
            let marketVersion = app.version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !marketVersion.isEmpty else { continue }

            let cleanBundleId = effectiveBundleID(for: app)
            let cleanTitle = app.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let strictTitle = isGitHubStyleApp(app)

            if let containerApp = cApps.first(where: { item in
                if !cleanBundleId.isEmpty, item.bundleId.lowercased() == cleanBundleId {
                    return true
                }
                let itemName = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return titleMatches(marketTitle: cleanTitle, localName: itemName, strict: strictTitle)
            }) {
                if isNewerVersion(market: marketVersion, local: containerApp.version) {
                    containerIDs.insert(containerApp.id)
                }
                continue
            }

            for sideloadedApp in matchSideloadedApps(for: app, sideloadedApps: sApps) {
                if isNewerVersion(market: marketVersion, local: sideloadedApp.version) {
                    sideloadedBundleIDs.insert(sideloadedApp.bundleID)
                }
            }
        }

        return (containerIDs, sideloadedBundleIDs)
    }
}

// MARK: - 跨源分层规范身份键去重与择优合并引擎（非 MainActor，可在后台聚合线程直接调用）

public enum MarketAppDeduplicator {
    private static func sourcePriority(for app: IPAMarketApp) -> Int {
        if app.sourceID == MarketSourceManager.builtinGitHubSubscriptionID {
            return 3
        }
        if app.sourceID == MarketSourceManager.builtinHiWikiID
            || app.sourceName.localizedCaseInsensitiveContains("github store") {
            return 2
        }
        return 1
    }

    private static func normalizedTitle(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return String(lower.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func assetBaseStem(for app: IPAMarketApp) -> String {
        var raw = app.githubAssetName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if raw.isEmpty,
           let urlStr = (app.customDownloadURL ?? app.downloadUrl)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let url = URL(string: urlStr) {
            raw = url.lastPathComponent
        }
        if raw.isEmpty {
            raw = app.title
        }
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for ext in [".gnoixplugin", ".ipa"] {
            if name.hasSuffix(ext) {
                name = String(name.dropLast(ext.count))
                break
            }
        }
        name = name.replacingOccurrences(
            of: #"[-_ ](?:arm64e?|x86_64|universal|ios\d*)$"#,
            with: "",
            options: .regularExpression
        )
        name = name.replacingOccurrences(
            of: #"[-_ ]v?\d+(?:\.\d+)*(?:[-_][a-z0-9]+)*$"#,
            with: "",
            options: .regularExpression
        )
        return normalizedTitle(name)
    }

    private static func resolvedRepoFullName(for app: IPAMarketApp) -> String? {
        if let rawRepo = app.githubRepoFullName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawRepo.isEmpty {
            return rawRepo.lowercased()
        }
        if let fromPlaceholder = GitHubRepoSubscriptionManager.repoFullName(fromGitHubPlaceholderBundleID: app.bundleID) {
            return fromPlaceholder.lowercased()
        }
        if let fromURL = MarketAppInstallHelper.extractGitHubRepoFullName(from: app.customDownloadURL ?? app.downloadUrl) {
            return fromURL.lowercased()
        }
        return nil
    }

    private static func realNormalizedBundleID(for app: IPAMarketApp, learnedBundleID: String?) -> String? {
        let candidate = (learnedBundleID?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? (app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        guard let raw = candidate?.lowercased(),
              !raw.isEmpty,
              !raw.hasPrefix("org.github.") else {
            return nil
        }
        let stripped = IPAParserService.stripAllTeamIDSuffixes(from: raw).lowercased()
        return stripped.isEmpty ? nil : stripped
    }

    private static func canonicalKeys(
        for app: IPAMarketApp,
        learnedBundleID: String?,
        multiAssetRepoKeys: Set<String>
    ) -> [String] {
        let repoLower = resolvedRepoFullName(for: app)
        let normBID = realNormalizedBundleID(for: app, learnedBundleID: learnedBundleID)
        let stem = assetBaseStem(for: app)

        // 1. 插件严格按来源 + 资产主干判重（不同仓库的同名插件绝不误合并）
        if app.isGnoixPluginAsset {
            if let repoLower {
                let idPart = stem.isEmpty ? normalizedTitle(app.title) : stem
                return ["plugin:repo:\(repoLower)::stem:\(idPart)"]
            }
            let host = (app.customDownloadURL ?? app.downloadUrl)
                .flatMap { URL(string: $0)?.host?.lowercased() } ?? app.sourceID.lowercased()
            let idPart = normBID ?? (stem.isEmpty ? normalizedTitle(app.title) : stem)
            return ["plugin:host:\(host)::id:\(idPart)"]
        }

        // 2. 应用采用多键联合索引（真实 Bundle ID + 归一化 GitHub 仓库），实现跨源互通去重
        var keys: [String] = []
        if let normBID {
            keys.append("app:bid:\(normBID)")
        }
        if let repoLower {
            let sourceRepoKey = "\(app.sourceID)::\(repoLower)"
            if multiAssetRepoKeys.contains(sourceRepoKey), !stem.isEmpty {
                keys.append("app:repo:\(repoLower)::stem:\(stem)")
            } else {
                keys.append("app:repo:\(repoLower)")
            }
        }
        if keys.isEmpty && repoLower == nil {
            let nt = normalizedTitle(app.title)
            if !nt.isEmpty {
                keys.append("app:title:\(nt)")
            }
        }
        return keys
    }

    /// 择优合并两条指向同一规范身份的商店条目：版本更高 > 源优先级更高 > 更新时间更新 > 体积更大；并补齐缺失元数据
    public static func mergePair(existing: IPAMarketApp, candidate: IPAMarketApp) -> IPAMarketApp {
        let ev = existing.version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cv = candidate.version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let candidateIsNewer: Bool
        let existingIsNewer: Bool
        if existing.isGnoixPluginAsset || candidate.isGnoixPluginAsset {
            candidateIsNewer = !cv.isEmpty && !ev.isEmpty && PluginUpdateService.isVersionNewer(cv, than: ev)
            existingIsNewer = !ev.isEmpty && !cv.isEmpty && PluginUpdateService.isVersionNewer(ev, than: cv)
        } else {
            candidateIsNewer = !cv.isEmpty && !ev.isEmpty && MarketAppInstallHelper.isNewerVersion(market: cv, local: ev)
            existingIsNewer = !ev.isEmpty && !cv.isEmpty && MarketAppInstallHelper.isNewerVersion(market: ev, local: cv)
        }

        let pickCandidate: Bool
        if candidateIsNewer != existingIsNewer {
            pickCandidate = candidateIsNewer
        } else {
            let ep = sourcePriority(for: existing)
            let cp = sourcePriority(for: candidate)
            if cp != ep {
                pickCandidate = cp > ep
            } else if (candidate.updatedAt ?? 0) != (existing.updatedAt ?? 0) {
                pickCandidate = (candidate.updatedAt ?? 0) > (existing.updatedAt ?? 0)
            } else if cv.isEmpty != ev.isEmpty {
                pickCandidate = !cv.isEmpty
            } else {
                pickCandidate = candidate.size > existing.size
            }
        }

        var winner = pickCandidate ? candidate : existing
        let loser = pickCandidate ? existing : candidate

        // 从被合并条目补齐缺失元数据
        if winner.size <= 0 && loser.size > 0 {
            winner.size = loser.size
        }
        if (winner.coverUrl?.isEmpty ?? true), let lc = loser.coverUrl, !lc.isEmpty {
            winner.coverUrl = lc
        }
        if (winner.cover?.isEmpty ?? true), let lc = loser.cover, !lc.isEmpty {
            winner.cover = lc
        }
        let winnerBID = winner.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let loserBID = loser.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if (winnerBID.isEmpty || winnerBID.lowercased().hasPrefix("org.github."))
            && !loserBID.isEmpty && !loserBID.lowercased().hasPrefix("org.github.") {
            winner.bundleID = loser.bundleID
        }
        if (winner.githubRepoFullName?.isEmpty ?? true), let lr = loser.githubRepoFullName, !lr.isEmpty {
            winner.githubRepoFullName = lr
        }
        return winner
    }

    /// 跨源聚合去重：将来自不同源的同一应用/插件合并为单条最优记录
    public static func deduplicateCrossSource(
        _ apps: [IPAMarketApp],
        resolvedBundleIDs: [Int: String] = [:]
    ) -> [IPAMarketApp] {
        guard apps.count > 1 else { return apps }

        // 先统计每个源内同一 GitHub 仓库出现的资产数，防止同源多变体 IPA（如 UTM / UTM-SE）误合并
        var countsBySourceRepo: [String: Int] = [:]
        for app in apps where !app.isGnoixPluginAsset {
            if let repoLower = resolvedRepoFullName(for: app) {
                countsBySourceRepo["\(app.sourceID)::\(repoLower)", default: 0] += 1
            }
        }
        let multiAssetRepoKeys = Set(countsBySourceRepo.compactMap { $0.value > 1 ? $0.key : nil })

        var result: [IPAMarketApp] = []
        result.reserveCapacity(apps.count)
        var groupIndexByKey: [String: Int] = [:]

        for app in apps {
            let keys = canonicalKeys(
                for: app,
                learnedBundleID: resolvedBundleIDs[app.id],
                multiAssetRepoKeys: multiAssetRepoKeys
            )
            if let matchedIdx = keys.compactMap({ groupIndexByKey[$0] }).first {
                result[matchedIdx] = mergePair(existing: result[matchedIdx], candidate: app)
                for k in keys {
                    groupIndexByKey[k] = matchedIdx
                }
            } else {
                let newIdx = result.count
                result.append(app)
                for k in keys {
                    groupIndexByKey[k] = newIdx
                }
            }
        }

        return result
    }
}
