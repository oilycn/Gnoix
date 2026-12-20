import Foundation
import GnoixPluginKit
import SwiftUI
import Combine

/// 商店多源管理器 (纯 AltStore / SideStore 标准 JSON 格式)
@MainActor
public final class MarketSourceManager: ObservableObject {
    public static let shared = MarketSourceManager()
    
    private let sourcesStorageKey = "gnoix_market_sources_v1"
    private let sourcesConfigName = "market_sources_v1"
    private let cachedAppsStorageKey = "gnoix_market_source_apps_cache_v1"
    
    // 已订阅的源列表
    @Published public var sources: [MarketSource] = []
    
    // 每个源解析出的应用缓存: [sourceID: [IPAMarketApp]]
    @Published public var sourceAppsMap: [String: [IPAMarketApp]] = [:]
    @Published public var isSyncing: Bool = false
    @Published public var syncStatusText: String = ""
    
    // 并发任务合并映射表，防止重复网络请求互踩
    private var activeRefreshTasks: [String: Task<Void, Never>] = [:]
    
    // 内置官方源 ID
    public static let builtinHiWikiID = "builtin_hiwiki"
    
    // 常用推荐源清单 (供用户一键添加)
    public struct RecommendedSource: Identifiable {
        public let id = UUID()
        public let name: String
        public let url: String
        public let desc: String
        public let icon: String
    }
    
    public let recommendedSources: [RecommendedSource] = [
        RecommendedSource(
            name: "GitHub Store",
            url: "https://git.hiwiki.org/zh-CN/platform/ios",
            desc: "聚合 UTM 虚拟机、Kazumi、Spotube 等 100+ 款高星开源神器，实时动态同步",
            icon: "globe.asia.australia.fill"
        ),
        RecommendedSource(
            name: "CyPwn 顶级修改与破解库",
            url: "https://ipa.cypwn.xyz/cypwn.json",
            desc: "210+ 款破解修改、汉化增强与独家游戏，自带独立 CDN 高速直链",
            icon: "bolt.shield.fill"
        ),
        RecommendedSource(
            name: "量子源++ (Quantum Source++)",
            url: "https://raw.githubusercontent.com/QuarkSources/quarksources.github.io/main/dist/quantumsource++.min.json",
            desc: "聚合 TikTok++、YouTube++、Spotify++、全套解锁与去广告增强神作",
            icon: "sparkles"
        ),
        RecommendedSource(
            name: "AltGallery 社区开源精品源",
            url: "https://raw.githubusercontent.com/bebound/AltGallery/master/all-apps.json",
            desc: "收录漫画神器 Aidoku、DolphiniOS、Apollo 等 51 款高分开源直链",
            icon: "flame.fill"
        ),
        RecommendedSource(
            name: "社区精选经典应用源",
            url: "https://community-apps.sidestore.io/sidecommunity.json",
            desc: "包含 PPSSPP 掌机模拟器、iTorrent BT 下载器等 23 款经典神作",
            icon: "cube.fill"
        ),
        RecommendedSource(
            name: "AltStore 官方应用源",
            url: "https://apps.altstore.io",
            desc: "包含 Delta 全能掌机模拟器、Clip 剪贴板管理等经典工具",
            icon: "star.fill"
        ),
        RecommendedSource(
            name: "UTM 虚拟机官方源",
            url: "https://alt.getutm.app",
            desc: "在 iPhone/iPad 免越狱虚拟运行 Windows 11 与 Linux 桌面系统",
            icon: "desktopcomputer"
        ),
        RecommendedSource(
            name: "Epic Games 官方大作源",
            url: "https://content-download-egs.distro.on.epicgames.com/iOS/altstore/source.json",
            desc: "包含 Fortnite（堡垒之夜）、Fall Guys（糖豆人）等官方直链",
            icon: "gamecontroller.fill"
        ),
        RecommendedSource(
            name: "Flycast 经典街机/世嘉源",
            url: "https://flyinghead.github.io/flycast-builds/altstore.json",
            desc: "世嘉 Dreamcast、NAOMI 街机框体多平台高画质模拟器",
            icon: "arcade.stick.console"
        )
    ]
    
