//
//  NavigationPreferences.swift
//  Core / Models
//
//  导航与偏好的基础值类型（原在 Models.swift 中段）。
//  这些类型被 Core 的 UserPreferencesManager 直接使用，因此归属 Core，
//  模块只通过 Core 访问，不得依赖外壳其余部分。
//

import Foundation
import SwiftUI

// MARK: - App Launch Page
/// 底部导航页面。
/// `.module(id)` 表示由 ModuleKit 注册表提供的任意插件模块。
/// rawValue 与旧存储完全兼容。
public enum AppLaunchPage: RawRepresentable, Codable, CaseIterable, Identifiable, Hashable {
    case video
    case music
    case novel
    case container
    case customWeb // 历史兼容保留字段，对外不再呈现
    case settings
    /// 任意已注册模块
    case module(String)

    public static var allCases: [AppLaunchPage] {
        return [.video, .music, .novel, .container, .settings]
    }

    public var rawValue: String {
        switch self {
        case .video: return "video"
        case .music: return "music"
        case .novel: return "novel"
        case .container: return "container"
        case .customWeb: return "customWeb"
        case .settings: return "settings"
        case .module(let id): return id
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "video": self = .video
        case "music": self = .music
        case "novel": self = .novel
        case "container": self = .container
        case "customWeb": self = .customWeb
        case "settings": self = .settings
        default:
            guard !rawValue.isEmpty else { return nil }
            self = .module(rawValue)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let page = AppLaunchPage(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "未知页面标识：\(raw)")
        }
        self = page
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var isModulePage: Bool {
        switch self {
        case .container, .settings, .customWeb:
            return false
        case .video, .music, .novel, .module:
            return true
        }
    }

    /// 是否为宿主内置核心页面（不依赖任何外部插件）
    public var isHostBuiltIn: Bool {
        self == .container || self == .settings
    }

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .video: return "视频"
        case .music: return "音乐"
        case .novel: return "小说"
        case .container: return "容器"
        case .customWeb: return "自定义页面"
        case .settings: return "设置"
        case .module(let id): return ModuleDescriptorCatalog.shared.descriptor(for: id)?.title ?? id
        }
    }

    public var icon: String {
        switch self {
        case .video: return "play.rectangle"
        case .music: return "music.note.house"
        case .novel: return "books.vertical"
        case .container: return "shippingbox"
        case .customWeb: return "globe"
        case .settings: return "gearshape"
        case .module(let id): return ModuleDescriptorCatalog.shared.descriptor(for: id)?.iconSystemName ?? "square.grid.2x2"
        }
    }

    public func selectedIcon(isCustomCert: Bool = false) -> String {
        switch self {
        case .video: return "play.rectangle.fill"
        case .music: return "music.note.house.fill"
        case .novel: return "books.vertical.fill"
        case .container: return isCustomCert ? "signature" : "shippingbox.fill"
        case .customWeb: return "globe.asia.australia.fill"
        case .settings: return "gearshape.fill"
        case .module(let id): return ModuleDescriptorCatalog.shared.descriptor(for: id)?.iconSystemName ?? "square.grid.2x2"
        }
    }

    public func unselectedIcon(isCustomCert: Bool = false) -> String {
        switch self {
        case .video: return "play.rectangle"
        case .music: return "music.note.house"
        case .novel: return "books.vertical"
        case .container: return isCustomCert ? "signature" : "shippingbox"
        case .customWeb: return "globe"
        case .settings: return "gearshape"
        case .module(let id): return ModuleDescriptorCatalog.shared.descriptor(for: id)?.iconSystemName ?? "square.grid.2x2"
        }
    }
}

// MARK: - User Preferences
public struct UserPreferences: Codable {
    public var selectedSourceId: UUID?
    public var selectedCategoryId: String? // 保存选中的分类ID
    public var selectedCustomWebPageId: UUID? // 保存选中的自定义页面ID
    public var theme: Theme = .system
    public var autoPlay: Bool = true // 自动播放下一集，默认开启
    public var quality: VideoQuality = .auto
    public var customWebPages: [CustomWebPage] = []
    public var useLocalBookParse: Bool = true // 本地解析模式，默认开启
    public var autoFullScreenOnPlay: Bool = false // 默认竖屏小窗起播，用户可按需开启自动全屏
    public var defaultLaunchPage: AppLaunchPage = .container // 默认启动页面（宿主核心：容器/自签）
    public var tabBarOrder: [AppLaunchPage] = AppLaunchPage.allCases // 底部导航栏顺序
    public var hiddenTabs: [AppLaunchPage] = [] // 隐藏的底部导航栏标签
    public var detachedTab: AppLaunchPage? = nil // 单独分离在导航栏外的底部按钮

