import Foundation
import GnoixPluginKit
import SwiftUI
import Combine
import ZIPFoundation
import CryptoKit
import AppIntents

/// 应用续签/重签动作判定 (对齐 SideStore 机制)
public enum AppRenewalAction: Equatable {
    /// 仅需续签描述文件 (1-2秒 misagent 热注入，免重启)
    case profileOnly
    /// 需要全量重签并覆盖安装 (ZSign 全包重签 + installation_proxy 覆盖安装)
    case fullReinstall(reason: String)
}

/// 自动自签核心协调器
@MainActor
public final class AutoSignManager: ObservableObject {
    public static let shared = AutoSignManager()
    
    // MARK: - Published 状态
    
    @Published public var config: AutoSignConfig = .default
    @Published public var certInfo: AppleCertInfo = AppleCertInfo()
    @Published public var pairingFile: PairingFile? = nil
    
    /// 上次从设备同步真实已安装应用的时间戳 (用于防抖节流)
    var lastSyncInstalledAppsTime: Date?
    let syncAppsThrottleInterval: TimeInterval = 120.0
    
    /// 获取当前生效的 Apple 开发者 Team ID (优先从已保存凭据中读取真实 Team ID，彻底杜绝硬编码与“未知”占位符)
    public var currentEffectiveTeamID: String? {
        let isValid: (String?) -> String? = { raw in
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty, trimmed != "未知", trimmed.lowercased() != "unknown" else {
                return nil
            }
            return trimmed
        }
        if let saved = isValid(UserDefaults.standard.string(forKey: "gnoix_apple_team_id"))
            ?? isValid(SecureStore.value(for: "gnoix_apple_team_id"))
            ?? isValid(SecureStore.value(for: "wftv_apple_team_id")) {
            return saved
        }
        if let certTeam = isValid(certInfo.teamID) {
            return certTeam
        }
        if let hostTeam = isValid(SigningEngine.shared.getCurrentAppTeamIdentifier()) {
            return hostTeam
        }
        return nil
    }
    
    @Published public var isProcessing: Bool = false
    @Published public var progress: Double = 0.0
    @Published public var statusMessage: String = "待命中"
    
    // 双重认证交互
    @Published public var showingTwoFactorInput: Bool = false
    @Published public var twoFactorCode: String = ""
    @Published public var twoFactorMethod: String = "trusteddevice" // "trusteddevice" | "sms"
    @Published public var twoFactorTrustedPhones: [(id: Int, display: String)] = []
    @Published public var twoFactorSelectedPhoneID: Int = 1
    @Published public var isSendingTwoFactorCode: Bool = false
    
    // UI 控制与交互绑定
    @Published public var showingShortcutsHelp: Bool = false
    @Published public var showingPairingPicker: Bool = false
    @Published public var showingIPAPicker: Bool = false
    @Published public var applePassword: String = ""
    @Published public var isTestingAnisette: Bool = false
    @Published public var anisetteTestResult: String? = nil
    @Published public var isAnisetteSuccess: Bool = false
    @Published public var anisetteLatency: Int = 0
    @Published public var showingAlert: Bool = false
    @Published public var alertMessage: String = ""
    /// 触发 7460（云端开发证书配额上限）时，自动弹出云端证书列表由用户决定撤销或不撤销
    @Published public var showingCloudCertificatesFor7460: Bool = false
    /// 7460 自动弹出时的顶部决策引导文案
    @Published public var cloudCert7460PromptMessage: String? = nil
    /// 续签前检测到已登录账号缺少长效 GrandSlam 票据时，弹窗引导重置指纹 + 退出并重登
    @Published public var showingMissingGrandSlamTicketPrompt: Bool = false
    /// 签名 Team「恰时询问」待呈现标志：多 Team 且无记忆/无历史时由前台入口置位，AutoSignView 据此弹出 Team 选择器
    @Published public var showingTeamPicker: Bool = false
    /// 恰时询问时待用户选择的 Team 列表（由 ensureTeamSelectionForInteractiveUse 填充）
    @Published public var pendingTeamChoices: [ALTTeam] = []
    /// 恰时询问等待中的放行回调（内部状态，不发布）：true = 已选定可继续，false = 用户取消应终止本次操作
    var pendingTeamSelectionCompletion: ((Bool) -> Void)? = nil

    // MARK: - 云端证书复用决策（证书专题第 2 步）

    /// 证书复用决策弹窗待呈现标志：前台入口的操作被云端预检拦截时置位，AutoSignView 据此弹出决策页
    @Published public var showingCertReuseDecision: Bool = false
    /// 决策页展示用的拦截信息（云端活跃证书张数 / 最近到期日），来自预检旁路记录
    @Published public var pendingCertReuseInfo: (count: Int, nearestExpiration: String?)? = nil
    /// 决策完成后要重试的原操作（内部状态，不发布）
    var pendingCertReuseContext: CertReuseRetryContext? = nil
    /// 重试轮次标志：决策后重试若再次被预检拦截，按普通失败文案收尾、不再弹窗（防死循环），由 consumeCertReuseBlock 消费
    var certReuseRetrySuppressed: Bool = false

    /// 决策后重试的原操作上下文：关联值即重调原入口所需的全部参数
    public enum CertReuseRetryContext {
        case manualRenewAll
        case performRenew(force: Bool)
        case renewSingleApp(SideloadedApp)
        case installExternalIPA(url: URL, targetBundleIDOverride: String?, keepExtensionsOverride: Bool?)
    }

    /// 前台入口在操作失败后调用：若本次操作期间发生过云端预检拦截（以 AppleAuthService 旁路记录的时间窗判定），
    /// 存好重试上下文并置位决策弹窗，返回 true 表示已转入决策流程、调用方不要再显示普通失败文案；
    /// 否则返回 false，调用方照常收尾。重试轮次（certReuseRetrySuppressed）命中时消费标志并返回 false。
    /// ⚠️ 仅限前台交互入口调用：后台续签与容器 try? 调用不接决策 UI，行为保持证书第 1 步现状。
    func consumeCertReuseBlock(since operationStart: Date, context: CertReuseRetryContext) -> Bool {
        guard let block = AppleAuthService.shared.lastCloudCertReuseBlock,
              block.recordedAt >= operationStart else { return false }
        if certReuseRetrySuppressed {
            certReuseRetrySuppressed = false
            return false
        }
        pendingCertReuseInfo = (count: block.count, nearestExpiration: block.nearestExpiration)
        pendingCertReuseContext = context
        showingCertReuseDecision = true
        return true
    }