    private init() {
        loadSourcesFromStorage()
    }
    
    // MARK: - 存储与初始化
    private func loadSourcesFromStorage() {
        // 第 4 批 hotd0g 防御：商店源配置存文件 + HMAC，旧 UD 明文校验后迁移并删除。
        let sourceData: Data?
        if SignedConfigStore.hasFile(name: sourcesConfigName) {
            sourceData = SignedConfigStore.read(name: sourcesConfigName)
            if UserDefaults.standard.object(forKey: sourcesStorageKey) != nil {
                UserDefaults.standard.removeObject(forKey: sourcesStorageKey)
            }
        } else {
            sourceData = SignedConfigStore.loadMigratingLegacy(
                name: sourcesConfigName,
                legacyUserDefaultsKey: sourcesStorageKey,
                validate: { raw in
                    ((try? JSONDecoder().decode([MarketSource].self, from: raw))?.isEmpty == false)
                }
            )
        }
        if let data = sourceData,
           let saved = try? JSONDecoder().decode([MarketSource].self, from: data),
           !saved.isEmpty {
            
            // 自动去重、修复旧链接、并彻底剔除 3web 以及不再内置的 AltStore/SideStore/CyPwn 源
            var uniqueMap: [String: MarketSource] = [:]
            for var src in saved {
                // 彻底忽略 3web
                if src.id == "builtin_3web" || src.urlString.contains("3web.top") {
                    continue
                }
                // 彻底剔除用户明确要求不要内置的 AltStore / SideStore / CyPwn 旧内置源
                if src.id == "builtin_altstore" || src.urlString.contains("apps.altstore.io") ||
                   src.id == "builtin_sidestore" || src.id == "builtin_cypwn" {
                    continue
                }
                // 自动同步重命名为 GitHub Store
                if src.id == Self.builtinHiWikiID || HiWikiMarketHelper.isHiWikiURL(src.urlString) {
                    src.name = "GitHub Store"
                }
                let norm = normalizeSourceURL(src.urlString).lowercased()
                if uniqueMap[norm] == nil {
                    uniqueMap[norm] = src
                }
            }
            
            var cleanedList = Array(uniqueMap.values)
            if cleanedList.isEmpty {
                cleanedList = defaultBuiltinSources()
            }
            
            // 确保内置的唯一官方源：GitHub Store 存在
            if !cleanedList.contains(where: { $0.id == Self.builtinHiWikiID || HiWikiMarketHelper.isHiWikiURL($0.urlString) }) {
                cleanedList.insert(defaultBuiltinSources()[0], at: 0)
            }
            
            self.sources = cleanedList.sorted(by: {
                if $0.isBuiltin != $1.isBuiltin { return $0.isBuiltin }
                return $0.name < $1.name
            })
            saveSourcesToStorage()
        } else {
            // 首次启动初始化仅内置 GitHub Store 源
            self.sources = defaultBuiltinSources()
            saveSourcesToStorage()
        }
        
        // 加载已缓存的应用 (并清理旧源缓存)
        loadAppsCache()
        sourceAppsMap.removeValue(forKey: "builtin_3web")
        sourceAppsMap.removeValue(forKey: "builtin_altstore")
        sourceAppsMap.removeValue(forKey: "builtin_sidestore")
        sourceAppsMap.removeValue(forKey: "builtin_cypwn")
        saveAppsCache()
    }
    
