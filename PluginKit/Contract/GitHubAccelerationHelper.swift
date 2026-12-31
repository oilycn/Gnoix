import Foundation
import Combine

/// 加速节点模型
public struct AccelerationNode: Identifiable, Equatable, Hashable, Codable {
    public let id: String
    public var name: String
    public var desc: String
    public var prefix: String
    public var icon: String
    public let isDirect: Bool
    public var isCustom: Bool
    
    public init(
        id: String = UUID().uuidString,
        name: String,
        desc: String = "",
        prefix: String,
        icon: String = "bolt.fill",
        isDirect: Bool = false,
        isCustom: Bool = false
    ) {
        self.id = id
        self.name = name
        self.desc = desc
        self.prefix = prefix
        self.icon = icon
        self.isDirect = isDirect
        self.isCustom = isCustom
    }
}

/// GitHub 高速加速分发与多线路调度引擎 (支持持久化自定义节点、测速与故障转移)
public final class GitHubAccelerationHelper: ObservableObject {
    public static let shared = GitHubAccelerationHelper()
    
    /// 默认内置节点列表
    public static let defaultNodes: [AccelerationNode] = [
        AccelerationNode(
            id: "gh_proxy",
            name: "极速节点 A",
            desc: "gh-proxy.com 智能全球 CDN (默认推荐)",
            prefix: "https://gh-proxy.com/",
            icon: "bolt.fill",
            isDirect: false,
            isCustom: false
        ),
        AccelerationNode(
            id: "ghfast",
            name: "高速节点 B",
            desc: "ghfast.top 高带宽大文件专线",
            prefix: "https://ghfast.top/",
            icon: "speedometer",
            isDirect: false,
            isCustom: false
        ),
        AccelerationNode(
            id: "ghproxy_net",
            name: "稳定节点 C",
            desc: "ghproxy.net 经典备用镜像网络",
            prefix: "https://ghproxy.net/",
            icon: "network",
            isDirect: false,
            isCustom: false
        ),
        AccelerationNode(
            id: "gh_llkk",
            name: "亚太节点 D",
            desc: "gh.llkk.cc 香港与亚太边缘节点",
            prefix: "https://gh.llkk.cc/",
            icon: "globe.asia.australia.fill",
            isDirect: false,
            isCustom: false
        ),
        AccelerationNode(
            id: "mirror_ghproxy",
            name: "镜像节点 E",
            desc: "mirror.ghproxy.com 备用反代镜像",
            prefix: "https://mirror.ghproxy.com/",
            icon: "arrow.triangle.swap",
            isDirect: false,
            isCustom: false
        ),
        AccelerationNode(
            id: "direct",
            name: "官方直连",
            desc: "GitHub 官方直连 (适合海外/科学上网)",
            prefix: "",
            icon: "link",
            isDirect: true,
            isCustom: false
        )
    ]
    
    private static let nodesStorageKey = "gnoix_custom_acceleration_nodes_v1"
    private static let activeNodeIdStorageKey = "gnoix_active_acceleration_node_id"
    private static let lastSyncTimeKey = "gnoix_hiwiki_last_sync_time"
    