    /// 决策页「导入成功」或「吊销成功」后调用：收起决策页并按 pending 上下文重新调用原入口一次。
    /// 重调前置位 certReuseRetrySuppressed，保证重试再被拦截时按普通失败收尾、绝不二次弹窗。
    public func retryAfterCertReuseResolution() {
        let context = pendingCertReuseContext
        pendingCertReuseContext = nil
        pendingCertReuseInfo = nil
        showingCertReuseDecision = false
        guard let context = context else { return }
        certReuseRetrySuppressed = true
        switch context {
        case .manualRenewAll:
            runManualRenew()
        case .performRenew(let force):
            Task {
                defer { self.certReuseRetrySuppressed = false }
                _ = await performRenew(force: force)
            }
        case .renewSingleApp(let app):
            Task {
                defer { self.certReuseRetrySuppressed = false }
                _ = await renewSingleApp(app)
            }
        case .installExternalIPA(let url, let targetBundleIDOverride, let keepExtensionsOverride):
            Task {
                defer { self.certReuseRetrySuppressed = false }
                _ = await installExternalIPA(url: url, targetBundleIDOverride: targetBundleIDOverride, keepExtensionsOverride: keepExtensionsOverride)
            }
        }
    }

    /// 决策页「取消」：收起决策页并给出状态文案，不重试
    public func cancelCertReuseDecision() {
        pendingCertReuseContext = nil
        pendingCertReuseInfo = nil
        showingCertReuseDecision = false
        statusMessage = "已取消证书处理：云端已有开发证书但本机缺少对应私钥，本次操作未完成。可稍后重试，并在弹窗中导入备份 P12 或吊销云端旧证书。"
    }

    @MainActor
    public func presentCloudCertificatesFor7460(reason: String? = nil) {
        self.cloudCert7460PromptMessage = reason ?? "检测到 Apple ID 云端开发证书已达上限 (7460)。为避免影响其他设备或已安装应用的 7 天签名，Gnoix 不会自动撤销；请在下方查看云端证书并自行选择是否撤销，或点击右上角「暂不撤销」。"
        self.showingCloudCertificatesFor7460 = true
    }

    /// 续签前检查：免费个人账号模式下，已登录但缺少新版长效续签票据
    public var shouldPromptReLoginForGrandSlamTicket: Bool {
        !hasCustomCertificate && isLoggedInApple && !AppleAuthService.shared.hasPersistedGrandSlamTicket
    }
    
    // MARK: - 签名 Team 选择（记忆读写 + 恰时询问）
    