    private func defaultBuiltinSources() -> [MarketSource] {
        return [
            MarketSource(
                id: Self.builtinHiWikiID,
                name: "GitHub Store",
                urlString: "https://git.hiwiki.org/zh-CN/platform/ios",
                iconURLString: "https://git.hiwiki.org/favicon.ico",
                sourceDescription: "实时同步 UTM 虚拟机、Kazumi、Spotube、Aidoku 等 100+ 款开源项目",
                type: .hiwiki,
                isBuiltin: true,
                isEnabled: true,
                appsCount: 103,
                lastUpdatedAt: nil
            )
        ]
    }
    
    private let cacheDiskQueue = DispatchQueue(label: "cn.oily.market.cache.disk", qos: .utility)
    private var pendingSaveWorkItem: DispatchWorkItem?
    
    private var appsCacheFileURL: URL {
        let urls = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        let dir = urls.first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return dir.appendingPathComponent("market_apps_cache_v2.json")
    }
    
    public func saveSourcesToStorage() {
        if let data = try? JSONEncoder().encode(sources) {
            if SignedConfigStore.write(name: sourcesConfigName, data: data) {
                UserDefaults.standard.removeObject(forKey: sourcesStorageKey)
            } else {
                NSLog("[MarketSource] ⚠️ 商店源配置 HMAC 签名写入失败，保留旧存储等待重试")
            }
        }
    }
    
    public func saveAppsCache(debounce: Bool = false) {
        let snapshot = sourceAppsMap
        let fileURL = appsCacheFileURL
        
        pendingSaveWorkItem?.cancel()
        let workItem = DispatchWorkItem {
            do {
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: fileURL, options: .atomic)
            } catch {
                NSLog("[MarketSource] 异步保存应用缓存失败: %@", error.localizedDescription)
            }
        }
        pendingSaveWorkItem = workItem
        
