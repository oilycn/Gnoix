import Foundation
import GnoixPluginKit
import UIKit

/// 自签安装的第三方应用模型
public struct SideloadedApp: Identifiable, Codable, Equatable {
    public var id: String { bundleID }
    
    /// 应用 Bundle Identifier (如: com.spotify.client；借壳安装时为实际借用的目标 Bundle ID)
    public var bundleID: String
    
    /// 原始未借壳前的 Bundle Identifier（用于商店识别已借壳安装的应用并原位覆盖更新）
    public var originalBundleID: String?
    
    /// 应用名称 (如: Spotify)
    public var appName: String
    
    /// 版本号
    public var version: String
    
    /// 是否为当前宿主应用 (WFTV 自身)
    public var isHostApp: Bool
    
    /// 是否为外部工具（如 SideStore/其他工具）安装的 App
    public var isExternal: Bool
    
    /// 图标 Base64 数据 (可选)
    public var iconBase64: String?
    
    /// 安装时间
    public var installedDate: Date
    
    /// 证书过期时间
    public var expirationDate: Date
    
    /// 本地缓存的已签名 IPA 路径
    public var localIPAPath: String?
    
    /// 签名所使用的证书指纹 SHA1 (用于判定证书更换需覆盖重签)
    public var signedCertSHA1: String?
    
    /// 本次签名实际使用的开发者 Team identifier (可选；旧版本记录无此字段，解码为 nil)
    /// 用于续签时与当前生效 Team 比对：不同 Team 签出的应用无法直接续期描述文件，需全量重签重装
    public var teamID: String?

    /// 本次签名归属的 Apple ID 邮箱（可选；多账号续签时用于自动切换至对应账号）
    public var signedAppleID: String?
    
    /// 是否需要全量重签覆盖安装 (如证书变更、版本更新等)
    public var needsReinstall: Bool

    /// 是否已设为休眠 (Inactive)：已卸载桌面图标释放免费 3 槽位名额，保留本地 IPA 随时一键恢复激活
    public var isInactive: Bool

    /// 设为休眠的时间
    public var deactivatedDate: Date?
    
    enum CodingKeys: String, CodingKey {
        case bundleID, originalBundleID, appName, version, isHostApp, isExternal, iconBase64, installedDate, expirationDate, localIPAPath
        case signedCertSHA1, needsReinstall, isInactive, deactivatedDate, teamID, signedAppleID
    }
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bundleID = try container.decode(String.self, forKey: .bundleID)
        originalBundleID = try container.decodeIfPresent(String.self, forKey: .originalBundleID)
        appName = try container.decode(String.self, forKey: .appName)
        version = try container.decodeIfPresent(String.self, forKey: .version) ?? "1.0"
        isHostApp = try container.decodeIfPresent(Bool.self, forKey: .isHostApp) ?? false
        isExternal = try container.decodeIfPresent(Bool.self, forKey: .isExternal) ?? false
        iconBase64 = try container.decodeIfPresent(String.self, forKey: .iconBase64)
        installedDate = try container.decodeIfPresent(Date.self, forKey: .installedDate) ?? Date()
        expirationDate = try container.decodeIfPresent(Date.self, forKey: .expirationDate) ?? Date()
        localIPAPath = try container.decodeIfPresent(String.self, forKey: .localIPAPath)
        signedCertSHA1 = try container.decodeIfPresent(String.self, forKey: .signedCertSHA1)
        needsReinstall = try container.decodeIfPresent(Bool.self, forKey: .needsReinstall) ?? false
        isInactive = try container.decodeIfPresent(Bool.self, forKey: .isInactive) ?? false
        deactivatedDate = try container.decodeIfPresent(Date.self, forKey: .deactivatedDate)
        teamID = try container.decodeIfPresent(String.self, forKey: .teamID)
        signedAppleID = try container.decodeIfPresent(String.self, forKey: .signedAppleID)
    }
    
    /// 剩余有效天数 (向上取整：如 6天1小时 算 7天)
    public var daysRemaining: Int {
        let remainingSeconds = expirationDate.timeIntervalSince(Date())
        guard remainingSeconds > 0 else { return 0 }
        return Int(ceil(remainingSeconds / 86400.0))
    }
    
    /// 精准剩余时间文本 (如: 6天23小时)
    public var detailedRemainingText: String {
        let now = Date()
        if expirationDate < now { return "已到期" }
        let comps = Calendar.current.dateComponents([.day, .hour], from: now, to: expirationDate)
        let d = comps.day ?? 0
        let h = comps.hour ?? 0
        if d > 0 {
            return "\(d)天\(h)小时"
        } else {
            return "\(max(1, h))小时"
        }
    }
    
    /// 格式化后的具体到期日期时间
    public var formattedExpirationDate: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: expirationDate)
    }
    
    public init(
        bundleID: String,
        originalBundleID: String? = nil,
        appName: String,
        version: String = "1.0",
        isHostApp: Bool = false,
        isExternal: Bool = false,
        iconBase64: String? = nil,
        installedDate: Date = Date(),
        expirationDate: Date = Date().addingTimeInterval(7 * 86400),
        localIPAPath: String? = nil,
        signedCertSHA1: String? = nil,
        teamID: String? = nil,
        signedAppleID: String? = nil,
        needsReinstall: Bool = false,
        isInactive: Bool = false,
        deactivatedDate: Date? = nil
    ) {
        self.bundleID = bundleID
        self.originalBundleID = originalBundleID
        self.appName = appName
        self.version = version
        self.isHostApp = isHostApp
        self.isExternal = isExternal
        self.iconBase64 = iconBase64
        self.installedDate = installedDate
        self.expirationDate = expirationDate
        self.localIPAPath = localIPAPath
        self.signedCertSHA1 = signedCertSHA1
        self.teamID = teamID
        self.signedAppleID = signedAppleID
        self.needsReinstall = needsReinstall
        self.isInactive = isInactive
        self.deactivatedDate = deactivatedDate
    }
}
