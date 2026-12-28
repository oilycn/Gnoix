import Foundation

/// 证书状态枚举
public enum CertStatus: String, Codable {
    case valid = "有效"
    case expiringSoon = "即将过期"
    case expired = "已过期"
    case unknown = "未检测"
    
    public var colorName: String {
        switch self {
        case .valid: return "systemGreen"
        case .expiringSoon: return "systemOrange"
        case .expired: return "systemRed"
        case .unknown: return "systemGray"
        }
    }
}

/// 证书与描述文件详细信息
public struct AppleCertInfo: Codable, Equatable {
    /// 证书名称 (例如: Apple Development: xxx@xxx.com)
    public var certificateName: String
    
    /// 开发者团队 ID (Team ID)
    public var teamID: String
    
    /// 开发者团队名称
    public var teamName: String?
    
    /// 描述文件 UUID
    public var profileUUID: String?
    
    /// 证书到期时间
    public var expirationDate: Date?
    
    /// 证书创建时间
    public var creationDate: Date?
    
    /// 描述文件内包含的设备 UDID 数量
    public var provisionedDeviceCount: Int
    
    /// 证书 SHA1 指纹 (Hex，大写)
    public var fingerprint: String?
    
    /// 剩余有效天数 (负数表示已过期，向上取整：如 6天1小时 算 7天)
    public var daysRemaining: Int {
        guard let expirationDate = expirationDate else { return -1 }
        let remainingSeconds = expirationDate.timeIntervalSince(Date())
        if remainingSeconds < 0 {
            return -1
        }
        return Int(ceil(remainingSeconds / 86400.0))
    }
    
    /// 剩余有效小时数
    public var hoursRemaining: Int {
        guard let expirationDate = expirationDate else { return -1 }
        let diff = Calendar.current.dateComponents([.hour], from: Date(), to: expirationDate)
        return diff.hour ?? 0
    }
    
    /// 格式化后的具体到期日期时间 (真实数据，非写死)
    public var formattedExpirationDate: String {
        guard let expirationDate = expirationDate else { return "无到期记录" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: expirationDate)
    }
    
    /// 精确剩余倒计时文本
    public var detailedRemainingText: String {
        guard let expirationDate = expirationDate else { return "未检测" }
        let now = Date()
        if expirationDate < now { return "已过期" }
        let comps = Calendar.current.dateComponents([.day, .hour], from: now, to: expirationDate)
        let d = comps.day ?? 0
        let h = comps.hour ?? 0
        if d > 0 {
            return "\(d)天\(h)小时"
        } else {
            return "\(max(1, h))小时"
        }
    }
    
    /// 当前状态评估
    public var status: CertStatus {
        guard let expirationDate = expirationDate else { return .unknown }
        if expirationDate < Date() {
            return .expired
        } else if daysRemaining <= 3 {
            return .expiringSoon
        } else {
            return .valid
        }
    }
    
    public init(
        certificateName: String = "未检测到已安装证书",
        teamID: String = "未知",
        teamName: String? = nil,
        profileUUID: String? = nil,
        expirationDate: Date? = nil,
        creationDate: Date? = nil,
        provisionedDeviceCount: Int = 0,
        fingerprint: String? = nil
    ) {
        self.certificateName = certificateName
        self.teamID = teamID
        self.teamName = teamName
        self.profileUUID = profileUUID
        self.expirationDate = expirationDate
        self.creationDate = creationDate
        self.provisionedDeviceCount = provisionedDeviceCount
        self.fingerprint = fingerprint
    }
}

/// 苹果开发者后台云端证书条目
public struct CloudCertItem: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let machineName: String?
    public let serialNumber: String
    public let status: String
    public let expirationDate: Date?
    public let sha1: String?
    public let isRevoked: Bool
    public var relatedApps: [String]
    
    /// 优先显示签发工具/设备名（machineName），缺失时回退证书名
    public var displaySourceTitle: String {
        if let m = machineName?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
            return m
        }
        return name
    }
    
    public var formattedExpirationDate: String {
        guard let exp = expirationDate else { return "无到期记录" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: exp)
    }
    
    public var remainingDaysText: String {
        guard let exp = expirationDate else { return "长期" }
        let now = Date()
        if exp < now { return "已到期" }
        let days = max(0, Int(ceil(exp.timeIntervalSince(now) / 86400.0)))
        return "剩余 \(days) 天"
    }
    
    public init(
        id: String,
        name: String,
        machineName: String? = nil,
        serialNumber: String,
        status: String,
        expirationDate: Date?,
        sha1: String?,
        isRevoked: Bool,
        relatedApps: [String] = []
    ) {
        self.id = id
        self.name = name
        self.machineName = machineName
        self.serialNumber = serialNumber
        self.status = status
        self.expirationDate = expirationDate
        self.sha1 = sha1
        self.isRevoked = isRevoked
        self.relatedApps = relatedApps
    }
}