        if debounce {
            cacheDiskQueue.asyncAfter(deadline: .now() + 1.0, execute: workItem)
        } else {
            cacheDiskQueue.async(execute: workItem)
        }
    }
    
    private func loadAppsCache() {
        let fileURL = appsCacheFileURL
        if let data = try? Data(contentsOf: fileURL),
           let map = try? JSONDecoder().decode([String: [IPAMarketApp]].self, from: data) {
            self.sourceAppsMap = map
            return
        }
        
        if let data = UserDefaults.standard.data(forKey: cachedAppsStorageKey),
           let map = try? JSONDecoder().decode([String: [IPAMarketApp]].self, from: data) {
            self.sourceAppsMap = map
            UserDefaults.standard.removeObject(forKey: cachedAppsStorageKey)
            saveAppsCache()
        }
    }
    
    // MARK: - 源管理操作
    
    /// 添加新的源 (支持 AltStore 标准源与 HiWiki 开源精选实时源)
    public func addSource(urlString: String) async throws -> MarketSource {
        let cleanURL = normalizeSourceURL(urlString)
        
        // 查重 (对规整后的 URL 做大小写不敏感比对)
        if sources.contains(where: { normalizeSourceURL($0.urlString).lowercased() == cleanURL.lowercased() }) {
            throw NSError(domain: "MarketSourceManager", code: 409, userInfo: [NSLocalizedDescriptionKey: "该源已经存在，请勿重复添加"])
        }
        
        let newSourceID = UUID().uuidString
        
        // 1. 若为 HiWiki 实时源
        if HiWikiMarketHelper.isHiWikiURL(cleanURL) {
            let apps = try await HiWikiMarketHelper.fetchHiWikiApps(sourceID: newSourceID, sourceName: "GitHub Store")
            let newSource = MarketSource(
                id: newSourceID,
                name: "GitHub Store",
                urlString: cleanURL,
                iconURLString: "https://git.hiwiki.org/favicon.ico",
                sourceDescription: "实时动态同步 GitHub iOS 高星开源精品应用",
                type: .hiwiki,
                isBuiltin: false,
                isEnabled: true,
                appsCount: apps.count,
                lastUpdatedAt: Date(),
                syncError: nil
            )
            
            self.sources.append(newSource)
            self.sourceAppsMap[newSource.id] = apps
            saveSourcesToStorage()
            saveAppsCache()
            
            // 后台平滑预热直链
            HiWikiMarketHelper.enrichAppsInBackground(apps: apps, sourceID: newSource.id) { [weak self] enriched in
                self?.sourceAppsMap[newSource.id] = enriched
                self?.saveAppsCache()
                IPAMarketService.shared.updateAppsInPlace(with: enriched, sourceID: newSource.id)
            }
            
            return newSource
        }
        
        // 2. 标准 AltStore / SideStore 源
        let (sourceInfo, apps) = try await fetchAndParseAltStoreSource(url: cleanURL, sourceID: newSourceID)
        
        let newSource = MarketSource(
            id: newSourceID,
            name: sourceInfo.name ?? "第三方 AltStore 源",
            urlString: cleanURL,
            iconURLString: sourceInfo.iconURL,
            sourceDescription: sourceInfo.subtitle ?? sourceInfo.description ?? "标准 AltStore JSON 源",
            type: .altstore,
            isBuiltin: false,
            isEnabled: true,
            appsCount: apps.count,
            lastUpdatedAt: Date(),
            syncError: nil
        )
        
        self.sources.append(newSource)
        self.sourceAppsMap[newSource.id] = apps
        saveSourcesToStorage()
        saveAppsCache()
        
        return newSource
    }
    
    /// 删除源
    public func deleteSource(id: String) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        if sources[index].isBuiltin { return } // 内置源不可删除
        
        sources.remove(at: index)
        sourceAppsMap.removeValue(forKey: id)
        saveSourcesToStorage()
        saveAppsCache()
    }
    
    /// 切换源启用状态
    public func toggleSourceEnabled(id: String) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[index].isEnabled.toggle()
        saveSourcesToStorage()
    }
    
    /// 刷新指定的源 (支持 AltStore 及 HiWiki 实时源，具备防抖合并与异常降噪)
    public func refreshSource(id: String) async {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        
        // 若该源当前已有正在进行的刷新任务，直接复用等待，避免重复发起与被系统 cancel
        if let ongoing = activeRefreshTasks[id] {
            await ongoing.value
            return
        }
        
        let src = sources[index]
        let task = Task { @MainActor in
            defer {
                self.activeRefreshTasks.removeValue(forKey: id)
            }
            
            if src.type == .hiwiki {
                do {
                    let apps = try await HiWikiMarketHelper.fetchHiWikiApps(sourceID: src.id, sourceName: src.name)
                    if let curIdx = self.sources.firstIndex(where: { $0.id == id }) {
                        self.sources[curIdx].appsCount = apps.count
                        self.sources[curIdx].lastUpdatedAt = Date()
                        self.sources[curIdx].syncError = nil
                    }
                    
                    // 智能 Merge：保留已成功解析的大小与直链，刷新时绝不抹除成 0
                    let existingApps = self.sourceAppsMap[src.id] ?? []
                    let existingMap = Dictionary(existingApps.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                    let mergedApps = apps.map { newApp -> IPAMarketApp in
                        var app = newApp
                        if let old = existingMap[newApp.id] {
                            if old.version == newApp.version {
                                if old.size > 0 {
                                    app.size = old.size
                                }
                                if let customDL = old.customDownloadURL, !customDL.isEmpty {
                                    app.customDownloadURL = customDL
                                    app.downloadUrl = customDL
                                }
                            }
                        }
                        return app
                    }
                    
                    self.sourceAppsMap[src.id] = mergedApps
                    self.saveSourcesToStorage()
                    self.saveAppsCache()
                    
                    // 立即更新前台正在展示的列表，防止卡片变空或丢失
                    IPAMarketService.shared.updateAppsInPlace(with: mergedApps, sourceID: src.id)
                    
                    // 后台平滑预热直链与大小，拿到后原地刷新前台，无需切换 Tab
                    HiWikiMarketHelper.enrichAppsInBackground(apps: mergedApps, sourceID: src.id) { [weak self] enriched in
                        self?.sourceAppsMap[src.id] = enriched
                        self?.saveAppsCache(debounce: true)
                        IPAMarketService.shared.updateAppsInPlace(with: enriched, sourceID: src.id)
                    }
                } catch {
                    // 若为正常取消，静默忽略
                    if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                        return
                    }
                    NSLog("[MarketSource] 实时刷新 HiWiki 源《%@》失败: %@", src.name, error.localizedDescription)
                    if let curIdx = self.sources.firstIndex(where: { $0.id == id }) {
                        self.sources[curIdx].syncError = "无法连接 HiWiki 服务器"
                    }
                    self.saveSourcesToStorage()
                }
                return
            }
            
            if src.type != .altstore { return }
            
            do {
                let (sourceInfo, apps) = try await fetchAndParseAltStoreSource(url: src.urlString, sourceID: src.id)
                if let curIdx = self.sources.firstIndex(where: { $0.id == id }) {
                    self.sources[curIdx].name = sourceInfo.name ?? src.name
                    self.sources[curIdx].appsCount = apps.count
                    self.sources[curIdx].lastUpdatedAt = Date()
                    self.sources[curIdx].iconURLString = sourceInfo.iconURL ?? src.iconURLString
                    self.sources[curIdx].sourceDescription = sourceInfo.subtitle ?? sourceInfo.description ?? src.sourceDescription
                    self.sources[curIdx].syncError = nil
                }
                self.sourceAppsMap[src.id] = apps
                self.saveSourcesToStorage()
                self.saveAppsCache()
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    return
                }
                NSLog("[MarketSource] 刷新源《%@》失败: %@", src.name, error.localizedDescription)
                if let curIdx = self.sources.firstIndex(where: { $0.id == id }) {
                    self.sources[curIdx].syncError = "无法连接源服务器"
                }
                self.saveSourcesToStorage()
            }
        }
        
        activeRefreshTasks[id] = task
        await task.value
    }
    
    /// 刷新所有启用的应用源 (支持 AltStore 及 HiWiki 实时源)
    public func refreshAllAltStoreSources() async {
        isSyncing = true
        syncStatusText = "正在同步所有应用源..."
        
        for src in sources where src.isEnabled {
            await refreshSource(id: src.id)
        }
        
        isSyncing = false
        syncStatusText = ""
    }
    
    public func refreshAllSources() async {
        await refreshAllAltStoreSources()
    }
    
    /// 当建立传输或下载完成拿到真实 IPA 文件大小时，将准确体积反哺回写到源应用元数据与前台缓存中
    @MainActor
    public func updateAppSize(appId: Int, realSize: Int64) {
        guard realSize > 0 else { return }
        var updatedAny = false
        var updatedApps: [IPAMarketApp] = []
        
        for (sourceId, var list) in sourceAppsMap {
            if let idx = list.firstIndex(where: { $0.id == appId }) {
                if list[idx].size != realSize {
                    list[idx].size = realSize
                    sourceAppsMap[sourceId] = list
                    updatedApps.append(list[idx])
                    updatedAny = true
                }
            }
        }
        
        if updatedAny {
            saveAppsCache()
            IPAMarketService.shared.updateAppsInPlace(with: updatedApps, sourceID: "")
        }
    }
    
    // MARK: - 网络拉取与 AltStore JSON 解析器
    
    public func normalizeSourceURL(_ rawURL: String) -> String {
        var str = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        // 支持 altstore://source?url=...
        if str.hasPrefix("altstore://source?url=") {
            let encoded = str.replacingOccurrences(of: "altstore://source?url=", with: "")
            if let decoded = encoded.removingPercentEncoding {
                str = decoded
            }
        } else if str.hasPrefix("sidestore://source?url=") {
            let encoded = str.replacingOccurrences(of: "sidestore://source?url=", with: "")
            if let decoded = encoded.removingPercentEncoding {
                str = decoded
            }
        }
        // 去除末尾斜杠
        while str.hasSuffix("/") {
            str.removeLast()
        }
        return str
    }
    
    private func fetchAndParseAltStoreSource(url: String, sourceID: String) async throws -> (sourceInfo: AltStoreSourceDTO, apps: [IPAMarketApp]) {
        guard let requestURL = URL(string: url) else {
            throw URLError(.badURL)
        }
        
        // 若为 GitHub 链接，自动基于用户配置的加速节点生成多线路列表 (首选当前选中节点，备选其他可用节点及直连)
        let candidateURLs: [URL]
        if GitHubAccelerationHelper.isGitHubURL(url) {
            candidateURLs = GitHubAccelerationHelper.candidateURLs(for: requestURL)
        } else {
            candidateURLs = [requestURL]
        }
        
        var rawData: Data? = nil
        var lastError: Error? = nil
        
        for candidate in candidateURLs {
            var request = URLRequest(url: candidate)
            request.timeoutInterval = 10
            request.setValue("AltStore/1.0", forHTTPHeaderField: "User-Agent")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode), !data.isEmpty {
                    rawData = data
                    break
                } else if let httpResponse = response as? HTTPURLResponse {
                    lastError = NSError(domain: "MarketSourceManager", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "源服务器返回 HTTP \(httpResponse.statusCode)"])
                }
            } catch {
                lastError = error
            }
        }
        
        guard let data = rawData else {
            throw lastError ?? URLError(.cannotConnectToHost)
        }
        
        let sourceDTO = try JSONDecoder().decode(AltStoreSourceDTO.self, from: data)
        let sourceName = sourceDTO.name ?? "AltStore 源"
        
        var parsedApps: [IPAMarketApp] = []
        var seenBundleKeys = Set<String>()
        var seenNames = Set<String>()
        
        let rawApps = sourceDTO.apps ?? []
        
        // 第一轮：先收集所有拥有正式版（非 Beta）的 app 名称
        var officialAppNames = Set<String>()
        for appDTO in rawApps {
            let isBeta = (appDTO.beta == true) || (appDTO.bundleIdentifier?.lowercased().contains("beta") == true)
            if !isBeta, let name = appDTO.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                officialAppNames.insert(name.lowercased())
            }
        }
        
        for appDTO in rawApps {
            guard var appName = appDTO.name?.trimmingCharacters(in: .whitespacesAndNewlines), !appName.isEmpty else { continue }
            let bundleID = appDTO.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let isBeta = (appDTO.beta == true) || bundleID.lowercased().contains("beta")
            
            // 解析下载直链、版本号与体积
            var downloadURL: String? = appDTO.downloadURL
            var version: String? = appDTO.version
            var size: Int64 = appDTO.size ?? 0
            var updateTimestamp: Int? = nil
            var releaseNotes: String? = nil
            
            // 优先从 versions 列表中提取最新的一个版本
            let firstVer = appDTO.versions?.first
            var rawDateStr: String? = firstVer?.date ?? appDTO.versionDate
            if let latestVersion = firstVer {
                if let dl = latestVersion.downloadURL, !dl.isEmpty {
                    downloadURL = dl
                }
                if let v = latestVersion.version, !v.isEmpty {
                    version = v
                }
                if let s = latestVersion.size, s > 0 {
                    size = s
                }
                if let note = latestVersion.localizedDescription {
                    releaseNotes = note
                }
                if let d = latestVersion.date, !d.isEmpty {
                    rawDateStr = d
                }
            }
            
            // 强大日期解析：全面兼容 ISO8601、yyyy-MM-dd、时间戳等主流格式
            if let dateStr = rawDateStr {
                updateTimestamp = MarketSourceManager.parseDateStringToTimestamp(dateStr)
            }
            
            // 1. 过滤无效直链
            guard let validDL = downloadURL?.trimmingCharacters(in: .whitespacesAndNewlines), !validDL.isEmpty else { continue }
            
            // 2. 过滤 Patreon 付费鉴权锁定的直链 (iOS 侧载无法直接免密下载)
            if validDL.lowercased().contains("patreon.com") {
                continue
            }
            
            // 3. 彻底解决“每个应用重复一次”的根本原因：
            // 若源内已有正式版（例如已有 Delta 正式版），则过滤掉 Beta 测试版，防止并列显示两个一模一样的“Delta”
            if isBeta && officialAppNames.contains(appName.lowercased()) {
                continue
            }
            
            // 若该应用只有 Beta 版，且名称未带 Beta，则在标题显著标明避免混淆
            if isBeta && !appName.lowercased().contains("beta") {
                appName = "\(appName) (Beta)"
            }
            
            // 4. bundleID / 标题去重
            let dedupeKey = !bundleID.isEmpty ? bundleID.lowercased() : appName.lowercased()
            if seenBundleKeys.contains(dedupeKey) || seenNames.contains(appName.lowercased()) {
                continue
            }
            seenBundleKeys.insert(dedupeKey)
            seenNames.insert(appName.lowercased())
            
            // 生成稳定的正整数 ID
            let idSeed = "\(sourceDTO.identifier ?? url)_\(bundleID.isEmpty ? appName : bundleID)"
            let stableID = abs(idSeed.hashValue % 800_000_000) + 100_000_000
            
            let fullDetail = [
                appDTO.subtitle,
                appDTO.localizedDescription,
                releaseNotes != nil ? "\n【最近更新说明】\n\(releaseNotes!)" : nil
            ].compactMap { $0 }.joined(separator: "\n\n")
            
            let marketApp = IPAMarketApp(
                id: stableID,
                title: appName,
                type: "1",
                version: version,
                size: size,
                viewCount: nil,
                updatedAt: updateTimestamp,
                coverUrl: appDTO.iconURL,
                cover: appDTO.iconURL,
                downloadUrl: validDL,
                detail: fullDetail.isEmpty ? "无详细说明" : fullDetail,
                sourceID: sourceID,
                sourceName: sourceName,
                customDownloadURL: validDL,
                bundleID: bundleID.isEmpty ? nil : bundleID,
                versionDateString: rawDateStr
            )
            parsedApps.append(marketApp)
        }
        
        return (sourceDTO, parsedApps)
    }
    
    /// 强力日期解析：全面兼容 ISO8601、yyyy-MM-dd、时间戳等主流格式
    nonisolated public static func parseDateStringToTimestamp(_ str: String) -> Int? {
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        
        // 1. 纯数字时间戳
        if let ts = Int(trimmed), ts > 0 {
            return ts > 10_000_000_000 ? ts / 1000 : ts
        }
        
        // 2. ISO8601 标准及变体
        let isoFormatter = ISO8601DateFormatter()
        if let d = isoFormatter.date(from: trimmed) {
            return Int(d.timeIntervalSince1970)
        }
        let isoFractional = ISO8601DateFormatter()
        isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = isoFractional.date(from: trimmed) {
            return Int(d.timeIntervalSince1970)
        }
        
        // 3. 常规日期格式 (如 yyyy-MM-dd, yyyy-MM-dd HH:mm:ss, yyyy/MM/dd 等)
        let formats = [
            "yyyy-MM-dd",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy/MM/dd",
            "yyyy/MM/dd HH:mm:ss",
            "yyyy.MM.dd",
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd'T'HH:mm:ssZ"
        ]
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        for format in formats {
            df.dateFormat = format
            if let d = df.date(from: trimmed) {
                return Int(d.timeIntervalSince1970)
            }
        }
        return nil
    }
}
