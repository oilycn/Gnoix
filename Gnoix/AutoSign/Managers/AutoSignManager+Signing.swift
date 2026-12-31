import Foundation
import SwiftUI
import ZIPFoundation
import CryptoKit
import GnoixPluginKit

@MainActor
extension AutoSignManager {
    /// 一键续签：为通过本软件安装的所有在管应用（宿主《Gnoix》+ 本软件已安装应用）全部执行 7 天续签
    /// 一键续签：为通过本软件安装的所有在管应用（宿主《Gnoix》+ 本软件已安装应用）全部执行 7 天续签
    public func runManualRenew() {
        ensureAccountsHydratedForBackgroundUse()
        guard !isProcessing else {
            certReuseRetrySuppressed = false
            alertMessage = "任务正在执行中，请稍候..."
            showingAlert = true
            return
        }
        let missingAllTickets: Bool = {
            if savedAppleAccounts.count >= 2 {
                return savedAppleAccounts.allSatisfy { !$0.hasGrandSlamTicket }
            }
            return shouldPromptReLoginForGrandSlamTicket
        }()
        if missingAllTickets {
            certReuseRetrySuppressed = false
            showingMissingGrandSlamTicketPrompt = true
            return
        }
        isProcessing = true
        Task {
            defer { self.certReuseRetrySuppressed = false }
            let accountSnapshot = self.captureScopedAccountSnapshot()
            defer {
                self.restoreScopedAccountSnapshot(accountSnapshot)
            }
            let operationStart = Date()
            statusMessage = "正在开始已安装应用全部续签..."
            
            var renewErrors: [String] = []
            var renewedCount = 0
            var renewedAccounts = Set<String>()
            var didUseBatchCellularGlitch = false
            
            // 1. 优先为本软件管理的所有活跃 Apple ID 7 天签名第三方应用依次执行续签（跳过休眠与独立 P12 通道应用）
            // 严格按归属账号分组排序以减少来回切号；（关键时序：宿主应用放在最后，防止覆盖安装宿主或系统触发刷新中断后续应用队列）
            let appsToRenew = sideloadedApps.filter {
                !$0.isHostApp && !$0.isInactive && signingRoute(for: $0) == .appleID
            }.sorted {
                let lhsOwner = (self.resolveRenewalOwner(for: $0).email ?? "\u{FFFF}").lowercased()
                let rhsOwner = (self.resolveRenewalOwner(for: $1).email ?? "\u{FFFF}").lowercased()
                return lhsOwner < rhsOwner
            }
            let hostApp = sideloadedApps.first(where: { $0.isHostApp })
            let shouldRenewHost = !SigningEngine.shared.isHostDistributionSigned
                && (hostApp.map { signingRoute(for: $0) == .appleID } ?? true)

            if appsToRenew.isEmpty && !shouldRenewHost {
                self.isProcessing = false
                self.progress = 1.0
                self.statusMessage = "当前均为独立/分发证书应用，无需执行 7 天续签。"
                return
            }

            // 若当前仅单账号且该账号存在无明确归属 Team 的应用，保留恰时 Team 选择交互
            let activeHasAmbiguousTeam = appsToRenew.contains { $0.teamID == nil && authoritativeTeamID(for: $0) == nil }
                || (shouldRenewHost && hostApp.map { authoritativeTeamID(for: $0) == nil } ?? false)
            if self.savedAppleAccounts.count <= 1 && activeHasAmbiguousTeam && self.hasAnyAppleIDRoutedApp {
                guard await self.ensureTeamSelectionForInteractiveUse() else {
                    self.isProcessing = false
                    self.progress = 0.0
                    let cancelMsg = "已取消签名 Team 选择，未执行续签"
                    self.statusMessage = cancelMsg
                    self.alertMessage = cancelMsg
                    self.showingAlert = true
                    return
                }
            }

            let totalTargets = appsToRenew.count + (shouldRenewHost ? 1 : 0)
            let useBatchCellularGlitch: Bool = {
                guard totalTargets >= 2,
                      let pairing = pairingFile, pairing.hasValidCredentials else {
                    return false
                }
                let directLockdownAvailable = pairing.hasLockdownCredentials && LoopbackVPNManager.shared.hasDirectLockdownChannel
                return CellularNetworkChecker.shared.isNoWiFi && !directLockdownAvailable
            }()

            if useBatchCellularGlitch, let activePairing = pairingFile {
                // 5G 断网卡点批量模式：联网一次性预下载全部描述文件 → 探测是否真需断网 → 最多只关 1 次蜂窝批量注入 → 再开 1 次蜂窝
                var prefetchedApps: [SideloadedApp] = []
                var prefetchedOwnerByBundle: [String: String] = [:]
                var hostPrefetched = false
                var hostOwnerEmail: String? = nil

                for app in appsToRenew {
                    let ownerEmail = self.resolveRenewalOwner(for: app).email?.lowercased()
                    self.statusMessage = "正在联网预下载《\(app.appName)》的描述文件..."
                    let subRes = await self.renewSingleAppInternal(app, phase: .preFetchOnly)
                    if !subRes.success {
                        renewErrors.append("《\(app.appName)》: \(subRes.message)")
                    } else {
                        prefetchedApps.append(app)
                        if let ownerEmail, !ownerEmail.isEmpty {
                            prefetchedOwnerByBundle[app.bundleID.lowercased()] = ownerEmail
                        }
                    }
                }

                if shouldRenewHost {
                    hostOwnerEmail = hostApp.flatMap { self.resolveRenewalOwner(for: $0).email?.lowercased() }
                    self.statusMessage = "正在联网预下载宿主应用《Gnoix》的描述文件..."
                    let hostRes = await performRenewInternal(force: true, phase: .preFetchOnly)
                    if !hostRes.success {
                        renewErrors.append("宿主应用《Gnoix》: \(hostRes.message)")
                    } else {
                        hostPrefetched = true
                    }
                }

                // 若预下载阶段触发云端证书 7460 预检拦截，优先转入证书复用决策弹窗，不再引导关闭蜂窝
                if !renewErrors.isEmpty, self.consumeCertReuseBlock(
                    since: operationStart,
                    context: .manualRenewAll,
                    fallbackMessage: renewErrors.joined(separator: "\n")
                ) {
                    self.isProcessing = false
                    self.progress = 1.0
                    self.statusMessage = "预下载过程中触发云端证书预检拦截，请在弹窗中处理后自动重试。"
                    return
                }

                let prefetchedCount = prefetchedApps.count + (hostPrefetched ? 1 : 0)
                if prefetchedCount > 0 {
                    var remainingApps = prefetchedApps
                    var remainingHost = hostPrefetched
                    var needsGlitchWait = LoopbackVPNManager.shared.assessInstallChannel(for: activePairing).isCellularGlitch
                    var abortedByInvalidHostID = false

                    if !needsGlitchWait {
                        // 回环 VPN 在 5G 下可能出现 10.7.0.1 TCP 看似可达但实际注入返回 early eof / refused：
                        // 先对首个预下载目标做 1 次静默直注尝试；成功则继续静默注完剩余全部（0 次断网），失败则转入单次断网窗口。
                        if let probeApp = remainingApps.first {
                            self.statusMessage = "正在尝试直连注入《\(probeApp.appName)》..."
                            let probeRes = await self.renewSingleAppInternal(probeApp, phase: .injectOnly)
                            if probeRes.success {
                                remainingApps.removeFirst()
                                renewedCount += 1
                                if let ownerEmail = prefetchedOwnerByBundle[probeApp.bundleID.lowercased()], !ownerEmail.isEmpty {
                                    renewedAccounts.insert(ownerEmail)
                                }
                            } else if probeRes.message.contains("InvalidHostID") || probeRes.message.contains("配对凭证已失效") {
                                renewErrors.append("《\(probeApp.appName)》: \(probeRes.message)")
                                abortedByInvalidHostID = true
                            } else {
                                needsGlitchWait = true
                            }
                        } else if remainingHost {
                            self.statusMessage = "正在尝试直连注入宿主应用《Gnoix》..."
                            let probeRes = await performRenewInternal(force: true, phase: .injectOnly)
                            if probeRes.success {
                                remainingHost = false
                                renewedCount += 1
                                if let hostOwnerEmail, !hostOwnerEmail.isEmpty {
                                    renewedAccounts.insert(hostOwnerEmail)
                                }
                            } else if probeRes.message.contains("InvalidHostID") || probeRes.message.contains("配对凭证已失效") {
                                renewErrors.append("宿主应用《Gnoix》: \(probeRes.message)")
                                abortedByInvalidHostID = true
                            } else {
                                needsGlitchWait = true
                            }
                        }
                    }

                    if !abortedByInvalidHostID {
                        let remainingCount = remainingApps.count + (remainingHost ? 1 : 0)
                        if needsGlitchWait && remainingCount > 0 {
                            self.cellularGlitchStep = .waitingForTurnOff
                            self.statusMessage = "已预下载 \(remainingCount) 个应用的描述文件，请下拉控制中心关闭「蜂窝网络」一次性完成注入..."
                            let didTurnOff = await CellularNetworkChecker.shared.waitForCellularToTurnOff(timeoutSeconds: 40.0)
                            let isGlitchActive = (self.cellularGlitchStep != .idle)

                            if !(didTurnOff && isGlitchActive) {
                                self.cellularGlitchStep = .idle
                                self.isProcessing = false
                                self.progress = 0.0
                                let cancelMsg = isGlitchActive
                                    ? "等待关闭蜂窝网络超时，已取消批量注入（预下载描述文件已保留）。"
                                    : "已取消 5G 断网批量注入。"
                                self.statusMessage = cancelMsg
                                self.alertMessage = cancelMsg
                                self.showingAlert = true
                                return
                            }

                            self.cellularGlitchStep = .capturingHandshake
                            didUseBatchCellularGlitch = true
                            self.statusMessage = "⚡️ 已检测到断网，正在一次性注入 \(remainingCount) 个应用的描述文件..."
                            try? await Task.sleep(nanoseconds: 800_000_000)
                            SideRemoteInstallerService.shared.disconnect()
                        }

                        for app in remainingApps {
                            self.statusMessage = "正在注入《\(app.appName)》..."
                            let subRes = await self.renewSingleAppInternal(app, phase: .injectOnly)
                            if !subRes.success {
                                renewErrors.append("《\(app.appName)》: \(subRes.message)")
                            } else {
                                renewedCount += 1
                                if let ownerEmail = prefetchedOwnerByBundle[app.bundleID.lowercased()], !ownerEmail.isEmpty {
                                    renewedAccounts.insert(ownerEmail)
                                }
                            }
                        }

                        if remainingHost {
                            self.statusMessage = "正在注入宿主应用《Gnoix》..."
                            let hostRes = await performRenewInternal(force: true, phase: .injectOnly)
                            if !hostRes.success {
                                renewErrors.append("宿主应用《Gnoix》: \(hostRes.message)")
                            } else {
                                renewedCount += 1
                                if let hostOwnerEmail, !hostOwnerEmail.isEmpty {
                                    renewedAccounts.insert(hostOwnerEmail)
                                }
                            }
                        }

                        if needsGlitchWait {
                            self.cellularGlitchStep = .idle
                        }
                    }
                }
            } else {
                for app in appsToRenew {
                    let ownerEmail = self.resolveRenewalOwner(for: app).email?.lowercased()
                    self.statusMessage = "正在为《\(app.appName)》执行续签..."
                    let subRes = await self.renewSingleAppInternal(app)
                    if !subRes.success {
                        renewErrors.append("《\(app.appName)》: \(subRes.message)")
                    } else {
                        renewedCount += 1
                        if let ownerEmail, !ownerEmail.isEmpty {
                            renewedAccounts.insert(ownerEmail)
                        }
                    }
                }
                
                // 2. 最终收尾：仅当宿主使用 Apple ID 7 天通道安装时为其执行续签
                if shouldRenewHost {
                    let hostOwnerEmail = hostApp.flatMap { self.resolveRenewalOwner(for: $0).email?.lowercased() }
                    self.statusMessage = "正在为宿主应用《Gnoix》执行最终续签..."
                    let hostRes = await performRenewInternal(force: true)
                    if !hostRes.success {
                        renewErrors.append("宿主应用《Gnoix》: \(hostRes.message)")
                    } else {
                        renewedCount += 1
                        if let hostOwnerEmail, !hostOwnerEmail.isEmpty {
                            renewedAccounts.insert(hostOwnerEmail)
                        }
                    }
                }
            }
            
            self.isProcessing = false
            self.progress = 1.0

            // 云端预检拦截（证书专题第 2 步）：本轮有子操作被预检拦截时转入证书复用决策弹窗，
            // 不弹聚合失败提示；聚合明细保留在状态文案中，决策完成（导入/吊销）后自动重跑全部续签
            if !renewErrors.isEmpty, self.consumeCertReuseBlock(
                since: operationStart,
                context: .manualRenewAll,
                fallbackMessage: renewErrors.joined(separator: "\n")
            ) {
                self.statusMessage = "已续签 \(renewedCount) 个应用，部分应用未完成:\n" + renewErrors.joined(separator: "\n") + "\n⏸ 其中证书获取被云端预检拦截，请在弹窗中处理后自动重试。"
                return
            }
            
            let multiAcctSuffix = renewedAccounts.count >= 2 ? "（覆盖 \(renewedAccounts.count) 个账号）" : ""
            if renewErrors.isEmpty {
                let msg = renewedCount > 1 ? "全部续签成功，共 \(renewedCount) 个应用已延长 7 天有效期\(multiAcctSuffix)。" : "《Gnoix》续签成功，有效期已延长 7 天。"
                self.statusMessage = msg
                // 全部续签成功以顶部气泡通知提示，不弹居中阻断弹窗
                let toastMsg = didUseBatchCellularGlitch ? "\(msg) 可重新开启蜂窝网络。" : msg
                GnoixToastCenter.shared.showSuccess(toastMsg, title: "续签成功")
                if self.config.sendNotificationOnComplete {
                    ShortcutsRouteHandler.shared.sendLocalNotification(
                        title: "应用续签成功",
                        body: msg
                    )
                }
            } else {
                let msg = "已续签 \(renewedCount) 个应用\(multiAcctSuffix)，部分应用未完成:\n" + renewErrors.joined(separator: "\n")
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
    
    /// 后台一键续签全部在管应用 (专供原生快捷指令 AppIntents / 自动化调用，静默刷新不跳转 App，完整支持多账号分组续签防串号)
    /// - Parameter manualForce: 手动强制（小组件一键续签等用户显式点击）：绕过续签阈值门禁，
    ///   未进入续签窗口的应用也全量续签；配对文件/VPN/Team 等前置门禁不绕过。
    ///   isManual 仅影响文案口径，不改变门禁行为，勿混用。
    public func renewAllManagedAppsInBackground(phase: RenewExecutionPhase = .full, isManual: Bool = false, manualForce: Bool = false) async -> (success: Bool, message: String, renewedCount: Int) {
        ensureAccountsHydratedForBackgroundUse()
        if isProcessing {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if isProcessing {
                return (false, isManual ? "当前有任务正在执行，请稍候..." : "后台续签跳过：当前有前台任务正在进行中", 0)
            }
        }
        
        // 核心前置门禁：仅当存在需要 Apple ID 7 天签名的应用时，要求配对文件与可用通道（纯 P12 应用不阻断）
        if phase != .preFetchOnly && hasAnyAppleIDRoutedApp {
            guard let pairing = pairingFile, pairing.hasValidCredentials else {
                return (false, isManual ? "未导入设备配对文件，请前往「容器 → 设置 → 设备配对凭证」导入。" : "后台续签未执行：未导入设备配对文件", 0)
            }
            let channel = LoopbackVPNManager.shared.assessInstallChannel(for: pairing)
            if !channel.ready {
                let allowOfflineInjectAttempt = (phase == .injectOnly && channel.loopbackDetected)
                if !allowOfflineInjectAttempt {
                    return (false, isManual ? channel.message : "后台续签未执行：\(channel.message)", 0)
                }
            }
            if !isManual && channel.isCellularGlitch {
                if phase == .injectOnly {
                    return (false, "蜂窝数据仍处于开启状态，无法完成离线注入：请在快捷指令中先「关闭蜂窝数据」并「等待 1 秒」后再执行第二步。", 0)
                }
                if phase == .full {
                    return (false, "当前为纯蜂窝网络（5G），后台无法直接回环握手：请改用快捷指令「免 Wi‑Fi 两段续签」（第一步预下载 → 关闭蜂窝 → 第二步注入 → 打开蜂窝），或连接 Wi‑Fi/热点自动续签。", 0)
                }
            }
        }
        
        let phaseTitle: String
        switch phase {
        case .full: phaseTitle = "全部已安装应用续签"
        case .preFetchOnly: phaseTitle = "第一步·联网预下载描述文件"
        case .injectOnly: phaseTitle = "第二步·离线卡点注入描述文件"
        }
        
        let accountSnapshot = captureScopedAccountSnapshot()
        isProcessing = true
        statusMessage = "快捷指令正在后台执行[\(phaseTitle)]..."
        defer {
            restoreScopedAccountSnapshot(accountSnapshot)
            isProcessing = false
        }
        
        var renewedCount = 0
        var renewedAccounts = Set<String>()
        var renewErrors: [String] = []
        // 未进入续签窗口而跳过的应用说明（不计入失败，也不计入 renewedCount）
        var skippedNotes: [String] = []
        
        // 1. 优先依次为本软件管理的所有活跃 Apple ID 7 天签名第三方应用执行续签（按归属账号分组，跳过休眠与独立 P12 应用）
        let appsToRenew = sideloadedApps.filter {
            !$0.isHostApp && !$0.isInactive && self.signingRoute(for: $0) == .appleID
        }
        let hostApp = sideloadedApps.first(where: { $0.isHostApp })
        let shouldRenewHost = !SigningEngine.shared.isHostDistributionSigned
            && (hostApp.map { self.signingRoute(for: $0) == .appleID } ?? true)

        if appsToRenew.isEmpty && !shouldRenewHost {
            progress = 1.0
            statusMessage = "当前均为独立/分发证书应用，无需执行 7 天续签。"
            return (true, "当前均为独立/分发证书应用，无需执行 7 天续签。", 0)
        }
        
        // 按归属账号严格分组；无法确定归属的应用直接记入失败并跳过，绝不借用其它账号续签浪费配额
        var groupedApps: [String: [(app: SideloadedApp, expectedTeamID: String?)]] = [:]
        var accountOrder: [String] = []
        var accountDisplayEmail: [String: String] = [:]
        var ambiguousTeamBlockedAccounts = Set<String>()
        var teamCheckDoneAccounts = Set<String>()
        
        for app in appsToRenew {
            // 阈值门禁（仅完整续签阶段）
            if phase == .full && !manualForce && config.renewThresholdDays > 0 && !app.needsReinstall && app.daysRemaining > config.renewThresholdDays {
                skippedNotes.append("《\(app.appName)》未到期跳过（剩余 \(app.daysRemaining) 天 > 阈值 \(config.renewThresholdDays) 天）")
                continue
            }
            if phase == .injectOnly {
                let key = "__offline__"
                if !accountOrder.contains(key) { accountOrder.append(key) }
                groupedApps[key, default: []].append((app: app, expectedTeamID: authoritativeTeamID(for: app)))
                continue
            }
            let owner = resolveRenewalOwner(for: app)
            if let block = owner.blockReason {
                renewErrors.append("《\(app.appName)》: \(block)")
                continue
            }
            guard let email = owner.email, !email.isEmpty else {
                renewErrors.append("《\(app.appName)》: 无法确定归属 Apple ID，已跳过以防浪费配额。")
                continue
            }
            let key = email.lowercased()
            if !accountOrder.contains(key) {
                accountOrder.append(key)
                accountDisplayEmail[key] = email
            }
            groupedApps[key, default: []].append((app: app, expectedTeamID: owner.expectedTeamID))
        }
        
        for acctKey in accountOrder {
            let items = groupedApps[acctKey] ?? []
            if phase != .injectOnly, let acctEmail = accountDisplayEmail[acctKey] {
                if config.appleID.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(acctEmail) != .orderedSame {
                    guard switchActiveAppleAccount(email: acctEmail, silent: true, persistConfig: false) else {
                        for entry in items {
                            renewErrors.append("《\(entry.app.appName)》: 无法切换至归属账号 \(acctEmail)，已跳过。")
                        }
                        continue
                    }
                }
                // 仅当该账号下存在 expectedTeamID == nil 的应用且尚未选定记忆 Team 时，按账号独立执行多 Team 检查
                let needsTeamCheck = items.contains { $0.expectedTeamID == nil }
                if needsTeamCheck && !teamCheckDoneAccounts.contains(acctKey) && rememberedTeamIDForCurrentAccount == nil {
                    teamCheckDoneAccounts.insert(acctKey)
                    let teamFetch: Result<[ALTTeam], Error> = await withCheckedContinuation { continuation in
                        AppleAuthService.shared.fetchAvailableTeams { result in
                            continuation.resume(returning: result)
                        }
                    }
                    if case .success(let teams) = teamFetch, teams.count > 1 {
                        let slotTeamID = lastUsedTeamIDFromSlot
                        let slotHit = slotTeamID.map { slot in
                            teams.contains(where: { $0.identifier.trimmingCharacters(in: .whitespacesAndNewlines) == slot })
                        } ?? false
                        if !slotHit {
                            ambiguousTeamBlockedAccounts.insert(acctKey)
                        }
                    }
                }
            }
            for entry in items {
                if entry.expectedTeamID == nil && ambiguousTeamBlockedAccounts.contains(acctKey) {
                    let acctLabel = accountDisplayEmail[acctKey] ?? acctKey
                    renewErrors.append("《\(entry.app.appName)》: 账号 \(acctLabel) 下有多个开发者 Team 且尚未选定，已跳过。")
                    continue
                }
                statusMessage = "快捷指令正在后台为《\(entry.app.appName)》执行[\(phaseTitle)]..."
                let subRes = await renewSingleAppInternal(entry.app, phase: phase)
                if subRes.success {
                    renewedCount += 1
                    if let email = accountDisplayEmail[acctKey] {
                        renewedAccounts.insert(email.lowercased())
                    }
                } else {
                    renewErrors.append("《\(entry.app.appName)》: \(subRes.message)")
                }
            }
        }
        
        // 2. 关键时序优化：宿主应用《Gnoix》放在队列最后执行（分发证书/独立 P12 宿主无需 7 天续签）
        if shouldRenewHost {
            let effectiveHostApp = hostApp ?? SideloadedApp(
                bundleID: Bundle.main.bundleIdentifier ?? config.targetBundleID,
                appName: "Gnoix",
                version: (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0",
                isHostApp: true,
                installedDate: Date(),
                expirationDate: Date().addingTimeInterval(7 * 86400)
            )
            let hostOwner = (phase == .injectOnly) ? (email: nil, expectedTeamID: authoritativeTeamID(for: effectiveHostApp), blockReason: nil) : resolveRenewalOwner(for: effectiveHostApp)
            var skipHostForAmbiguousTeam = false
            if phase != .injectOnly, let block = hostOwner.blockReason {
                renewErrors.append("宿主应用《Gnoix》: \(block)")
                skipHostForAmbiguousTeam = true
            } else if phase != .injectOnly, let hostEmail = hostOwner.email, !hostEmail.isEmpty, hostOwner.expectedTeamID == nil {
                let hKey = hostEmail.lowercased()
                if config.appleID.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(hostEmail) != .orderedSame {
                    if !switchActiveAppleAccount(email: hostEmail, silent: true, persistConfig: false) {
                        renewErrors.append("宿主应用《Gnoix》: 无法切换至归属账号 \(hostEmail)，已跳过。")
                        skipHostForAmbiguousTeam = true
                    }
                }
                if !skipHostForAmbiguousTeam && !teamCheckDoneAccounts.contains(hKey) && rememberedTeamIDForCurrentAccount == nil {
                    teamCheckDoneAccounts.insert(hKey)
                    let teamFetch: Result<[ALTTeam], Error> = await withCheckedContinuation { continuation in
                        AppleAuthService.shared.fetchAvailableTeams { result in
                            continuation.resume(returning: result)
                        }
                    }
                    if case .success(let teams) = teamFetch, teams.count > 1 {
                        let slotTeamID = lastUsedTeamIDFromSlot
                        let slotHit = slotTeamID.map { slot in
                            teams.contains(where: { $0.identifier.trimmingCharacters(in: .whitespacesAndNewlines) == slot })
                        } ?? false
                        if !slotHit {
                            ambiguousTeamBlockedAccounts.insert(hKey)
                        }
                    }
                }
                if ambiguousTeamBlockedAccounts.contains(hKey) {
                    renewErrors.append("宿主应用《Gnoix》: 账号 \(hostEmail) 下有多个开发者 Team 且尚未选定，已跳过。")
                    skipHostForAmbiguousTeam = true
                }
            }
            if !skipHostForAmbiguousTeam {
                statusMessage = "快捷指令正在后台为宿主应用《Gnoix》执行[\(phaseTitle)]..."
                let hostRes = await performRenewInternal(force: phase != .full || manualForce, phase: phase)
                if hostRes.success {
                    if hostRes.message.contains("跳过续签") {
                        skippedNotes.append("宿主应用《Gnoix》: \(hostRes.message)")
                    } else {
                        renewedCount += 1
                        if let hostEmail = hostOwner.email, !hostEmail.isEmpty {
                            renewedAccounts.insert(hostEmail.lowercased())
                        }
                    }
                } else {
                    renewErrors.append("宿主应用《Gnoix》: \(hostRes.message)")
                }
            }
        }
        
        progress = 1.0
        let multiAcctSuffix = renewedAccounts.count >= 2 ? "（覆盖 \(renewedAccounts.count) 个账号）" : ""
        
        if renewErrors.isEmpty {
            let okMsg: String
            switch phase {
            case .full:
                if renewedCount == 0 && !skippedNotes.isEmpty {
                    okMsg = isManual
                        ? "检查完成：所有在管应用均未进入续签窗口（阈值 \(config.renewThresholdDays) 天），本次无需续签。"
                        : "后台检查完成：所有在管应用均未进入续签窗口（阈值 \(config.renewThresholdDays) 天），本次无需续签。"
                } else if renewedCount > 1 {
                    okMsg = isManual
                        ? "全部续签成功，共 \(renewedCount) 个应用已延长 7 天有效期\(multiAcctSuffix)。"
                        : "后台全部续签成功，共 \(renewedCount) 个应用已延长 7 天有效期\(multiAcctSuffix)。"
                } else if !shouldRenewHost {
                    okMsg = isManual
                        ? "续签完成，共 \(renewedCount) 个应用已延长 7 天有效期\(multiAcctSuffix)。"
                        : "后台续签完成，共 \(renewedCount) 个应用已延长 7 天有效期\(multiAcctSuffix)。"
                } else {
                    okMsg = isManual
                        ? "《Gnoix》续签成功，有效期已延长 7 天。"
                        : "后台续签成功，《Gnoix》有效期已延长 7 天。"
                }
            case .preFetchOnly:
                okMsg = isManual
                    ? "已预下载 \(renewedCount) 个应用的 7 天描述文件\(multiAcctSuffix)，请关闭蜂窝数据后执行第二步。"
                    : "快捷指令已预下载 \(renewedCount) 个应用的 7 天描述文件\(multiAcctSuffix)，请关闭蜂窝数据后继续执行第二步。"
            case .injectOnly:
                okMsg = isManual
                    ? "已将 7 天描述文件注入 \(renewedCount) 个应用\(multiAcctSuffix)。"
                    : "快捷指令已将 7 天描述文件注入 \(renewedCount) 个应用\(multiAcctSuffix)。"
            }
            let finalOkMsg = skippedNotes.isEmpty ? okMsg : okMsg + "\n未到期跳过 \(skippedNotes.count) 个应用：\n" + skippedNotes.joined(separator: "\n")
            statusMessage = finalOkMsg
            if config.sendNotificationOnComplete {
                ShortcutsRouteHandler.shared.sendLocalNotification(
                    title: phase == .preFetchOnly ? "预下载描述文件完成" : (phase == .injectOnly ? "趁隙注入完成" : "后台续签完成"),
                    body: finalOkMsg
                )
            }
            return (true, finalOkMsg, renewedCount)
        } else {
            let partialMsg = "[\(phaseTitle)] 已处理 \(renewedCount) 个应用\(multiAcctSuffix)，部分应用失败:\n" + renewErrors.joined(separator: "\n")
                + (skippedNotes.isEmpty ? "" : "\n未到期跳过 \(skippedNotes.count) 个应用：\n" + skippedNotes.joined(separator: "\n"))
            statusMessage = partialMsg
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
        skipWaitForNetworkRestore: Bool,
        allowInteractiveGlitchPrompt: Bool = true
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            try await SideRemoteInstallerService.shared.installProvisioningProfile(
                profileData: profileData,
                pairing: pairing,
                skipWaitForNetworkRestore: skipWaitForNetworkRestore,
                allowInteractiveGlitchPrompt: allowInteractiveGlitchPrompt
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
        let accountSnapshot = captureScopedAccountSnapshot()
        // 立即进入处理中状态：覆盖下方 Team 选择等待窗口，防止用户中途切号后被快照恢复覆盖
        isProcessing = true
        defer {
            restoreScopedAccountSnapshot(accountSnapshot)
            if isProcessing {
                isProcessing = false
            }
        }
        // 恰时 Team 选择：单账号按需询问；多账号模式下仅当宿主归属 Team 无法确定时才提示
        let hostApp = sideloadedApps.first(where: { $0.isHostApp })
        let hostTeamKnown = hostApp.map { authoritativeTeamID(for: $0) != nil } ?? false
        if hasAnyAppleIDRoutedApp && (savedAppleAccounts.count < 2 || !hostTeamKnown) {
            guard await ensureTeamSelectionForInteractiveUse() else {
                return (false, "已取消签名 Team 选择，未执行续签")
            }
        }
        let operationStart = Date()
        let res = await performRenewInternal(force: force)
        isProcessing = false
        // 云端预检拦截（证书专题第 2 步）：转入证书复用决策弹窗，不显示普通失败文案
        if !res.success, consumeCertReuseBlock(
            since: operationStart,
            context: .performRenew(force: force),
            fallbackMessage: res.message
        ) {
            return res
        }
        await MainActor.run {
            self.alertMessage = res.message
            self.showingAlert = true
        }
        return res
    }
    
    func performRenewInternal(force: Bool = false, phase: RenewExecutionPhase = .full) async -> (success: Bool, message: String) {
        // 1. 检查是否满足续签阈值 (仅在 full 模式且非强制时检查阈值；宿主统一以宿主自身描述文件剩余天数为准，避免被导入的独立 P12 遮蔽)
        if phase == .full {
            refreshCertInfo()
            let hostCert = SigningEngine.shared.inspectHostEmbeddedCertificate() ?? certInfo
            if !force && config.renewThresholdDays > 0 && hostCert.expirationDate != nil && hostCert.daysRemaining > config.renewThresholdDays {
                let msg = "证书仍在有效期内 (剩余 \(hostCert.daysRemaining) 天 > 阈值 \(config.renewThresholdDays) 天)，跳过续签"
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
    
    /// 同步轻刷新宿主描述文件以对齐新旧证书（同 Team 免重签宿主，仅通过 misagent 注入同时包含新旧证书的 7 天描述文件）
    @MainActor
    public func lightweightSyncHostProfileForCertMatch(
        targetCertSHA1: String? = nil
    ) async -> (success: Bool, matchedBoth: Bool, message: String) {
        guard isLoggedInApple, !config.appleID.isEmpty else {
            return (false, false, "请先登录 Apple ID 后再执行轻同步。")
        }
        guard !isAdHocDirectSignMode else {
            return (false, false, "当前为分发证书直签模式，无需执行 Apple ID 描述文件轻同步。")
        }
        guard let pairing = pairingFile, pairing.hasValidCredentials else {
            return (false, false, "尚未导入有效设备配对文件，请先前往「容器 → 设置 → 设备配对凭证」导入配对文件。")
        }

        let (hostTeamID, _, _) = GnoixContainerManager.getHostProvisioningProfileDetails()
        let p12TeamID: String? = {
            if let data = UserDefaults.standard.data(forKey: "LCCertificateData"), data.count > 500 {
                let kcPass = GnoixContainerManager.loadJITLessCertificatePassword()
                let pass = kcPass.isEmpty ? (UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? "") : kcPass
                return GnoixContainerManager.getP12CertificateInfo(p12Data: data, password: pass).teamId
            }
            return nil
        }()
        if let hTeam = hostTeamID?.trimmingCharacters(in: .whitespacesAndNewlines), !hTeam.isEmpty,
           let pTeam = p12TeamID?.trimmingCharacters(in: .whitespacesAndNewlines), !pTeam.isEmpty,
           hTeam.caseInsensitiveCompare(pTeam) != .orderedSame {
            return (false, false, "宿主与当前登录账号不属于同一 Team，请使用「重签宿主 App」完成对齐。")
        }

        // 仅从宿主 Bundle 原生 embedded.mobileprovision 提取当前二进制所绑定的原签名证书 SHA1
        let origHostSHA1s: Set<String> = {
            let candidates: [URL] = [
                Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
                Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
            ].compactMap { $0 }
            guard let url = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
                  let data = try? Data(contentsOf: url),
                  let profile = ALTProvisioningProfile(data: data) else {
                return []
            }
            return Set(profile.certificates.compactMap { cert -> String? in
                guard let certData = cert.data else { return nil }
                return CryptoKit.Insecure.SHA1.hash(data: certData).map { String(format: "%02x", $0) }.joined().lowercased()
            })
        }()

        let targetSHA1Normalized = (targetCertSHA1 ?? effectiveSigningCertSHA1)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
        guard !targetSHA1Normalized.isEmpty else {
            return (false, false, "当前沙盒尚未保存可用的免 JIT 证书。")
        }

        let hostBundleID = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
        do {
            NSLog("[AutoSignManager] ⚡️ 尝试宿主描述文件轻同步 (BundleID: %@, 目标 SHA1: %@)...", hostBundleID, targetSHA1Normalized.uppercased())
            let (profileData, _) = try await AppleAuthService.shared.fetchLatestProfileWithStoredToken(
                bundleID: hostBundleID,
                appName: "Gnoix",
                anisetteServerURL: config.anisetteServerURL,
                targetCertificateSHA1: targetSHA1Normalized,
                targetDeviceUDID: pairing.udid,
                preserveExactBundleID: false,
                enableAppGroups: false,
                forceCanonicalHostID: false
            )
            guard let newProfile = ALTProvisioningProfile(data: profileData) else {
                return (false, false, "无法解析云端返回的描述文件，请执行「重签宿主 App」。")
            }
            let newSHA1s = Set(newProfile.certificates.compactMap { cert -> String? in
                guard let certData = cert.data else { return nil }
                return CryptoKit.Insecure.SHA1.hash(data: certData).map { String(format: "%02x", $0) }.joined().lowercased()
            })

            let hasOrigHost = origHostSHA1s.isEmpty || !origHostSHA1s.isDisjoint(with: newSHA1s)
            guard hasOrigHost else {
                return (false, false, "宿主原签名证书已被撤销，无法仅靠刷新描述文件对齐，请执行「重签宿主 App」。")
            }
            let hasP12 = newSHA1s.contains(targetSHA1Normalized)
            guard hasP12 else {
                return (false, false, "云端新描述文件暂未包含当前沙盒证书，请执行「重签宿主 App」。")
            }

            try await injectProfileOffMain(
                profileData,
                pairing: pairing,
                skipWaitForNetworkRestore: true
            )

            // 落盘至 ProvisioningProfiles/Gnoix_latest.mobileprovision，供诊断与续签立即识别
            if let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let profilesDir = docsDir.appendingPathComponent("ProvisioningProfiles", isDirectory: true)
                try? FileManager.default.createDirectory(at: profilesDir, withIntermediateDirectories: true)
                let savedURL = profilesDir.appendingPathComponent("Gnoix_latest.mobileprovision")
                try? profileData.write(to: savedURL, options: [.atomic])
            }

            if let idx = sideloadedApps.firstIndex(where: { $0.isHostApp }) {
                sideloadedApps[idx].expirationDate = newProfile.expirationDate
                sideloadedApps[idx].signedCertSHA1 = targetSHA1Normalized.uppercased()
                sideloadedApps[idx].needsReinstall = false
                saveSideloadedApps()
            }

            GnoixContainerManager.invalidateDiagnosisCache()
            GnoixContainerManager.ensureMainCertificateStoreHealed()
            GnoixContainerManager.shared.invalidateAllContainerSignatures()
            refreshCertInfo()

            NSLog("[AutoSignManager] 🎉 宿主描述文件轻同步成功！新描述文件已同时包含宿主原证书与沙盒免 JIT 证书（免重签宿主）")
            return (true, true, "已将新证书纳入宿主描述文件（免重签宿主），沙盒与插件已可直接使用。")
        } catch {
            NSLog("[AutoSignManager] ⚠️ 宿主描述文件轻同步未完成: %@", error.localizedDescription)
            return (false, false, "轻同步宿主描述文件失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 续签与重签智能决策 (对齐 SideStore 机制)
    
    /// 当前**实际用于签名**的证书指纹（即容器/第三方 App 真正使用的那张证书）。
    /// checkRenewalAction 的判定源必须与“重签后回写”的指纹完全一致，
    /// 否则会出现：同步证书 → 显示需覆盖 → 重签安装 → 仍显示需覆盖 → 再装一次 的死循环。
    public var effectiveSigningCertSHA1: String {
        if let data = UserDefaults.standard.data(forKey: "LCCertificateData"), data.count > 500 {
            let stored = GnoixContainerManager.loadJITLessCertificatePassword()
            let pass = stored.isEmpty ? (UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? "") : stored
            let (_, _, sha1) = GnoixContainerManager.getP12CertificateInfo(p12Data: data, password: pass)
            if let sha1, !sha1.isEmpty {
                return sha1.uppercased().replacingOccurrences(of: ":", with: "").replacingOccurrences(of: " ", with: "")
            }
        }
        return (certInfo.fingerprint ?? "").uppercased().replacingOccurrences(of: ":", with: "").replacingOccurrences(of: " ", with: "")
    }

    private func normalizedSHA1(_ raw: String?) -> String {
        (raw ?? "").uppercased().replacingOccurrences(of: ":", with: "").replacingOccurrences(of: " ", with: "")
    }

    /// 按账号 / Team 获取对应的签名证书 SHA1，避免多账号下把宿主的 LCCertificateData 误算到第二个账号头上
    public func effectiveSigningCertSHA1(forEmail email: String?, teamID: String?) -> String {
        let trimmedEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedEmail.isEmpty,
           let cached = AppleAccountStore.shared.cachedP12(forEmail: trimmedEmail),
           let sha1 = cached.sha1, !sha1.isEmpty {
            return normalizedSHA1(sha1)
        }
        let trimmedTeam = teamID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedTeam.isEmpty,
           let sha1 = AppleAccountStore.shared.record(forTeamID: trimmedTeam)?.cachedP12SHA1,
           !sha1.isEmpty {
            return normalizedSHA1(sha1)
        }
        // 仅在单账号/无明确 Team 或 LCCertificateData 的 Team 确实匹配目标 Team 时才回落主存储 P12
        if let data = UserDefaults.standard.data(forKey: "LCCertificateData"), data.count > 500 {
            let stored = GnoixContainerManager.loadJITLessCertificatePassword()
            let pass = stored.isEmpty ? (UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? "") : stored
            let info = GnoixContainerManager.getP12CertificateInfo(p12Data: data, password: pass)
            let p12Team = info.teamId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let teamMatches: Bool = {
                if trimmedTeam.isEmpty { return savedAppleAccounts.count <= 1 }
                return !p12Team.isEmpty && p12Team.caseInsensitiveCompare(trimmedTeam) == .orderedSame
            }()
            if teamMatches, let sha1 = info.certSHA1, !sha1.isEmpty {
                return normalizedSHA1(sha1)
            }
        }
        if trimmedTeam.isEmpty && savedAppleAccounts.count <= 1 {
            return normalizedSHA1(certInfo.fingerprint)
        }
        return ""
    }

    public func effectiveSigningCertSHA1(for app: SideloadedApp) -> String {
        if signingRoute(for: app) == .customCertificate {
            return normalizedSHA1(SigningEngine.shared.getCustomCertificateInfo()?.fingerprint ?? certInfo.fingerprint)
        }
        let authTeam = authoritativeTeamID(for: app)
        let ownerEmail = resolveOwningAccountEmail(for: app) ?? app.signedAppleID
        return effectiveSigningCertSHA1(forEmail: ownerEmail, teamID: authTeam)
    }

    /// 解析每张云端证书 SHA-1 在本机关联的应用列表（参考 BariStore）：
    /// 结合宿主描述文件、已管应用记录与真机 misagent 描述文件（2s 超时保护，不卡弹窗）。
    public func resolveRelatedAppsByCertSHA1(forTeamID targetTeamID: String? = nil) async -> [String: [String]] {
        let normalizedTeam = targetTeamID?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        var map: [String: [String]] = [:]

        func appendApp(_ name: String, toSHA1 rawSHA1: String) {
            let key = rawSHA1.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: ":", with: "")
                .replacingOccurrences(of: " ", with: "")
                .lowercased()
            let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !cleanName.isEmpty else { return }
            if map[key]?.contains(cleanName) != true {
                map[key, default: []].append(cleanName)
            }
        }

        // 1. 宿主自身内置描述文件（瞬时本地读取）
        let (hostTeam, _, hostSHA1s) = GnoixContainerManager.getHostProvisioningProfileInfo()
        let hostTeamNorm = (hostTeam ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if normalizedTeam.isEmpty || hostTeamNorm.isEmpty || hostTeamNorm == normalizedTeam {
            for sha in hostSHA1s {
                appendApp("Gnoix (本机宿主)", toSHA1: sha)
            }
        }

        // 2. Gnoix 已管理的应用记录
        for app in sideloadedApps {
            guard signingRoute(for: app) == .appleID,
                  let sha = app.signedCertSHA1, !sha.isEmpty else { continue }
            if !normalizedTeam.isEmpty, let appTeam = authoritativeTeamID(for: app),
               appTeam.caseInsensitiveCompare(normalizedTeam) != .orderedSame {
                continue
            }
            appendApp(app.isHostApp ? "Gnoix (本机宿主)" : app.appName, toSHA1: sha)
        }

        // 3. 真机 misagent 已安装描述文件（可识别 iloader / SideStore / 其它工具签的 App）
        if let pairing = pairingFile, pairing.hasValidCredentials,
           LoopbackVPNManager.shared.assessInstallChannel(for: pairing).ready {
            let profiles: [Data] = await withTaskGroup(of: [Data]?.self) { group in
                group.addTask {
                    try? await SideRemoteInstallerService.shared.fetchInstalledProfiles(pairing: pairing)
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    return nil
                }
                for await res in group {
                    group.cancelAll()
                    if let res { return res }
                    break
                }
                return []
            }

            let now = Date()
            let ignoredExtSuffixes = [".widget", ".share", ".liveprocess", ".gnoixprocess", ".launchappextension", ".shareextension"]
            for data in profiles {
                guard let meta = SigningEngine.parseProvisionMetadata(from: data) else { continue }
                if let exp = meta.expirationDate, exp < now { continue }
                if !normalizedTeam.isEmpty && !meta.teamID.isEmpty && meta.teamID.caseInsensitiveCompare(normalizedTeam) != .orderedSame {
                    continue
                }
                let lowerID = meta.bundleIDPattern.lowercased()
                if ignoredExtSuffixes.contains(where: { lowerID.hasSuffix($0) }) { continue }

                let label: String = {
                    if let matched = sideloadedApps.first(where: { $0.bundleID.caseInsensitiveCompare(meta.bundleIDPattern) == .orderedSame }) {
                        return matched.isHostApp ? "Gnoix (本机宿主)" : matched.appName
                    }
                    if lowerID.contains("livecontainer") { return "LiveContainer" }
                    if lowerID.contains("stikdebug") { return "StikDebug" }
                    if lowerID.contains("calk1.lara") || lowerID.hasSuffix(".lara") || lowerID.contains(".lara.") { return "lara" }
                    if lowerID.contains("cn.oily.gnoix") { return "Gnoix" }
                    let cleaned = IPAParserService.stripAllTeamIDSuffixes(from: meta.bundleIDPattern, specificTeamID: meta.teamID)
                    if let last = cleaned.components(separatedBy: ".").last, !last.isEmpty {
                        return last
                    }
                    return meta.appDisplayName
                }()

                for sha in meta.certSHA1s {
                    appendApp(label, toSHA1: sha)
                }
            }
        }

        return map
    }

    /// 判定目标应用是仅需通过 misagent 秒级注入描述文件，还是需要全量 ZSign 重签并覆盖安装
    public func checkRenewalAction(for app: SideloadedApp) -> AppRenewalAction {
        // 0. 独立 P12 证书安装的应用与分发证书宿主均不依赖 7 天 Apple ID 证书指纹，禁止与 LCCertificateData 比对后误报「需覆盖」
        if signingRoute(for: app) == .customCertificate
            || (app.isHostApp && SigningEngine.shared.isHostDistributionSigned) {
            return .profileOnly
        }

        // 1. 如果显式标记了需要重新安装
        if app.needsReinstall {
            return .fullReinstall(reason: "应用已标记需覆盖安装")
        }
        
        // 2. 检查证书指纹一致性 (按应用归属账号/Team 取对应指纹，避免第二个账号被宿主证书误判为需覆盖)
        let currentSHA1 = effectiveSigningCertSHA1(for: app)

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
        ensureAccountsHydratedForBackgroundUse()
        guard !isProcessing else { return (false, "任务正在执行中，请稍候...") }
        let appRoute = signingRoute(for: app)
        if appRoute == .appleID && shouldPromptReLoginForGrandSlamTicket {
            await MainActor.run {
                self.showingMissingGrandSlamTicketPrompt = true
            }
            return (false, "请重新登录 Apple ID 以保存长效续签票据")
        }
        let accountSnapshot = captureScopedAccountSnapshot()
        defer {
            restoreScopedAccountSnapshot(accountSnapshot)
        }
        // 恰时 Team 选择：仅 Apple ID 7 天签名通道且已登录时检查；P12 通道应用不走 Team
        if appRoute == .appleID && isLoggedInApple {
            guard await ensureTeamSelectionForInteractiveUse() else {
                return (false, "已取消签名 Team 选择，未执行续签")
            }
        }
        isProcessing = true
        let operationStart = Date()
        let res = await renewSingleAppInternal(app)
        isProcessing = false
        // 云端预检拦截（证书专题第 2 步）：转入证书复用决策弹窗，不显示普通失败文案
        if !res.success, consumeCertReuseBlock(
            since: operationStart,
            context: .renewSingleApp(app),
            fallbackMessage: res.message
        ) {
            return res
        }
        await MainActor.run {
            self.alertMessage = res.message
            self.showingAlert = true
        }
        return res
    }

    /// 提取应用最权威的归属 Team ID（防伪造、防跨账号误续签）：
    /// - 宿主：宿主描述文件 Team ID → 宿主 Bundle ID 内嵌 Team ID → 记录的 teamID；
    /// - 第三方 Apple ID 应用：Bundle ID 内嵌的 10 位 Team ID → 记录的 teamID；
    /// - P12 自定义证书应用：返回 nil。
    public func authoritativeTeamID(for app: SideloadedApp) -> String? {
        if signingRoute(for: app) == .customCertificate {
            return nil
        }
        if app.isHostApp {
            if let hostTeam = GnoixContainerManager.getHostProvisioningProfileDetails().teamId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !hostTeam.isEmpty {
                return hostTeam.uppercased()
            }
            if let embedded = IPAParserService.extractEmbeddedTeamID(from: Bundle.main.bundleIdentifier ?? app.bundleID) {
                return embedded
            }
            if let recorded = app.teamID?.trimmingCharacters(in: .whitespacesAndNewlines), !recorded.isEmpty {
                return recorded.uppercased()
            }
            return nil
        }
        if let embedded = IPAParserService.extractEmbeddedTeamID(from: app.bundleID) {
            return embedded
        }
        if let recorded = app.teamID?.trimmingCharacters(in: .whitespacesAndNewlines), !recorded.isEmpty {
            return recorded.uppercased()
        }
        return nil
    }
    
    /// 解析应用归属的 Apple ID 邮箱（多账号自动续签切号用）：
    /// 1) 优先用 authoritativeTeamID 匹配多账号库（防止旧误续签覆盖的 signedAppleID 误导）；
    /// 2) 无 authoritativeTeamID 时再按 signedAppleID / app.teamID 匹配。
    func resolveOwningAccountEmail(for app: SideloadedApp) -> String? {
        if let authTeam = authoritativeTeamID(for: app), !authTeam.isEmpty {
            if let matched = AppleAccountStore.shared.record(forTeamID: authTeam) {
                return matched.email
            }
            if let signedEmail = app.signedAppleID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !signedEmail.isEmpty,
               let rec = AppleAccountStore.shared.record(forEmail: signedEmail) {
                let recTeam = rec.lastTeamID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if recTeam.isEmpty || recTeam.caseInsensitiveCompare(authTeam) == .orderedSame {
                    return rec.email
                }
            }
            return nil
        }
        if let signedEmail = app.signedAppleID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !signedEmail.isEmpty,
           AppleAccountStore.shared.record(forEmail: signedEmail) != nil {
            return signedEmail
        }
        if let teamID = app.teamID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !teamID.isEmpty,
           let matched = AppleAccountStore.shared.record(forTeamID: teamID) {
            return matched.email
        }
        return nil
    }

    /// 确定性解析续签归属账号与期望 Team ID，杜绝多账号续签时回落串号浪费 App ID 配额
    public func resolveRenewalOwner(for app: SideloadedApp) -> (email: String?, expectedTeamID: String?, blockReason: String?) {
        let authTeam = authoritativeTeamID(for: app)
        let savedAccounts = AppleAccountStore.shared.allSummaries()
        let activeEmail = config.appleID.trimmingCharacters(in: .whitespacesAndNewlines)

        if let authTeam, !authTeam.isEmpty {
            if let matched = AppleAccountStore.shared.record(forTeamID: authTeam) {
                return (email: matched.email, expectedTeamID: authTeam, blockReason: nil)
            }
            if let signedEmail = app.signedAppleID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !signedEmail.isEmpty,
               let rec = AppleAccountStore.shared.record(forEmail: signedEmail) {
                let recTeam = rec.lastTeamID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if recTeam.isEmpty || recTeam.caseInsensitiveCompare(authTeam) == .orderedSame {
                    return (email: rec.email, expectedTeamID: authTeam, blockReason: nil)
                }
            }
            if savedAccounts.count == 1,
               let only = savedAccounts.first,
               (only.teamID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                return (email: only.email, expectedTeamID: authTeam, blockReason: nil)
            }
            if savedAccounts.isEmpty && !activeEmail.isEmpty {
                let recTeam = AppleAccountStore.shared.record(forEmail: activeEmail)?.lastTeamID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if recTeam.isEmpty || recTeam.caseInsensitiveCompare(authTeam) == .orderedSame {
                    return (email: activeEmail, expectedTeamID: authTeam, blockReason: nil)
                }
            }
            return (
                email: nil,
                expectedTeamID: authTeam,
                blockReason: "归属 Team \(authTeam) 未匹配到已登录 Apple ID，已跳过续签以避免跨账号占用配额。"
            )
        }

        if let signedEmail = app.signedAppleID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !signedEmail.isEmpty {
            if let rec = AppleAccountStore.shared.record(forEmail: signedEmail) {
                return (email: rec.email, expectedTeamID: rec.lastTeamID, blockReason: nil)
            }
            return (
                email: nil,
                expectedTeamID: nil,
                blockReason: "归属账号 \(signedEmail) 当前未登录，已跳过续签以避免跨账号占用配额。"
            )
        }

        if savedAccounts.count == 1, let only = savedAccounts.first {
            return (email: only.email, expectedTeamID: only.teamID, blockReason: nil)
        }
        if savedAccounts.isEmpty && !activeEmail.isEmpty {
            return (email: activeEmail, expectedTeamID: nil, blockReason: nil)
        }
        return (
            email: nil,
            expectedTeamID: nil,
            blockReason: "缺少归属账号与 Team 信息（多账号模式下禁止猜测），已跳过续签以避免浪费配额。"
        )
    }

    public func renewSingleAppInternal(_ app: SideloadedApp, phase: RenewExecutionPhase = .full) async -> (success: Bool, message: String) {
        let appRoute = signingRoute(for: app)
        var expectedTeam = (appRoute == .appleID) ? authoritativeTeamID(for: app) : nil
        // 多账号确定性切号 + 强一致性防跨账号误占配额拦截
        if appRoute == .appleID && phase != .injectOnly {
            let owner = resolveRenewalOwner(for: app)
            if let block = owner.blockReason {
                NSLog("[AutoSignManager] 🛑 《%@》%@", app.appName, block)
                self.statusMessage = block
                self.progress = 0.0
                return (false, block)
            }
            if expectedTeam == nil {
                expectedTeam = owner.expectedTeamID
            }
            guard let owningEmail = owner.email, !owningEmail.isEmpty else {
                let err = "《\(app.appName)》无法确定归属 Apple ID，已跳过续签以避免浪费 App ID 配额。"
                NSLog("[AutoSignManager] 🛑 %@", err)
                self.statusMessage = err
                self.progress = 0.0
                return (false, err)
            }
            if config.appleID.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(owningEmail) != .orderedSame {
                NSLog("[AutoSignManager] 🔄 续签《%@》临时切换至归属 Apple ID: %@", app.appName, owningEmail)
                guard switchActiveAppleAccount(email: owningEmail, silent: true, persistConfig: false) else {
                    let err = "无法切换至《\(app.appName)》的归属账号 \(owningEmail)，已跳过续签以避免跨账号占用配额。"
                    self.statusMessage = err
                    self.progress = 0.0
                    return (false, err)
                }
            }
            guard config.appleID.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(owningEmail) == .orderedSame else {
                let err = "《\(app.appName)》目标账号 \(owningEmail) 与当前会话账号 \(config.appleID) 不一致，已中止续签。"
                NSLog("[AutoSignManager] 🛑 %@", err)
                self.statusMessage = err
                self.progress = 0.0
                return (false, err)
            }
            if let expectedTeam, !expectedTeam.isEmpty,
               let activeTeam = currentEffectiveTeamID,
               activeTeam.caseInsensitiveCompare(expectedTeam) != .orderedSame {
                let err = "《\(app.appName)》归属 Team \(expectedTeam)，当前登录账号（\(config.appleID) / \(activeTeam)）不匹配，已跳过续签以避免浪费 App ID 配额。"
                NSLog("[AutoSignManager] 🛑 %@", err)
                self.statusMessage = err
                self.progress = 0.0
                return (false, err)
            }
        }
        // 核心前置门禁：仅 Apple ID 7 天签名通道应用需要配对文件与活跃回环 VPN；P12 通道不强制
        if phase != .preFetchOnly && appRoute == .appleID {
            guard let pairing = pairingFile, pairing.hasValidCredentials else {
                let err = "未导入设备配对文件，请前往「容器 → 设置 → 设备配对凭证」导入后再续签。"
                self.statusMessage = err
                self.progress = 0.0
                return (false, err)
            }
            let channel = LoopbackVPNManager.shared.assessInstallChannel(for: pairing)
            if !channel.ready {
                let allowOfflineInjectAttempt = (phase == .injectOnly && channel.loopbackDetected)
                if !allowOfflineInjectAttempt {
                    self.statusMessage = channel.message
                    self.progress = 0.0
                    return (false, channel.message)
                }
            }
        }
        // 0. 宿主应用 (Gnoix) 本身续签：仅当宿主走独立 P12 证书通道时才用 Vault 中独立描述文件直接热更新
        if app.isHostApp && appRoute == .customCertificate && SigningEngine.shared.hasCustomCertificate() {
            if let provData = SigningEngine.shared.getActiveCustomSigningCredentialsData()?.provisionData {
                let parsedCert = SigningEngine.shared.parseMobileProvision(data: provData)
                _ = try? SigningEngine.shared.prepareSignedPackage(newProvisionData: provData)
                self.certInfo = parsedCert
                if let idx = sideloadedApps.firstIndex(where: { $0.isHostApp }) {
                    sideloadedApps[idx].expirationDate = parsedCert.expirationDate ?? Date().addingTimeInterval(7 * 86400)
                    saveSideloadedApps()
                }
                recordSigningRoute(.customCertificate, forBundleID: app.bundleID)
                progress = 1.0
                let successMsg = "《\(app.appName)》独立证书已更新（有效期至 \(parsedCert.formattedExpirationDate)）。"
                statusMessage = successMsg
                NSLog("[AutoSignManager] %@", successMsg)
                return (true, successMsg)
            }
        }
        
        // 1. P12 通道第三方应用：从 Vault 读取已导入的独立描述文件，通过本地隧道直接注入（严禁穿透到 Apple ID 7 天链路）
        if appRoute == .customCertificate {
            guard let customData = SigningEngine.shared.getActiveCustomSigningCredentialsData()?.provisionData else {
                let err = "续签未执行：该应用使用独立 P12 证书通道，但当前未找到可用的独立 P12 证书或描述文件，请前往「容器 → 设置 → 签名与证书」重新导入后再试。"
                self.statusMessage = err
                self.progress = 0.0
                return (false, err)
            }
            if let pairing = pairingFile, pairing.hasValidCredentials {
                do {
                    NSLog("[AutoSignManager] 使用已导入的本地独立描述文件为《%@》注入刷新...", app.appName)
                    try await injectProfileOffMain(customData, pairing: pairing, skipWaitForNetworkRestore: false)
                    recordSigningRoute(.customCertificate, forBundleID: app.bundleID)
                    progress = 1.0
                    let successMsg = "《\(app.appName)》续签成功，已通过本地通道注入描述文件。"
                    statusMessage = successMsg
                    return (true, successMsg)
                } catch {
                    let err = "《\(app.appName)》独立 P12 描述文件注入失败：\(error.localizedDescription)"
                    NSLog("[AutoSignManager] %@", err)
                    self.statusMessage = err
                    self.progress = 0.0
                    return (false, err)
                }
            } else {
                let err = "刷新由独立 P12 证书签名的第三方应用需要设备配对凭证，请前往「容器 → 设置 → 设备配对凭证」导入，或重新签名走本地 OTA 安装。"
                self.statusMessage = err
                self.progress = 0.0
                return (false, err)
            }
        }
        
        // 2. 传统在线苹果开发者 API 续签链路 (向苹果官方申请新 7 天描述文件)
        if config.appleID.isEmpty, let savedID = SigningBackendRegistry.shared.current.getSavedAppleID(), !savedID.isEmpty {
            config.appleID = savedID
            saveConfig()
        }
        
        guard isAppleIDSigningAvailable else {
            let err = "续签未执行：该应用使用 Apple ID 7 天签名通道，但当前尚未登录 Apple ID。\n\n请前往「容器 → 设置 → 签名与证书」登录 Apple ID 后重试。"
            self.statusMessage = err
            self.progress = 0.0
            return (false, err)
        }
        
        if phase != .injectOnly
            && config.anisetteMode == .remoteOnly
            && config.anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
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
        
        // 严格配额安全检查（仅联网阶段且本地已有 App ID 缓存时）：防止切号后缓存为空误杀已有 App 续签
        if phase != .injectOnly && !registeredAppIDs.isEmpty && (effectiveRemainingAppIDQuota == 0 || effectiveUsedAppIDQuota >= effectiveMaxAppIDQuota) {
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
        let safeBundleKey = targetBundleID.replacingOccurrences(of: "/", with: "_")
        let savedProfileURL = profilesDir.appendingPathComponent("\(safeBundleKey)_latest.mobileprovision")
        let legacyProfileURL = profilesDir.appendingPathComponent("\(app.appName)_latest.mobileprovision")
        
        do {
            let profileData: Data
            if phase == .injectOnly {
                let candidateData = (try? Data(contentsOf: savedProfileURL)) ?? (try? Data(contentsOf: legacyProfileURL))
                guard let cachedData = candidateData, !cachedData.isEmpty else {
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
                    pairingFile: pairing,
                    expectedTeamID: expectedTeam,
                    rejectCrossTeamBundleID: true
                )
                try? profileData.write(to: savedProfileURL)
                NSLog("[AutoSignManager] 7 天官方描述文件已自动持久化备份至: %@", savedProfileURL.path)
            }
            
            let parsedCert = SigningEngine.shared.parseMobileProvision(data: profileData)
            
            // 🌟 若仅为第一步 (preFetchOnly)，到此即可安全返回成功！无需连接本地虚拟网卡与 misagent 隧道
            // 关键：此时新描述文件仅被下载到沙盒预备目录，软件并未完成注入与重载，切勿提前篡改界面上的软件实际生效过期时间！
            if phase == .preFetchOnly {
                // 同步预下载内置扩展（多任务进程 + 分享扩展）描述文件，确保两阶段离线注入完整覆盖扩展
                await self.syncMultitaskProcessProfileIfNeeded(for: app, pairing: pairing, phase: .preFetchOnly, expectedTeamID: expectedTeam)
                await self.syncShareExtensionProfileIfNeeded(for: app, pairing: pairing, phase: .preFetchOnly, expectedTeamID: expectedTeam)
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

            // 🌟 iOS 16 ~ 17.3.1：无 CoreDeviceProxy，优先直走 OpenSSL 原生 Lockdown 62078 misagent 通道；
            // iOS 17.4+（含免 VPN 直连 Classic Lockdown）优先走下方原生 IDevice CoreDeviceProxy RSD 通道。
            if !misagentSuccess && isPre174 && (!isNoWiFi || isVPNActive) && pairing.hasLockdownCredentials {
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
            var didAttemptCellularGlitch = false
            let directLockdownAvailable = pairing.hasLockdownCredentials && LoopbackVPNManager.shared.hasDirectLockdownChannel
            if !misagentSuccess && isNoWiFi && pairing.hasValidCredentials {
                let willPromptGlitch = (phase != .injectOnly) && !directLockdownAvailable
                do {
                    NSLog("[AutoSignManager] 📱 检测到纯蜂窝网络 (免 Wi-Fi)，立即启动交互式断网卡点注入通道...")
                    try await injectProfileOffMain(
                        profileData,
                        pairing: pairing,
                        skipWaitForNetworkRestore: skipRestore,
                        allowInteractiveGlitchPrompt: (phase != .injectOnly)
                    )
                    misagentSuccess = true
                } catch {
                    let rErr = error.localizedDescription
                    NSLog("[AutoSignManager] 交互式断网注入报告: %@", rErr)
                    if willPromptGlitch {
                        didAttemptCellularGlitch = true
                    }
                    if rErr.contains("已取消断网续签") || rErr.contains("等待关闭蜂窝网络超时") {
                        self.progress = 0.0
                        self.statusMessage = rErr
                        return (false, rErr)
                    }
                    errorLogs.append("断网卡点注入: \(rErr)")
                }
            }
            
            // IDevice 原生 misagent 隧道 (支持 iOS 17.4+ RemotePairing/CoreDeviceProxy RSD 与 iOS 16~17.3 原生 Lockdown 62078 直连)
            if !misagentSuccess && !isNoWiFi && (pairing.hasRemotePairingCredentials || pairing.hasLockdownCredentials) {
                do {
                    NSLog("[AutoSignManager] 正在通过原生 IDevice misagent 为《%@》注入 7 天描述文件...", app.appName)
                    try await injectProfileOffMain(
                        profileData,
                        pairing: pairing,
                        skipWaitForNetworkRestore: skipRestore,
                        allowInteractiveGlitchPrompt: (phase != .injectOnly)
                    )
                    misagentSuccess = true
                } catch {
                    let rErr = error.localizedDescription
                    NSLog("[AutoSignManager] 原生 IDevice misagent 报告: %@", rErr)
                    errorLogs.append("IDevice misagent: \(rErr)")
                }
            }
            
            // 备用通道：原生 Lockdown TLS misagent 服务 (支持局域网或 10.7.0.1 回环 VPN；若刚走完断网卡点失败则跳过重复碰撞)
            if !misagentSuccess
                && !didAttemptCellularGlitch
                && (!isNoWiFi || isVPNActive)
                && pairing.hasLockdownCredentials
                && !SideRemoteInstallerService.shared.isLockdownRejected(for: pairing) {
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
                if let idx = sideloadedApps.firstIndex(where: { app.isHostApp ? $0.isHostApp : ($0.bundleID.caseInsensitiveCompare(app.bundleID) == .orderedSame) }) {
                    sideloadedApps[idx].expirationDate = parsedCert.expirationDate ?? Date().addingTimeInterval(7 * 86400)
                    if phase == .injectOnly {
                        // 离线注入阶段绝不能用当前页面活跃账号覆写其它账号的应用归属，仅在为空时由描述文件自身 Team 补齐
                        if (sideloadedApps[idx].teamID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
                           !parsedCert.teamID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            sideloadedApps[idx].teamID = parsedCert.teamID
                        }
                    } else {
                        // 仅联网阶段且与实际归属账号一致时记录 Team 与账号
                        if let effectiveTeamID = currentEffectiveTeamID, sideloadedApps[idx].teamID != effectiveTeamID {
                            sideloadedApps[idx].teamID = effectiveTeamID
                        }
                        let currentEmail = config.appleID.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !currentEmail.isEmpty && sideloadedApps[idx].signedAppleID != currentEmail {
                            sideloadedApps[idx].signedAppleID = currentEmail
                        }
                    }
                    saveSideloadedApps()
                }
                recordSigningRoute(.appleID, forBundleID: app.bundleID)
                
                await self.syncMultitaskProcessProfileIfNeeded(for: app, pairing: pairing, phase: phase, expectedTeamID: expectedTeam)
                await self.syncShareExtensionProfileIfNeeded(for: app, pairing: pairing, phase: phase, expectedTeamID: expectedTeam)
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
                // 离线第二步 injectOnly 禁止进入需要联网的 Phase 2 全量重签兜底
                if phase == .injectOnly {
                    progress = 0.0
                    let reason = errorLogs.last ?? "离线通道未建立"
                    let failMsg = "离线注入《\(app.appName)》失败：\(reason)"
                    statusMessage = failMsg
                    return (false, failMsg)
                }

                // 刚执行过 5G 断网注入且失败时，严禁在蜂窝关闭状态下切入需要联网的 Phase 2 全量重签覆盖安装
                if didAttemptCellularGlitch {
                    progress = 0.0
                    let reason = errorLogs.last ?? "断网通道未建立"
                    let utunInfo = LoopbackVPNManager.shared.getActiveUtunInfo()
                    let proxyHint: String
                    if let uip = utunInfo.ipAddress, !uip.isEmpty, !uip.hasPrefix("10.7.") {
                        proxyHint = "\n\n检测到当前活跃 VPN 为 \(utunInfo.interfaceName ?? "utun") (\(uip))，非标准 10.7.* 本地回环通道；请先恢复蜂窝网络，并切换至支持 10.7.0.1 本地反射的回环 VPN 后重试。"
                    } else {
                        proxyHint = "\n\n请先在控制中心重新开启「蜂窝网络」恢复上网，再检查本地回环 VPN（10.7.0.1）状态后重试。"
                    }
                    let failMsg = "5G 断网注入《\(app.appName)》失败：\(reason)\(proxyHint)"
                    statusMessage = failMsg
                    return (false, failMsg)
                }

                // 若已明确是配对凭证失效（InvalidHostID）且无可用回环通道，不再白跑打包与全量重签
                let stoppedByInvalidHostID = pairingCredentialRejected
                    || errorLogs.contains { $0.localizedCaseInsensitiveContains("InvalidHostID") }
                if stoppedByInvalidHostID && !(pairing.hasRemotePairingCredentials && isVPNActive) {
                    progress = 0.0
                    let concise = errorLogs.last ?? "配对凭证已失效 (InvalidHostID)，请重新生成并导入。"
                    let failMsg = concise.contains("InvalidHostID")
                        ? concise
                        : "配对凭证已失效 (InvalidHostID)，请清除后用 GnoixPair 重新生成并导入。"
                    statusMessage = failMsg
                    NSLog("[AutoSignManager] 🛑 检测到 InvalidHostID 且无可用回环通道，跳过无效的全量重签: %@", failMsg)
                    return (false, failMsg)
                }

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
                    let fallbackStart = Date()
                    let (installSuccess, installMsg) = await performInstallAppToSpringboard(app: app, pairing: pairing, showAlertOnFailure: false, expectedTeamID: expectedTeam)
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
                    }
                    // 若本次自愈兜底因 7460 失败，不能误报续签成功，必须交回外层弹出单张证书撤销决策
                    let blockFresh = AppleAuthService.shared.lastCloudCertReuseBlock.map { $0.recordedAt >= fallbackStart } ?? false
                    let msgIsQuota = installMsg.contains("7460") || installMsg.lowercased().contains("maximum number of certificates")
                    if blockFresh || msgIsQuota {
                        progress = 0.0
                        statusMessage = installMsg
                        return (false, installMsg)
                    }
                    NSLog("[AutoSignManager] ⚠️ 全量覆盖自愈安装亦未完成: %@", installMsg)
                    progress = 0.0
                    statusMessage = installMsg
                    return (false, installMsg)
                }
                
                // 宿主应用若两阶段均受阻，给出简短明确的错误原因
                if app.isHostApp {
                    progress = 1.0
                    let reason = errorLogs.last ?? "本地连接未建立"
                    let failMsg = "描述文件已拉取，但本地注入失败：\(reason)"
                    statusMessage = failMsg
                    return (false, failMsg)
                }
                
                // 第三方外部工具安装的应用若无本地 IPA
                if let idx = sideloadedApps.firstIndex(where: { app.isHostApp ? $0.isHostApp : ($0.bundleID.caseInsensitiveCompare(app.bundleID) == .orderedSame) }) {
                    sideloadedApps[idx].expirationDate = parsedCert.expirationDate ?? Date().addingTimeInterval(7 * 86400)
                    // 同上：顺带记录本次续签实际使用的 Team
                    if let effectiveTeamID = currentEffectiveTeamID, sideloadedApps[idx].teamID != effectiveTeamID {
                        sideloadedApps[idx].teamID = effectiveTeamID
                    }
                    saveSideloadedApps()
                }
                
                await self.syncMultitaskProcessProfileIfNeeded(for: app, pairing: pairing, phase: phase, expectedTeamID: expectedTeam)
                await self.syncShareExtensionProfileIfNeeded(for: app, pairing: pairing, phase: phase, expectedTeamID: expectedTeam)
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
        phase: RenewExecutionPhase = .full,
        expectedTeamID: String? = nil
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

        if isGnoixHost, Self.extensionSharesHostProfile(bundleID: extBundleID) {
            NSLog("[AutoSignManager] ✅ %@ (%@) 与宿主共享主描述文件，跳过独立扩展描述文件拉取与配额占用", extDisplayName, extBundleID)
            return
        }

        if !isGnoixHost {
            if !app.isExternal {
                NSLog("[AutoSignManager] ✅ %@ (%@) 由 Gnoix 安装，已复用主描述文件，跳过独立扩展续签与 App ID 配额占用", extDisplayName, extBundleID)
                return
            }

            // 外部工具（如 SideStore / AltStore）安装的 LiveContainer：
            // 仅在设备或开发者中心已明确存在独立 .liveprocess 描述文件 / App ID 时才续签，绝不凭空注册新 App ID。
            var shouldRenewExternalExt = false
            if phase != .preFetchOnly, let pairing {
                if let installedProfiles = try? await SideRemoteInstallerService.shared.fetchInstalledProfiles(pairing: pairing) {
                    shouldRenewExternalExt = installedProfiles.contains { data in
                        guard let meta = SigningEngine.parseProvisionMetadata(from: data) else { return false }
                        return !meta.isWildcard && meta.bundleIDPattern.caseInsensitiveCompare(extBundleID) == .orderedSame
                    }
                    if !shouldRenewExternalExt {
                        NSLog("[AutoSignManager] ✅ 外部应用 %@ 未检测到独立 %@ 描述文件，跳过续签以避免额外占用 App ID 配额", app.appName, extBundleID)
                        return
                    }
                } else {
                    shouldRenewExternalExt = self.registeredAppIDs.contains {
                        $0.bundleIdentifier.caseInsensitiveCompare(extBundleID) == .orderedSame
                    }
                    if !shouldRenewExternalExt {
                        NSLog("[AutoSignManager] ✅ 无法读取设备描述文件且账号下无 %@ App ID，跳过续签以避免额外占用配额", extBundleID)
                        return
                    }
                }
            } else {
                shouldRenewExternalExt = self.registeredAppIDs.contains {
                    $0.bundleIdentifier.caseInsensitiveCompare(extBundleID) == .orderedSame
                }
                if !shouldRenewExternalExt {
                    NSLog("[AutoSignManager] ✅ 账号下未存在独立 %@ App ID，跳过续签以避免额外占用配额", extBundleID)
                    return
                }
            }
        }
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
                    pairingFile: pairing,
                    expectedTeamID: expectedTeamID,
                    rejectCrossTeamBundleID: true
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
        phase: RenewExecutionPhase = .full,
        expectedTeamID: String? = nil
    ) async {
        let lowerBundleID = app.bundleID.lowercased()
        let isGnoixHost = app.isHostApp
            || lowerBundleID.contains("gnoix")
            || app.bundleID == (Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix")
        guard isGnoixHost, let extBundleID = Self.shareExtensionBundleID() else { return }
        if Self.extensionSharesHostProfile(bundleID: extBundleID) {
            NSLog("[AutoSignManager] ✅ Gnoix Share (%@) 与宿主共享主描述文件，跳过独立扩展描述文件拉取与配额占用", extBundleID)
            return
        }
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
                    preserveExactBundleID: true,
                    expectedTeamID: expectedTeamID,
                    rejectCrossTeamBundleID: true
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

    /// 判断当前已安装宿主的内置扩展是否已经复用主应用描述文件（application-identifier 与主描述文件一致）。
    /// 若一致，则续签时无需再为扩展单独拉取/注入描述文件，避免继续刷新扩展 App ID 占用配额。
    nonisolated private static func extensionSharesHostProfile(bundleID: String) -> Bool {
        guard let pluginsURL = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(at: pluginsURL, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else {
            return false
        }
        let hostProvURLs = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Optional(Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision"))
        ].compactMap { $0 }
        guard let hostProvURL = hostProvURLs.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let hostData = try? Data(contentsOf: hostProvURL),
              let hostMeta = SigningEngine.parseProvisionMetadata(from: hostData) else {
            return false
        }
        for item in items where item.pathExtension.lowercased() == "appex" {
            let plistURL = item.appendingPathComponent("Info.plist")
            guard let plistData = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
                  let extID = plist["CFBundleIdentifier"] as? String,
                  extID.caseInsensitiveCompare(bundleID) == .orderedSame else { continue }
            let provURL = item.appendingPathComponent("embedded.mobileprovision")
            guard let extData = try? Data(contentsOf: provURL),
                  let extMeta = SigningEngine.parseProvisionMetadata(from: extData) else {
                return false
            }
            return extMeta.bundleIDPattern.caseInsensitiveCompare(hostMeta.bundleIDPattern) == .orderedSame
                && extMeta.teamID.caseInsensitiveCompare(hostMeta.teamID) == .orderedSame
        }
        return false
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
        preserveExactBundleID: Bool = false,
        expectedTeamID: String? = nil,
        rejectCrossTeamBundleID: Bool = false
    ) async throws -> Data {
        // 🛡️ Widget 与宿主共享主 App ID：任何续签/预取调用都不允许用 *.widget 去 Apple 注册独立 App ID。
        let lowerWidgetCheck = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerWidgetCheck.hasSuffix(".widget") && lowerWidgetCheck.contains("gnoix") {
            NSLog("[AutoSignManager] 🧩 Gnoix Widget (%@) 与宿主共享主描述文件，跳过独立 App ID/描述文件申请", bundleID)
            if let hostProfile = SigningEngine.shared.loadHostEmbeddedProvisionData(), !hostProfile.isEmpty {
                return hostProfile
            }
        }
        var errors: [String] = []
        let hostRealID = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
        let isHostApp = IPAParserService.isHostApplication(bundleID: bundleID, appName: appName, specificTeamID: expectedTeamID ?? currentEffectiveTeamID)
        let targetBundleIDToFetch = isHostApp ? hostRealID : bundleID
        let cleanBundleID = IPAParserService.stripAllTeamIDSuffixes(from: targetBundleIDToFetch, specificTeamID: expectedTeamID ?? currentEffectiveTeamID).lowercased()
        
        // 智能通道选择：若拥有有效开发者 Token，优先走秒级的 AppleAuthService
        let hasStoredToken = AppleAuthService.shared.getStoredSessionToken() != nil
        if hasStoredToken {
            do {
                NSLog("[AutoSignManager] 正在通过 AppleAuthService 通道拉取《%@》描述文件 (Target ID: %@)...", appName, targetBundleIDToFetch)
                let resolvedSHA1 = effectiveSigningCertSHA1(forEmail: config.appleID, teamID: expectedTeamID ?? currentEffectiveTeamID)
                let targetSHA1: String? = resolvedSHA1.isEmpty ? nil : resolvedSHA1
                // 快捷续签仅刷新已有应用的 7 天描述文件，绝不覆写云端已绑定的 App Groups，避免与已安装二进制 entitlements 冲突导致「不再可用」
                let (profileData, _) = try await AppleAuthService.shared.fetchLatestProfileWithStoredToken(
                    bundleID: targetBundleIDToFetch,
                    anisetteServerURL: config.anisetteServerURL,
                    targetCertificateSHA1: targetSHA1,
                    targetDeviceUDID: pairingFile?.udid,
                    preserveExactBundleID: preserveExactBundleID,
                    enableAppGroups: false,
                    expectedTeamID: expectedTeamID,
                    rejectCrossTeamBundleID: rejectCrossTeamBundleID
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
                let currentDays = SigningEngine.shared.inspectHostEmbeddedCertificate()?.daysRemaining ?? certInfo.daysRemaining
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
        // 独立 P12 证书通道走本地 OTA 异步下载，iOS 系统仍在后台拉取安装包，绝不立即删除；
        // Apple ID 7 天签名通道即使同时导入了 P12，也必须按 ID 通道正常清理临时产物
        let appRoute = recordedSigningRoute(forBundleID: appBundleID)
        if appRoute == .customCertificate {
            return
        }
        if appRoute == nil && hasCustomCertificate {
            return
        }
        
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
        
        // 2. 调用全套签名与安装引擎 (沿用该应用原本的签名通道，避免双通道模式下互相覆盖)
        let appSigningRoute = signingRoute(for: app)
        let ownerResolution = (appSigningRoute == .appleID)
            ? resolveRenewalOwner(for: app)
            : (email: nil, expectedTeamID: nil, blockReason: nil)
        let scopedSnapshot: ScopedAppleAccountSnapshot?
        if appSigningRoute == .appleID {
            if let block = ownerResolution.blockReason {
                return (false, block)
            }
            if let ownerEmail = ownerResolution.email,
               ownerEmail.caseInsensitiveCompare(config.appleID.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame {
                scopedSnapshot = beginScopedAppleAccount(email: ownerEmail)
                if scopedSnapshot == nil {
                    return (false, "无法切换至《\(app.appName)》归属账号 \(ownerEmail)，已中止重签以避免跨账号占用配额。")
                }
                logSigning(">>> 👤 已临时切换至《\(app.appName)》归属账号: \(ownerEmail)（不改变当前页面选中账号）")
            } else {
                scopedSnapshot = nil
            }
        } else {
            scopedSnapshot = nil
        }
        defer {
            if let scopedSnapshot {
                restoreScopedAccountSnapshot(scopedSnapshot)
            }
        }
        let resignTargetOverride: String? = (app.isHostApp && appSigningRoute == .appleID && GnoixHostIdentity.isNonStandardIDForNewInstall && !GnoixHostIdentity.isCurrentBundleCanonicalForSavedAccount)
            ? GnoixHostIdentity.canonicalBundleID
            : (app.isHostApp ? nil : app.bundleID)
        let (success, _, rawMessage) = await installExternalIPA(
            url: ipaURL,
            targetBundleIDOverride: resignTargetOverride,
            keepExtensionsOverride: app.isHostApp ? self.config.keepLiveContainerExtensions : nil,
            signingRouteOverride: appSigningRoute,
            appleIDOverride: ownerResolution.email,
            certReuseContextOverride: .resignAndInstallApp(app)
        )
        
        // 3. 核心闭环：若为宿主 Gnoix 重新签名成功，自动将本次使用的同源开发证书同步给容器沙盒，彻底杜绝 errno=1
        if success {
            // 宿主条目按 isHostApp 定位（bundle id 可能已经变化，按 id 会定位失败导致标志永远清不掉）
            let targetIndex: Int? = app.isHostApp
                ? sideloadedApps.firstIndex(where: { $0.isHostApp })
                : sideloadedApps.firstIndex(where: { $0.bundleID == app.bundleID })
            if let idx = targetIndex {
                if appSigningRoute == .customCertificate {
                    if let fp = SigningEngine.shared.getCustomCertificateInfo()?.fingerprint, !fp.isEmpty {
                        sideloadedApps[idx].signedCertSHA1 = fp
                    }
                } else {
                    let sha = self.effectiveSigningCertSHA1(for: sideloadedApps[idx])
                    if !sha.isEmpty {
                        sideloadedApps[idx].signedCertSHA1 = sha
                    }
                }
                sideloadedApps[idx].needsReinstall = false
                sideloadedApps[idx].isInactive = false
                sideloadedApps[idx].deactivatedDate = nil
                if app.isHostApp, let currentID = Bundle.main.bundleIdentifier, !currentID.isEmpty {
                    sideloadedApps[idx].bundleID = currentID
                }
                saveSideloadedApps()
            }
            
            if app.isHostApp,
               let p12Data = UserDefaults.standard.data(forKey: "LCCertificateData") {
                let stored = GnoixContainerManager.loadJITLessCertificatePassword()
                let pass = stored.isEmpty ? (UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? "") : stored
                GnoixContainerManager.shared.saveJITLessCertificate(p12Data: p12Data, password: pass)
                GnoixContainerManager.shared.invalidateAllContainerSignatures()
                GnoixContainerManager.invalidateDiagnosisCache()
                NSLog("[AutoSignManager] 🎉 重新签名成功，已将同源免 JIT 凭据同步至容器沙盒！")
            }
            
            if app.isHostApp {
                GnoixContainerManager.invalidateDiagnosisCache()
                UserDefaults.standard.set(true, forKey: "Gnoix_HostResignCompletedPendingRestart")
                UserDefaults.standard.synchronize()
                if signingRoute(for: app) == .customCertificate {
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
    /// 若用户运行的是 Ad-Hoc/Enterprise 分发自建宿主（或已导入独立 P12 / 含内置 VPN 权限），则不视为跳板证书、不弹出转正引导。
    public var isHostRunningUnderExternalBootstrapCert: Bool {
        if hasCustomCertificate
            || SigningEngine.shared.isHostDistributionSigned
            || BuiltInLoopbackVPNManager.hostProfileHasVPNEntitlement() {
            return false
        }
        guard let provData = SigningEngine.shared.loadHostEmbeddedProvisionData(),
              let plistData = SigningEngine.shared.extractPlistFromMobileProvision(provData),
              let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] else {
            return false
        }
        if (plist["ProvisionsAllDevices"] as? Bool) == true {
            return true
        }
        let hostTeamID = (plist["TeamIdentifier"] as? [String])?.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !hostTeamID.isEmpty else { return false }
        if isLoggedInApple,
           let userTeamID = currentEffectiveTeamID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !userTeamID.isEmpty,
           hostTeamID.caseInsensitiveCompare(userTeamID) != .orderedSame {
            // 多账号场景：当前活跃账号可以在多个已保存 Apple ID 之间自由切换，
            // 但宿主 App 本身只归属于其中一个签名 Team。只要宿主 Team 仍属于任一已保存账号
            // （含账号缓存 P12 的 Team 与手动记忆的签名 Team），就说明它是正常个人自签宿主，
            // 绝不能因为切到另一个活跃账号就误判为外部跳板证书并强制安装独立个人版。
            let normalizedHostTeam = hostTeamID.uppercased()
            // 规范宿主 ID 本身携带当前签名 Team（cn.oily.gnoix.<TeamID>）时，也证明是个人自签宿主而非外部跳板包。
            let currentBundleID = (Bundle.main.bundleIdentifier ?? "").lowercased()
            if currentBundleID.hasPrefix("cn.oily.gnoix"), currentBundleID.contains(hostTeamID.lowercased()) {
                return false
            }
            if savedAppleAccounts.contains(where: {
                ($0.teamID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == normalizedHostTeam
            }) {
                return false
            }
            if config.selectedTeamIDByAppleID.values.contains(where: {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == normalizedHostTeam
            }) {
                return false
            }
            if AppleAccountStore.shared.record(forTeamID: hostTeamID) != nil {
                return false
            }
            return true
        }
        // 注意：不再仅凭描述文件剩余天数 > 30 天就判定为「外部跳板证书」。
        // 用户曾用个人 P12/长期开发证书更新过宿主后，即使之后移除了 P12，已安装宿主自身仍是合法的个人签名版本，
        // 不应反复弹窗要求转为个人签名版；仅 ProvisionsAllDevices（企业分发）或宿主 Team 不属于任何已保存账号才判定为外部跳板。
        return false
    }

    /// 将当前运行的 Gnoix 打包并以全新的独立 Bundle ID 签名安装至桌面，避免覆盖当前进程导致 75% 中断
    public func clonePersonalSignedHostApp() async -> (success: Bool, message: String) {
        guard !isProcessing else {
            return (false, "当前有任务正在执行，请稍候...")
        }

        let hasPersonalAppleID = isAppleIDSigningAvailable
        if !hasPersonalAppleID {
            return (false, "请先前往「容器 → 设置 → 签名与证书」登录 Apple ID，再执行个人自签克隆。")
        }

        guard let pairing = pairingFile, pairing.hasValidCredentials else {
            return (false, "请先前往「容器 → 设置 → 设备配对凭证」导入配对文件，并连接 Wi-Fi / 个人热点或开启回环通道。")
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
            keepExtensionsOverride: self.config.keepLiveContainerExtensions,
            signingRouteOverride: .appleID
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

    // MARK: - Ad-Hoc / 分发证书：内嵌宿主插件并重签 OTA 覆盖安装

    /// 将 `Documents/Plugins/` 下暂存的宿主插件内嵌进当前 `Gnoix.app/Frameworks/`，
    /// 同步清理标记移除的内嵌插件后，使用同源 P12 证书重新签名并拉起本地 OTA 覆盖安装。
    public func embedPluginsIntoHostAndInstallViaOTA(
        includeStoredVPNExtension: Bool = false,
        progressHandler: (@MainActor (String, Double) -> Void)? = nil
    ) async -> (success: Bool, message: String) {
        guard !isProcessing else {
            return (false, "当前有任务正在执行，请稍候...")
        }
        guard let rawCreds = SigningEngine.shared.getActiveCustomSigningCredentialsData() else {
            return (false, "请先前往「自签 → 设置 → 导入独立 P12 证书」导入签名本 App 的 P12 证书与描述文件。")
        }

        let trimmedPass = rawCreds.password.trimmingCharacters(in: .whitespacesAndNewlines)
        var passCandidates: [String] = []
        for candidate in [rawCreds.password, trimmedPass, "", "password"] where !passCandidates.contains(candidate) {
            passCandidates.append(candidate)
        }
        guard let validPass = passCandidates.first(where: { ZSignBridge.verifyP12Data(rawCreds.p12Data, password: $0) }) else {
            return (false, "独立 P12 证书密码校验失败，请在「自签 → 设置」重新导入 P12 证书后重试。")
        }

        let p12Info = GnoixContainerManager.getP12CertificateInfo(p12Data: rawCreds.p12Data, password: validPass)
        let customProvTeam = SigningEngine.shared.parseMobileProvision(data: rawCreds.provisionData)
            .teamID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let customTeamID = (p12Info.teamId?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()).flatMap {
            $0.isEmpty ? nil : $0
        } ?? (customProvTeam.isEmpty ? "" : customProvTeam)
        let hostTeamID = (SigningEngine.shared.getCurrentAppTeamIdentifier() ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).uppercased()

        var validTeams = Set<String>()
        for candidateTeam in [customTeamID, customProvTeam, hostTeamID] {
            let trimmed = candidateTeam.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if !trimmed.isEmpty {
                validTeams.insert(trimmed)
            }
        }

        if !hostTeamID.isEmpty && !customTeamID.isEmpty && hostTeamID != customTeamID {
            return (false, "导入的 P12 证书团队 (\(customTeamID)) 与当前宿主团队 (\(hostTeamID)) 不一致，无法覆盖安装当前 Gnoix；请导入签名本 App 的同源 P12 证书。")
        }

        let removeIDs = ModulePluginLoader.shared.pendingRemoveEmbeddedPluginIDs
        let stagedPlugins = ModulePluginLoader.shared.stagedExternalPlugins()
            .filter { !removeIDs.contains($0.manifest.id) }
        let vpnExtensionSourceURL: URL? = includeStoredVPNExtension
            ? ProxyVPNExtensionManager.shared.storedExtensionURL
            : nil
        if includeStoredVPNExtension, vpnExtensionSourceURL == nil {
            return (false, "尚未下载或导入 VPN 扩展组件，请先在 VPN 页面点击下载安装，或从文件导入。")
        }
        guard !stagedPlugins.isEmpty || !removeIDs.isEmpty || vpnExtensionSourceURL != nil else {
            return (false, "当前没有待内嵌或待移除的插件。")
        }

        let hostBundleID = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
        let hostDisplayName = (Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String)
            ?? (Bundle.main.infoDictionary?["CFBundleName"] as? String)
            ?? "Gnoix"
        let hostVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"

        // 优先保留当前宿主内置 embedded.mobileprovision（只要未过期且团队一致，避免降级原有 VPN/扩展/AppGroup 等权限）
        let effectiveMainProvData: Data = {
            if let hostProvData = Self.loadBundleEmbeddedProvisionData(),
               let hostMeta = SigningEngine.parseProvisionMetadata(from: hostProvData),
               hostMeta.expirationDate.map({ $0 > Date() }) ?? true {
                let teamOK = validTeams.isEmpty || validTeams.contains(hostMeta.teamID)
                let hostMatchesID = SigningEngine.provisionAppID(hostMeta.bundleIDPattern, matches: hostBundleID)
                if teamOK && hostMatchesID {
                    return hostProvData
                }
            }
            return rawCreds.provisionData
        }()

        let expectedProxyExtensionBundleID = "\(hostBundleID).proxy"
        let vpnExtensionProvisionData: Data? = vpnExtensionSourceURL == nil ? nil : ProxyVPNExtensionManager.compatibleProvisionData(
            forExtensionBundleID: expectedProxyExtensionBundleID,
            allowedTeamIDs: validTeams,
            candidates: [
                SigningEngine.shared.getCustomProxyExtensionProvisionData(),
                ProxyVPNExtensionManager.currentEmbeddedExtensionProvisionData(),
                effectiveMainProvData,
                rawCreds.provisionData
            ]
        )
        if vpnExtensionSourceURL != nil, vpnExtensionProvisionData == nil {
            let msg = "当前 P12 描述文件不含 VPN 权限，请导入含 packet-tunnel-provider 权限的 P12 描述文件。"
            SystemLogManager.shared.log("[VPN扩展/内嵌] \(msg)", level: .error, tag: "EmbedResign")
            return (false, msg)
        }

        isProcessing = true
        progress = 0.08
        statusMessage = "正在准备内嵌插件并打包宿主应用..."
        await progressHandler?("正在准备内嵌插件与证书...", 0.10)

        defer {
            self.isProcessing = false
        }

        do {
            let mainBundleURL = Bundle.main.bundleURL
            let outputDir = SigningEngine.shared.getOutputIPADirectory()
            let outputIPAURL = outputDir.appendingPathComponent("Gnoix_EmbeddedPlugins_signed.ipa")
            let p12Data = rawCreds.p12Data

            await progressHandler?("正在将插件写入安装包并重签...", 0.35)

            let customProvData = rawCreds.provisionData
            let (signedIPA, extDiagnosticLogs, removedExtensionNames): (URL, [String], [String]) = try await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                let workDir = fm.temporaryDirectory.appendingPathComponent("GnoixEmbedHost-\(UUID().uuidString)", isDirectory: true)
                let payloadDir = workDir.appendingPathComponent("Payload", isDirectory: true)
                try fm.createDirectory(at: payloadDir, withIntermediateDirectories: true)
                defer { try? fm.removeItem(at: workDir) }

                let destApp = payloadDir.appendingPathComponent(mainBundleURL.lastPathComponent, isDirectory: true)
                try fm.copyItem(at: mainBundleURL, to: destApp)

                let appFrameworksURL = destApp.appendingPathComponent("Frameworks", isDirectory: true)
                try fm.createDirectory(at: appFrameworksURL, withIntermediateDirectories: true)

                // 0.5 如指定安装 VPN 扩展组件，将持久化 appex 复制到 PlugIns 并准备其独立签名描述文件
                if let vpnExtensionSourceURL, let vpnExtensionProvisionData {
                    let plugInsURL = destApp.appendingPathComponent("PlugIns", isDirectory: true)
                    try fm.createDirectory(at: plugInsURL, withIntermediateDirectories: true)
                    let destExtURL = plugInsURL.appendingPathComponent(ProxySharedConstants.extensionBundleName, isDirectory: true)
                    if fm.fileExists(atPath: destExtURL.path) {
                        try fm.removeItem(at: destExtURL)
                    }
                    try fm.copyItem(at: vpnExtensionSourceURL, to: destExtURL)
                    let extPlistURL = destExtURL.appendingPathComponent("Info.plist")
                    if let pData = try? Data(contentsOf: extPlistURL),
                       var extPlist = (try? PropertyListSerialization.propertyList(from: pData, options: .mutableContainersAndLeaves, format: nil)) as? [String: Any] {
                        extPlist["CFBundleIdentifier"] = expectedProxyExtensionBundleID
                        extPlist["CFBundleShortVersionString"] = hostVersion
                        if let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String {
                            extPlist["CFBundleVersion"] = build
                        }
                        if let out = try? PropertyListSerialization.data(fromPropertyList: extPlist, format: .xml, options: 0) {
                            try? out.write(to: extPlistURL)
                        }
                    }
                    try? fm.removeItem(at: destExtURL.appendingPathComponent("_CodeSignature"))
                    try? fm.removeItem(at: destExtURL.appendingPathComponent("embedded.mobileprovision"))
                    try vpnExtensionProvisionData.write(to: destExtURL.appendingPathComponent("embedded.mobileprovision"))
                }

                // 1. 移除已标记卸载的原有内嵌插件框架
                if !removeIDs.isEmpty,
                   let fwItems = try? fm.contentsOfDirectory(at: appFrameworksURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    for fwURL in fwItems where fwURL.pathExtension == "framework" {
                        let plistURL = fwURL.appendingPathComponent("Info.plist")
                        if let data = try? Data(contentsOf: plistURL),
                           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                           let pid = plist["GnoixPluginID"] as? String,
                           removeIDs.contains(pid) {
                            try? fm.removeItem(at: fwURL)
                        }
                    }
                }

                // 2. 将待内嵌 / 待更新的暂存插件写入 Gnoix.app/Frameworks/ 并展平私有依赖框架
                let hostCoreFrameworkNames: Set<String> = [
                    "GnoixHostUI.framework",
                    "GnoixPluginKit.framework",
                    "Kingfisher.framework",
                    "ZIPFoundation.framework",
                    "LiveContainerShared.framework",
                    "IDevice.framework",
                    "SideInstallerFFI.framework",
                    "Pods_Gnoix.framework",
                    "Pods_GnoixPluginKit.framework"
                ]

                for (manifest, stagedDir) in stagedPlugins {
                    let sourceFrameworkURL: URL? = {
                        if stagedDir.pathExtension == "framework" {
                            return stagedDir
                        }
                        let children = try? fm.contentsOfDirectory(at: stagedDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                        return children?.first(where: { $0.pathExtension == "framework" })
                    }()
                    guard let srcFW = sourceFrameworkURL else {
                        throw NSError(domain: "GnoixEmbedPlugin", code: 21, userInfo: [
                            NSLocalizedDescriptionKey: "插件「\(manifest.name)」不是 .framework 结构，无法内嵌到 App 包中。"
                        ])
                    }

                    // 清理旧同名 framework 或同 GnoixPluginID 的旧框架
                    if let existingFWs = try? fm.contentsOfDirectory(at: appFrameworksURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                        for item in existingFWs where item.pathExtension == "framework" {
                            if item.lastPathComponent.caseInsensitiveCompare(srcFW.lastPathComponent) == .orderedSame {
                                try? fm.removeItem(at: item)
                                continue
                            }
                            let plistURL = item.appendingPathComponent("Info.plist")
                            if let data = try? Data(contentsOf: plistURL),
                               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                               let pid = plist["GnoixPluginID"] as? String,
                               pid.caseInsensitiveCompare(manifest.id) == .orderedSame {
                                try? fm.removeItem(at: item)
                            }
                        }
                    }

                    let dstFW = appFrameworksURL.appendingPathComponent(srcFW.lastPathComponent, isDirectory: true)
                    try fm.copyItem(at: srcFW, to: dstFW)

                    // 清理冗余构建文件与旧签名
                    for junk in ["_CodeSignature", "Headers", "PrivateHeaders", "Modules", ".gnoix_sign_stamp"] {
                        let junkURL = dstFW.appendingPathComponent(junk)
                        if fm.fileExists(atPath: junkURL.path) {
                            try? fm.removeItem(at: junkURL)
                        }
                    }

                    // 展平 <Plugin>.framework/Frameworks/ 到 Gnoix.app/Frameworks/，确保 @executable_path/Frameworks 与 zsign 均一致生效
                    let nestedDepsURL = dstFW.appendingPathComponent("Frameworks", isDirectory: true)
                    if fm.fileExists(atPath: nestedDepsURL.path),
                       let depItems = try? fm.contentsOfDirectory(at: nestedDepsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                        for dep in depItems where !hostCoreFrameworkNames.contains(dep.lastPathComponent) {
                            let targetDep = appFrameworksURL.appendingPathComponent(dep.lastPathComponent, isDirectory: true)
                            if !fm.fileExists(atPath: targetDep.path) {
                                try? fm.copyItem(at: dep, to: targetDep)
                                try? fm.removeItem(at: targetDep.appendingPathComponent("_CodeSignature"))
                                if targetDep.pathExtension == "dylib" {
                                    chmod(targetDep.path, 0o755)
                                } else {
                                    let depBase = targetDep.deletingPathExtension().lastPathComponent
                                    let depExec = targetDep.appendingPathComponent(depBase)
                                    if fm.fileExists(atPath: depExec.path) {
                                        chmod(depExec.path, 0o755)
                                    }
                                }
                            }
                        }
                        try? fm.removeItem(at: nestedDepsURL)
                    }

                    // 同步写入 GnoixPlugin* 元数据键，确保内嵌发现模式无需 manifest.json 即可完整识别
                    let fwPlistURL = dstFW.appendingPathComponent("Info.plist")
                    if let plistData = try? Data(contentsOf: fwPlistURL),
                       var plist = (try? PropertyListSerialization.propertyList(from: plistData, options: .mutableContainersAndLeaves, format: nil)) as? [String: Any] {
                        plist["GnoixPluginID"] = manifest.id
                        plist["GnoixPluginName"] = manifest.name
                        plist["CFBundleShortVersionString"] = manifest.version
                        plist["GnoixPluginAPIVersion"] = manifest.apiVersion
                        plist["GnoixPluginEntryClass"] = manifest.entryClass
                        if let updateURL = manifest.updateURL, !updateURL.isEmpty {
                            plist["GnoixPluginUpdateURL"] = updateURL
                        }
                        if let author = manifest.author, !author.isEmpty {
                            plist["GnoixPluginAuthor"] = author
                        }
                        if let details = manifest.details, !details.isEmpty {
                            plist["GnoixPluginDescription"] = details
                        }
                        if let updatedPlist = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                            try? updatedPlist.write(to: fwPlistURL)
                        }
                    }

                    let fwBase = dstFW.deletingPathExtension().lastPathComponent
                    let fwExec = dstFW.appendingPathComponent(fwBase)
                    if fm.fileExists(atPath: fwExec.path) {
                        chmod(fwExec.path, 0o755)
                    }
                }

                // 3. 写入主描述文件 & 处理 PlugIns/*.appex（保留同团队有效描述文件的内置回环/分享扩展）
                let mainProvURL = destApp.appendingPathComponent("embedded.mobileprovision")
                try effectiveMainProvData.write(to: mainProvURL)

                let mainMeta = SigningEngine.parseProvisionMetadata(from: effectiveMainProvData)
                let customMeta = SigningEngine.parseProvisionMetadata(from: customProvData)
                let plugInsURL = destApp.appendingPathComponent("PlugIns", isDirectory: true)
                var extLogs: [String] = []
                var removedExts: [String] = []
                if fm.fileExists(atPath: plugInsURL.path),
                   let extURLs = try? fm.contentsOfDirectory(at: plugInsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    for extURL in extURLs where extURL.pathExtension == "appex" {
                        let extName = extURL.lastPathComponent
                        let extProvURL = extURL.appendingPathComponent("embedded.mobileprovision")
                        let extPlistURL = extURL.appendingPathComponent("Info.plist")
                        let extBundleID = (try? Data(contentsOf: extPlistURL))
                            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }?["CFBundleIdentifier"] as? String ?? ""
                        let existingExtMeta = (try? Data(contentsOf: extProvURL)).flatMap { SigningEngine.parseProvisionMetadata(from: $0) }
                        let isProxyPacketTunnelExt = extName.caseInsensitiveCompare(ProxySharedConstants.extensionBundleName) == .orderedSame
                        let canReuseExtProf: Bool = {
                            guard let m = existingExtMeta else { return false }
                            if let exp = m.expirationDate, exp <= Date() { return false }
                            if !validTeams.isEmpty && !validTeams.contains(m.teamID.uppercased()) { return false }
                            if isProxyPacketTunnelExt {
                                // 兼容单描述文件 / 旧版行为：宿主主描述文件含 VPN 权限且团队一致即可签入扩展，
                                // 不再强制要求 application-identifier 必须写成 *.proxy 通配形态。
                                guard m.hasVPN else { return false }
                            }
                            return true
                        }()
                        if canReuseExtProf {
                            let line = "保留扩展 \(extName) 原描述文件 (team=\(existingExtMeta?.teamID ?? "?"), pattern=\(existingExtMeta?.bundleIDPattern ?? "?"), vpn=\(existingExtMeta?.hasVPN ?? false))"
                            NSLog("[AutoSignManager] %@", line)
                            extLogs.append(line)
                            continue
                        } else if let m = mainMeta, m.hasVPN || customMeta == nil || !(customMeta?.hasVPN ?? false) {
                            let line = "使用宿主主描述文件签入扩展 \(extName) (mainPattern=\(m.bundleIDPattern), extID=\(extBundleID))"
                            NSLog("[AutoSignManager] %@", line)
                            extLogs.append(line)
                            try? effectiveMainProvData.write(to: extProvURL)
                        } else if let cm = customMeta {
                            let line = "使用导入 P12 描述文件签入扩展 \(extName) (customPattern=\(cm.bundleIDPattern), extID=\(extBundleID))"
                            NSLog("[AutoSignManager] %@", line)
                            extLogs.append(line)
                            try? customProvData.write(to: extProvURL)
                        } else {
                            let line = "使用主描述文件直接签入扩展 \(extName) (extID=\(extBundleID))"
                            NSLog("[AutoSignManager] %@", line)
                            extLogs.append(line)
                            try? effectiveMainProvData.write(to: extProvURL)
                        }
                    }
                }

                // 4. 递归清理所有旧 _CodeSignature
                if let enumerator = fm.enumerator(at: destApp, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                    var sigURLs: [URL] = []
                    for case let itemURL as URL in enumerator where itemURL.lastPathComponent == "_CodeSignature" {
                        sigURLs.append(itemURL)
                    }
                    for sigURL in sigURLs {
                        try? fm.removeItem(at: sigURL)
                    }
                }

                // 5. 写入独立临时凭证目录（避免混入 IPA 压缩包）并调用 ZSignBridge 全包重签
                let credsDir = fm.temporaryDirectory.appendingPathComponent("GnoixEmbedCreds-\(UUID().uuidString)", isDirectory: true)
                try fm.createDirectory(at: credsDir, withIntermediateDirectories: true)
                defer { try? fm.removeItem(at: credsDir) }
                let tempP12URL = credsDir.appendingPathComponent("embed_cert.p12")
                let tempProvURL = credsDir.appendingPathComponent("embed_main.mobileprovision")
                try p12Data.write(to: tempP12URL)
                try effectiveMainProvData.write(to: tempProvURL)

                try ZSignBridge.signAppFolder(
                    destApp.path,
                    p12Path: tempP12URL.path,
                    password: validPass,
                    provisionPath: tempProvURL.path,
                    bundleId: nil
                )

                // 6. 打包最终已签名 IPA（workDir 下仅含 Payload/）
                if fm.fileExists(atPath: outputIPAURL.path) {
                    try? fm.removeItem(at: outputIPAURL)
                }
                try fm.zipItem(at: workDir, to: outputIPAURL, shouldKeepParent: false, compressionMethod: .deflate)
                return (outputIPAURL, extLogs, removedExts)
            }.value

            for line in extDiagnosticLogs {
                SystemLogManager.shared.log(line, level: line.contains("⚠️") ? .warn : .info, tag: "EmbedResign")
            }

            let stoppedLoopback = await BuiltInLoopbackVPNManager.shared.stopAndWaitUntilDisconnected()
            let stoppedProxy = await GnoixProxyVPNRegistry.shared.stopAndWaitUntilDisconnected()
            if stoppedLoopback || stoppedProxy {
                await progressHandler?("正在自动断开内置 VPN，准备覆盖安装...", 0.88)
                SystemLogManager.shared.log("覆盖安装前已自动断开内置 VPN 扩展，避免扩展占用导致安装挂起", level: .info, tag: "EmbedResign")
            }

            await HostUpdatePreparation.prepareForHostUpdate(stopVPN: true)
            await progressHandler?("正在拉起系统 OTA 覆盖安装...", 0.90)
            progress = 0.92
            statusMessage = "重签完成，正在弹出系统安装确认..."

            let otaRes = OTAInstallerService.shared.triggerLocalOTAInstall(
                ipaURL: signedIPA,
                bundleID: hostBundleID,
                appName: hostDisplayName,
                appVersion: hostVersion
            )

            if otaRes.success {
                progress = 1.0
                // 确认卸载的插件同步清理 Documents/Plugins 源库，防止下次自动内嵌时“复活”
                if !removeIDs.isEmpty {
                    ModulePluginLoader.shared.removeStagedPlugins(ids: removeIDs)
                }
                let loopbackRemoved = removedExtensionNames.contains { $0.localizedCaseInsensitiveContains("GnoixLoopbackTunnel") }
                let messages: String
                if loopbackRemoved {
                    messages = "插件已内嵌并完成重签，但内置回环扩展描述文件不匹配已被剥离（详情见「设置 → 系统日志」）。\n请先确认导入的 P12 与原包包含完整回环扩展描述文件。"
                } else if vpnExtensionSourceURL != nil && stagedPlugins.isEmpty && removeIDs.isEmpty {
                    messages = "VPN 扩展组件已内嵌并完成重签，正在弹出系统安装确认。\n请点击「安装」覆盖当前 Gnoix，完成后重新打开即可在 VPN 页面使用。"
                } else {
                    messages = "插件已内嵌并完成重签，正在弹出系统安装确认。\n请点击「安装」覆盖当前 Gnoix，完成后重新打开即可加载插件。"
                }
                let msg = messages
                statusMessage = msg
                return (true, msg)
            } else {
                progress = 0.0
                statusMessage = otaRes.message
                return (false, otaRes.message)
            }
        } catch {
            progress = 0.0
            let msg = "内嵌插件并重签宿主失败：\(error.localizedDescription)"
            statusMessage = msg
            SystemLogManager.shared.log("[VPN扩展/内嵌] \(msg)", level: .error, tag: "EmbedResign")
            return (false, msg)
        }
    }

    /// 将持久化的 VPN 扩展组件（GnoixProxyTunnel.appex）写入当前 App 的 PlugIns 并整包重签覆盖安装。
    public func embedVPNExtensionAndInstallViaOTA(
        progressHandler: (@MainActor (String, Double) -> Void)? = nil
    ) async -> (success: Bool, message: String) {
        await embedPluginsIntoHostAndInstallViaOTA(includeStoredVPNExtension: true, progressHandler: progressHandler)
    }

    nonisolated private static func loadBundleEmbeddedProvisionData() -> Data? {
        let possibleURLs = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
        ].compactMap { $0 }
        for url in possibleURLs where FileManager.default.fileExists(atPath: url.path) {
            if let data = try? Data(contentsOf: url), !data.isEmpty {
                return data
            }
        }
        return nil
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

    /// 仅当证书属于当前宿主 Team 时才写入沙盒免 JIT 主槽，防止多账号签名误覆写宿主证书与清空容器缓存
    func syncJITLessCertIfHostTeam(p12Data: Data, password: String, invalidateContainers: Bool) {
        let hostTeam = SigningEngine.shared.getCurrentAppTeamIdentifier()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let certTeam = GnoixContainerManager.getP12CertificateInfo(p12Data: p12Data, password: password).teamId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !hostTeam.isEmpty && !certTeam.isEmpty && hostTeam.caseInsensitiveCompare(certTeam) != .orderedSame {
            NSLog("[AutoSignManager] ℹ️ 本次签名证书属于非宿主 Team (%@ != %@)，跳过写入宿主沙盒免 JIT 主槽", certTeam, hostTeam)
            return
        }
        GnoixContainerManager.shared.saveJITLessCertificate(p12Data: p12Data, password: password)
        if invalidateContainers {
            GnoixContainerManager.shared.invalidateAllContainerSignatures()
        }
    }

    public func signIPAWithOfficialChannel(
        ipaURL: URL,
        appName: String,
        originalBundleID: String,
        targetBundleIDOverride: String? = nil,
        keepExtensions: Bool? = nil,
        allowedExtensionNames: Set<String>? = nil,
        displayNameOverride: String? = nil,
        expectedTeamID: String? = nil,
        installSettings: PreInstallSettings? = nil
    ) async throws -> (signedAppURL: URL, signedIPAURL: URL) {
        self.cleanupTemporarySigningArtifacts()
        URLCache.shared.removeAllCachedResponses()
        let anisetteURL = self.config.anisetteServerURL
        
        self.progress = 0.40
        self.statusMessage = "正在通过 Apple 开发者接口申请签名证书..."
        self.logSigning(">>> [官方通道] 正在通过 Apple 官方开发者接口拉取/签发开发证书 (P12)...")
        let initialCertPassword = GnoixContainerManager.getOrCreateRandomJITLessPassword()
        var (p12Data, p12Password, tempP12URL) = try await AppleAuthService.shared.fetchOrCreateDevelopmentCertificateP12(
            password: initialCertPassword,
            anisetteServerURL: anisetteURL,
            expectedTeamID: expectedTeamID
        )
        self.logSigning(">>> [官方通道] ✅ 成功获取开发者证书 P12 (大小: \(p12Data.count) 字节)")
        
        var (_, _, targetCertSHA1) = GnoixContainerManager.getP12CertificateInfo(p12Data: p12Data, password: p12Password)
        if let sha1 = targetCertSHA1 {
            self.logSigning(">>> [官方通道] 签名私钥证书 SHA1 指纹: \(sha1)")
        }
        
        // 关键核心：仅当证书属于当前宿主 Team 时，才同步至沙盒免 JIT 主槽，避免多账号签名覆写宿主证书与清空容器缓存！
        await MainActor.run {
            self.syncJITLessCertIfHostTeam(p12Data: p12Data, password: p12Password, invalidateContainers: true)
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
        let isHostCanonicalMigration: Bool = isHostApp && (
            (isCanonicalHostOverride && (targetBundleIDOverride?.caseInsensitiveCompare(hostRealID) != .orderedSame))
            || GnoixHostIdentity.isNonStandardIDForNewInstall
        )
        let effectiveBundleIDToFetch: String = {
            if let overrideID = targetBundleIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !overrideID.isEmpty {
                return overrideID
            }
            if isHostCanonicalMigration {
                return GnoixHostIdentity.canonicalBundleID ?? "cn.oily.gnoix"
            }
            return isHostApp ? hostRealID : originalBundleID
        }()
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
        if isHostApp && !isHostCanonicalMigration,
           let reused = AppleAuthService.shared.tryReuseHostEmbeddedProfile(
               expectedBundleID: effectiveBundleIDToFetch,
               expectedTeamID: expectedTeamID ?? currentEffectiveTeamID,
               targetCertificateSHA1: targetCertSHA1,
               targetDeviceUDID: pairingFile?.udid,
               enableAppGroups: enableAppGroups,
               requestedAppGroups: extractedAppGroups,
               originalEntitlements: extractedOriginalEntitlements
           ) {
            profileData = reused.profileData
            actualBundleID = reused.actualBundleID
            self.logSigning(">>> [官方通道] ♻️ 当前宿主内嵌描述文件仍有效且同源/设备/权限完全匹配，直接复用（跳过 Apple 云端签发等待）")
        } else {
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
                originalEntitlements: extractedOriginalEntitlements,
                forceCanonicalHostID: isHostCanonicalMigration,
                expectedTeamID: expectedTeamID
            )
        } catch {
            let errMsg = error.localizedDescription
            if errMsg.contains("8210") || errMsg.contains("no current certificates") {
                self.logSigning(">>> ⚠️ Apple 服务端当前无可用开发证书 (8210)，正在强制向 Apple 申请签发全新开发证书...")
                let refreshedPass = GnoixContainerManager.getOrCreateRandomJITLessPassword()
                (p12Data, p12Password, tempP12URL) = try await AppleAuthService.shared.fetchOrCreateDevelopmentCertificateP12(
                    password: refreshedPass,
                    anisetteServerURL: anisetteURL,
                    forceRefresh: true,
                    expectedTeamID: expectedTeamID
                )
                let (_, _, newSHA1) = GnoixContainerManager.getP12CertificateInfo(p12Data: p12Data, password: p12Password)
                targetCertSHA1 = newSHA1
                await MainActor.run {
                    self.syncJITLessCertIfHostTeam(p12Data: p12Data, password: p12Password, invalidateContainers: true)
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
                    originalEntitlements: extractedOriginalEntitlements,
                    forceCanonicalHostID: isHostCanonicalMigration,
                    expectedTeamID: expectedTeamID
                )
                self.logSigning(">>> [官方通道] ✅ 全新开发者证书申请成功，已生成有效描述文件！")
            } else if isHostApp && !isHostCanonicalMigration, let fallbackData = SigningEngine.shared.loadHostEmbeddedProvisionData() {
                self.logSigning(">>> 💡 宿主开发者接口暂未生成新条目 (\(error.localizedDescription))，自动复用当前宿主有效描述文件以保证覆盖安装...")
                profileData = fallbackData
                actualBundleID = hostRealID
            } else {
                throw error
            }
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
                    password: GnoixContainerManager.getOrCreateRandomJITLessPassword(),
                    anisetteServerURL: anisetteURL,
                    forceRefresh: !hasCert,
                    expectedTeamID: expectedTeamID
                )
                let (_, _, newTargetSHA1) = GnoixContainerManager.getP12CertificateInfo(p12Data: p12Data, password: p12Password)
                await MainActor.run {
                    self.syncJITLessCertIfHostTeam(p12Data: p12Data, password: p12Password, invalidateContainers: true)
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
                    originalEntitlements: extractedOriginalEntitlements,
                    forceCanonicalHostID: isHostCanonicalMigration,
                    expectedTeamID: expectedTeamID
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
                // 切勿在主线程签名途中同步调用 exportBackup()（4GB+ 容器拷贝压缩会卡死主线程并触发 Jetsam OOM 强杀）
                if hostProfile.bundleIdentifier != hostRealID {
                    self.logSigning(">>> 🧭 目标宿主 Bundle ID 为 \(hostProfile.bundleIdentifier)（当前运行 ID: \(hostRealID)），将作为独立新实例安装（如需迁移旧数据请先在规范化页面手动导出备份）")
                }
                actualBundleID = hostProfile.bundleIdentifier
            } else {
                actualBundleID = isHostCanonicalMigration ? effectiveBundleIDToFetch : hostRealID
            }
            if isHostCanonicalMigration && actualBundleID.caseInsensitiveCompare(hostRealID) == .orderedSame {
                let errMsg = "规范化迁移安全拦截：目标描述文件仍指向当前旧宿主 ID（\(hostRealID)），已中止安装以避免原地覆盖旧实例。"
                self.logSigning(">>> ❌ \(errMsg)")
                throw NSError(domain: "OfficialSignError", code: 9, userInfo: [NSLocalizedDescriptionKey: errMsg])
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
                IPAParserService.extractIPAArchive(archive, to: tempDir, logPrefix: "[OfficialSign]")
            }
        }
        
        let payloadDir = tempDir.appendingPathComponent("Payload")
        let appDirs = try fileManager.contentsOfDirectory(at: payloadDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .filter { $0.pathExtension == "app" }
        guard let appURL = appDirs.first else {
            throw NSError(domain: "OfficialSignError", code: 2, userInfo: [NSLocalizedDescriptionKey: "IPA Payload 中未找到 .app 应用程序包"])
        }
        
        // #26：如用户在安装前修改了应用名称，在签名前同步修改主 Info.plist 与本地化 InfoPlist.strings
        if let rawName = displayNameOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !rawName.isEmpty {
            AppBundleDisplayName.applyOverride(rawName, toAppBundle: appURL)
            self.logSigning(">>> ✏️ 已将应用显示名称修改为《\(rawName)》")
        }

        // 安装前自定义配置：图标 / 版本 / 文件共享 / 机型限制 / 最低系统版本 / Watch 瘦身 / dylib/deb 注入
        if let settings = installSettings {
            let customLogs = AppBundleCustomizer.applyInfoPlistAndCleanup(settings, toAppBundle: appURL)
            for line in customLogs {
                self.logSigning(">>> 🎨 \(line)")
            }
            let tweakRes = AppBundleCustomizer.injectTweaksForSpringboard(
                settings,
                intoAppBundle: appURL,
                sharedTweaksDir: GnoixContainerManager.shared.sharedTweaksDirectory
            )
            if !tweakRes.injected.isEmpty {
                self.logSigning(">>> 🧩 已注入插件到 Frameworks: \(tweakRes.injected.joined(separator: ", "))")
            }
            for warn in tweakRes.warnings {
                self.logSigning(">>> ⚠️ 插件注入提示: \(warn)")
            }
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
                if keepAllUserExtensions {
                    if isGnoixTarget {
                        self.logSigning(">>> [官方通道] 🧩 用户选择保留扩展签名，开始为 PlugIns 处理描述文件...")
                    } else {
                        self.logSigning(">>> [官方通道] 🧩 用户选择保留扩展签名，所有扩展将复用主应用描述文件（共享 App ID 名额，不额外消耗每周配额）...")
                    }
                } else {
                    self.logSigning(">>> [官方通道] 🚀 检测到多任务宿主应用，已启用 \(extProcessName) 深度适配！")
                }
                let extURLs = (try? fileManager.contentsOfDirectory(at: plugInsURL, includingPropertiesForKeys: nil, options: .skipsHiddenFiles))?
                    .filter { $0.pathExtension == "appex" } ?? []
                var usedExtBundleIDs = Set<String>()
                
                for extURL in extURLs {
                    let extName = extURL.deletingPathExtension().lastPathComponent
                    if extName.caseInsensitiveCompare("GnoixLoopbackTunnel") == .orderedSame || extName.caseInsensitiveCompare("GnoixProxyTunnel") == .orderedSame {
                        self.logSigning(">>> [官方通道] 自动剥离 VPN 扩展《\(extURL.lastPathComponent)》（Apple ID 7 天通道不支持 Packet Tunnel）")
                        try? fileManager.removeItem(at: extURL)
                        continue
                    }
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
                    let isGnoixWidgetExt = isGnoixTarget && extName.caseInsensitiveCompare("GnoixWidget") == .orderedSame
                    if !keepAllUserExtensions && !isCoreMultitaskExt && !isGnoixShareExt && !isGnoixWidgetExt {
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
                    } else if isGnoixTarget && extName.caseInsensitiveCompare("GnoixWidget") == .orderedSame {
                        extSuffix = "widget"
                    } else if rawLastSuffix.isEmpty || rawLastSuffix.caseInsensitiveCompare("gnoixprocess") == .orderedSame {
                        // 第三方宿主或普通扩展自动使用自身扩展名
                        let sanitized = extName.filter { $0.isLetter || $0.isNumber || $0 == "-" }.lowercased()
                        extSuffix = sanitized.isEmpty ? "ext" : sanitized
                    } else {
                        extSuffix = rawLastSuffix
                    }
                    var candidateExtBundleID = "\(actualBundleID).\(extSuffix)"
                    if usedExtBundleIDs.contains(candidateExtBundleID.lowercased()) {
                        let sanitizedExt = extName.filter { $0.isLetter || $0.isNumber || $0 == "-" }.lowercased()
                        let extra = sanitizedExt.isEmpty ? "ext" : sanitizedExt
                        candidateExtBundleID = "\(actualBundleID).\(extSuffix)-\(extra)"
                        var dedupIndex = 2
                        while usedExtBundleIDs.contains(candidateExtBundleID.lowercased()) {
                            candidateExtBundleID = "\(actualBundleID).\(extSuffix)-\(extra)\(dedupIndex)"
                            dedupIndex += 1
                        }
                    }
                    let extActualBundleID = candidateExtBundleID
                    
                    // 确保可执行文件具有执行权限
                    if let extExecutable = extPlist["CFBundleExecutable"] as? String {
                        let extExeURL = extURL.appendingPathComponent(extExecutable)
                        chmod(extExeURL.path, 0o755)
                    }
                    
                    // 所有应用的扩展统一复用主应用描述文件/App ID 名额（含 Gnoix 宿主自身扩展）：
                    // 与 iLoader 做法一致，扩展 Bundle ID 仍为 <宿主>.<后缀>，但不再向 Apple 注册独立 App ID，
                    // 也不额外占用免费账号每周 10 个的 App ID 配额；同时继承主描述文件中的 App Group 等 entitlements。
                    let extDisplayName = isCoreMultitaskExt ? extProcessName : extName
                    let extProvURL = extURL.appendingPathComponent("embedded.mobileprovision")
                    if isGnoixWidgetExt {
                        self.logSigning(">>> [官方通道] 🧩 Gnoix Widget 将与主应用共享同一份描述文件/App ID 名额，不向 Apple 申请独立 App ID")
                    }
                    extPlist["CFBundleIdentifier"] = extActualBundleID
                    if let updatedExtData = try? PropertyListSerialization.data(fromPropertyList: extPlist, format: .xml, options: 0) {
                        try? updatedExtData.write(to: extPlistURL)
                    }
                    do {
                        try profileData.write(to: extProvURL)
                    } catch {
                        NSLog("[官方通道] ⚠️ 写入扩展共享描述文件失败 (%@): %@", extDisplayName, error.localizedDescription)
                    }
                    usedExtBundleIDs.insert(extActualBundleID.lowercased())
                    self.logSigning(">>> [官方通道] 🧩 \(extDisplayName) 复用主应用描述文件并完成签名准备（BundleID: \(extActualBundleID)，共享 App ID: \(actualBundleID)，不额外占用配额）")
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
        var removedWatchDirs: [String] = []
        for watchDirName in ["Watch", "WatchKit", "com.apple.WatchPlaceholder"] {
            let watchURL = appURL.appendingPathComponent(watchDirName)
            if fileManager.fileExists(atPath: watchURL.path) {
                do {
                    try fileManager.removeItem(at: watchURL)
                    removedWatchDirs.append(watchDirName)
                } catch {
                    self.logSigning(">>> [官方通道] ⚠️ Watch 伴侣包目录 \(watchDirName) 移除失败：\(error.localizedDescription)（可能导致安装报 InvalidCompanionAppBundleIdentifier）")
                }
            }
        }
        if !removedWatchDirs.isEmpty {
            self.logSigning(">>> [官方通道] 检测到 Watch 伴侣包目录 (\(removedWatchDirs.joined(separator: ", ")))，Apple ID 单描述文件不支持独立 Watch 应用，已自动移除以防安装报 InvalidCompanionAppBundleIdentifier")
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
                    try fm.zipItem(at: tempDir, to: outputIPAURL, shouldKeepParent: false, compressionMethod: .deflate)
                } catch {
                    NSLog("[OfficialSign] 首选打包方式受阻: %@，正在清理后二次重试...", error.localizedDescription)
                    try? fm.removeItem(at: outputIPAURL)
                    unlink(outputIPAURL.path)
                    try fm.zipItem(at: tempDir, to: outputIPAURL, shouldKeepParent: false, compressionMethod: .deflate)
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
