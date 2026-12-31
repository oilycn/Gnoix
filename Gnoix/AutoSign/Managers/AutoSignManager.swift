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
    /// 配对凭证未能写入 Keychain 时的原因（仅诊断文本）；本会话内存态仍可用，前台自动重试落盘。
    @Published public private(set) var pairingPersistenceError: String? = nil
    /// 设备明确返回 InvalidHostID 后置位；重新导入有效配对文件或验证成功后自动清除。
    @Published public private(set) var pairingCredentialRejected: Bool = false
    /// 双协议文件半边失效标记，防止合并旧失效半边凭证
    private var lockdownCredentialRejected: Bool = false
    private var remoteCredentialRejected: Bool = false
    /// 配对状态变更代次：用于丢弃启动期异步 Keychain 恢复结果，避免覆盖用户新保存/移除的配对
    private var pairingStateGeneration: Int = 0
    private let pairingRejectedKey = "gnoix_pairing_rejected_v1"
    private let lockdownRejectedKey = "gnoix_pairing_lockdown_rejected"
    private let remoteRejectedKey = "gnoix_pairing_remote_rejected"
    private let pairingLastValidatedKey = "gnoix_pairing_last_validated_at_v1"
    private let pairingLastKeepaliveAttemptKey = "gnoix_pairing_last_keepalive_attempt_v1"
    private var pairingKeepaliveInFlight = false
    private var lastPairingKeepaliveAttempt: Date?
    /// iOS 11+ 会让超过 30 天未使用的 Lockdown 配对记录过期。前台每 7 天做一次
    /// 轻量 StartSession 以刷新“最近使用时间”，避免长期只用同一份文件却被系统回收。
    private static let pairingKeepaliveInterval: TimeInterval = 7 * 24 * 60 * 60
    private static let pairingKeepaliveRetryInterval: TimeInterval = 6 * 60 * 60
    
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
        let activeEmail = config.appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeKey = activeEmail.lowercased()
        if !activeKey.isEmpty,
           let selectedTeam = isValid(config.selectedTeamIDByAppleID[activeKey]) {
            return selectedTeam
        }
        if !activeEmail.isEmpty,
           let acctTeam = isValid(AppleAccountStore.shared.record(forEmail: activeEmail)?.lastTeamID) {
            return acctTeam
        }
        // 仅当 Keychain 中记录的活跃邮箱为空或与 config.appleID 一致时，才信任全局 gnoix_apple_team_id 槽位，防止跨账号串用
        let kcEmail = (SecureStore.value(for: "gnoix_apple_id") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let kcMatchesActive = activeEmail.isEmpty || kcEmail.isEmpty || kcEmail.caseInsensitiveCompare(activeEmail) == .orderedSame
        if kcMatchesActive,
           let saved = isValid(UserDefaults.standard.string(forKey: "gnoix_apple_team_id"))
            ?? isValid(SecureStore.value(for: "gnoix_apple_team_id"))
            ?? isValid(SecureStore.value(for: "wftv_apple_team_id")) {
            return saved
        }
        // 多账号模式下禁止回落到宿主的 Team ID，避免第二个账号未拉取 Team 时误用第一个账号的 Team ID
        if savedAppleAccounts.count <= 1 || activeEmail.isEmpty {
            if let certTeam = isValid(certInfo.teamID) {
                return certTeam
            }
            if let hostTeam = isValid(SigningEngine.shared.getCurrentAppTeamIdentifier()) {
                return hostTeam
            }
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
    // 短信投递失败恢复（对齐 apple-auth v0.1.5）：可重新选择手机号或在允许时切回受信任设备
    @Published public var showingTwoFactorSMSRecovery: Bool = false
    @Published public var twoFactorSMSRecoveryMessage: String = ""
    @Published public var twoFactorSMSAllowsTrustedDevice: Bool = true
    @Published public var twoFactorSMSAttemptsRemaining: Int = 3
    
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
    /// 已加密保存的全部 Apple ID 账号摘要（支持多账号免密秒切）
    @Published public var savedAppleAccounts: [AppleAccountSummary] = []
    /// 每次完成一次新账号/刷新登录时自增，供「添加账号」弹窗准确检测完成事件
    @Published public var appleLoginCompletionCount: Int = 0
    /// 当前是否正由 AppleLoginSheetView 内嵌展示登录/2FA 流程（避免外部重复弹出 TwoFactorSheetView）
    var isAppleLoginSheetActive: Bool = false
    /// 发起新账号登录/重登前的活跃账号邮箱，用于在失败或取消 2FA 后自动恢复原会话
    var previousAccountBeforeLogin: String? = nil
    /// 当前正在进行的 Apple ID 登录任务句柄（弹窗关闭时立即取消，防止后台空转锤击苹果接口）
    var activeAppleLoginTask: Task<Void, Never>? = nil
    /// 按账号记录被动拉取 App ID 列表失败时间戳（30 秒退避，防止切换界面高频触发 -22411 / 1100 风暴）
    var lastAppIDsFetchFailureByAccount: [String: Date] = [:]
    /// 拉取配额期间若发生重复触发或切号，记录待补拉标记（结束后最多补拉一次）
    private var pendingRefetchAppIDsForce: Bool = false
    private var hasPendingRefetchRequest: Bool = false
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
    /// 触发 7460 拦截时的实际操作账号邮箱，确保决策页查/撤该账号的云端证书
    @Published public var pendingCertReuseAccountEmail: String? = nil
    /// 决策完成后要重试的原操作（内部状态，不发布）
    var pendingCertReuseContext: CertReuseRetryContext? = nil
    /// 重试轮次标志：决策后重试若再次被 7460 拦截，按普通失败文案收尾、不再弹窗（防死循环），由 consumeCertReuseBlock 消费
    var certReuseRetrySuppressed: Bool = false
    /// 决策后重试开始时自增：AutoSignView 据此重新弹出签名控制台，避免撤销后控制台消失看起来像流程中断
    @Published public var certReuseRetryPresentationToken: Int = 0
    @Published public var certReuseRetryConsoleAppName: String = ""

    /// 决策后重试的原操作上下文：关联值即重调原入口所需的全部参数
    public enum CertReuseRetryContext {
        case manualRenewAll
        case performRenew(force: Bool)
        case renewSingleApp(SideloadedApp)
        case syncAppleCertificateToContainer
        case installExistingAppToSpringboard(SideloadedApp)
        case resignAndInstallApp(SideloadedApp)
        case installExternalIPA(
            url: URL,
            stagedCopyURL: URL?,
            targetBundleIDOverride: String?,
            keepExtensionsOverride: Bool?,
            signingRouteOverride: SigningRoute?,
            displayNameOverride: String?,
            appleIDOverride: String?
        )
    }

    private func cleanupStagedRetryIPA(for context: CertReuseRetryContext?) {
        guard case .installExternalIPA(_, let stagedCopyURL, _, _, _, _, _) = context,
              let stagedCopyURL else { return }
        try? FileManager.default.removeItem(at: stagedCopyURL)
    }

    private func stageIPAForCertReuseRetry(_ sourceURL: URL) -> URL? {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path) else {
            NSLog("[AutoSignManager] ⚠️ 暂存重试 IPA 失败，源文件不存在: %@", sourceURL.path)
            return nil
        }
        let stageDir = fm.temporaryDirectory.appendingPathComponent("CertReuseRetryPending", isDirectory: true)
        do {
            try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
            // 顺手清理超过 24 小时的遗留暂存包
            let cutoff = Date().addingTimeInterval(-86400)
            if let existing = try? fm.contentsOfDirectory(
                at: stageDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: .skipsHiddenFiles
            ) {
                for item in existing {
                    if let modDate = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                       modDate < cutoff {
                        try? fm.removeItem(at: item)
                    }
                }
            }
            let stagedURL = stageDir.appendingPathComponent("\(UUID().uuidString)_\(sourceURL.lastPathComponent)")
            try? fm.removeItem(at: stagedURL)
            // 优先使用 APFS 硬链接实现零拷贝保活（调用方删掉原路径后仍可读取）
            do {
                try fm.linkItem(at: sourceURL, to: stagedURL)
            } catch {
                try fm.copyItem(at: sourceURL, to: stagedURL)
            }
            guard fm.fileExists(atPath: stagedURL.path) else { return nil }
            NSLog("[AutoSignManager] 📦 已暂存待重试 IPA 副本: %@", stagedURL.lastPathComponent)
            return stagedURL
        } catch {
            NSLog("[AutoSignManager] ⚠️ 暂存重试 IPA 失败: %@", error.localizedDescription)
            return nil
        }
    }

    /// 前台入口在操作失败后调用：若本次操作期间发生过云端预检拦截（以 AppleAuthService 旁路记录的时间窗判定），
    /// 存好重试上下文并置位决策弹窗，返回 true 表示已转入决策流程、调用方不要再显示普通失败文案；
    /// 否则返回 false，调用方照常收尾。重试轮次（certReuseRetrySuppressed）命中时消费标志并返回 false。
    /// ⚠️ 仅限前台交互入口调用：后台续签与容器 try? 调用不接决策 UI，行为保持证书第 1 步现状。
    func consumeCertReuseBlock(since operationStart: Date, context: CertReuseRetryContext, fallbackMessage: String? = nil) -> Bool {
        let block: (count: Int, nearestExpiration: String?, recordedAt: Date)
        if let fresh = AppleAuthService.shared.lastCloudCertReuseBlock, fresh.recordedAt >= operationStart {
            block = fresh
        } else {
            // 兜底：部分签名后端/错误文案可能未写入旁路记录（如 Rust/SideSigner 透传的 7460），
            // 只要本次操作错误明确指向证书配额已满，也按 BariStore 语义进入单张证书撤销决策。
            let msg = (fallbackMessage ?? "").lowercased()
            let isQuotaFull = msg.contains("7460") || msg.contains("3250")
                || msg.contains("maximum number of certificates")
                || fallbackMessage?.contains("云端开发证书已达上限") == true
            guard isQuotaFull else { return false }
            block = (count: 1, nearestExpiration: nil, recordedAt: Date())
        }
        if certReuseRetrySuppressed {
            certReuseRetrySuppressed = false
            return false
        }
        cleanupStagedRetryIPA(for: pendingCertReuseContext)
        let resolvedContext: CertReuseRetryContext
        if case .installExternalIPA(let url, nil, let targetBundleIDOverride, let keepExtensionsOverride, let signingRouteOverride, let displayNameOverride, let appleIDOverride) = context {
            let stagedURL = stageIPAForCertReuseRetry(url)
            resolvedContext = .installExternalIPA(
                url: url,
                stagedCopyURL: stagedURL,
                targetBundleIDOverride: targetBundleIDOverride,
                keepExtensionsOverride: keepExtensionsOverride,
                signingRouteOverride: signingRouteOverride,
                displayNameOverride: displayNameOverride,
                appleIDOverride: appleIDOverride
            )
        } else {
            resolvedContext = context
        }
        pendingCertReuseInfo = (count: block.count, nearestExpiration: block.nearestExpiration)
        let activeEmail = config.appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingCertReuseAccountEmail = activeEmail.isEmpty ? nil : activeEmail
        pendingCertReuseContext = resolvedContext
        showingCertReuseDecision = true
        return true
    }

    /// 决策页「导入成功」或「吊销成功」后调用：收起决策页并按 pending 上下文重新调用原入口一次。
    /// 重调前置位 certReuseRetrySuppressed，保证重试再被 7460 拦截时按普通失败收尾、绝不二次弹窗。
    public func retryAfterCertReuseResolution() {
        let context = pendingCertReuseContext
        pendingCertReuseContext = nil
        pendingCertReuseInfo = nil
        pendingCertReuseAccountEmail = nil
        showingCertReuseDecision = false
        guard let context = context else {
            statusMessage = "已撤销所选证书。请重新点击签名或续签以继续。"
            alertMessage = statusMessage
            showingAlert = true
            return
        }
        certReuseRetrySuppressed = true
        statusMessage = "已撤销所选证书，正在继续原任务..."
        switch context {
        case .manualRenewAll:
            Task {
                try? await Task.sleep(nanoseconds: 450_000_000)
                self.runManualRenew()
            }
        case .performRenew(let force):
            Task {
                defer { self.certReuseRetrySuppressed = false }
                try? await Task.sleep(nanoseconds: 450_000_000)
                let res = await performRenew(force: force)
                if !res.success, !self.showingCertReuseDecision, self.pendingCertReuseContext == nil, !self.showingAlert {
                    self.alertMessage = res.message
                    self.showingAlert = true
                }
            }
        case .renewSingleApp(let app):
            Task {
                defer { self.certReuseRetrySuppressed = false }
                try? await Task.sleep(nanoseconds: 450_000_000)
                let res = await renewSingleApp(app)
                if !res.success, !self.showingCertReuseDecision, self.pendingCertReuseContext == nil, !self.showingAlert {
                    self.alertMessage = res.message
                    self.showingAlert = true
                }
            }
        case .syncAppleCertificateToContainer:
            Task {
                defer { self.certReuseRetrySuppressed = false }
                try? await Task.sleep(nanoseconds: 450_000_000)
                await silentSyncAppleCertificateToContainer()
                if !self.showingCertReuseDecision, self.pendingCertReuseContext == nil, !self.showingAlert {
                    self.statusMessage = "已撤销所选证书并完成 Apple ID 证书同步。"
                    self.alertMessage = self.statusMessage
                    self.showingAlert = true
                }
            }
        case .installExistingAppToSpringboard(let app):
            Task {
                defer { self.certReuseRetrySuppressed = false }
                try? await Task.sleep(nanoseconds: 450_000_000)
                let res = await installExistingAppToSpringboard(app)
                if !self.showingCertReuseDecision, self.pendingCertReuseContext == nil {
                    self.alertMessage = res.message
                    self.showingAlert = true
                }
            }
        case .resignAndInstallApp(let app):
            Task {
                defer { self.certReuseRetrySuppressed = false }
                try? await Task.sleep(nanoseconds: 450_000_000)
                let res = await resignAndInstallApp(app)
                if !self.showingCertReuseDecision, self.pendingCertReuseContext == nil {
                    self.alertMessage = res.message
                    self.showingAlert = true
                }
            }
        case .installExternalIPA(let url, let stagedCopyURL, let targetBundleIDOverride, let keepExtensionsOverride, let signingRouteOverride, let displayNameOverride, let appleIDOverride):
            let retryURL = stagedCopyURL ?? url
            if let displayNameOverride, !displayNameOverride.isEmpty {
                self.pendingInstallDisplayName = displayNameOverride
            }
            // 恢复签名控制台，保证用户看到“撤销后继续安装”的完整进度与最终结果
            self.certReuseRetryConsoleAppName = (displayNameOverride?.isEmpty == false)
                ? displayNameOverride!
                : retryURL.deletingPathExtension().lastPathComponent
            self.certReuseRetryPresentationToken += 1
            Task {
                defer {
                    self.certReuseRetrySuppressed = false
                    if let stagedCopyURL {
                        try? FileManager.default.removeItem(at: stagedCopyURL)
                    }
                }
                // 等待决策 Sheet 完成收起动画，避免后续 UIAlertController/Modal 呈现冲突造成卡死
                try? await Task.sleep(nanoseconds: 450_000_000)
                let res = await installExternalIPA(
                    url: retryURL,
                    targetBundleIDOverride: targetBundleIDOverride,
                    keepExtensionsOverride: keepExtensionsOverride,
                    signingRouteOverride: signingRouteOverride,
                    appleIDOverride: appleIDOverride
                )
                if !res.success, !self.showingCertReuseDecision, self.pendingCertReuseContext == nil, !self.showingAlert {
                    self.alertMessage = res.message
                    self.showingAlert = true
                }
            }
        }
    }

    /// 决策页「取消」：收起决策页并给出状态文案，不重试
    public func cancelCertReuseDecision() {
        cleanupStagedRetryIPA(for: pendingCertReuseContext)
        pendingCertReuseContext = nil
        pendingCertReuseInfo = nil
        pendingCertReuseAccountEmail = nil
        showingCertReuseDecision = false
        statusMessage = "已取消证书重置，本次操作未执行。"
    }

    @MainActor
    public func presentCloudCertificatesFor7460(reason: String? = nil) {
        self.cloudCert7460PromptMessage = reason ?? "检测到 Apple ID 云端开发证书已达上限 (7460)。为避免影响其他设备或已安装应用的 7 天签名，Gnoix 不会自动撤销；请在下方查看云端证书并自行选择是否撤销，或点击右上角「暂不撤销」。"
        self.showingCloudCertificatesFor7460 = true
    }

    /// 兜底处理未携带重试上下文的 7460 提示：统一进入 BariStore 式单张撤销决策页，而不是旧的云端证书列表
    @MainActor
    public func presentCertReuseDecisionFallback(reason: String? = nil) {
        guard !showingCertReuseDecision else { return }
        if let block = AppleAuthService.shared.lastCloudCertReuseBlock,
           Date().timeIntervalSince(block.recordedAt) < 600 {
            pendingCertReuseInfo = (count: block.count, nearestExpiration: block.nearestExpiration)
        } else {
            pendingCertReuseInfo = (count: 1, nearestExpiration: nil)
        }
        pendingCertReuseContext = nil
        statusMessage = "检测到云端开发证书名额已满 (7460)，请选择一张证书撤销后重试。"
        showingCertReuseDecision = true
    }

    /// 续签前检查：免费个人账号模式下，已登录但缺少新版长效续签票据
    public var shouldPromptReLoginForGrandSlamTicket: Bool {
        guard isLoggedInApple, !AppleAuthService.shared.hasPersistedGrandSlamTicket else { return false }
        // 双通道下仅当宿主本身也是分发签且无 Apple ID 通道应用时才跳过重登提示；ID 签宿主始终需要保持票据可用
        if isAdHocDirectSignMode && hasCustomCertificate && !hasAnyAppleIDRoutedApp {
            return false
        }
        return true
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
        guard isLoggedInApple else { return true }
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
            return min(effectiveMaxAppIDQuota, max(0, avail))
        }
        let trackedCount = registeredAppIDs.count + coolingHistoryAppIDs.count
        return max(0, effectiveMaxAppIDQuota - trackedCount)
    }

    public var effectiveUsedAppIDQuota: Int {
        if appIDAvailableQuantity != nil {
            return min(effectiveMaxAppIDQuota, max(0, effectiveMaxAppIDQuota - effectiveRemainingAppIDQuota))
        }
        let trackedCount = registeredAppIDs.count + coolingHistoryAppIDs.count
        return min(effectiveMaxAppIDQuota, max(0, trackedCount))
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

    // 本次安装弹窗选择的签名通道（Apple ID 7 天签名 / 独立 P12 证书，用后即清）
    @Published public var pendingInstallSigningRoute: SigningRoute? = nil
    /// #26：安装/签名前允许用户自定义应用显示名称（仅覆盖 CFBundleDisplayName/CFBundleName，不改 Bundle ID）
    @Published public var pendingInstallDisplayName: String? = nil
    /// 本次安装弹窗配置的「安装设置」（用后即清）
    @Published public var pendingInstallSettings: PreInstallSettings? = nil
    /// 本次安装弹窗临时选中的 Apple ID（仅作用于本次安装，不改动当前页面选中账号）
    @Published public var pendingInstallAppleID: String? = nil
    /// 临时切号执行安装/续签时锁住页面展示的原选中账号邮箱，避免界面闪烁跳号
    @Published public internal(set) var pinnedDisplayAppleID: String? = nil
    /// 临时切号执行期间锁定的页面展示快照（邮箱 + Team ID + App ID 列表与周配额同源）
    @Published public internal(set) var pinnedDisplaySnapshot: ScopedAppleAccountSnapshot? = nil
    /// 当前内存中 registeredAppIDs / appIDAvailableQuantity / appIDMaxQuantity 的权威归属邮箱（小写）
    internal var registeredAppIDsOwnerEmail: String? = nil
    /// 启动期账户引导完成标志（防止快捷指令冷启动 1.2s 后异步回写覆盖当前账号）
    private var hasHydratedAccountBootstrap: Bool = false

    /// 面向 UI 展示的当前选中 Apple ID（临时切号执行期间保持显示原页面账号）
    public var displayedActiveAppleID: String {
        let pinned = pinnedDisplayAppleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return pinned.isEmpty ? config.appleID : pinned
    }

    /// 面向 UI 展示的 Team ID（严格按 displayedActiveAppleID 解析，杜绝切号期间混显 B 账号 Team）
    public var displayedTeamID: String? {
        let isValid: (String?) -> String? = { raw in
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty, trimmed != "未知", trimmed.lowercased() != "unknown" else {
                return nil
            }
            return trimmed
        }
        let email = displayedActiveAppleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = email.lowercased()
        if !key.isEmpty {
            if let selected = isValid(config.selectedTeamIDByAppleID[key]) {
                return selected
            }
            if let stored = isValid(AppleAccountStore.shared.record(forEmail: email)?.lastTeamID) {
                return stored
            }
        }
        if pinnedDisplaySnapshot == nil && savedAppleAccounts.count <= 1 {
            return currentEffectiveTeamID
        }
        return nil
    }

    public var displayedRegisteredAppIDs: [RegisteredAppID] {
        pinnedDisplaySnapshot?.originalRegisteredAppIDs ?? registeredAppIDs
    }

    public var displayedCoolingHistoryAppIDs: [RegisteredAppID] {
        pinnedDisplaySnapshot?.originalCoolingHistory ?? coolingHistoryAppIDs
    }

    public var displayedAppIDAvailableQuantity: Int? {
        if let snap = pinnedDisplaySnapshot {
            return snap.originalAvailableQty
        }
        return appIDAvailableQuantity
    }

    public var displayedMaxAppIDQuota: Int {
        if let snap = pinnedDisplaySnapshot {
            return snap.originalMaxQty > 0 ? snap.originalMaxQty : 10
        }
        return effectiveMaxAppIDQuota
    }

    public var displayedRemainingAppIDQuota: Int {
        let maxQ = displayedMaxAppIDQuota
        if let avail = displayedAppIDAvailableQuantity {
            return min(maxQ, max(0, avail))
        }
        let tracked = displayedRegisteredAppIDs.count + displayedCoolingHistoryAppIDs.count
        return max(0, maxQ - tracked)
    }

    public var displayedUsedAppIDQuota: Int {
        let maxQ = displayedMaxAppIDQuota
        if displayedAppIDAvailableQuantity != nil {
            return min(maxQ, max(0, maxQ - displayedRemainingAppIDQuota))
        }
        let tracked = displayedRegisteredAppIDs.count + displayedCoolingHistoryAppIDs.count
        return min(maxQ, max(0, tracked))
    }

    public var displayedUnknownHistoricalAppIDQuota: Int {
        max(0, displayedUsedAppIDQuota - displayedRegisteredAppIDs.count - displayedCoolingHistoryAppIDs.count)
    }

    /// 分享扩展「用 Gnoix 打开」最近一次处理的请求 ID / 时间，避免冷启动时 AppDelegate 与 SceneDelegate 重复消费
    var lastHandledHostOpenRequestID: String? = nil
    var lastHandledHostOpenRequestTime: Date? = nil
    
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
    let registeredAppIDsOwnerKey = "gnoix_appid_cache_owner_v1"
    let registeredAppIDsByAccountKey = "gnoix_registered_app_ids_by_account_v2"
    let appIDHistoryLedgerKey = "gnoix_appid_history_ledger_v1"
    let isLoggedInAppleKey = "gnoix_is_logged_in_apple"

    let legacyConfigKey = "wftv_autosign_config_v1"
    let legacyPairingKey = "wftv_autosign_pairing_v1"
    let legacySideloadedAppsKey = "wftv_sideloaded_apps_v1"
    let legacyRegisteredAppIDsKey = "wftv_registered_app_ids_v1"
    let legacyIsLoggedInAppleKey = "wftv_is_logged_in_apple"
    
    private init() {
        // 第 0/2/3 批 hotd0g 防御：启动时清理旧版明文残留（SibootRescue、Documents 证书双文件、临时配对文件）
        Self.performLegacyPlaintextCleanup()
        // 后台异步清理因 OOM/中断残留的迁移临时文件（避免 10GB+ tmp 占用）
        DispatchQueue.global(qos: .utility).async {
            HostMigrationService.shared.cleanupAbandonedTempFiles()
        }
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
                if self.hasHydratedAccountBootstrap || self.isProcessing || self.pinnedDisplayAppleID != nil {
                    NSLog("[AutoSignManager] ℹ️ 账户已完成后台水合或正在临时执行任务，跳过冷启动异步账户状态回写")
                    return
                }
                if let sid = discoveredID {
                    self.config.appleID = sid
                    self.saveConfig()
                    self.hydrateAppIDQuotaFromLocalCache(forEmail: sid)
                }
                self.reconcileActiveKeychainWithConfigIfNeeded(reason: "cold_launch_bootstrap")
                self.applePassword = pwd
                self.isLoggedInApple = loggedIn
                UserDefaults.standard.set(loggedIn, forKey: appleIDFlagKey)
                let finalAppleID = self.config.appleID.trimmingCharacters(in: .whitespacesAndNewlines)
                if loggedIn && !finalAppleID.isEmpty {
                    let activeTeamID = self.rememberedTeamIDForCurrentAccount ?? self.certInfo.teamID
                    let activeTeamName = (self.certInfo.teamID == activeTeamID) ? self.certInfo.teamName : nil
                    let usedQuota = self.verifiedUsedQuotaForSnapshot(email: finalAppleID)
                    AppleAccountStore.shared.migrateActiveAccountIfNeeded(
                        email: finalAppleID,
                        teamID: activeTeamID,
                        teamName: activeTeamName,
                        appIDUsed: usedQuota,
                        appIDMax: self.appIDMaxQuantity
                    )
                }
                self.savedAppleAccounts = AppleAccountStore.shared.allSummaries()
                self.hasHydratedAccountBootstrap = true
            }
        }
    }

    /// 供快捷指令 / 后台任务冷启动时同步水合多账号状态与归属信息，杜绝冷启动 1.2s 窗口期串号或漏账号
    @MainActor
    public func ensureAccountsHydratedForBackgroundUse() {
        guard !hasHydratedAccountBootstrap else { return }
        self.reconcileActiveKeychainWithConfigIfNeeded(reason: "background_hydrate")
        let pwd = SecureStore.value(for: "gnoix_apple_password") ?? SecureStore.value(for: "wftv_apple_password") ?? ""
        var savedAppleID = self.config.appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if savedAppleID.isEmpty, let sid = SigningBackendRegistry.shared.current.getSavedAppleID(), !sid.isEmpty {
            savedAppleID = sid.trimmingCharacters(in: .whitespacesAndNewlines)
            self.config.appleID = savedAppleID
            self.saveConfig()
            self.hydrateAppIDQuotaFromLocalCache(forEmail: savedAppleID)
        }
        SigningBackendRegistry.shared.current.syncSessionToSecureStore(appleID: savedAppleID)

        let hasAppleID = !savedAppleID.isEmpty
        let hasSession = hasAppleID && (
            SigningBackendRegistry.shared.current.hasSavedSession(appleID: savedAppleID)
                || SigningBackendRegistry.shared.current.hasSavedSession(appleID: "")
        )
        let hasToken = hasAppleID && AppleAuthService.shared.getStoredSessionToken() != nil
        let hasPassword = hasAppleID && !pwd.isEmpty
        let loggedIn = hasAppleID && (hasSession || hasToken || hasPassword || AppleAuthService.shared.isLoggedIn)

        self.applePassword = pwd
        self.isLoggedInApple = loggedIn
        UserDefaults.standard.set(loggedIn, forKey: isLoggedInAppleKey)
        if loggedIn && !savedAppleID.isEmpty {
            let activeTeamID = self.rememberedTeamIDForCurrentAccount ?? self.certInfo.teamID
            let activeTeamName = (self.certInfo.teamID == activeTeamID) ? self.certInfo.teamName : nil
            let usedQuota = self.verifiedUsedQuotaForSnapshot(email: savedAppleID)
            AppleAccountStore.shared.migrateActiveAccountIfNeeded(
                email: savedAppleID,
                teamID: activeTeamID,
                teamName: activeTeamName,
                appIDUsed: usedQuota,
                appIDMax: self.appIDMaxQuantity
            )
        }
        self.savedAppleAccounts = AppleAccountStore.shared.allSummaries()
        self.cleanAndDeduplicateApps()
        self.hasHydratedAccountBootstrap = true
    }
    
    // MARK: - 计算属性
    
    public var hasCustomCertificate: Bool {
        return SigningEngine.shared.hasCustomCertificate()
    }
    
    public var isUserLoggedIn: Bool {
        if hasCustomCertificate || isAppleIDSigningAvailable { return true }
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
        // 读取配置 (优先新键，兼容迁移旧键)；走 loadCurrent 以便完成 shortcutsSecretKey 迁移并立即清除 UD 明文字段
        self.config = AutoSignConfig.loadCurrent()
        
        // 读取配对凭证（第 2 批 hotd0g 防御）：
        // - UD 只存非秘密索引 PairingFileIndex；完整凭证仅存 Keychain 备份（PairingCloudBackupManager）；
        // - 旧版本 UD 中若仍是完整 PairingFile 明文 JSON：先写入 Keychain 备份并回读确认，再改写为索引；
        // - 已有索引时从 Keychain 恢复完整凭证（恢复失败保留索引，不丢数据）。
        let veryLegacyPairingKey = "wftv_pairing_file"
        let pairingData = UserDefaults.standard.data(forKey: pairingKey)
            ?? UserDefaults.standard.data(forKey: legacyPairingKey)
            ?? UserDefaults.standard.data(forKey: veryLegacyPairingKey)
        let pairingKeyName = self.pairingKey
        // 注意：PairingFile 与 PairingFileIndex 的 JSON 字段有交集，直接用 PairingFile 解码索引会“成功”得到空壳；
        // 必须用 hasValidCredentials（真实密钥材料）确认是旧版完整明文配对。
        if let data = pairingData,
           let legacyPairing = try? JSONDecoder().decode(PairingFile.self, from: data),
           legacyPairing.hasValidCredentials {
            // 升级迁移：先确保 Keychain 备份存在并回读成功，再把 UD 明文替换为非秘密索引
            if PairingCloudBackupManager.shared.backupPairingFile(legacyPairing) {
                if let idxData = try? JSONEncoder().encode(PairingFileIndex(pairing: legacyPairing)) {
                    UserDefaults.standard.set(idxData, forKey: pairingKeyName)
                    UserDefaults.standard.removeObject(forKey: legacyPairingKey)
                    UserDefaults.standard.removeObject(forKey: veryLegacyPairingKey)
                }
                NSLog("[AutoSignManager] ✅ 旧版 UD 明文配对凭证已迁移至 Keychain 唯一恢复轨")
            } else {
                self.pairingPersistenceError = PairingCloudBackupManager.shared.lastError ?? SecureStore.lastErrorDescription ?? "Keychain 写入失败"
                NSLog("[AutoSignManager] ⚠️ 配对凭证迁移 Keychain 失败，暂保留旧 UD 数据等待下次重试")
            }
            self.pairingFile = legacyPairing
        } else {
            // 索引或空/损坏 UD：同步从 Keychain 唯一恢复轨恢复（避免启动后立即续签时 pairingFile 仍为空）
            if pairingData != nil {
                let index = try? JSONDecoder().decode(PairingFileIndex.self, from: pairingData!)
                if index == nil {
                    NSLog("[AutoSignManager] ⚠️ UD 配对数据既非完整配对也非有效索引，将通过 Keychain 恢复")
                }
            }
            if let restored = PairingCloudBackupManager.shared.restorePairingFile(),
               restored.hasValidCredentials {
                self.pairingFile = restored
                self.pairingPersistenceError = nil
                if let idxData = try? JSONEncoder().encode(PairingFileIndex(pairing: restored)) {
                    UserDefaults.standard.set(idxData, forKey: pairingKeyName)
                }
                UserDefaults.standard.removeObject(forKey: legacyPairingKey)
                UserDefaults.standard.removeObject(forKey: veryLegacyPairingKey)
                NSLog("[AutoSignManager] ✅ 已从 Keychain 恢复完整配对凭证 (UDID: %@)", restored.udid)
            } else if pairingData != nil {
                NSLog("[AutoSignManager] ⚠️ Keychain 中未找到有效配对凭证（UD 仅含索引）；请重新导入配对文件或重新配对")
            }
        }
        self.pairingCredentialRejected = UserDefaults.standard.bool(forKey: pairingRejectedKey)
        self.lockdownCredentialRejected = UserDefaults.standard.bool(forKey: lockdownRejectedKey)
        self.remoteCredentialRejected = UserDefaults.standard.bool(forKey: remoteRejectedKey)
        
        // 读取已安装应用列表 (优先新键，兼容迁移旧键)
        reloadSideloadedAppsFromStorage()
        
        // 读取已缓存的苹果官方 App ID 配额列表（优先按账号分桶 v2 缓存，彻底杜绝跨账号串号污染）
        let currentOwnerKey = ledgerAccountKey(for: self.config.appleID)
        let savedOwnerKey = UserDefaults.standard.string(forKey: registeredAppIDsOwnerKey)
        let savedMaxQty = UserDefaults.standard.integer(forKey: "gnoix_appid_max_qty_v1")
        let effectiveSavedMax = savedMaxQty > 0 ? savedMaxQty : 10
        if let bucket = loadCachedAppIDQuota(forEmail: self.config.appleID) {
            self.registeredAppIDs = bucket.registeredAppIDs
            self.appIDAvailableQuantity = bucket.availableQuantity
            self.appIDMaxQuantity = bucket.maxQuantity > 0 ? bucket.maxQuantity : 10
            self.registeredAppIDsOwnerEmail = currentOwnerKey
        } else {
            let decodedSavedIDs: [RegisteredAppID] = {
                guard let data = UserDefaults.standard.data(forKey: registeredAppIDsKey),
                      let savedIDs = try? JSONDecoder().decode([RegisteredAppID].self, from: data) else {
                    return []
                }
                return savedIDs
            }()
            let accountCount = AppleAccountStore.shared.allSummaries().count
            let singleSlotOwnerMatch = (savedOwnerKey != nil && savedOwnerKey == currentOwnerKey && accountCount <= 1)
            let legacySafeRestore = (savedOwnerKey == nil && decodedSavedIDs.count <= effectiveSavedMax && accountCount <= 1)
            if singleSlotOwnerMatch || legacySafeRestore {
                self.registeredAppIDs = decodedSavedIDs
                if UserDefaults.standard.object(forKey: "gnoix_appid_avail_qty_v1") != nil {
                    self.appIDAvailableQuantity = UserDefaults.standard.integer(forKey: "gnoix_appid_avail_qty_v1")
                }
                if savedMaxQty > 0 {
                    self.appIDMaxQuantity = savedMaxQty
                }
                self.registeredAppIDsOwnerEmail = currentOwnerKey
                saveCachedAppIDQuota(
                    forEmail: self.config.appleID,
                    registeredAppIDs: self.registeredAppIDs,
                    availableQuantity: self.appIDAvailableQuantity,
                    maxQuantity: self.appIDMaxQuantity
                )
            } else {
                self.registeredAppIDs = []
                self.appIDAvailableQuantity = nil
                self.appIDMaxQuantity = (AppleAccountStore.shared.record(forEmail: self.config.appleID)?.appIDMaxQuantity ?? 10) > 0
                    ? (AppleAccountStore.shared.record(forEmail: self.config.appleID)?.appIDMaxQuantity ?? 10)
                    : 10
                self.registeredAppIDsOwnerEmail = currentOwnerKey
            }
        }
        self.coolingHistoryAppIDs = loadActiveCoolingHistoryAppIDs(for: self.config.appleID)
        
        // 清洗与强力去重已安装应用，确保宿主唯一并保留全部在管应用（不硬编码截断为 3 个）
        cleanAndDeduplicateApps()
        
        // 延迟执行一次 AutoSignIPAs / AutoSignOutput 孤儿与临时安装包巡检清理
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.cleanupOrphanedAutoSignIPAs()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            self?.schedulePairingRefreshIfNeeded()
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
            self.retryPersistPairingFileIfNeeded()
            self.schedulePairingRefreshIfNeeded()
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
            // 同步宿主应用的真实版本与证书到期时间 (严格读取宿主自身描述文件，绝不混用导入的 P12 到期时间，也不取 max 残留)
            let dynamicHostVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
            let hostRealExpiration = SigningEngine.shared.inspectHostEmbeddedCertificate()?.expirationDate ?? self.certInfo.expirationDate
            if let hostIdx = self.sideloadedApps.firstIndex(where: { $0.isHostApp }) {
                self.sideloadedApps[hostIdx].version = dynamicHostVersion
                if let hostRealExpiration {
                    self.sideloadedApps[hostIdx].expirationDate = hostRealExpiration
                }
            }
            saveSideloadedApps()
        } else {
            let dynamicHostVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
            let hostRealExpiration = SigningEngine.shared.inspectHostEmbeddedCertificate()?.expirationDate ?? self.certInfo.expirationDate
            self.sideloadedApps = [
                SideloadedApp(
                    bundleID: Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix",
                    appName: "Gnoix",
                    version: dynamicHostVersion,
                    isHostApp: true,
                    installedDate: Date(),
                    expirationDate: hostRealExpiration ?? Date().addingTimeInterval(7 * 86400)
                )
            ]
        }
    }
    
    /// 清洗与强力去重已安装应用，彻底消除重复 ID 与多余的本机标记
    public func cleanAndDeduplicateApps() {
        let hostBundleID = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
        var seenIDs = Set<String>()
        var cleaned: [SideloadedApp] = []
        
        // 1. 确保宿主应用排在第一位，且绝对唯一 (动态获取真实版本号与宿主真实到期日期)
        let dynamicHostVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        let hostRealExpiration = SigningEngine.shared.inspectHostEmbeddedCertificate()?.expirationDate ?? self.certInfo.expirationDate
        var hostApp = self.sideloadedApps.first(where: { $0.isHostApp || $0.bundleID == hostBundleID })
            ?? SideloadedApp(
                bundleID: hostBundleID,
                appName: "Gnoix",
                version: dynamicHostVersion,
                isHostApp: true,
                isExternal: false,
                installedDate: Date(),
                expirationDate: hostRealExpiration ?? Date().addingTimeInterval(7 * 86400)
            )
        hostApp.isHostApp = true
        hostApp.isExternal = false
        hostApp.bundleID = hostBundleID
        hostApp.appName = "Gnoix"
        hostApp.version = dynamicHostVersion
        if let hostRealExpiration {
            hostApp.expirationDate = hostRealExpiration
        }
        // 自愈宿主归属 Team / 账号，防止多账号切换或旧版本误续签导致归属串号
        if signingRoute(for: hostApp) == .appleID,
           let authTeam = authoritativeTeamID(for: hostApp) {
            if hostApp.teamID?.caseInsensitiveCompare(authTeam) != .orderedSame {
                hostApp.teamID = authTeam
            }
            let currentHostEmail = hostApp.signedAppleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let emailMismatchesTeam: Bool = {
                guard !currentHostEmail.isEmpty else { return true }
                guard let rec = AppleAccountStore.shared.record(forEmail: currentHostEmail),
                      let recTeam = rec.lastTeamID?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !recTeam.isEmpty else { return false }
                return recTeam.caseInsensitiveCompare(authTeam) != .orderedSame
            }()
            if emailMismatchesTeam,
               let matchedEmail = AppleAccountStore.shared.record(forTeamID: authTeam)?.email {
                hostApp.signedAppleID = matchedEmail
            }
        }
        cleaned.append(hostApp)
        seenIDs.insert(hostBundleID.lowercased())
        
        // 2. 遍历其余应用：只保留通过本软件安装的应用，彻底排除外部及历史设备扫描接管的幽灵条目
        for app in self.sideloadedApps {
            if app.isHostApp || app.bundleID.caseInsensitiveCompare(hostBundleID) == .orderedSame { continue }
            if app.isExternal { continue }
            if app.localIPAPath == nil && app.signedCertSHA1 == nil && app.iconBase64 == nil && app.signedAppleID == nil && app.teamID == nil { continue }
            
            var bID = app.bundleID
            let parts = bID.components(separatedBy: ".")
            if parts.count >= 4 && parts[parts.count - 1].lowercased() == parts[parts.count - 2].lowercased() {
                bID = parts.dropLast().joined(separator: ".")
            }
            if seenIDs.contains(bID.lowercased()) { continue }
            seenIDs.insert(bID.lowercased())
            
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
            // 自愈 Apple ID 应用的归属 Team 与账号（自动修复历史跨账号误续签写入的错误归属）
            if signingRoute(for: fixedApp) == .appleID,
               let authTeam = authoritativeTeamID(for: fixedApp) {
                if fixedApp.teamID?.caseInsensitiveCompare(authTeam) != .orderedSame {
                    fixedApp.teamID = authTeam
                }
                let currentEmail = fixedApp.signedAppleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let emailMismatchesTeam: Bool = {
                    guard !currentEmail.isEmpty else { return true }
                    guard let rec = AppleAccountStore.shared.record(forEmail: currentEmail),
                          let recTeam = rec.lastTeamID?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !recTeam.isEmpty else { return false }
                    return recTeam.caseInsensitiveCompare(authTeam) != .orderedSame
                }()
                if emailMismatchesTeam,
                   let matchedEmail = AppleAccountStore.shared.record(forTeamID: authTeam)?.email {
                    fixedApp.signedAppleID = matchedEmail
                }
            }
            
            // 同步独立证书 (Ad Hoc / 企业一年证书) 真实到期时间（仅影响 P12 通道应用，不能覆盖 Apple ID 7 天签名应用）
            if hasCustomCertificate,
               signingRoute(for: fixedApp) == .customCertificate,
               let realCertExp = SigningEngine.shared.getCustomCertificateInfo()?.expirationDate {
                fixedApp.expirationDate = realCertExp
            }
            
            // 保留全部已安装的 Apple ID 通道应用，不再硬编码截断为 3 个（兼容付费账号与 3 App Bypass）
            cleaned.append(fixedApp)
        }
        
        self.sideloadedApps = cleaned
        saveSideloadedApps()
    }
    
    private struct CachedAccountAppIDQuota: Codable {
        let registeredAppIDs: [RegisteredAppID]
        let availableQuantity: Int?
        let maxQuantity: Int
        let updatedAt: Date
    }

    private func loadAllCachedAppIDQuotas() -> [String: CachedAccountAppIDQuota] {
        guard let data = UserDefaults.standard.data(forKey: registeredAppIDsByAccountKey),
              let decoded = try? JSONDecoder().decode([String: CachedAccountAppIDQuota].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveAllCachedAppIDQuotas(_ dict: [String: CachedAccountAppIDQuota]) {
        if let data = try? JSONEncoder().encode(dict) {
            UserDefaults.standard.set(data, forKey: registeredAppIDsByAccountKey)
        }
    }

    private func loadCachedAppIDQuota(forEmail email: String) -> CachedAccountAppIDQuota? {
        let key = ledgerAccountKey(for: email)
        guard key != "_default" else { return nil }
        return loadAllCachedAppIDQuotas()[key]
    }

    internal func saveCachedAppIDQuota(
        forEmail email: String,
        registeredAppIDs items: [RegisteredAppID],
        availableQuantity: Int?,
        maxQuantity: Int
    ) {
        let key = ledgerAccountKey(for: email)
        guard key != "_default" else { return }
        var dict = loadAllCachedAppIDQuotas()
        dict[key] = CachedAccountAppIDQuota(
            registeredAppIDs: items,
            availableQuantity: availableQuantity,
            maxQuantity: maxQuantity > 0 ? maxQuantity : 10,
            updatedAt: Date()
        )
        saveAllCachedAppIDQuotas(dict)
    }

    internal func removeCachedAppIDQuota(forEmail email: String) {
        let key = ledgerAccountKey(for: email)
        guard key != "_default" else { return }
        var dict = loadAllCachedAppIDQuotas()
        if dict.removeValue(forKey: key) != nil {
            saveAllCachedAppIDQuotas(dict)
        }
    }

    /// 立即将内存中的 App ID 列表与周配额切换至指定账号自己的本地缓存，防止闪烁 0/10 或残留上一账号数据
    @MainActor
    internal func hydrateAppIDQuotaFromLocalCache(forEmail email: String) {
        let key = ledgerAccountKey(for: email)
        if let bucket = loadCachedAppIDQuota(forEmail: email) {
            registeredAppIDs = bucket.registeredAppIDs
            appIDAvailableQuantity = bucket.availableQuantity
            appIDMaxQuantity = bucket.maxQuantity > 0 ? bucket.maxQuantity : 10
        } else {
            registeredAppIDs = []
            appIDAvailableQuantity = nil
            let storedMax = AppleAccountStore.shared.record(forEmail: email)?.appIDMaxQuantity ?? 10
            appIDMaxQuantity = storedMax > 0 ? storedMax : 10
        }
        registeredAppIDsOwnerEmail = key
        coolingHistoryAppIDs = loadActiveCoolingHistoryAppIDs(for: email)
    }

    /// 仅当内存配额归属与目标邮箱严格一致且有有效数据时，才允许写入账号仓库快照，杜绝跨账号串号
    internal func verifiedUsedQuotaForSnapshot(email: String) -> Int? {
        let key = ledgerAccountKey(for: email)
        guard key != "_default",
              registeredAppIDsOwnerEmail == key,
              (!registeredAppIDs.isEmpty || appIDAvailableQuantity != nil) else {
            return nil
        }
        return effectiveUsedAppIDQuota
    }

    /// 当非临时切号态检测到 Keychain 活跃邮箱与 config.appleID 不一致（例如临时切号续签途中被系统强杀）时，自动以 config.appleID 重新对齐
    @MainActor
    public func reconcileActiveKeychainWithConfigIfNeeded(reason: String) {
        guard pinnedDisplayAppleID == nil, !isProcessing else { return }
        let target = config.appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let kcEmail = (SecureStore.value(for: "gnoix_apple_id") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kcEmail.isEmpty, kcEmail.caseInsensitiveCompare(target) != .orderedSame else { return }
        guard AppleAccountStore.shared.record(forEmail: target) != nil else {
            NSLog("[AutoSignManager] ⚠️ 检测到 Keychain(%@) 与 config.appleID(%@) 漂移(%@)，但多账号 Vault 中缺少目标记录，跳过自动切换",
                  kcEmail, target, reason)
            return
        }
        _ = AppleAccountStore.shared.activateAccount(email: target)
        NSLog("[AutoSignManager] 🛠️ 已修复 Keychain 账号漂移(%@): %@ -> %@", reason, kcEmail, target)
    }

    public func saveRegisteredAppIDs() {
        let activeKey = ledgerAccountKey(for: config.appleID)
        if let owner = registeredAppIDsOwnerEmail, owner != activeKey {
            NSLog("[AutoSignManager] 🛡️ 内存 App ID 归属 (%@) 与当前活跃账号 (%@) 不一致，跳过覆盖磁盘缓存", owner, activeKey)
            return
        }
        registeredAppIDsOwnerEmail = activeKey
        saveCachedAppIDQuota(
            forEmail: config.appleID,
            registeredAppIDs: registeredAppIDs,
            availableQuantity: appIDAvailableQuantity,
            maxQuantity: appIDMaxQuantity
        )
        if let data = try? JSONEncoder().encode(registeredAppIDs) {
            UserDefaults.standard.set(data, forKey: registeredAppIDsKey)
        }
        if let avail = appIDAvailableQuantity {
            UserDefaults.standard.set(avail, forKey: "gnoix_appid_avail_qty_v1")
        } else {
            UserDefaults.standard.removeObject(forKey: "gnoix_appid_avail_qty_v1")
        }
        UserDefaults.standard.set(appIDMaxQuantity, forKey: "gnoix_appid_max_qty_v1")
        UserDefaults.standard.set(activeKey, forKey: registeredAppIDsOwnerKey)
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
        let activeKey = ledgerAccountKey(for: config.appleID)
        var ledgers = loadAllAppIDLedgers()
        var accountLedger = ledgers[key] ?? []
        let existedBefore = accountLedger.contains(where: { $0.identifier == item.identifier })
        accountLedger.removeAll { $0.identifier == item.identifier }
        accountLedger.append(item)
        accountLedger.removeAll { $0.isRemovedFromApple && ($0.expirationDate ?? .distantPast) <= now }
        ledgers[key] = accountLedger
        saveAllAppIDLedgers(ledgers)

        // 仅当目标账号就是当前活跃账号时才刷新内存配额与磁盘缓存，防止跨账号临时签包污染展示
        guard key == activeKey else { return }
        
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
    
    /// 将最新存活 App ID 与本地 7 天历史账本对账：存活条目更新，从苹果消失但仍在 7 天冷却期内的条目转入冷却账本；
    /// 若苹果明确返回 availableQuantity，则按服务端真实占用自愈裁剪多余的串号幽灵/已提前释放冷却条目。
    private func reconcileAppIDHistoryLedger(
        with liveItems: [RegisteredAppID],
        appleID: String? = nil,
        availableQuantity: Int? = nil,
        maxQuantity: Int? = nil
    ) -> [RegisteredAppID] {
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
        
        var coolingCandidates: [RegisteredAppID] = []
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
            coolingCandidates.append(old)
        }

        if let avail = availableQuantity {
            let effMax = (maxQuantity ?? 0) > 0 ? maxQuantity! : 10
            let serverUsed = max(0, min(effMax, effMax - max(0, avail)))
            let maxAllowedCooling = max(0, serverUsed - liveItems.count)
            if coolingCandidates.count > maxAllowedCooling {
                // 超出服务端真实占用时，仅保留到期时间最晚（最新创建）的记录，清理串号污染或已提前释放的旧账本
                coolingCandidates = Array(
                    coolingCandidates
                        .sorted { ($0.expirationDate ?? .distantPast) > ($1.expirationDate ?? .distantPast) }
                        .prefix(maxAllowedCooling)
                )
            }
        }

        let sortedCooling = coolingCandidates
            .sorted { ($0.expirationDate ?? Date.distantFuture) < ($1.expirationDate ?? Date.distantFuture) }
        nextLedger.append(contentsOf: sortedCooling)
        
        ledgers[key] = nextLedger
        saveAllAppIDLedgers(ledgers)
        
        return sortedCooling
    }
    
    private func applyFetchedAppIDsResult(
        _ quotaResult: AppleAuthService.RegisteredAppIDsQuotaResult,
        channelLabel: String,
        forAppleID requestedAppleID: String
    ) async -> String {
        let trimmedRequested = requestedAppleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let enriched = await enrichRegisteredAppIDs(quotaResult.appIDs)
        let cooling = reconcileAppIDHistoryLedger(
            with: enriched,
            appleID: trimmedRequested.isEmpty ? nil : trimmedRequested,
            availableQuantity: quotaResult.availableQuantity,
            maxQuantity: quotaResult.maxQuantity
        )

        let resolvedMax: Int = {
            if let maxQ = quotaResult.maxQuantity, maxQ > 0 {
                return maxQ
            }
            if quotaResult.availableQuantity == nil && enriched.count > 10 {
                return max(100, enriched.count)
            }
            let existingMax = trimmedRequested.isEmpty ? appIDMaxQuantity : (AppleAccountStore.shared.record(forEmail: trimmedRequested)?.appIDMaxQuantity ?? appIDMaxQuantity)
            return existingMax > 0 ? existingMax : 10
        }()

        let resolvedRemaining: Int = {
            if let avail = quotaResult.availableQuantity {
                return min(resolvedMax, max(0, avail))
            }
            return max(0, resolvedMax - (enriched.count + cooling.count))
        }()

        let resolvedUsed: Int = {
            if quotaResult.availableQuantity != nil {
                return min(resolvedMax, max(0, resolvedMax - resolvedRemaining))
            }
            return min(resolvedMax, max(0, enriched.count + cooling.count))
        }()

        await MainActor.run {
            let currentActive = self.config.appleID.trimmingCharacters(in: .whitespacesAndNewlines)
            let authoritativeEmail = quotaResult.appleID.trimmingCharacters(in: .whitespacesAndNewlines)
            let snapshotTarget = !authoritativeEmail.isEmpty
                ? authoritativeEmail
                : (trimmedRequested.isEmpty ? currentActive : trimmedRequested)
            let matchesActive = snapshotTarget.isEmpty || currentActive.caseInsensitiveCompare(snapshotTarget) == .orderedSame

            if !snapshotTarget.isEmpty {
                let teamID: String? = {
                    if let t = quotaResult.teamID?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                        return t
                    }
                    return matchesActive
                        ? (self.rememberedTeamIDForCurrentAccount ?? self.certInfo.teamID)
                        : AppleAccountStore.shared.record(forEmail: snapshotTarget)?.lastTeamID
                }()
                let teamName: String? = (matchesActive && self.certInfo.teamID == teamID) ? self.certInfo.teamName : nil
                AppleAccountStore.shared.updateQuotaSnapshot(
                    forEmail: snapshotTarget,
                    used: resolvedUsed,
                    max: resolvedMax,
                    teamID: teamID,
                    teamName: teamName
                )
                self.saveCachedAppIDQuota(
                    forEmail: snapshotTarget,
                    registeredAppIDs: enriched,
                    availableQuantity: quotaResult.availableQuantity,
                    maxQuantity: resolvedMax
                )
                self.savedAppleAccounts = AppleAccountStore.shared.allSummaries()
            }

            if let pinnedSnap = self.pinnedDisplaySnapshot,
               !snapshotTarget.isEmpty,
               pinnedSnap.originalAppleID.caseInsensitiveCompare(snapshotTarget) == .orderedSame {
                self.pinnedDisplaySnapshot = ScopedAppleAccountSnapshot(
                    originalAppleID: pinnedSnap.originalAppleID,
                    originalPassword: pinnedSnap.originalPassword,
                    originalIsLoggedIn: pinnedSnap.originalIsLoggedIn,
                    originalRegisteredAppIDs: enriched,
                    originalCoolingHistory: cooling,
                    originalAvailableQty: quotaResult.availableQuantity,
                    originalMaxQty: resolvedMax,
                    didPinDisplay: pinnedSnap.didPinDisplay
                )
            }

            if matchesActive {
                self.registeredAppIDs = enriched
                self.coolingHistoryAppIDs = cooling
                self.appIDAvailableQuantity = quotaResult.availableQuantity
                self.appIDMaxQuantity = resolvedMax
                self.registeredAppIDsOwnerEmail = self.ledgerAccountKey(for: snapshotTarget.isEmpty ? currentActive : snapshotTarget)
                self.saveRegisteredAppIDs()
            } else {
                NSLog("[AutoSignManager] 🛡️ 配额结果归属 (%@) 与当前活跃账号 (%@) 不一致，仅写入原账号快照并跳过覆盖内存列表",
                      snapshotTarget, currentActive)
            }
        }
        let availDesc = quotaResult.availableQuantity.map(String.init) ?? "推算(\(resolvedRemaining))"
        let msg = "[\(channelLabel)] 同步 \(enriched.count) 个现存 App ID，冷却账本 \(cooling.count) 个（已用 \(resolvedUsed)/\(resolvedMax)，可新建: \(availDesc)）"
        NSLog("[AutoSignManager] %@", msg)
        return msg
    }
    
    /// 从苹果官方开发者平台拉取实时已注册 App ID 列表与剩余周期 (双通道支持：AppleAuthService + SideSignerService)
    public func fetchAccountAppIDs(force: Bool = false) async -> (success: Bool, message: String) {
        if pinnedDisplayAppleID != nil {
            await MainActor.run {
                self.hasPendingRefetchRequest = true
                self.pendingRefetchAppIDsForce = self.pendingRefetchAppIDsForce || force
            }
            return (false, "正在执行临时切号操作，完成后自动刷新配额")
        }
        await MainActor.run {
            self.reconcileActiveKeychainWithConfigIfNeeded(reason: "fetchAccountAppIDs")
        }
        if isFetchingAppIDs {
            await MainActor.run {
                self.hasPendingRefetchRequest = true
                self.pendingRefetchAppIDsForce = self.pendingRefetchAppIDsForce || force
            }
            return (false, "正在查询苹果官方配额中...")
        }
        let requestedAppleID = config.appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let acctKey = requestedAppleID.lowercased()
        if !force, !acctKey.isEmpty,
           let lastFail = lastAppIDsFetchFailureByAccount[acctKey],
           Date().timeIntervalSince(lastFail) < 30 {
            return (false, "账号凭据校验冷却中，请稍后或重新登录")
        }
        
        await MainActor.run { self.isFetchingAppIDs = true }
        defer {
            Task { @MainActor in
                self.isFetchingAppIDs = false
                guard self.pinnedDisplayAppleID == nil && !self.isProcessing else { return }
                let activeAfter = self.config.appleID.trimmingCharacters(in: .whitespacesAndNewlines)
                let switchedMidFlight = !activeAfter.isEmpty && !requestedAppleID.isEmpty && activeAfter.caseInsensitiveCompare(requestedAppleID) != .orderedSame
                let shouldRefetch = self.hasPendingRefetchRequest || switchedMidFlight
                let refetchForce = self.pendingRefetchAppIDsForce
                self.hasPendingRefetchRequest = false
                self.pendingRefetchAppIDsForce = false
                if shouldRefetch && !activeAfter.isEmpty {
                    _ = await self.fetchAccountAppIDs(force: refetchForce)
                }
            }
        }
        
        // 智能通道选择：若拥有有效开发者 Token，优先走秒级的 AppleAuthService
        let hasStoredToken = AppleAuthService.shared.getStoredSessionToken() != nil
        if hasStoredToken {
            do {
                let quotaResult = try await AppleAuthService.shared.fetchRegisteredAppIDsWithQuota(
                    anisetteServerURL: config.anisetteServerURL,
                    expectedAppleID: requestedAppleID.isEmpty ? nil : requestedAppleID
                )
                let msg = await applyFetchedAppIDsResult(quotaResult, channelLabel: "官方通道", forAppleID: requestedAppleID)
                if !acctKey.isEmpty {
                    lastAppIDsFetchFailureByAccount.removeValue(forKey: acctKey)
                }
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
                let targetAppleID = requestedAppleID.isEmpty ? (SigningBackendRegistry.shared.current.getSavedAppleID() ?? "") : requestedAppleID
                if !targetAppleID.isEmpty && SigningBackendRegistry.shared.current.hasSavedSession(appleID: targetAppleID) {
                    do {
                        NSLog("[AutoSignManager] 正在通过备用通道 (SideSigner Rust + 元数据补齐) 查询实时 App ID...")
                        let quotaResult = try await SigningBackendRegistry.shared.current.fetchRegisteredAppIDsWithQuota(appleID: targetAppleID, anisetteURL: config.anisetteServerURL)
                        let msg = await applyFetchedAppIDsResult(quotaResult, channelLabel: "SideSigner 通道", forAppleID: targetAppleID)
                        let targetKey = targetAppleID.lowercased()
                        if !targetKey.isEmpty {
                            lastAppIDsFetchFailureByAccount.removeValue(forKey: targetKey)
                        }
                        return (true, msg)
                    } catch {
                        NSLog("[AutoSignManager] SideSigner 通道拉取 App ID 异常: %@", error.localizedDescription)
                    }
                }
            }
        }
        if !acctKey.isEmpty {
            lastAppIDsFetchFailureByAccount[acctKey] = Date()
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
        
        // 2. 修复 #29：配额列表刷新时不再后台自动调用 SideRemoteInstallerService.fetchInstalledProfiles。
        // 该路径与设备隧道 FFI / Bonjour 探测并发时可能触发崩溃；App ID 到期时间继续使用服务端数据与本地缓存推导。
        var profileExpMap: [String: (expDate: Date, createDate: Date)] = [:]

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
        let appleIDCount = self.activeAppleIDRoutedAppCount
        let countMsg: String
        if self.hasCustomCertificate && appleIDCount == 0 {
            countMsg = "\(count) 个"
        } else if !self.isThreeAppLimitBypassed && appleIDCount <= 3 {
            countMsg = "\(count) 个（Apple ID 7天通道 \(appleIDCount)/3）"
        } else {
            countMsg = "\(count) 个（Apple ID 7天通道 \(appleIDCount) 个）"
        }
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
        var configToPersist = config
        if let pinned = pinnedDisplayAppleID?.trimmingCharacters(in: .whitespacesAndNewlines), !pinned.isEmpty {
            // 临时切号执行期间，落盘 config 必须锁定为页面原选中账号，绝不覆盖持久化配置
            configToPersist.appleID = pinned
        }
        if let data = try? JSONEncoder().encode(configToPersist) {
            UserDefaults.standard.set(data, forKey: configKey)
        }
    }
    
    /// 保存配对凭证；返回是否已持久化到 Keychain。
    /// Keychain 持久化失败时仍保留本会话内存态（避免“配对成功但界面仍显示未导入”），
    /// 记录 pairingPersistenceError 并在回到前台时自动重试落盘。
    @discardableResult
    public func savePairingFile(_ file: PairingFile) -> Bool {
        // 任何主动变更都推进代次，使启动期在途异步恢复结果失效
        pairingStateGeneration &+= 1
        guard file.hasValidCredentials else {
            let detail = "配对凭证缺少有效密钥材料（RemotePairing 公钥/私钥或 Lockdown 证书字段不完整）"
            pairingPersistenceError = detail
            NSLog("[AutoSignManager] ⛔ 拒绝保存无效配对凭证: %@", detail)
            return false
        }
        // 同一设备的新旧配对文件若分别只含 RemotePairing / Lockdown，则合并为双协议文件；
        // 但已明确失效的旧半边凭证绝不再合并复活。
        var mergeBase: PairingFile? = pairingCredentialRejected ? nil : self.pairingFile
        if lockdownCredentialRejected {
            mergeBase = mergeBase?.strippingLockdownCredentials()
        }
        if remoteCredentialRejected {
            mergeBase = mergeBase?.strippingRemotePairingCredentials()
        }
        let mergedFile = file.mergingComplementaryCredentials(from: mergeBase)
        let nextLockdownRejected = file.hasLockdownCredentials ? false : (mergedFile.hasLockdownCredentials ? lockdownCredentialRejected : false)
        let nextRemoteRejected = file.hasRemotePairingCredentials ? false : (mergedFile.hasRemotePairingCredentials ? remoteCredentialRejected : false)
        SideRemoteInstallerService.shared.resetRejectedCredentialCache()
        // 第 2 批 hotd0g 防御：完整凭证明文不再写 UD，UD 只保留非秘密索引；Keychain 唯一恢复轨
        let backupOK = PairingCloudBackupManager.shared.backupPairingFile(mergedFile)
        let indexData = try? JSONEncoder().encode(PairingFileIndex(pairing: mergedFile))
        guard backupOK, let indexData else {
            let detail = PairingCloudBackupManager.shared.lastError ?? SecureStore.lastErrorDescription ?? "Keychain 写入失败"
            self.pairingFile = mergedFile
            self.pairingCredentialRejected = false
            self.lockdownCredentialRejected = nextLockdownRejected
            self.remoteCredentialRejected = nextRemoteRejected
            UserDefaults.standard.removeObject(forKey: pairingRejectedKey)
            if nextLockdownRejected {
                UserDefaults.standard.set(true, forKey: lockdownRejectedKey)
            } else {
                UserDefaults.standard.removeObject(forKey: lockdownRejectedKey)
            }
            if nextRemoteRejected {
                UserDefaults.standard.set(true, forKey: remoteRejectedKey)
            } else {
                UserDefaults.standard.removeObject(forKey: remoteRejectedKey)
            }
            self.pairingPersistenceError = detail
            NSLog("[AutoSignManager] ⚠️ 配对凭证持久化失败，仅保留本会话内存态并将在前台自动重试: %@", detail)
            self.notifyLoopbackPairingChanged()
            return false
        }
        self.pairingFile = mergedFile
        self.pairingCredentialRejected = false
        self.lockdownCredentialRejected = nextLockdownRejected
        self.remoteCredentialRejected = nextRemoteRejected
        self.pairingPersistenceError = nil
        UserDefaults.standard.removeObject(forKey: pairingRejectedKey)
        if nextLockdownRejected {
            UserDefaults.standard.set(true, forKey: lockdownRejectedKey)
        } else {
            UserDefaults.standard.removeObject(forKey: lockdownRejectedKey)
        }
        if nextRemoteRejected {
            UserDefaults.standard.set(true, forKey: remoteRejectedKey)
        } else {
            UserDefaults.standard.removeObject(forKey: remoteRejectedKey)
        }
        UserDefaults.standard.set(Date(), forKey: pairingLastValidatedKey)
        UserDefaults.standard.removeObject(forKey: pairingLastKeepaliveAttemptKey)
        lastPairingKeepaliveAttempt = nil
        UserDefaults.standard.set(indexData, forKey: pairingKey)
        UserDefaults.standard.removeObject(forKey: legacyPairingKey)
        UserDefaults.standard.removeObject(forKey: "wftv_pairing_file")
        self.notifyLoopbackPairingChanged()
        return true
    }

    /// 配对文件类型（Lockdown / RemotePairing / 双协议）变化后，立即重算盾牌与安装通道状态。
    private func notifyLoopbackPairingChanged() {
        DispatchQueue.main.async {
            LoopbackVPNManager.shared.refreshStatus(forceProbe: true)
        }
    }

    /// 回到前台时重试尚未落盘的会话配对凭证。
    public func retryPersistPairingFileIfNeeded() {
        guard pairingPersistenceError != nil,
              let file = pairingFile,
              file.hasValidCredentials else { return }
        guard PairingCloudBackupManager.shared.backupPairingFile(file),
              let indexData = try? JSONEncoder().encode(PairingFileIndex(pairing: file)) else {
            let detail = PairingCloudBackupManager.shared.lastError ?? SecureStore.lastErrorDescription ?? "Keychain 写入失败"
            pairingPersistenceError = detail
            NSLog("[AutoSignManager] ⚠️ 配对凭证重试持久化仍失败: %@", detail)
            return
        }
        pairingPersistenceError = nil
        UserDefaults.standard.set(indexData, forKey: pairingKey)
        UserDefaults.standard.removeObject(forKey: legacyPairingKey)
        UserDefaults.standard.removeObject(forKey: "wftv_pairing_file")
        NSLog("[AutoSignManager] ✅ 配对凭证已补写入 Keychain（UDID: %@）", file.udid)
    }

    /// 设备以 InvalidHostID 明确拒绝当前凭证时调用。与普通网络超时不同，
    /// 这种情况只能由设备重新建立信任（重新生成并导入配对文件）恢复。
    public func markPairingCredentialRejected() {
        pairingCredentialRejected = true
        lockdownCredentialRejected = true
        remoteCredentialRejected = true
        UserDefaults.standard.set(true, forKey: pairingRejectedKey)
        UserDefaults.standard.set(true, forKey: lockdownRejectedKey)
        UserDefaults.standard.set(true, forKey: remoteRejectedKey)
        NSLog("[AutoSignManager] ⛔ 设备已拒绝当前配对凭证 (InvalidHostID)，标记为已失效并停止自动重试")
        notifyLoopbackPairingChanged()
    }

    /// 持久化剥离半边后的配对凭证（仅内部用于清除已失效的半边凭证）。
    private func persistStrippedPairingFile(_ stripped: PairingFile) {
        pairingStateGeneration &+= 1
        self.pairingFile = stripped
        self.pairingCredentialRejected = false
        UserDefaults.standard.removeObject(forKey: pairingRejectedKey)
        if PairingCloudBackupManager.shared.backupPairingFile(stripped),
           let indexData = try? JSONEncoder().encode(PairingFileIndex(pairing: stripped)) {
            self.pairingPersistenceError = nil
            UserDefaults.standard.set(indexData, forKey: pairingKey)
            UserDefaults.standard.removeObject(forKey: legacyPairingKey)
            UserDefaults.standard.removeObject(forKey: "wftv_pairing_file")
        }
        notifyLoopbackPairingChanged()
    }

    /// Lockdown 半边被设备明确拒绝 (InvalidHostID)：双协议文件自动剥离坏半边并保留 RemotePairing。
    public func markLockdownCredentialRejected() {
        lockdownCredentialRejected = true
        UserDefaults.standard.set(true, forKey: lockdownRejectedKey)
        if let current = pairingFile, let stripped = current.strippingLockdownCredentials() {
            NSLog("[AutoSignManager] ⚠️ 已剥离失效的 Lockdown 半边，保留 RemotePairing 凭证 (UDID: %@)", stripped.udid)
            persistStrippedPairingFile(stripped)
            return
        }
        markPairingCredentialRejected()
    }

    /// RemotePairing 半边被设备明确拒绝 (InvalidHostID)：双协议文件自动剥离坏半边并保留 Lockdown。
    public func markRemoteCredentialRejected() {
        remoteCredentialRejected = true
        UserDefaults.standard.set(true, forKey: remoteRejectedKey)
        if let current = pairingFile, let stripped = current.strippingRemotePairingCredentials() {
            NSLog("[AutoSignManager] ⚠️ 已剥离失效的 RemotePairing 半边，保留 Lockdown 凭证 (UDID: %@)", stripped.udid)
            persistStrippedPairingFile(stripped)
            return
        }
        markPairingCredentialRejected()
    }

    /// 记录一次成功认证 / 使用，供移除失效标记并刷新配对记录保活时间。
    public func notePairingAccepted(at date: Date = Date()) {
        pairingCredentialRejected = false
        lockdownCredentialRejected = false
        remoteCredentialRejected = false
        UserDefaults.standard.removeObject(forKey: pairingRejectedKey)
        UserDefaults.standard.removeObject(forKey: lockdownRejectedKey)
        UserDefaults.standard.removeObject(forKey: remoteRejectedKey)
        UserDefaults.standard.removeObject(forKey: pairingLastKeepaliveAttemptKey)
        lastPairingKeepaliveAttempt = nil
        UserDefaults.standard.set(date, forKey: pairingLastValidatedKey)
        SideRemoteInstallerService.shared.resetRejectedCredentialCache()
        notifyLoopbackPairingChanged()
    }

    /// 前台低频保活：仅对 Classic Lockdown 配对生效；纯 RemotePairing 凭证无需处理。
    /// 失败不会清除可用凭证，只有设备明确返回 InvalidHostID 才会标记失效。
    private func schedulePairingRefreshIfNeeded() {
        guard !isProcessing,
              !pairingCredentialRejected,
              let pairing = pairingFile,
              pairing.hasLockdownCredentials,
              !pairingKeepaliveInFlight else { return }

        let now = Date()
        let lastValidated = (UserDefaults.standard.object(forKey: pairingLastValidatedKey) as? Date) ?? pairing.importedDate
        guard now.timeIntervalSince(lastValidated) >= Self.pairingKeepaliveInterval else { return }
        let lastAttempt = lastPairingKeepaliveAttempt
            ?? (UserDefaults.standard.object(forKey: pairingLastKeepaliveAttemptKey) as? Date)
        if let lastAttempt,
           now.timeIntervalSince(lastAttempt) < Self.pairingKeepaliveRetryInterval {
            return
        }

        pairingKeepaliveInFlight = true
        lastPairingKeepaliveAttempt = now
        UserDefaults.standard.set(now, forKey: pairingLastKeepaliveAttemptKey)
        let generation = pairingStateGeneration
        let udid = pairing.udid
        Task { @MainActor [weak self] in
            let result = await LockdownInstallationClient.shared.validatePairingSession(pairingFile: pairing)
            guard let self else { return }
            self.pairingKeepaliveInFlight = false
            guard self.pairingStateGeneration == generation, self.pairingFile?.udid == udid else { return }
            switch result {
            case .valid:
                self.notePairingAccepted()
                NSLog("[AutoSignManager] ✅ 配对记录保活验证通过 (UDID: %@)", udid)
            case .invalidHostID:
                self.markLockdownCredentialRejected()
            case .unreachable(let reason):
                NSLog("[AutoSignManager] ℹ️ 配对保活暂不可达（不代表凭证失效）: %@", reason)
            case .failed(let reason):
                NSLog("[AutoSignManager] ⚠️ 配对保活验证未完成（保留现有凭证）: %@", reason)
            }
        }
    }

    // MARK: - SibootRescue（第 0 批 hotd0g 防御：默认停同步，仅显式导出）

    /// 启动/升级时删除存量 Documents/SibootRescue 明文救援包目录。
    nonisolated public static func cleanupLegacySibootRescueDirectory() {
        let fm = FileManager.default
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let rescueDir = docs.appendingPathComponent("SibootRescue", isDirectory: true)
            if fm.fileExists(atPath: rescueDir.path) {
                try? fm.removeItem(at: rescueDir)
                NSLog("[AutoSignManager] 🧹 已删除存量 Documents/SibootRescue 明文目录")
            }
        }
    }

    /// 清理旧版明文文件轨（SibootRescue、Documents/cert.p12、pass.txt、custom.mobileprovision、临时配对文件等）。
    nonisolated public static func performLegacyPlaintextCleanup() {
        cleanupLegacySibootRescueDirectory()
        let fm = FileManager.default
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            for name in ["cert.p12", "pass.txt", "custom.mobileprovision"] {
                let url = docs.appendingPathComponent(name)
                if fm.fileExists(atPath: url.path) {
                    try? fm.removeItem(at: url)
                    NSLog("[Hotd0g] 🧹 已删除旧版明文文件 Documents/%@", name)
                }
            }
        }
        PairingCloudBackupManager.shared.cleanupTemporaryPairingFiles()
        // 清理旧版 AppleAuth 沙盒明文票据 / 端内 anisette 沙盒备份轨
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let authDir = appSupport.appendingPathComponent("GnoixAuth", isDirectory: true)
            let legacyTicket = authDir.appendingPathComponent("grandslam_ticket.json")
            // 仅当 Vault 已提交后才删除旧票据，避免迁移前丢票（AppleAuthService.migrateLegacyIfNeeded 负责）
            if GnoixVault.shared.isCommitted && fm.fileExists(atPath: legacyTicket.path) {
                try? fm.removeItem(at: legacyTicket)
            }
            let onDeviceDir = authDir.appendingPathComponent("ondevice_anisette", isDirectory: true)
            if fm.fileExists(atPath: onDeviceDir.path) {
                try? fm.removeItem(at: onDeviceDir)
                NSLog("[Hotd0g] 🧹 已删除端内 anisette 沙盒备份轨 state.enc/state.key")
            }
        }
    }

    /// 显式导出免配对救援包（仅用户主动触发；不再随配对变更自动复制到 Documents）。
    public func exportSibootRescueBundle() async -> URL? {
        let currentPairingRaw = self.pairingFile?.rawData
        let currentAppleID = self.config.appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let currentAnisette = self.config.anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let srcStorage = SigningBackendRegistry.shared.current.storageDirectory
        return await Task.detached(priority: .userInitiated) { () -> URL? in
            let fm = FileManager.default
            let stageDir = fm.temporaryDirectory.appendingPathComponent("GnoixRescue-\(UUID().uuidString)", isDirectory: true)
            let rescueDir = stageDir.appendingPathComponent("SibootRescue", isDirectory: true)
            do {
                try fm.createDirectory(at: rescueDir, withIntermediateDirectories: true)
                // 1. RemotePairing 配对文件
                if let raw = currentPairingRaw, !raw.isEmpty {
                    try raw.write(to: rescueDir.appendingPathComponent("rp_pairing_file.plist"), options: .atomic)
                }
                // 2. isideload 开发者会话（不包含用户密码）
                let dstStorage = rescueDir.appendingPathComponent("isideload", isDirectory: true)
                try fm.createDirectory(at: dstStorage, withIntermediateDirectories: true)
                if let enumerator = fm.enumerator(at: srcStorage, includingPropertiesForKeys: [.isDirectoryKey]) {
                    for case let srcURL as URL in enumerator {
                        let rel = srcURL.path.replacingOccurrences(of: srcStorage.path, with: "")
                            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        guard !rel.isEmpty else { continue }
                        // 不导出密码/明文 anisette 历史轨
                        if rel.contains("anisette_state") || rel.contains("password") { continue }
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
                if !currentAppleID.isEmpty {
                    try? (currentAppleID + "\n").write(to: rescueDir.appendingPathComponent("apple-accounts"), atomically: true, encoding: .utf8)
                }
                if !currentAnisette.isEmpty && currentAnisette.hasPrefix("http") {
                    try? (currentAnisette + "\n").write(to: rescueDir.appendingPathComponent("anisette-server"), atomically: true, encoding: .utf8)
                }
                let fmt = DateFormatter()
                fmt.dateFormat = "yyyyMMdd-HHmmss"
                let zipURL = fm.temporaryDirectory.appendingPathComponent("GnoixRescue-\(fmt.string(from: Date())).zip")
                try? fm.removeItem(at: zipURL)
                try fm.zipItem(at: rescueDir, to: zipURL, shouldKeepParent: true)
                try? fm.removeItem(at: stageDir)
                NSLog("[AutoSignManager] 📦 已按用户显式请求导出救援包: %@", zipURL.lastPathComponent)
                return zipURL
            } catch {
                try? fm.removeItem(at: stageDir)
                NSLog("[AutoSignManager] ⚠️ 导出救援包失败: %@", error.localizedDescription)
                return nil
            }
        }.value
    }

    /// UI 显式导出救援包入口：生成 zip 后弹出系统分享面板。
    @MainActor
    public func presentRescueBundleExport() {
        Task { [weak self] in
            guard let url = await self?.exportSibootRescueBundle() else {
                self?.presentModernModalTopmost(.alert(title: "导出救援包失败", message: "无法生成救援包，请确认已配置配对凭证或开发者会话。", isSuccess: false))
                return
            }
            let topVC = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first(where: { $0.isKeyWindow })?
                .rootViewController
            var presenter = topVC
            while let presented = presenter?.presentedViewController { presenter = presented }
            guard let vc = presenter else {
                NSLog("[AutoSignManager] ⚠️ 无 UI 上下文，无法弹出救援包分享面板")
                return
            }
            let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            activity.popoverPresentationController?.sourceView = vc.view
            activity.popoverPresentationController?.sourceRect = CGRect(x: vc.view.bounds.midX, y: vc.view.bounds.midY, width: 1, height: 1)
            vc.present(activity, animated: true)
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
        pairingStateGeneration &+= 1
        self.pairingFile = nil
        self.pairingPersistenceError = nil
        self.pairingCredentialRejected = false
        self.lockdownCredentialRejected = false
        self.remoteCredentialRejected = false
        UserDefaults.standard.removeObject(forKey: pairingRejectedKey)
        UserDefaults.standard.removeObject(forKey: lockdownRejectedKey)
        UserDefaults.standard.removeObject(forKey: remoteRejectedKey)
        SideRemoteInstallerService.shared.resetRejectedCredentialCache()
        UserDefaults.standard.removeObject(forKey: pairingLastValidatedKey)
        UserDefaults.standard.removeObject(forKey: pairingLastKeepaliveAttemptKey)
        lastPairingKeepaliveAttempt = nil
        UserDefaults.standard.removeObject(forKey: pairingKey)
        UserDefaults.standard.removeObject(forKey: legacyPairingKey)
        UserDefaults.standard.removeObject(forKey: "wftv_pairing_file")
        // 第 0 批 hotd0g：补全清理 Keychain、PairingFiles/、tmp 残留与 SibootRescue
        PairingCloudBackupManager.shared.removeAllBackups()
        Self.cleanupLegacySibootRescueDirectory()
        notifyLoopbackPairingChanged()
        let fm = FileManager.default
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? fm.removeItem(at: appSupport.appendingPathComponent("PairingFiles", isDirectory: true))
            try? fm.removeItem(at: appSupport.appendingPathComponent("Pairing", isDirectory: true))
        }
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
            
            // 仅在宿主本身为分发签名且导入证书与宿主同源时同步更新沙盒证书；
            // ID 签名宿主下，独立 P12 与宿主/沙盒免 JIT 证书完全隔离，绝不覆盖沙盒证书或触发「需同步证书」提醒。
            if isAdHocDirectSignMode {
                let hostSHA1s = Set(GnoixContainerManager.getHostProvisioningProfileInfo().certSHA1s.map {
                    $0.uppercased().replacingOccurrences(of: ":", with: "")
                })
                let importedSHA1 = (info.fingerprint ?? "").uppercased().replacingOccurrences(of: ":", with: "")
                if !importedSHA1.isEmpty && (hostSHA1s.isEmpty || hostSHA1s.contains(importedSHA1)) {
                    let syncedCreds = SigningEngine.shared.getActiveCustomSigningCredentialsData()
                    GnoixContainerManager.shared.saveJITLessCertificate(
                        p12Data: syncedCreds?.p12Data ?? p12Data,
                        password: syncedCreds?.password ?? password.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                    GnoixContainerManager.shared.invalidateAllContainerSignatures()
                }
            }
            // 第 0/2 批 hotd0g：CustomCert 本体与描述文件统一进 Vault，不再写 Documents/custom.mobileprovision 明文
            if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                try? FileManager.default.removeItem(at: docs.appendingPathComponent("custom.mobileprovision"))
            }
            BuiltInLoopbackVPNManager.shared.refreshEligibility()
            
            let msg = isAdHocDirectSignMode
                ? "🎉 成功导入独立 P12 证书！(到期时间: \(info.formattedExpirationDate))"
                : "🎉 已导入独立 P12 证书（到期时间: \(info.formattedExpirationDate)）。仅用于桌面应用签名，不影响当前 Apple ID 宿主与沙盒证书。"
            NSLog("[AutoSignManager] %@", msg)
            return (true, msg)
        } catch {
            NSLog("[AutoSignManager] 导入本地证书失败: %@", error.localizedDescription)
            return (false, "导入本地证书失败: \(error.localizedDescription)")
        }
    }
    
    /// 移除本地独立证书并恢复默认状态。
    /// 第 0/2 批 hotd0g：补全清理——仅清理与当前 CustomCert SHA1 一致的证书副本（UD/Documents/.prev/Keychain 镜像），
    /// 绝不误删用户 Apple ID 开发者证书；同时清理 Documents/custom.mobileprovision 与 Vault 中的 CustomCert。
    public func removeCustomCertificate() {
        let customPass = SecureStore.value(for: "custom_p12_password") ?? ""
        var customSHA1: String? = nil
        if let creds = SigningEngine.shared.getActiveCustomSigningCredentialsData() {
            customSHA1 = GnoixContainerManager.getP12CertificateInfo(p12Data: creds.p12Data, password: creds.password).certSHA1?.lowercased()
        }
        let customTeam = SigningEngine.shared.getCustomCertificateInfo()?.teamID
        SigningEngine.shared.removeCustomCertificate()
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: docs.appendingPathComponent("custom.mobileprovision"))
        }
        // 若当前免 JIT 证书槽里正是这张 CustomCert，则按 SHA1 精确清理四层副本；否则保留 Apple ID 证书
        GnoixContainerManager.shared.removeCertificateCopiesMatchingCustomCertificate(
            sha1: customSHA1,
            teamID: customTeam,
            passwordUsed: customPass
        )
        refreshCertInfo()
        cleanAndDeduplicateApps()
        BuiltInLoopbackVPNManager.shared.refreshEligibility()
    }
    
}