    public enum CodingKeys: String, CodingKey {
        case selectedSourceId
        case selectedCategoryId
        case selectedCustomWebPageId
        case theme
        case autoPlay
        case quality
        case customWebPages
        case useLocalBookParse
        case autoFullScreenOnPlay
        case defaultLaunchPage
        case tabBarOrder
        case hiddenTabs
        case detachedTab
    }

    public init(
        selectedSourceId: UUID? = nil,
        selectedCategoryId: String? = nil,
        selectedCustomWebPageId: UUID? = nil,
        theme: Theme = .system,
        autoPlay: Bool = true,
        quality: VideoQuality = .auto,
        customWebPages: [CustomWebPage] = [],
        useLocalBookParse: Bool = true,
        autoFullScreenOnPlay: Bool = false,
        defaultLaunchPage: AppLaunchPage = .container,
        tabBarOrder: [AppLaunchPage] = AppLaunchPage.allCases,
        hiddenTabs: [AppLaunchPage] = [],
        detachedTab: AppLaunchPage? = nil
    ) {
        self.selectedSourceId = selectedSourceId
        self.selectedCategoryId = selectedCategoryId
        self.selectedCustomWebPageId = selectedCustomWebPageId
        self.theme = theme
        self.autoPlay = autoPlay
        self.quality = quality
        self.customWebPages = customWebPages
        self.useLocalBookParse = useLocalBookParse
        self.autoFullScreenOnPlay = autoFullScreenOnPlay
        self.defaultLaunchPage = defaultLaunchPage
        self.tabBarOrder = Self.normalizedTabOrder(tabBarOrder)
        self.hiddenTabs = hiddenTabs.filter { $0 != .settings }
        self.detachedTab = detachedTab
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.selectedSourceId = try container.decodeIfPresent(UUID.self, forKey: .selectedSourceId)
        self.selectedCategoryId = try container.decodeIfPresent(String.self, forKey: .selectedCategoryId)
        self.selectedCustomWebPageId = try container.decodeIfPresent(UUID.self, forKey: .selectedCustomWebPageId)
        self.theme = try container.decodeIfPresent(Theme.self, forKey: .theme) ?? .system
        self.autoPlay = try container.decodeIfPresent(Bool.self, forKey: .autoPlay) ?? true
        self.quality = try container.decodeIfPresent(VideoQuality.self, forKey: .quality) ?? .auto
        self.customWebPages = try container.decodeIfPresent([CustomWebPage].self, forKey: .customWebPages) ?? []
        self.useLocalBookParse = try container.decodeIfPresent(Bool.self, forKey: .useLocalBookParse) ?? true
        self.autoFullScreenOnPlay = try container.decodeIfPresent(Bool.self, forKey: .autoFullScreenOnPlay) ?? false
        self.defaultLaunchPage = try container.decodeIfPresent(AppLaunchPage.self, forKey: .defaultLaunchPage) ?? .container
        let decodedOrder = try container.decodeIfPresent([AppLaunchPage].self, forKey: .tabBarOrder) ?? AppLaunchPage.allCases
        self.tabBarOrder = Self.normalizedTabOrder(decodedOrder)
        let decodedHidden = try container.decodeIfPresent([AppLaunchPage].self, forKey: .hiddenTabs) ?? []
        self.hiddenTabs = decodedHidden.filter { $0 != .settings }
        self.detachedTab = try container.decodeIfPresent(AppLaunchPage.self, forKey: .detachedTab)
    }

    public static func normalizedTabOrder(_ order: [AppLaunchPage]) -> [AppLaunchPage] {
        var result: [AppLaunchPage] = []
        for page in order where !result.contains(page) && page != .customWeb {
            result.append(page)
        }
        for page in AppLaunchPage.allCases where !result.contains(page) {
            result.append(page)
        }
        return result
    }
}

// MARK: - Custom Web Page Model
public struct CustomWebPage: Codable, Identifiable, Equatable {
    public let id: UUID
    public var name: String
    public var url: String
    public var isEnabled: Bool
    
    public init(name: String, url: String, isEnabled: Bool = true) {
        self.id = UUID()
        self.name = name
        self.url = url
        self.isEnabled = isEnabled
    }
}


public enum VideoQuality: String, CaseIterable, Codable {
    case auto = "auto"
    case high = "high"
    case medium = "medium"
    case low = "low"
    
    public var displayName: String {
        switch self {
        case .auto: return "自动"
        case .high: return "高清"
        case .medium: return "标清"
        case .low: return "流畅"
        }
    }
    
    public var iconName: String {
        switch self {
        case .auto: return "wand.and.stars"
        case .high: return "4k.tv"
        case .medium: return "tv"
        case .low: return "wifi"
        }
    }
}
