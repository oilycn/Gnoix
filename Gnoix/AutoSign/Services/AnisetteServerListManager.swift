//
//  AnisetteServerListManager.swift
//  Gnoix
//
//  Created on 2026-10-25.
//

import Foundation
import SwiftUI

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

    /// 记录上次成功登录并签发 Token 的 Anisette 节点，便于后续优先复用同一身份避免触发风控
    public nonisolated static func recordLastGoodServer(_ url: String) {
        let clean = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.hasPrefix("http") else { return }
        UserDefaults.standard.set(clean, forKey: "gnoix_last_good_anisette_url")
    }

    public nonisolated static func lastGoodServer() -> String? {
        let val = UserDefaults.standard.string(forKey: "gnoix_last_good_anisette_url")?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (val?.hasPrefix("http") == true) ? val : nil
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
    
    /// 从 UserDefaults 加载本地缓存
    private func loadCachedServers() {
        if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
           let list = try? JSONDecoder().decode([AnisetteServerItem].self, from: data),
           !list.isEmpty {
            self.servers = list
            if let timeInterval = UserDefaults.standard.object(forKey: Self.lastUpdatedKey) as? Double {
                self.lastFetchDate = Date(timeIntervalSince1970: timeInterval)
            }
        } else {
            self.servers = Self.fallbackServers
        }
    }
    
    /// 保存列表到本地缓存
    private func saveCachedServers(_ list: [AnisetteServerItem]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: Self.cacheKey)
            let now = Date()
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastUpdatedKey)
            self.lastFetchDate = now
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