    /// 当前账号记忆分键（与 AppleAuthService 的 resolver 同口径：appleID 去空白后转小写）
    public var teamMemoryAccountKey: String {
        config.appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    
    /// 当前账号记忆的签名 Team ID（AutoSignConfig.selectedTeamIDByAppleID）；从未选过返回 nil
    public var rememberedTeamIDForCurrentAccount: String? {
        let key = teamMemoryAccountKey
        guard !key.isEmpty else { return nil }
        let saved = config.selectedTeamIDByAppleID[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (saved?.isEmpty == false) ? saved : nil
    }
    
    /// 写入当前账号的签名 Team 记忆（设置页改选与恰时询问共用同一入口）。
    /// 同时把该 Team 同步为槽（gnoix_apple_team_id）与 certInfo 展示状态，与 resolver 解析成功后的写回保持一致。
    public func rememberTeamSelection(_ team: ALTTeam) {
        let key = teamMemoryAccountKey
        let teamID = team.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !teamID.isEmpty else { return }
        config.selectedTeamIDByAppleID[key] = teamID
        saveConfig()
        SecureStore.set(teamID, for: "gnoix_apple_team_id")
        UserDefaults.standard.set(teamID, forKey: "gnoix_apple_team_id")
        certInfo.teamID = teamID
        if !team.name.isEmpty {
            certInfo.teamName = team.name
        }
    }
    
    /// 上次实际使用的 Team ID 槽（gnoix_apple_team_id）；读法与 AppleAuthService 的 resolver 一致：Keychain → UserDefaults
    /// internal 而非 private：后台续签的前置检查（AutoSignManager+Signing）需复用同一套读法，避免各文件各写一份。
    var lastUsedTeamIDFromSlot: String? {
        let saved = SecureStore.value(for: "gnoix_apple_team_id")
            ?? UserDefaults.standard.string(forKey: "gnoix_apple_team_id")
        let trimmed = saved?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }
    
    /// 前台手动签名 / 续签 / 安装开工前的 Team 选择检查（恰时询问）。
    /// 放行（返回 true）：自定义证书模式或未登录（不走 Apple ID Team，后续流程自有提示）、已有记忆、
    /// Team 列表拉取失败或不足 2 个、上次实际使用的 Team 仍在列表中（不打扰用户）。
    /// 需要选择时：置位 showingTeamPicker 等待用户在选择器中选定（选定即写入记忆后放行）；
    /// 用户取消返回 false，调用方应终止本次操作。
    /// ⚠️ 仅限前台交互入口调用：后台续签链路（AutoRenewAppsIntent / renewAllManagedAppsInBackground）禁止调用，
    /// 后台无法弹窗，等待选择会永久挂起。
    public func ensureTeamSelectionForInteractiveUse() async -> Bool {
        guard isLoggedInApple, !hasCustomCertificate else { return true }
        guard rememberedTeamIDForCurrentAccount == nil else { return true }
        
        let fetchResult: Result<[ALTTeam], Error> = await withCheckedContinuation { continuation in
            AppleAuthService.shared.fetchAvailableTeams { result in
                continuation.resume(returning: result)
            }
        }
        guard case .success(let teams) = fetchResult, teams.count > 1 else {
            // 拉取失败 / 无 Team / 单 Team：不阻断，交给后续签名流程与 resolver 处理（单 Team 时 resolver 会自动记入记忆）
            return true
        }
        if let lastUsed = lastUsedTeamIDFromSlot,
           teams.contains(where: { $0.identifier.trimmingCharacters(in: .whitespacesAndNewlines) == lastUsed }) {
            // 上次实际使用的 Team 仍可用：那正是已签应用所属的 Team，静默沿用不打扰
            return true
        }
        
        // 防并发重入覆盖未完成的 continuation 导致永久挂起
        guard pendingTeamSelectionCompletion == nil else { return false }
        return await withCheckedContinuation { continuation in
            pendingTeamSelectionCompletion = { allowed in
                continuation.resume(returning: allowed)
            }
            pendingTeamChoices = teams
            showingTeamPicker = true
        }
    }
    
    /// 恰时询问中用户已选定 Team：写入记忆并放行等待中的操作
    public func completeTeamSelection(_ team: ALTTeam) {
        rememberTeamSelection(team)
        showingTeamPicker = false
        pendingTeamChoices = []
        let completion = pendingTeamSelectionCompletion
        pendingTeamSelectionCompletion = nil
        completion?(true)
    }
    
    /// 恰时询问中用户取消：终止等待中的操作（取消提示由各调用方通过返回值文案呈现）
    public func cancelTeamSelection() {
        showingTeamPicker = false
        pendingTeamChoices = []
        let completion = pendingTeamSelectionCompletion
        pendingTeamSelectionCompletion = nil
        if completion != nil {
            statusMessage = "已取消签名 Team 选择，本次操作未执行"
        }
        completion?(false)
    }

    /// 确认重登获取长效票据：远程模式下顺带重置 Anisette 指纹，端内模式下保留已激活指纹直接退出并重登
    @MainActor
    public func resetAnisetteAndLogoutForRelogin() {
        if config.anisetteMode == .remoteOnly {
            _ = resetAnisetteFingerprint()
        }
        AppleAuthService.shared.logout()
        isLoggedInApple = false
        UserDefaults.standard.set(false, forKey: isLoggedInAppleKey)
        statusMessage = config.anisetteMode == .remoteOnly
            ? "已重置 Anisette 指纹并退出账号，请重新登录以获取长效续签票据"
            : "已退出当前账号并保留端内设备指纹，请重新登录一次以绑定长效续签票据"
    }
    
    // 蜂窝网络交互式卡点引导弹窗状态 (类似 WLOC 方案：引导用户下拉控制中心关闭蜂窝并感知断网)
    public enum CellularGlitchStep: Equatable {
        case idle
        case waitingForTurnOff   // 步骤1：提示用户下拉控制中心关闭蜂窝网络
        case capturingHandshake  // 步骤2：已自动感知断网，正在趁隙捕获本地通道握手注入...
        case waitingForTurnOn    // 步骤3：注入成功，请在控制中心重新开启蜂窝网络
    }
    @Published public var cellularGlitchStep: CellularGlitchStep = .idle
    
    public func dismissCellularGlitchPrompt() {
        cellularGlitchStep = .idle
        CellularNetworkChecker.shared.cancelWait()
    }
    
    // 第三方已安装应用管理
    @Published public var sideloadedApps: [SideloadedApp] = []
    
    // 苹果官方平台登记的 App ID 配额列表
    @Published public var registeredAppIDs: [RegisteredAppID] = []
    /// 7 天历史账本中“已从苹果列表删除、但仍在 7 天冷却占用期内”的 App ID
    @Published public var coolingHistoryAppIDs: [RegisteredAppID] = []
    @Published public var appIDAvailableQuantity: Int? = nil
    @Published public var appIDMaxQuantity: Int = 10
    @Published public var isFetchingAppIDs: Bool = false

    public var effectiveMaxAppIDQuota: Int {
        appIDMaxQuantity > 0 ? appIDMaxQuantity : 10
    }

    public var effectiveRemainingAppIDQuota: Int {
        if let avail = appIDAvailableQuantity {
            return max(0, avail)
        }
        let trackedCount = registeredAppIDs.count + coolingHistoryAppIDs.count
        return max(0, effectiveMaxAppIDQuota - trackedCount)
    }

    public var effectiveUsedAppIDQuota: Int {
        let trackedCount = registeredAppIDs.count + coolingHistoryAppIDs.count
        return max(trackedCount, effectiveMaxAppIDQuota - effectiveRemainingAppIDQuota)
    }
    
    /// 在启用 7 天历史账本之前已被删除、无法再从苹果拉取名称的未知历史占用数
    public var unknownHistoricalAppIDQuota: Int {
        max(0, effectiveUsedAppIDQuota - registeredAppIDs.count - coolingHistoryAppIDs.count)
    }
    @Published public var isSyncingDeviceApps: Bool = false
    
    // Apple ID 独立登录状态
    @Published public var isLoggedInApple: Bool = false
    @Published public var isLoggingInApple: Bool = false
    public var pendingAppleID: String? = nil
    public var pendingPassword: String? = nil
    
    // 全能签同款黑窗口控制台状态
    @Published public var signingLogs: [String] = []
    @Published public var currentSigningAppName: String = ""
    @Published public var signingCompletedSuccessfully: Bool = false
    @Published public var lastSignedPackageURL: URL? = nil
    @Published public var lastSignedApp: SideloadedApp? = nil
    
    // 待选择安装目标的本地 IPA 文件 URL 及解析元数据
    @Published public var pendingInstallLocalIPA: URL? = nil
    @Published public var pendingInstallLocalMetadata: IPAParserService.IPAMetadata? = nil
    @Published public var showingInstallTargetPicker: Bool = false
    
    // 借壳安装 / 克隆安装时临时指定的目标已占用 Bundle ID Override（用后即清）
    @Published public var pendingTargetBundleIDOverride: String? = nil
    
    /// 当前 Apple ID 下可用于“借壳复用安装其他应用”的已占用 App ID 列表（排除宿主自身、多任务子进程扩展及通配符）
    public var reusableRegisteredAppIDs: [RegisteredAppID] {
        let teamID = currentEffectiveTeamID
        return registeredAppIDs.filter { item in
            let bID = item.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bID.isEmpty, bID != "*", !bID.hasSuffix(".*") else { return false }
            if IPAParserService.isHostApplication(bundleID: bID, appName: item.name, specificTeamID: teamID) {
                return false
            }
            if IPAParserService.isMultitaskProcessExtension(bID, specificTeamID: teamID) {
                return false
            }
            return true
        }
    }
    
    // 待从 URL 安装的信息
    @Published public var pendingInstallURLApp: IPAMarketApp? = nil
    @Published public var showingURLInstallTargetPicker: Bool = false
    @Published public var showingInstallFromURLInput: Bool = false
    
    private static let logDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return df
    }()
    private static let logLock = NSLock()
    
    nonisolated public static func log(_ text: String) {
        logLock.lock()
        let time = logDateFormatter.string(from: Date())
        logLock.unlock()
        let line = "[\(time)] \(text)"
        NSLog("[SigningConsole] %@", line)
        Task { @MainActor in
            if AutoSignManager.shared.signingLogs.count >= 1000 {
                AutoSignManager.shared.signingLogs.removeFirst(100)
            }
            AutoSignManager.shared.signingLogs.append(line)
        }
        DispatchQueue.global(qos: .utility).async {
            if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let fileURL = docs.appendingPathComponent("autosign.log")
                let logData = (line + "\n").data(using: .utf8) ?? Data()
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    if let handle = try? FileHandle(forWritingTo: fileURL) {
                        handle.seekToEndOfFile()
                        handle.write(logData)
                        try? handle.close()
                    }
                } else {
                    try? logData.write(to: fileURL)
                }
            }
        }
    }
    
    public func logSigning(_ text: String) {
        Self.log(text)
    }
    
    // MARK: - 存储键 (已全部重构为 Gnoix 标准前缀，并向下兼容旧版 WFTV)
    let configKey = "gnoix_autosign_config_v1"
    let pairingKey = "gnoix_autosign_pairing_v1"
    let sideloadedAppsKey = "gnoix_sideloaded_apps_v1"
    let registeredAppIDsKey = "gnoix_registered_app_ids_v1"
    let appIDHistoryLedgerKey = "gnoix_appid_history_ledger_v1"
    let isLoggedInAppleKey = "gnoix_is_logged_in_apple"

    let legacyConfigKey = "wftv_autosign_config_v1"
    let legacyPairingKey = "wftv_autosign_pairing_v1"
    let legacySideloadedAppsKey = "wftv_sideloaded_apps_v1"
    let legacyRegisteredAppIDsKey = "wftv_registered_app_ids_v1"
    let legacyIsLoggedInAppleKey = "wftv_is_logged_in_apple"
    
    private init() {
        // 1. 毫秒级轻量读取基础配置 (仅读 UserDefaults，0 Keychain / 0 FFI / 0 云端备份同步阻塞)
        loadData()

        let initialAppleID = self.config.appleID
        let appleIDFlagKey = self.isLoggedInAppleKey
        // 2. 延后启动期之外在后台读取证书、Keychain 与凭据会话，确保首帧零锁竞争、零 watchdog 风险
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self = self else { return }

            let newCert = SigningEngine.shared.autoAdoptEmbeddedProvisionIfAvailable() ?? SigningEngine.shared.inspectCurrentAppCertificate()

            let pwd = SecureStore.value(for: "gnoix_apple_password") ?? SecureStore.value(for: "wftv_apple_password") ?? ""
            var savedAppleID = initialAppleID
            var discoveredID: String? = nil
            if savedAppleID.isEmpty, let sid = SigningBackendRegistry.shared.current.getSavedAppleID(), !sid.isEmpty {
                savedAppleID = sid
                discoveredID = sid
            }

            SigningBackendRegistry.shared.current.syncSessionToSecureStore(appleID: savedAppleID)

            let hasAppleID = !savedAppleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasSession = hasAppleID && (SigningBackendRegistry.shared.current.hasSavedSession(appleID: savedAppleID) || SigningBackendRegistry.shared.current.hasSavedSession(appleID: ""))
            let hasToken = hasAppleID && AppleAuthService.shared.getStoredSessionToken() != nil
            let hasPassword = hasAppleID && !pwd.isEmpty
            let loggedIn = hasAppleID && (hasSession || hasToken || hasPassword || AppleAuthService.shared.isLoggedIn)

            DispatchQueue.main.async {
                if self.certInfo.profileUUID != newCert.profileUUID ||
                   self.certInfo.daysRemaining != newCert.daysRemaining ||
                   self.certInfo.certificateName != newCert.certificateName ||
                   self.certInfo.fingerprint != newCert.fingerprint {
                    self.certInfo = newCert
                }
                if let sid = discoveredID {
                    self.config.appleID = sid
                    self.saveConfig()
                    self.coolingHistoryAppIDs = self.loadActiveCoolingHistoryAppIDs(for: sid)
                }
                self.applePassword = pwd
                self.isLoggedInApple = loggedIn
                UserDefaults.standard.set(loggedIn, forKey: appleIDFlagKey)
                self.syncSibootRescueBundle()
            }
        }
    }
    
    // MARK: - 计算属性
    
    public var hasCustomCertificate: Bool {
        return SigningEngine.shared.hasCustomCertificate()
    }
    
    public var isUserLoggedIn: Bool {
        if hasCustomCertificate { return true }
        if isLoggedInApple { return true }
        if !config.appleID.isEmpty && (SigningBackendRegistry.shared.current.hasSavedSession(appleID: config.appleID) || AppleAuthService.shared.isLoggedIn) { return true }
        return false
    }
    
    public var statusSummaryText: String {
        if certInfo.expirationDate == nil {
            return "未配置自签"
        }
        if certInfo.status == .expired {
            return "证书已过期"
        }
        return "剩余 \(certInfo.daysRemaining) 天 (\(certInfo.status.rawValue))"
    }
    
    // MARK: - 数据持久化
    
    public func loadData() {
        // 读取配置 (优先新键，兼容迁移旧键)
        let configData = UserDefaults.standard.data(forKey: configKey) ?? UserDefaults.standard.data(forKey: legacyConfigKey)
        if let data = configData,
           let saved = try? JSONDecoder().decode(AutoSignConfig.self, from: data) {
            self.config = saved
        }
        
        // 读取配对文件：优先读取 UserDefaults，延后至首帧渲染后再执行 Keychain / iCloud 云备份探测
        let pairingData = UserDefaults.standard.data(forKey: pairingKey) ?? UserDefaults.standard.data(forKey: legacyPairingKey)
        let pairingKeyName = self.pairingKey
        if let data = pairingData,
           let savedPairing = try? JSONDecoder().decode(PairingFile.self, from: data) {
            self.pairingFile = savedPairing
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
                PairingCloudBackupManager.shared.backupPairingFile(savedPairing)
            }
        } else {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) { [weak self] in
                if let restored = PairingCloudBackupManager.shared.restorePairingFile() {
                    DispatchQueue.main.async {
                        self?.pairingFile = restored
                    }
                    if let encoded = try? JSONEncoder().encode(restored) {
                        UserDefaults.standard.set(encoded, forKey: pairingKeyName)
                    }
                }
            }
        }
        
        // 读取已安装应用列表 (优先新键，兼容迁移旧键)
        reloadSideloadedAppsFromStorage()
        
        // 读取已缓存的苹果官方 App ID 配额列表
        if let data = UserDefaults.standard.data(forKey: registeredAppIDsKey),
           let savedIDs = try? JSONDecoder().decode([RegisteredAppID].self, from: data) {
            self.registeredAppIDs = savedIDs
        }
        if UserDefaults.standard.object(forKey: "gnoix_appid_avail_qty_v1") != nil {
            self.appIDAvailableQuantity = UserDefaults.standard.integer(forKey: "gnoix_appid_avail_qty_v1")
        }
        let savedMaxQty = UserDefaults.standard.integer(forKey: "gnoix_appid_max_qty_v1")
        if savedMaxQty > 0 {
            self.appIDMaxQuantity = savedMaxQty
        }
        self.coolingHistoryAppIDs = loadActiveCoolingHistoryAppIDs(for: self.config.appleID)
        
        // 清洗与强力去重已安装应用，确保宿主唯一且严格限制在 3 个物理槽位内
        cleanAndDeduplicateApps()
        
        // 延迟执行一次 AutoSignIPAs / AutoSignOutput 孤儿与临时安装包巡检清理
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.cleanupOrphanedAutoSignIPAs()
        }
        
        // 监听前台切回通知：解决快捷指令后台续签后切回主界面天数不实时刷新的问题
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.refreshCertInfo()
            self.reloadSideloadedAppsFromStorage()
            self.cleanAndDeduplicateApps()
        }
    }
    
    /// 从持久化存储中重新载入在管应用并刷新宿主证书有效期
    public func reloadSideloadedAppsFromStorage() {
        let appsData = UserDefaults.standard.data(forKey: sideloadedAppsKey) ?? UserDefaults.standard.data(forKey: legacySideloadedAppsKey)
        if let data = appsData,
           let savedApps = try? JSONDecoder().decode([SideloadedApp].self, from: data) {
            self.sideloadedApps = savedApps
            // 去除旧数据中的 (宿主应用) 字样并清洗重复后缀
            for i in 0..<self.sideloadedApps.count {
                if self.sideloadedApps[i].appName.contains("宿主") || self.sideloadedApps[i].appName.contains("晚风") {
                    self.sideloadedApps[i].appName = "Gnoix"
                }
                let parts = self.sideloadedApps[i].bundleID.components(separatedBy: ".")
                if parts.count >= 4 && parts[parts.count - 1].lowercased() == parts[parts.count - 2].lowercased() {
                    self.sideloadedApps[i].bundleID = parts.dropLast().joined(separator: ".")
                }
            }
            // 同步宿主应用的真实版本与证书到期时间 (严格动态从 Bundle.main 读取，杜绝任何硬编码)
            let dynamicHostVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
            if let hostIdx = self.sideloadedApps.firstIndex(where: { $0.isHostApp }) {
                self.sideloadedApps[hostIdx].version = dynamicHostVersion
                if let certExp = self.certInfo.expirationDate {
                    self.sideloadedApps[hostIdx].expirationDate = max(self.sideloadedApps[hostIdx].expirationDate, certExp)
                }
            }
            saveSideloadedApps()
        } else {
            let dynamicHostVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
            self.sideloadedApps = [
                SideloadedApp(
                    bundleID: Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix",
                    appName: "Gnoix",
                    version: dynamicHostVersion,
                    isHostApp: true,
                    installedDate: Date(),
                    expirationDate: self.certInfo.expirationDate ?? Date().addingTimeInterval(7 * 86400)
                )
            ]
        }
    }
    
    /// 清洗与强力去重已安装应用，彻底消除重复 ID 与多余的本机标记
    public func cleanAndDeduplicateApps() {
        let hostBundleID = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
        var seenIDs = Set<String>()
        var cleaned: [SideloadedApp] = []
        
        // 1. 确保宿主应用排在第一位，且绝对唯一 (动态获取真实版本号)
        let dynamicHostVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        var hostApp = self.sideloadedApps.first(where: { $0.isHostApp || $0.bundleID == hostBundleID })
            ?? SideloadedApp(
                bundleID: hostBundleID,
                appName: "Gnoix",
                version: dynamicHostVersion,
                isHostApp: true,
                isExternal: false,
                installedDate: Date(),
                expirationDate: self.certInfo.expirationDate ?? Date().addingTimeInterval(7 * 86400)
            )
        hostApp.isHostApp = true
        hostApp.isExternal = false
        hostApp.bundleID = hostBundleID
        hostApp.appName = "Gnoix"
        hostApp.version = dynamicHostVersion
        if let certExp = self.certInfo.expirationDate {
            hostApp.expirationDate = max(hostApp.expirationDate, certExp)
        }
        cleaned.append(hostApp)
        seenIDs.insert(hostBundleID)
        
        // 2. 遍历其余应用：只保留通过本软件安装的应用，彻底排除外部及历史设备扫描接管的幽灵条目
        for app in self.sideloadedApps {
            if app.isHostApp || app.bundleID == hostBundleID { continue }
            if app.isExternal { continue }
            if app.localIPAPath == nil && app.signedCertSHA1 == nil && app.iconBase64 == nil { continue }
            
            var bID = app.bundleID
            let parts = bID.components(separatedBy: ".")
            if parts.count >= 4 && parts[parts.count - 1].lowercased() == parts[parts.count - 2].lowercased() {
                bID = parts.dropLast().joined(separator: ".")
            }
            if seenIDs.contains(bID) { continue }
            seenIDs.insert(bID)
            
            var fixedApp = app
            fixedApp.bundleID = bID
            fixedApp.isHostApp = false
            fixedApp.isExternal = false
            // 规范化展示名称
            if fixedApp.appName.contains("iOS Team Provisioning Profile: ") {
                fixedApp.appName = fixedApp.appName.replacingOccurrences(of: "iOS Team Provisioning Profile: ", with: "")
            }
            if bID.lowercased().contains("livecontainer") {
                fixedApp.appName = "LiveContainer"
            } else if bID.lowercased().contains("cn.oily.ww") {
                fixedApp.appName = "企业微信"
            }
            
            // 同步独立证书 (Ad Hoc / 企业一年证书) 真实到期时间
            if hasCustomCertificate, let realCertExp = self.certInfo.expirationDate {
                fixedApp.expirationDate = realCertExp
            }
            
            cleaned.append(fixedApp)
            if !hasCustomCertificate && cleaned.count >= 3 { break }
        }
        
        self.sideloadedApps = cleaned
        saveSideloadedApps()
    }
    
    public func saveRegisteredAppIDs() {
        if let data = try? JSONEncoder().encode(registeredAppIDs) {
            UserDefaults.standard.set(data, forKey: registeredAppIDsKey)
        }
        if let avail = appIDAvailableQuantity {
            UserDefaults.standard.set(avail, forKey: "gnoix_appid_avail_qty_v1")
        } else {
            UserDefaults.standard.removeObject(forKey: "gnoix_appid_avail_qty_v1")
        }
        UserDefaults.standard.set(appIDMaxQuantity, forKey: "gnoix_appid_max_qty_v1")
    }
    
    // MARK: - 7 天 App ID 历史账本（即便后续被删除，也在 7 天冷却期内保留明细与释放倒计时）
    
    private func ledgerAccountKey(for appleID: String? = nil) -> String {
        let raw = (appleID ?? config.appleID).trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = raw.isEmpty
            ? (UserDefaults.standard.string(forKey: "gnoix_apple_id") ?? UserDefaults.standard.string(forKey: "wftv_apple_id") ?? "")
            : raw
        let normalized = resolved.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? "_default" : normalized
    }
    
    private func loadAllAppIDLedgers() -> [String: [RegisteredAppID]] {
        guard let data = UserDefaults.standard.data(forKey: appIDHistoryLedgerKey),
              let decoded = try? JSONDecoder().decode([String: [RegisteredAppID]].self, from: data) else {
            return [:]
        }
        return decoded
    }
    
    private func saveAllAppIDLedgers(_ dict: [String: [RegisteredAppID]]) {
        if let data = try? JSONEncoder().encode(dict) {
            UserDefaults.standard.set(data, forKey: appIDHistoryLedgerKey)
        }
    }
    
    public func loadActiveCoolingHistoryAppIDs(for appleID: String? = nil) -> [RegisteredAppID] {
        let now = Date()
        let key = ledgerAccountKey(for: appleID)
        let list = loadAllAppIDLedgers()[key] ?? []
        return list
            .filter { $0.isRemovedFromApple && ($0.expirationDate ?? .distantPast) > now }
            .sorted { ($0.expirationDate ?? Date.distantFuture) < ($1.expirationDate ?? Date.distantFuture) }
    }
    
    /// 在向苹果成功注册新 App ID 的瞬间立即写入 7 天账本，防止后续被外部/历史操作删除后丢失创建时间与释放时间
    @MainActor
    public func recordCreatedAppID(_ rawItem: RegisteredAppID, appleID: String? = nil) {
        let now = Date()
        var item = rawItem
        item.registeredAt = item.registeredAt ?? now
        item.expirationDate = item.expirationDate ?? item.registeredAt!.addingTimeInterval(7 * 86400)
        item.isRemovedFromApple = false
        item.removedAt = nil
        
        let key = ledgerAccountKey(for: appleID)
        var ledgers = loadAllAppIDLedgers()
        var accountLedger = ledgers[key] ?? []
        let existedBefore = accountLedger.contains(where: { $0.identifier == item.identifier })
        accountLedger.removeAll { $0.identifier == item.identifier }
        accountLedger.append(item)
        accountLedger.removeAll { $0.isRemovedFromApple && ($0.expirationDate ?? .distantPast) <= now }
        ledgers[key] = accountLedger
        saveAllAppIDLedgers(ledgers)
        
        if !registeredAppIDs.contains(where: { $0.identifier == item.identifier }) {
            registeredAppIDs.append(item)
            registeredAppIDs.sort { ($0.expirationDate ?? Date.distantFuture) < ($1.expirationDate ?? Date.distantFuture) }
            if !existedBefore, let avail = appIDAvailableQuantity {
                appIDAvailableQuantity = max(0, avail - 1)
            }
            saveRegisteredAppIDs()
        }
        coolingHistoryAppIDs = accountLedger
            .filter { $0.isRemovedFromApple && ($0.expirationDate ?? .distantPast) > now }
            .sorted { ($0.expirationDate ?? Date.distantFuture) < ($1.expirationDate ?? Date.distantFuture) }
    }
    
    /// 将最新存活 App ID 与本地 7 天历史账本对账：存活条目更新，从苹果消失但仍在 7 天冷却期内的条目转入冷却账本
    private func reconcileAppIDHistoryLedger(with liveItems: [RegisteredAppID], appleID: String? = nil) -> [RegisteredAppID] {
        let now = Date()
        let key = ledgerAccountKey(for: appleID)
        var ledgers = loadAllAppIDLedgers()
        let existingLedger = ledgers[key] ?? []
        
        var existingByIdentifier: [String: RegisteredAppID] = [:]
        for old in existingLedger {
            existingByIdentifier[old.identifier] = old
        }
        
        var nextLedger: [RegisteredAppID] = []
        var liveIdentifiers = Set<String>()
        
        for var live in liveItems {
            liveIdentifiers.insert(live.identifier)
            let prev = existingByIdentifier[live.identifier]
            if live.registeredAt == nil {
                if let prevReg = prev?.registeredAt {
                    live.registeredAt = prevReg
                } else if let exp = live.expirationDate {
                    live.registeredAt = exp.addingTimeInterval(-7 * 86400)
                }
            }
            live.isRemovedFromApple = false
            live.removedAt = nil
            nextLedger.append(live)
        }
        
        for var old in existingLedger where !liveIdentifiers.contains(old.identifier) {
            // 仅保留仍在 7 天滚动占用窗口内的记录（paid 永久账号无 expirationDate 时不进入冷却账本）
            let effectiveExp = old.expirationDate ?? old.registeredAt?.addingTimeInterval(7 * 86400)
            guard let exp = effectiveExp, exp > now else {
                continue
            }
            old.expirationDate = exp
            old.registeredAt = old.registeredAt ?? exp.addingTimeInterval(-7 * 86400)
            old.isRemovedFromApple = true
            old.removedAt = old.removedAt ?? now
            nextLedger.append(old)
        }
        
        ledgers[key] = nextLedger
        saveAllAppIDLedgers(ledgers)
        
        return nextLedger
            .filter { $0.isRemovedFromApple && ($0.expirationDate ?? .distantPast) > now }
            .sorted { ($0.expirationDate ?? Date.distantFuture) < ($1.expirationDate ?? Date.distantFuture) }
    }
    
    private func applyFetchedAppIDsResult(_ quotaResult: AppleAuthService.RegisteredAppIDsQuotaResult, channelLabel: String) async -> String {
        let enriched = await enrichRegisteredAppIDs(quotaResult.appIDs)
        let cooling = reconcileAppIDHistoryLedger(with: enriched)
        await MainActor.run {
            self.registeredAppIDs = enriched
            self.coolingHistoryAppIDs = cooling
            if let avail = quotaResult.availableQuantity {
                self.appIDAvailableQuantity = avail
            }
            if let maxQ = quotaResult.maxQuantity, maxQ > 0 {
                self.appIDMaxQuantity = maxQ
            }
            self.saveRegisteredAppIDs()
        }
        let availDesc = quotaResult.availableQuantity.map(String.init) ?? "推算(\(effectiveRemainingAppIDQuota))"
        let msg = "[\(channelLabel)] 同步 \(enriched.count) 个现存 App ID，冷却账本 \(cooling.count) 个（可新建: \(availDesc)/\(effectiveMaxAppIDQuota)）"
        NSLog("[AutoSignManager] %@", msg)
        return msg
    }
    
    /// 从苹果官方开发者平台拉取实时已注册 App ID 列表与剩余周期 (双通道支持：AppleAuthService + SideSignerService)
    public func fetchAccountAppIDs(force: Bool = false) async -> (success: Bool, message: String) {
        guard !isFetchingAppIDs else { return (false, "正在查询苹果官方配额中...") }
        
        await MainActor.run { self.isFetchingAppIDs = true }
        defer { Task { @MainActor in self.isFetchingAppIDs = false } }
        
        // 智能通道选择：若拥有有效开发者 Token，优先走秒级的 AppleAuthService
        let hasStoredToken = AppleAuthService.shared.getStoredSessionToken() != nil
        if hasStoredToken {
            do {
                let quotaResult = try await AppleAuthService.shared.fetchRegisteredAppIDsWithQuota(anisetteServerURL: config.anisetteServerURL)
                let msg = await applyFetchedAppIDsResult(quotaResult, channelLabel: "官方通道")
                return (true, msg)
            } catch {
                NSLog("[AutoSignManager] AppleAuthService 通道拉取 App ID 异常: %@，尝试备用通道...", error.localizedDescription)
            }
        }
        
        // 备用通道：SideSignerService 原生 Rust si_appid_list（并自动尝试补齐 expirationDate 与真实剩余配额）
        if !config.anisetteServerURL.isEmpty {
            if hasStoredToken {
                NSLog("[AutoSignManager] 主通道开发者凭据校验异常，暂不自动重复登录，避免触发苹果 503 限流")
            } else {
                let targetAppleID = config.appleID.isEmpty ? (SigningBackendRegistry.shared.current.getSavedAppleID() ?? "") : config.appleID
                if !targetAppleID.isEmpty && SigningBackendRegistry.shared.current.hasSavedSession(appleID: targetAppleID) {
                    do {
                        NSLog("[AutoSignManager] 正在通过备用通道 (SideSigner Rust + 元数据补齐) 查询实时 App ID...")
                        let quotaResult = try await SigningBackendRegistry.shared.current.fetchRegisteredAppIDsWithQuota(appleID: targetAppleID, anisetteURL: config.anisetteServerURL)
                        let msg = await applyFetchedAppIDsResult(quotaResult, channelLabel: "SideSigner 通道")
                        return (true, msg)
                    } catch {
                        NSLog("[AutoSignManager] SideSigner 通道拉取 App ID 异常: %@", error.localizedDescription)
                    }
                }
            }
        }
        
        return (false, "拉取官方配额失败，请确认 Apple ID 登录状态与网络连接")
    }
    
    /// 将官方拉取的原始 App ID 列表与真机签名描述文件、已安装应用及本地持久化时间线深度融合，生成真实的释放时间
    func enrichRegisteredAppIDs(_ rawList: [RegisteredAppID]) async -> [RegisteredAppID] {
        let now = Date()
        let currentTeamID = self.currentEffectiveTeamID ?? ""
        
        // 1. 本地已记录的字典缓存 (同时记录原始与规范化 BaseID)
        var existingDict: [String: RegisteredAppID] = [:]
        for item in self.registeredAppIDs {
            existingDict[item.identifier] = item
            existingDict[item.bundleIdentifier] = item
            let clean = IPAParserService.stripAllTeamIDSuffixes(from: item.bundleIdentifier, specificTeamID: currentTeamID)
            existingDict[clean.lowercased()] = item
        }
        
        // 2. 从真机描述文件中提取签名与到期时间映射 (仅当设备隧道已连接时秒级提取，未连接时不阻塞 UI 查询)
        var profileExpMap: [String: (expDate: Date, createDate: Date)] = [:]
        if let pairing = self.pairingFile, pairing.hasValidCredentials, SideRemoteInstallerService.shared.isConnected {
            if let profiles = try? await SideRemoteInstallerService.shared.fetchInstalledProfiles(pairing: pairing) {
                for pData in profiles {
                    guard let plistData = SigningEngine.shared.extractPlistFromMobileProvision(pData),
                          let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] else {
                        continue
                    }
                    let expDate = plist["ExpirationDate"] as? Date ?? now.addingTimeInterval(7 * 86400)
                    let createDate = plist["CreationDate"] as? Date ?? now
                    
                    let entitlements = plist["Entitlements"] as? [String: Any]
                    var rawAppID = entitlements?["application-identifier"] as? String ?? ""
                    let tID = (plist["TeamIdentifier"] as? [String])?.first ?? currentTeamID
                    if !tID.isEmpty && rawAppID.hasPrefix("\(tID).") {
                        rawAppID = String(rawAppID.dropFirst(tID.count + 1))
                    }
                    
                    if !rawAppID.isEmpty {
                        let low = rawAppID.lowercased()
                        let cleanBase = IPAParserService.stripAllTeamIDSuffixes(from: rawAppID, specificTeamID: tID).lowercased()
                        if let old = profileExpMap[low] {
                            if expDate > old.expDate {
                                profileExpMap[low] = (expDate, createDate)
                                profileExpMap[cleanBase] = (expDate, createDate)
                            }
                        } else {
                            profileExpMap[low] = (expDate, createDate)
                            profileExpMap[cleanBase] = (expDate, createDate)
                        }
                    }
                }
            }
        }
        
        // 3. 当前活跃已安装应用的映射
        var activeAppMap: [String: Date] = [:]
        for app in self.sideloadedApps {
            let cleanBase = IPAParserService.stripAllTeamIDSuffixes(from: app.bundleID, specificTeamID: currentTeamID).lowercased()
            activeAppMap[app.bundleID.lowercased()] = app.expirationDate
            activeAppMap[cleanBase] = app.expirationDate
        }
        
        // 4. 深度对齐并丰富每个 App ID 的到期时间
        var enriched: [RegisteredAppID] = []
        for raw in rawList {
            var item = raw
            let bID = item.bundleIdentifier.lowercased()
            let cleanBase = IPAParserService.stripAllTeamIDSuffixes(from: item.bundleIdentifier, specificTeamID: currentTeamID).lowercased()
            let existing = existingDict[item.identifier] ?? existingDict[item.bundleIdentifier] ?? existingDict[cleanBase]
            let isAligned = (activeAppMap[bID] ?? activeAppMap[cleanBase]) != nil || (profileExpMap[bID] ?? profileExpMap[cleanBase]) != nil
            
            // 优先级别 0 (最高准确度): 苹果服务端 listAppIds.action 直接下发的 expirationDate
            if let serverExp = raw.expirationDate {
                item.expirationDate = serverExp
                item.registeredAt = raw.registeredAt ?? existing?.registeredAt ?? serverExp.addingTimeInterval(-7 * 86400)
                item.isAlignedWithProfile = isAligned
            }
            // 优先级别 A: 仅当服务端未下发 expirationDate（例如纯 Rust si_appid_list 兜底）时，匹配真机活跃应用到期时间
            else if let activeExp = activeAppMap[bID] ?? activeAppMap[cleanBase] {
                item.expirationDate = activeExp
                item.registeredAt = existing?.registeredAt ?? activeExp.addingTimeInterval(-7 * 86400)
                item.isAlignedWithProfile = true
            }
            // 优先级别 B: 匹配真机设备上的已安装/历史描述文件真实到期时间
            else if let pInfo = profileExpMap[bID] ?? profileExpMap[cleanBase] {
                item.expirationDate = pInfo.expDate
                item.registeredAt = pInfo.createDate
                item.isAlignedWithProfile = true
            }
            // 优先级别 C: 沿用本地之前记录过的到期时间（避免每次刷新被重置成 7 天）
            else if let existing = existing,
                    let oldExp = existing.expirationDate, oldExp > now {
                item.expirationDate = oldExp
                item.registeredAt = existing.registeredAt ?? oldExp.addingTimeInterval(-7 * 86400)
                item.isAlignedWithProfile = existing.isAlignedWithProfile
            }
            // 优先级别 D: 首次发现的未知 App ID，记录首次发现时间戳
            else {
                let regTime = now
                item.registeredAt = regTime
                item.expirationDate = regTime.addingTimeInterval(7 * 86400)
                item.isAlignedWithProfile = false
            }
            
            enriched.append(item)
        }
        
        // 按到期释放时间从小到大排序（即将释放的排在最前面，方便用户查看）
        enriched.sort {
            ($0.expirationDate ?? Date.distantFuture) < ($1.expirationDate ?? Date.distantFuture)
        }
        
        return enriched
    }
    
    /// 确保整个 App 生命周期只在冷启动首次进入时在后台执行一次设备应用同步
    static var hasPerformedInitialAppLaunchSync = false

    /// 已禁用从真机 SpringBoard 读取本机已安装应用（仅保留本软件自身安装的在管应用列表）
    public func syncInstalledAppsOnFirstLaunchIfNeeded() {
        // 不再读取本机已安装应用，避免冗余连接与误接管外部 App
    }
    
    /// 刷新本地在管应用与证书状态（不再扫描本机已安装应用列表）
    public func syncInstalledAppsFromDevice(force: Bool = false) async -> (success: Bool, message: String) {
        await MainActor.run {
            self.refreshCertInfo()
            self.cleanAndDeduplicateApps()
            self.lastSyncInstalledAppsTime = Date()
        }
        let count = self.sideloadedApps.count
        let countMsg = self.hasCustomCertificate ? "\(count) 个" : "\(count)/3 个"
        return (true, "已刷新本地自签应用列表 (\(countMsg))")
    }
    
    public func saveSideloadedApps() {
        if let data = try? JSONEncoder().encode(sideloadedApps) {
            UserDefaults.standard.set(data, forKey: sideloadedAppsKey)
        }
    }
    
    public func saveConfig() {
        if !config.anisetteServerURL.isEmpty {
            UserDefaults.standard.set(config.anisetteServerURL, forKey: "last_successful_auth_server")
        }
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: configKey)
        }
    }
    
    public func savePairingFile(_ file: PairingFile) {
        self.pairingFile = file
        if let data = try? JSONEncoder().encode(file) {
            UserDefaults.standard.set(data, forKey: pairingKey)
        }
        // 同步持久化写入 Keychain 与 iCloud 云端备份，防卸载重装丢失
        PairingCloudBackupManager.shared.backupPairingFile(file)
        syncSibootRescueBundle()
    }

    /// 将配对文件与 isideload 开发者会话同步至 Documents/SibootRescue/，
    /// 以便掉签后在 Open Minis 中直接挂载 Gnoix 文件夹即可免配对、免登录覆盖重签。
    public func syncSibootRescueBundle() {
        guard !LCMachOHelper.isContainerGuestRunning() else { return }
        let currentPairingRaw = self.pairingFile?.rawData
        let currentAppleID = self.config.appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let currentAnisette = self.config.anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines)

        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
            let rescueDir = docs.appendingPathComponent("SibootRescue", isDirectory: true)
            try? fm.createDirectory(at: rescueDir, withIntermediateDirectories: true)

            // 1. 同步 RemotePairing 配对文件
            let rescuePairingURL = rescueDir.appendingPathComponent("rp_pairing_file.plist")
            if let raw = currentPairingRaw, !raw.isEmpty {
                try? raw.write(to: rescuePairingURL, options: .atomic)
            } else if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                let appSupportRP = appSupport.appendingPathComponent("rp_pairing_file.plist")
                if fm.fileExists(atPath: appSupportRP.path) {
                    try? fm.removeItem(at: rescuePairingURL)
                    try? fm.copyItem(at: appSupportRP, to: rescuePairingURL)
                }
            }

            // 2. 同步 isideload 开发者会话与签名密钥（不存明文密码）
            let srcStorage = SigningBackendRegistry.shared.current.storageDirectory
            let dstStorage = rescueDir.appendingPathComponent("isideload", isDirectory: true)
            try? fm.createDirectory(at: dstStorage, withIntermediateDirectories: true)
            if let enumerator = fm.enumerator(at: srcStorage, includingPropertiesForKeys: [.isDirectoryKey]) {
                for case let srcURL as URL in enumerator {
                    let rel = srcURL.path.replacingOccurrences(of: srcStorage.path, with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    guard !rel.isEmpty else { continue }
                    let dstURL = dstStorage.appendingPathComponent(rel)
                    let isDir = (try? srcURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    if isDir {
                        try? fm.createDirectory(at: dstURL, withIntermediateDirectories: true)
                    } else {
                        try? fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if srcURL.lastPathComponent == "developer_session.json",
                           let raw = try? Data(contentsOf: srcURL),
                           var json = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
                           let aid = json["apple_id"] as? String {
                            json["apple_id"] = aid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            if let norm = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted]) {
                                try? norm.write(to: dstURL, options: .atomic)
                                continue
                            }
                        }
                        try? fm.removeItem(at: dstURL)
                        try? fm.copyItem(at: srcURL, to: dstURL)
                    }
                }
            }

            // 3. 同步 Apple ID 账号记录（仅邮箱，供 siboot 自动选中）
            if !currentAppleID.isEmpty {
                let accountsURL = rescueDir.appendingPathComponent("apple-accounts")
                try? (currentAppleID + "\n").write(to: accountsURL, atomically: true, encoding: .utf8)
            }

            // 4. 同步上次使用的 Anisette 服务器地址
            if !currentAnisette.isEmpty && currentAnisette.hasPrefix("http") {
                let aniURL = rescueDir.appendingPathComponent("anisette-server")
                try? (currentAnisette + "\n").write(to: aniURL, atomically: true, encoding: .utf8)
            }
        }
    }
    
    /// 手动更新当前配对凭证所绑定的设备 UDID
    public func updatePairingFileUDID(_ newUDID: String) {
        let clean = newUDID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let current = pairingFile else { return }
        let updated = current.updatingUDID(clean)
        savePairingFile(updated)
    }
    
    public func removePairingFile() {
        self.pairingFile = nil
        UserDefaults.standard.removeObject(forKey: pairingKey)
        UserDefaults.standard.removeObject(forKey: legacyPairingKey)
        PairingCloudBackupManager.shared.removeAllBackups()
    }
    
    // MARK: - 证书状态刷新
    
    public func refreshCertInfo() {
        let newCert = SigningEngine.shared.autoAdoptEmbeddedProvisionIfAvailable() ?? SigningEngine.shared.inspectCurrentAppCertificate()
        if self.certInfo.profileUUID != newCert.profileUUID ||
           self.certInfo.daysRemaining != newCert.daysRemaining ||
           self.certInfo.certificateName != newCert.certificateName ||
           self.certInfo.fingerprint != newCert.fingerprint {
            self.certInfo = newCert
        }
    }
    
    // MARK: - 本地独立证书管理
    
    /// 导入本地独立 P12 证书与描述文件
    public func importCustomCertificate(p12Data: Data, password: String, provisionData: Data) -> (success: Bool, message: String) {
        do {
            let info = try SigningEngine.shared.saveCustomCertificate(p12Data: p12Data, password: password, provisionData: provisionData)
            self.certInfo = info
            
            // 自动更新应用列表中的有效期与宿主状态
            cleanAndDeduplicateApps()
            
            // 关键：同时无缝同步给沙盒容器 (JIT-Less 模式) 并保存配套描述文件
            GnoixContainerManager.shared.saveJITLessCertificate(p12Data: p12Data, password: password)
            if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let customProvURL = docs.appendingPathComponent("custom.mobileprovision")
                try? provisionData.write(to: customProvURL, options: .atomic)
            }
            GnoixContainerManager.shared.invalidateAllContainerSignatures()
            
            let msg = "🎉 成功导入本地独立证书！(到期时间: \(info.formattedExpirationDate))"
            NSLog("[AutoSignManager] %@", msg)
            return (true, msg)
        } catch {
            NSLog("[AutoSignManager] 导入本地证书失败: %@", error.localizedDescription)
            return (false, "导入本地证书失败: \(error.localizedDescription)")
        }
    }
    
    /// 移除本地独立证书并恢复默认状态
    public func removeCustomCertificate() {
        SigningEngine.shared.removeCustomCertificate()
        refreshCertInfo()
        cleanAndDeduplicateApps()
    }
    
}
