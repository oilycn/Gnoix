import Foundation
import GnoixPluginKit

/// Anisette 工作模式（双轨兜底架构）。
public enum AnisetteMode: String, Codable, CaseIterable {
    /// 端内优先，端内激活或取头失败时自动回退到已配置的远程 Anisette 服务器
    case smartHybrid = "smartHybrid"
    /// 仅使用端内 Anisette（直连 *.apple.com 激活，本地离线派生 OTP，不连第三方节点）
    case onDevice = "onDevice"
    /// 仅使用远程 Anisette 服务器（老用户默认保留此模式）
    case remoteOnly = "remoteOnly"

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AnisetteMode(rawValue: raw) ?? .remoteOnly
    }

    public var title: String {
        switch self {
        case .smartHybrid: return "端内优先 · 远程兜底"
        case .onDevice: return "仅端内引擎"
        case .remoteOnly: return "仅远程服务器"
        }
    }

    public var shortBadge: String {
        switch self {
        case .smartHybrid: return "双轨兜底"
        case .onDevice: return "纯端内"
        case .remoteOnly: return "远程模式"
        }
    }

    public var description: String {
        switch self {
        case .smartHybrid:
            return "优先使用端内原生引擎离线派生设备指纹（零第三方延迟）；端内异常时自动回退到下方配置的远程 Anisette 节点。"
        case .onDevice:
            return "完全在设备本地激活并离线派生 OTP，不向任何第三方 Anisette 服务器发送请求。"
        case .remoteOnly:
            return "仅通过自建或公共远程 Anisette 服务器获取设备指纹，保留原有远程签发链路。"
        }
    }
}

/// 签名通道选择：
/// - automatic：按当前可用凭据自动选择（默认优先独立 P12 证书，没有则 Apple ID 7 天签名）
/// - appleID：Apple ID 7 天签名（AltSign + ZSign 签名，配对 + 回环写入桌面，类似 SideInstaller）
/// - customCertificate：已导入的独立 P12 证书（本地 OTA 直装，无需配对/回环）
public enum SigningRoute: String, Codable, CaseIterable, Identifiable {
    case automatic
    case appleID
    case customCertificate

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .automatic: return "自动选择"
        case .appleID: return "Apple ID 7 天签名"
        case .customCertificate: return "独立 P12 证书"
        }
    }

    public var shortTitle: String {
        switch self {
        case .automatic: return "自动"
        case .appleID: return "Apple ID"
        case .customCertificate: return "P12 证书"
        }
    }

    public var subtitle: String {
        switch self {
        case .automatic:
            return "有独立 P12 证书时优先用 P12，否则用 Apple ID 7 天签名"
        case .appleID:
            return "走 Apple 官方开发者通道签名，需要配对文件与 10.7.0.1 回环通道写入桌面"
        case .customCertificate:
            return "使用已导入 P12 证书签名，走本地 OTA 直装，无需配对/回环"
        }
    }
}

/// 自动自签与续签全局配置
public struct AutoSignConfig: Codable, Equatable {
    public static let defaultAnisetteURL = "https://new.ani.sidestore.io"
    
    // 现代 Android Pixel 7 官方原生特征 (远程 Anisette 节点兼容)
    public static let defaultAndroidClientInfo = "<Pixel 7> <Android;14;UQ1A.240205.002> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    public static let defaultAndroidUserAgent = "akd/1.0 CFNetwork/1496.0.7 Darwin/23.5.0"
    
    // 现代 Windows 10/11 iTunes 特征 (合规 PC 桌面节点)
    public static let defaultWindowsClientInfo = "<PC> <Windows;10.0(0,0);19045> <com.apple.AuthKit/1 (com.apple.iTunes/12.13.2.3)>"
    public static let defaultWindowsUserAgent = "akd/1.0 CFNetwork/1496.0.7 Darwin/23.5.0"
    
    // 现代 macOS 真实节点特征 (AltKeeper 验证方案: Mac15,7 / Mac OS X 15.3.1，修复 -23782: 苹果正则仅匹配 <Mac OS X;)
    public static let defaultMacClientInfo = "<Mac15,7> <Mac OS X;15.3.1;24D70> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    public static let defaultMacUserAgent = "AuthKit/1 (Macintosh; Mac OS X 15.3.1) (com.apple.dt.Xcode/16.2)"
    
