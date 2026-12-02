//
//  GnoixModuleContext.swift
//  ModuleKit
//
//  Core 注入给模块的依赖集合。
//  存在的意义：把「模块直接摸全局单例」变成「显式依赖」，从而使模块可以脱离主 App 编译与测试。
//

import Foundation
import SwiftUI

// MARK: - 服务协议（模块只依赖这些抽象，不依赖具体实现）

/// 用户偏好读写
public protocol GnoixPreferencesProviding: AnyObject {
    func bool(forKey key: String) -> Bool
    func integer(forKey key: String) -> Int
    func string(forKey key: String) -> String?
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
}

/// 主题与基础视觉参数
@MainActor
public protocol GnoixThemeProviding: AnyObject {
    var accentColor: Color { get }
    var cardCornerRadius: CGFloat { get }
    var isDarkMode: Bool { get }
}

/// 存储管理（缓存计算、清理、沙盒路径）
public protocol GnoixStorageProviding: AnyObject {
    /// 模块专属目录（宿主保证已创建）
    var dataDirectory: URL { get }
    /// 模块专属缓存目录
    var cacheDirectory: URL { get }
    /// 当前模块占用字节数（供设置页展示）
    func currentUsageBytes() -> Int64
    /// 清理本模块缓存
    func clearCache() throws
}

/// 网络状态
@MainActor
public protocol GnoixNetworkMonitoring: AnyObject {
    var isConnected: Bool { get }
    var isWiFi: Bool { get }
}

/// 统一日志出口（写入宿主系统日志页）
public protocol GnoixLogging: AnyObject {
    func log(_ message: String, level: GnoixLogLevel, tag: String)
}

public enum GnoixLogLevel: Int {
    case info = 0
    case warn = 1
    case error = 2
}

// MARK: - 上下文

/// 模块运行所需的全部外部依赖。
///
/// 装配层负责构造，模块只读使用。
/// 后续若新增服务，通过扩展此结构体添加，避免破坏既有模块。
public struct GnoixModuleContext {
    public let moduleID: String
    public let preferences: GnoixPreferencesProviding
    public let theme: GnoixThemeProviding
    public let storage: GnoixStorageProviding
    public let network: GnoixNetworkMonitoring
    public let logger: GnoixLogging

    public init(
        moduleID: String,
        preferences: GnoixPreferencesProviding,
        theme: GnoixThemeProviding,
        storage: GnoixStorageProviding,
        network: GnoixNetworkMonitoring,
        logger: GnoixLogging
    ) {
        self.moduleID = moduleID
        self.preferences = preferences
        self.theme = theme
        self.storage = storage
        self.network = network
        self.logger = logger
    }
}

// MARK: - 能力协商

/// 宿主对模块能力请求的裁决结果
public enum GnoixCapabilityDecision: Equatable {
    /// 完整可用
    case granted
    /// 可用但降级（例如无 JIT 时以解释模式运行）
    case degraded(reason: String)
    /// 不可用，模块应隐藏或禁用相关功能
    case denied(reason: String)
}
