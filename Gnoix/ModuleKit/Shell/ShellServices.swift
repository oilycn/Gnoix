//
//  ShellServices.swift
//  ModuleKit / Shell
//
//  外壳对模块暴露的服务实现：把 Gnoix 现有的全局单例包装成协议，
//  模块只依赖协议，不再直接摸单例。这是"壳子 + 模块"解耦的关键一层。
//

import Foundation
import GnoixPluginKit
import SwiftUI

// MARK: - 偏好设置

/// 基于 UserDefaults 的偏好实现。
/// 每个模块的 key 自动加 `module.<id>.` 前缀，避免模块间互相污染。
public final class ShellPreferencesService: GnoixPreferencesProviding {
    private let moduleID: String
    private let defaults: UserDefaults

    public init(moduleID: String, defaults: UserDefaults = .standard) {
        self.moduleID = moduleID
        self.defaults = defaults
    }

    private func scoped(_ key: String) -> String {
        "module.\(moduleID).\(key)"
    }

    public func bool(forKey key: String) -> Bool {
        defaults.bool(forKey: scoped(key))
    }

    public func integer(forKey key: String) -> Int {
        defaults.integer(forKey: scoped(key))
    }

    public func string(forKey key: String) -> String? {
        defaults.string(forKey: scoped(key))
    }

    public func object(forKey key: String) -> Any? {
        defaults.object(forKey: scoped(key))
    }

    public func set(_ value: Any?, forKey key: String) {
        if let value {
            defaults.set(value, forKey: scoped(key))
        } else {
            defaults.removeObject(forKey: scoped(key))
        }
    }

    public func removeObject(forKey key: String) {
        defaults.removeObject(forKey: scoped(key))
    }
}

// MARK: - 主题

/// 包装 ThemeManager，模块只读取需要的少量属性
@MainActor
public final class ShellThemeService: GnoixThemeProviding {
    private let theme: ThemeManager

    init(theme: ThemeManager = .shared) {
        self.theme = theme
    }

    public var accentColor: Color { .accentColor }

    public var cardCornerRadius: CGFloat { GnoixLayout.cardCornerRadius }

    public var isDarkMode: Bool {
        switch theme.currentTheme {
        case .dark: return true
        case .light: return false
        default:
            return UITraitCollection.current.userInterfaceStyle == .dark
        }
    }
}

// MARK: - 存储

/// 为每个模块划分独立沙盒目录：Documents/Modules/<moduleID>/{,Cache}
public final class ShellStorageService: GnoixStorageProviding {
    public let dataDirectory: URL
    public let cacheDirectory: URL

    /// 降级初始化：直接用给定目录（目录创建失败时使用）
    init(uncheckedDataDirectory data: URL) {
        let cache = data.appendingPathComponent("Cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        self.dataDirectory = data
        self.cacheDirectory = cache
    }

    public init(moduleID: String) throws {
        let fm = FileManager.default
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let root = documents.appendingPathComponent("Modules", isDirectory: true)
        let data = root.appendingPathComponent(moduleID, isDirectory: true)
        let cache = data.appendingPathComponent("Cache", isDirectory: true)

        try fm.createDirectory(at: data, withIntermediateDirectories: true)
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)

        self.dataDirectory = data
        self.cacheDirectory = cache
    }

    public func currentUsageBytes() -> Int64 {
        Self.directorySize(cacheDirectory)
    }

    public func clearCache() throws {
        let fm = FileManager.default
        let contents = try fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)
        for url in contents {
            try? fm.removeItem(at: url)
        }
    }

    private static func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}

// MARK: - 网络

@MainActor
public final class ShellNetworkService: GnoixNetworkMonitoring {
    private let monitor: NetworkMonitor

    init(monitor: NetworkMonitor = .shared) {
        self.monitor = monitor
    }

    public var isConnected: Bool { monitor.isConnected }

    public var isWiFi: Bool {
        // 与宿主一致：以 en0 是否拿到有效局域网地址为准
        NetworkInterface.isWiFiActive()
    }
}

// MARK: - 日志

/// 统一写入宿主的系统日志页，模块无需自行落盘
public final class ShellLogService: GnoixLogging {
    private let tag: String

    public init(moduleID: String) {
        self.tag = moduleID.capitalized
    }

    public func log(_ message: String, level: GnoixLogLevel, tag: String) {
        // 过滤底部导航栏切页产生的高频生命周期日志（即使已安装的旧版 .gnoixplugin 也会在此拦截，避免影响切换流畅度）
        if level == .info,
           tag == "Lifecycle" || message.contains("模块已激活") || message.contains("模块已挂起") {
            return
        }
        let hostLevel: SystemLogLevel
        switch level {
        case .info: hostLevel = .info
        case .warn: hostLevel = .warn
        case .error: hostLevel = .error
        }
        SystemLogManager.shared.log(message, level: hostLevel, tag: "\(self.tag)/\(tag)")
    }
}

// MARK: - 布局常量（供 Core 与模块共享，逐步替代散落的魔法数字）

public enum GnoixLayout {
    /// 卡片圆角（与现有 14 保持一致，后续统一迁移到此处）
    public static let cardCornerRadius: CGFloat = 14
    public static let cardInsets: CGFloat = 16
    public static let sectionSpacing: CGFloat = 12
}
