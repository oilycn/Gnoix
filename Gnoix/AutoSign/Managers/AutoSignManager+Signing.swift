import Foundation
import SwiftUI
import ZIPFoundation
import CryptoKit

@MainActor
extension AutoSignManager {
    /// 一键续签：为通过本软件安装的所有在管应用（宿主《Gnoix》+ 本软件已安装应用）全部执行 7 天续签
    /// 一键续签：为通过本软件安装的所有在管应用（宿主《Gnoix》+ 本软件已安装应用）全部执行 7 天续签
    public func runManualRenew() {
        guard !isProcessing else {
            certReuseRetrySuppressed = false
            alertMessage = "任务正在执行中，请稍候..."
            showingAlert = true
            return
        }
        if shouldPromptReLoginForGrandSlamTicket {
            certReuseRetrySuppressed = false
            showingMissingGrandSlamTicketPrompt = true
            return
        }
        isProcessing = true
        Task {
            defer { self.certReuseRetrySuppressed = false }
            let operationStart = Date()
            statusMessage = "正在开始已安装应用全部续签..."
            
            // 恰时 Team 选择：多 Team 且无记忆/无历史时先引导用户选定签名 Team，取消则终止本轮续签
            guard await self.ensureTeamSelectionForInteractiveUse() else {
                self.isProcessing = false
                self.progress = 0.0
                let cancelMsg = "已取消签名 Team 选择，未执行续签"
                self.statusMessage = cancelMsg
                self.alertMessage = cancelMsg
                self.showingAlert = true
                return
            }
            
            var renewErrors: [String] = []
            var renewedCount = 0
            
            // 1. 优先为本软件管理的所有活跃第三方应用依次执行续签（跳过已休眠 Inactive 应用）
            // （关键时序：宿主应用放在最后，防止覆盖安装宿主或系统触发刷新中断后续应用队列）
            let appsToRenew = sideloadedApps.filter { !$0.isHostApp && !$0.isInactive }
            for app in appsToRenew {
                self.statusMessage = "正在为《\(app.appName)》执行续签..."
                let subRes = await self.renewSingleAppInternal(app)
                if !subRes.success {
                    renewErrors.append("《\(app.appName)》: \(subRes.message)")
                } else {
                    renewedCount += 1
                }
            }
            
            // 2. 最终收尾：最后为宿主应用《Gnoix》执行续签与覆盖安装
            self.statusMessage = "正在为宿主应用《Gnoix》执行最终续签..."
            let hostRes = await performRenewInternal(force: true)
            if !hostRes.success {
                renewErrors.append("宿主应用《Gnoix》: \(hostRes.message)")
            } else {
                renewedCount += 1
            }
            
            self.isProcessing = false
            self.progress = 1.0

            // 云端预检拦截（证书专题第 2 步）：本轮有子操作被预检拦截时转入证书复用决策弹窗，
            // 不弹聚合失败提示；聚合明细保留在状态文案中，决策完成（导入/吊销）后自动重跑全部续签
            if !renewErrors.isEmpty, self.consumeCertReuseBlock(since: operationStart, context: .manualRenewAll) {
                self.statusMessage = "已续签 \(renewedCount) 个应用，部分应用未完成:\n" + renewErrors.joined(separator: "\n") + "\n⏸ 其中证书获取被云端预检拦截，请在弹窗中处理后自动重试。"
                return
            }
            
            if renewErrors.isEmpty {
                let msg = renewedCount > 1 ? "全部续签成功，共 \(renewedCount) 个应用已延长 7 天有效期。" : "《Gnoix》续签成功，有效期已延长 7 天。"
                self.statusMessage = msg
                // 全部续签成功静默完成，不弹窗打扰用户
                if self.config.sendNotificationOnComplete {
                    ShortcutsRouteHandler.shared.sendLocalNotification(
                        title: "应用续签成功",
                        body: msg
                    )
                }
            } else {
                let msg = "已续签 \(renewedCount) 个应用，部分应用未完成:\n" + renewErrors.joined(separator: "\n")
                self.statusMessage = msg
                self.alertMessage = msg
                self.showingAlert = true
                if self.config.sendNotificationOnComplete {
                    ShortcutsRouteHandler.shared.sendLocalNotification(
                        title: "应用续签提示",
                        body: msg
                    )
                }
            }
        }
    }
    
    /// 后台一键续签全部在管应用 (专供原生快捷指令 AppIntents / 自动化调用，静默刷新不跳转 App)
    public func renewAllManagedAppsInBackground(phase: RenewExecutionPhase = .full, isManual: Bool = false) async -> (success: Bool, message: String, renewedCount: Int) {
        if isProcessing {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if isProcessing {
                return (false, isManual ? "当前有任务正在执行，请稍候..." : "后台续签跳过：当前有前台任务正在进行中", 0)
            }
        }
        
        // 核心前置门禁：若未导入配对文件或未开 VPN，直接 0 秒退出，绝不造成假死或耗时超时
        if phase != .preFetchOnly && !SigningEngine.shared.hasCustomCertificate() {
            if pairingFile == nil || !pairingFile!.hasValidCredentials {
                return (false, isManual ? "未导入设备配对文件，请前往「容器 → 设置 → 设备配对凭证」导入。" : "后台续签未执行：未导入设备配对文件", 0)
            }
            if !LoopbackVPNManager.shared.is10_7_LoopbackActive {
                return (false, isManual ? "本地回环通道 (10.7.0.1) 未开启，请先开启 LocalDevVPN / WireGuard。" : "后台续签未执行：本地回环 VPN (10.7.0.1) 未开启", 0)
            }
        }
        
        // Team 前置检查（后台收紧）：后台无法弹窗选 Team，多 Team 且既无记忆又无历史时绝不静默用列表首个——
        // 整轮中止，形态与上方配对/VPN 门禁一致（直接返回失败结果，由 AutoRenewAppsIntent 把 message 展示给用户）。
        // 放行条件（任一成立）：已有记忆 / 自定义证书模式 / 列表拉取失败（不因检查本身制造新失败，交 resolver 兜底）/
        // 列表不足 2 个 / 槽中上次实际使用的 Team 仍在列表中（resolver 命中槽时还会把它追认为正式记忆）。
        // 位置说明：本函数入口没有统一的会话确保点（会话在单应用路径下游才确保），fetchAvailableTeams 直读已存 Token，
        // 故紧贴入口门禁之后、逐应用循环之前检查；injectOnly 等离线阶段拉取失败会走「拉取失败放行」，不会被误拦。
        if !SigningEngine.shared.hasCustomCertificate(), rememberedTeamIDForCurrentAccount == nil {
            let teamFetch: Result<[ALTTeam], Error> = await withCheckedContinuation { continuation in
                AppleAuthService.shared.fetchAvailableTeams { result in
                    continuation.resume(returning: result)
                }
            }
            switch teamFetch {
            case .failure(let error):
                NSLog("[AutoSignManager] ⚠️ 后台续签 Team 前置检查拉取 Team 列表失败 (%@)，不阻断本轮，交由 resolver 兜底", error.localizedDescription)
            case .success(let teams):
                if teams.count > 1 {
                    let slotTeamID = lastUsedTeamIDFromSlot
                    let slotHit = slotTeamID.map { slot in
                        teams.contains(where: { $0.identifier.trimmingCharacters(in: .whitespacesAndNewlines) == slot })
                    } ?? false
                    if !slotHit {
                        return (false, "账号下有多个开发者 Team 且尚未选定，本次自动续签已跳过。请打开 Gnoix，在「容器 → 设置 → 签名 Team」中选择后重试。", 0)
                    }
                }
            }
        }
        
        let phaseTitle: String
        switch phase {
        case .full: phaseTitle = "全部已安装应用续签"
        case .preFetchOnly: phaseTitle = "第一步·联网预下载描述文件"
        case .injectOnly: phaseTitle = "第二步·离线卡点注入描述文件"
        }
        
        await MainActor.run {
            self.isProcessing = true
            self.statusMessage = "快捷指令正在后台执行[\(phaseTitle)]..."
        }
        defer {
            Task { @MainActor in
                self.isProcessing = false
            }
        }
        
        var renewedCount = 0
        var renewErrors: [String] = []
        // 未进入续签窗口而跳过的应用说明（不计入失败，也不计入 renewedCount）
        var skippedNotes: [String] = []
        
        // 1. 优先依次为本软件管理的所有活跃第三方应用执行 7 天续签（跳过已休眠 Inactive 应用）
        let appsToRenew = await MainActor.run {
            self.sideloadedApps.filter { !$0.isHostApp && !$0.isInactive }
        }
        
        for app in appsToRenew {
            // 阈值门禁（仅完整续签阶段）：未进入续签窗口的第三方应用直接跳过，
            // 避免每次快捷指令自动化触发都对全部应用全量拉 profile + 注入（增加苹果接口频次与风控暴露）。
            // preFetchOnly / injectOnly 是分段自动化步骤，与 performRenewInternal 既有策略一致，不做门禁；
            // 已标记 needsReinstall 的应用需要覆盖安装，不受门禁阻拦；手动单应用续签走 renewSingleApp，不经过此处、永远执行。
            if phase == .full && config.renewThresholdDays > 0 && !app.needsReinstall && app.daysRemaining > config.renewThresholdDays {
                skippedNotes.append("《\(app.appName)》未到期跳过（剩余 \(app.daysRemaining) 天 > 阈值 \(config.renewThresholdDays) 天）")
                continue
            }
            await MainActor.run {
                self.statusMessage = "快捷指令正在后台为《\(app.appName)》执行[\(phaseTitle)]..."
            }
            let subRes = await renewSingleAppInternal(app, phase: phase)
            if subRes.success {
                renewedCount += 1
            } else {
                renewErrors.append("《\(app.appName)》: \(subRes.message)")
            }
        }
        
        // 2. 关键时序优化：宿主应用《Gnoix》放在队列最后执行！
        // 防止覆盖安装宿主触发系统热替换或进程终止时打断后续第三方应用续签
        await MainActor.run {
            self.statusMessage = "快捷指令正在后台为宿主应用《Gnoix》执行[\(phaseTitle)]..."
        }
        // 宿主不再写死 force：完整阶段复用 performRenewInternal 内部的阈值门禁（未到期直接跳过）；
        // 分段阶段（preFetchOnly / injectOnly）保持强制，与该函数既有的「分段不阻断」策略一致。
        // 手动入口 runManualRenew 的 force: true 是用户显式点击触发，不在此列、保持不变。
        let hostRes = await performRenewInternal(force: phase != .full, phase: phase)
        if hostRes.success {
            if hostRes.message.contains("跳过续签") {
                // 阈值门禁的跳过返回 success=true 但并未真正续签，不能计入 renewedCount
                skippedNotes.append("宿主应用《Gnoix》: \(hostRes.message)")
            } else {
                renewedCount += 1
            }
        } else {
            renewErrors.append("宿主应用《Gnoix》: \(hostRes.message)")
        }
        
        await MainActor.run {
            self.progress = 1.0
        }
        
        if renewErrors.isEmpty {
            let okMsg: String
            switch phase {
            case .full:
                if renewedCount == 0 && !skippedNotes.isEmpty {
                    // 全部应用都被阈值门禁跳过时，不能再宣称「已延长 7 天」
                    okMsg = isManual
                        ? "检查完成：所有在管应用均未进入续签窗口（阈值 \(config.renewThresholdDays) 天），本次无需续签。"
                        : "后台检查完成：所有在管应用均未进入续签窗口（阈值 \(config.renewThresholdDays) 天），本次无需续签。"
                } else if renewedCount > 1 {
                    okMsg = isManual
                        ? "全部续签成功，共 \(renewedCount) 个应用已延长 7 天有效期。"
                        : "后台全部续签成功，共 \(renewedCount) 个应用已延长 7 天有效期。"
                } else {
                    okMsg = isManual
                        ? "《Gnoix》续签成功，有效期已延长 7 天。"
                        : "后台续签成功，《Gnoix》有效期已延长 7 天。"
                }
            case .preFetchOnly:
                okMsg = isManual
                    ? "已预下载 \(renewedCount) 个应用的 7 天描述文件，请关闭蜂窝数据后执行第二步。"
                    : "快捷指令已预下载 \(renewedCount) 个应用的 7 天描述文件，请关闭蜂窝数据后继续执行第二步。"
            case .injectOnly:
                okMsg = isManual
                    ? "已将 7 天描述文件注入 \(renewedCount) 个应用。"
                    : "快捷指令已将 7 天描述文件注入 \(renewedCount) 个应用。"
            }
            // 有被门禁跳过的应用时，把跳过明细附在结果里（用户需能区分「已续」与「未到期跳过」）
            let finalOkMsg = skippedNotes.isEmpty ? okMsg : okMsg + "\n未到期跳过 \(skippedNotes.count) 个应用：\n" + skippedNotes.joined(separator: "\n")
            await MainActor.run { self.statusMessage = finalOkMsg }
            if config.sendNotificationOnComplete {
                ShortcutsRouteHandler.shared.sendLocalNotification(
                    title: phase == .preFetchOnly ? "预下载描述文件完成" : (phase == .injectOnly ? "趁隙注入完成" : "后台续签完成"),
                    body: finalOkMsg
                )
            }
            return (true, finalOkMsg, renewedCount)
        } else {
            let partialMsg = "[\(phaseTitle)] 已处理 \(renewedCount) 个应用，部分应用失败:\n" + renewErrors.joined(separator: "\n")
                + (skippedNotes.isEmpty ? "" : "\n未到期跳过 \(skippedNotes.count) 个应用：\n" + skippedNotes.joined(separator: "\n"))
            await MainActor.run { self.statusMessage = partialMsg }
            if config.sendNotificationOnComplete {
                ShortcutsRouteHandler.shared.sendLocalNotification(
                    title: "后台续签提示",
                    body: partialMsg
                )
            }
            return (false, partialMsg, renewedCount)
        }
    }
    

    // MARK: - 核心自签与续签流水线 (使用已保存的 Session Token 静默运行)

