//
//  GnoixUsageStatsService.swift
//  Gnoix
//
//  隐私友好的匿名使用人数统计服务：
//  - 仅使用本地随机生成的匿名安装 UUID（绝不采集 Apple ID、UDID、IP 或任何个人信息）
//  - 每日最多上报一次轻量心跳
//
//  客户端不再内置任何 Cloudflare R2 密钥：心跳统一发送到 Cloudflare Worker
//  （见 scripts/cloudflare/README.md），由 Worker 用服务端密钥写入 R2 并聚合 stats.json。
//

import Foundation

public final class GnoixUsageStatsService {
    public static let shared = GnoixUsageStatsService()

    /// 心跳上报地址（Cloudflare Worker）
    private let heartbeatURL = URL(string: "https://backend.gnoix.com/api/heartbeat")!

    private let anonIDKey = "GnoixAnalytics_AnonymousID_v1"
    private let lastPingDayKey = "GnoixAnalytics_LastPingDay_v1"
    private let stateLock = NSLock()
    private var isReporting = false

    private static let beijingTimeZone = TimeZone(secondsFromGMT: 8 * 3600)!

    private init() {}

    /// 宿主冷启动后后台静默执行（不阻塞主线程，每日仅上报 1 次）
    public func reportDailyActiveIfNeeded() {
        let todayStr = Self.todayDateString()
        let ud = UserDefaults.standard
        if ud.string(forKey: lastPingDayKey) == todayStr {
            return
        }

        let anonID: String
        if let existing = ud.string(forKey: anonIDKey), !existing.isEmpty {
            anonID = existing
        } else {
            let fresh = UUID().uuidString.lowercased()
            ud.set(fresh, forKey: anonIDKey)
            anonID = fresh
        }

        // 启动和回到前台可能同时触发，合并为一次上报，避免重复请求
        let alreadyReporting = stateLock.withLock { () -> Bool in
            if isReporting { return true }
            isReporting = true
            return false
        }
        if alreadyReporting { return }

        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let buildNum = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.withLock { self.isReporting = false }
            }
            // 错峰延迟 3 秒，确保绝不影响首屏启动流畅度
            try? await Task.sleep(nanoseconds: 3_000_000_000)

            let payload: [String: Any] = [
                "id": anonID,
                "v": appVer,
                "b": buildNum,
                "day": todayStr,
                "ts": Int(Date().timeIntervalSince1970)
            ]
            guard let bodyData = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return }

            var request = URLRequest(url: self.heartbeatURL)
            request.httpMethod = "POST"
            request.httpBody = bodyData
            request.timeoutInterval = 8
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")

            guard let (_, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                return
            }

            await MainActor.run {
                UserDefaults.standard.set(todayStr, forKey: self.lastPingDayKey)
            }
        }
    }

    private static func todayDateString(_ date: Date = Date()) -> String {
        let fmt = DateFormatter()
        fmt.timeZone = beijingTimeZone
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: date)
    }
}
