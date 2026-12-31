import Foundation

/// 市场源类型
public enum MarketSourceType: String, Codable {
    case altstore = "altstore"        // AltStore / SideStore 标准 JSON 源
    case hiwiki = "hiwiki"            // HiWiki GitHub 开源精选实时源
    case github = "github"            // 用户手动订阅的 GitHub 仓库源
}

/// 商店源定义模型
public struct MarketSource: Identifiable, Codable, Equatable, Hashable {
    public let id: String
    public var name: String
    public var urlString: String
    public var iconURLString: String?
    public var sourceDescription: String?
    public var type: MarketSourceType
    public var isBuiltin: Bool
    public var isEnabled: Bool
    public var appsCount: Int
    public var lastUpdatedAt: Date?
    public var syncError: String?
    
    public init(
        id: String = UUID().uuidString,
        name: String,
        urlString: String,
        iconURLString: String? = nil,
        sourceDescription: String? = nil,
        type: MarketSourceType,
        isBuiltin: Bool = false,
        isEnabled: Bool = true,
        appsCount: Int = 0,
        lastUpdatedAt: Date? = nil,
        syncError: String? = nil
    ) {
        self.id = id
        self.name = name
        self.urlString = urlString
        self.iconURLString = iconURLString
        self.sourceDescription = sourceDescription
        self.type = type
        self.isBuiltin = isBuiltin
        self.isEnabled = isEnabled
        self.appsCount = appsCount
        self.lastUpdatedAt = lastUpdatedAt
        self.syncError = syncError
    }
}

// MARK: - AltStore Source JSON 原始模型
public struct AltStoreSourceDTO: Codable {
    public let name: String?
    public let identifier: String?
    public let subtitle: String?
    public let description: String?
    public let iconURL: String?
    public let website: String?
    public let apps: [AltStoreAppDTO]?
}

public struct AltStoreAppDTO: Codable {
    public let name: String?
    public let bundleIdentifier: String?
    public let developerName: String?
    public let subtitle: String?
    public let localizedDescription: String?
    public let iconURL: String?
    public let downloadURL: String?
    public let version: String?
    public let versionDate: String?
    public let size: Int64?
    public let beta: Bool?
    public let versions: [AltStoreVersionDTO]?
}

public struct AltStoreVersionDTO: Codable {
    public let version: String?
    public let date: String?
    public let localizedDescription: String?
    public let downloadURL: String?
    public let size: Int64?
}