    /// 上次从 HiWiki 镜像库同步的时间
    public static var lastSyncDate: Date? {
        get {
            guard let raw = UserDefaults.standard.object(forKey: lastSyncTimeKey) as? Double else { return nil }
            return Date(timeIntervalSince1970: raw)
        }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.timeIntervalSince1970, forKey: lastSyncTimeKey)
            } else {
                UserDefaults.standard.removeObject(forKey: lastSyncTimeKey)
            }
        }
    }
    
    /// 线程安全的内存缓存，避免商店/列表渲染时反复触发磁盘读取 + Keychain 查询 + HMAC 验签 + JSON 解码
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cachedAvailableNodes: [AccelerationNode]?
    nonisolated(unsafe) private static var cachedActiveNodeID: String?
    nonisolated(unsafe) private static var cachedProxyPrefixes: [String]?

    /// 当前所有可用节点 (内置 + 自定义)
    /// 第 4 批 hotd0g 防御：节点 JSON 存文件 + HMAC，旧 UD 明文迁移后删除。
    private static let nodesConfigName = "github_acceleration_nodes"
    private static let activeNodeConfigName = "github_acceleration_active_node"
    public static var availableNodes: [AccelerationNode] {
        get {
            cacheLock.lock()
            if let cached = cachedAvailableNodes {
                cacheLock.unlock()
                return cached
            }
            cacheLock.unlock()

            let data: Data?
            if SignedConfigStore.hasFile(name: nodesConfigName) {
                data = SignedConfigStore.read(name: nodesConfigName)
            } else {
                data = SignedConfigStore.loadMigratingLegacy(
                    name: nodesConfigName,
                    legacyUserDefaultsKey: nodesStorageKey,
                    validate: { raw in
                        (try? JSONDecoder().decode([AccelerationNode].self, from: raw))?.isEmpty == false
                    }
                )
            }
            let resolved: [AccelerationNode]
            if let data,
               let nodes = try? JSONDecoder().decode([AccelerationNode].self, from: data),
               !nodes.isEmpty {
                resolved = nodes
            } else {
                resolved = defaultNodes
            }
            cacheLock.lock()
            cachedAvailableNodes = resolved
            cachedProxyPrefixes = nil
            cacheLock.unlock()
            return resolved
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                if SignedConfigStore.write(name: nodesConfigName, data: data) {
                    UserDefaults.standard.removeObject(forKey: nodesStorageKey)
                } else {
                    NSLog("[GitHubAcceleration] ⚠️ 加速节点配置签名写入失败，保留旧配置等待重试")
                }
            }
            cacheLock.lock()
            cachedAvailableNodes = newValue
            cachedProxyPrefixes = nil
            cacheLock.unlock()
            NotificationCenter.default.post(name: .gnoixAccelerationNodesUpdated, object: nil)
        }
    }
    
    /// 获取当前用户选中的加速节点
    public static var currentNode: AccelerationNode {
        get {
            let savedId: String
            cacheLock.lock()
            let cachedID = cachedActiveNodeID
            cacheLock.unlock()

            if let cachedID {
                savedId = cachedID
            } else {
                var resolvedId = "gh_proxy"
                if SignedConfigStore.hasFile(name: activeNodeConfigName),
                   let data = SignedConfigStore.read(name: activeNodeConfigName),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let id = obj["id"] as? String, !id.isEmpty {
                    resolvedId = id
                } else if let legacyId = UserDefaults.standard.string(forKey: activeNodeIdStorageKey), !legacyId.isEmpty {
                    // 旧明文配置迁移为签名文件后删除 UD 字段
                    if let data = try? JSONSerialization.data(withJSONObject: ["id": legacyId]),
                       SignedConfigStore.write(name: activeNodeConfigName, data: data) {
                        UserDefaults.standard.removeObject(forKey: activeNodeIdStorageKey)
                    }
                    resolvedId = legacyId
                }
                cacheLock.lock()
                cachedActiveNodeID = resolvedId
                cacheLock.unlock()
                savedId = resolvedId
            }
            let nodes = availableNodes
            return nodes.first { $0.id == savedId } ?? nodes.first ?? defaultNodes[0]
        }
        set {
            if let data = try? JSONSerialization.data(withJSONObject: ["id": newValue.id]) {
                if SignedConfigStore.write(name: activeNodeConfigName, data: data) {
                    UserDefaults.standard.removeObject(forKey: activeNodeIdStorageKey)
                } else {
                    NSLog("[GitHubAcceleration] ⚠️ 当前加速节点签名写入失败，保留旧配置等待重试")
                }
            }
            cacheLock.lock()
            cachedActiveNodeID = newValue.id
            cacheLock.unlock()
            NotificationCenter.default.post(name: .gnoixAccelerationNodeChanged, object: newValue)
        }
    }
    
    /// 所有有效的代理前缀集合
    public static var proxyPrefixes: [String] {
        cacheLock.lock()
        if let cached = cachedProxyPrefixes {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let prefixes = availableNodes.map { $0.prefix }.filter { !$0.isEmpty }
        // 补上一些常见的已知前缀，确保能正确剥离 cleanOriginalURLString
        let common = [
            "https://gh-proxy.com/",
            "https://gh-proxy.org/",
            "https://ghfast.top/",
            "https://ghproxy.net/",
            "https://gh.llkk.cc/",
            "https://mirror.ghproxy.com/",
            "https://hub.fastgit.xyz/",
            "https://ghproxy.com/"
        ]
        var set = Set<String>(prefixes)
        set.formUnion(common)
        let resolved = Array(set)
        cacheLock.lock()
        cachedProxyPrefixes = resolved
        cacheLock.unlock()
        return resolved
    }
    
    // MARK: - 自定义节点管理
    
    /// 添加自定义加速节点
    @discardableResult
    public static func addCustomNode(name: String, prefix: String, desc: String? = nil) -> AccelerationNode {
        var cleanPrefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanPrefix.isEmpty {
            if !cleanPrefix.hasPrefix("http://") && !cleanPrefix.hasPrefix("https://") {
                cleanPrefix = "https://" + cleanPrefix
            }
            if !cleanPrefix.hasSuffix("/") {
                cleanPrefix += "/"
            }
        }
        
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let nodeDesc = (desc?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? desc!
            : "自定义 GitHub 加速代理线路"
        
        let newNode = AccelerationNode(
            id: "custom_\(UUID().uuidString.prefix(8))",
            name: cleanName.isEmpty ? "自定义节点" : cleanName,
            desc: nodeDesc,
            prefix: cleanPrefix,
            icon: "slider.horizontal.3",
            isDirect: cleanPrefix.isEmpty,
            isCustom: true
        )
        
        var current = availableNodes
        // 插入在直连之前
        if let directIdx = current.firstIndex(where: { $0.isDirect }) {
            current.insert(newNode, at: directIdx)
        } else {
            current.append(newNode)
        }
        availableNodes = current
        return newNode
    }
    
    /// 修改自定义节点
    public static func updateNode(id: String, name: String, prefix: String, desc: String? = nil) {
        var current = availableNodes
        guard let idx = current.firstIndex(where: { $0.id == id }) else { return }
        
        var cleanPrefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanPrefix.isEmpty {
            if !cleanPrefix.hasPrefix("http://") && !cleanPrefix.hasPrefix("https://") {
                cleanPrefix = "https://" + cleanPrefix
            }
            if !cleanPrefix.hasSuffix("/") {
                cleanPrefix += "/"
            }
        }
        
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        current[idx].name = cleanName.isEmpty ? current[idx].name : cleanName
        current[idx].prefix = cleanPrefix
        if let d = desc, !d.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            current[idx].desc = d
        }
        
        availableNodes = current
        
        // 若修改的是当前活跃节点，同步刷新
        if currentNode.id == id {
            currentNode = current[idx]
        }
    }
    
    /// 删除指定节点 (仅允许删除自定义节点)
    public static func deleteNode(id: String) {
        var current = availableNodes
        guard let idx = current.firstIndex(where: { $0.id == id }) else { return }
        let target = current[idx]
        guard target.isCustom else { return }
        
        current.remove(at: idx)
        availableNodes = current
        
        // 若删除的是当前选中节点，自动重置为第一个节点
        if currentNode.id == id {
            currentNode = current.first ?? defaultNodes[0]
        }
    }
    
    /// 恢复为默认节点列表
    public static func resetToDefaults() {
        availableNodes = defaultNodes
        currentNode = defaultNodes[0]
    }
    
    // MARK: - URL 处理与加速转换
    
    /// 判定给定的 URL 是否指向 GitHub (包括 releases 资产、raw 内容、blob 等)
    public static func isGitHubURL(_ urlString: String) -> Bool {
        let lower = urlString.lowercased()
        return lower.contains("github.com") || lower.contains("raw.githubusercontent.com") || lower.contains("github.io")
    }
    
    /// 提取出不带任何代理前缀的纯净原始 GitHub URL 字符串
    public static func cleanOriginalURLString(from urlString: String) -> String {
        var clean = urlString
        for prefix in proxyPrefixes {
            if clean.hasPrefix(prefix) {
                clean = String(clean.dropFirst(prefix.count))
                break
            }
        }
        return clean
    }
    
    /// 将 GitHub 链接根据当前用户选中的加速节点转换为加速直链
    public static func acceleratedURL(for original: URL) -> URL {
        let originalStr = original.absoluteString
        guard isGitHubURL(originalStr) else { return original }
        
        let clean = cleanOriginalURLString(from: originalStr)
        let node = currentNode
        if node.isDirect || node.prefix.isEmpty {
            return URL(string: clean) ?? original
        }
        
        let acceleratedStr = "\(node.prefix)\(clean)"
        return URL(string: acceleratedStr) ?? original
    }
    
    /// 使用指定的特定节点转换直链
    public static func acceleratedURL(for original: URL, node: AccelerationNode) -> URL {
        let originalStr = original.absoluteString
        guard isGitHubURL(originalStr) else { return original }
        
        let clean = cleanOriginalURLString(from: originalStr)
        if node.isDirect || node.prefix.isEmpty {
            return URL(string: clean) ?? original
        }
        return URL(string: "\(node.prefix)\(clean)") ?? original
    }
    
    /// 获取多线路候选清单 (首选当前选中节点，其次为其它各可用节点，最后为直连)
    public static func candidateURLs(for original: URL) -> [URL] {
        let originalStr = original.absoluteString
        guard isGitHubURL(originalStr) else { return [original] }
        
        let cleanURLStr = cleanOriginalURLString(from: originalStr)
        guard let cleanURL = URL(string: cleanURLStr) else { return [original] }
        
        var list: [URL] = []
        var seen = Set<String>()
        
        // 1. 首选当前活跃节点
        let prime = acceleratedURL(for: cleanURL, node: currentNode)
        list.append(prime)
        seen.insert(prime.absoluteString)
        
        // 2. 依次加入其它所有配置中的加速节点
        for node in availableNodes {
            let u = acceleratedURL(for: cleanURL, node: node)
            if !seen.contains(u.absoluteString) {
                list.append(u)
                seen.insert(u.absoluteString)
            }
        }
        
        // 3. 兜底直连
        if !seen.contains(cleanURLStr) {
            list.append(cleanURL)
        }
        
        return list
    }
    
    // MARK: - HiWiki 在线镜像同步
    
    /// 从 https://git.hiwiki.org/zh-CN/mirrors (数据接口: /data/mirror-speeds.json) 同步正常的服务器
    public static func syncMirrorsFromHiWiki() async throws -> (syncedCount: Int, topRecommendedKey: String?) {
        guard let apiURL = URL(string: "https://git.hiwiki.org/data/mirror-speeds.json") else {
            throw URLError(.badURL)
        }
        
        var request = URLRequest(url: apiURL)
        request.timeoutInterval = 10
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }
        
        let decoded = try JSONDecoder().decode(HiWikiMirrorSpeedResponse.self, from: data)
        guard let rawMirrors = decoded.mirrors, !rawMirrors.isEmpty else {
            throw NSError(domain: "GitHubAccelerationHelper", code: -1, userInfo: [NSLocalizedDescriptionKey: "未从 HiWiki 检索到镜像服务器数据"])
        }
        
        // 筛选出正常的服务器 (status == "ok")
        let okMirrors = rawMirrors.filter { item in
            let st = item.status?.lowercased() ?? ""
            return st == "ok"
        }
        
        guard !okMirrors.isEmpty else {
            throw NSError(domain: "GitHubAccelerationHelper", code: -2, userInfo: [NSLocalizedDescriptionKey: "HiWiki 返回的镜像源中暂无状态为 OK 的服务器"])
        }
        
        // 转换生成 AccelerationNode
        var newNodes: [AccelerationNode] = []
        for (idx, item) in okMirrors.enumerated() {
            var prefix = item.base?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if prefix.isEmpty {
                prefix = "https://\(item.key)/"
            }
            if !prefix.hasSuffix("/") {
                prefix += "/"
            }
            if !prefix.hasPrefix("http://") && !prefix.hasPrefix("https://") {
                prefix = "https://" + prefix
            }
            
            let label = item.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? item.key
            let latencyStr = item.latency != nil ? "\(item.latency!)ms" : ""
            let speedStr = item.speed != nil ? String(format: "%.1fMB/s", item.speed!) : ""
            let metricDesc = [latencyStr, speedStr].filter { !$0.isEmpty }.joined(separator: ", ")
            let desc = metricDesc.isEmpty ? "HiWiki 实时同步节点" : "HiWiki 测速: \(metricDesc)"
            
            let icon: String
            if idx == 0 {
                icon = "crown.fill"
            } else if (item.speed ?? 0) > 10 {
                icon = "bolt.fill"
            } else {
                icon = "network"
            }
            
            let node = AccelerationNode(
                id: "hiwiki_\(item.key.replacingOccurrences(of: ".", with: "_"))",
                name: label,
                desc: desc,
                prefix: prefix,
                icon: icon,
                isDirect: false,
                isCustom: false
            )
            newNodes.append(node)
        }
        
        // 保留用户此前自己添加的自定义节点 (isCustom == true)
        let currentCustomNodes = availableNodes.filter { $0.isCustom }
        
        // 官方直连节点保留在列表末尾
        let directNode = defaultNodes.first(where: { $0.isDirect }) ?? AccelerationNode(
            id: "direct",
            name: "官方直连",
            desc: "GitHub 官方直连 (适合海外/科学上网)",
            prefix: "",
            icon: "link",
            isDirect: true,
            isCustom: false
        )
        
        var combined = currentCustomNodes + newNodes
        if !combined.contains(where: { $0.isDirect }) {
            combined.append(directNode)
        }
        
        // 保存并持久化
        availableNodes = combined
        lastSyncDate = Date()
        
        // 如果当前选中的节点不存在于新列表中且不是自定义节点，自动切换到测速最快的第一个节点
        let topNode = newNodes.first
        if !availableNodes.contains(where: { $0.id == currentNode.id }) {
            if let best = topNode {
                currentNode = best
            }
        }
        
        let topKey = okMirrors.first?.key
        return (newNodes.count, topKey)
    }
    
    // MARK: - 测速引擎
    
    /// 对指定节点进行 HTTP 握手测速 (以 GitHub raw/releases 轻量目标进行探测，超时 3.5 秒)
    public static func testLatency(for node: AccelerationNode) async -> Int? {
        let testTarget = "https://raw.githubusercontent.com/QuarkSources/quarksources.github.io/main/dist/quantumsource++.min.json"
        let testURL: URL
        if node.isDirect || node.prefix.isEmpty {
            guard let u = URL(string: testTarget) else { return nil }
            testURL = u
        } else {
            guard let u = URL(string: "\(node.prefix)\(testTarget)") else { return nil }
            testURL = u
        }
        
        var request = URLRequest(url: testURL)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 3.5
        request.setValue("Gnoix-Ping/1.0", forHTTPHeaderField: "User-Agent")
        
        let start = CFAbsoluteTimeGetCurrent()
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, (200...399).contains(http.statusCode) {
                let duration = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
                return max(10, duration)
            }
            return nil
        } catch {
            return nil
        }
    }
}

public extension Notification.Name {
    public static let gnoixAccelerationNodeChanged = Notification.Name("gnoixAccelerationNodeChanged")
    public static let gnoixAccelerationNodesUpdated = Notification.Name("gnoixAccelerationNodesUpdated")
}

// MARK: - HiWiki 镜像测速接口 DTO
public struct HiWikiMirrorSpeedResponse: Codable {
    public let updatedAt: String?
    public let mirrors: [HiWikiMirrorItem]?
}

public struct HiWikiMirrorItem: Codable {
    public let key: String
    public let label: String?
    public let base: String?
    public let pathPrefix: String?
    public let latency: Int?
    public let speed: Double?
    public let status: String?
}
