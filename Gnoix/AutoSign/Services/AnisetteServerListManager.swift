//
//  AnisetteServerListManager.swift
//  Gnoix
//
//  Created on 2026-10-25.
//

import Foundation
import SwiftUI
import GnoixPluginKit

/// 单个 Anisette 服务器节点模型
public struct AnisetteServerItem: Identifiable, Codable, Equatable, Hashable {
    public var id: String { address }
    public let name: String
    public let address: String
    public let kind: Int?
    
    public init(name: String, address: String, kind: Int? = 0) {
        self.name = name
        self.address = address
        self.kind = kind
    }
    
    public var kindTitle: String {
        switch kind {
        case 0: return "Linux / Docker"
        case 1: return "Windows ADI"
        case 2: return "macOS 原生"
        default: return "通用"
        }
    }
    
    public var kindBadge: String {
        switch kind {
        case 0: return "Linux"
        case 1: return "Win"
        case 2: return "Mac"
        default: return "Net"
        }
    }
    
    public var iconName: String {
        switch kind {
        case 1: return "desktopcomputer"
        case 2: return "laptopcomputer"
        default: return "server.rack"
        }
    }
}

/// SideStore 服务器列表 JSON 返回体
public struct AnisetteServerListResponse: Codable {
    public let servers: [AnisetteServerItem]
    public let cache: String?
}

/// Anisette 远程服务器列表管理器
@MainActor
public final class AnisetteServerListManager: ObservableObject {
    public static let shared = AnisetteServerListManager()
    
    /// 默认官方列表获取地址
    public static let defaultServersJSONURL = "https://servers.sidestore.io/servers.json"
    
    /// 缓存 Key
    private static let cacheKey = "cached_anisette_servers_v3"
    private static let lastUpdatedKey = "cached_anisette_servers_time_v3"
    public static let lastGoodAnisetteKey = "gnoix_last_good_anisette_url"
    
    /// 核心可靠 fallback 列表 (对齐 siboot 0.21+：优先 macOS ADI 节点与 lillq 测活池，避开易触发 -80046 的 Android ADI 节点)
    public static let fallbackServers: [AnisetteServerItem] = [
        AnisetteServerItem(name: "lillq 测活池 (首选 Mac ADI)", address: "https://anisette.lillq.me", kind: 2),
        AnisetteServerItem(name: "SideStore (New Mac)", address: "https://new.ani.sidestore.io", kind: 2),
        AnisetteServerItem(name: "jkcoxson (Mac)", address: "https://mac-ani.jkcoxson.com", kind: 2),
        AnisetteServerItem(name: "iLoader (Mac)", address: "https://ani.iloader.app", kind: 2),
        AnisetteServerItem(name: "StikStore (推荐备用)", address: "https://ani3.stikstore.app", kind: 2),
        AnisetteServerItem(name: "jkcoxson (Win ADI)", address: "https://ani.jkcoxson.com", kind: 1),
        AnisetteServerItem(name: "SideStore (Win ADI)", address: "https://win.ani.sidestore.io", kind: 1),
        AnisetteServerItem(name: "本地回环节点", address: "http://127.0.0.1:6969", kind: 0)
    ]

    /// 记录上次成功登录并签发 Token 的 Anisette 节点，便于后续优先复用同一身份避免触发风控。
    /// 第 4 批：节点配置以 HMAC 签名文件保存，不再写 UD 明文。
    private static let lastGoodConfigName = "anisette_last_good_server"

    public nonisolated static func recordLastGoodServer(_ url: String) {
        let clean = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.hasPrefix("http") else { return }
        if let data = try? JSONSerialization.data(withJSONObject: ["url": clean]) {
            if SignedConfigStore.write(name: lastGoodConfigName, data: data) {
                UserDefaults.standard.removeObject(forKey: "gnoix_last_good_anisette_url")
            } else {
                NSLog("[AnisetteServerList] ⚠️ lastGood 节点配置签名写入失败，保留旧配置")
            }
        }
    }

