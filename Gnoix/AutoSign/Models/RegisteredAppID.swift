import Foundation
import GnoixPluginKit

/// 苹果官方开发者平台登记的 App ID 实体
public struct RegisteredAppID: Identifiable, Codable, Equatable {
    public var id: String { identifier }
    
    /// 应用显示名称
    public var name: String
    
    /// 苹果开发者后台唯一 App ID 标识
    public var identifier: String
    
    /// Bundle Identifier (如: cn.oily.app.ABCDE12345)
    public var bundleIdentifier: String
    
    /// 苹果服务端记录的到期释放时间 (免费开发者为 7 天滚动释放)
    public var expirationDate: Date?
    
    /// 剩余有效天数 (向上取整：如 6天1小时 算 7天)
    public var daysRemaining: Int {
        guard let exp = expirationDate else { return 0 }
        let remainingSeconds = exp.timeIntervalSince(Date())
        guard remainingSeconds > 0 else { return 0 }
        return Int(ceil(remainingSeconds / 86400.0))
    }
    
    /// 精确剩余时间描述 (如: 6天18小时)
    public var detailedRemainingText: String {
        guard let exp = expirationDate else { return "长期有效" }
        let now = Date()
        if exp < now { return "已到期释放" }
        let comps = Calendar.current.dateComponents([.day, .hour], from: now, to: exp)
        let d = comps.day ?? 0
        let h = comps.hour ?? 0
        if d > 0 {
            return "\(d)天\(h)小时"
        } else {
            return "\(max(1, h))小时"
        }
    }
    
    /// 格式化后的具体释放日期时间
    public var formattedExpirationDate: String {
        guard let exp = expirationDate else { return "无过期限制" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: exp)
    }
    
    /// 是否与真机应用签名描述文件精准对齐 (true: 真实证书 profile 到期; false: 官方 7 天滚动释放)
    public var isAlignedWithProfile: Bool = false
    
    /// 初次在苹果开发者中心检测到登记的时间
    public var registeredAt: Date?
    
    /// 是否已在苹果开发者中心被删除/注销（但仍在 7 天滚动冷却占用期内）
    public var isRemovedFromApple: Bool = false
    
    /// 检测到从苹果列表消失（注销）的时间
    public var removedAt: Date?
    
    public init(
        name: String,
        identifier: String,
        bundleIdentifier: String,
        expirationDate: Date? = nil,
        isAlignedWithProfile: Bool = false,
        registeredAt: Date? = nil,
        isRemovedFromApple: Bool = false,
        removedAt: Date? = nil
    ) {
        self.name = name
        self.identifier = identifier
        self.bundleIdentifier = bundleIdentifier
        self.expirationDate = expirationDate
        self.isAlignedWithProfile = isAlignedWithProfile
        self.registeredAt = registeredAt
        self.isRemovedFromApple = isRemovedFromApple
        self.removedAt = removedAt
    }
    
    private enum CodingKeys: String, CodingKey {
        case name
        case identifier
        case bundleIdentifier
        case expirationDate
        case isAlignedWithProfile
        case registeredAt
        case isRemovedFromApple
        case removedAt
    }
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        self.identifier = try container.decode(String.self, forKey: .identifier)
        self.bundleIdentifier = try container.decode(String.self, forKey: .bundleIdentifier)
        self.expirationDate = try container.decodeIfPresent(Date.self, forKey: .expirationDate)
        self.isAlignedWithProfile = try container.decodeIfPresent(Bool.self, forKey: .isAlignedWithProfile) ?? false
        self.registeredAt = try container.decodeIfPresent(Date.self, forKey: .registeredAt)
        self.isRemovedFromApple = try container.decodeIfPresent(Bool.self, forKey: .isRemovedFromApple) ?? false
        self.removedAt = try container.decodeIfPresent(Date.self, forKey: .removedAt)
    }
}