    // 默认全局采用 AltKeeper 验证通过的现代 Mac 真实节点特征 (杜绝 Xcode 端点 503 拒收)
    public static let defaultClientInfo = defaultMacClientInfo
    public static let defaultUserAgent = defaultMacUserAgent
    
    /// 工作模式（新安装默认端内优先+远程兜底；老用户保留原有 remoteOnly 配置）
    public var anisetteMode: AnisetteMode
    
    /// 自建 Anisette 服务器地址 (如: https://win.ani.sidestore.io 或自建 http://ip:6969)
    public var anisetteServerURL: String
    
    /// Apple ID 账号 (邮箱)
    public var appleID: String
    
    /// 自动续签触发阈值（0 = 不限制，每次触发都无感更新描述文件；> 0 时仅在剩余天数 <= 该值时续签）
    public var renewThresholdDays: Int
    
    /// 快捷指令安全密钥 (可选，防止未授权调用 URL Scheme)。
    /// 第 4 批 hotd0g 防御：明文不入 UserDefaults，唯一存储为 Keychain 私有组（SecureStore）。
    public static let shortcutsSecretKeychainKey = "gnoix_shortcuts_secret_key"
    public var shortcutsSecretKey: String {
        get {
            SecureStore.value(for: Self.shortcutsSecretKeychainKey) ?? ""
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                SecureStore.removeValue(for: Self.shortcutsSecretKeychainKey)
            } else {
                SecureStore.set(trimmed, for: Self.shortcutsSecretKeychainKey)
            }
        }
    }
    
    /// 按 Apple ID (小写) 记录用户选定的签名 Team (key = appleID 小写, value = Team identifier)；空 = 未选过
    public var selectedTeamIDByAppleID: [String: String]
    
    /// 续签完成后是否发送本地系统通知
    public var sendNotificationOnComplete: Bool
    
    /// 签名所针对的 Bundle ID (默认为当前应用 Bundle ID)
    public var targetBundleID: String
    
    /// 自定义 Client Info (X-MMe-Client-Info)
    public var clientInfo: String
    
    /// 自定义 User Agent (User-Agent)
    public var userAgent: String

    /// 设置页与登录页展示用的 Anisette 摘要副标题
    public var anisetteSummarySubtitle: String {
        let host = URL(string: anisetteServerURL)?.host ?? (anisetteServerURL.isEmpty ? "未配置" : anisetteServerURL)
        switch anisetteMode {
        case .smartHybrid:
            return anisetteServerURL.isEmpty ? "端内优先（未设兜底节点）" : "端内优先 · 兜底: \(host)"
        case .onDevice:
            return "纯端内离线派生"
        case .remoteOnly:
            return anisetteServerURL.isEmpty ? "尚未配置 Anisette 服务器" : "节点: \(host)"
        }
    }
    
    /// 是否保留 LiveContainer 多任务扩展 (LiveProcess) 插件支持浮窗
    public var keepLiveContainerExtensions: Bool
    
    /// 自签安装时是否自动注册并注入 App Group 应用组权限（类似 SideStore / AltStore，兼容 GestaltX / WQFiles 等需要 App Group 的应用）
    public var enableAppGroupsOnSign: Bool

    /// 默认签名通道偏好（每个应用实际使用的通道仍单独记录在 appSigningRoutes）
    public var preferredSigningRoute: SigningRoute

    /// 每个已安装应用实际使用的签名通道（key = 最终 Bundle ID）
    public var appSigningRoutes: [String: SigningRoute]

    /// 安装被免费 Apple ID 3 应用上限拦截时，是否自动调用 3 App 突破插件并重试安装
    public var autoThreeAppBypassEnabled: Bool

    /// 3 App 突破插件是否允许自动联网获取/刷新签名 Profile（关闭后仅使用本地缓存）
    public var allowThreeAppBypassProfileNetwork: Bool
    
    private enum CodingKeys: String, CodingKey {
        case anisetteMode, anisetteServerURL, appleID, renewThresholdDays
        case shortcutsSecretKey // 仅用于兼容读取旧 UD 字段，encode 时不再写出
        case selectedTeamIDByAppleID, sendNotificationOnComplete, targetBundleID
        case clientInfo, userAgent, keepLiveContainerExtensions, enableAppGroupsOnSign
        case preferredSigningRoute, appSigningRoutes
        case autoThreeAppBypassEnabled, allowThreeAppBypassProfileNetwork
    }

    public init(
        anisetteMode: AnisetteMode = .smartHybrid,
        anisetteServerURL: String = defaultAnisetteURL,
        appleID: String = "",
        renewThresholdDays: Int = 0,
        shortcutsSecretKey: String = "",
        selectedTeamIDByAppleID: [String: String] = [:],
        sendNotificationOnComplete: Bool = true,
        targetBundleID: String = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix",
        clientInfo: String = defaultClientInfo,
        userAgent: String = defaultUserAgent,
        keepLiveContainerExtensions: Bool = true,
        enableAppGroupsOnSign: Bool = true,
        preferredSigningRoute: SigningRoute = .automatic,
        appSigningRoutes: [String: SigningRoute] = [:],
        autoThreeAppBypassEnabled: Bool = true,
        allowThreeAppBypassProfileNetwork: Bool = true
    ) {
        self.anisetteMode = anisetteMode
        self.anisetteServerURL = anisetteServerURL
        self.appleID = appleID
        self.renewThresholdDays = renewThresholdDays
        self.selectedTeamIDByAppleID = selectedTeamIDByAppleID
        self.sendNotificationOnComplete = sendNotificationOnComplete
        self.targetBundleID = targetBundleID
        self.clientInfo = clientInfo
        self.userAgent = userAgent
        self.keepLiveContainerExtensions = keepLiveContainerExtensions
        self.enableAppGroupsOnSign = enableAppGroupsOnSign
        self.preferredSigningRoute = preferredSigningRoute
        self.appSigningRoutes = appSigningRoutes
        self.autoThreeAppBypassEnabled = autoThreeAppBypassEnabled
        self.allowThreeAppBypassProfileNetwork = allowThreeAppBypassProfileNetwork
        if !shortcutsSecretKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.shortcutsSecretKey = shortcutsSecretKey
        }
    }
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.anisetteMode = try container.decodeIfPresent(AnisetteMode.self, forKey: .anisetteMode) ?? .remoteOnly
        self.anisetteServerURL = try container.decodeIfPresent(String.self, forKey: .anisetteServerURL) ?? Self.defaultAnisetteURL
        self.appleID = try container.decodeIfPresent(String.self, forKey: .appleID) ?? ""
        self.renewThresholdDays = try container.decodeIfPresent(Int.self, forKey: .renewThresholdDays) ?? 0
        let legacySecret = try container.decodeIfPresent(String.self, forKey: .shortcutsSecretKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !legacySecret.isEmpty, (SecureStore.value(for: Self.shortcutsSecretKeychainKey) ?? "").isEmpty {
            // 升级迁移：旧 UD 配置里的明文 secret 迁入 Keychain；随后 loadCurrent 会重写配置删除该字段
            SecureStore.set(legacySecret, for: Self.shortcutsSecretKeychainKey)
        }
        self.selectedTeamIDByAppleID = try container.decodeIfPresent([String: String].self, forKey: .selectedTeamIDByAppleID) ?? [:]
        self.sendNotificationOnComplete = try container.decodeIfPresent(Bool.self, forKey: .sendNotificationOnComplete) ?? true
        self.targetBundleID = try container.decodeIfPresent(String.self, forKey: .targetBundleID) ?? (Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix")
        self.clientInfo = try container.decodeIfPresent(String.self, forKey: .clientInfo) ?? Self.defaultClientInfo
        self.userAgent = try container.decodeIfPresent(String.self, forKey: .userAgent) ?? Self.defaultUserAgent
        self.keepLiveContainerExtensions = try container.decodeIfPresent(Bool.self, forKey: .keepLiveContainerExtensions) ?? true
        self.enableAppGroupsOnSign = try container.decodeIfPresent(Bool.self, forKey: .enableAppGroupsOnSign) ?? true
        self.preferredSigningRoute = try container.decodeIfPresent(SigningRoute.self, forKey: .preferredSigningRoute) ?? .automatic
        let rawRoutes = try container.decodeIfPresent([String: SigningRoute].self, forKey: .appSigningRoutes) ?? [:]
        // 过滤历史/异常值：只持久化明确通道
        self.appSigningRoutes = rawRoutes.filter { $0.value != .automatic }
        self.autoThreeAppBypassEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoThreeAppBypassEnabled) ?? true
        self.allowThreeAppBypassProfileNetwork = try container.decodeIfPresent(Bool.self, forKey: .allowThreeAppBypassProfileNetwork) ?? true
    }

    /// 编码时绝不写出 shortcutsSecretKey，确保 UD 配置不残留明文 secret。
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(anisetteMode, forKey: .anisetteMode)
        try container.encode(anisetteServerURL, forKey: .anisetteServerURL)
        try container.encode(appleID, forKey: .appleID)
        try container.encode(renewThresholdDays, forKey: .renewThresholdDays)
        try container.encode(selectedTeamIDByAppleID, forKey: .selectedTeamIDByAppleID)
        try container.encode(sendNotificationOnComplete, forKey: .sendNotificationOnComplete)
        try container.encode(targetBundleID, forKey: .targetBundleID)
        try container.encode(clientInfo, forKey: .clientInfo)
        try container.encode(userAgent, forKey: .userAgent)
        try container.encode(keepLiveContainerExtensions, forKey: .keepLiveContainerExtensions)
        try container.encode(enableAppGroupsOnSign, forKey: .enableAppGroupsOnSign)
        try container.encode(preferredSigningRoute, forKey: .preferredSigningRoute)
        try container.encode(appSigningRoutes, forKey: .appSigningRoutes)
        try container.encode(autoThreeAppBypassEnabled, forKey: .autoThreeAppBypassEnabled)
        try container.encode(allowThreeAppBypassProfileNetwork, forKey: .allowThreeAppBypassProfileNetwork)
    }
    
    /// 默认配置
    public static var `default`: AutoSignConfig {
        AutoSignConfig()
    }
    
    public static let storageKey = "gnoix_autosign_config_v1"
    public static let legacyStorageKey = "wftv_autosign_config_v1"
    
    public static func loadCurrent() -> AutoSignConfig {
        let savedData = UserDefaults.standard.data(forKey: storageKey) ?? UserDefaults.standard.data(forKey: legacyStorageKey)
        if let data = savedData,
           var saved = try? JSONDecoder().decode(AutoSignConfig.self, from: data) {
            // 平滑升级：若为旧特征、Pixel 7 或旧版 <macOS;> 标签，自动升级为规范的 Mac OS X 特征 (杜绝 -23782)
            if saved.clientInfo.contains("Pixel") || saved.clientInfo.contains("MacBookAir") || saved.clientInfo.contains("<macOS;") || saved.clientInfo.contains("27.0") {
                saved.clientInfo = Self.defaultMacClientInfo
                saved.userAgent = Self.defaultMacUserAgent
            }
            if saved.userAgent.contains("808.1.4") || saved.userAgent.contains("1496.0.7") || saved.userAgent.contains("26.5.2") {
                saved.userAgent = Self.defaultMacUserAgent
            }
            if saved.anisetteServerURL == "https://win.ani.sidestore.io" || saved.anisetteServerURL.isEmpty || saved.anisetteServerURL == "https://ani3.stikstore.app" {
                saved.anisetteServerURL = Self.defaultAnisetteURL
            }
            // 第 4 批：旧配置中的明文 shortcutsSecretKey 已迁入 Keychain，重写 UD 配置清除该字段
            if let rawData = savedData, rawData.range(of: Data("shortcutsSecretKey".utf8)) != nil,
               let cleaned = try? JSONEncoder().encode(saved) {
                UserDefaults.standard.set(cleaned, forKey: storageKey)
                UserDefaults.standard.removeObject(forKey: legacyStorageKey)
                NSLog("[AutoSignConfig] ✅ 已从 UD 配置移除明文 shortcutsSecretKey")
            }
            return saved
        }
        return AutoSignConfig()
    }
}
