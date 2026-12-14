//
//  MarketAppInstallHelper.swift
//  Gnoix
//
//  商店应用本地安装与更新状态检测辅助器
//

import Foundation
import UIKit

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
    
    /// 清洗版本字符串并对比版本高低（最多取前 3 个数字段，例如 v1.1.1.1 忽略后面的 .1，只取 1.1.1）
    public static func isNewerVersion(market: String, local: String) -> Bool {
        func parseVersion3(_ v: String) -> [Int] {
            var str = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if str.hasPrefix("v") || str.hasPrefix("V") {
                str.removeFirst()
            }
            guard !str.isEmpty else { return [0, 0, 0] }
            
            let parts = str.components(separatedBy: ".")
            var nums: [Int] = []
            for part in parts.prefix(3) {
                let digits = part.prefix(while: { $0.isNumber })
                if let n = Int(digits) {
                    nums.append(n)
                } else {
                    nums.append(0)
                }
            }
            while nums.count < 3 {
                nums.append(0)
            }
            return nums
        }
        
        let cleanM = market.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanL = local.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanM.isEmpty && !cleanL.isEmpty else { return false }
        
        let m = parseVersion3(cleanM)
        let l = parseVersion3(cleanL)
        
        for i in 0..<3 {
            if m[i] > l[i] {
                return true
            } else if m[i] < l[i] {
                return false
            }
        }
        return false
    }
    
    /// 在已安装的桌面自签列表中匹配对应的商店应用（兼容原始 Bundle ID、去团队后缀 ID、借壳记录的 originalBundleID 以及名称匹配）
    public static func matchSideloadedApp(
        for app: IPAMarketApp,
        sideloadedApps: [SideloadedApp]? = nil
    ) -> SideloadedApp? {
        let sApps = sideloadedApps ?? AutoSignManager.shared.sideloadedApps
        let cleanBundleId = app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let normMarketBundleId = cleanBundleId.isEmpty ? "" : IPAParserService.stripAllTeamIDSuffixes(from: cleanBundleId).lowercased()
        let cleanTitle = app.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // 1. 优先精确匹配 bundleID / originalBundleID（借壳前的原始 ID）/ 去团队后缀 ID
        if !cleanBundleId.isEmpty {
            if let exact = sApps.first(where: { item in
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
            }) {
                return exact
            }
        }

        // 2. 兜底按应用名匹配（兼容旧版本借壳安装、尚未写入 originalBundleID 的应用）
        guard !cleanTitle.isEmpty else { return nil }
        return sApps.first(where: { item in
            let itemName = item.appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !itemName.isEmpty && (itemName == cleanTitle || itemName.hasPrefix(cleanTitle) || cleanTitle.hasPrefix(itemName))
        })
    }

    /// 返回商店应用在桌面自签中实际生效的 Bundle ID（若为借壳安装，返回借用的壳 Bundle ID，供商店一键更新原位覆盖）
    public static func matchedSideloadedBundleID(
        for app: IPAMarketApp,
        sideloadedApps: [SideloadedApp]? = nil
    ) -> String? {
        guard let matched = matchSideloadedApp(for: app, sideloadedApps: sideloadedApps),
              !matched.isHostApp else {
            return nil
        }
        let installedID = matched.bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !installedID.isEmpty else { return nil }
        // 仅当存在借壳记录或实际已装 Bundle ID 与商店原始 ID 不一致时才透传覆盖 ID，避免影响常规安装
        let cleanMarketID = app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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

    /// 检测商店应用的本地安装与更新状态
    public static func checkInstallStatus(
        for app: IPAMarketApp,
        containerApps: [ContainerAppItem]? = nil,
        sideloadedApps: [SideloadedApp]? = nil
    ) -> MarketAppInstallStatus {
        let cApps = containerApps ?? GnoixContainerManager.shared.installedApps
        let sApps = sideloadedApps ?? AutoSignManager.shared.sideloadedApps
        
        let cleanBundleId = app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanTitle = app.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let marketVersion = app.version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        
        // 1. 优先在沙盒容器中匹配
        if let containerApp = cApps.first(where: { item in
            if let target = cleanBundleId, !target.isEmpty, item.bundleId.lowercased() == target {
                return true
            }
            let itemName = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !cleanTitle.isEmpty && (itemName == cleanTitle || itemName.hasPrefix(cleanTitle) || cleanTitle.hasPrefix(itemName))
        }) {
            let localVer = containerApp.version
            if !marketVersion.isEmpty && isNewerVersion(market: marketVersion, local: localVer) {
                return .updateAvailable(installedVersion: localVer, latestVersion: marketVersion, destination: .sandbox)
            } else {
                return .installed(version: localVer, destination: .sandbox)
            }
        }
        
        // 2. 其次在桌面自签应用中匹配（含借壳安装）
        if let sideloadedApp = matchSideloadedApp(for: app, sideloadedApps: sApps) {
            let localVer = sideloadedApp.version
            if !marketVersion.isEmpty && isNewerVersion(market: marketVersion, local: localVer) {
                return .updateAvailable(installedVersion: localVer, latestVersion: marketVersion, destination: .springboard)
            } else {
                return .installed(version: localVer, destination: .springboard)
            }
        }
        
        return .notInstalled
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

            let cleanBundleId = app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let cleanTitle = app.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            if let containerApp = cApps.first(where: { item in
                if let target = cleanBundleId, !target.isEmpty, item.bundleId.lowercased() == target {
                    return true
                }
                let itemName = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return !cleanTitle.isEmpty && (itemName == cleanTitle || itemName.hasPrefix(cleanTitle) || cleanTitle.hasPrefix(itemName))
            }) {
                if isNewerVersion(market: marketVersion, local: containerApp.version) {
                    containerIDs.insert(containerApp.id)
                }
                continue
            }

            if let sideloadedApp = matchSideloadedApp(for: app, sideloadedApps: sApps),
               isNewerVersion(market: marketVersion, local: sideloadedApp.version) {
                sideloadedBundleIDs.insert(sideloadedApp.bundleID)
            }
        }

        return (containerIDs, sideloadedBundleIDs)
    }
}