    public nonisolated static func lastGoodServer() -> String? {
        if SignedConfigStore.hasFile(name: lastGoodConfigName) {
            guard let data = SignedConfigStore.read(name: lastGoodConfigName),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let raw = obj["url"] as? String else {
                return nil
            }
            let val = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return val.hasPrefix("http") ? val : nil
        }
        if let legacy = UserDefaults.standard.string(forKey: "gnoix_last_good_anisette_url") {
            let val = legacy.trimmingCharacters(in: .whitespacesAndNewlines)
            if val.hasPrefix("http") {
                if let data = try? JSONSerialization.data(withJSONObject: ["url": val]),
                   SignedConfigStore.write(name: lastGoodConfigName, data: data) {
                    UserDefaults.standard.removeObject(forKey: "gnoix_last_good_anisette_url")
                }
                return val
            }
            UserDefaults.standard.removeObject(forKey: "gnoix_last_good_anisette_url")
        }
        return nil
    }
    
    // MARK: - P2-1 节点健康记录（建议层韧性）
    
    /// 单个 Anisette 节点的健康记录：连续失败次数、最近成败时间、最近一次成功延迟。
    /// 仅用于设置页展示与「建议切换」提示（P2-3），不参与任何自动选路/自动重试决策。
    public struct ServerHealth: Codable, Equatable {
        public var consecutiveFailures: Int = 0
        public var lastSuccessAt: Date? = nil
        public var lastFailureAt: Date? = nil
        public var lastLatencyMs: Int? = nil
        
        public init() {}
    }
    
    private static let healthKey = "gnoix_anisette_server_health_v1"
    private static let healthConfigName = "anisette_server_health"
    private static let serversConfigName = "anisette_servers_cache"
    private static let healthLock = NSLock()
    private nonisolated(unsafe) static var healthCache: [String: ServerHealth]?

    private struct CachedServersPayload: Codable {
        let servers: [AnisetteServerItem]
        let updatedAt: Double?
    }

    /// 非主线程可读的在线缓存节点地址列表，供非 UI 层健康建议与 UI 侧保持同口径
    public nonisolated static func cachedServerAddresses() -> [String] {
        let data: Data?
        if SignedConfigStore.hasFile(name: serversConfigName) {
            data = SignedConfigStore.read(name: serversConfigName)
        } else {
            data = SignedConfigStore.loadMigratingLegacy(
                name: serversConfigName,
                legacyUserDefaultsKey: "cached_anisette_servers_v3",
                validate: { raw in
                    ((try? JSONDecoder().decode([AnisetteServerItem].self, from: raw))?.isEmpty == false)
                }
            )
        }
        guard let data else { return [] }
        if let payload = try? JSONDecoder().decode(CachedServersPayload.self, from: data) {
            return payload.servers.map { $0.address }
        }
        if let list = try? JSONDecoder().decode([AnisetteServerItem].self, from: data) {
            return list.map { $0.address }
        }
        return []
    }
    
    /// 节点 URL 归一化键（与 AnisetteClient.normalizeBaseURL 同口径：trim、缺 scheme 补 https://、去尾斜杠）
    public nonisolated static func normalizedServerKey(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        let lower = trimmed.lowercased()
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") {
            trimmed = "https://" + trimmed
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }
    
    private nonisolated static func loadHealthRecords() -> [String: ServerHealth] {
        if let cached = healthCache { return cached }
        var records: [String: ServerHealth] = [:]
        let data: Data?
        if SignedConfigStore.hasFile(name: healthConfigName) {
            data = SignedConfigStore.read(name: healthConfigName)
        } else {
            data = SignedConfigStore.loadMigratingLegacy(
                name: healthConfigName,
                legacyUserDefaultsKey: healthKey,
                validate: { raw in
                    (try? JSONDecoder().decode([String: ServerHealth].self, from: raw)) != nil
                }
            )
        }
        if let data,
           let decoded = try? JSONDecoder().decode([String: ServerHealth].self, from: data) {
            records = decoded
        }
        healthCache = records
        return records
    }
    
    private nonisolated static func saveHealthRecords(_ records: [String: ServerHealth]) {
        healthCache = records
        if let data = try? JSONEncoder().encode(records) {
            if SignedConfigStore.write(name: healthConfigName, data: data) {
                UserDefaults.standard.removeObject(forKey: healthKey)
            } else {
                NSLog("[AnisetteServerList] ⚠️ 节点健康配置签名写入失败，保留旧配置")
            }
        }
    }
    