    /// misagent / Lockdown 注入都是同步阻塞网络操作，必须离开主线程执行，
    /// 否则会卡住“注入”进度并和主 RunLoop 重入导致闪退。
    private func injectProfileOffMain(
        _ profileData: Data,
        pairing: PairingFile,
        skipWaitForNetworkRestore: Bool
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            try await SideRemoteInstallerService.shared.installProvisioningProfile(
                profileData: profileData,
                pairing: pairing,
                skipWaitForNetworkRestore: skipWaitForNetworkRestore
            )
        }.value
    }

    private func injectProfileViaLockdownOffMain(
        _ profileData: Data,
        pairing: PairingFile
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            try await LockdownInstallationClient.shared.installProvisioningProfile(
                profileData: profileData,
                pairingFile: pairing
            )
        }.value
    }

    /// iOS 17.0 ~ 17.3 的 Minimuxer misagent 注入（旧版本已验证可用的通道）。
    /// Minimuxer 内部会处理 lockdownd heartbeat 与服务会话，避免直接裸调 62078 被系统断开。
    private func injectProfileViaMinimuxerOffMain(
        _ profileData: Data,
        pairing: PairingFile
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            try MinimuxerService.shared.installProvisioningProfile(profileData: profileData, pairing: pairing)
        }.value
    }
    
    public func performRenew(force: Bool = false) async -> (success: Bool, message: String) {
        guard !isProcessing else {
            return (false, "续签任务正在执行中...")
        }
        // 恰时 Team 选择：多 Team 且无记忆/无历史时先引导用户选定签名 Team，取消则不执行
        guard await ensureTeamSelectionForInteractiveUse() else {
            return (false, "已取消签名 Team 选择，未执行续签")
        }
        isProcessing = true
        let operationStart = Date()
        let res = await performRenewInternal(force: force)
        isProcessing = false
        // 云端预检拦截（证书专题第 2 步）：转入证书复用决策弹窗，不显示普通失败文案
        if !res.success, consumeCertReuseBlock(since: operationStart, context: .performRenew(force: force)) {
            return res
        }
        await MainActor.run {
            self.alertMessage = res.message
            self.showingAlert = true
        }
        return res
    }
    
    func performRenewInternal(force: Bool = false, phase: RenewExecutionPhase = .full) async -> (success: Bool, message: String) {
        // 1. 检查是否满足续签阈值 (仅在 full 模式且非强制时检查阈值；preFetchOnly / injectOnly 作为特定自动化执行，不阻断)
        if phase == .full {
            refreshCertInfo()
            if !force && config.renewThresholdDays > 0 && certInfo.expirationDate != nil && certInfo.daysRemaining > config.renewThresholdDays {
                let msg = "证书仍在有效期内 (剩余 \(certInfo.daysRemaining) 天 > 阈值 \(config.renewThresholdDays) 天)，跳过续签"
                self.statusMessage = msg
                return (true, msg)
            }
        }
        
        // 宿主应用自身通过 misagent 刷新描述文件
        let hostApp = sideloadedApps.first(where: { $0.isHostApp }) ?? SideloadedApp(
            bundleID: config.targetBundleID,
            appName: "Gnoix",
            version: (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0",
            isHostApp: true,
            installedDate: Date(),
            expirationDate: Date().addingTimeInterval(7 * 86400)
        )
        
        let res = await renewSingleAppInternal(hostApp, phase: phase)
        // 单个应用续签成功保持静默更新，不发送系统通知弹窗（避免续签全部应用时产生多个弹窗）
        return res
    }
    
    // MARK: - 续签与重签智能决策 (对齐 SideStore 机制)
    
    /// 当前**实际用于签名**的证书指纹（即容器/第三方 App 真正使用的那张证书）。
    /// checkRenewalAction 的判定源必须与“重签后回写”的指纹完全一致，
    /// 否则会出现：同步证书 → 显示需覆盖 → 重签安装 → 仍显示需覆盖 → 再装一次 的死循环。
    public var effectiveSigningCertSHA1: String {
        if let data = UserDefaults.standard.data(forKey: "LCCertificateData"), data.count > 500 {
            let pass = UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? "password"
            let (_, _, sha1) = GnoixContainerManager.getP12CertificateInfo(p12Data: data, password: pass)
            if let sha1, !sha1.isEmpty {
                return sha1.uppercased().replacingOccurrences(of: ":", with: "")
            }
        }
        return (certInfo.fingerprint ?? "").uppercased().replacingOccurrences(of: ":", with: "")
    }

    /// 判定目标应用是仅需通过 misagent 秒级注入描述文件，还是需要全量 ZSign 重签并覆盖安装
    public func checkRenewalAction(for app: SideloadedApp) -> AppRenewalAction {
        // 1. 如果显式标记了需要重新安装
        if app.needsReinstall {
            return .fullReinstall(reason: "应用已标记需覆盖安装")
        }
        
        // 2. 检查证书指纹一致性 (若有保存签名指纹且与当前证书不同)
        let currentSHA1 = effectiveSigningCertSHA1.replacingOccurrences(of: " ", with: "")

        // 2.1 宿主特判：判定依据必须是「当前安装包描述文件里到底有哪几张证书」，
        //     而不是历史上记录过的指纹。重签宿主后描述文件已经换成新证书，
        //     但旧的 signedCertSHA1 可能因为 bundle id 变更而没被回写，
        //     于是每次重开都显示"需覆盖"、点了又要重装一遍 —— 正是用户看到的死循环。
        if app.isHostApp {
            let (_, _, hostSHA1s) = GnoixContainerManager.getHostProvisioningProfileInfo()
            let hostSet = Set(hostSHA1s.map { $0.uppercased().replacingOccurrences(of: ":", with: "") })
            if !hostSet.isEmpty, !currentSHA1.isEmpty {
                if hostSet.contains(currentSHA1) {
                    return .profileOnly
                }
                return .fullReinstall(reason: "宿主当前签名证书与可用证书不同源，需重签合一")
            }
        }
        if let appSHA1 = app.signedCertSHA1?.uppercased().replacingOccurrences(of: ":", with: "").replacingOccurrences(of: " ", with: ""),
           !appSHA1.isEmpty, !currentSHA1.isEmpty {
            if appSHA1 != currentSHA1 {
                return .fullReinstall(reason: "证书变更，需重新覆盖安装")
            }
        }
        
        return .profileOnly
    }
    
    /// 手动或系统标记应用是否需要全量重签覆盖安装
    public func markAppNeedsReinstall(bundleID: String, needsReinstall: Bool = true) {
        if let idx = sideloadedApps.firstIndex(where: { $0.bundleID == bundleID }) {
            sideloadedApps[idx].needsReinstall = needsReinstall
            saveSideloadedApps()
        }
    }
    
    // MARK: - 单个应用独立续签 (SideStore 官方标准：仅更新 7 天描述文件，免重装/秒级生效)
    
    public func renewSingleApp(_ app: SideloadedApp) async -> (success: Bool, message: String) {
        guard !isProcessing else { return (false, "任务正在执行中，请稍候...") }
        if shouldPromptReLoginForGrandSlamTicket {
            await MainActor.run {
                self.showingMissingGrandSlamTicketPrompt = true
            }
            return (false, "请重新登录 Apple ID 以保存长效续签票据")
        }
        // 恰时 Team 选择：多 Team 且无记忆/无历史时先引导用户选定签名 Team，取消则不执行
        guard await ensureTeamSelectionForInteractiveUse() else {
            return (false, "已取消签名 Team 选择，未执行续签")
        }
        isProcessing = true
        let operationStart = Date()
        let res = await renewSingleAppInternal(app)
        isProcessing = false
        // 云端预检拦截（证书专题第 2 步）：转入证书复用决策弹窗，不显示普通失败文案
        if !res.success, consumeCertReuseBlock(since: operationStart, context: .renewSingleApp(app)) {
            return res
        }
        await MainActor.run {
            self.alertMessage = res.message
            self.showingAlert = true
        }
        return res
    }
    
    public func renewSingleAppInternal(_ app: SideloadedApp, phase: RenewExecutionPhase = .full) async -> (success: Bool, message: String) {
        // 核心前置门禁：非独立证书模式下，必须具备配对文件与活跃回环 VPN，绝不盲目发起超时连接造成卡死假象
        if phase != .preFetchOnly && !SigningEngine.shared.hasCustomCertificate() {
            if pairingFile == nil || !pairingFile!.hasValidCredentials {
                let err = "未导入设备配对文件，请前往「容器 → 设置 → 设备配对凭证」导入后再续签。"
                self.statusMessage = err
                self.progress = 0.0
                return (false, err)
            }
            if !LoopbackVPNManager.shared.is10_7_LoopbackActive {
                let err = "本地回环通道 (10.7.0.1) 未就绪。\n• 软路由用户：确认 10.7.0.1 反射规则生效；\n• 其他用户：开启 LocalDevVPN / WireGuard。"
                self.statusMessage = err
                self.progress = 0.0
                return (false, err)
            }
        }
        // 0. 宿主应用 (Gnoix) 本身续签：若已导入本地独立证书/描述文件，直接热更新
        if app.isHostApp && SigningEngine.shared.hasCustomCertificate() {
            if let provData = try? Data(contentsOf: SigningEngine.shared.customProvisionURL) {
                let parsedCert = SigningEngine.shared.parseMobileProvision(data: provData)
                _ = try? SigningEngine.shared.prepareSignedPackage(newProvisionData: provData)
                self.certInfo = parsedCert
                if let idx = sideloadedApps.firstIndex(where: { $0.isHostApp }) {
                    sideloadedApps[idx].expirationDate = parsedCert.expirationDate ?? Date().addingTimeInterval(7 * 86400)
                    saveSideloadedApps()
                }
                progress = 1.0
                let successMsg = "《\(app.appName)》独立证书已更新（有效期至 \(parsedCert.formattedExpirationDate)）。"
                statusMessage = successMsg
                NSLog("[AutoSignManager] %@", successMsg)
                return (true, successMsg)
            }
        }
        
        // 1. 第三方应用若存在已导入的独立描述文件，通过本地隧道直接注入
        if SigningEngine.shared.hasCustomCertificate(),
           let customData = try? Data(contentsOf: SigningEngine.shared.customProvisionURL) {
            if let pairing = pairingFile, pairing.hasValidCredentials {
                do {
                    NSLog("[AutoSignManager] 使用已导入的本地独立描述文件为《%@》注入刷新...", app.appName)
                    try await injectProfileOffMain(customData, pairing: pairing, skipWaitForNetworkRestore: false)
                    progress = 1.0
                    let successMsg = "《\(app.appName)》续签成功，已通过本地通道注入描述文件。"
                    statusMessage = successMsg
                    return (true, successMsg)
                } catch {
                    NSLog("[AutoSignManager] 本地独立描述文件注入异常: %@", error.localizedDescription)
                }
            } else {
                let err = "刷新第三方应用需要设备配对凭证，请前往「容器 → 设置 → 设备配对凭证」导入。"
                self.statusMessage = err
                return (false, err)
            }
        }
        
        // 2. 传统在线苹果开发者 API 续签链路 (向苹果官方申请新 7 天描述文件)
        if config.appleID.isEmpty, let savedID = SigningBackendRegistry.shared.current.getSavedAppleID(), !savedID.isEmpty {
            config.appleID = savedID
            saveConfig()
        }
        
        guard isUserLoggedIn else {
            let err = "续签未执行：尚未登录 Apple ID 或导入独立 P12 证书。\n\n请前往「容器 → 设置」完成配置后重试。"
            self.statusMessage = err
            self.progress = 0.0
            return (false, err)
        }
        
        guard !config.anisetteServerURL.isEmpty else {
            let err = "请先前往「容器 → 设置 → Anisette 引擎」配置服务器地址。"
            self.statusMessage = err
            return (false, err)
        }
        
        guard let pairing = pairingFile, pairing.hasValidCredentials else {
            let err = "请先前往「容器 → 设置 → 设备配对凭证」导入配对文件。"
            self.statusMessage = err
            return (false, err)
        }
        
        progress = 0.25
        let currentHostBundleID = Bundle.main.bundleIdentifier ?? config.targetBundleID
        let targetBundleID = app.isHostApp ? currentHostBundleID : app.bundleID
        
        // 严格配额安全检查：若苹果真实剩余可新建配额为 0（周配额已满），且该 App 不在已注册列表中，严禁盲目向苹果注册新 App ID 造成额度浪费
        if effectiveRemainingAppIDQuota == 0 || effectiveUsedAppIDQuota >= effectiveMaxAppIDQuota {
            let baseTarget = IPAParserService.stripAllTeamIDSuffixes(from: targetBundleID, specificTeamID: currentEffectiveTeamID)
            let isAlreadyRegistered = registeredAppIDs.contains(where: {
                let baseReg = IPAParserService.stripAllTeamIDSuffixes(from: $0.bundleIdentifier, specificTeamID: currentEffectiveTeamID)
                return baseReg.caseInsensitiveCompare(baseTarget) == .orderedSame ||
                       $0.bundleIdentifier.lowercased().contains(baseTarget.lowercased()) ||
                       baseTarget.lowercased().contains(baseReg.lowercased())
            })
            if !isAlreadyRegistered {
                let err = "当前 Apple ID 每周 10 个 App ID 配额已满，《\(app.appName)》尚未登记，需等待 7 天后旧 ID 释放。"
                self.statusMessage = err
                return (false, err)
            }
        }
        
        // Team 亲和明示：记录显示该应用由其它 Team 签名时，描述文件无法直接续期、本次将全量重签重装，
        // 把提示拼进本轮所有成功文案，避免用户误以为是秒续；记录无 teamID（旧数据）或取不到当前 Team 时不提示。
        let teamMismatchNote: String = {
            guard let recordedTeamID = app.teamID?.trimmingCharacters(in: .whitespacesAndNewlines), !recordedTeamID.isEmpty,
                  let effectiveTeamID = currentEffectiveTeamID, effectiveTeamID != recordedTeamID else { return "" }
            return "\n\n⚠️ 该应用由 Team \(recordedTeamID) 签名，与当前签名 Team（\(effectiveTeamID)）不同，将全量重签重装，无法秒续。"
        }()
        
        // 🌟【首选第一阶段：SideStore 官方正统秒级无感续签】
        // 仅向苹果拉取最新 7 天描述文件，通过系统底层 misagent 直接注入 iOS 证书库！
        // 耗时 1~2 秒，桌面不闪烁，不杀后台宿主进程，完全不需要原始几百兆 IPA 安装包！
        let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let profilesDir = docsDir.appendingPathComponent("ProvisioningProfiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: profilesDir, withIntermediateDirectories: true)
        let savedProfileURL = profilesDir.appendingPathComponent("\(app.appName)_latest.mobileprovision")
        
        do {
            let profileData: Data
            if phase == .injectOnly {
                guard let cachedData = try? Data(contentsOf: savedProfileURL), !cachedData.isEmpty else {
                    let err = "《\(app.appName)》未找到本地预存的 7 天描述文件，请先在联网状态下运行第一步预下载。"
                    self.statusMessage = err
                    return (false, err)
                }
                profileData = cachedData
                statusMessage = "正在读取《\(app.appName)》本地预存描述文件并准备注入..."
                NSLog("[AutoSignManager] 📦 第二步离线卡点注入：成功载入沙盒预存描述文件 (%d bytes)", profileData.count)
            } else {
                statusMessage = "正在向苹果服务器请求《\(app.appName)》最新 7 天描述文件..."
                profileData = try await fetchLatestProfileWithFallback(
                    bundleID: targetBundleID,
                    appName: app.appName,
                    pairingFile: pairing
                )
                try? profileData.write(to: savedProfileURL)
                NSLog("[AutoSignManager] 7 天官方描述文件已自动持久化备份至: %@", savedProfileURL.path)
            }
            
            let parsedCert = SigningEngine.shared.parseMobileProvision(data: profileData)
            
            // 🌟 若仅为第一步 (preFetchOnly)，到此即可安全返回成功！无需连接本地虚拟网卡与 misagent 隧道
            // 关键：此时新描述文件仅被下载到沙盒预备目录，软件并未完成注入与重载，切勿提前篡改界面上的软件实际生效过期时间！
            if phase == .preFetchOnly {
                // 同步预下载内置扩展（多任务进程 + 分享扩展）描述文件，确保两阶段离线注入完整覆盖扩展
                await self.syncMultitaskProcessProfileIfNeeded(for: app, pairing: pairing, phase: .preFetchOnly)
                await self.syncShareExtensionProfileIfNeeded(for: app, pairing: pairing, phase: .preFetchOnly)
                progress = 1.0
                let okMsg = "✅ 《\(app.appName)》7 天描述文件（含扩展）已成功预下载至沙盒，等待第二步断网注入"
                statusMessage = okMsg
                NSLog("[AutoSignManager] %@", okMsg)
                return (true, okMsg)
            }
            
            // 2. 将 7 天描述文件通过 misagent 服务直接注入系统 (经典刷新机制：无需重签 Mach-O，无需重装应用)
            progress = 0.65
            statusMessage = "正在通过 misagent 为《\(app.appName)》注入 7 天描述文件 (原生秒级无感续签)..."
            
            var misagentSuccess = false
            var errorLogs: [String] = []
            
            let isVPNActive = LoopbackVPNManager.shared.is10_7_LoopbackActive
            let isNoWiFi = CellularNetworkChecker.shared.isNoWiFi
            let skipRestore = (phase == .injectOnly)
            let osVer = ProcessInfo.processInfo.operatingSystemVersion
            let isPre174 = (osVer.majorVersion < 17) || (osVer.majorVersion == 17 && osVer.minorVersion < 4)

            // 🌟 iOS 17.0 ~ 17.3：CoreDeviceProxy 尚不存在，优先恢复 SideStore 官方 Minimuxer
            // （旧版本已验证可用的通道；minimuxer 内部处理 heartbeat 与 misagent 会话细节）
            if isPre174 && pairing.hasLockdownCredentials && (!isNoWiFi || isVPNActive) {
                do {
                    NSLog("[AutoSignManager] ⚡️ 优先通过 Minimuxer misagent 为《%@》注入 7 天描述文件...", app.appName)
                    try await injectProfileViaMinimuxerOffMain(profileData, pairing: pairing)
                    misagentSuccess = true
                } catch {
                    let mErr = error.localizedDescription
                    NSLog("[AutoSignManager] Minimuxer misagent 报告: %@", mErr)
                    errorLogs.append("Minimuxer: \(mErr)")
                }
            }

            // 🌟 iOS 16 ~ 17.3.1 或纯 Lockdown 配对凭证：优先直走 OpenSSL 原生 Lockdown 62078 misagent 通道（秒级完成，彻底避开 RSD InvalidService 与 IDevice BrokenPipe）
            if !misagentSuccess && (isPre174 || !pairing.hasRemotePairingCredentials) && (!isNoWiFi || isVPNActive) && pairing.hasLockdownCredentials {
                do {
                    NSLog("[AutoSignManager] ⚡️ 优先通过 OpenSSL Lockdown 62078 misagent 为《%@》注入 7 天描述文件...", app.appName)
                    try await LockdownInstallationClient.shared.installProvisioningProfile(profileData: profileData, pairingFile: pairing)
                    misagentSuccess = true
                } catch {
                    let lErr = error.localizedDescription
                    NSLog("[AutoSignManager] OpenSSL Lockdown misagent 报告: %@", lErr)
                    errorLogs.append("OpenSSL Lockdown: \(lErr)")
                }
            }

            // 🌟 纯蜂窝环境策略：未连接 Wi-Fi 时强制优先启动支持断网卡点感知调度 (Glitch Handshake) 的直连通道！
            if !misagentSuccess && isNoWiFi && pairing.hasValidCredentials {
                do {
                    NSLog("[AutoSignManager] 📱 检测到纯蜂窝网络 (免 Wi-Fi)，立即启动交互式断网卡点注入通道...")
                    try await injectProfileOffMain(profileData, pairing: pairing, skipWaitForNetworkRestore: skipRestore)
                    misagentSuccess = true
                } catch {
                    let rErr = error.localizedDescription
                    NSLog("[AutoSignManager] 交互式断网注入报告: %@", rErr)
                    errorLogs.append("断网卡点注入: \(rErr)")
                }
            }
            
            // IDevice 原生 misagent 隧道 (支持 iOS 17.4+ RemotePairing/CoreDeviceProxy RSD 与 iOS 16~17.3 原生 Lockdown 62078 直连)
            if !misagentSuccess && !isNoWiFi && (pairing.hasRemotePairingCredentials || pairing.hasLockdownCredentials) {
                do {
                    NSLog("[AutoSignManager] 正在通过原生 IDevice misagent 为《%@》注入 7 天描述文件...", app.appName)
                    try await injectProfileOffMain(profileData, pairing: pairing, skipWaitForNetworkRestore: skipRestore)
                    misagentSuccess = true
                } catch {
                    let rErr = error.localizedDescription
                    NSLog("[AutoSignManager] 原生 IDevice misagent 报告: %@", rErr)
                    errorLogs.append("IDevice misagent: \(rErr)")
                }
            }
            
            // 备用通道：原生 Lockdown TLS misagent 服务 (支持局域网或 10.7.0.1 回环 VPN)
            if !misagentSuccess && (!isNoWiFi || isVPNActive) && pairing.hasLockdownCredentials {
                do {
                    try await injectProfileViaLockdownOffMain(profileData, pairing: pairing)
                    misagentSuccess = true
                } catch {
                    let lErr = error.localizedDescription
                    NSLog("[AutoSignManager] Lockdown misagent 报告: %@", lErr)
                    errorLogs.append("Lockdown TLS: \(lErr)")
                }
            }
            
            if misagentSuccess {
                if let idx = sideloadedApps.firstIndex(where: { $0.bundleID == app.bundleID || (app.isHostApp && $0.isHostApp) }) {
                    sideloadedApps[idx].expirationDate = parsedCert.expirationDate ?? Date().addingTimeInterval(7 * 86400)
                    // 顺带记录本次续签实际使用的 Team（老记录借此补填，供后续换 Team 续签时明示）
                    if let effectiveTeamID = currentEffectiveTeamID, sideloadedApps[idx].teamID != effectiveTeamID {
                        sideloadedApps[idx].teamID = effectiveTeamID
                    }
                    saveSideloadedApps()
                }
                
                await self.syncMultitaskProcessProfileIfNeeded(for: app, pairing: pairing, phase: phase)
                await self.syncShareExtensionProfileIfNeeded(for: app, pairing: pairing, phase: phase)
                if app.isHostApp {
                    // 同步备份至 SigningEngine 可感知的续签凭据槽
                    let outputDir = SigningEngine.shared.getOutputIPADirectory()
                    let provisionURL = outputDir.appendingPathComponent("embedded.mobileprovision")
                    try? profileData.write(to: provisionURL)
                    refreshCertInfo()
                    GnoixContainerManager.invalidateDiagnosisCache()
                }
                progress = 1.0
                let successMsg: String
                if app.isHostApp {
                    successMsg = "《\(app.appName)》续签成功，7 天描述文件已注入系统。"
                } else {
                    successMsg = "《\(app.appName)》续签成功，有效期已延长 7 天。"
                }
                statusMessage = successMsg + teamMismatchNote
                NSLog("[AutoSignManager] %@", successMsg + teamMismatchNote)
                return (true, successMsg + teamMismatchNote)
            } else {
                // 🌟【第二阶段：智能自愈兜底覆盖安装】
                // 仅当 misagent 写入受阻（iOS 17+ 权限阻断或 VPN 握手失败）时触发！
                NSLog("[AutoSignManager] ⚠️ misagent 系统注入受阻，自动切入全量重签与覆盖安装保底自愈模式...")
                
                let hasAvailablePackage: Bool = {
                    if app.isHostApp || app.bundleID == (Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix") {
                        return true
                    }
                    return getAvailableIPAURL(for: app) != nil
                }()
                
                if hasAvailablePackage {
                    statusMessage = "正在为《\(app.appName)》执行全量重签与覆盖安装 (自愈保底)..."
                    let (installSuccess, installMsg) = await performInstallAppToSpringboard(app: app, pairing: pairing, showAlertOnFailure: false)
                    if installSuccess {
                        let successMsg: String
                        if app.isHostApp {
                            successMsg = "《\(app.appName)》已全量重签并覆盖安装，新描述文件已生效。"
                        } else {
                            successMsg = "《\(app.appName)》已全量重签并覆盖安装，有效期延长 7 天。"
                        }
                        statusMessage = successMsg + teamMismatchNote
                        NSLog("[AutoSignManager] %@", successMsg + teamMismatchNote)
                        return (true, successMsg + teamMismatchNote)
                    } else {
                        NSLog("[AutoSignManager] ⚠️ 全量覆盖自愈安装亦未完成: %@", installMsg)
                    }
                }
                
                // 宿主应用若两阶段均受阻，给出明确诊断排查指引
                if app.isHostApp {
                    progress = 1.0
                    let reason = errorLogs.isEmpty ? "本地调试通信未能建立连接" : errorLogs.joined(separator: "\n")
                    let failMsg = "《\(app.appName)》的 7 天描述文件已拉取，但本地注入失败。\n\n原因：\(reason)\n\n排查建议：\n1. 确认已开启 10.7.0.1 回环 VPN（LocalDevVPN / WireGuard）或连接可用 Wi-Fi；\n2. 确认已在「容器 → 设置 → 设备配对凭证」导入有效配对文件后重试。"
                    statusMessage = failMsg
                    return (false, failMsg)
                }
                
                // 第三方外部工具安装的应用若无本地 IPA
                if let idx = sideloadedApps.firstIndex(where: { $0.bundleID == app.bundleID || (app.isHostApp && $0.isHostApp) }) {
                    sideloadedApps[idx].expirationDate = parsedCert.expirationDate ?? Date().addingTimeInterval(7 * 86400)
                    // 同上：顺带记录本次续签实际使用的 Team
                    if let effectiveTeamID = currentEffectiveTeamID, sideloadedApps[idx].teamID != effectiveTeamID {
                        sideloadedApps[idx].teamID = effectiveTeamID
                    }
                    saveSideloadedApps()
                }
                
                await self.syncMultitaskProcessProfileIfNeeded(for: app, pairing: pairing, phase: phase)
                await self.syncShareExtensionProfileIfNeeded(for: app, pairing: pairing, phase: phase)
                progress = 1.0
                let successMsg = "已拉取《\(app.appName)》的 7 天描述文件，但本地注入未完成且未找到源 IPA。\n\n如需在端内完成重签覆盖，请点击右上角「+」导入该应用的 IPA 重新安装一次。"
                statusMessage = successMsg + teamMismatchNote
                return (true, successMsg + teamMismatchNote)
            }
        } catch {
            let failMsg = "续签《\(app.appName)》失败: \(error.localizedDescription)"
            statusMessage = failMsg
            return (false, failMsg)
        }
    }
    
    /// 同步续签多任务进程（Gnoix Process / LiveProcess）7 天描述文件。
    /// 改为 async/await 串行等待，避免快捷指令后台执行时 Task.detached 被系统提前挂起掐断。
    private func syncMultitaskProcessProfileIfNeeded(
        for app: SideloadedApp,
        pairing: PairingFile?,
        phase: RenewExecutionPhase = .full
    ) async {
        let lowerBundleID = app.bundleID.lowercased()
        let isGnoixHost = app.isHostApp
            || lowerBundleID.contains("gnoix")
            || app.bundleID == (Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix")
        let supportsMultitaskRenewal = isGnoixHost || lowerBundleID.contains("livecontainer")
        guard supportsMultitaskRenewal && self.config.keepLiveContainerExtensions else { return }

        let extDisplayName = isGnoixHost ? "Gnoix Process" : "LiveProcess"
        let extBundleID: String = {
            if app.isHostApp, let embeddedID = LCMultitaskSceneViewController.liveProcessBundleIdentifier(), !embeddedID.isEmpty {
                return embeddedID
            }
            return isGnoixHost ? "\(app.bundleID).gnoixprocess" : "\(app.bundleID).liveprocess"
        }()

        let cacheURL = Self.extensionPreFetchProfileURL(bundleID: extBundleID)

        do {
            let extProfile: Data
            if phase == .injectOnly {
                guard let cached = try? Data(contentsOf: cacheURL), !cached.isEmpty else {
                    NSLog("[AutoSignManager] ⚠️ %@ (%@) 未找到预存描述文件，跳过离线注入", extDisplayName, extBundleID)
                    return
                }
                extProfile = cached
            } else {
                NSLog("[AutoSignManager] 正在为 %@ (%@) 拉取 7 天描述文件...", extDisplayName, extBundleID)
                extProfile = try await self.fetchLatestProfileWithFallback(
                    bundleID: extBundleID,
                    appName: extDisplayName,
                    pairingFile: pairing
                )
                try? extProfile.write(to: cacheURL)
                if phase == .preFetchOnly {
                    NSLog("[AutoSignManager] ✅ %@ 描述文件已预下载至沙盒", extDisplayName)
                    return
                }
            }

            guard let pairing else { return }
            try await injectProfileOffMain(
                extProfile,
                pairing: pairing,
                skipWaitForNetworkRestore: true
            )
            NSLog("[AutoSignManager] ✅ %@ 描述文件同步续签注入成功！", extDisplayName)
        } catch {
            NSLog("[AutoSignManager] ⚠️ %@ 描述文件续签提示: %@", extDisplayName, error.localizedDescription)
        }
    }

    /// 同步续签系统分享扩展（Gnoix Share）的 7 天描述文件。
    /// 改为 async/await 串行等待，确保快捷指令退出前扩展描述文件已真正注入完成。
    private func syncShareExtensionProfileIfNeeded(
        for app: SideloadedApp,
        pairing: PairingFile?,
        phase: RenewExecutionPhase = .full
    ) async {
        let lowerBundleID = app.bundleID.lowercased()
        let isGnoixHost = app.isHostApp
            || lowerBundleID.contains("gnoix")
            || app.bundleID == (Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix")
        guard isGnoixHost, let extBundleID = Self.shareExtensionBundleID() else { return }
        let teamTag = (currentEffectiveTeamID ?? "default").lowercased()
        let cacheURL = Self.extensionPreFetchProfileURL(bundleID: extBundleID)

        do {
            let extProfile: Data
            if phase == .injectOnly {
                if let cached = try? Data(contentsOf: cacheURL), !cached.isEmpty {
                    extProfile = cached
                } else if let fallback = Self.cachedShareExtensionProfile(bundleID: extBundleID, teamTag: teamTag) {
                    extProfile = fallback
                } else {
                    NSLog("[AutoSignManager] ⚠️ Gnoix Share (%@) 未找到预存描述文件，跳过离线注入", extBundleID)
                    return
                }
            } else {
                NSLog("[AutoSignManager] 正在为 Gnoix Share (%@) 拉取 7 天描述文件...", extBundleID)
                extProfile = try await self.fetchLatestProfileWithFallback(
                    bundleID: extBundleID,
                    appName: "Gnoix Share",
                    pairingFile: pairing,
                    preserveExactBundleID: true
                )
                try? extProfile.write(to: cacheURL)
                if phase == .preFetchOnly {
                    NSLog("[AutoSignManager] ✅ Gnoix Share 描述文件已预下载至沙盒")
                    return
                }
            }

            guard let pairing else { return }
            try await injectProfileOffMain(
                extProfile,
                pairing: pairing,
                skipWaitForNetworkRestore: true
            )
            NSLog("[AutoSignManager] ✅ Gnoix Share 描述文件同步续签注入成功！")
        } catch {
            NSLog("[AutoSignManager] ⚠️ Gnoix Share 描述文件续签失败: %@，尝试复用本地缓存", error.localizedDescription)
            guard phase != .preFetchOnly,
                  let pairing,
                  let cachedProfile = Self.cachedShareExtensionProfile(bundleID: extBundleID, teamTag: teamTag) else { return }
            do {
                try await injectProfileOffMain(
                    cachedProfile,
                    pairing: pairing,
                    skipWaitForNetworkRestore: true
                )
                NSLog("[AutoSignManager] ✅ Gnoix Share 已复用安装时缓存的描述文件完成注入")
            } catch {
                NSLog("[AutoSignManager] ⚠️ Gnoix Share 缓存描述文件注入失败: %@", error.localizedDescription)
            }
        }
    }

    nonisolated private static func extensionPreFetchProfileURL(bundleID: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("ProvisioningProfiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safeID = bundleID.replacingOccurrences(of: "/", with: "_")
        return dir.appendingPathComponent("ext_\(safeID)_latest.mobileprovision")
    }

    /// 读取宿主内置分享扩展的实际 Bundle ID（重签/覆盖安装后可能带 Team ID 中缀）
    nonisolated private static func shareExtensionBundleID() -> String? {
        if let pluginDir = Bundle.main.builtInPlugInsURL {
            let plistURL = pluginDir
                .appendingPathComponent("GnoixShareExtension.appex")
                .appendingPathComponent("Info.plist")
            if let data = try? Data(contentsOf: plistURL),
               let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let identifier = dict["CFBundleIdentifier"] as? String,
               !identifier.isEmpty,
               !identifier.hasPrefix("$(") {
                return identifier
            }
        }
        guard let hostID = Bundle.main.bundleIdentifier, !hostID.isEmpty else { return nil }
        return hostID + ".share"
    }

    /// 复用重签时写入沙盒的分享扩展描述文件（Documents/CachedProfiles/share_<team>.mobileprovision）
    nonisolated private static func cachedShareExtensionProfile(bundleID: String, teamTag: String) -> Data? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let cacheDir = docs.appendingPathComponent("CachedProfiles", isDirectory: true)
        let candidates = [
            cacheDir.appendingPathComponent("share_\(teamTag).mobileprovision"),
            cacheDir.appendingPathComponent("share_default.mobileprovision")
        ]
        let target = bundleID.lowercased()
        for url in candidates {
            guard let data = try? Data(contentsOf: url),
                  let profile = ALTProvisioningProfile(data: data),
                  profile.expirationDate > Date() else { continue }
            let profileID = profile.bundleIdentifier.lowercased()
            if profileID == target || profileID.hasSuffix(".share") || profileID == "*" {
                return data
            }
        }
        return nil
    }

    /// 双通道获取最新 7 天官方 Provisioning Profile (AltSign 官方 REST 接口优先 + SideInstaller 辅助兜底)
    public func fetchLatestProfileWithFallback(
        bundleID: String,
        appName: String,
        pairingFile: PairingFile?,
        preserveExactBundleID: Bool = false
    ) async throws -> Data {
        var errors: [String] = []
        let hostRealID = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
        let isHostApp = IPAParserService.isHostApplication(bundleID: bundleID, appName: appName, specificTeamID: currentEffectiveTeamID)
        let targetBundleIDToFetch = isHostApp ? hostRealID : bundleID
        let cleanBundleID = IPAParserService.stripAllTeamIDSuffixes(from: targetBundleIDToFetch, specificTeamID: currentEffectiveTeamID).lowercased()
        
        // 智能通道选择：若拥有有效开发者 Token，优先走秒级的 AppleAuthService
        let hasStoredToken = AppleAuthService.shared.getStoredSessionToken() != nil
        if hasStoredToken {
            do {
                NSLog("[AutoSignManager] 正在通过 AppleAuthService 通道拉取《%@》描述文件 (Target ID: %@)...", appName, targetBundleIDToFetch)
                var targetSHA1: String? = nil
                if let cachedP12 = UserDefaults.standard.data(forKey: "LCCertificateData") {
                    let pass = UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? "password"
                    let (_, _, sha1) = GnoixContainerManager.getP12CertificateInfo(p12Data: cachedP12, password: pass)
                    targetSHA1 = sha1
                }
                // 快捷续签仅刷新已有应用的 7 天描述文件，绝不覆写云端已绑定的 App Groups，避免与已安装二进制 entitlements 冲突导致「不再可用」
                let (profileData, _) = try await AppleAuthService.shared.fetchLatestProfileWithStoredToken(
                    bundleID: targetBundleIDToFetch,
                    anisetteServerURL: config.anisetteServerURL,
                    targetCertificateSHA1: targetSHA1,
                    targetDeviceUDID: pairingFile?.udid,
                    preserveExactBundleID: preserveExactBundleID,
                    enableAppGroups: false
                )
                if !profileData.isEmpty {
                    NSLog("[AutoSignManager] 🎉 成功通过 AppleAuthService 获取官方 7 天描述文件！(大小: %d 字节)", profileData.count)
                    return profileData
                }
            } catch let twoFactorErr as AppleAuthService.AuthError where { if case .requiresTwoFactor = twoFactorErr { return true } else { return false } }() {
                await MainActor.run {
                    self.statusMessage = "Apple ID 已向您的受信任设备发送 6 位验证码，请输入以完成授权"
                    self.showingTwoFactorInput = true
                }
                throw twoFactorErr
            } catch {
                NSLog("[AutoSignManager] AppleAuthService 通道拉取未完成: %@，尝试备用通道...", error.localizedDescription)
                errors.append("AppleAuthService 通道: \(error.localizedDescription)")
            }
        }
        
        // 备用通道：仅在存在独立的非官方后端时才执行，避免同一官方通道 1 秒内重复触发登录/2FA 引发风控
        if !SigningBackendRegistry.shared.isUsingOfficialBackend && !preserveExactBundleID && !config.anisetteServerURL.isEmpty {
            do {
                NSLog("[AutoSignManager] 正在通过 SideSignerService 通道拉取《%@》描述文件...", appName)
                let profileData = try await SigningBackendRegistry.shared.current.fetchRenewedProvisioningProfile(
                    bundleID: cleanBundleID,
                    appName: appName,
                    pairingFile: pairingFile
                )
                if !profileData.isEmpty {
                    NSLog("[AutoSignManager] 🎉 成功通过 SideSignerService 获取 7 天描述文件！(大小: %d 字节)", profileData.count)
                    return profileData
                }
            } catch {
                NSLog("[AutoSignManager] SideSignerService 通道拉取未完成: %@", error.localizedDescription)
                errors.append("SideSigner 通道: \(error.localizedDescription)")
            }
        }
        
        // 🌟 宿主应用（Gnoix）专属容灾安全保障：
        // 若向苹果官方申请时两路通道因 9401 (App ID 已占用/已存在) 或会话波动被拒绝，
        // 仅当沙盒中存在最新（剩余天数至少大于当前生效天数，或 >= 6 天）的描述文件时才允许兜底复用！
        // 严禁将即将过期的旧描述文件作为“续签成功”返回，避免误报导致有效期不刷新。
        if isHostApp {
            let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            let profilesDir = docsDir.appendingPathComponent("ProvisioningProfiles", isDirectory: true)
            let savedProfileURL = profilesDir.appendingPathComponent("\(appName)_latest.mobileprovision")
            
            if let cachedData = try? Data(contentsOf: savedProfileURL), !cachedData.isEmpty {
                let parsed = SigningEngine.shared.parseMobileProvision(data: cachedData)
                let currentDays = certInfo.daysRemaining
                if parsed.daysRemaining > currentDays || parsed.daysRemaining >= 6 {
                    NSLog("[AutoSignManager] 🛡️ 宿主遇苹果接口波动，已激活沙盒预备描述文件 (剩余 %d 天 > 当前 %d 天)", parsed.daysRemaining, currentDays)
                    return cachedData
                } else {
                    NSLog("[AutoSignManager] ⚠️ 沙盒预备描述文件剩余 %d 天 <= 当前有效 %d 天，不作为续签凭据复用", parsed.daysRemaining, currentDays)
                }
            }
        }
        
        throw NSError(
            domain: "AutoSignManager",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "向苹果申请 7 天描述文件失败:\n" + errors.joined(separator: "\n")]
        )
    }
    
    /// 跨沙盒重启与动态解析应用安装包路径（纯只读查询，零副作用，避免在 UI 频繁刷新时重复打包或误删正在安装的包）
    public func getAvailableIPAURL(for app: SideloadedApp) -> URL? {
        let fm = FileManager.default
        let cleanName = app.appName.replacingOccurrences(of: " ", with: "_")
        let signDir = SigningEngine.shared.getOutputIPADirectory()
        let ipaStorageDir = getPersistentIPADirectory()
        
        // 若为宿主应用，纯只读检查持久化目录下的 Gnoix.ipa
        if app.isHostApp || app.bundleID == (Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix") {
            let hostIPA = ipaStorageDir.appendingPathComponent("Gnoix.ipa")
            if fm.fileExists(atPath: hostIPA.path) {
                return hostIPA
            }
            return nil
        }
        
        // 1. 若记录的 localIPAPath 存在且有效
        if let local = app.localIPAPath, fm.fileExists(atPath: local) {
            return URL(fileURLWithPath: local)
        }
        
        // 2. 检查输出目录和永久持久化备份目录
        let candidates = [
            signDir.appendingPathComponent("\(cleanName)_signed.ipa"),
            signDir.appendingPathComponent("\(cleanName).ipa"),
            ipaStorageDir.appendingPathComponent("\(cleanName).ipa"),
            ipaStorageDir.appendingPathComponent("\(cleanName)_signed.ipa"),
            signDir.appendingPathComponent("\(app.appName)_signed.ipa"),
            ipaStorageDir.appendingPathComponent("\(app.appName).ipa")
        ]
        for c in candidates where fm.fileExists(atPath: c.path) {
            return c
        }
        
        // 3. 模糊匹配
        if let files = try? fm.contentsOfDirectory(atPath: signDir.path) {
            for f in files where f.hasSuffix(".ipa") {
                if f.contains(cleanName) || f.contains(app.appName) {
                    return signDir.appendingPathComponent(f)
                }
            }
        }
        if let files = try? fm.contentsOfDirectory(atPath: ipaStorageDir.path) {
            for f in files where f.hasSuffix(".ipa") {
                if f.contains(cleanName) || f.contains(app.appName) {
                    return ipaStorageDir.appendingPathComponent(f)
                }
            }
        }
        
        return nil
    }
    
    /// 现场将当前运行的 App Bundle 打包为标准 IPA 安装包
    public func packageHostAppToIPA(forceRepackage: Bool = false) -> URL? {
        let fm = FileManager.default
        let persistentDir = getPersistentIPADirectory()
        let gnoixIPA = persistentDir.appendingPathComponent("Gnoix.ipa")
        if !forceRepackage && fm.fileExists(atPath: gnoixIPA.path) {
            return gnoixIPA
        }
        if forceRepackage && fm.fileExists(atPath: gnoixIPA.path) {
            try? fm.removeItem(at: gnoixIPA)
        }
        
        let mainBundle = Bundle.main.bundleURL
        let tempZipDir = fm.temporaryDirectory.appendingPathComponent("export_host_\(UUID().uuidString)")
        let payloadDir = tempZipDir.appendingPathComponent("Payload")
        
        do {
            try fm.createDirectory(at: payloadDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tempZipDir) }
            
            let destApp = payloadDir.appendingPathComponent(mainBundle.lastPathComponent)
            try fm.copyItem(at: mainBundle, to: destApp)
            // 清理旧签名与描述文件，由签名引擎按最新同源凭据重新注入签名
            try? fm.removeItem(at: destApp.appendingPathComponent("_CodeSignature"))
            try? fm.removeItem(at: destApp.appendingPathComponent("embedded.mobileprovision"))
            
            let tempExportIPA = fm.temporaryDirectory.appendingPathComponent("Gnoix_export_\(UUID().uuidString).ipa")
            try fm.zipItem(at: tempZipDir, to: tempExportIPA, shouldKeepParent: false)
            try? fm.removeItem(at: gnoixIPA)
            try fm.moveItem(at: tempExportIPA, to: gnoixIPA)
            NSLog("[AutoSignManager] 成功将宿主 App 打包为 IPA: %@", gnoixIPA.path)
            return gnoixIPA
        } catch {
            NSLog("[AutoSignManager] 导出宿主 IPA 失败: %@", error.localizedDescription)
            return nil
        }
    }
    
    public func getPersistentIPADirectory() -> URL {
        let fileManager = FileManager.default
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = appSupport.appendingPathComponent("AutoSignIPAs", isDirectory: true)
        if !fileManager.fileExists(atPath: dir.path) {
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        }
        return dir
    }
    
    // MARK: - AutoSignIPAs & AutoSignOutput 自动存储清理
    
    /// 计算应用在 AutoSignIPAs / AutoSignOutput 中可能对应的 IPA 文件名集合
    private func candidateIPAFileNames(for app: SideloadedApp) -> Set<String> {
        let cleanName = app.appName.replacingOccurrences(of: " ", with: "_")
        return [
            "\(cleanName).ipa",
            "\(cleanName)_signed.ipa",
            "\(app.appName).ipa",
            "\(app.appName)_signed.ipa"
        ]
    }
    
    /// 卸载或移除自签应用时，同步删除其在 AutoSignIPAs 与 AutoSignOutput 中残留的 IPA 安装包
    public func cleanupIPAFiles(for removedApp: SideloadedApp) {
        let fm = FileManager.default
        let persistentDir = getPersistentIPADirectory()
        let outputDir = SigningEngine.shared.getOutputIPADirectory()
        let persistentPrefix = persistentDir.standardizedFileURL.path + "/"
        let outputPrefix = outputDir.standardizedFileURL.path + "/"
        
        // 保护仍留在列表中的其他非宿主应用（防止分身同名应用误删共享源包）
        let remainingApps = sideloadedApps.filter {
            !$0.isHostApp && $0.bundleID.caseInsensitiveCompare(removedApp.bundleID) != .orderedSame
        }
        var protectedNames = Set<String>()
        var protectedPaths = Set<String>()
        for app in remainingApps {
            protectedNames.formUnion(candidateIPAFileNames(for: app))
            if let local = app.localIPAPath, !local.isEmpty {
                protectedPaths.insert(URL(fileURLWithPath: local).standardizedFileURL.path)
            }
        }
        
        var targets: [URL] = []
        if let local = removedApp.localIPAPath, !local.isEmpty {
            let localURL = URL(fileURLWithPath: local)
            let stdPath = localURL.standardizedFileURL.path
            if localURL.pathExtension.lowercased() == "ipa" &&
                (stdPath.hasPrefix(persistentPrefix) || stdPath.hasPrefix(outputPrefix)) {
                targets.append(localURL)
            }
        }
        for name in candidateIPAFileNames(for: removedApp) where !protectedNames.contains(name) {
            targets.append(persistentDir.appendingPathComponent(name))
            targets.append(outputDir.appendingPathComponent(name))
        }
        
        var removedCount = 0
        var freedBytes: Int64 = 0
        var visited = Set<String>()
        for url in targets {
            let stdPath = url.standardizedFileURL.path
            guard !visited.contains(stdPath), !protectedPaths.contains(stdPath) else { continue }
            visited.insert(stdPath)
            guard url.pathExtension.lowercased() == "ipa", fm.fileExists(atPath: stdPath) else { continue }
            if let attrs = try? fm.attributesOfItem(atPath: stdPath), let size = attrs[.size] as? Int64 {
                freedBytes += size
            }
            if (try? fm.removeItem(at: url)) != nil {
                removedCount += 1
                if lastSignedPackageURL?.standardizedFileURL.path == stdPath {
                    lastSignedPackageURL = nil
                }
            }
        }
        
        if removedCount > 0 {
            let mb = Double(freedBytes) / (1024 * 1024)
            NSLog("[AutoSignCleanup] 卸载《%@》已同步清理 %d 个 IPA 文件，释放 %.1f MB", removedApp.appName, removedCount, mb)
        }
    }
    
    /// 安装完成后清理 AutoSignOutput 中的临时已签名 IPA（严格保留 embedded.mobileprovision）
    public func cleanupSignedOutputAfterInstall(signedIPAURL: URL?, appBundleID: String, isHostApp: Bool, backupIPAURL: URL?) {
        // 独立证书走本地 OTA 异步下载，iOS 系统仍在后台拉取安装包，绝不立即删除
        guard !hasCustomCertificate else { return }
        
        let fm = FileManager.default
        let outputDir = SigningEngine.shared.getOutputIPADirectory()
        let persistentDir = getPersistentIPADirectory()
        let outputPrefix = outputDir.standardizedFileURL.path + "/"
        
        var freedBytes: Int64 = 0
        var removedFiles = 0
        
        if let signedURL = signedIPAURL {
            let stdPath = signedURL.standardizedFileURL.path
            let hasBackupForNonHost = !isHostApp && (backupIPAURL.map { fm.fileExists(atPath: $0.path) } ?? false)
            if signedURL.pathExtension.lowercased() == "ipa" &&
                stdPath.hasPrefix(outputPrefix) &&
                (isHostApp || hasBackupForNonHost) &&
                fm.fileExists(atPath: stdPath) {
                if let attrs = try? fm.attributesOfItem(atPath: stdPath), let size = attrs[.size] as? Int64 {
                    freedBytes += size
                }
                if (try? fm.removeItem(at: signedURL)) != nil {
                    removedFiles += 1
                    if lastSignedPackageURL?.standardizedFileURL.path == stdPath {
                        lastSignedPackageURL = nil
                    }
                }
            }
        }
        
        // 宿主应用每次续签均由 Bundle.main 现场重新打包，安装完成后同步清理 AutoSignIPAs/Gnoix.ipa
        if isHostApp {
            let hostIPA = persistentDir.appendingPathComponent("Gnoix.ipa")
            if fm.fileExists(atPath: hostIPA.path) {
                if let attrs = try? fm.attributesOfItem(atPath: hostIPA.path), let size = attrs[.size] as? Int64 {
                    freedBytes += size
                }
                if (try? fm.removeItem(at: hostIPA)) != nil {
                    removedFiles += 1
                }
            }
            if let idx = sideloadedApps.firstIndex(where: { $0.isHostApp }) {
                sideloadedApps[idx].localIPAPath = nil
                saveSideloadedApps()
            }
        } else if let backupURL = backupIPAURL, fm.fileExists(atPath: backupURL.path) {
            if let idx = sideloadedApps.firstIndex(where: { $0.bundleID.caseInsensitiveCompare(appBundleID) == .orderedSame }) {
                sideloadedApps[idx].localIPAPath = backupURL.path
                saveSideloadedApps()
            }
        }
        
        if removedFiles > 0 {
            let mb = Double(freedBytes) / (1024 * 1024)
            NSLog("[AutoSignCleanup] 安装完成已自动清理 %d 个临时 IPA 产物，释放 %.1f MB", removedFiles, mb)
        }
    }
    
    /// 启动巡检：清理 AutoSignIPAs 中已不在管应用的孤儿 IPA，以及 AutoSignOutput 中残留的临时 IPA（严格保留描述文件）
    public func cleanupOrphanedAutoSignIPAs() {
        guard !isProcessing else { return }
        
        let activeNonHostApps = sideloadedApps.filter { !$0.isHostApp }
        let keepOutputForCustomCert = hasCustomCertificate
        let persistentDir = getPersistentIPADirectory()
        let outputDir = SigningEngine.shared.getOutputIPADirectory()
        
        var protectedPersistentNames = Set<String>()
        var protectedPaths = Set<String>()
        var appsWithPersistentBackup = Set<String>()
        
        for app in activeNonHostApps {
            let names = candidateIPAFileNames(for: app)
            protectedPersistentNames.formUnion(names)
            if let local = app.localIPAPath, !local.isEmpty {
                protectedPaths.insert(URL(fileURLWithPath: local).standardizedFileURL.path)
            }
            let hasBackup = names.contains { name in
                FileManager.default.fileExists(atPath: persistentDir.appendingPathComponent(name).path)
            }
            if hasBackup {
                appsWithPersistentBackup.insert(app.bundleID.lowercased())
            }
        }
        
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            var removedCount = 0
            var freedBytes: Int64 = 0
            
            // 1. 清理 AutoSignIPAs 中未被引用的孤儿 .ipa（含旧版 Gnoix.ipa 与已卸载应用的源包）
            if let files = try? fm.contentsOfDirectory(at: persistentDir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) {
                for fileURL in files where fileURL.pathExtension.lowercased() == "ipa" {
                    let stdPath = fileURL.standardizedFileURL.path
                    let fileName = fileURL.lastPathComponent
                    if protectedPersistentNames.contains(fileName) || protectedPaths.contains(stdPath) {
                        continue
                    }
                    let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                    if (try? fm.removeItem(at: fileURL)) != nil {
                        removedCount += 1
                        freedBytes += size
                    }
                }
            }
            
            // 2. 清理 AutoSignOutput 中残留的 .ipa（严格跳过 embedded.mobileprovision 等非 IPA 文件）
            if let files = try? fm.contentsOfDirectory(at: outputDir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) {
                for fileURL in files where fileURL.pathExtension.lowercased() == "ipa" {
                    let stdPath = fileURL.standardizedFileURL.path
                    let fileName = fileURL.lastPathComponent
                    
                    // 若该文件是某个在管非宿主应用的唯一副本（AutoSignIPAs 无备份），予以保留
                    let isSoleBackup = activeNonHostApps.contains { app in
                        guard !appsWithPersistentBackup.contains(app.bundleID.lowercased()) else { return false }
                        if let local = app.localIPAPath, URL(fileURLWithPath: local).standardizedFileURL.path == stdPath {
                            return true
                        }
                        let cleanName = app.appName.replacingOccurrences(of: " ", with: "_")
                        return fileName == "\(cleanName)_signed.ipa" || fileName == "\(cleanName).ipa" ||
                            fileName == "\(app.appName)_signed.ipa" || fileName == "\(app.appName).ipa"
                    }
                    if isSoleBackup {
                        continue
                    }
                    
                    // 独立证书用户保留在管非宿主应用的已签名 IPA 以支持再次 OTA 安装；其余一律清理
                    if keepOutputForCustomCert && (protectedPersistentNames.contains(fileName) || protectedPaths.contains(stdPath)) {
                        continue
                    }
                    
                    let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                    if (try? fm.removeItem(at: fileURL)) != nil {
                        removedCount += 1
                        freedBytes += size
                    }
                }
            }
            
            if removedCount > 0 {
                let mb = Double(freedBytes) / (1024 * 1024)
                NSLog("[AutoSignCleanup] 启动巡检已自动清理 %d 个孤儿/临时 IPA 文件，释放 %.1f MB", removedCount, mb)
            }
        }
    }
    
    // MARK: - 重新签名应用 (对齐 SideStore 官方标准：向 Apple 请求凭证、原生 ZSign 全包重签并写入系统覆盖安装)
    
    public func resignAndInstallApp(_ app: SideloadedApp) async -> (success: Bool, message: String) {
        guard !isProcessing else {
            return (false, "当前有任务正在执行，请稍候...")
        }
        
        await MainActor.run {
            self.isProcessing = true
            self.progress = 0.05
            self.statusMessage = "正在准备《\(app.appName)》安装包..."
        }
        
        // 1. 获取对应应用安装包 IPA (若是宿主应用，在此操作时机现场动态打包当前运行的最新 Bundle，保证版本绝对最新)
        let resolvedIPAURL: URL?
        if app.isHostApp || app.bundleID == (Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix") {
            resolvedIPAURL = packageHostAppToIPA(forceRepackage: true)
        } else {
            resolvedIPAURL = getAvailableIPAURL(for: app)
        }
        
        guard let ipaURL = resolvedIPAURL else {
            await MainActor.run {
                self.isProcessing = false
                self.progress = 0.0
                self.statusMessage = "未找到《\(app.appName)》的源安装包"
            }
            return (false, "未找到《\(app.appName)》的有效安装包，无法执行重新签名。")
        }
        
        await MainActor.run {
            self.isProcessing = false
        }
        
        // 2. 调用全套签名与安装引擎 (自动向苹果申请证书/描述文件、ZSign 代码签名、并写入桌面覆盖安装)
        let (success, _, rawMessage) = await installExternalIPA(
            url: ipaURL,
            targetBundleIDOverride: app.isHostApp ? nil : app.bundleID,
            keepExtensionsOverride: app.isHostApp ? self.config.keepLiveContainerExtensions : false
        )
        
        // 3. 核心闭环：若为宿主 Gnoix 重新签名成功，自动将本次使用的同源开发证书同步给容器沙盒，彻底杜绝 errno=1
        if success {
            // 宿主条目按 isHostApp 定位（bundle id 可能已经变化，按 id 会定位失败导致标志永远清不掉）
            let targetIndex: Int? = app.isHostApp
                ? sideloadedApps.firstIndex(where: { $0.isHostApp })
                : sideloadedApps.firstIndex(where: { $0.bundleID == app.bundleID })
            if let idx = targetIndex {
                sideloadedApps[idx].signedCertSHA1 = self.effectiveSigningCertSHA1
                sideloadedApps[idx].needsReinstall = false
                sideloadedApps[idx].isInactive = false
                sideloadedApps[idx].deactivatedDate = nil
                if app.isHostApp, let currentID = Bundle.main.bundleIdentifier, !currentID.isEmpty {
                    sideloadedApps[idx].bundleID = currentID
                }
                saveSideloadedApps()
            }
            
            if let p12Data = UserDefaults.standard.data(forKey: "LCCertificateData") {
                let pass = UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? "password"
                GnoixContainerManager.shared.saveJITLessCertificate(p12Data: p12Data, password: pass)
                GnoixContainerManager.shared.invalidateAllContainerSignatures()
                GnoixContainerManager.invalidateDiagnosisCache()
                NSLog("[AutoSignManager] 🎉 重新签名成功，已将同源免 JIT 凭据同步至容器沙盒！")
            }
            
            if app.isHostApp {
                GnoixContainerManager.invalidateDiagnosisCache()
                UserDefaults.standard.set(true, forKey: "Gnoix_HostResignCompletedPendingRestart")
                UserDefaults.standard.synchronize()
                if hasCustomCertificate {
                    let hostSuccessMsg = """
                    《Gnoix》重签完成。

                    已打开 Safari 安装页，请点击安装并在系统弹窗确认；安装期间请保持应用在后台运行。
                    """
                    return (true, hostSuccessMsg)
                } else {
                    let hostSuccessMsg = """
                    《Gnoix》已重签并覆盖安装。

                    点击确定后应用将自动退出，请从设备桌面重新打开 Gnoix 以使新签名生效。
                    """
                    return (true, hostSuccessMsg)
                }
            }
        }
        
        return (success, rawMessage)
    }
    

    // MARK: - 端内一键转正：克隆安装独立个人签名版宿主应用 (防原地覆盖闪退 / 脱离企业跳板证书)

    /// 检测当前运行的 Gnoix 宿主是否正在使用外部/跳板证书（如企业证书、全能签或非当前登录 Apple ID 的 Team ID）
    public var isHostRunningUnderExternalBootstrapCert: Bool {
        guard let provData = SigningEngine.shared.loadHostEmbeddedProvisionData(),
              let plistData = SigningEngine.shared.extractPlistFromMobileProvision(provData),
              let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] else {
            return false
        }
        if (plist["ProvisionsAllDevices"] as? Bool) == true {
            return true
        }
        let hostTeamID = (plist["TeamIdentifier"] as? [String])?.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if isLoggedInApple,
           let userTeamID = currentEffectiveTeamID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !userTeamID.isEmpty,
           !hostTeamID.isEmpty,
           hostTeamID.caseInsensitiveCompare(userTeamID) != .orderedSame {
            return true
        }
        let parsed = SigningEngine.shared.parseMobileProvision(data: provData)
        if !hasCustomCertificate && parsed.daysRemaining > 30 {
            return true
        }
        return false
    }

    /// 将当前运行的 Gnoix 打包并以全新的独立 Bundle ID 签名安装至桌面，避免覆盖当前进程导致 75% 中断
    public func clonePersonalSignedHostApp() async -> (success: Bool, message: String) {
        guard !isProcessing else {
            return (false, "当前有任务正在执行，请稍候...")
        }

        let hasPersonalAppleID = !hasCustomCertificate && (!config.appleID.isEmpty || isLoggedInApple)
        if !hasPersonalAppleID && !hasCustomCertificate {
            return (false, "请先前往「容器 → 设置」登录 Apple ID 或导入独立 P12 证书，再执行此操作。")
        }

        guard let pairing = pairingFile, pairing.hasValidCredentials else {
            return (false, "请先前往「容器 → 设置 → 设备配对凭证」导入配对文件，并保持 10.7.0.1 回环通道连接。")
        }

        await MainActor.run {
            self.isProcessing = true
            self.progress = 0.05
            self.statusMessage = "正在打包当前 Gnoix 为独立个人签名版..."
        }

        guard let ipaURL = packageHostAppToIPA(forceRepackage: true) else {
            await MainActor.run {
                self.isProcessing = false
                self.progress = 0.0
                self.statusMessage = "打包当前 Gnoix 失败"
            }
            return (false, "无法打包当前运行的 Gnoix 应用包，请重试。")
        }

        // 转为个人自签时不再拼接 .self / .personal，直接使用统一规范宿主 Bundle ID (cn.oily.gnoix.<teamID>)
        let targetCanonicalID = GnoixHostIdentity.canonicalBundleID ?? "cn.oily.gnoix"

        await MainActor.run {
            self.isProcessing = false
        }

        let (success, _, rawMessage) = await installExternalIPA(
            url: ipaURL,
            targetBundleIDOverride: targetCanonicalID,
            keepExtensionsOverride: self.config.keepLiveContainerExtensions
        )

        if success {
            let finalID = lastSignedApp?.bundleID ?? targetCanonicalID
            let msg = """
            独立个人签名版《Gnoix》已安装到桌面。
            Bundle ID：\(finalID)

            请回到桌面打开新安装的《Gnoix》（确认正常后可删除旧跳板版），后续可直接 7 天续签。
            """
            return (true, msg)
        }

        return (false, rawMessage)
    }

    // MARK: - 官方 Apple 开发者协议通道签名 (基于 AppleAuthService + ZSignBridge 原生签名引擎)

    /// 7460（云端开发证书数量已达上限）的安全错误。
    /// 绝不自动吊销云端证书：那会连带让其它设备或已安装应用正在使用的 7 天签名立即失效，
    /// 改为把可执行的处置方式交给用户。
    nonisolated static func certificateQuotaExceededError() -> NSError {
        NSError(
            domain: "GnoixSigning",
            code: 7460,
            userInfo: [
                NSLocalizedDescriptionKey: "Apple ID 云端开发证书已达上限 (7460)。为避免影响其他设备或已装应用，Gnoix 不会自动吊销证书，请在「云端证书」列表中手动撤销旧证书后重试。"
            ]
        )
    }

    /// 把解压 / 签名 / 压缩等耗时操作移出主线程，避免卡住 UI，也降低后台任务被看门狗终止的风险。
    nonisolated private static func runOffMainActor<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await Task.detached(priority: .utility) {
            try work()
        }.value
    }

    public func signIPAWithOfficialChannel(
        ipaURL: URL,
        appName: String,
        originalBundleID: String,
        targetBundleIDOverride: String? = nil,
        keepExtensions: Bool? = nil,
        allowedExtensionNames: Set<String>? = nil
    ) async throws -> (signedAppURL: URL, signedIPAURL: URL) {
        self.cleanupTemporarySigningArtifacts()
        URLCache.shared.removeAllCachedResponses()
        let anisetteURL = self.config.anisetteServerURL
        
        self.progress = 0.40
        self.statusMessage = "正在通过 Apple 开发者接口申请签名证书..."
        self.logSigning(">>> [官方通道] 正在通过 Apple 官方开发者接口拉取/签发开发证书 (P12)...")
        var (p12Data, p12Password, tempP12URL) = try await AppleAuthService.shared.fetchOrCreateDevelopmentCertificateP12(
            password: "password",
            anisetteServerURL: anisetteURL
        )
        self.logSigning(">>> [官方通道] ✅ 成功获取开发者证书 P12 (大小: \(p12Data.count) 字节)")
        
        var (_, _, targetCertSHA1) = GnoixContainerManager.getP12CertificateInfo(p12Data: p12Data, password: p12Password)
        if let sha1 = targetCertSHA1 {
            self.logSigning(">>> [官方通道] 签名私钥证书 SHA1 指纹: \(sha1)")
        }
        
        // 关键核心：将用于本次签名的同源开发证书及密码即时同步保存至沙盒，确保沙盒免 JIT 切片签名与宿主 100% 同源！
        await MainActor.run {
            GnoixContainerManager.shared.saveJITLessCertificate(p12Data: p12Data, password: p12Password)
            GnoixContainerManager.shared.invalidateAllContainerSignatures()
        }
        
        self.progress = 0.52
        self.statusMessage = "正在向 Apple 申请《\(appName)》专属描述文件..."
        self.logSigning(">>> [官方通道] 正在向 Apple 开发者中心注册/获取《\(appName)》专属描述文件 (校验同源指纹)...")
        let hostRealID = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
        let isCanonicalHostOverride: Bool = {
            guard let ov = targetBundleIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !ov.isEmpty else { return false }
            let lower = ov.lowercased()
            return lower == "cn.oily.gnoix" || lower.hasPrefix("cn.oily.gnoix.")
        }()
        let isCloneWithOverride = (targetBundleIDOverride?.isEmpty == false) && !isCanonicalHostOverride
        let isHostApp = isCanonicalHostOverride || (!isCloneWithOverride && IPAParserService.isHostApplication(bundleID: originalBundleID, appName: appName, specificTeamID: currentEffectiveTeamID))
        let effectiveBundleIDToFetch = targetBundleIDOverride ?? (isHostApp ? hostRealID : originalBundleID)
        let enableAppGroups = self.config.enableAppGroupsOnSign
        let extractedAppGroups = enableAppGroups ? IPAParserService.shared.extractAppGroups(fromIPA: ipaURL) : []
        // P1: 提取原应用完整 entitlements（内嵌 profile + Mach-O 内嵌签名取并集），供能力补注册（P1-B）与签发后差异明示（P1-A）。
        // 提取不到（未签名包等）传 nil，表示「原 entitlements 未知」，不做补注册也不做差异提示。
        let extractedEntitlementsDict = IPAParserService.shared.extractEntitlements(fromIPA: ipaURL)
        let extractedOriginalEntitlements: [String: Any]? = extractedEntitlementsDict.isEmpty ? nil : extractedEntitlementsDict
        if isCloneWithOverride {
            self.logSigning(">>> [官方通道] ♻️ 正在复用已占用/指定的 Bundle ID 进行签名: \(targetBundleIDOverride!)")
        }
        if enableAppGroups {
            let desc = extractedAppGroups.isEmpty ? "自动创建/复用团队应用组" : "原包声明应用组: \(extractedAppGroups.joined(separator: ", "))"
            self.logSigning(">>> [官方通道] 🛡️ 已开启 App Group 权限注入 (\(desc))")
        } else {
            self.logSigning(">>> [官方通道] ℹ️ 已按用户设置关闭 App Group 自动注入")
        }
        var (profileData, actualBundleID): (Data, String)
        let profileFetchStart = Date()
        do {
            (profileData, actualBundleID) = try await AppleAuthService.shared.fetchLatestProfileWithStoredToken(
                bundleID: effectiveBundleIDToFetch,
                appName: appName,
                anisetteServerURL: anisetteURL,
                targetCertificateSHA1: targetCertSHA1,
                targetDeviceUDID: pairingFile?.udid,
                preserveExactBundleID: isCloneWithOverride,
                enableAppGroups: enableAppGroups,
                requestedAppGroups: extractedAppGroups,
                originalEntitlements: extractedOriginalEntitlements
            )
        } catch {
            let errMsg = error.localizedDescription
            if errMsg.contains("8210") || errMsg.contains("no current certificates") {
                self.logSigning(">>> ⚠️ Apple 服务端当前无可用开发证书 (8210)，正在强制向 Apple 申请签发全新开发证书...")
                (p12Data, p12Password, tempP12URL) = try await AppleAuthService.shared.fetchOrCreateDevelopmentCertificateP12(
                    password: "password",
                    anisetteServerURL: anisetteURL,
                    forceRefresh: true
                )
                let (_, _, newSHA1) = GnoixContainerManager.getP12CertificateInfo(p12Data: p12Data, password: p12Password)
                targetCertSHA1 = newSHA1
                await MainActor.run {
                    GnoixContainerManager.shared.saveJITLessCertificate(p12Data: p12Data, password: p12Password)
                    GnoixContainerManager.shared.invalidateAllContainerSignatures()
                }
                (profileData, actualBundleID) = try await AppleAuthService.shared.fetchLatestProfileWithStoredToken(
                    bundleID: effectiveBundleIDToFetch,
                    appName: appName,
                    anisetteServerURL: anisetteURL,
                    targetCertificateSHA1: targetCertSHA1,
                    targetDeviceUDID: pairingFile?.udid,
                    preserveExactBundleID: isCloneWithOverride,
                    enableAppGroups: enableAppGroups,
                    requestedAppGroups: extractedAppGroups,
                    originalEntitlements: extractedOriginalEntitlements
                )
                self.logSigning(">>> [官方通道] ✅ 全新开发者证书申请成功，已生成有效描述文件！")
            } else if isHostApp, let fallbackData = SigningEngine.shared.loadHostEmbeddedProvisionData() {
                self.logSigning(">>> 💡 宿主开发者接口暂未生成新条目 (\(error.localizedDescription))，自动复用当前宿主有效描述文件以保证覆盖安装...")
                profileData = fallbackData
                actualBundleID = hostRealID
            } else {
                throw error
            }
        }
        
        // 双重保险：校验拉取的描述文件中是否已注入本次签名的开发证书与真机设备
        if let targetSHA1 = targetCertSHA1, let altProfile = ALTProvisioningProfile(data: profileData) {
            let profileSHA1s = Set(altProfile.certificates.compactMap { cert -> String? in
                guard let data = cert.data else { return nil }
                return CryptoKit.Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined().lowercased()
            })
            let hasCert = profileSHA1s.contains(targetSHA1)
            let hasDevice = pairingFile?.udid.isEmpty == false ? altProfile.deviceIDs.contains { $0.caseInsensitiveCompare(pairingFile!.udid) == .orderedSame } : true
            
            if !hasCert || !hasDevice {
                self.logSigning(">>> ⚠️ 云端返回的描述文件证书或设备白名单未对齐 (证书有效: \(hasCert ? "是" : "否"), 设备已授权: \(hasDevice ? "是" : "否"))。正在强制生成全新开发证书并重建描述文件...")
                (p12Data, p12Password, tempP12URL) = try await AppleAuthService.shared.fetchOrCreateDevelopmentCertificateP12(
                    password: "password",
                    anisetteServerURL: anisetteURL,
                    forceRefresh: !hasCert
                )
                let (_, _, newTargetSHA1) = GnoixContainerManager.getP12CertificateInfo(p12Data: p12Data, password: p12Password)
                await MainActor.run {
                    GnoixContainerManager.shared.saveJITLessCertificate(p12Data: p12Data, password: p12Password)
                    GnoixContainerManager.shared.invalidateAllContainerSignatures()
                }
                (profileData, actualBundleID) = try await AppleAuthService.shared.fetchLatestProfileWithStoredToken(
                    bundleID: effectiveBundleIDToFetch,
                    appName: appName,
                    anisetteServerURL: anisetteURL,
                    targetCertificateSHA1: newTargetSHA1,
                    targetDeviceUDID: pairingFile?.udid,
                    preserveExactBundleID: isCloneWithOverride,
                    enableAppGroups: enableAppGroups,
                    requestedAppGroups: extractedAppGroups,
                    originalEntitlements: extractedOriginalEntitlements
                )
            }
        }
        
        // 核心安全校验：确保用于代码签名的 actualBundleID 与描述文件授权的 Bundle ID 100% 绝对一致！
        // 杜绝因大小写或条目不一致引发 0xe8008016 (The executable was signed with invalid entitlements)
        if isHostApp {
            // 宿主固定使用「cn.oily.Gnoix.<teamID>」这一规范 ID（AppleAuthService 已解析好主/备用 ID）。
            // 以描述文件实际授予的 App ID 为准，保证「描述文件 App ID == 代码签名 Bundle ID」，
            // 否则会出现 0xe8008016。
            if let hostProfile = ALTProvisioningProfile(data: profileData),
               !hostProfile.bundleIdentifier.contains("*"),
               !hostProfile.bundleIdentifier.isEmpty {
                // iOS installd 严格区分 Bundle ID 大小写（如 cn.oily.Gnoix.TEAM != cn.oily.gnoix.TEAM）
                if hostProfile.bundleIdentifier != hostRealID {
                    self.logSigning(">>> 🧭 宿主 Bundle ID 变更为 \(hostProfile.bundleIdentifier)（当前运行 ID: \(hostRealID)），正在自动将当前数据备份至共享 App Group 以便新实例无缝继承...")
                    _ = try? HostMigrationService.shared.exportBackup()
                }
                actualBundleID = hostProfile.bundleIdentifier
            } else {
                actualBundleID = hostRealID
            }
        } else if let altProfile = ALTProvisioningProfile(data: profileData) {
            let profileAppID = altProfile.bundleIdentifier
            if !profileAppID.contains("*") && !profileAppID.isEmpty {
                actualBundleID = profileAppID
            }
        }
        
        // 🛡️ 核心防覆盖校验：如果并非宿主 App，绝对不允许 actualBundleID 与宿主相同
        if !isHostApp {
            let cleanHost = IPAParserService.stripAllTeamIDSuffixes(from: hostRealID, specificTeamID: currentEffectiveTeamID).lowercased()
            let cleanOrig = IPAParserService.stripAllTeamIDSuffixes(from: originalBundleID, specificTeamID: currentEffectiveTeamID).lowercased()
            if actualBundleID.caseInsensitiveCompare(hostRealID) == .orderedSame || cleanOrig == cleanHost {
                // ⚠️ 隔离后缀必须是「确定性」的：以前每次都用 UUID 随机后缀，
                // 导致同一个 IPA 每重签一次就在苹果开发者中心新建一个 App ID，
                // 迅速烧光每周 10 个免费配额。这里改为基于原始 Bundle ID 的稳定哈希后缀，
                // 同一个应用永远得到同一个隔离 ID，第二次起直接复用，绝不再消耗配额。
                let stableSuffix = IPAParserService.stableShortSuffix(for: cleanOrig)
                actualBundleID = "\(cleanOrig).\(stableSuffix)"
                self.logSigning(">>> 🛡️ 安全防御：检测到第三方 IPA 描述文件与宿主 ID 冲突，已分配确定性隔离 Bundle ID: \(actualBundleID)（可重复复用，不占用新配额）")
            }
        }
        
        self.logSigning(">>> [官方通道] ✅ 成功获取描述文件，分配对齐 Bundle ID: \(actualBundleID)")
        // P1-A 消费旁路记录：把「原应用有、最终 profile 无」的能力清单写进签名控制台明示（只提示，不阻断签名）
        if let entitlementReport = AppleAuthService.shared.lastEntitlementLossReport,
           entitlementReport.recordedAt >= profileFetchStart,
           !entitlementReport.losses.isEmpty {
            self.logSigning(">>> ⚠️ [能力提示] 原应用声明的以下能力未包含在最终描述文件中，相关功能在重签后将不可用（多为免费账号/门户限制，签名本身不受影响）：")
            for loss in entitlementReport.losses {
                self.logSigning(">>> ⚠️    · \(loss)")
            }
        }
        if let altProfile = ALTProvisioningProfile(data: profileData) {
            let devs = altProfile.deviceIDs
            if let targetUDID = pairingFile?.udid, !targetUDID.isEmpty {
                let hasDevice = devs.contains { $0.caseInsensitiveCompare(targetUDID) == .orderedSame }
                if hasDevice {
                    self.logSigning(">>> [官方通道] ✅ 描述文件设备白名单校验通过 (当前真机 UDID 已授权，总授权设备数: \(devs.count))")
                } else {
                    self.logSigning(">>> [官方通道] ⚠️ 警告：描述文件设备白名单未包含当前真机 UDID: \(targetUDID) (已含设备数: \(devs.count))")
                }
            }
        }
        
        let fileManager = FileManager.default
        let tempDir = fileManager.temporaryDirectory.appendingPathComponent("official_sign_\(UUID().uuidString)")
        try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: nil)
        
        self.progress = 0.62
        self.statusMessage = "正在解压并准备应用 Mach-O 结构..."
        self.logSigning(">>> [官方通道] 正在解压 IPA 并准备 Mach-O 结构...")
        // 解压属于重 I/O，放到后台线程执行，避免主线程卡顿
        try await Self.runOffMainActor {
            try autoreleasepool {
                guard let archive = Archive(url: ipaURL, accessMode: .read) else {
                    throw NSError(domain: "OfficialSignError", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法解析源 IPA 压缩包"])
                }
                let fm = FileManager.default
                for entry in archive {
                    let destinationURL = tempDir.appendingPathComponent(entry.path)
                    try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: nil)
                    do {
                        _ = try archive.extract(entry, to: destinationURL, skipCRC32: true, allowUncontainedSymlinks: true)
                    } catch {
                        NSLog("[OfficialSign] 解压条目 %@ 警告: %@ (已容错继续)", entry.path, error.localizedDescription)
                    }
                }
            }
        }
        
        let payloadDir = tempDir.appendingPathComponent("Payload")
        let appDirs = try fileManager.contentsOfDirectory(at: payloadDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .filter { $0.pathExtension == "app" }
        guard let appURL = appDirs.first else {
            throw NSError(domain: "OfficialSignError", code: 2, userInfo: [NSLocalizedDescriptionKey: "IPA Payload 中未找到 .app 应用程序包"])
        }
        
        // 写入 embedded.mobileprovision
        let provisionURL = appURL.appendingPathComponent("embedded.mobileprovision")
        try profileData.write(to: provisionURL)
        
        // 核心安全优化：处理 PlugIns / Extensions
        // 苹果免费个人开发者账号每次仅签发 1 个主应用描述文件；
        // 若保留未配对 Profile 的普通 App Extension，iOS 桌面安装器必报 IXErrorDomain Code=8 或缺少对应描述文件拒绝安装！
        // 🌟 独家放行与多任务支持：若待签应用为 LiveContainer 且配置开启了 keepLiveContainerExtensions，
        // 则保留其 PlugIns 目录（包含 LiveProcess.appex 等），并为其每一个 appex 分配以 actualBundleID 为前缀的合法唯一标识符，
        // 向 Apple 官方开发者接口拉取专用的 7 天描述文件注入 embedded.mobileprovision！
        let plugInsURL = appURL.appendingPathComponent("PlugIns")
        let supportsMultitaskExtension = isHostApp
            || originalBundleID.lowercased().contains("livecontainer")
            || appName.lowercased().contains("livecontainer")
            || appURL.lastPathComponent.lowercased().contains("livecontainer")
            || originalBundleID.lowercased().contains("gnoix")
            || appName.lowercased().contains("gnoix")
            || appURL.lastPathComponent.lowercased().contains("gnoix")
        
        let shouldKeepExtensions: Bool = {
            if let allowedExtensionNames { return !allowedExtensionNames.isEmpty }
            if let explicit = keepExtensions { return explicit }
            return supportsMultitaskExtension && self.config.keepLiveContainerExtensions
        }()
        let keepAllUserExtensions = (keepExtensions == true) || (allowedExtensionNames != nil && !allowedExtensionNames!.isEmpty)

        if fileManager.fileExists(atPath: plugInsURL.path) {
            if shouldKeepExtensions {
                let isGnoixTarget = isHostApp
                    || appName.lowercased().contains("gnoix")
                    || originalBundleID.lowercased().contains("gnoix")
                let extProcessName = isGnoixTarget ? "Gnoix Process" : "LiveProcess"
                self.logSigning(keepAllUserExtensions
                    ? ">>> [官方通道] 🧩 用户选择保留扩展签名，开始逐个为 PlugIns 申请独立描述文件..."
                    : ">>> [官方通道] 🚀 检测到多任务宿主应用，已启用 \(extProcessName) 深度适配！")
                let extURLs = (try? fileManager.contentsOfDirectory(at: plugInsURL, includingPropertiesForKeys: nil, options: .skipsHiddenFiles))?
                    .filter { $0.pathExtension == "appex" } ?? []
                var usedExtBundleIDs = Set<String>()
                
                for extURL in extURLs {
                    let extName = extURL.deletingPathExtension().lastPathComponent
                    if let allowedExtensionNames {
                        let extFileName = extURL.lastPathComponent
                        let isAllowed = allowedExtensionNames.contains {
                            $0.caseInsensitiveCompare(extFileName) == .orderedSame ||
                            $0.caseInsensitiveCompare(extName) == .orderedSame
                        }
                        if !isAllowed {
                            self.logSigning(">>> [官方通道] 按用户选择移除扩展《\(extURL.lastPathComponent)》")
                            try? fileManager.removeItem(at: extURL)
                            continue
                        }
                    }
                    // 默认宿主续签模式保留多任务核心扩展（LiveProcess / GnoixProcess）与系统分享扩展（GnoixShareExtension）
                    let isCoreMultitaskExt = extName.caseInsensitiveCompare("LiveProcess") == .orderedSame ||
                        extName.caseInsensitiveCompare("GnoixProcess") == .orderedSame
                    let isGnoixShareExt = isGnoixTarget && extName.caseInsensitiveCompare("GnoixShareExtension") == .orderedSame
                    if !keepAllUserExtensions && !isCoreMultitaskExt && !isGnoixShareExt {
                        self.logSigning(">>> [官方通道] 移除非必要插件《\(extURL.lastPathComponent)》以保护 App ID 配额...")
                        try? fileManager.removeItem(at: extURL)
                        continue
                    }
                    
                    let extPlistURL = extURL.appendingPathComponent("Info.plist")
                    guard let extPlistData = try? Data(contentsOf: extPlistURL),
                          var extPlist = (try? PropertyListSerialization.propertyList(from: extPlistData, options: .mutableContainersAndLeaves, format: nil)) as? [String: Any] else {
                        continue
                    }
                    
                    let origExtID = extPlist["CFBundleIdentifier"] as? String ?? ""
                    let rawLastSuffix = origExtID.components(separatedBy: ".").last ?? ""
                    let extSuffix: String
                    if isGnoixTarget && (extName.caseInsensitiveCompare("LiveProcess") == .orderedSame || extName.caseInsensitiveCompare("GnoixProcess") == .orderedSame) {
                        extSuffix = "gnoixprocess"
                    } else if isGnoixTarget && extName.caseInsensitiveCompare("GnoixShareExtension") == .orderedSame {
                        extSuffix = "share"
                    } else if rawLastSuffix.isEmpty || rawLastSuffix.caseInsensitiveCompare("gnoixprocess") == .orderedSame {
                        // 第三方宿主或普通扩展自动使用自身扩展名
                        let sanitized = extName.filter { $0.isLetter || $0.isNumber || $0 == "-" }.lowercased()
                        extSuffix = sanitized.isEmpty ? "ext" : sanitized
                    } else {
                        extSuffix = rawLastSuffix
                    }
                    let extActualBundleID = "\(actualBundleID).\(extSuffix)"
                    
                    // 确保可执行文件具有执行权限
                    if let extExecutable = extPlist["CFBundleExecutable"] as? String {
                        let extExeURL = extURL.appendingPathComponent(extExecutable)
                        chmod(extExeURL.path, 0o755)
                    }
                    
                    // 为扩展向苹果开发者接口拉取专属描述文件（配额不足或无新条目时智能兜底）
                    let extDisplayName = isCoreMultitaskExt ? extProcessName : extName
                    let cacheFileTag = isCoreMultitaskExt ? "gnoixprocess" : extSuffix.lowercased()
                    self.logSigning(">>> [官方通道] 正在为 \(extDisplayName) 向 Apple 申请专属 7 天描述文件: \(extActualBundleID)...")
                    let extProvURL = extURL.appendingPathComponent("embedded.mobileprovision")
                    var finalExtBundleID: String?
                    do {
                        // 提取主应用实际绑定的 App Group 列表，确保子扩展（LiveProcess / GnoixProcess）与主应用 100% 共享相同 App Group
                        let mainAppGroups: [String] = {
                            if let p = ALTProvisioningProfile(data: profileData),
                               let groups = p.entitlements[.appGroups] as? [String],
                               !groups.isEmpty {
                                return groups
                            }
                            return extractedAppGroups
                        }()
                        let (extProfileData, resolvedExtID) = try await AppleAuthService.shared.fetchLatestProfileWithStoredToken(
                            bundleID: extActualBundleID,
                            appName: extDisplayName,
                            anisetteServerURL: anisetteURL,
                            targetCertificateSHA1: targetCertSHA1,
                            targetDeviceUDID: pairingFile?.udid,
                            preserveExactBundleID: !isCoreMultitaskExt,
                            enableAppGroups: isCoreMultitaskExt ? enableAppGroups : false,
                            requestedAppGroups: isCoreMultitaskExt ? mainAppGroups : []
                        )
                        var alignedExtID = resolvedExtID
                        if let altExtProfile = ALTProvisioningProfile(data: extProfileData) {
                            let profileAppID = altExtProfile.bundleIdentifier
                            if !profileAppID.contains("*") && !profileAppID.isEmpty {
                                alignedExtID = profileAppID
                            }
                        }
                        // 🛡️ 强制防「不再可用」与防重复扩展 ID 守卫：
                        // 1. 规范前缀：alignedExtID 以 actualBundleID + "." 为前缀（如 com.example.gnoix.xxxxxxxxxx.gnoixprocess / .share）
                        // 2. 三段式中置（历史规范）：应用ID + liveprocess/gnoixprocess + teamID（如 com.kdt.livecontainer.liveprocess.XXXXXXXXXX）
                        // 3. 严禁与已分配的其它 PlugIn Bundle ID 重复（否则 installd 直接报 IXErrorDomain Code=9 Duplicate plugin placeholder bundle IDs）
                        let lowerExt = alignedExtID.lowercased()
                        let lowerMain = actualBundleID.lowercased()
                        let isPrefixMatched = lowerExt.hasPrefix(lowerMain + ".")
                        let isThreePartMatched: Bool = {
                            guard isCoreMultitaskExt, lowerExt.contains("liveprocess") || lowerExt.contains("gnoixprocess") else { return false }
                            let tid = (currentEffectiveTeamID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            let baseMain: String
                            if !tid.isEmpty, lowerMain.hasSuffix("." + tid) {
                                baseMain = String(lowerMain.dropLast(tid.count + 1))
                            } else if !tid.isEmpty, let r = lowerMain.range(of: tid) {
                                var prefix = String(lowerMain[..<r.lowerBound])
                                if prefix.hasSuffix(".") { prefix.removeLast() }
                                baseMain = prefix.isEmpty ? lowerMain : prefix
                            } else {
                                baseMain = lowerMain
                            }
                            let hasBase = !baseMain.isEmpty && (lowerExt.hasPrefix(baseMain) || lowerExt.contains(baseMain))
                            let hasTeam = tid.isEmpty || lowerExt.contains(tid)
                            return hasBase && hasTeam
                        }()

                        guard (isPrefixMatched || isThreePartMatched), !usedExtBundleIDs.contains(lowerExt) else {
                            throw NSError(
                                domain: "GnoixSigning",
                                code: -409,
                                userInfo: [NSLocalizedDescriptionKey: "扩展描述文件(\(alignedExtID))与主应用(\(actualBundleID))不匹配或与其他扩展冲突，已阻止写入"]
                            )
                        }
                        try extProfileData.write(to: extProvURL)
                        // 按扩展独立标识持久化备份描述文件，下次离线或会话过期时可精准复用，绝不跨扩展串用
                        if isGnoixTarget, let docsDir = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first {
                            let cacheDir = docsDir.appendingPathComponent("CachedProfiles", isDirectory: true)
                            try? fileManager.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                            let tidTag = (currentEffectiveTeamID ?? "default").lowercased()
                            try? extProfileData.write(to: cacheDir.appendingPathComponent("\(cacheFileTag)_\(tidTag).mobileprovision"), options: .atomic)
                        }
                        finalExtBundleID = alignedExtID
                        usedExtBundleIDs.insert(lowerExt)
                        self.logSigning(">>> [官方通道] ✅ 成功为 \(extDisplayName) 写入独立 7 天描述文件 (BundleID: \(alignedExtID))！")
                    } catch {
                        // 若是 Gnoix 宿主自身重签/OTA 升级/本地覆盖安装，优先复用当前设备已有或本地缓存的同标识有效描述文件，严禁跨扩展串用导致重复 Bundle ID
                        var foundExistingProv: Data? = nil
                        var existingExtID: String = extActualBundleID
                        var candidateProvURLs: [URL] = []
                        if isGnoixTarget, let builtInPlugInsURL = Bundle.main.builtInPlugInsURL {
                            let builtInExts = (try? fileManager.contentsOfDirectory(at: builtInPlugInsURL, includingPropertiesForKeys: nil, options: .skipsHiddenFiles))?.filter { $0.pathExtension == "appex" } ?? []
                            candidateProvURLs.append(contentsOf: builtInExts.map { $0.appendingPathComponent("embedded.mobileprovision") })
                        }
                        if isGnoixTarget, let docsDir = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first {
                            let tidTag = (currentEffectiveTeamID ?? "default").lowercased()
                            candidateProvURLs.append(docsDir.appendingPathComponent("CachedProfiles/\(cacheFileTag)_\(tidTag).mobileprovision"))
                        }
                        for candProvURL in candidateProvURLs {
                            if let d = try? Data(contentsOf: candProvURL), let p = ALTProvisioningProfile(data: d) {
                                let candLowerID = p.bundleIdentifier.lowercased()
                                guard !candLowerID.isEmpty, !usedExtBundleIDs.contains(candLowerID) else { continue }
                                let isSameTeam: Bool
                                if let teamID = currentEffectiveTeamID, !teamID.isEmpty {
                                    isSameTeam = p.teamIdentifier.caseInsensitiveCompare(teamID) == .orderedSame
                                } else {
                                    isSameTeam = !p.teamIdentifier.isEmpty
                                }
                                let isExactMatch = p.bundleIdentifier.caseInsensitiveCompare(extActualBundleID) == .orderedSame
                                let isMultitaskExtProfile = isCoreMultitaskExt && IPAParserService.isMultitaskProcessExtension(p.bundleIdentifier, specificTeamID: currentEffectiveTeamID)
                                let notExpired = p.expirationDate > Date()
                                if notExpired && (isExactMatch || (isSameTeam && isMultitaskExtProfile)) {
                                    foundExistingProv = d
                                    if !p.bundleIdentifier.isEmpty && !p.bundleIdentifier.contains("*") {
                                        existingExtID = p.bundleIdentifier
                                    }
                                    break
                                }
                            }
                        }

                        if let foundExistingProv {
                            try? foundExistingProv.write(to: extProvURL)
                            finalExtBundleID = existingExtID
                            usedExtBundleIDs.insert(existingExtID.lowercased())
                            self.logSigning(">>> [官方通道] 💡 接口受限 (\(error.localizedDescription))，已自动复用宿主现有 \(extDisplayName) 描述文件保底签名！")
                        } else {
                            // 若免费 Apple ID 10 个 App ID 周配额耗尽，优雅剥离以保证主应用更新/安装不被卡死
                            self.logSigning(">>> [官方通道] ⚠️ 获取 \(extDisplayName) 描述文件失败 (\(error.localizedDescription))，已自动剥离保底安装主应用！")
                            try? fileManager.removeItem(at: extURL)
                        }
                    }

                    if let finalExtBundleID, fileManager.fileExists(atPath: extURL.path) {
                        extPlist["CFBundleIdentifier"] = finalExtBundleID
                        if let updatedExtData = try? PropertyListSerialization.data(fromPropertyList: extPlist, format: .xml, options: 0) {
                            try? updatedExtData.write(to: extPlistURL)
                        }
                    }
                }

                if ((try? fileManager.contentsOfDirectory(atPath: plugInsURL.path))?.isEmpty ?? false) {
                    try? fileManager.removeItem(at: plugInsURL)
                }
            } else {
                self.logSigning(">>> [官方通道] 检测到待签应用包含普通 PlugIns 扩展插件，正在剥离以符合 Apple ID 单描述文件规范并保护 3 个槽位配额...")
                try? fileManager.removeItem(at: plugInsURL)
            }
        }
        let extensionsURL = appURL.appendingPathComponent("Extensions")
        if fileManager.fileExists(atPath: extensionsURL.path) {
            try? fileManager.removeItem(at: extensionsURL)
        }
        
        // 更新 Info.plist 中的 Bundle Identifier
        let infoPlistURL = appURL.appendingPathComponent("Info.plist")
        if let infoData = try? Data(contentsOf: infoPlistURL),
           var infoPlist = try? PropertyListSerialization.propertyList(from: infoData, options: .mutableContainersAndLeaves, format: nil) as? [String: Any] {
            infoPlist["CFBundleIdentifier"] = actualBundleID
            if let newInfoData = try? PropertyListSerialization.data(fromPropertyList: infoPlist, format: .xml, options: 0) {
                try? newInfoData.write(to: infoPlistURL)
            }
        }
        
        // 递归清理主应用以及所有 Frameworks / dylib 目录下的旧代码签名与 DRM 痕迹 (深度对齐 SideStore ResignAppOperation)
        // 涉及整包遍历，同样放到后台线程
        try await Self.runOffMainActor {
            let fm = FileManager.default
            if let enumerator = fm.enumerator(at: appURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                var oldCodeSignatures: [URL] = []
                while let itemURL = enumerator.nextObject() as? URL {
                    if itemURL.lastPathComponent == "_CodeSignature" {
                        oldCodeSignatures.append(itemURL)
                    }
                }
                for sigURL in oldCodeSignatures {
                    try? fm.removeItem(at: sigURL)
                }
            }
            try? fm.removeItem(at: appURL.appendingPathComponent("_CodeSignature"))
            let scInfoURL = appURL.appendingPathComponent("SC_Info")
            if fm.fileExists(atPath: scInfoURL.path) {
                try? fm.removeItem(at: scInfoURL)
            }
        }
        
        // 执行端内原生 ZSign 签名
        self.progress = 0.75
        self.statusMessage = "正在调用原生引擎执行代码签名 (ZSign)..."
        self.logSigning(">>> [官方通道] 正在调用原生 Mach-O 引擎执行代码签名 (ZSign)...")
        do {
            // ZSign 是 CPU 密集的 Mach-O 重写，必须离开主线程
            try await Self.runOffMainActor {
                try ZSignBridge.signAppFolder(
                    appURL.path,
                    p12Path: tempP12URL.path,
                    password: p12Password,
                    provisionPath: provisionURL.path,
                    bundleId: actualBundleID
                )
            }
        } catch {
            throw NSError(domain: "OfficialSignError", code: 3, userInfo: [NSLocalizedDescriptionKey: "ZSign 原生签名执行失败: \(error.localizedDescription)"])
        }
        
        self.progress = 0.85
        self.statusMessage = "原生代码签名完成，正在重新打包已签名 IPA..."
        self.logSigning(">>> [官方通道] ✅ 端内原生 Mach-O 签名完成，正在重新打包已签名 IPA...")
        
        // 主动释放图片缓存与网络响应，为重新打包腾出宝贵的运行内存 (预防 70MB 极端内存下触发系统 OOM)
        URLCache.shared.removeAllCachedResponses()
        
        // 打包为输出 IPA
        let outputDir = SigningEngine.shared.getOutputIPADirectory()
        try? fileManager.createDirectory(at: outputDir, withIntermediateDirectories: true, attributes: nil)
        let cleanName = appName.replacingOccurrences(of: " ", with: "_")
        let outputIPAURL = outputDir.appendingPathComponent("\(cleanName)_signed.ipa")
        
        // 彻底清理旧文件避免写入锁或文件冲突 (os error 17)
        if fileManager.fileExists(atPath: outputIPAURL.path) {
            try? fileManager.removeItem(at: outputIPAURL)
            unlink(outputIPAURL.path)
        }
        
        do {
            try await Self.runOffMainActor {
                let fm = FileManager.default
                do {
                    try fm.zipItem(at: tempDir, to: outputIPAURL, shouldKeepParent: false)
                } catch {
                    NSLog("[OfficialSign] 首选打包方式受阻: %@，正在清理后二次重试...", error.localizedDescription)
                    try? fm.removeItem(at: outputIPAURL)
                    unlink(outputIPAURL.path)
                    try fm.zipItem(at: tempDir, to: outputIPAURL, shouldKeepParent: false)
                }
            }
        } catch {
            self.logSigning(">>> ⚠️ 重新打包 IPA 失败: \(error.localizedDescription)")
            throw error
        }
        
        guard fileManager.fileExists(atPath: outputIPAURL.path) else {
            throw NSError(domain: "OfficialSignError", code: 4, userInfo: [NSLocalizedDescriptionKey: "已签名 IPA 生成失败: 无法产出目标文件 \(outputIPAURL.lastPathComponent)"])
        }
        
        // 准备输出目录并持久化存储已签名 .app
        let signedAppsDir = FileManager.default.temporaryDirectory.appendingPathComponent("SignedApps", isDirectory: true)
        try? FileManager.default.createDirectory(at: signedAppsDir, withIntermediateDirectories: true, attributes: nil)
        let persistentAppURL = signedAppsDir.appendingPathComponent("\(UUID().uuidString)_\(appURL.lastPathComponent)")
        try await Self.runOffMainActor {
            let fm = FileManager.default
            try? fm.removeItem(at: persistentAppURL)
            do {
                try fm.copyItem(at: appURL, to: persistentAppURL)
            } catch {
                NSLog("[OfficialSign] 持久化 .app 复制警告: %@", error.localizedDescription)
            }
            try? fm.removeItem(at: tempDir)
        }
        
        self.logSigning(">>> [官方通道] 🎉 IPA 重新打包完成: \(outputIPAURL.lastPathComponent)")
        return (signedAppURL: persistentAppURL, signedIPAURL: outputIPAURL)
    }

    private func cleanupTemporarySigningArtifacts() {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
        if let items = try? fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) {
            let cutoff = Date().addingTimeInterval(-1800)
            for item in items {
                let name = item.lastPathComponent
                if name.hasPrefix("official_sign_") || name.hasPrefix("repack_") {
                    try? fm.removeItem(at: item)
                } else if name == "SignedApps" {
                    if let modDate = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, modDate < cutoff {
                        try? fm.removeItem(at: item)
                    }
                }
            }
        }
    }

}
