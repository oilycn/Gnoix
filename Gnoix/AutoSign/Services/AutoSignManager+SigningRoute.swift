import Foundation
import Darwin
import GnoixPluginKit

@MainActor
extension AutoSignManager {
    // MARK: - 双签名通道（Apple ID 7 天签名 / 独立 P12 证书）

    /// 当前是否处于「直签 / 分发证书模式」（仅由当前运行宿主本身是否由 Ad-Hoc / Enterprise 分发证书签名决定）。
    /// 当宿主为 Apple ID 签名且额外导入了独立 P12 证书时，沙盒多开/免 JIT 与 P12 桌面签名双通道完全共存，互不冲突。
    public var isAdHocDirectSignMode: Bool {
        SigningEngine.shared.isHostDistributionSigned
    }

    /// 是否已配置 Apple ID 账号凭据/会话（仅判断账号通道是否可用，不要求当前必须登录态在线）。
    public var isAppleIDSigningAvailable: Bool {
        let configuredID = config.appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedID = (SecureStore.value(for: "gnoix_apple_id")
            ?? SecureStore.value(for: "wftv_apple_id")
            ?? SigningBackendRegistry.shared.current.getSavedAppleID()
            ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasAccountID = !configuredID.isEmpty || !storedID.isEmpty
        guard hasAccountID else { return false }

        let hasSession = isLoggedInApple
            || AppleAuthService.shared.isLoggedIn
            || AppleAuthService.shared.getStoredSessionToken() != nil
            || SigningBackendRegistry.shared.current.hasSavedSession(appleID: configuredID.isEmpty ? storedID : configuredID)
            || SigningBackendRegistry.shared.current.hasSavedSession(appleID: "")
        let storedPassword = SecureStore.value(for: "gnoix_apple_password")
            ?? SecureStore.value(for: "wftv_apple_password")
            ?? applePassword
        let hasPassword = !storedPassword.isEmpty
        return hasSession || hasPassword
    }

    /// 当前可用作“新安装默认选择”的签名通道。
    public var availableSigningRoutes: [SigningRoute] {
        var routes: [SigningRoute] = []
        if hasCustomCertificate { routes.append(.customCertificate) }
        if isAppleIDSigningAvailable { routes.append(.appleID) }
        return routes
    }

    /// 新安装/安装弹窗默认选中的签名通道（优先独立 P12，其次 Apple ID；实际签名方式以安装弹窗选择为准）。
    public var defaultSigningRouteForNewInstall: SigningRoute {
        if hasCustomCertificate { return .customCertificate }
        if isAppleIDSigningAvailable { return .appleID }
        return .automatic
    }

    /// 消耗一次安装弹窗里选择的临时通道（用后即清，避免污染后续任务）。
    public func takePendingInstallSigningRoute() -> SigningRoute? {
        let route = pendingInstallSigningRoute
        pendingInstallSigningRoute = nil
        return route
    }

    /// 解析本次安装使用的真实签名通道，并返回不可用时的明确原因。
    public func resolveInstallSigningRoute(
        explicitOverride: SigningRoute? = nil,
        consumePending: Bool = true
    ) -> (route: SigningRoute?, error: String?) {
        let pending = consumePending ? takePendingInstallSigningRoute() : nil
        var requested: SigningRoute?
        if let explicitOverride, explicitOverride != .automatic {
            requested = explicitOverride
        } else if let pending, pending != .automatic {
            requested = pending
        }

        switch requested {
        case .customCertificate:
            guard hasCustomCertificate else {
                return (nil, "未检测到可用的独立 P12 证书，请先导入 P12 与描述文件，或改用 Apple ID 7 天签名通道。")
            }
            return (.customCertificate, nil)
        case .appleID:
            guard isAppleIDSigningAvailable else {
                return (nil, "Apple ID 7 天签名通道尚未配置，请先在「签名与证书」设置中登录 Apple ID。")
            }
            return (.appleID, nil)
        default:
            if hasCustomCertificate { return (.customCertificate, nil) }
            if isAppleIDSigningAvailable { return (.appleID, nil) }
            return (nil, "尚未配置签名方式，请前往「容器 → 设置」登录 Apple ID 或导入独立 P12 证书。")
        }
    }

    /// 获取指定 Bundle ID 已记录的签名通道（无记录时返回 nil）。
    public func recordedSigningRoute(forBundleID bundleID: String) -> SigningRoute? {
        let key = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, let route = config.appSigningRoutes[key], route != .automatic else { return nil }
        return route
    }

    /// 解析某个已安装应用实际使用的签名通道（新应用读记录；旧记录按证书指纹/有效期回退推断）。
    public func signingRoute(for app: SideloadedApp) -> SigningRoute {
        if let recorded = recordedSigningRoute(forBundleID: app.bundleID) {
            return recorded
        }
        if let appFp = normalizedCertFingerprint(app.signedCertSHA1),
           let customFp = normalizedCertFingerprint(SigningEngine.shared.getCustomCertificateInfo()?.fingerprint),
           appFp == customFp {
            return .customCertificate
        }
        // 仅分发证书安装的宿主本身归属独立证书通道；ID 签名宿主即使导入了第三方 P12，宿主自身仍走 Apple ID 7 天续签
        if app.isHostApp && SigningEngine.shared.isHostDistributionSigned {
            return .customCertificate
        }
        // 7 天 Apple ID 签名的到期时间不会超过约 7 天；明显更长的旧记录按独立证书处理
        if app.expirationDate.timeIntervalSinceNow > 10 * 86400 {
            return .customCertificate
        }
        // 7 天有效期的旧记录一律按 Apple ID 7 天签名处理（即使同时导入了 P12，也不能把历史 ID 签应用误判为 P12 通道）
        return .appleID
    }

    /// 解析指定 Bundle ID 的签名通道（用于清理/安装收尾等只有 bundleID 的场景，兼容旧记录）。
    public func signingRoute(forBundleID bundleID: String, expirationDate: Date? = nil) -> SigningRoute {
        if let recorded = recordedSigningRoute(forBundleID: bundleID) {
            return recorded
        }
        if let expirationDate, expirationDate.timeIntervalSinceNow > 10 * 86400 {
            return .customCertificate
        }
        return .appleID
    }

    /// 记录某个应用最终使用的签名通道并持久化；仅接受明确通道。
    public func recordSigningRoute(_ route: SigningRoute, forBundleID bundleID: String) {
        let key = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, route != .automatic else { return }
        if config.appSigningRoutes[key] != route {
            config.appSigningRoutes[key] = route
            saveConfig()
        }
    }

    /// 移除应用时清理通道记录，避免 Bundle ID 复用后继承旧通道。
    public func forgetSigningRoute(forBundleID bundleID: String) {
        let key = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, config.appSigningRoutes[key] != nil else { return }
        config.appSigningRoutes.removeValue(forKey: key)
        saveConfig()
    }

    /// 当前是否存在走 Apple ID 7 天签名通道的应用（含宿主）。
    public var hasAnyAppleIDRoutedApp: Bool {
        if sideloadedApps.contains(where: { signingRoute(for: $0) == .appleID }) {
            return true
        }
        // 未导入 P12 且宿主非分发签名时所有应用默认都走 Apple ID 7 天签名通道（兼容旧配置/空列表宿主）
        return !isAdHocDirectSignMode
    }

    /// 当前活跃的 Apple ID 7 天签名应用数量。
    public var activeAppleIDRoutedAppCount: Int {
        sideloadedApps.filter { !$0.isInactive && signingRoute(for: $0) == .appleID }.count
    }

    /// 自动检测当前设备或账号是否已解除免费 Apple ID 的 3 应用活跃上限：
    /// 1) 已实际安装超过 3 个活跃 Apple ID 应用；
    /// 2) 开发者账号配额大于 10（付费个人/组织账号）；
    /// 3) 宿主 `.app` 上的 `com.apple.installd.validatedByFreeProfile` 扩展属性已被 3 App Bypass 移除（ENOATTR）。
    /// 注意：若 getxattr 返回 EPERM 或属性仍存在，则保守视为未突破。
    public var isThreeAppLimitBypassed: Bool {
        if activeAppleIDRoutedAppCount > 3 {
            return true
        }
        if appIDMaxQuantity > 10 {
            return true
        }
        if !SigningEngine.shared.isHostDistributionSigned {
            let key = "com.apple.installd.validatedByFreeProfile"
            errno = 0
            let size = getxattr(Bundle.main.bundlePath, key, nil, 0, 0, 0)
            if size < 0 && errno == ENOATTR {
                return true
            }
        }
        return false
    }

    /// 清理孤儿签名通道记录（与当前在管应用 Bundle ID 对齐）。
    public func pruneStaleSigningRoutes() {
        let validIDs = Set(sideloadedApps.map { $0.bundleID })
        let hostID = Bundle.main.bundleIdentifier ?? config.targetBundleID
        let filtered = config.appSigningRoutes.filter { key, _ in
            validIDs.contains(key) || key == hostID
        }
        if filtered.count != config.appSigningRoutes.count {
            config.appSigningRoutes = filtered
            saveConfig()
        }
    }

    private func normalizedCertFingerprint(_ raw: String?) -> String? {
        guard let cleaned = raw?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: ""),
              !cleaned.isEmpty else { return nil }
        return cleaned
    }
}