    /// 记录一次节点请求成功（清零连续失败，记时间与延迟）
    public nonisolated static func recordAnisetteSuccess(serverURL: String, latencyMs: Int) {
        let key = normalizedServerKey(serverURL)
        guard !key.isEmpty else { return }
        healthLock.lock()
        defer { healthLock.unlock() }
        var records = loadHealthRecords()
        var health = records[key] ?? ServerHealth()
        health.consecutiveFailures = 0
        health.lastSuccessAt = Date()
        health.lastLatencyMs = latencyMs
        records[key] = health
        saveHealthRecords(records)
    }
    
    /// 记录一次节点请求失败（连续失败 +1，记时间）
    public nonisolated static func recordAnisetteFailure(serverURL: String) {
        let key = normalizedServerKey(serverURL)
        guard !key.isEmpty else { return }
        healthLock.lock()
        defer { healthLock.unlock() }
        var records = loadHealthRecords()
        var health = records[key] ?? ServerHealth()
        health.consecutiveFailures += 1
        health.lastFailureAt = Date()
        records[key] = health
        saveHealthRecords(records)
    }
    
    public nonisolated static func healthRecord(forServerURL serverURL: String) -> ServerHealth? {
        let key = normalizedServerKey(serverURL)
        guard !key.isEmpty else { return nil }
        healthLock.lock()
        defer { healthLock.unlock() }
        return loadHealthRecords()[key]
    }
    
    public nonisolated static func allHealthRecords() -> [String: ServerHealth] {
        healthLock.lock()
        defer { healthLock.unlock() }
        return loadHealthRecords()
    }
    
    /// P2-3 建议逻辑：当前节点连续失败 ≥3 次时，从候选里挑一个「有成功记录且当前无连续失败」的节点（取最近成功者）。
    /// 纯建议：不切换配置、不触发重试。无合适候选返回 nil。
    public nonisolated static func suggestedHealthyServer(excluding currentURL: String, candidates: [String]) -> String? {
        let currentKey = normalizedServerKey(currentURL)
        guard let currentHealth = healthRecord(forServerURL: currentURL),
              currentHealth.consecutiveFailures >= 3 else { return nil }
        var best: (address: String, successAt: Date)?
        for candidate in candidates {
            let key = normalizedServerKey(candidate)
            guard !key.isEmpty, key != currentKey else { continue }
            guard let health = healthRecord(forServerURL: candidate),
                  health.consecutiveFailures == 0,
                  let successAt = health.lastSuccessAt else { continue }
            if best == nil || successAt > best!.successAt {
                best = (candidate, successAt)
            }
        }
        return best?.address
    }
    
    @Published public private(set) var servers: [AnisetteServerItem] = []
    @Published public private(set) var isLoading: Bool = false
    @Published public private(set) var lastFetchDate: Date? = nil
    @Published public private(set) var statusMessage: String? = nil
    
    private init() {
        loadCachedServers()
        // 启动时若列表为空或只有 fallback，异步发起后台拉取
        Task {
            await fetchServers(force: false)
        }
    }
    
    /// 从 HMAC 签名文件加载本地缓存（兼容迁移旧 UD 明文）
    private func loadCachedServers() {
        let data: Data?
        if SignedConfigStore.hasFile(name: Self.serversConfigName) {
            data = SignedConfigStore.read(name: Self.serversConfigName)
        } else {
            data = SignedConfigStore.loadMigratingLegacy(
                name: Self.serversConfigName,
                legacyUserDefaultsKey: Self.cacheKey,
                validate: { raw in
                    ((try? JSONDecoder().decode([AnisetteServerItem].self, from: raw))?.isEmpty == false)
                }
            )
            if data != nil {
                UserDefaults.standard.removeObject(forKey: Self.lastUpdatedKey)
            }
        }
        if let data {
            if let payload = try? JSONDecoder().decode(CachedServersPayload.self, from: data),
               !payload.servers.isEmpty {
                self.servers = payload.servers
                if let ts = payload.updatedAt {
                    self.lastFetchDate = Date(timeIntervalSince1970: ts)
                }
                return
            }
            if let list = try? JSONDecoder().decode([AnisetteServerItem].self, from: data), !list.isEmpty {
                self.servers = list
                if let timeInterval = UserDefaults.standard.object(forKey: Self.lastUpdatedKey) as? Double {
                    self.lastFetchDate = Date(timeIntervalSince1970: timeInterval)
                }
                return
            }
        }
        self.servers = Self.fallbackServers
    }
    
