//
//  HiWikiMarketHelper.swift
//  Gnoix
//
//  HiWiki (git.hiwiki.org) GitHub 开源精选应用平台实时网络解析引擎
//

import Foundation

public enum HiWikiMarketHelper {
    
    public static let defaultBaseURL = "https://git.hiwiki.org"
    public static let defaultIOSPayloadURL = "https://git.hiwiki.org/zh-CN/platform/ios/_payload.json"
    
    /// 独立会话配置，避免与全局共享池产生冲突或阻塞
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = false
        config.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1 GnoixStore/1.0",
            "Accept": "application/json, text/plain, */*",
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"
        ]
        return URLSession(configuration: config)
    }()
    
    /// 判断是否为 HiWiki 源链接
    public static func isHiWikiURL(_ urlString: String) -> Bool {
        let clean = urlString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return clean.contains("git.hiwiki.org") || clean == "builtin_hiwiki"
    }
    
    /// 从 Nuxt devalue 数组中根据索引安全获取字符串
    private static func resolveString(at indexOrValue: Any?, in pool: [Any]) -> String? {
        if let str = indexOrValue as? String {
            return str
        }
        if let idx = indexOrValue as? Int, idx >= 0, idx < pool.count {
            return pool[idx] as? String
        }
        return nil
    }
    
    /// 从 Nuxt devalue 数组中根据索引安全获取整数
    private static func resolveInt(at indexOrValue: Any?, in pool: [Any]) -> Int? {
        if let val = indexOrValue as? Int {
            if val >= 0 && val < pool.count, let direct = pool[val] as? Int {
                return direct
            }
            return val
        }
        return nil
    }
    
    /// 实时从远端请求并解析 HiWiki iOS 平台的开源应用列表 (具备自动容错与重试机制)
    public static func fetchHiWikiApps(sourceID: String, sourceName: String) async throws -> [IPAMarketApp] {
        guard let url = URL(string: defaultIOSPayloadURL) else {
            throw URLError(.badURL)
        }
        
        var fetchedData: Data? = nil
        var lastError: Error? = nil
        
        // 自动重试机制 (最多 3 次，应对弱网握手重置)
        for attempt in 1...3 {
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = 20
                let (data, response) = try await session.data(for: request)
                if let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) {
                    fetchedData = data
                    break
                } else {
                    lastError = URLError(.badServerResponse)
                }
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    throw error
                }
                lastError = error
                if attempt < 3 {
                    try? await Task.sleep(nanoseconds: UInt64(400_000_000 * attempt))
                }
            }
        }
        
        guard let data = fetchedData else {
            throw lastError ?? URLError(.cannotConnectToHost)
        }
        
        guard let pool = try JSONSerialization.jsonObject(with: data) as? [Any] else {
            throw URLError(.cannotParseResponse)
        }
        
        // 查找 rows 数组索引
        var rowsIndexArray: [Int] = []
        for item in pool {
            if let dict = item as? [String: Any],
               let rowsVal = dict["rows"] as? Int,
               rowsVal >= 0, rowsVal < pool.count,
               let idxList = pool[rowsVal] as? [Int] {
                rowsIndexArray = idxList
                break
            }
        }
        
        if rowsIndexArray.isEmpty {
            throw NSError(domain: "HiWikiMarketHelper", code: 404, userInfo: [NSLocalizedDescriptionKey: "未能从 HiWiki 响应中找到应用列表"])
        }
        
        var apps: [IPAMarketApp] = []
        
        for rowIndex in rowsIndexArray {
            guard rowIndex >= 0, rowIndex < pool.count,
                  let rowDict = pool[rowIndex] as? [String: Any] else {
                continue
            }
            
            guard let owner = resolveString(at: rowDict["owner"], in: pool),
                  let repo = resolveString(at: rowDict["repo"], in: pool),
                  !owner.isEmpty, !repo.isEmpty else {
                continue
            }
            
            let latestTag = resolveString(at: rowDict["latestTag"], in: pool) ?? "latest"
            let desc = resolveString(at: rowDict["description"], in: pool) ?? "GitHub 开源高质量项目"
            let rawCategory = resolveString(at: rowDict["category"], in: pool) ?? "tools"
            let lastReleaseTime = resolveString(at: rowDict["lastReleaseTime"], in: pool)
            
            // 获取所有者 UID 生成高清 GitHub 头像
            var avatarURL: String? = nil
            if let ownerUidVal = rowDict["ownerUid"] {
                if let uid = resolveInt(at: ownerUidVal, in: pool) {
                    avatarURL = "https://avatars.githubusercontent.com/u/\(uid)?s=200&v=4"
                }
            }
            
            // 获取 starCount
            let starCount = resolveInt(at: rowDict["starCount"], in: pool) ?? 0
            
            // 时间戳解析
            let updatedAt = lastReleaseTime != nil ? MarketSourceManager.parseDateStringToTimestamp(lastReleaseTime!) : nil
            
            // 构造稳定的正整数 ID
            let idSeed = "hiwiki_\(owner.lowercased())_\(repo.lowercased())"
            let stableID = abs(idSeed.hashValue % 800_000_000) + 200_000_000
            
            let bundleID = "org.github.\(owner.lowercased()).\(repo.lowercased())"
            
            let fullDetail = [
                desc,
                "• 开发者: \(owner)",
                "• GitHub: https://github.com/\(owner)/\(repo)",
                starCount > 0 ? "• 收藏星标: ★ \(starCount)" : nil,
                "• 最新版本标签: \(latestTag)",
                lastReleaseTime != nil ? "• 发布时间: \(lastReleaseTime!)" : nil
            ].compactMap { $0 }.joined(separator: "\n")
            
            let isGame = rawCategory.lowercased() == "game" || rawCategory.lowercased() == "games"
            
            let app = IPAMarketApp(
                id: stableID,
                title: repo,
                type: isGame ? "2" : "1",
                version: latestTag,
                size: 0,
                viewCount: starCount > 0 ? starCount : nil,
                updatedAt: updatedAt,
                coverUrl: avatarURL,
                cover: avatarURL,
                downloadUrl: nil, // 后续由后台或按需解析填充真实下载直链
                detail: fullDetail,
                sourceID: sourceID,
                sourceName: sourceName,
                customDownloadURL: nil,
                bundleID: bundleID,
                versionDateString: lastReleaseTime
            )
            apps.append(app)
        }
        
        NSLog("[HiWikiMarket] 成功实时解析 HiWiki 平台应用共 %d 款", apps.count)
        return apps
    }
    
    /// 按需/即时解析单个 App 的真实 IPA 下载直链与文件大小
    public static func resolveDirectIPA(for app: IPAMarketApp) async -> (url: String?, size: Int64) {
        // 从 bundleID 或标题中提取 owner 和 repo
        var owner: String? = nil
        var repo: String? = nil
        
        if let bundleID = app.bundleID, bundleID.hasPrefix("org.github.") {
            let parts = bundleID.replacingOccurrences(of: "org.github.", with: "").split(separator: ".")
            if parts.count >= 2 {
                owner = String(parts[0])
                repo = String(parts[1])
            }
        }
        
        // 若从 bundleID 无法提取，尝试从详情中匹配
        if owner == nil || repo == nil {
            if let detail = app.detail,
               let range = detail.range(of: "https://github.com/") {
                let sub = detail[range.upperBound...]
                let lines = sub.components(separatedBy: .whitespacesAndNewlines)
                if let firstLine = lines.first {
                    let parts = firstLine.split(separator: "/")
                    if parts.count >= 2 {
                        owner = String(parts[0])
                        repo = String(parts[1])
                    }
                }
            }
        }
        
        guard let finalOwner = owner?.lowercased(), let finalRepo = repo?.lowercased() else {
            return (nil, 0)
        }
        
        let repoPayloadURL = "https://git.hiwiki.org/zh-CN/repo/\(finalOwner)/\(finalRepo)/_payload.json"
        guard let url = URL(string: repoPayloadURL) else { return (nil, 0) }
        
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
                return (nil, 0)
            }
            
            guard let pool = try JSONSerialization.jsonObject(with: data) as? [Any] else {
                return (nil, 0)
            }
            
            struct CandidateIPA {
                let fileName: String
                let originUrl: String
                let sizeBytes: Int64
                let isIOSSpecific: Bool
                let isExcludePlatform: Bool
            }
            
            var candidates: [CandidateIPA] = []
            
            for item in pool {
                guard let dict = item as? [String: Any],
                      dict["fileName"] != nil,
                      dict["originUrl"] != nil else {
                    continue
                }
                
                guard let fn = resolveString(at: dict["fileName"], in: pool),
                      let originUrl = resolveString(at: dict["originUrl"], in: pool) else {
                    continue
                }
                
                let fnLower = fn.lowercased()
                let urlLower = originUrl.lowercased()
                
                if fnLower.hasSuffix(".ipa") || urlLower.contains(".ipa") {
                    var sizeBytes: Int64 = 0
                    if let sizeMbVal = dict["sizeMb"] {
                        if let mbDouble = sizeMbVal as? Double {
                            sizeBytes = Int64(mbDouble * 1024 * 1024)
                        } else if let mbInt = sizeMbVal as? Int {
                            if mbInt < pool.count, let directDouble = pool[mbInt] as? Double {
                                sizeBytes = Int64(directDouble * 1024 * 1024)
                            } else if mbInt < pool.count, let directInt = pool[mbInt] as? Int {
                                sizeBytes = Int64(directInt * 1024 * 1024)
                            }
                        }
                    }
                    
                    let isIOS = fnLower.contains("ios") || fnLower.contains("iphone")
                    let isExclude = fnLower.contains("visionos") || fnLower.contains("tvos") || fnLower.contains("watchos")
                    
                    candidates.append(CandidateIPA(
                        fileName: fn,
                        originUrl: originUrl,
                        sizeBytes: sizeBytes,
                        isIOSSpecific: isIOS,
                        isExcludePlatform: isExclude
                    ))
                }
            }
            
            // 排序选取最优 IPA:
            // 1. 绝不能是 visionOS / tvOS / watchOS
            // 2. 标有 ios / iphone 的优先
            // 3. 不带 unsigned 的优先
            let filtered = candidates.filter { !$0.isExcludePlatform }
            let targetList = filtered.isEmpty ? candidates : filtered
            
            if let best = targetList.sorted(by: { a, b in
                if a.isIOSSpecific != b.isIOSSpecific {
                    return a.isIOSSpecific
                }
                let aUnsigned = a.fileName.lowercased().contains("unsigned")
                let bUnsigned = b.fileName.lowercased().contains("unsigned")
                if aUnsigned != bUnsigned {
                    return !aUnsigned
                }
                return false
            }).first {
                return (best.originUrl, best.sizeBytes)
            }
        } catch {
            NSLog("[HiWikiMarket] ⚠️ 实时拉取仓库《%@/%@》IPA 直链失败: %@", finalOwner, finalRepo, error.localizedDescription)
        }
        
        return (nil, 0)
    }
    
    /// 后台异步低并发预热应用直链（仅处理缺失直链条目，累计变更满批次或结束时合并回调，避免主线程高频全表刷新）
    public static func enrichAppsInBackground(
        apps: [IPAMarketApp],
        sourceID: String,
        onUpdate: @escaping ([IPAMarketApp]) -> Void
    ) {
        let pendingIndices = apps.indices.filter {
            guard let dl = apps[$0].customDownloadURL else { return true }
            return dl.isEmpty
        }
        guard !pendingIndices.isEmpty else { return }

        Task.detached(priority: .utility) {
            var updatedApps = apps
            let indexByID = Dictionary(updatedApps.indices.map { (updatedApps[$0].id, $0) }, uniquingKeysWith: { a, _ in a })
            // 并发度限制为 3，避免突发高负载被远端限流
            let batchSize = 3
            var dirtyCount = 0

            for i in stride(from: 0, to: pendingIndices.count, by: batchSize) {
                if Task.isCancelled { break }
                let end = min(i + batchSize, pendingIndices.count)
                let slice = pendingIndices[i..<end].map { updatedApps[$0] }

                await withTaskGroup(of: (Int, String?, Int64).self) { group in
                    for app in slice {
                        group.addTask {
                            let (url, size) = await resolveDirectIPA(for: app)
                            return (app.id, url, size)
                        }
                    }

                    for await (appId, dlUrl, size) in group {
                        guard let idx = indexByID[appId] else { continue }
                        var itemChanged = false
                        if let url = dlUrl, !url.isEmpty, updatedApps[idx].customDownloadURL != url {
                            updatedApps[idx].customDownloadURL = url
                            updatedApps[idx].downloadUrl = url
                            itemChanged = true
                        }
                        if size > 0 && updatedApps[idx].size != size {
                            updatedApps[idx].size = size
                            itemChanged = true
                        }
                        if itemChanged {
                            dirtyCount += 1
                        }
                    }
                }

                if dirtyCount >= 12 {
                    dirtyCount = 0
                    let currentSnapshot = updatedApps
                    await MainActor.run {
                        onUpdate(currentSnapshot)
                    }
                }
            }

            if dirtyCount > 0 && !Task.isCancelled {
                let finalSnapshot = updatedApps
                await MainActor.run {
                    onUpdate(finalSnapshot)
                }
            }
        }
    }
}