    /// 保存列表到 HMAC 签名文件
    private func saveCachedServers(_ list: [AnisetteServerItem]) {
        let now = Date()
        let payload = CachedServersPayload(servers: list, updatedAt: now.timeIntervalSince1970)
        if let data = try? JSONEncoder().encode(payload) {
            if SignedConfigStore.write(name: Self.serversConfigName, data: data) {
                UserDefaults.standard.removeObject(forKey: Self.cacheKey)
                UserDefaults.standard.removeObject(forKey: Self.lastUpdatedKey)
                self.lastFetchDate = now
            } else {
                NSLog("[AnisetteServerList] ⚠️ 节点缓存签名写入失败，保留旧配置等待重试")
            }
        }
    }
    
    /// 从远程拉取最新服务器列表
    /// - Parameter force: 是否强制网络刷新
    public func fetchServers(force: Bool = false) async {
        if isLoading { return }
        
        // 若已有缓存且更新未超过 12 小时且非强制刷新，则复用缓存
        if !force, let lastDate = lastFetchDate, Date().timeIntervalSince(lastDate) < 12 * 3600, !servers.isEmpty {
            return
        }
        
        isLoading = true
        statusMessage = "正在拉取在线服务器列表..."
        
        defer {
            isLoading = false
        }
        
        guard let url = URL(string: Self.defaultServersJSONURL) else {
            statusMessage = "无效的服务器列表获取地址"
            return
        }
        
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 10.0
            request.cachePolicy = force ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            
            let (data, response) = try await URLSession.shared.data(for: request)
            
            guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                throw NSError(domain: "AnisetteServerList", code: code, userInfo: [NSLocalizedDescriptionKey: "服务器响应异常状态码: \(code)"])
            }
            
            let decoded = try JSONDecoder().decode(AnisetteServerListResponse.self, from: data)
            
            // 过滤无效地址并规范化
            var remoteList = decoded.servers.compactMap { item -> AnisetteServerItem? in
                let trimmedAddr = item.address.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedAddr.isEmpty, (trimmedAddr.lowercased().hasPrefix("http://") || trimmedAddr.lowercased().hasPrefix("https://")) else {
                    return nil
                }
                let cleanName = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
                return AnisetteServerItem(name: cleanName.isEmpty ? trimmedAddr : cleanName, address: trimmedAddr, kind: item.kind)
            }
            
            // 确保 lillq 测活池与 StikStore 推荐节点始终排在最前面
            let hasLillq = remoteList.contains { $0.address.contains("anisette.lillq.me") }
            if !hasLillq {
                remoteList.insert(AnisetteServerItem(name: "lillq 测活池 (首选 Mac ADI)", address: "https://anisette.lillq.me", kind: 2), at: 0)
            }
            let hasStikStore = remoteList.contains { $0.address.contains("stikstore.app") }
            if !hasStikStore {
                remoteList.insert(AnisetteServerItem(name: "StikStore (推荐备用)", address: "https://ani3.stikstore.app", kind: 2), at: min(1, remoteList.count))
            }
            let hasLoopback = remoteList.contains { $0.address.contains("127.0.0.1") || $0.address.contains("localhost") }
            if !hasLoopback {
                remoteList.append(AnisetteServerItem(name: "本地回环 (127.0.0.1)", address: "http://127.0.0.1:6969", kind: 0))
            }
            
            self.servers = remoteList
            self.saveCachedServers(remoteList)
            self.statusMessage = "✅ 成功获取 \(remoteList.count) 个可用节点"
        } catch {
            if self.servers.isEmpty {
                self.servers = Self.fallbackServers
            }
            self.statusMessage = "获取在线列表失败，使用本地预设缓存"
        }
    }
}
